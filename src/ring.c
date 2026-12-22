/**
 *  Copyright (C) 2026 Masatoshi Fukunaga
 *
 *  Permission is hereby granted, free of charge, to any person obtaining a copy
 *  of this software and associated documentation files (the "Software"), to
 *  deal in the Software without restriction, including without limitation the
 *  rights to use, copy, modify, merge, publish, distribute, sublicense,
 *  and/or sell copies of the Software, and to permit persons to whom the
 *  Software is furnished to do so, subject to the following conditions:
 *
 *  The above copyright notice and this permission notice shall be included in
 *  all copies or substantial portions of the Software.
 *
 *  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 *  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 *  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL THE
 *  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 *  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
 *  FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
 *  DEALINGS IN THE SOFTWARE.
 */

#include "lua_io_uring.h"
// system
#include <errno.h>
#include <linux/time_types.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>

// EXT_ARG was added last, in Linux 5.11. it is used to wait with a timeout.
#define REQUIRED_FEATURES                                                      \
    (IORING_FEAT_SINGLE_MMAP | IORING_FEAT_NODROP |                            \
     IORING_FEAT_SUBMIT_STABLE | IORING_FEAT_RW_CUR_POS | IORING_FEAT_EXT_ARG)

static int sys_io_uring_setup(unsigned entries, struct io_uring_params *p)
{
    return (int)syscall(__NR_io_uring_setup, entries, p);
}

static int sys_io_uring_register(int fd, unsigned opcode, void *arg,
                                 unsigned nr_args)
{
    return (int)syscall(__NR_io_uring_register, fd, opcode, arg, nr_args);
}

static int sys_io_uring_enter(int fd, unsigned to_submit, unsigned min_complete,
                              unsigned flags, const void *arg, size_t argsz)
{
    return (int)syscall(__NR_io_uring_enter, fd, to_submit, min_complete, flags,
                        arg, argsz);
}

static void *map_ring(int fd, size_t size, off_t offset)
{
    void *ptr = mmap(NULL, size, PROT_READ | PROT_WRITE,
                     MAP_SHARED | MAP_POPULATE, fd, offset);
    return (ptr == MAP_FAILED) ? NULL : ptr;
}

void ring_close(ring_t *r)
{
    if (r->sqes) {
        munmap(r->sqes, r->sqes_size);
        r->sqes = NULL;
    }
    if (r->rings) {
        munmap(r->rings, r->rings_size);
        r->rings = NULL;
    }
    if (r->fd != -1) {
        close(r->fd);
        r->fd = -1;
    }
}

const char *ring_open(ring_t *r, unsigned entries)
{
    struct io_uring_params p = {0};
    const char *op           = "io_uring_setup";
    int err                  = 0;

    *r = (ring_t){
        .fd = -1,
    };

    // the kernel sets the close-on-exec flag on the descriptor
    r->fd = sys_io_uring_setup(entries, &p);
    if (r->fd == -1) {
        return op;
    } else if ((p.features & REQUIRED_FEATURES) != REQUIRED_FEATURES) {
        errno = EOPNOTSUPP;
        goto FAIL;
    }

    op             = "mmap";
    // with SINGLE_MMAP, the mapping must cover the larger of the two rings
    size_t sq_size = p.sq_off.array + p.sq_entries * sizeof(uint32_t);
    size_t cq_size = p.cq_off.cqes + p.cq_entries * sizeof(struct io_uring_cqe);
    r->rings_size  = (sq_size > cq_size) ? sq_size : cq_size;
    r->rings       = map_ring(r->fd, r->rings_size, IORING_OFF_SQ_RING);
    if (!r->rings) {
        goto FAIL;
    }

    r->sqes_size = p.sq_entries * sizeof(struct io_uring_sqe);
    r->sqes      = map_ring(r->fd, r->sqes_size, IORING_OFF_SQES);
    if (!r->sqes) {
        goto FAIL;
    }

    char *ptr     = r->rings;
    unsigned *idx = (unsigned *)(ptr + p.sq_off.array);
    r->sq_head    = (unsigned *)(ptr + p.sq_off.head);
    r->sq_tail    = (unsigned *)(ptr + p.sq_off.tail);
    r->sq_entries = p.sq_entries;
    r->cq_head    = (unsigned *)(ptr + p.cq_off.head);
    r->cq_tail    = (unsigned *)(ptr + p.cq_off.tail);
    r->cq_entries = p.cq_entries;
    r->cqes       = (struct io_uring_cqe *)(ptr + p.cq_off.cqes);
    // entries are always used in order, so this array never changes
    for (unsigned i = 0; i < p.sq_entries; i++) {
        idx[i] = i;
    }

    return NULL;

FAIL:
    err = errno;
    ring_close(r);
    errno = err;
    return op;
}

int ring_has_required_ops(ring_t *r)
{
    static const uint8_t ops[] = {
        IORING_OP_ACCEPT,  IORING_OP_ASYNC_CANCEL, IORING_OP_CLOSE,
        IORING_OP_CONNECT, IORING_OP_OPENAT,       IORING_OP_READ,
        IORING_OP_RECV,    IORING_OP_SEND,         IORING_OP_WRITE,
    };
    // the kernel accepts up to 256 entries because an opcode is 8 bits
    enum {
        NOPS = 256
    };
    union {
        struct io_uring_probe probe;
        char buf[sizeof(struct io_uring_probe) +
                 NOPS * sizeof(struct io_uring_probe_op)];
    } u;

    memset(&u, 0, sizeof(u));
    if (sys_io_uring_register(r->fd, IORING_REGISTER_PROBE, &u.probe, NOPS) ==
        -1) {
        return 0;
    }

    for (size_t i = 0; i < sizeof(ops); i++) {
        if (ops[i] > u.probe.last_op ||
            !(u.probe.ops[ops[i]].flags & IO_URING_OP_SUPPORTED)) {
            return 0;
        }
    }
    return 1;
}

// The head and the tail of a queue increase monotonically and wrap around as
// unsigned integers, so the difference is always the number of entries.
static unsigned count_queued(ring_t *r)
{
    return *r->sq_tail - __atomic_load_n(r->sq_head, __ATOMIC_ACQUIRE);
}

static unsigned count_completed(ring_t *r)
{
    return __atomic_load_n(r->cq_tail, __ATOMIC_ACQUIRE) - *r->cq_head;
}

static const struct io_uring_cqe *head_cqe(ring_t *r)
{
    // cq_entries is a power of two
    return &r->cqes[*r->cq_head & (r->cq_entries - 1)];
}

/**
 * @brief Remove the completions of the cancel requests at the head.
 *
 * @return Number of the remaining completions.
 */
static unsigned skip_cancels(ring_t *r)
{
    unsigned n = count_completed(r);

    while (n && r->ncancel && !head_cqe(r)->user_data) {
        ring_pop_cqe(r);
        r->ncancel--;
        n--;
    }
    return n;
}

/**
 * @brief Count the completions, excluding those of the cancel requests.
 *
 * If it returns 0, the completion queue is empty. This matters because the
 * kernel does not wait while there is an entry in the queue.
 */
static unsigned count_results(ring_t *r)
{
    unsigned n = skip_cancels(r);

    if (r->ncancel) {
        unsigned head = *r->cq_head;
        for (unsigned tail = head + n; head != tail; head++) {
            if (!r->cqes[head & (r->cq_entries - 1)].user_data) {
                n--;
            }
        }
    }
    return n;
}

struct io_uring_sqe *ring_get_sqe(ring_t *r)
{
    if (r->fd == -1) {
        errno = EBADF;
        return NULL;
    }

    unsigned n = count_queued(r);
    if (n == r->sq_entries) {
        int rc = sys_io_uring_enter(r->fd, n, 0, 0, NULL, 0);
        if (rc == -1) {
            return NULL;
        } else if (count_queued(r) == r->sq_entries) {
            errno = EAGAIN;
            return NULL;
        }
    }

    // sq_entries is a power of two
    return &r->sqes[*r->sq_tail & (r->sq_entries - 1)];
}

void ring_push_sqe(ring_t *r)
{
    __atomic_store_n(r->sq_tail, *r->sq_tail + 1, __ATOMIC_RELEASE);
}

int ring_cancel(ring_t *r, uint64_t user_data)
{
    struct io_uring_sqe *sqe = ring_get_sqe(r);

    if (!sqe) {
        return -1;
    }
    // The kernel handles the queue in order and executes this request as soon
    // as it is submitted. So it never affects an operation queued later, even
    // if that operation has the same user_data.
    *sqe = (struct io_uring_sqe){
        .opcode = IORING_OP_ASYNC_CANCEL,
        .addr   = user_data,
    };
    ring_push_sqe(r);
    r->ncancel++;
    return 0;
}

int ring_wait(ring_t *r, double sec)
{
    struct __kernel_timespec ts       = {0};
    struct io_uring_getevents_arg arg = {0};
    const unsigned flags = IORING_ENTER_GETEVENTS | IORING_ENTER_EXT_ARG;

    if (r->fd == -1) {
        errno = EBADF;
        return -1;
    }

    if (sec >= 0) {
        // avoid an overflow in the conversion
        if (sec > INT32_MAX) {
            sec = INT32_MAX;
        }
        ts.tv_sec  = (int64_t)sec;
        ts.tv_nsec = (long long)((sec - (double)ts.tv_sec) * 1000000000);
        arg.ts     = (uintptr_t)&ts;
    }

    for (;;) {
        unsigned nqueued = count_queued(r);
        unsigned ncancel = 0;
        unsigned n       = 0;
        int rc           = 0;

        if (count_results(r)) {
            // operations that cannot be submitted now stay in the queue, and
            // the error is reported when there is nothing left to consume
            if (nqueued) {
                sys_io_uring_enter(r->fd, nqueued, 0, 0, NULL, 0);
            }
            return (int)count_results(r);
        }
        ncancel = r->ncancel;

        // this also moves the completions that did not fit in the completion
        // queue into it
        rc = sys_io_uring_enter(r->fd, nqueued, (sec == 0) ? 0 : 1, flags, &arg,
                                sizeof(arg));
        n  = count_results(r);
        if (rc == -1) {
            // EBADR means that the kernel has lost some completions
            if (errno == ETIME || errno == EINTR || (n && errno != EBADR)) {
                return (int)n;
            }
            return -1;
        } else if ((unsigned)rc == nqueued && (n || r->ncancel == ncancel)) {
            // if any operation has been submitted, the kernel returns the
            // number of them even if the timeout expired or a signal
            // interrupted the wait
            return (int)n;
        }
        // the kernel does not wait if it submitted only some of the operations,
        // or if a cancel request was completed. the latter happens right after
        // the submission, so the timeout has not started to elapse
    }
}

const struct io_uring_cqe *ring_peek_cqe(ring_t *r)
{
    return (r->fd == -1 || !skip_cancels(r)) ? NULL : head_cqe(r);
}

void ring_pop_cqe(ring_t *r)
{
    __atomic_store_n(r->cq_head, *r->cq_head + 1, __ATOMIC_RELEASE);
}
