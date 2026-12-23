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
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <sys/un.h>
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

// fd, port = listen( [nonblock [, backlog]] )
static int listen_lua(lua_State *L)
{
    int flg     = lua_toboolean(L, 1) ? SOCK_NONBLOCK : 0;
    int backlog = (int)luaL_optinteger(L, 2, SOMAXCONN);
    int fd      = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC | flg, 0);
    struct sockaddr_in addr = {
        .sin_family      = AF_INET,
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
    };
    socklen_t len = sizeof(addr);

    if (fd == -1 || bind(fd, (struct sockaddr *)&addr, len) == -1 ||
        listen(fd, backlog) == -1 ||
        getsockname(fd, (struct sockaddr *)&addr, &len) == -1) {
        return fail(L, fd, "listen");
    }
    lua_pushinteger(L, fd);
    lua_pushinteger(L, ntohs(addr.sin_port));
    return 2;
}

// fd = listen_unix( name, backlog ): the name is a pathname, or an abstract
// name starting with a NUL byte
static int listen_unix_lua(lua_State *L)
{
    size_t len              = 0;
    const char *name        = luaL_checklstring(L, 1, &len);
    int backlog             = (int)luaL_checkinteger(L, 2);
    int fd                  = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_un addr = {.sun_family = AF_UNIX};

    luaL_argcheck(L, len <= sizeof(addr.sun_path), 1, "too long");
    memcpy(addr.sun_path, name, len);
    if (fd == -1 ||
        bind(fd, (struct sockaddr *)&addr,
             (socklen_t)(offsetof(struct sockaddr_un, sun_path) + len)) == -1 ||
        listen(fd, backlog) == -1) {
        return fail(L, fd, "listen_unix");
    }
    lua_pushinteger(L, fd);
    return 1;
}

// fd = socket( family [, nonblock] ): create a stream socket
static int socket_lua(lua_State *L)
{
    static const char *const names[] = {"inet", "inet6", "unix", "netlink",
                                        NULL};
    static const int families[]      = {AF_INET, AF_INET6, AF_UNIX, AF_NETLINK};
    int family = families[luaL_checkoption(L, 1, NULL, names)];
    int flg    = lua_toboolean(L, 2) ? SOCK_NONBLOCK : 0;
    int type   = (family == AF_NETLINK) ? SOCK_RAW : SOCK_STREAM;
    int fd     = socket(family, type | SOCK_CLOEXEC | flg, 0);

    if (fd == -1) {
        return fail(L, -1, "socket");
    }
    lua_pushinteger(L, fd);
    return 1;
}

// name = bound_device( fd ): name of the interface that the socket is bound to
static int bound_device_lua(lua_State *L)
{
    char name[IFNAMSIZ] = {0};
    socklen_t len       = sizeof(name);

    if (getsockopt((int)luaL_checkinteger(L, 1), SOL_SOCKET, SO_BINDTODEVICE,
                   name, &len) == -1) {
        return fail(L, -1, "bound_device");
    }
    lua_pushstring(L, name);
    return 1;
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

// fd1, fd2 = dgram(): create a connected pair of datagram sockets
static int dgram_lua(lua_State *L)
{
    int fds[2] = {0};

    if (socketpair(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0, fds) == -1) {
        return fail(L, -1, "socketpair");
    }
    lua_pushinteger(L, fds[0]);
    lua_pushinteger(L, fds[1]);
    return 2;
}

// send( fd, str ): send the string, which can be empty, at once
static int send_lua(lua_State *L)
{
    int fd          = (int)luaL_checkinteger(L, 1);
    size_t len      = 0;
    const char *str = luaL_checklstring(L, 2, &len);

    if (send(fd, str, len, MSG_NOSIGNAL) != (ssize_t)len) {
        return fail(L, -1, "send");
    }
    return 0;
}

// mkfifo( path ): create a named pipe
static int mkfifo_lua(lua_State *L)
{
    if (mkfifo(luaL_checkstring(L, 1), 0600) == -1) {
        return fail(L, -1, "mkfifo");
    }
    return 0;
}

// mask = umask( mask ): set the umask, and return the previous one
static int umask_lua(lua_State *L)
{
    lua_pushinteger(L, umask((mode_t)luaL_checkinteger(L, 1)));
    return 1;
}

// inject_error( name, errno ): make a function of io_uring always fail in this
// process. it cannot be undone.
//  - submit: submission of operations
//  - sync_cancel: cancellation of all operations, added in Linux 6.0
static int inject_error_lua(lua_State *L)
{
    static const char *const names[] = {"submit", "sync_cancel", NULL};
    int is_submit                    = !luaL_checkoption(L, 1, NULL, names);
    unsigned err                     = (unsigned)luaL_checkinteger(L, 2);
    // compare the lower half of the second argument, which is the number of
    // operations to submit or the opcode
    unsigned offset                  = offsetof(struct seccomp_data, args[1]);
#if __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    offset += sizeof(uint32_t);
#endif
    struct sock_filter filter[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K,
                 is_submit ? __NR_io_uring_enter : __NR_io_uring_register, 0,
                 3),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offset),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, is_submit ? 0 : 24,
                 is_submit ? 1 : 0, is_submit ? 0 : 1),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | err),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
    };
    struct sock_fprog prog = {
        .len    = sizeof(filter) / sizeof(filter[0]),
        .filter = filter,
    };

    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == -1 ||
        prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog) == -1) {
        return fail(L, -1, "prctl");
    }
    return 0;
}

LUALIB_API int luaopen_testsock(lua_State *L)
{
    struct luaL_Reg func[] = {
        {"alarm",        alarm_lua       },
        {"bound_device", bound_device_lua},
        {"connect",      connect_lua     },
        {"dgram",        dgram_lua       },
        {"fileno",       fileno_lua      },
        {"getflags",     getflags_lua    },
        {"inject_error", inject_error_lua},
        {"is_closed",    is_closed_lua   },
        {"listen",       listen_lua      },
        {"listen_unix",  listen_unix_lua },
        {"mkfifo",       mkfifo_lua      },
        {"send",         send_lua        },
        {"socket",       socket_lua      },
        {"umask",        umask_lua       },
        {NULL,           NULL            }
    };

    lua_newtable(L);
    for (struct luaL_Reg *ptr = func; ptr->name; ptr++) {
        lua_pushcfunction(L, ptr->func);
        lua_setfield(L, -2, ptr->name);
    }
    lua_pushinteger(L, MSG_DONTWAIT);
    lua_setfield(L, -2, "MSG_DONTWAIT");
    lua_pushinteger(L, MSG_PEEK);
    lua_setfield(L, -2, "MSG_PEEK");
    lua_pushinteger(L, MSG_TRUNC);
    lua_setfield(L, -2, "MSG_TRUNC");
    lua_pushinteger(L, MSG_WAITALL);
    lua_setfield(L, -2, "MSG_WAITALL");
    lua_pushinteger(L, MSG_ZEROCOPY);
    lua_setfield(L, -2, "MSG_ZEROCOPY");
    return 1;
}
