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
