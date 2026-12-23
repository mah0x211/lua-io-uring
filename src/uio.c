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
#include <limits.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
// depmods
#include <lua_errno.h>

// indexes in the table of the uring.io
#define ENV_URING 1
#define ENV_UDATA 2
#define ENV_MEM   3
#define ENV_VEC   4

// maximum number of regions that the kernel accepts for an operation
#define MAX_REGIONS 1024

// description of the regions to be written or sent by an operation
typedef struct {
    struct msghdr msg;
    struct iovec iov[];
} vec_t;

static int push_error(lua_State *L, int err, const char *op)
{
    lua_pushboolean(L, 0);
    lua_errno_new(L, err, op);
    return 2;
}

/**
 * @brief Return whether the operation takes data from two or more regions of
 *        the buffer.
 */
static int is_vectored(uint8_t opcode)
{
    return opcode == IORING_OP_WRITEV || opcode == IORING_OP_SENDMSG;
}

/**
 * @brief Return whether the operation takes data from the buffer.
 */
static int is_taking(uint8_t opcode)
{
    return opcode == IORING_OP_WRITE || opcode == IORING_OP_SEND ||
           is_vectored(opcode);
}

/**
 * @brief Return whether the operation uses a buffer.
 */
static int is_transfer(uint8_t opcode)
{
    return is_taking(opcode) || opcode == IORING_OP_READ ||
           opcode == IORING_OP_RECV;
}

/**
 * @brief Queue the operation described by the sqe.
 *
 * It keeps the uring.io at the index 1 and the value at the index mem_idx
 * referenced until the operation is consumed.
 *
 * @param[in] mem_idx Index of the value that holds the memory used by the
 *                    operation, or 0. If the operation transfers data, it must
 *                    be a buffer. If it is vectored, the vec_t must be at the
 *                    top of the stack.
 */
static int submit_op(lua_State *L, uring_io_t *uio,
                     const struct io_uring_sqe *desc, const char *op,
                     int mem_idx)
{
    struct io_uring_sqe *sqe = ring_get_sqe(&uio->ur->ring);
    int vec_idx              = lua_gettop(L);

    if (!sqe) {
        return push_error(L, errno, op);
    }
    *sqe           = *desc;
    sqe->user_data = (uintptr_t)uio;

    // this may throw an error, so do it before queueing the operation
    uring_getenv(L, 1);
    if (mem_idx) {
        lua_pushvalue(L, mem_idx);
        lua_rawseti(L, -2, ENV_MEM);
    }
    if (is_vectored(desc->opcode)) {
        lua_pushvalue(L, vec_idx);
        lua_rawseti(L, -2, ENV_VEC);
    }
    lua_rawgeti(L, -1, ENV_URING);
    uring_getenv(L, -1);
    lua_pushvalue(L, 1);
    uio->ref    = luaL_ref(L, -2);
    uio->op     = op;
    uio->opcode = desc->opcode;
    uio->has_fd =
        desc->opcode == IORING_OP_ACCEPT || desc->opcode == IORING_OP_OPENAT;
    uio->has_mem = mem_idx != 0;
    if (is_transfer(desc->opcode)) {
        uio->buf = lua_touserdata(L, mem_idx);
        if (is_taking(desc->opcode)) {
            uio->buf->taking = 1;
        } else {
            uio->buf->adding = 1;
        }
    }

    uio->pos = ring_push_sqe(&uio->ur->ring);
    uio->ur->npending++;
    lua_pushboolean(L, 1);
    return 1;
}

/**
 * @brief Check that the uring.io can run an operation.
 *
 * @return 0 if it can, otherwise an error number.
 */
static int check_usable(uring_io_t *uio)
{
    if (uio->discarded) {
        return EINVAL;
    }
    return (uio->ref == LUA_NOREF) ? 0 : EINPROGRESS;
}

static int prep_accept_lua(lua_State *L)
{
    uring_io_t *uio = luaL_checkudata(L, 1, URING_IO_MT);
    int fd          = (int)luaL_checkinteger(L, 2);
    int err         = check_usable(uio);
    int flg         = 0;

    if (err) {
        return push_error(L, err, "accept");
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
        "accept", 0);
}

static int prep_close_lua(lua_State *L)
{
    uring_io_t *uio = luaL_checkudata(L, 1, URING_IO_MT);
    int fd          = (int)luaL_checkinteger(L, 2);
    int err         = check_usable(uio);

    if (err) {
        return push_error(L, err, "close");
    }
    uio->fd = fd;
    return submit_op(L, uio,
                     &(struct io_uring_sqe){
                         .opcode = IORING_OP_CLOSE,
                         .fd     = fd,
                     },
                     "close", 0);
}

static int prep_connect_lua(lua_State *L)
{
    uring_io_t *uio  = luaL_checkudata(L, 1, URING_IO_MT);
    int fd           = (int)luaL_checkinteger(L, 2);
    size_t len       = 0;
    const char *str  = luaL_checklstring(L, 3, &len);
    int has_port     = !lua_isnoneornil(L, 4);
    lua_Integer port = has_port ? luaL_checkinteger(L, 4) : -1;
    int err          = check_usable(uio);
    int family       = 0;
    socklen_t optlen = sizeof(family);
    uring_addr_t addr;
    void *mem = NULL;

    if (err) {
        return push_error(L, err, "connect");
    } else if (has_port && (port < 0 || port > UINT16_MAX)) {
        return push_error(L, EINVAL, "connect");
    } else if (getsockopt(fd, SOL_SOCKET, SO_DOMAIN, &family, &optlen) == -1) {
        return push_error(L, errno, "connect");
    }
    err = uring_addr_parse(&addr, family, str, len, (int)port);
    if (err) {
        return push_error(L, err, "connect");
    }

    // the kernel reads the address when the operation is submitted or later
    lua_settop(L, 4);
    mem = lua_newuserdata(L, addr.len);
    memcpy(mem, &addr.u, addr.len);
    return submit_op(L, uio,
                     &(struct io_uring_sqe){
                         .opcode = IORING_OP_CONNECT,
                         .fd     = fd,
                         .addr   = (uintptr_t)mem,
                         .off    = addr.len,
                     },
                     "connect", 5);
}

/**
 * @brief Convert the mode string of the fopen(3).
 *
 * @return Flags of the open(2), or -1 if the string is invalid.
 */
static int parse_mode(const char *mode, size_t len)
{
    int flags  = 0;
    int access = O_WRONLY;

    switch (*mode) {
    case 'r':
        access = O_RDONLY;
        break;
    case 'w':
        flags = O_CREAT | O_TRUNC;
        break;
    case 'a':
        flags = O_CREAT | O_APPEND;
        break;
    default:
        return -1;
    }

    for (size_t i = 1; i < len; i++) {
        switch (mode[i]) {
        case '+':
            access = O_RDWR;
            break;
        case 'b':
        case 'e':
            // the close-on-exec flag is always set
            break;
        case 'x':
            if (flags & O_CREAT) {
                flags |= O_EXCL;
                break;
            }
            // fall through
        default:
            return -1;
        }
    }
    return flags | access;
}

static int prep_openat_lua(lua_State *L)
{
    uring_io_t *uio  = luaL_checkudata(L, 1, URING_IO_MT);
    size_t len       = 0;
    const char *path = luaL_checklstring(L, 2, &len);
    size_t modelen   = 0;
    const char *mode = luaL_optlstring(L, 3, "r", &modelen);
    lua_Integer perm = luaL_optinteger(L, 4, 0666);
    int dirfd        = (int)luaL_optinteger(L, 5, AT_FDCWD);
    int flags        = parse_mode(mode, modelen);
    int err          = check_usable(uio);

    if (err) {
        return push_error(L, err, "openat");
    } else if (flags == -1 || perm < 0 || perm > 07777 || strlen(path) != len) {
        return push_error(L, EINVAL, "openat");
    }
    return submit_op(
        L, uio,
        &(struct io_uring_sqe){
            .opcode     = IORING_OP_OPENAT,
            .fd         = dirfd,
            .addr       = (uintptr_t)path,
            .len        = (unsigned)perm,
            .open_flags = (unsigned)flags | O_CLOEXEC | O_LARGEFILE,
        },
        "openat", 2);
}

/**
 * @brief Submit an operation that takes data from the n regions of the buffer.
 *
 * The buffer must be at the index 3.
 *
 * @param[in] desc Operation for a single region.
 */
static int submit_vectored(lua_State *L, uring_io_t *uio,
                           const struct io_uring_sqe *desc, const char *op,
                           size_t count, int n)
{
    struct io_uring_sqe sqe = *desc;
    vec_t *vec =
        lua_newuserdata(L, sizeof(vec_t) + (size_t)n * sizeof(struct iovec));

    vec->msg = (struct msghdr){
        .msg_iov    = vec->iov,
        .msg_iovlen = (size_t)n,
    };
    uring_buf_get_regions(lua_touserdata(L, 3), count, vec->iov, n);
    if (desc->opcode == IORING_OP_SEND) {
        sqe.opcode = IORING_OP_SENDMSG;
        sqe.addr   = (uintptr_t)&vec->msg;
        sqe.len    = 1;
    } else {
        sqe.opcode = IORING_OP_WRITEV;
        sqe.addr   = (uintptr_t)vec->iov;
        sqe.len    = (unsigned)n;
    }
    return submit_op(L, uio, &sqe, op, 3);
}

/**
 * @brief Prepare an operation that transfers data between the fd and a buffer.
 *
 * The arguments are uio, fd, buf [, count [, opt]], and the opt is the offset
 * of the file or the flags for the socket.
 */
static int prep_transfer(lua_State *L, uint8_t opcode, const char *op)
{
    int is_socket     = opcode == IORING_OP_RECV || opcode == IORING_OP_SEND;
    uring_io_t *uio   = luaL_checkudata(L, 1, URING_IO_MT);
    int fd            = (int)luaL_checkinteger(L, 2);
    uring_buf_t *buf  = luaL_checkudata(L, 3, URING_BUF_MT);
    lua_Integer count = luaL_optinteger(L, 4, INT_MAX);
    lua_Integer opt   = luaL_optinteger(L, 5, is_socket ? 0 : -1);
    int err           = check_usable(uio);
    struct iovec iov  = {0};
    int nregion       = 1;
    struct io_uring_sqe desc;

    if (err) {
        return push_error(L, err, op);
    } else if (count < 1) {
        // a result of 0 means the end of file, so 0 bytes cannot be requested
        return push_error(L, EINVAL, op);
    } else if (opcode == IORING_OP_RECV && (opt & MSG_TRUNC)) {
        // the result may be greater than the number of bytes stored in the
        // buffer. a TCP socket even discards the data without storing it.
        return push_error(L, EOPNOTSUPP, op);
    } else if (opcode == IORING_OP_SEND && (opt & MSG_ZEROCOPY)) {
        // the kernel may refer to the memory of the buffer even after the
        // operation is completed
        return push_error(L, EOPNOTSUPP, op);
    }
    err = is_taking(opcode) ? uring_buf_get_data(buf, &iov) :
                              uring_buf_get_space(buf, &iov);
    if (err) {
        return push_error(L, err, op);
    }
    if (count > INT_MAX) {
        count = INT_MAX;
    }
    if (is_taking(opcode)) {
        nregion = uring_buf_get_regions(buf, (size_t)count, NULL, MAX_REGIONS);
    }
    if (nregion == 1 && (size_t)count > iov.iov_len) {
        count = (lua_Integer)iov.iov_len;
    }
    if (opcode == IORING_OP_SEND) {
        // older kernels such as Linux 5.11 raise SIGPIPE without this
        opt |= MSG_NOSIGNAL;
    }
    desc = (struct io_uring_sqe){
        .opcode    = opcode,
        .fd        = fd,
        .addr      = (uintptr_t)iov.iov_base,
        .len       = (unsigned)count,
        .off       = is_socket ? 0 : (uint64_t)opt,
        .msg_flags = is_socket ? (uint32_t)opt : 0,
    };
    if (nregion > 1) {
        return submit_vectored(L, uio, &desc, op, (size_t)count, nregion);
    }
    return submit_op(L, uio, &desc, op, 3);
}

static int prep_read_lua(lua_State *L)
{
    return prep_transfer(L, IORING_OP_READ, "read");
}

static int prep_recv_lua(lua_State *L)
{
    return prep_transfer(L, IORING_OP_RECV, "recv");
}

static int prep_send_lua(lua_State *L)
{
    return prep_transfer(L, IORING_OP_SEND, "send");
}

static int prep_write_lua(lua_State *L)
{
    return prep_transfer(L, IORING_OP_WRITE, "write");
}

static int is_pending(uring_io_t *uio)
{
    return uio->ref != LUA_NOREF && !uio->discarded;
}

/**
 * @brief Make the buffer available again without changing its data.
 */
static void release_buf(uring_io_t *uio)
{
    if (is_taking(uio->opcode)) {
        uring_buf_end_take(uio->buf);
    } else {
        uring_buf_end_add(uio->buf, 0);
    }
    uio->buf = NULL;
}

/**
 * @brief Abandon the pending operation.
 *
 * @return 0 on success. If it cannot be canceled, -1 with errno set.
 */
static int discard_op(uring_io_t *uio)
{
    uring_t *ur = uio->ur;

    if (uio->orphan) {
        uio->discarded = 1;
        ur->npending--;
        ur->norphan--;
        return 0;
    }

    if (uio->opcode == IORING_OP_CLOSE) {
        // let it run, otherwise the file descriptor would never be closed
    } else if (ring_nullify(&ur->ring, uio->pos, (uintptr_t)uio)) {
        uio->has_fd = 0;
        if (uio->buf) {
            // the kernel never uses the buffer
            release_buf(uio);
        }
    } else if (ring_cancel(&ur->ring, (uintptr_t)uio) == -1) {
        return -1;
    } else {
        // for the completion of the request itself
        ur->nhidden++;
    }
    uio->discarded = 1;
    ur->npending--;
    ur->nhidden++;
    return 0;
}

static int discard_lua(lua_State *L)
{
    uring_io_t *uio = luaL_checkudata(L, 1, URING_IO_MT);

    if (is_pending(uio) && discard_op(uio) == -1) {
        return push_error(L, errno, "discard");
    }
    lua_pushboolean(L, 1);
    return 1;
}

static int cancel_lua(lua_State *L)
{
    uring_io_t *uio = luaL_checkudata(L, 1, URING_IO_MT);

    if (!is_pending(uio)) {
        lua_pushboolean(L, 0);
        return 1;
    } else if (ring_cancel(&uio->ur->ring, (uintptr_t)uio) == -1) {
        return push_error(L, errno, "cancel");
    }
    uio->ur->nhidden++;
    lua_pushboolean(L, 1);
    return 1;
}

static int is_pending_lua(lua_State *L)
{
    uring_io_t *uio = luaL_checkudata(L, 1, URING_IO_MT);
    lua_pushboolean(L, is_pending(uio));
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

static uring_io_t *get_uio(const struct io_uring_cqe *cqe)
{
    return (uring_io_t *)(uintptr_t)cqe->user_data;
}

static int is_hidden(const struct io_uring_cqe *cqe)
{
    // the user_data of the cancel requests is 0
    return !cqe->user_data || get_uio(cqe)->discarded;
}

/**
 * @brief Release everything used by the operation, and the reference to the
 *        uring.io. This never throws an error.
 *
 * @param[in] res Result of the operation. If it is a number of bytes, they are
 *                added to or removed from the buffer.
 */
static void finish_op(lua_State *L, uring_io_t *uio, int res)
{
    int ref = uio->ref;

    uio->ref = LUA_NOREF;
    uring_getenv(L, 1);
    if (uio->has_mem) {
        uio->has_mem = 0;
        lua_rawgeti(L, -1, ref);
        uring_getenv(L, -1);
        if (uio->buf && res > 0 && !is_taking(uio->opcode)) {
            uring_buf_end_add(uio->buf, (size_t)res);
            uio->buf = NULL;
        } else if (uio->buf) {
            release_buf(uio);
            if (res > 0) {
                lua_rawgeti(L, -1, ENV_MEM);
                uring_buf_remove(L, lua_gettop(L), (size_t)res);
                lua_pop(L, 1);
            }
        }
        lua_pushnil(L);
        lua_rawseti(L, -2, ENV_MEM);
        if (is_vectored(uio->opcode)) {
            lua_pushnil(L);
            lua_rawseti(L, -2, ENV_VEC);
        }
        lua_pop(L, 2);
    }
    luaL_unref(L, -1, ref);
    lua_pop(L, 1);
}

static void pop_orphan(lua_State *L, uring_t *ur)
{
    uring_io_t *uio = ur->orphans;

    ur->orphans = uio->next;
    uio->next   = NULL;
    uio->orphan = 0;
    finish_op(L, uio, 0);
}

/**
 * @brief Handle the oldest completion without returning it to the user.
 */
static void drop_result(lua_State *L, uring_t *ur)
{
    const struct io_uring_cqe *cqe = ring_get_cqe(&ur->ring, 0);
    uring_io_t *uio                = get_uio(cqe);

    if (is_hidden(cqe)) {
        ur->nhidden--;
    } else {
        ur->npending--;
    }

    if (uio) {
        if (uio->has_fd && cqe->res >= 0) {
            close(cqe->res);
        } else if (uio->opcode == IORING_OP_CLOSE && cqe->res == -ECANCELED) {
            // the file descriptor is still open
            close(uio->fd);
        }
        finish_op(L, uio, 0);
    }
    ring_pop_cqe(&ur->ring);
}

/**
 * @brief Handle the hidden completions at the head of the queue, and the
 *        discarded orphans at the head of the list.
 *
 * @return Number of the remaining completions.
 */
static unsigned skip_hidden(lua_State *L, uring_t *ur)
{
    unsigned n = ring_count(&ur->ring);

    while (ur->orphans && ur->orphans->discarded) {
        pop_orphan(L, ur);
    }
    while (n && ur->nhidden && is_hidden(ring_get_cqe(&ur->ring, 0))) {
        drop_result(L, ur);
        n--;
    }
    return n;
}

unsigned uring_count_results(lua_State *L, uring_t *ur)
{
    unsigned n = skip_hidden(L, ur);

    if (ur->nhidden) {
        for (unsigned i = n; i > 0; i--) {
            if (is_hidden(ring_get_cqe(&ur->ring, i - 1))) {
                n--;
            }
        }
    }
    return n + ur->norphan;
}

void uring_orphan_all(lua_State *L, uring_t *ur)
{
    lua_settop(L, 1);
    uring_getenv(L, 1);
    lua_pushnil(L);
    while (lua_next(L, 2)) {
        // the table also contains integers managed by the luaL_ref
        uring_io_t *uio = lua_touserdata(L, -1);
        if (uio && !uio->orphan) {
            uio->orphan = 1;
            uio->next   = ur->orphans;
            ur->orphans = uio;
            ur->norphan += !uio->discarded;
        }
        lua_pop(L, 1);
    }
    lua_settop(L, 1);
}

/**
 * @return 0 on success. If an operation cannot be discarded, -1 with errno set.
 */
static int discard_pending(lua_State *L, uring_t *ur)
{
    int rc = 0;

    uring_getenv(L, 1);
    lua_pushnil(L);
    while (ur->npending && lua_next(L, -2)) {
        // the table also contains integers managed by the luaL_ref
        uring_io_t *uio = lua_touserdata(L, -1);
        if (uio && is_pending(uio) && discard_op(uio) == -1) {
            rc = -1;
            break;
        }
        lua_pop(L, 1);
    }
    lua_settop(L, 1);
    return rc;
}

/**
 * @brief Discard the operations that have not been submitted.
 */
static void discard_queued(uring_t *ur)
{
    unsigned n = ring_count_queued(&ur->ring);

    for (unsigned i = 0; i < n; i++) {
        const struct io_uring_sqe *sqe = ring_get_queued_sqe(&ur->ring, i);
        uring_io_t *uio = (uring_io_t *)(uintptr_t)sqe->user_data;

        // the user_data of the cancel requests is 0
        if (uio && !uio->discarded) {
            // this only replaces the entry, so it never fails
            discard_op(uio);
        }
        if (uio && uio->opcode == IORING_OP_CLOSE &&
            ring_nullify(&ur->ring, uio->pos, (uintptr_t)uio)) {
            // the queue may not be submitted any more
            close(uio->fd);
        }
    }
}

/**
 * @return 0 on success. If some operations cannot be canceled now, -1.
 */
static int cancel_all(lua_State *L, uring_t *ur)
{
    if (!discard_pending(L, ur) && !ring_submit(&ur->ring)) {
        return 0;
    }
    // the kernel cannot allocate memory for the requests. this does not need
    // it, but takes much longer if there are a lot of operations.
    return ring_cancel_all(&ur->ring);
}

int uring_discard_all(lua_State *L, uring_t *ur)
{
    // the kernel fails to submit a request if it cannot allocate memory. give
    // up if this continues for about a second.
    enum {
        MAX_RETRY = 100
    };
    ring_t *r = &ur->ring;

    lua_settop(L, 1);
    // do this first, because the others may submit the queued operations
    discard_queued(ur);
    for (int nretry = 0; nretry < MAX_RETRY;) {
        int rc = 0;

        while (ring_count(r)) {
            drop_result(L, ur);
        }
        // the kernel does not know the entries that remain in the queue, and
        // never returns the lost completions
        if ((unsigned)ur->npending + ur->nhidden <=
            ring_count_queued(r) + ring_count_lost(r)) {
            return 0;
        }

        rc     = cancel_all(L, ur);
        nretry = (rc == -1) ? nretry + 1 : 0;
        if (ring_wait_only(r, (rc == -1) ? 0.01 : 0.1) == -1 &&
            errno != ETIME && errno != EINTR && errno != EBADR) {
            return errno;
        }
    }
    // the kernel returns this error if it cannot allocate memory for a request
    return EAGAIN;
}

void uring_release_all(lua_State *L, uring_t *ur)
{
    uring_orphan_all(L, ur);
    while (ur->orphans) {
        pop_orphan(L, ur);
    }
    ur->npending = 0;
    ur->nhidden  = 0;
    ur->norphan  = 0;
}

/**
 * @brief Push the return values of the ur:consume().
 */
static int push_result(lua_State *L, uring_io_t *uio, int res)
{
    uring_getenv(L, 1);
    lua_rawgeti(L, -1, uio->ref);
    lua_replace(L, -2);
    uring_getenv(L, -1);
    lua_rawgeti(L, -1, ENV_UDATA);
    lua_replace(L, -2);
    if (res < 0) {
        lua_pushnil(L);
        lua_errno_new(L, -res, uio->op);
        return 4;
    }
    lua_pushinteger(L, res);
    return 3;
}

int uring_io_consume_lua(lua_State *L)
{
    uring_t *ur = luaL_checkudata(L, 1, URING_MT);
    unsigned n  = 0;
    int nres    = 0;

    lua_settop(L, 1);
    if (ur->ring.fd == -1) {
        lua_pushnil(L);
        return 1;
    }
    n = skip_hidden(L, ur);

    // an operation is released after the values are pushed, because pushing
    // them may throw an error
    if (ur->orphans) {
        nres = push_result(L, ur->orphans, -ECANCELED);
        ur->norphan--;
        pop_orphan(L, ur);
    } else if (n) {
        const struct io_uring_cqe *cqe = ring_get_cqe(&ur->ring, 0);
        uring_io_t *uio                = get_uio(cqe);
        int res                        = cqe->res;

        if (res == -EISCONN && uio->opcode == IORING_OP_CONNECT) {
            // the socket has already been connected
            res = 0;
        } else if (res <= -512 && res >= -516) {
            // the kernel returns an internal error number such as ERESTARTSYS
            // if the open is interrupted
            res = -EINTR;
        }
        nres = push_result(L, uio, res);
        finish_op(L, uio, res);
        ring_pop_cqe(&ur->ring);
    } else {
        lua_pushnil(L);
        return 1;
    }
    ur->npending--;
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
    lua_createtable(L, 3, 0);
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
        {"cancel",       cancel_lua      },
        {"discard",      discard_lua     },
        {"is_pending",   is_pending_lua  },
        {"prep_accept",  prep_accept_lua },
        {"prep_close",   prep_close_lua  },
        {"prep_connect", prep_connect_lua},
        {"prep_openat",  prep_openat_lua },
        {"prep_read",    prep_read_lua   },
        {"prep_recv",    prep_recv_lua   },
        {"prep_send",    prep_send_lua   },
        {"prep_write",   prep_write_lua  },
        {"udata",        udata_lua       },
        {NULL,           NULL            }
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
