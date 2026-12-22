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
#include <limits.h>
// depmods
#include <lua_errno.h>

// default number of submission queue entries. the completion queue has twice as
// many entries.
#define DEFAULT_SQ_ENTRIES 256

static int wait_lua(lua_State *L)
{
    uring_t *ur = luaL_checkudata(L, 1, URING_MT);
    double sec  = luaL_optnumber(L, 2, -1);
    int n       = ring_wait(&ur->ring, sec);

    if (n == -1) {
        lua_pushnil(L);
        lua_errno_new(L, errno, "wait");
        return 2;
    }
    lua_pushinteger(L, n);
    return 1;
}

static int fd_lua(lua_State *L)
{
    uring_t *ur = luaL_checkudata(L, 1, URING_MT);
    lua_pushinteger(L, ur->ring.fd);
    return 1;
}

static int len_lua(lua_State *L)
{
    uring_t *ur = luaL_checkudata(L, 1, URING_MT);
    lua_pushinteger(L, ur->npending);
    return 1;
}

static int tostring_lua(lua_State *L)
{
    lua_pushfstring(L, URING_MT ": %p", lua_touserdata(L, 1));
    return 1;
}

static int gc_lua(lua_State *L)
{
    uring_t *ur = lua_touserdata(L, 1);
    ring_close(&ur->ring);
    return 0;
}

static int new_lua(lua_State *L)
{
    lua_Integer n    = luaL_optinteger(L, 1, DEFAULT_SQ_ENTRIES);
    // the kernel rejects 0, so use it for values that unsigned cannot represent
    unsigned entries = (n < 0 || n > INT_MAX) ? 0 : (unsigned)n;
    uring_t *ur      = lua_newuserdata(L, sizeof(uring_t));
    const char *op   = NULL;

    ur->npending = 0;
    // create the table for the pending operations before opening the ring, as
    // it may throw an error
    lua_newtable(L);
    uring_setenv(L, -2);
    op = ring_open(&ur->ring, entries);

    if (op) {
        lua_pushnil(L);
        lua_errno_new(L, errno, op);
        return 2;
    }
    luaL_getmetatable(L, URING_MT);
    lua_setmetatable(L, -2);
    return 1;
}

static int usable_lua(lua_State *L)
{
    ring_t r = {0};
    int ok   = 0;

    if (!ring_open(&r, DEFAULT_SQ_ENTRIES)) {
        ok = ring_has_required_ops(&r);
        ring_close(&r);
    }
    lua_pushboolean(L, ok);
    return 1;
}

LUALIB_API int luaopen_io_uring(lua_State *L)
{
    struct luaL_Reg mmethod[] = {
        {"__gc",       gc_lua      },
        {"__len",      len_lua     },
        {"__tostring", tostring_lua},
        {NULL,         NULL        }
    };
    struct luaL_Reg method[] = {
        {"consume", uring_io_consume_lua},
        {"fd",      fd_lua              },
        {"new_io",  uring_io_new_lua    },
        {"wait",    wait_lua            },
        {NULL,      NULL                }
    };

    lua_errno_loadlib(L);
    uring_io_init(L);

    // create metatable
    luaL_newmetatable(L, URING_MT);
    // metamethods
    for (struct luaL_Reg *ptr = mmethod; ptr->name; ptr++) {
        lua_pushcfunction(L, ptr->func);
        lua_setfield(L, -2, ptr->name);
    }
    // methods
    lua_newtable(L);
    for (struct luaL_Reg *ptr = method; ptr->name; ptr++) {
        lua_pushcfunction(L, ptr->func);
        lua_setfield(L, -2, ptr->name);
    }
    lua_setfield(L, -2, "__index");
    lua_pop(L, 1);

    // create table
    lua_newtable(L);
    lua_pushcfunction(L, new_lua);
    lua_setfield(L, -2, "new");
    lua_pushcfunction(L, usable_lua);
    lua_setfield(L, -2, "usable");
    return 1;
}
