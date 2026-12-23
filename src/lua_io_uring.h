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

#ifndef lua_io_uring_h
#define lua_io_uring_h

#include "config.h"
#include "zring.h"
// system
#include <linux/io_uring.h>
#include <netinet/in.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <sys/un.h>
// lualib
#include <lauxlib.h>

#define URING_MT     "io.uring"
#define URING_IO_MT  "io.uring.io"
#define URING_BUF_MT "io.uring.buffer"

typedef struct {
    int fd;
    void *rings; // SQ ring and CQ ring, which share a single mapping
    size_t rings_size;
    struct io_uring_sqe *sqes;
    size_t sqes_size;
    // pointers into the rings. the kernel updates the sq_head and the cq_tail.
    unsigned *sq_head;
    unsigned *sq_tail;
    unsigned sq_entries;
    unsigned *cq_head;
    unsigned *cq_tail;
    unsigned cq_entries;
    unsigned *cq_lost;
    struct io_uring_cqe *cqes;
} ring_t;

/**
 * @brief Create a ring and map its shared memory.
 *
 * It fails with EOPNOTSUPP if the kernel lacks a feature that this module
 * depends on.
 *
 * @param[out] r       Ring to initialise. It is safe to pass it to
 *                     ring_close() even if this function failed.
 * @param[in]  entries Number of submission queue entries. The kernel rounds it
 *                     up to a power of two, and makes the completion queue
 *                     twice as large.
 * @return NULL on success, or the name of the operation that failed with
 *         errno set.
 */
const char *ring_open(ring_t *r, unsigned entries);

/**
 * @brief Release everything held by the ring. It can be called repeatedly.
 */
void ring_close(ring_t *r);

/**
 * @brief Check that the kernel supports all operations used by this module.
 *
 * @return 1 if supported, otherwise 0.
 */
int ring_has_required_ops(ring_t *r);

/**
 * @brief Get an entry to describe an operation. All fields must be set.
 *
 * If the submission queue is full, the queued operations are submitted to make
 * space. The entry is not queued until ring_push_sqe() is called, so it can be
 * abandoned.
 *
 * @return NULL if there is still no space, with errno set.
 */
struct io_uring_sqe *ring_get_sqe(ring_t *r);

/**
 * @brief Queue the entry returned by the last call of ring_get_sqe().
 *
 * @return Position of the entry, for ring_nullify().
 */
unsigned ring_push_sqe(ring_t *r);

/**
 * @brief Turn a queued operation into one that does nothing.
 *
 * The operation still completes with the same user_data, and the result is 0.
 *
 * @param[in] pos       Value returned by ring_push_sqe().
 * @param[in] user_data Value set to the entry. It must be unique among the
 *                      operations that have not been completed.
 * @return 1 if replaced, or 0 if the operation has already been submitted.
 */
int ring_nullify(ring_t *r, unsigned pos, uint64_t user_data);

/**
 * @brief Queue a request to cancel the operation that has the user_data.
 *
 * The request itself also completes, with a user_data of 0.
 *
 * @return 0 on success. If there is no space, -1 with errno set.
 */
int ring_cancel(ring_t *r, uint64_t user_data);

/**
 * @brief Cancel all submitted operations.
 *
 * Unlike ring_cancel(), it works even if the kernel cannot allocate memory for
 * a request, and there is no completion of the request itself. It is available
 * in Linux 6.0 or later.
 *
 * @return 0 on success. On failure, -1 with errno set.
 */
int ring_cancel_all(ring_t *r);

/**
 * @brief Get the nth entry from the oldest in the submission queue.
 *
 * @param[in] nth It must be less than the value of ring_count_queued().
 */
const struct io_uring_sqe *ring_get_queued_sqe(ring_t *r, unsigned nth);

/**
 * @brief Submit the queued operations without waiting.
 *
 * @return Number of the operations that could not be submitted now. They stay
 *         in the queue.
 */
unsigned ring_submit(ring_t *r);

/**
 * @brief Submit the queued operations and wait for a completion.
 *
 * It does not wait if there is a completion already, or if only some of the
 * operations could be submitted.
 *
 * @param[in] sec Timeout in seconds. It waits forever if the value is negative.
 * @return 1 if all operations have been submitted, even if the timeout expired
 *         or a signal interrupted the wait after that. 0 if some of them remain
 *         in the queue. On failure, -1 with errno set.
 */
int ring_wait(ring_t *r, double sec);

/**
 * @brief Wait for a completion without submitting the queued operations.
 *
 * It does not wait if there is a completion already.
 *
 * @param[in] sec Timeout in seconds.
 * @return 0 on success. On failure, -1 with errno set.
 */
int ring_wait_only(ring_t *r, double sec);

/**
 * @brief Get the number of entries in the submission queue.
 */
unsigned ring_count_queued(ring_t *r);

/**
 * @brief Get the number of completions that the kernel has lost.
 */
unsigned ring_count_lost(ring_t *r);

/**
 * @brief Get the number of completions in the completion queue.
 */
unsigned ring_count(ring_t *r);

/**
 * @brief Get the nth completion from the oldest, without removing it.
 *
 * @param[in] nth It must be less than the value of ring_count().
 */
const struct io_uring_cqe *ring_get_cqe(ring_t *r, unsigned nth);

/**
 * @brief Remove the oldest completion.
 */
void ring_pop_cqe(ring_t *r);

typedef struct {
    // non-zero if this refers to strings. nothing can be added to it.
    int readonly;
    // non-zero while an operation is adding data to it
    int adding;
    // non-zero while an operation is taking data from it
    int taking;
    union {
        // if the readonly is 0
        struct {
            zring_t rb;
            char mem[];
        } ring;
        // otherwise, the remaining data starts at the iov[cur]. it can be
        // passed to a system call as it is.
        struct {
            int cur;
            int niov;
            size_t len;
            struct iovec iov[];
        } strs;
    } u;
} uring_buf_t;

typedef struct uring_io_st uring_io_t;

typedef struct {
    ring_t ring;
    // process that created the ring, or 0 if the ring has been closed
    pid_t pid;
    // number of operations not yet returned to the user
    int npending;
    // number of completions to be handled internally: those of the discarded
    // operations and of the cancel requests
    unsigned nhidden;
    // operations left in the ring of the parent process, and the number of
    // them that have not been discarded
    uring_io_t *orphans;
    unsigned norphan;
} uring_t;

struct uring_io_st {
    uring_t *ur;
    // non-zero if this is in the list of the orphans
    int orphan;
    uring_io_t *next;
    // reference in the table of the ur until the operation is completed and
    // handled, otherwise LUA_NOREF
    int ref;
    // position in the submission queue
    unsigned pos;
    // non-zero if the result of the operation is a new file descriptor
    int has_fd;
    // file descriptor to be closed by the operation
    int fd;
    // non-zero if the result must not be returned to the user. it is never
    // cleared.
    int discarded;
    // buffer in use by the operation, or NULL
    uring_buf_t *buf;
    // code of the last operation
    uint8_t opcode;
    // non-zero if the table of this refers to the memory used by the operation,
    // such as the buffer. it is released later than the buf if the operation is
    // discarded before it is submitted.
    int has_mem;
    // name of the last operation, used for error objects
    const char *op;
};

// Each userdata has its own table to hold references. Unlike the registry, it
// lets the garbage collector release an instance even if it and its operations
// refer to each other.
#if LUA_VERSION_NUM >= 502
# define uring_getenv(L, idx) lua_getuservalue((L), (idx))
# define uring_setenv(L, idx) lua_setuservalue((L), (idx))
#else
# define uring_getenv(L, idx) lua_getfenv((L), (idx))
# define uring_setenv(L, idx) lua_setfenv((L), (idx))
#endif

/**
 * @brief Create the metatable of the uring.io.
 */
void uring_io_init(lua_State *L);

/**
 * @brief ur:new_io( [udata] )
 */
int uring_io_new_lua(lua_State *L);

/**
 * @brief ur:consume()
 */
int uring_io_consume_lua(lua_State *L);

/**
 * @brief Count the operations that ur:consume() can return.
 *
 * It handles the discarded operations at the head of the completion queue. If
 * it returns 0, the queue is empty. This matters because the kernel does not
 * wait while there is an entry in the queue.
 *
 * The uring must be at the index 1. This function may change errno.
 */
unsigned uring_count_results(lua_State *L, uring_t *ur);

/**
 * @brief Discard all operations and wait until they are completed.
 *
 * The uring must be at the index 1.
 *
 * @return 0 if the kernel no longer uses the buffers. If it is unknown because
 *         of an error, an error number.
 */
int uring_discard_all(lua_State *L, uring_t *ur);

/**
 * @brief Release everything used by the operations that remain.
 *
 * It must be called after the ring is closed. The uring must be at the index 1.
 */
void uring_release_all(lua_State *L, uring_t *ur);

/**
 * @brief Give up all operations without accessing the ring.
 *
 * ur:consume() returns them as canceled. The uring must be at the index 1.
 */
void uring_orphan_all(lua_State *L, uring_t *ur);

typedef struct {
    socklen_t len;
    union {
        struct sockaddr_in sin;
        struct sockaddr_in6 sin6;
        struct sockaddr_un sun;
    } u;
} uring_addr_t;

/**
 * @brief Convert the string to the address of the family. It does not resolve
 *        names.
 *
 * @param[in] port Port number, or -1 if it is not specified.
 * @return 0 on success, otherwise an error number.
 */
int uring_addr_parse(uring_addr_t *addr, int family, const char *str,
                     size_t len, int port);

/**
 * @brief Create the metatable of the uring.buffer.
 */
void uring_buf_init(lua_State *L);

/**
 * @brief uring.new_buf( size ) or uring.new_buf( str [, ...] )
 */
int uring_buf_new_lua(lua_State *L);

/**
 * @brief Get the contiguous space of the buffer.
 *
 * @return 0 on success, otherwise an error number.
 */
int uring_buf_get_space(uring_buf_t *buf, struct iovec *space);

/**
 * @brief Finish the operation that was adding data to the buffer.
 *
 * @param[in] n Number of bytes added to the space.
 */
void uring_buf_end_add(uring_buf_t *buf, size_t n);

/**
 * @brief Get the contiguous data at the beginning of the buffer.
 *
 * @return 0 on success, otherwise an error number.
 */
int uring_buf_get_data(uring_buf_t *buf, struct iovec *data);

/**
 * @brief Get the contiguous regions that hold the data at the beginning of the
 *        buffer.
 *
 * @param[in]  count Maximum number of bytes in total.
 * @param[out] iov   Array of the regions, or NULL to only count them.
 * @param[in]  max   Maximum number of regions.
 * @return Number of regions.
 */
int uring_buf_get_regions(uring_buf_t *buf, size_t count, struct iovec *iov,
                          int max);

/**
 * @brief Finish the operation that was taking data from the buffer.
 *
 * The data is not removed. Use uring_buf_remove() for that.
 */
void uring_buf_end_take(uring_buf_t *buf);

/**
 * @brief Remove the data from the beginning. This never throws an error.
 *
 * @param[in] idx Index of the buffer. It must not be a relative one.
 * @param[in] n   Number of bytes. It must not exceed the size of the data.
 */
void uring_buf_remove(lua_State *L, int idx, size_t n);

#endif
