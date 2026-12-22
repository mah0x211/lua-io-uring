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
// system
#include <linux/io_uring.h>
#include <stddef.h>
#include <stdint.h>
// lualib
#include <lauxlib.h>

#define URING_MT    "io.uring"
#define URING_IO_MT "io.uring.io"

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
    struct io_uring_cqe *cqes;
    // number of cancel requests whose own completion has not been removed
    unsigned ncancel;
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
 */
void ring_push_sqe(ring_t *r);

/**
 * @brief Queue a request to cancel the operation that has the user_data.
 *
 * The completion of the request itself is never visible to the caller. It is
 * identified by a user_data of 0, so operations must not use that value.
 *
 * @return 0 on success. If there is no space, -1 with errno set.
 */
int ring_cancel(ring_t *r, uint64_t user_data);

/**
 * @brief Submit the queued operations and wait for a completion.
 *
 * It does not wait if there is a completion already.
 *
 * @param[in] sec Timeout in seconds. It waits forever if the value is negative.
 * @return Number of completions that ring_peek_cqe() can return. It is 0 if the
 *         timeout expired or a signal interrupted the wait. On failure, -1 with
 *         errno set.
 */
int ring_wait(ring_t *r, double sec);

/**
 * @brief Get the oldest completion without removing it.
 *
 * @return NULL if there is no completion.
 */
const struct io_uring_cqe *ring_peek_cqe(ring_t *r);

/**
 * @brief Remove the completion returned by ring_peek_cqe().
 */
void ring_pop_cqe(ring_t *r);

typedef struct {
    ring_t ring;
    // number of operations not yet returned to the user
    int npending;
} uring_t;

typedef struct {
    uring_t *ur;
    // reference in the table of the ur while an operation is pending, otherwise
    // LUA_NOREF
    int ref;
    // name of the last operation, used for error objects
    const char *op;
} uring_io_t;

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

#endif
