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

// Socket functions used only by the tests.

#define _GNU_SOURCE
// system
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
// lualib
#include <lauxlib.h>
#include <lualib.h>

static int fail(lua_State *L, int fd, const char *op)
{
    int err = errno;
    if (fd != -1) {
        close(fd);
    }
    return luaL_error(L, "%s: %s", op, strerror(err));
}

// fd, port = listen( [nonblock] )
static int listen_lua(lua_State *L)
{
    int flg = lua_toboolean(L, 1) ? SOCK_NONBLOCK : 0;
    int fd  = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC | flg, 0);
    struct sockaddr_in addr = {
        .sin_family      = AF_INET,
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
    };
    socklen_t len = sizeof(addr);

    if (fd == -1 || bind(fd, (struct sockaddr *)&addr, len) == -1 ||
        listen(fd, SOMAXCONN) == -1 ||
        getsockname(fd, (struct sockaddr *)&addr, &len) == -1) {
        return fail(L, fd, "listen");
    }
    lua_pushinteger(L, fd);
    lua_pushinteger(L, ntohs(addr.sin_port));
    return 2;
}

// fd = connect( port )
static int connect_lua(lua_State *L)
{
    struct sockaddr_in addr = {
        .sin_family      = AF_INET,
        .sin_port        = htons((uint16_t)luaL_checkinteger(L, 1)),
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
    };
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);

    if (fd == -1 || connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == -1) {
        return fail(L, fd, "connect");
    }
    lua_pushinteger(L, fd);
    return 1;
}

// ok = is_closed( fd, msec ): wait until the peer closes the connection
static int is_closed_lua(lua_State *L)
{
    struct pollfd pfd = {
        .fd     = (int)luaL_checkinteger(L, 1),
        .events = POLLIN,
    };
    int rc = poll(&pfd, 1, (int)luaL_checkinteger(L, 2));
    char c = 0;

    if (rc == -1) {
        return fail(L, -1, "poll");
    }
    lua_pushboolean(L, rc == 1 && recv(pfd.fd, &c, 1, MSG_DONTWAIT) <= 0);
    return 1;
}

// fd = fileno( file )
static int fileno_lua(lua_State *L)
{
    // the first member of the file object is a pointer to the FILE in all
    // versions of Lua
    FILE **fp = luaL_checkudata(L, 1, LUA_FILEHANDLE);
    lua_pushinteger(L, fileno(*fp));
    return 1;
}

// cloexec, nonblock = getflags( fd )
static int getflags_lua(lua_State *L)
{
    int fd   = (int)luaL_checkinteger(L, 1);
    int fdfl = fcntl(fd, F_GETFD);
    int fl   = fcntl(fd, F_GETFL);

    if (fdfl == -1 || fl == -1) {
        return fail(L, -1, "fcntl");
    }
    lua_pushboolean(L, fdfl & FD_CLOEXEC);
    lua_pushboolean(L, fl & O_NONBLOCK);
    return 2;
}

static void on_alarm(int signo)
{
    (void)signo;
}

// alarm( msec ): interrupt a system call after the msec
static int alarm_lua(lua_State *L)
{
    lua_Integer msec     = luaL_checkinteger(L, 1);
    struct sigaction act = {.sa_handler = on_alarm};
    struct itimerval it  = {
        .it_value = {.tv_sec = msec / 1000, .tv_usec = (msec % 1000) * 1000},
    };

    if (sigaction(SIGALRM, &act, NULL) == -1 ||
        setitimer(ITIMER_REAL, &it, NULL) == -1) {
        return fail(L, -1, "alarm");
    }
    return 0;
}

LUALIB_API int luaopen_testsock(lua_State *L)
{
    struct luaL_Reg func[] = {
        {"alarm",     alarm_lua    },
        {"connect",   connect_lua  },
        {"fileno",    fileno_lua   },
        {"getflags",  getflags_lua },
        {"is_closed", is_closed_lua},
        {"listen",    listen_lua   },
        {NULL,        NULL         }
    };

    lua_newtable(L);
    for (struct luaL_Reg *ptr = func; ptr->name; ptr++) {
        lua_pushcfunction(L, ptr->func);
        lua_setfield(L, -2, ptr->name);
    }
    return 1;
}
