# lua-io-uring

[![test](https://github.com/mah0x211/lua-io-uring/actions/workflows/test.yml/badge.svg)](https://github.com/mah0x211/lua-io-uring/actions/workflows/test.yml)
[![codecov](https://codecov.io/gh/mah0x211/lua-io-uring/branch/master/graph/badge.svg)](https://codecov.io/gh/mah0x211/lua-io-uring)

io_uring bindings for lua. it requires Linux 5.11 or later, and calls the io_uring system calls directly without liburing.

this module exposes the completion mechanism of io_uring: you submit an operation, the kernel executes it, and you receive its result. it is not a replacement for readiness notification modules such as [lua-epoll](https://github.com/mah0x211/lua-epoll).


## Installation

```
luarocks install io-uring
```


## Error Handling

the functions and methods return the `error` object created by https://github.com/mah0x211/lua-errno module.


## Usage

```lua
local uring = require('io.uring')
local ur = assert(uring.new())
local uio = assert(ur:new_io('stdin'))
local buf = assert(uring.new_buf(4096))

-- submit a read operation for the file descriptor 0 (stdin)
assert(uio:prep_read(0, buf))
-- wait until the operation is completed
assert(ur:wait())

local op, udata, n, err = ur:consume()
while op do
    if err then
        print(udata, 'error:', err)
    elseif n == 0 then
        print(udata, 'end of file')
    else
        print(udata, n, buf:read())
    end
    op, udata, n, err = ur:consume()
end
```

copy data from one descriptor to another through a single buffer, without creating a lua string.

```lua
local rio = assert(ur:new_io())
local wio = assert(ur:new_io())
local buf = assert(uring.new_buf(65536))
local eof = false

local function submit()
    if not eof and not rio:is_pending() and buf:space() > 0 then
        assert(rio:prep_read(infd, buf))
    end
    if not wio:is_pending() and #buf > 0 then
        assert(wio:prep_write(outfd, buf))
    end
end

submit()
while #ur > 0 do
    assert(ur:wait())
    local op, _, n, err = ur:consume()
    while op do
        assert(not err, err)
        if op == rio and n == 0 then
            eof = true
        end
        op, _, n, err = ur:consume()
    end
    submit()
end
```


## ok = uring.usable()

it returns `true` if the io_uring is usable. it checks at runtime that a ring can be created and that the kernel supports all operations this module uses, because io_uring may be disabled by the system configuration or by a container.

**Returns**

- `ok:boolean`: `true` if the io_uring is usable.


## ur, err = uring.new( [sqsize] )

create a new io_uring instance.

**NOTE:** it throws an error if this module was built on a platform that does not support io_uring. use the `uring.usable()` to check it beforehand.

**NOTE:** on Linux 5.11, the memory of the rings is counted against the `RLIMIT_MEMLOCK` limit of the user, and an `ENOMEM` error is returned if it exceeds the limit. the default size needs 32 KB, and a `sqsize` of `1024` needs 128 KB, which exceeds the limit of 64 KB used by some systems. in that case, raise the limit with `ulimit -l`. this does not apply to a process with the `CAP_IPC_LOCK` capability, nor to Linux 5.12 or later.

**Parameters**

- `sqsize:integer`: number of entries of the submission queue, from `1` to `32768`. the kernel rounds it up to a power of two, and creates a completion queue with twice as many entries. (default: `256`)
    - it does not limit the number of operations running at the same time. however, a small completion queue makes canceling an operation slower when many operations are running. half the number of connections expected per instance is a reasonable value.

**Returns**

- `ur:uring?`: io_uring instance, or `nil` if error occurred.
- `err:any`: error object.


## buf, err = uring.new_buf( size )
## buf, err = uring.new_buf( str [, ...] )

create a new `uring.buffer` instance.

**NOTE:** it throws an error if this module was built on a platform that does not support io_uring.

**Parameters**

- `size:integer`: capacity in bytes. it must be greater than `0`, and the capacity never changes.
- `str:string`, `...:string`: create a buffer that already contains the strings in order. the strings are referenced, not copied. the data can be taken from the buffer, but nothing can be added to it.
    - the reference to each string is released when all of its data has been taken, or by the `buf:clear()`.

**Returns**

- `buf:uring.buffer?`: `uring.buffer` instance, or `nil` if error occurred.
- `err:any`: error object. `EINVAL` if the `size` is less than `1`.


## Metamethods of io_uring instance

### __len

return the number of operations that have been submitted by the `prep_*` methods and not yet returned by the `ur:consume()`. operations discarded by the `uio:discard()` are not included.

### __tostring

return the string representation of the io_uring instance.

### __gc

do the same as the `ur:close()`. if that fails, the ring is closed anyway, and the buffers used by the operations are never released, because the kernel may still write to them.


## fd = ur:fd()

get the file descriptor of the ring. it becomes readable when there is a completed operation, so it can be registered with another event loop such as epoll.

**NOTE:** the file descriptor is owned by the instance, do not close it. it is changed by the `ur:renew()`.

**Returns**

- `fd:integer`: file descriptor.


## uio = ur:new_io( [udata] )

create a new `uring.io` instance.

**Parameters**

- `udata:any`: any value to associate with the instance.

**Returns**

- `uio:uring.io`: `uring.io` instance.


## n, err = ur:wait( [sec] )

submit the prepared operations, and wait until at least one operation is completed. if there are completed operations that have not been consumed, it returns immediately without discarding them.

**Parameters**

- `sec:number`: timeout in seconds. if the value is `nil` or `<0` then it waits forever. if the value is `0` then it submits operations and collects completions without waiting.

**Returns**

- `n:integer?`: the number of operations that can be consumed, or `nil` if error occurred. it is `0` if the timeout expired or the wait was interrupted by a signal.
- `err:any`: error object. it reports only a failure of the ring itself. a failure of an operation is returned by the `ur:consume()`.


## uio, udata, n, err = ur:consume()

take one completed operation. the `uio` can be used for the next operation after this method has returned it.

**Returns**

- `uio:uring.io?`: `uring.io` instance, or `nil` if there is no completed operation.
- `udata:any`: value associated with the `uio`.
- `n:integer?`: result of the operation as follows, or `nil` if the operation failed.
    - `prep_read`, `prep_recv`: number of bytes added to the buffer. `0` means the end of file, that the peer has closed the connection, or that an empty datagram was received.
    - `prep_write`, `prep_send`: number of bytes removed from the buffer. it may be less than requested.
    - `prep_accept`, `prep_openat`: new file descriptor.
    - `prep_connect`, `prep_close`: `0`.
- `err:any`: error object of the operation. it is `ECANCELED` if the operation was canceled, or `EINTR` if it was interrupted while a kernel thread was blocked by it.


## ok, err = ur:renew()

replace the ring held by the instance with a new one of the same size, after the process has been forked. it does nothing if it is called in the process that created the ring.

operations that had not been returned by the `ur:consume()` when the process was forked are not submitted again, because the parent process still owns them. in the child process, they are returned by the `ur:consume()` with the `ECANCELED` error.

if this method fails, the instance has no ring until this method succeeds. in the meantime, the `ur:wait()` and the `prep_*` methods return the `EBADF` error, and the `ur:consume()` returns `nil`.

**NOTE:** the ring is shared with the parent process until this method is called. in the child process, call this method before any other method, otherwise the operations of the parent process may be broken.

**NOTE:** if an accepted connection had not been returned by the `ur:consume()` when the process was forked, its file descriptor remains open in the child process as well. consume all completed operations before forking the process. a file descriptor passed to the `uio:prep_close()` also remains open in the child process unless it has been closed before forking.

**Returns**

- `ok:boolean`: `true` on success.
- `err:any`: error object.


## ok, err = ur:close()

discard all operations as with the `uio:discard()`, wait until the kernel has finished them, and close the ring. completed operations that have not been returned by the `ur:consume()` are discarded as well. to receive the results, call the `uio:cancel()` and consume all operations before calling this method. the file descriptors passed to the `uio:prep_close()` are always closed.

the buffers can be used again after this method returns `true`. the `ur:wait()`, `ur:renew()` and `prep_*` methods return the `EBADF` error, the `ur:consume()` returns `nil`, and the `ur:fd()` returns `-1`. it does nothing if the ring is already closed.

in a child process created by forking the process, it only closes the ring, because the operations belong to the parent process.

**Returns**

- `ok:boolean`: `true` on success.
- `err:any`: error object. the ring is not closed, because the kernel may still be using the buffers. call this method again to retry. `EAGAIN` means that the kernel has been unable to cancel the operations for about a second due to lack of memory.


## `uring.io` instance

`uring.io` instance runs one operation at a time. the `prep_*` methods can be called again after the previous operation has been returned by the `ur:consume()`. to run several operations at the same time, create an instance for each of them.

the instance, its buffer and other arguments are kept referenced until the operation is completed.

### Common return values of prep_* methods

- `ok:boolean`: `true` if the operation was accepted.
- `err:any`: error object. the operation is not submitted if any of the following errors is returned.
    - `EBUSY`: too many completed operations have not been consumed. call this method again after consuming them. this may occur on older kernels such as Linux 5.11.
    - `EINVAL`: the `uio` has been discarded by the `uio:discard()`, or an argument is invalid, for example the `count` is less than `1`.
    - `EINPROGRESS`: the `uio`, or the side of the buffer to be used, is in use by another operation.
    - `ENOBUFS`: there is no space in the buffer to read into.
    - `ENODATA`: there is no data in the buffer to write.
    - `EOPNOTSUPP`: the `flags` contain a flag that is not supported.
    - `EPERM`: the buffer to read into was created from strings.


## ok, err = uio:prep_read( fd, buf [, count [, offset]] )

read data from the file descriptor into the buffer.

**Parameters**

- `fd:integer`: file descriptor.
- `buf:uring.buffer`: buffer to read into.
- `count:integer`: maximum number of bytes to read. it must be greater than `0`. (default: contiguous space of the buffer)
- `offset:integer`: offset in bytes from the beginning of the file. if `-1`, the file position is used and updated. (default: `-1`)

**NOTE:** a file opened with `O_DIRECT` is not supported, because the memory of the buffer is not aligned.

**NOTE:** on Linux 5.14 or earlier, if the file descriptor is in non-blocking mode, the operation fails with the `EAGAIN` error when there is no data to read. use a file descriptor in blocking mode. the operation waits for data without blocking the calling thread in either mode.


## ok, err = uio:prep_write( fd, buf [, count [, offset]] )

write data in the buffer to the file descriptor. the written data is removed from the buffer on completion, so if some data remains, just call this method again.

**Parameters**

- `fd:integer`: file descriptor.
- `buf:uring.buffer`: buffer to write from.
- `count:integer`: maximum number of bytes to write. it must be greater than `0`. (default: all data of the buffer)
- `offset:integer`: same as `uio:prep_read()`.

**NOTE:** a file opened with `O_DIRECT` is not supported, because the memory of the buffer is not aligned.

**NOTE:** use the `uio:prep_send()` for sockets. this method raises `SIGPIPE` if the peer has closed the connection. it is also raised if the read end of a pipe has been closed.

**NOTE:** on Linux 5.14 or earlier, if the file descriptor is in non-blocking mode, the operation fails with the `EAGAIN` error when there is no space to write to. use a file descriptor in blocking mode. the operation waits for space without blocking the calling thread in either mode.


## ok, err = uio:prep_recv( fd, buf [, count [, flags]] )

receive data from the socket into the buffer. it waits for data even if the socket is in non-blocking mode, unless the `MSG_DONTWAIT` flag is set.

**Parameters**

- `fd:integer`: socket file descriptor.
- `buf:uring.buffer`: buffer to receive into.
- `count:integer`: maximum number of bytes to receive. it must be greater than `0`. (default: contiguous space of the buffer)
- `flags:integer`: `MSG_*` flags. the `MSG_TRUNC` is not supported, because the result would differ from the number of bytes added to the buffer. (default: `0`)

**NOTE:** as with `recv(2)`, a datagram that does not fit in the `count` or in the contiguous space is truncated, and message boundaries are not recorded in the buffer. to detect the truncation, make both of them at least 1 byte larger than the maximum size of the datagram. if the result exceeds the maximum size, the datagram may have been truncated.

**NOTE:** the operation may complete with less than the `count` even if the `MSG_WAITALL` flag is set, for example when it is canceled or on older kernels such as Linux 5.11.


## ok, err = uio:prep_send( fd, buf [, count [, flags]] )

send data in the buffer to the socket. the sent data is removed from the buffer on completion, so if some data remains, just call this method again. it never raises `SIGPIPE`, and waits for space even if the socket is in non-blocking mode, unless the `MSG_DONTWAIT` flag is set.

**Parameters**

- `fd:integer`: socket file descriptor.
- `buf:uring.buffer`: buffer to send from.
- `count:integer`: maximum number of bytes to send. it must be greater than `0`. (default: all data of the buffer)
- `flags:integer`: `MSG_*` flags. the `MSG_ZEROCOPY` is not supported, because the kernel may refer to the memory of the buffer even after the operation is completed. (default: `0`)

**NOTE:** on a datagram socket, one operation sends one datagram. a message is split into two or more datagrams only if the buffer was created from more than 1024 strings.

**NOTE:** the operation may complete with less than the `count` even if the `MSG_WAITALL` flag is set, for example when it is canceled or on older kernels such as Linux 5.11.


## ok, err = uio:prep_accept( fd )

accept a connection. as with the `acceptfd` method of [lua-net](https://github.com/mah0x211/lua-net), the close-on-exec flag is set on the new file descriptor, and it inherits the non-blocking mode of the `fd`.

**Parameters**

- `fd:integer`: file descriptor of the listening socket.

**NOTE:** the `ECONNABORTED` error means that the connection was closed before it was accepted. the listening socket is still usable, so call this method again. use `getpeername(2)` to get the peer address.

**NOTE:** if the listening socket is in non-blocking mode, the operation may fail with the `EAGAIN` error when other processes accept connections from the same socket. call this method again in that case. on Linux 5.17 or earlier, it always fails with this error if there is no connection to accept, so use a socket in blocking mode. the operation waits for a connection without blocking the calling thread in either mode.

### Stop accepting connections

to replace a server process without losing connections, cancel the operations by the `uio:cancel()`, and consume all of them before closing the listening socket and the ring. a connection accepted before the cancellation is returned by the `ur:consume()` as usual.

```lua
for _, uio in ipairs(acceptors) do
    local _, err = uio:cancel()
    assert(not err, err)
end

local function is_accepting()
    for _, uio in ipairs(acceptors) do
        if uio:is_pending() then
            return true
        end
    end
    return false
end

while is_accepting() do
    assert(ur:wait())
    local uio, udata, n, err = ur:consume()
    while uio do
        -- handle the result as usual, but do not call the prep_accept again
        handle(uio, udata, n, err)
        uio, udata, n, err = ur:consume()
    end
end
```

**NOTE:** the `uio:discard()` and `ur:close()` close a connection that has been accepted but not yet returned by the `ur:consume()`, so the client loses the connection. they never close the listening socket.

**NOTE:** closing the listening socket does not stop the pending operations. this process continues to accept connections until the operations are canceled, even if another process is listening on the same socket.


## ok, err = uio:prep_connect( fd, addr [, port] )

connect the socket to the address. it succeeds if the socket is already connected. the format of the `addr` is determined by the address family of the `fd`, and names are not resolved.

**Parameters**

- `fd:integer`: socket file descriptor.
- `addr:string`: numeric address for an IPv4 or IPv6 socket, or pathname for a unix domain socket. an IPv6 address can have a scope such as `fe80::1%eth0`, and a pathname starting with a NUL byte is an abstract socket name.
- `port:integer`: port number. it is required for an IPv4 or IPv6 socket, and must be `nil` for a unix domain socket.

in addition to the common errors, the following errors are returned without submitting the operation: `ENAMETOOLONG` if the pathname or the abstract socket name is too long, `ENODEV` if the interface of the scope does not exist, `EAFNOSUPPORT` if the address family of the `fd` is not supported, and `EBADF` or `ENOTSOCK` if the `fd` is not a socket.

**NOTE:** the connection may be established even after the operation is canceled, because the kernel does not stop connecting. close the file descriptor and create a new socket to connect again.

**NOTE:** the operation waits for the connection even if an IPv4 or IPv6 socket is in non-blocking mode. however, if a unix domain socket is in non-blocking mode, the operation fails with the `EAGAIN` error when the backlog of the listening socket is full, so use a socket in blocking mode. in that case, a kernel thread is blocked until the connection is queued.


## ok, err = uio:prep_openat( path [, mode [, perm [, dirfd]]] )

open the file. the close-on-exec flag is set on the new file descriptor.

**Parameters**

- `path:string`: path of the file.
- `mode:string`: mode string of `fopen(3)`. it starts with `r`, `w` or `a`, followed by any of `+` for reading and writing, `x` to fail if the file already exists, `b` and `e`. the `x` cannot be used with `r`, and the `b` and `e` have no effect. (default: `'r'`)
- `perm:integer`: permissions of a newly created file, from `0` to `07777` in octal. (default: `0666` in octal, modified by the umask)
- `dirfd:integer`: file descriptor of the directory that a relative path is based on. (default: current directory)

**NOTE:** the current directory, the `dirfd` and the umask are used when the operation runs after it is submitted, not when this method is called. do not change them or close the `dirfd` until the operation is completed.

**NOTE:** the operation may create or truncate the file even if it is canceled or discarded.

**NOTE:** opening a named pipe with the mode `r` may complete before the other end is opened, depending on the kernel. in that case, reading from it returns `0` as if it were the end of file. use the mode `r+` to wait for data.


## ok, err = uio:prep_close( fd )

close the file descriptor. to close it without waiting for the result, call the `uio:discard()` after this method.

**Parameters**

- `fd:integer`: file descriptor.

**NOTE:** do not use or close the file descriptor after calling this method, because another file may be opened with the same descriptor number.

**NOTE:** the file descriptor is still open only if the operation failed with the `ECANCELED` error. as with `close(2)`, it is no longer open after any other error, so do not close it again.

**NOTE:** the kernel keeps the file open until the other operations using it are finished. for example, a connection is not closed while an operation is waiting for data from it.


## ok = uio:is_pending()

return `true` from when an operation is accepted until it is returned by the `ur:consume()` or discarded by the `uio:discard()`.

**Returns**

- `ok:boolean`: `true` if the operation is pending.


## udata = uio:udata( [udata] )

get the associated value. if the argument is passed, even if it is `nil`, it replaces the value and returns the previous one.

**Parameters**

- `udata:any`: new value.

**Returns**

- `udata:any`: current value, or the previous value if replaced.


## ok, err = uio:cancel()

request cancellation of the pending operation. as with the `prep_*` methods, the request is submitted by the `ur:wait()`. the result of the operation is always returned by the `ur:consume()`: it is the `ECANCELED` error if canceled, or a normal result if the operation completed first.

**NOTE:** if a kernel thread is blocked by the operation, canceling it results in the `EINTR` error. it is returned as it is, because the same error also occurs without canceling, for example when the process is stopped by `SIGSTOP`.

**NOTE:** to close a file descriptor that is used by a pending operation, call this method and close the file descriptor after the `ur:consume()` has returned the operation. if it is closed earlier, the operation may run on another file that has been opened with the same descriptor number.

**Returns**

- `ok:boolean`: `true` if requested, or `false` if there is no pending operation or error occurred.
- `err:any`: error object. the operation is still pending. `EBUSY` means the same as that of the `prep_*` methods.


## ok, err = uio:discard()

abandon the pending operation when nobody will receive the result. it requests cancellation as with the `uio:cancel()`, and the `ur:consume()` never returns the operation. if a new file descriptor has already been created by the `prep_accept` or `prep_openat`, it is closed. data that has been read is not added to the buffer, and data that has been written is not removed from it. the `prep_close` is not canceled, and the file descriptor is closed.

unlike the `uio:cancel()`, the file descriptor used by the operation can be closed immediately after this method returns `true`. an operation that has not been submitted yet is never executed. neither of these applies to the `prep_close`.

**NOTE:** the kernel keeps the file open until the operation is finished, even if the file descriptor has been closed. for example, a listening socket continues to accept connections until the request is submitted by the `ur:wait()`.

**NOTE:** some of the data may have been written by the discarded operation, and there is no way to know how much. call the `uio:cancel()` instead to continue writing the rest of the data.

**NOTE:** the instance cannot be used again if an operation was pending. the side of the buffer in use stays in use until the kernel has finished.

**Returns**

- `ok:boolean`: `true` on success. it is also `true` if there is no pending operation.
- `err:any`: error object. the operation is still pending. `EBUSY` means the same as that of the `prep_*` methods.


## `uring.buffer` instance

`uring.buffer` instance is a fixed-size ring buffer based on [zring](https://github.com/mah0x211/zring).

a buffer has two sides, and each side can be used by one operation at a time. the two sides are independent, so a buffer can be read into and written from at the same time.

| side | used by |
|---|---|
| producer | `prep_read`, `prep_recv`, `buf:write` |
| consumer | `prep_write`, `prep_send`, `buf:read` |

the content of the buffer changes when the `ur:consume()` returns the operation. one operation adds data only to one contiguous region, so it may add less than `buf:space()` when the space wraps around. an empty buffer that is not in use is rewound to the beginning, and its whole capacity becomes contiguous.

on the other hand, one operation can take all data of the buffer at once even if it wraps around, or if the buffer was created from two or more strings. for example, a header and a body can be sent by one operation without concatenating them. if the buffer was created from more than 1024 strings, one operation takes only the first 1024 of the remaining strings.


## Metamethods of buffer instance

### __len

return the number of bytes stored in the buffer.

### __tostring

return the string representation of the buffer instance.


## str, err = buf:read( [n] )

take data from the buffer as a string.

**Parameters**

- `n:integer`: maximum number of bytes to take. if `0`, an empty string is returned unless the buffer is empty. (default: all data)

**Returns**

- `str:string?`: data, or `nil` if the buffer is empty or error occurred.
- `err:any`: error object. `EINPROGRESS` if the consumer side is in use.


## n, err = buf:write( str )

append the string to the buffer. only the part that fits in the space is stored.

**Parameters**

- `str:string`: string to append.

**Returns**

- `n:integer?`: number of bytes stored, or `nil` if error occurred. it is `0` if there is no space.
- `err:any`: error object. `EINPROGRESS` if the producer side is in use, or `EPERM` if the buffer was created from strings.


## n = buf:space()

get the number of bytes that can be stored in the buffer. it is always `0` for a buffer created from strings.

**Returns**

- `n:integer`: number of bytes.


## ok, err = buf:clear()

remove all data from the buffer.

**Returns**

- `ok:boolean`: `true` on success.
- `err:any`: error object. `EINPROGRESS` if either side is in use.
