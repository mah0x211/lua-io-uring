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
// lualib
#include <lauxlib.h>

#define URING_MT "io.uring"

typedef struct {
    int fd;
    void *rings; // SQ ring and CQ ring, which share a single mapping
    size_t rings_size;
    struct io_uring_sqe *sqes;
    size_t sqes_size;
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

#endif
