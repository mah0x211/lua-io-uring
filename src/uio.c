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
#include <fcntl.h>
#include <stdint.h>
#include <sys/socket.h>
// depmods
#include <lua_errno.h>

// indexes in the table of the uring.io
#define ENV_URING 1
#define ENV_UDATA 2

static int push_error(lua_State *L, int err, const char *op)
{
    lua_pushboolean(L, 0);
    lua_errno_new(L, err, op);
    return 2;
}

/**
 * @brief Queue the operation described by the sqe.
 *
 * It keeps the uring.io at the index 1 referenced until the operation is
 * consumed.
 */
static int submit_op(lua_State *L, uring_io_t *uio,
                     const struct io_uring_sqe *desc, const char *op)
{
    struct io_uring_sqe *sqe = ring_get_sqe(&uio->ur->ring);

    if (!sqe) {
        return push_error(L, errno, op);
    }
    *sqe           = *desc;
    sqe->user_data = (uintptr_t)uio;

    // this may throw an error, so do it before queueing the operation
    uring_getenv(L, 1);
    lua_rawgeti(L, -1, ENV_URING);
    uring_getenv(L, -1);
    lua_pushvalue(L, 1);
    uio->ref = luaL_ref(L, -2);
    uio->op  = op;

    ring_push_sqe(&uio->ur->ring);
    uio->ur->npending++;
    lua_pushboolean(L, 1);
    return 1;
}

static int prep_accept_lua(lua_State *L)
{
    uring_io_t *uio = luaL_checkudata(L, 1, URING_IO_MT);
    int fd          = (int)luaL_checkinteger(L, 2);
    int flg         = 0;

    if (uio->ref != LUA_NOREF) {
        return push_error(L, EINPROGRESS, "accept");
    }
    flg = fcntl(fd, F_GETFL);
    if (flg == -1) {
        return push_error(L, errno, "accept");
    }
    return submit_op(
        L, uio,
        &(struct io_uring_sqe){
            .opcode = IORING_OP_ACCEPT,
            .fd     = fd,
            .accept_flags =
                SOCK_CLOEXEC | ((flg & O_NONBLOCK) ? SOCK_NONBLOCK : 0),
        },
        "accept");
}

static int cancel_lua(lua_State *L)
{
    uring_io_t *uio = luaL_checkudata(L, 1, URING_IO_MT);

    if (uio->ref == LUA_NOREF) {
        lua_pushboolean(L, 0);
        return 1;
    } else if (ring_cancel(&uio->ur->ring, (uintptr_t)uio) == -1) {
        return push_error(L, errno, "cancel");
    }
    lua_pushboolean(L, 1);
    return 1;
}

static int is_pending_lua(lua_State *L)
{
    uring_io_t *uio = luaL_checkudata(L, 1, URING_IO_MT);
    lua_pushboolean(L, uio->ref != LUA_NOREF);
    return 1;
}

static int udata_lua(lua_State *L)
{
    int narg = lua_gettop(L);

    luaL_checkudata(L, 1, URING_IO_MT);
    lua_settop(L, 2);
    uring_getenv(L, 1);
    lua_rawgeti(L, 3, ENV_UDATA);
    if (narg > 1) {
        lua_pushvalue(L, 2);
        lua_rawseti(L, 3, ENV_UDATA);
    }
    return 1;
}

static int tostring_lua(lua_State *L)
{
    lua_pushfstring(L, URING_IO_MT ": %p", lua_touserdata(L, 1));
    return 1;
}

int uring_io_consume_lua(lua_State *L)
{
    uring_t *ur                    = luaL_checkudata(L, 1, URING_MT);
    const struct io_uring_cqe *cqe = ring_peek_cqe(&ur->ring);
    uring_io_t *uio                = NULL;
    int nres                       = 3;

    if (!cqe) {
        lua_pushnil(L);
        return 1;
    }

    lua_settop(L, 1);
    uring_getenv(L, 1);
    uio = (uring_io_t *)(uintptr_t)cqe->user_data;
    lua_rawgeti(L, 2, uio->ref);
    uring_getenv(L, 3);
    lua_rawgeti(L, 4, ENV_UDATA);
    lua_remove(L, 4);
    if (cqe->res < 0) {
        lua_pushnil(L);
        lua_errno_new(L, -cqe->res, uio->op);
        nres = 4;
    } else {
        lua_pushinteger(L, cqe->res);
    }

    // nothing below throws an error, so the completion is never lost
    luaL_unref(L, 2, uio->ref);
    uio->ref = LUA_NOREF;
    ur->npending--;
    ring_pop_cqe(&ur->ring);
    return nres;
}

int uring_io_new_lua(lua_State *L)
{
    uring_t *ur     = luaL_checkudata(L, 1, URING_MT);
    uring_io_t *uio = NULL;

    lua_settop(L, 2);
    uio  = lua_newuserdata(L, sizeof(uring_io_t));
    *uio = (uring_io_t){
        .ur  = ur,
        .ref = LUA_NOREF,
    };
    lua_createtable(L, 2, 0);
    lua_pushvalue(L, 1);
    lua_rawseti(L, -2, ENV_URING);
    lua_pushvalue(L, 2);
    lua_rawseti(L, -2, ENV_UDATA);
    uring_setenv(L, -2);
    luaL_getmetatable(L, URING_IO_MT);
    lua_setmetatable(L, -2);
    return 1;
}

void uring_io_init(lua_State *L)
{
    struct luaL_Reg method[] = {
        {"cancel",      cancel_lua     },
        {"is_pending",  is_pending_lua },
        {"prep_accept", prep_accept_lua},
        {"udata",       udata_lua      },
        {NULL,          NULL           }
    };

    luaL_newmetatable(L, URING_IO_MT);
    lua_pushcfunction(L, tostring_lua);
    lua_setfield(L, -2, "__tostring");
    lua_newtable(L);
    for (struct luaL_Reg *ptr = method; ptr->name; ptr++) {
        lua_pushcfunction(L, ptr->func);
        lua_setfield(L, -2, ptr->name);
    }
    lua_setfield(L, -2, "__index");
    lua_pop(L, 1);
}
