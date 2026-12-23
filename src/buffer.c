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
#include <stddef.h>
#include <stdint.h>
#include <string.h>
// depmods
#include <lua_errno.h>

static int push_error(lua_State *L, int err, const char *op)
{
    lua_pushnil(L);
    lua_errno_new(L, err, op);
    return 2;
}

/**
 * @brief Release the reference to the string of the iov[nth].
 *
 * The buffer must be at the index idx. This never throws an error.
 */
static void release_string(lua_State *L, int idx, int nth)
{
    uring_getenv(L, idx);
    lua_pushnil(L);
    lua_rawseti(L, -2, nth + 1);
    lua_pop(L, 1);
}

/**
 * @brief Make the whole capacity contiguous if the buffer is empty.
 */
static void rewind_ring(uring_buf_t *buf)
{
    zring_t *rb = &buf->u.ring.rb;

    // while an operation is adding data, the kernel writes to the memory at the
    // current position. the data being taken by an operation is not removed
    // until it finishes, so the buffer is not empty in that case.
    if (!rb->count && !buf->adding) {
        zring_init(rb, rb->mem, rb->cap);
    }
}

int uring_buf_get_space(uring_buf_t *buf, struct iovec *space)
{
    if (buf->readonly) {
        return EPERM;
    } else if (buf->adding) {
        return EINPROGRESS;
    }
    space->iov_base = zring_space(&buf->u.ring.rb, &space->iov_len);
    return space->iov_base ? 0 : ENOBUFS;
}

void uring_buf_end_add(uring_buf_t *buf, size_t n)
{
    zring_commit(&buf->u.ring.rb, n);
    buf->adding = 0;
    rewind_ring(buf);
}

static size_t get_length(const uring_buf_t *buf)
{
    return buf->readonly ? buf->u.strs.len : buf->u.ring.rb.count;
}

int uring_buf_get_data(uring_buf_t *buf, struct iovec *data)
{
    if (buf->taking) {
        return EINPROGRESS;
    } else if (!get_length(buf)) {
        return ENODATA;
    } else if (buf->readonly) {
        *data = buf->u.strs.iov[buf->u.strs.cur];
    } else {
        data->iov_base = zring_data(&buf->u.ring.rb, &data->iov_len);
    }
    return 0;
}

int uring_buf_get_regions(uring_buf_t *buf, size_t count, struct iovec *iov,
                          int max)
{
    struct iovec ring[2]    = {{0}};
    const struct iovec *src = ring;
    int n                   = 0;

    if (count > get_length(buf)) {
        count = get_length(buf);
    }
    if (buf->readonly) {
        src = &buf->u.strs.iov[buf->u.strs.cur];
    } else {
        // the data that does not fit at the end of the memory continues from
        // the beginning of it
        ring[0].iov_base = zring_data(&buf->u.ring.rb, &ring[0].iov_len);
        ring[1].iov_base = buf->u.ring.rb.mem;
        ring[1].iov_len  = get_length(buf) - ring[0].iov_len;
    }

    for (; count && n < max; n++) {
        size_t len = src[n].iov_len < count ? src[n].iov_len : count;
        if (iov) {
            iov[n] = (struct iovec){
                .iov_base = src[n].iov_base,
                .iov_len  = len,
            };
        }
        count -= len;
    }
    return n;
}

void uring_buf_end_take(uring_buf_t *buf)
{
    buf->taking = 0;
}

void uring_buf_remove(lua_State *L, int idx, size_t n)
{
    uring_buf_t *buf = lua_touserdata(L, idx);
    zring_t *rb      = &buf->u.ring.rb;

    if (buf->readonly) {
        buf->u.strs.len -= n;
        while (n) {
            struct iovec *iov = &buf->u.strs.iov[buf->u.strs.cur];

            if (n < iov->iov_len) {
                iov->iov_base = (char *)iov->iov_base + n;
                iov->iov_len -= n;
                return;
            }
            // release the string as soon as it is no longer needed
            n -= iov->iov_len;
            release_string(L, idx, buf->u.strs.cur++);
        }
        return;
    }

    while (n) {
        size_t len = zring_data_size(rb);

        if (len > n) {
            len = n;
        }
        zring_consume(rb, len);
        n -= len;
    }
    rewind_ring(buf);
}

/**
 * @brief Push the first n bytes of the data as a string, without removing them.
 *
 * The n must not exceed the size of the data.
 */
static void push_data(lua_State *L, uring_buf_t *buf, size_t n)
{
    struct iovec wrapped[2] = {0};
    struct iovec *iov       = wrapped;
    int npart               = 0;

    if (buf->readonly) {
        iov = &buf->u.strs.iov[buf->u.strs.cur];
    } else {
        zring_t *rb     = &buf->u.ring.rb;
        iov[0].iov_base = zring_data(rb, &iov[0].iov_len);
        iov[1].iov_base = rb->mem;
        iov[1].iov_len  = rb->count - iov[0].iov_len;
    }

    do {
        size_t len = (iov->iov_len < n) ? iov->iov_len : n;

        luaL_checkstack(L, 1, "too many strings");
        lua_pushlstring(L, iov->iov_base, len);
        npart++;
        iov++;
        n -= len;
    } while (n);
    lua_concat(L, npart);
}

static int read_lua(lua_State *L)
{
    uring_buf_t *buf = luaL_checkudata(L, 1, URING_BUF_MT);
    size_t len       = get_length(buf);
    size_t n         = len;

    if (!lua_isnoneornil(L, 2)) {
        lua_Integer max = luaL_checkinteger(L, 2);
        luaL_argcheck(L, max >= 0, 2, "must not be negative");
        if ((uint64_t)max < n) {
            n = (size_t)max;
        }
    }
    if (buf->taking) {
        return push_error(L, EINPROGRESS, "read");
    } else if (!len) {
        lua_pushnil(L);
        return 1;
    }
    // this may throw an error, so remove the data after it
    push_data(L, buf, n);
    uring_buf_remove(L, 1, n);
    return 1;
}

static int write_lua(lua_State *L)
{
    uring_buf_t *buf = luaL_checkudata(L, 1, URING_BUF_MT);
    size_t len       = 0;
    const char *str  = luaL_checklstring(L, 2, &len);
    size_t written   = 0;

    if (buf->readonly) {
        return push_error(L, EPERM, "write");
    } else if (buf->adding) {
        return push_error(L, EINPROGRESS, "write");
    }
    // the space consists of up to two regions
    while (written < len) {
        size_t n  = 0;
        void *mem = zring_space(&buf->u.ring.rb, &n);

        if (!mem) {
            break;
        } else if (n > len - written) {
            n = len - written;
        }
        memcpy(mem, str + written, n);
        zring_commit(&buf->u.ring.rb, n);
        written += n;
    }
    lua_pushinteger(L, (lua_Integer)written);
    return 1;
}

static int space_lua(lua_State *L)
{
    uring_buf_t *buf = luaL_checkudata(L, 1, URING_BUF_MT);
    size_t n         = 0;

    if (!buf->readonly) {
        n = buf->u.ring.rb.cap - buf->u.ring.rb.count;
    }
    lua_pushinteger(L, (lua_Integer)n);
    return 1;
}

static int clear_lua(lua_State *L)
{
    uring_buf_t *buf = luaL_checkudata(L, 1, URING_BUF_MT);

    if (buf->adding || buf->taking) {
        lua_pushboolean(L, 0);
        lua_errno_new(L, EINPROGRESS, "clear");
        return 2;
    }
    uring_buf_remove(L, 1, get_length(buf));
    lua_pushboolean(L, 1);
    return 1;
}

static int len_lua(lua_State *L)
{
    uring_buf_t *buf = luaL_checkudata(L, 1, URING_BUF_MT);
    lua_pushinteger(L, (lua_Integer)get_length(buf));
    return 1;
}

static int tostring_lua(lua_State *L)
{
    lua_pushfstring(L, URING_BUF_MT ": %p", lua_touserdata(L, 1));
    return 1;
}

/**
 * @brief Create a zero-filled buffer of the size, including its memory.
 *
 * The memory is a part of the userdata. If it were released by a finalizer, it
 * might be released before the uring that is still using it when both of them
 * are collected at the same time.
 */
static uring_buf_t *new_buffer(lua_State *L, size_t size)
{
    uring_buf_t *buf = NULL;

    // the part for the strings is smaller than that for the ring
    if (size < sizeof(uring_buf_t)) {
        size = sizeof(uring_buf_t);
    }
    buf  = lua_newuserdata(L, size);
    *buf = (uring_buf_t){0};
    luaL_getmetatable(L, URING_BUF_MT);
    lua_setmetatable(L, -2);
    return buf;
}

static int new_from_strings(lua_State *L, int narg)
{
    size_t size =
        offsetof(uring_buf_t, u.strs.iov) + (size_t)narg * sizeof(struct iovec);
    uring_buf_t *buf = NULL;

    for (int i = 1; i <= narg; i++) {
        luaL_checktype(L, i, LUA_TSTRING);
    }
    luaL_checkstack(L, 3, "too many strings");

    buf           = new_buffer(L, size);
    buf->readonly = 1;
    // the table keeps the strings referenced with the index of the iov plus 1
    lua_createtable(L, narg, 0);
    for (int i = 1; i <= narg; i++) {
        size_t len      = 0;
        const char *str = lua_tolstring(L, i, &len);

        if (len) {
            // the string is never written, because nothing can be added
            buf->u.strs.iov[buf->u.strs.niov++] = (struct iovec){
                .iov_base = (void *)str,
                .iov_len  = len,
            };
            buf->u.strs.len += len;
            lua_pushvalue(L, i);
            lua_rawseti(L, -2, buf->u.strs.niov);
        }
    }
    uring_setenv(L, -2);
    return 1;
}

int uring_buf_new_lua(lua_State *L)
{
    const size_t header = offsetof(uring_buf_t, u.ring.mem);
    int narg            = lua_gettop(L);
    int type            = lua_type(L, 1);
    lua_Integer size    = 0;
    uring_buf_t *buf    = NULL;

    if (type == LUA_TSTRING) {
        return new_from_strings(L, narg);
    }
    luaL_argcheck(L, type == LUA_TNUMBER, 1, "integer or string expected");
    size = luaL_checkinteger(L, 1);
    luaL_argcheck(L, narg == 1, 2, "no argument expected after the size");
    if (size < 1 || (uint64_t)size > SIZE_MAX - header) {
        return push_error(L, EINVAL, "new_buf");
    }
    buf = new_buffer(L, header + (size_t)size);
    zring_init(&buf->u.ring.rb, buf->u.ring.mem, (size_t)size);
    return 1;
}

void uring_buf_init(lua_State *L)
{
    struct luaL_Reg mmethod[] = {
        {"__len",      len_lua     },
        {"__tostring", tostring_lua},
        {NULL,         NULL        }
    };
    struct luaL_Reg method[] = {
        {"clear", clear_lua},
        {"read",  read_lua },
        {"space", space_lua},
        {"write", write_lua},
        {NULL,    NULL     }
    };

    luaL_newmetatable(L, URING_BUF_MT);
    for (struct luaL_Reg *ptr = mmethod; ptr->name; ptr++) {
        lua_pushcfunction(L, ptr->func);
        lua_setfield(L, -2, ptr->name);
    }
    lua_newtable(L);
    for (struct luaL_Reg *ptr = method; ptr->name; ptr++) {
        lua_pushcfunction(L, ptr->func);
        lua_setfield(L, -2, ptr->name);
    }
    lua_setfield(L, -2, "__index");
    lua_pop(L, 1);
}
