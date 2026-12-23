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
#include <arpa/inet.h>
#include <errno.h>
#include <net/if.h>
#include <netinet/in.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>

/**
 * @brief Convert the name or the number of an interface.
 *
 * @return 0 on success, otherwise an error number.
 */
static int parse_scope(const char *str, uint32_t *scope)
{
    unsigned long long num = 0;
    char *end              = NULL;

    *scope = if_nametoindex(str);
    if (*scope) {
        return 0;
    } else if (*str < '0' || *str > '9') {
        return *str ? errno : EINVAL;
    }
    errno = 0;
    num   = strtoull(str, &end, 10);
    if (errno || *end || num > UINT32_MAX) {
        return ENODEV;
    }
    *scope = (uint32_t)num;
    return 0;
}

static int parse_inet6(const char *str, struct sockaddr_in6 *sin6)
{
    char addr[INET6_ADDRSTRLEN] = {0};
    const char *scope           = strchr(str, '%');

    if (scope) {
        size_t len = (size_t)(scope - str);
        if (len >= sizeof(addr)) {
            return EINVAL;
        }
        memcpy(addr, str, len);
        str = addr;
    }
    if (inet_pton(AF_INET6, str, &sin6->sin6_addr) != 1) {
        return EINVAL;
    }
    return scope ? parse_scope(scope + 1, &sin6->sin6_scope_id) : 0;
}

static int parse_unix(const char *str, size_t len, uring_addr_t *addr)
{
    // a pathname is terminated by a NUL byte, but an abstract name is not
    size_t addrlen = *str ? len + 1 : len;

    if (addrlen > sizeof(addr->u.sun.sun_path)) {
        return ENAMETOOLONG;
    } else if (*str && strlen(str) != len) {
        return EINVAL;
    }
    addr->u.sun.sun_family = AF_UNIX;
    memcpy(addr->u.sun.sun_path, str, addrlen);
    addr->len = offsetof(struct sockaddr_un, sun_path) + addrlen;
    return 0;
}

int uring_addr_parse(uring_addr_t *addr, int family, const char *str,
                     size_t len, int port)
{
    int is_unix = family == AF_UNIX;

    // an initializer may not clear the whole union
    memset(addr, 0, sizeof(*addr));
    if (!is_unix && family != AF_INET && family != AF_INET6) {
        return EAFNOSUPPORT;
    } else if (!len || is_unix != (port == -1)) {
        return EINVAL;
    } else if (is_unix) {
        return parse_unix(str, len, addr);
    } else if (strlen(str) != len) {
        return EINVAL;
    } else if (family == AF_INET6) {
        addr->u.sin6.sin6_family = AF_INET6;
        addr->u.sin6.sin6_port   = htons((uint16_t)port);
        addr->len                = sizeof(addr->u.sin6);
        return parse_inet6(str, &addr->u.sin6);
    }
    addr->u.sin.sin_family = AF_INET;
    addr->u.sin.sin_port   = htons((uint16_t)port);
    addr->len              = sizeof(addr->u.sin);
    return (inet_pton(AF_INET, str, &addr->u.sin.sin_addr) == 1) ? 0 : EINVAL;
}
