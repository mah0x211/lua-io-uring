local testcase = require('testcase')
local assert = require('assert')
local uring = require('io.uring')

if not uring.usable() then
    return
end

local errno = require('errno')
local close = require('testcase.close')
local exit = require('testcase.exit').exit
local fork = require('testcase.fork')
local readdir = require('testcase.readdir')
local rlimit = require('testcase.rlimit')
local socketpair = require('testcase.socketpair')
local getstat = require('testcase.stat')
local nanotime = require('testcase.timer').nanotime
local testsock = require('testsock')

local fds = {}

local function add_fd(fd)
    fds[#fds + 1] = fd
    return fd
end

local function listen(nonblock)
    local fd, port = testsock.listen(nonblock)
    return add_fd(fd), port
end

local function connect(port)
    return add_fd(testsock.connect(port))
end

local function run_in_child(fn)
    local p = assert(fork())
    if p:is_child() then
        -- the runner exits a forked process successfully even after an assertion
        -- fails, so report the result explicitly
        local ok, err = xpcall(fn, debug.traceback)
        if not ok then
            io.stderr:write(tostring(err), '\n')
        end
        exit(ok and 0 or 1)
    end
    local stat = assert(p:wait())
    assert.equal(stat.exit, 0)
end

function testcase.after_each()
    for _, fd in ipairs(fds) do
        assert(close(fd))
    end
    fds = {}
end

function testcase.new_io()
    local ur = assert(uring.new())

    -- test that create a new uring.io
    local uio = ur:new_io()
    assert.match(uio, '^io%.uring%.io: ', false)
    assert.is_false(uio:is_pending())
    assert.is_nil(uio:udata())
    assert.equal(#ur, 0)
end

function testcase.udata()
    local ur = assert(uring.new())
    local udata = {}
    local uio = ur:new_io(udata)

    -- test that return the current value
    assert.rawequal(uio:udata(), udata)

    -- test that replace the value and return the previous one
    assert.rawequal(uio:udata('foo'), udata)
    assert.equal(uio:udata(), 'foo')

    -- test that nil also replaces the value
    assert.equal(uio:udata(nil), 'foo')
    assert.is_nil(uio:udata())
end

function testcase.prep_accept()
    local ur = assert(uring.new())
    local lfd, port = listen()
    local uio = ur:new_io('hello')

    -- test that the operation is pending until it is consumed
    assert.is_true(uio:prep_accept(lfd))
    assert.is_true(uio:is_pending())
    assert.equal(#ur, 1)
    assert.equal(ur:wait(0), 0)
    assert.is_nil(ur:consume())

    -- test that the operation is completed by a connection
    connect(port)
    assert.equal(ur:wait(), 1)
    assert.is_true(uio:is_pending())
    assert.equal(#ur, 1)
    local op, udata, fd, err = ur:consume()
    add_fd(assert(fd, err))
    assert.rawequal(op, uio)
    assert.equal(udata, 'hello')
    assert.is_nil(err)
    assert.is_false(uio:is_pending())
    assert.equal(#ur, 0)
    assert.is_nil(ur:consume())

    -- test that the uring.io can be used again
    assert.is_true(uio:prep_accept(lfd))
    connect(port)
    assert.equal(ur:wait(), 1)
    op, udata, fd = ur:consume()
    add_fd(assert(fd))
    assert.rawequal(op, uio)
    assert.equal(udata, 'hello')
end

function testcase.prep_accept_inherits_nonblock()
    local ur = assert(uring.new())

    for _, nonblock in ipairs({
        false,
        true,
    }) do
        local lfd, port = listen(nonblock)
        local uio = ur:new_io()

        -- connect first because older kernels do not wait for a connection on
        -- a non-blocking socket
        connect(port)
        assert(uio:prep_accept(lfd))
        assert.equal(ur:wait(), 1)
        local _, _, fd = ur:consume()
        add_fd(assert(fd))

        -- test that close-on-exec is set and the non-blocking mode is inherited
        local cloexec, nb = testsock.getflags(fd)
        assert.is_true(cloexec)
        assert.equal(nb, nonblock)
    end
end

function testcase.prep_accept_with_error()
    local ur = assert(uring.new())
    local lfd, port = listen()
    local uio = ur:new_io()

    -- test that return an error if the descriptor is invalid
    local ok, err = uio:prep_accept(-1)
    assert.is_false(ok)
    assert.equal(err.type, errno.EBADF)
    assert.is_false(uio:is_pending())
    assert.equal(#ur, 0)

    -- test that return an error if the operation is pending
    assert(uio:prep_accept(lfd))
    ok, err = uio:prep_accept(lfd)
    assert.is_false(ok)
    assert.equal(err.type, errno.EINPROGRESS)
    assert.equal(#ur, 1)

    -- test that the error of the operation is returned by consume
    connect(port)
    local lim = assert(rlimit('nofile'))
    assert(rlimit('nofile', 0))
    local n = ur:wait()
    local op, _, fd, operr = ur:consume()
    assert(rlimit('nofile', lim.cur))
    assert.equal(n, 1)
    assert.rawequal(op, uio)
    assert.is_nil(fd)
    assert.equal(operr.type, errno.EMFILE)
    assert.is_false(uio:is_pending())
    assert.equal(#ur, 0)

    -- test that throws an error if the descriptor is not an integer
    err = assert.throws(uio.prep_accept, uio, 'foo')
    assert.match(err, 'number expected')
end

local function new_file(str)
    local f = assert(io.tmpfile())
    assert(f:write(str))
    assert(f:flush())
    assert(f:seek('set', 0))
    return f, testsock.fileno(f)
end

local function consume(ur, uio)
    assert.equal(ur:wait(1), 1)
    local op, _, n, err = ur:consume()
    assert.rawequal(op, uio)
    return n, err
end

-- connect to the address, and return the result of the operation
local function prep_connect(ur, fd, addr, port)
    local uio = ur:new_io()
    assert.is_true(uio:prep_connect(fd, addr, port))
    assert.equal(ur:wait(10), 1)
    local op, _, n, err = ur:consume()
    assert.rawequal(op, uio)
    assert.is_false(uio:is_pending())
    return n, err
end

function testcase.prep_connect()
    local ur = assert(uring.new())
    local lfd, port = listen()

    for _, v in ipairs({
        {
            family = 'inet',
            addr = '127.0.0.1',
        },
        {
            family = 'inet6',
            addr = '::ffff:127.0.0.1',
        },
        {
            family = 'inet6',
            addr = '::ffff:127.0.0.1%lo',
        },
    }) do
        for _, nonblock in ipairs({
            false,
            true,
        }) do
            local fd = add_fd(testsock.socket(v.family, nonblock))
            local uio = ur:new_io()
            assert.is_true(uio:prep_connect(fd, v.addr, port))
            assert.is_true(uio:is_pending())
            assert.equal(#ur, 1)

            -- test that the address is kept until it is submitted
            for i = 1, 1000 do
                assert(uring.new_buf('address' .. i))
            end
            collectgarbage('collect')
            collectgarbage('collect')
            assert.equal(ur:wait(1), 1)
            local op, _, n, err = ur:consume()
            assert.rawequal(op, uio)
            assert.equal(n, 0)
            assert.is_nil(err)
            assert(uio:prep_accept(lfd))
            local conn = add_fd(assert(consume(ur, uio)))
            testsock.send(fd, 'hello')
            local buf = assert(uring.new_buf(8))
            assert(uio:prep_recv(conn, buf))
            assert.equal(consume(ur, uio), 5)
            assert.equal(buf:read(), 'hello')

            -- test that it succeeds if the socket is already connected
            n, err = prep_connect(ur, fd, v.addr, port)
            assert.equal(n, 0)
            assert.is_nil(err)
        end
    end
end

function testcase.prep_connect_with_scope()
    local ur = assert(uring.new())

    -- test that the socket is bound to the interface of the scope
    for _, addr in ipairs({
        'fe80::1%lo',
        'fe80::1%1',
    }) do
        local fd = add_fd(testsock.socket('inet6', true))
        local uio = ur:new_io()
        assert(uio:prep_connect(fd, addr, 1))
        assert(ur:wait(0))
        assert.equal(testsock.bound_device(fd), 'lo')
        assert(uio:discard())
    end
end

function testcase.prep_connect_unix()
    local ur = assert(uring.new())
    local dir = os.tmpname()
    assert(os.remove(dir))

    for _, name in ipairs({
        dir,
        -- the longest pathname
        dir .. string.rep('x', 107 - #dir),
        '\0' .. dir,
        '\0' .. dir .. '\0foo',
        -- the longest abstract name
        '\0' .. dir .. string.rep('x', 107 - #dir),
    }) do
        local lfd = add_fd(testsock.listen_unix(name, 1))
        local fd = add_fd(testsock.socket('unix'))
        local n, err = prep_connect(ur, fd, name)
        -- test that it succeeds if the socket is already connected
        local again = prep_connect(ur, fd, name)
        if name:sub(1, 1) ~= '\0' then
            assert(os.remove(name))
        end
        assert.equal(again, 0)
        assert.equal(n, 0)
        assert.is_nil(err)
        local uio = ur:new_io()
        assert(uio:prep_accept(lfd))
        add_fd(assert(consume(ur, uio)))
    end
end

function testcase.prep_connect_with_error()
    local ur = assert(uring.new())
    local uio = ur:new_io()
    local lfd, port = listen()
    local inet = add_fd(testsock.socket('inet'))
    local inet6 = add_fd(testsock.socket('inet6'))
    local unix = add_fd(testsock.socket('unix'))
    local netlink = add_fd(testsock.socket('netlink'))
    local f, fd = new_file('')

    -- test that return an error without submitting the operation
    for _, v in ipairs({
        -- not a number
        {inet, 'localhost', port, 'EINVAL'},
        {inet, '127.1', port, 'EINVAL'},
        {inet, '::1', port, 'EINVAL'},
        {inet, '', port, 'EINVAL'},
        {inet, '127.0.0.1\0', port, 'EINVAL'},
        {inet6, '127.0.0.1', port, 'EINVAL'},
        {inet6, '::1\0', port, 'EINVAL'},
        {inet6, '%lo', port, 'EINVAL'},
        {inet6, string.rep('0', 100) .. '::1%lo', port, 'EINVAL'},
        -- port number
        {inet, '127.0.0.1', nil, 'EINVAL'},
        {inet, '127.0.0.1', -1, 'EINVAL'},
        {inet, '127.0.0.1', 65536, 'EINVAL'},
        {inet6, '::1', nil, 'EINVAL'},
        {unix, '/tmp/foo', port, 'EINVAL'},
        {unix, '/tmp/foo', -1, 'EINVAL'},
        -- scope
        {inet6, 'fe80::1%', port, 'EINVAL'},
        {inet6, 'fe80::1%no-such-device', port, 'ENODEV'},
        {inet6, 'fe80::1%1x', port, 'ENODEV'},
        {inet6, 'fe80::1%4294967296', port, 'ENODEV'},
        {inet6, 'fe80::1%99999999999999999999', port, 'ENODEV'},
        -- unix domain socket
        {unix, '', nil, 'EINVAL'},
        {unix, '/tmp/foo\0bar', nil, 'EINVAL'},
        {unix, string.rep('x', 108), nil, 'ENAMETOOLONG'},
        {unix, '\0' .. string.rep('x', 108), nil, 'ENAMETOOLONG'},
        -- file descriptor
        {netlink, '127.0.0.1', port, 'EAFNOSUPPORT'},
        {fd, '127.0.0.1', port, 'ENOTSOCK'},
        {-1, '127.0.0.1', port, 'EBADF'},
    }) do
        local ok, err = uio:prep_connect(v[1], v[2], v[3])
        assert.is_false(ok)
        assert.equal(err.type, errno[v[4]])
        assert.equal(err.op, 'connect')
        assert.is_false(uio:is_pending())
        assert.equal(#ur, 0)
    end
    f:close()

    -- test that the error of the operation is returned by consume
    for _, v in ipairs({
        {inet, '127.0.0.1', 1, 'ECONNREFUSED'},
        {unix, '/no/such/path', nil, 'ENOENT'},
    }) do
        local n, err = prep_connect(ur, v[1], v[2], v[3])
        assert.is_nil(n)
        assert.equal(err.type, errno[v[4]])
        assert.equal(err.op, 'connect')
    end

    -- test that return an error if the uring.io is not usable
    assert(uio:prep_accept(lfd))
    local ok, err = uio:prep_connect(inet, '127.0.0.1', port)
    assert.is_false(ok)
    assert.equal(err.type, errno.EINPROGRESS)
    assert(uio:discard())
    ok, err = uio:prep_connect(inet, '127.0.0.1', port)
    assert.is_false(ok)
    assert.equal(err.type, errno.EINVAL)

    -- test that throws an error if the arguments are invalid
    err = assert.throws(uio.prep_connect, uio, inet)
    assert.match(err, 'string expected')
    err = assert.throws(uio.prep_connect, uio, inet, '127.0.0.1', 'http')
    assert.match(err, 'number expected')
end

-- the kernel ignores connection requests while the backlog is full
local function listen_with_full_backlog()
    local fd, port = testsock.listen(true, 0)
    add_fd(fd)
    connect(port)
    return fd, port
end

function testcase.prep_connect_with_cancel_and_discard()
    local ur = assert(uring.new())
    local _, port = listen_with_full_backlog()

    -- test that the operation can be canceled
    for _, nonblock in ipairs({
        false,
        true,
    }) do
        local fd = add_fd(testsock.socket('inet', nonblock))
        local uio = ur:new_io()
        assert(uio:prep_connect(fd, '127.0.0.1', port))
        assert.equal(ur:wait(0.01), 0)
        assert(uio:cancel())
        local n, err = consume(ur, uio)
        assert.is_nil(n)
        assert.equal(err.type, errno.ECANCELED)
        assert.equal(err.op, 'connect')
    end

    -- test that the operation can be discarded, whether or not it has been
    -- submitted
    for _, submitted in ipairs({
        true,
        false,
    }) do
        local fd = add_fd(testsock.socket('inet'))
        local uio = ur:new_io()
        assert(uio:prep_connect(fd, '127.0.0.1', port))
        if submitted then
            assert.equal(ur:wait(0), 0)
        end
        assert(uio:discard())
        assert.equal(ur:wait(0), 0)
        assert.is_nil(ur:consume())
        assert.equal(#ur, 0)
    end

    -- test that the ring can be closed while connecting
    local uio = ur:new_io()
    assert(uio:prep_connect(add_fd(testsock.socket('inet')), '127.0.0.1', port))
    assert.equal(ur:wait(0), 0)
    assert.is_true(ur:close())
end

function testcase.prep_connect_waits_for_connection()
    local ur = assert(uring.new())
    local lfd, port = listen_with_full_backlog()

    -- test that the operation is given up in a child process
    local fd = add_fd(testsock.socket('inet', true))
    local uio = ur:new_io()
    assert(uio:prep_connect(fd, '127.0.0.1', port))
    assert.equal(ur:wait(0.01), 0)
    run_in_child(function()
        assert.is_true(ur:renew())
        local _, err = consume(ur, uio)
        assert.equal(err.type, errno.ECANCELED)
    end)

    -- test that wait for the connection even if the socket is in non-blocking
    -- mode
    local aio = ur:new_io()
    assert(aio:prep_accept(lfd))
    assert.equal(ur:wait(1), 1)
    local op, _, conn = ur:consume()
    assert.rawequal(op, aio)
    add_fd(assert(conn))
    assert.equal(ur:wait(10), 1)
    local n, err = consume(ur, uio)
    assert.equal(n, 0)
    assert.is_nil(err)
end

function testcase.prep_connect_unix_with_full_backlog()
    local ur = assert(uring.new())
    local name = '\0' .. os.tmpname()
    assert(os.remove(name:sub(2)))
    local lfd = add_fd(testsock.listen_unix(name, 0))
    assert.equal(prep_connect(ur, add_fd(testsock.socket('unix')), name), 0)

    -- test that do not wait if the socket is in non-blocking mode
    local n, err = prep_connect(ur, add_fd(testsock.socket('unix', true)), name)
    assert.is_nil(n)
    assert.equal(err.type, errno.EAGAIN)

    -- test that wait if the socket is in blocking mode
    local uio = ur:new_io()
    local fd = add_fd(testsock.socket('unix'))
    assert(uio:prep_connect(fd, name))
    assert.equal(ur:wait(0.01), 0)
    assert(uio:cancel())
    n, err = consume(ur, uio)
    assert.is_nil(n)
    assert.equal(err.type, errno.EINTR)
    assert(uio:prep_connect(fd, name))
    assert.equal(ur:wait(0.01), 0)
    local aio = ur:new_io()
    assert(aio:prep_accept(lfd))
    while #ur > 0 do
        assert(ur:wait(10))
        local op, _, res, operr = ur:consume()
        assert(res, operr)
        if op == aio then
            add_fd(res)
        else
            assert.equal(res, 0)
        end
    end
end

function testcase.prep_read()
    local ur = assert(uring.new())
    local f, fd = new_file('hello world')
    local uio = ur:new_io()
    local buf = assert(uring.new_buf(8))

    -- test that the data is added when the operation is consumed
    assert.is_true(uio:prep_read(fd, buf))
    assert.is_true(uio:is_pending())
    assert.equal(ur:wait(1), 1)
    assert.equal(#buf, 0)
    local op, _, n, err = ur:consume()
    assert.rawequal(op, uio)
    assert.equal(n, 8)
    assert.is_nil(err)
    assert.equal(#buf, 8)
    assert.equal(buf:read(), 'hello wo')

    -- test that the file position is updated
    assert(uio:prep_read(fd, buf))
    assert.equal(consume(ur, uio), 3)
    assert.equal(buf:read(), 'rld')

    -- test that return 0 at the end of file
    assert(uio:prep_read(fd, buf))
    n, err = consume(ur, uio)
    assert.equal(n, 0)
    assert.is_nil(err)
    assert.equal(#buf, 0)

    -- test that read from the offset up to the count without updating the
    -- file position
    assert(uio:prep_read(fd, buf, 5, 6))
    assert.equal(consume(ur, uio), 5)
    assert.equal(buf:read(), 'world')
    assert(f:seek('set', 1))
    assert(uio:prep_read(fd, buf, 2, 0))
    assert.equal(consume(ur, uio), 2)
    assert(uio:prep_read(fd, buf, 3))
    assert.equal(consume(ur, uio), 3)
    assert.equal(buf:read(), 'heell')
    f:close()
end

function testcase.prep_read_with_wrapped_buffer()
    local ur = assert(uring.new())
    local f, fd = new_file('0123456789abcdef')
    local uio = ur:new_io()
    local buf = assert(uring.new_buf(8))

    -- test that only the contiguous space is used
    assert.equal(buf:write('ABCDEF'), 6)
    assert.equal(buf:read(4), 'ABCD')
    assert.equal(buf:space(), 6)
    assert(uio:prep_read(fd, buf))
    assert.equal(consume(ur, uio), 2)
    assert(uio:prep_read(fd, buf, 100))
    assert.equal(consume(ur, uio), 4)
    assert.equal(buf:space(), 0)
    assert.equal(buf:read(), 'EF012345')

    -- test that the whole capacity is used after the buffer becomes empty
    assert(uio:prep_read(fd, buf))
    assert.equal(consume(ur, uio), 8)
    assert.equal(buf:read(3), '678')
    assert.equal(buf:read(), '9abcd')
    f:close()
end

function testcase.prep_read_with_error()
    local ur = assert(uring.new())
    local f, fd = new_file('hello')
    local uio = ur:new_io()
    local buf = assert(uring.new_buf(4))
    local full = assert(uring.new_buf(1))
    assert.equal(full:write('x'), 1)

    -- test that return an error if the operation is not acceptable
    for _, v in ipairs({
        {
            errno = errno.EPERM,
            buf = assert(uring.new_buf('foo')),
        },
        {
            errno = errno.ENOBUFS,
            buf = full,
        },
        {
            errno = errno.EINVAL,
            buf = buf,
            count = 0,
        },
        {
            errno = errno.EINVAL,
            buf = buf,
            count = -1,
        },
    }) do
        local ok, err = uio:prep_read(fd, v.buf, v.count)
        assert.is_false(ok)
        assert.equal(err.type, v.errno)
        assert.is_false(uio:is_pending())
        assert.equal(#ur, 0)
    end

    -- test that the error of the operation is returned by consume, and the
    -- buffer is available again
    assert(uio:prep_read(-1, buf))
    local n, err = consume(ur, uio)
    assert.is_nil(n)
    assert.equal(err.type, errno.EBADF)
    assert.equal(#buf, 0)
    assert(uio:prep_read(fd, buf))
    assert.equal(consume(ur, uio), 4)
    assert.equal(buf:read(), 'hell')

    -- test that throws an error if the arguments are invalid
    err = assert.throws(uio.prep_read, uio, fd)
    assert.match(err, 'io.uring.buffer expected')
    err = assert.throws(uio.prep_read, uio, fd, uio)
    assert.match(err, 'io.uring.buffer expected')
    f:close()
end

function testcase.prep_read_with_buffer_in_use()
    local ur = assert(uring.new())
    local uio = ur:new_io()
    local buf = assert(uring.new_buf(8))

    for _, nonblock in ipairs({
        false,
        true,
    }) do
        local sock, peer = assert(socketpair(nonblock))
        assert.equal(buf:write('foobar'), 6)
        assert(uio:prep_read(sock:fd(), buf))
        if nonblock and ur:wait(0) == 1 then
            -- Linux 5.14 or earlier does not wait for data
            local _, _, _, err = ur:consume()
            assert.equal(err.type, errno.EAGAIN)
            assert(buf:clear())
            break
        end
        assert.equal(ur:wait(0), 0)

        -- test that nothing can be added or cleared by others
        local ok, err = ur:new_io():prep_read(sock:fd(), buf)
        assert.is_false(ok)
        assert.equal(err.type, errno.EINPROGRESS)
        ok, err = buf:clear()
        assert.is_false(ok)
        assert.equal(err.type, errno.EINPROGRESS)
        local n
        n, err = buf:write('x')
        assert.is_nil(n)
        assert.equal(err.type, errno.EINPROGRESS)

        -- test that the data can be taken, even if the buffer becomes empty
        assert.equal(buf:read(3), 'foo')
        assert.equal(buf:read(), 'bar')
        assert.is_nil(buf:read())
        assert(peer:write('hello'))
        assert.equal(consume(ur, uio), 2)
        assert.equal(buf:read(), 'he')

        -- test that the buffer is available again
        assert(uio:prep_read(sock:fd(), buf))
        assert.equal(consume(ur, uio), 3)
        assert.equal(buf:write('!'), 1)
        assert.equal(buf:read(), 'llo!')

        -- test that return 0 if the peer has closed the connection
        assert(uio:prep_read(sock:fd(), buf))
        assert.equal(ur:wait(0), 0)
        peer:close()
        assert.equal(consume(ur, uio), 0)
        assert.is_true(buf:clear())
        sock:close()
    end
end

function testcase.prep_read_with_cancel_and_discard()
    local ur = assert(uring.new())
    local sock, peer = assert(socketpair())
    local buf = assert(uring.new_buf(8))

    -- test that the buffer is available after the canceled operation is consumed
    local uio = ur:new_io()
    assert.equal(buf:write('foo'), 3)
    assert(uio:prep_read(sock:fd(), buf))
    assert.equal(ur:wait(0), 0)
    assert(uio:cancel())
    local n, err = consume(ur, uio)
    assert.is_nil(n)
    assert.equal(err.type, errno.ECANCELED)
    assert.equal(buf:write('bar'), 3)
    assert.equal(buf:read(), 'foobar')

    -- test that the whole capacity is used after the operation is finished, even
    -- if the buffer became empty while it was in use
    assert.equal(buf:write('foo'), 3)
    assert(uio:prep_read(sock:fd(), buf))
    assert.equal(ur:wait(0), 0)
    assert.equal(buf:read(), 'foo')
    assert(uio:cancel())
    n, err = consume(ur, uio)
    assert.is_nil(n)
    assert.equal(err.type, errno.ECANCELED)
    assert(peer:write('12345678'))
    assert(uio:prep_read(sock:fd(), buf, 2 ^ 31))
    assert.equal(consume(ur, uio), 8)
    assert.equal(buf:read(), '12345678')

    -- test that the buffer is available immediately if the discarded operation
    -- has not been submitted
    uio = ur:new_io()
    assert(uio:prep_read(sock:fd(), buf))
    assert(uio:discard())
    assert.equal(buf:write('foo'), 3)
    assert.equal(ur:wait(0), 0)
    assert.equal(buf:read(), 'foo')

    -- test that the buffer is in use until the discarded operation is finished
    uio = ur:new_io()
    assert(uio:prep_read(sock:fd(), buf))
    assert.equal(ur:wait(0), 0)
    assert(uio:discard())
    n, err = buf:write('foo')
    assert.is_nil(n)
    assert.equal(err.type, errno.EINPROGRESS)
    assert.equal(ur:wait(0), 0)
    assert.equal(buf:write('foo'), 3)
    assert.equal(buf:read(), 'foo')

    -- test that the data read by the discarded operation is not added
    uio = ur:new_io()
    assert(uio:prep_read(sock:fd(), buf))
    assert(peer:write('hello'))
    assert.equal(ur:wait(1), 1)
    assert(uio:discard())
    assert.equal(ur:wait(0), 0)
    assert.equal(#buf, 0)
    assert.equal(buf:write('foobarbaz'), 8)
    assert.equal(buf:read(), 'foobarba')
end

function testcase.prep_read_with_renew()
    local ur = assert(uring.new())
    local sock, peer = assert(socketpair())
    local uio = ur:new_io()
    local buf = assert(uring.new_buf(8))

    assert.equal(buf:write('foo'), 3)
    assert(uio:prep_read(sock:fd(), buf))
    assert.equal(ur:wait(0), 0)

    run_in_child(function()
        -- test that the buffer is available after the operation is consumed
        assert.is_true(ur:renew())
        local _, err = buf:write('x')
        assert.equal(err.type, errno.EINPROGRESS)
        _, err = consume(ur, uio)
        assert.equal(err.type, errno.ECANCELED)
        assert.equal(buf:write('bar'), 3)
        assert.equal(buf:read(), 'foobar')
    end)

    -- test that the operation of the parent process is not affected
    assert(peer:write('hello'))
    assert.equal(consume(ur, uio), 5)
    assert.equal(buf:read(), 'foohello')
end

function testcase.prep_recv()
    local ur = assert(uring.new())
    local uio = ur:new_io()
    local buf = assert(uring.new_buf(8))

    -- test that wait for data even if the socket is in non-blocking mode
    for _, nonblock in ipairs({
        false,
        true,
    }) do
        local sock, peer = assert(socketpair(nonblock))
        assert.is_true(uio:prep_recv(sock:fd(), buf))
        assert.is_true(uio:is_pending())
        assert.equal(ur:wait(0.01), 0)
        assert(peer:write('hello'))
        assert.equal(ur:wait(1), 1)

        -- test that the data is added when the operation is consumed
        assert.equal(#buf, 0)
        local op, _, n, err = ur:consume()
        assert.rawequal(op, uio)
        assert.equal(n, 5)
        assert.is_nil(err)
        assert.equal(buf:read(), 'hello')

        -- test that receive up to the count
        assert(peer:write('foobar'))
        assert(uio:prep_recv(sock:fd(), buf, 2))
        assert.equal(consume(ur, uio), 2)
        assert(uio:prep_recv(sock:fd(), buf, 2 ^ 31))
        assert.equal(consume(ur, uio), 4)
        assert.equal(buf:read(), 'foobar')

        -- test that return 0 if the peer has closed the connection
        assert(uio:prep_recv(sock:fd(), buf))
        peer:close()
        n, err = consume(ur, uio)
        assert.equal(n, 0)
        assert.is_nil(err)
        assert.equal(#buf, 0)
        sock:close()
    end
end

function testcase.prep_recv_with_flags()
    local ur = assert(uring.new())
    local uio = ur:new_io()
    local sock, peer = assert(socketpair())
    local buf = assert(uring.new_buf(8))

    -- test that do not wait for data
    assert(uio:prep_recv(sock:fd(), buf, nil, testsock.MSG_DONTWAIT))
    local n, err = consume(ur, uio)
    assert.is_nil(n)
    assert.equal(err.type, errno.EAGAIN)
    assert.equal(err.op, 'recv')

    -- test that the data remains in the socket
    assert(peer:write('foo'))
    assert(uio:prep_recv(sock:fd(), buf, 2, testsock.MSG_PEEK))
    assert.equal(consume(ur, uio), 2)
    assert(uio:prep_recv(sock:fd(), buf))
    assert.equal(consume(ur, uio), 3)
    assert.equal(buf:read(), 'fofoo')

    -- test that the data already received is returned even if canceled
    assert(peer:write('bar'))
    assert(uio:prep_recv(sock:fd(), buf, 8, testsock.MSG_WAITALL))
    if ur:wait(0.01) == 0 then
        assert(uio:cancel())
    end
    assert.equal(consume(ur, uio), 3)
    assert.equal(buf:read(), 'bar')

    -- test that return an error if the flag is not supported
    local ok
    ok, err = uio:prep_recv(sock:fd(), buf, nil,
                            testsock.MSG_TRUNC + testsock.MSG_PEEK)
    assert.is_false(ok)
    assert.equal(err.type, errno.EOPNOTSUPP)
    assert.equal(#ur, 0)
    assert.equal(buf:write('x'), 1)
end

function testcase.prep_recv_datagram()
    local ur = assert(uring.new())
    local uio = ur:new_io()
    local fd, peer = testsock.dgram()
    add_fd(fd)
    add_fd(peer)
    local buf = assert(uring.new_buf(8))

    -- test that one datagram is received by one operation
    testsock.send(peer, 'foo')
    testsock.send(peer, '')
    testsock.send(peer, '0123456789')
    testsock.send(peer, 'bar')
    for _, v in ipairs({
        'foo',
        '',
        -- truncated
        '01234567',
        'bar',
    }) do
        assert(uio:prep_recv(fd, buf))
        assert.equal(consume(ur, uio), #v)
        assert.equal(buf:read() or '', v)
    end
end

function testcase.prep_recv_with_error()
    local ur = assert(uring.new())
    local uio = ur:new_io()
    local sock, peer = assert(socketpair())
    local buf = assert(uring.new_buf(1))
    local f, fd = new_file('hello')

    -- test that the error of the operation is returned by consume, and the
    -- buffer is available again
    assert(uio:prep_recv(fd, buf))
    local n, err = consume(ur, uio)
    assert.is_nil(n)
    assert.equal(err.type, errno.ENOTSOCK)
    f:close()

    -- test that return an error if the operation is not acceptable
    local ok
    ok, err = uio:prep_recv(sock:fd(), buf, 0)
    assert.is_false(ok)
    assert.equal(err.type, errno.EINVAL)
    ok, err = uio:prep_recv(sock:fd(), assert(uring.new_buf('foo')))
    assert.is_false(ok)
    assert.equal(err.type, errno.EPERM)
    assert(uio:prep_recv(sock:fd(), buf))
    ok, err = ur:new_io():prep_recv(sock:fd(), buf)
    assert.is_false(ok)
    assert.equal(err.type, errno.EINPROGRESS)
    assert(peer:write('x'))
    assert.equal(consume(ur, uio), 1)
    ok, err = uio:prep_recv(sock:fd(), buf)
    assert.is_false(ok)
    assert.equal(err.type, errno.ENOBUFS)
    assert.equal(#ur, 0)
end

function testcase.prep_recv_with_cancel_and_discard()
    local ur = assert(uring.new())
    local sock, peer = assert(socketpair())
    local buf = assert(uring.new_buf(8))

    -- test that the buffer is available after the canceled operation is consumed
    local uio = ur:new_io()
    assert(uio:prep_recv(sock:fd(), buf))
    assert.equal(ur:wait(0), 0)
    assert(uio:cancel())
    local n, err = consume(ur, uio)
    assert.is_nil(n)
    assert.equal(err.type, errno.ECANCELED)

    -- test that the received data is not added if the operation is discarded
    assert(uio:prep_recv(sock:fd(), buf))
    assert(peer:write('hello'))
    assert.equal(ur:wait(1), 1)
    assert(uio:discard())
    assert.equal(ur:wait(0), 0)
    assert.equal(#buf, 0)

    -- test that the buffer is available after the ring is closed
    assert(ur:new_io():prep_recv(sock:fd(), buf))
    assert.equal(ur:wait(0), 0)
    assert.is_true(ur:close())
    assert.equal(buf:write('foo'), 3)
end

local function read_all(f)
    assert(f:seek('set', 0))
    return f:read('*a')
end

function testcase.prep_write()
    local ur = assert(uring.new())
    local f, fd = new_file('')
    local uio = ur:new_io()
    local buf = assert(uring.new_buf(16))

    -- test that the data is removed when the operation is consumed
    assert.equal(buf:write('hello world'), 11)
    assert.is_true(uio:prep_write(fd, buf))
    assert.is_true(uio:is_pending())
    assert.equal(ur:wait(1), 1)
    assert.equal(#buf, 11)
    local op, _, n, err = ur:consume()
    assert.rawequal(op, uio)
    assert.equal(n, 11)
    assert.is_nil(err)
    assert.equal(#buf, 0)
    assert.equal(read_all(f), 'hello world')

    -- test that write up to the count, and the rest of the data remains
    assert.equal(buf:write('foobar'), 6)
    assert(uio:prep_write(fd, buf, 2))
    assert.equal(consume(ur, uio), 2)
    assert.equal(#buf, 4)

    -- test that write to the offset without updating the file position
    assert(uio:prep_write(fd, buf, 1, 0))
    assert.equal(consume(ur, uio), 1)
    assert(uio:prep_write(fd, buf, 2 ^ 31))
    assert.equal(consume(ur, uio), 3)
    assert.equal(#buf, 0)
    assert.equal(read_all(f), 'oello worldfobar')
    f:close()
end

function testcase.prep_write_with_wrapped_buffer()
    local ur = assert(uring.new())
    local f, fd = new_file('')
    local uio = ur:new_io()
    local buf = assert(uring.new_buf(8))

    -- test that all data is written by one operation
    assert.equal(buf:write('ABCDEF'), 6)
    assert.equal(buf:read(4), 'ABCD')
    assert.equal(buf:write('012345'), 6)
    assert(uio:prep_write(fd, buf))
    assert.equal(consume(ur, uio), 8)
    assert.equal(#buf, 0)
    assert.equal(read_all(f), 'EF012345')

    -- test that write up to the count, even if it is in the wrapped data
    assert.equal(buf:write('ABCDEF'), 6)
    assert.equal(buf:read(4), 'ABCD')
    assert.equal(buf:write('012345'), 6)
    for _, count in ipairs({
        1,
        4,
        3,
    }) do
        assert(uio:prep_write(fd, buf, count, 0))
        assert.equal(consume(ur, uio), count)
    end
    assert.equal(#buf, 0)
    assert.equal(read_all(f), '345' .. '2' .. '2345')

    -- test that the whole capacity is used after the buffer becomes empty
    assert.equal(buf:write('abc'), 3)
    assert(uio:prep_write(fd, buf))
    assert.equal(consume(ur, uio), 3)
    assert.equal(buf:write('abcdefgh'), 8)
    assert(uio:prep_write(fd, buf))
    assert.equal(consume(ur, uio), 8)
    f:close()
end

function testcase.prep_write_with_strings()
    local ur = assert(uring.new())
    local f, fd = new_file('')
    local uio = ur:new_io()
    local buf = assert(uring.new_buf('hello', '', ' ', 'world'))

    -- test that two or more strings are written by one operation
    for _, v in ipairs({
        {
            count = 2,
            n = 2,
        },
        {
            count = 3,
            n = 3,
        },
        {
            count = 3,
            n = 3,
        },
        {
            count = 10,
            n = 3,
        },
    }) do
        assert(uio:prep_write(fd, buf, v.count))
        assert.equal(consume(ur, uio), v.n)
    end
    assert.equal(#buf, 0)
    assert.equal(read_all(f), 'hello world')
    local ok, err = uio:prep_write(fd, buf)
    assert.is_false(ok)
    assert.equal(err.type, errno.ENODATA)
    f:close()
end

function testcase.transfer_with_unusable_io()
    local ur = assert(uring.new())
    local sock = assert(socketpair())
    local uio = ur:new_io()
    local buf = assert(uring.new_buf(8))
    assert.equal(buf:write('foo'), 3)

    local function check(code)
        for _, method in ipairs({
            'prep_read',
            'prep_recv',
            'prep_send',
            'prep_write',
            'prep_close',
        }) do
            local ok, err = uio[method](uio, sock:fd(), buf)
            assert.is_false(ok)
            assert.equal(err.type, code)
        end
        -- the buffer is not in use
        assert.is_true(buf:clear())
        assert.equal(buf:write('foo'), 3)
    end

    -- test that return an error while another operation is pending
    assert(uio:prep_read(sock:fd(), assert(uring.new_buf(8))))
    check(errno.EINPROGRESS)
    assert.equal(#ur, 1)

    -- test that return an error after the uring.io is discarded
    assert(uio:discard())
    check(errno.EINVAL)
    assert.equal(#ur, 0)
end

-- write to the socket until there is no space. return the number of bytes.
local function fill(ur, sock)
    local uio = ur:new_io()
    local buf = assert(uring.new_buf(65536))
    local str = string.rep('x', 65536)
    local total = 0

    while true do
        assert(buf:write(str))
        assert(uio:prep_write(sock:fd(), buf))
        if ur:wait(0.05) == 0 then
            assert(uio:cancel())
            local _, err = consume(ur, uio)
            assert.equal(err.type, errno.ECANCELED)
            return total
        end
        local _, _, n, err = ur:consume()
        total = total + assert(n, err)
    end
end

-- read the data written by the fill(), and return the n bytes that follow it
local function read_after(sock, nfill, n)
    local str = ''
    while #str < nfill + n do
        str = str .. assert(sock:read())
    end
    return str:sub(nfill + 1)
end

function testcase.prep_write_references_strings()
    local ur = assert(uring.new())
    local sock, peer = assert(socketpair())
    local uio = ur:new_io()

    local function count_memory()
        collectgarbage('collect')
        collectgarbage('collect')
        return collectgarbage('count')
    end

    -- test that the string is referenced until it has been written, even if the
    -- buffer is referenced only by the operation
    local size = 4 * 1024 * 1024
    local function new_large_buf()
        -- a string created by other ways may not be counted by Lua 5.5
        local str = string.rep('x', size / 2)
        return assert(uring.new_buf(str .. str, 'x'))
    end
    fill(ur, sock)
    local base = count_memory()
    assert(uio:prep_write(sock:fd(), new_large_buf()))
    assert.equal(ur:wait(0), 0)
    assert.greater(count_memory() - base, size / 1024 / 2)
    assert(uio:cancel())
    local _, err = consume(ur, uio)
    assert.equal(err.type, errno.ECANCELED)
    assert.less(count_memory() - base, size / 1024 / 2)
    peer:close()

    -- test that only the string that has been written is released
    local f, fd = new_file('')
    local buf = new_large_buf()
    assert.greater(count_memory() - base, size / 1024 / 2)
    assert(uio:prep_write(fd, buf, size))
    assert.equal(consume(ur, uio), size)
    assert.less(count_memory() - base, size / 1024 / 2)
    assert.equal(buf:read(), 'x')
    f:close()
end

function testcase.prep_write_with_error()
    local ur = assert(uring.new())
    local f, fd = new_file('')
    local uio = ur:new_io()
    local buf = assert(uring.new_buf(4))
    assert.equal(buf:write('foo'), 3)

    -- test that return an error if the operation is not acceptable
    for _, v in ipairs({
        {
            errno = errno.ENODATA,
            buf = assert(uring.new_buf(1)),
        },
        {
            errno = errno.ENODATA,
            buf = assert(uring.new_buf('')),
        },
        {
            errno = errno.EINVAL,
            buf = buf,
            count = 0,
        },
        {
            errno = errno.EINVAL,
            buf = buf,
            count = -1,
        },
    }) do
        local ok, err = uio:prep_write(fd, v.buf, v.count)
        assert.is_false(ok)
        assert.equal(err.type, v.errno)
        assert.is_false(uio:is_pending())
        assert.equal(#ur, 0)
    end

    -- test that the data remains if the operation failed
    assert(uio:prep_write(-1, buf))
    local n, err = consume(ur, uio)
    assert.is_nil(n)
    assert.equal(err.type, errno.EBADF)
    assert.equal(err.op, 'write')
    assert(uio:prep_write(fd, buf))
    assert.equal(consume(ur, uio), 3)
    assert.equal(read_all(f), 'foo')

    -- test that throws an error if the arguments are invalid
    err = assert.throws(uio.prep_write, uio, fd, 'foo')
    assert.match(err, 'io.uring.buffer expected')
    f:close()
end

function testcase.prep_write_with_buffer_in_use()
    local ur = assert(uring.new())
    local sock, peer = assert(socketpair())
    local uio = ur:new_io()
    local buf = assert(uring.new_buf(8))
    local nfill = fill(ur, sock)

    assert.equal(buf:write('foobar'), 6)
    assert(uio:prep_write(sock:fd(), buf))
    assert.equal(ur:wait(0), 0)

    -- test that nothing can be taken or cleared by others
    local ok, err = ur:new_io():prep_write(sock:fd(), buf)
    assert.is_false(ok)
    assert.equal(err.type, errno.EINPROGRESS)
    ok, err = buf:clear()
    assert.is_false(ok)
    assert.equal(err.type, errno.EINPROGRESS)
    local str
    str, err = buf:read()
    assert.is_nil(str)
    assert.equal(err.type, errno.EINPROGRESS)
    assert.equal(#buf, 6)

    -- test that data can be added by the write method and the read operation
    -- without affecting the data being written
    local f, fd = new_file('0123456789')
    local rio = ur:new_io()
    assert.equal(buf:write('A'), 1)
    assert(rio:prep_read(fd, buf))
    assert.equal(consume(ur, rio), 1)
    assert.equal(buf:space(), 0)
    ok, err = rio:prep_read(fd, buf)
    assert.is_false(ok)
    assert.equal(err.type, errno.ENOBUFS)

    assert.equal(read_after(peer, nfill, 6), 'foobar')
    assert.equal(consume(ur, uio), 6)
    assert.equal(buf:space(), 6)

    -- test that the buffer is available again
    assert(rio:prep_read(fd, buf))
    assert.equal(consume(ur, rio), 6)
    assert.equal(buf:read(), 'A0123456')
    f:close()

    -- test that both sides can finish in any order, even if the buffer becomes
    -- empty while the read operation is running
    assert.equal(buf:write('foo'), 3)
    assert(rio:prep_read(sock:fd(), buf))
    assert(uio:prep_write(sock:fd(), buf))
    assert.equal(consume(ur, uio), 3)
    assert.equal(#buf, 0)
    assert.equal(peer:read(), 'foo')
    assert(peer:write('hello'))
    assert.equal(consume(ur, rio), 5)
    assert.equal(buf:read(), 'hello')
end

function testcase.prep_write_with_cancel_and_discard()
    local ur = assert(uring.new())
    local sock, peer = assert(socketpair())
    local buf = assert(uring.new_buf(8))
    local nfill = fill(ur, sock)

    -- test that the data remains after the operation is canceled
    local uio = ur:new_io()
    assert.equal(buf:write('foo'), 3)
    assert(uio:prep_write(sock:fd(), buf))
    assert.equal(ur:wait(0), 0)
    assert(uio:cancel())
    local n, err = consume(ur, uio)
    assert.is_nil(n)
    assert.equal(err.type, errno.ECANCELED)
    assert.equal(#buf, 3)

    -- test that the buffer is available immediately if the discarded operation
    -- has not been submitted
    assert(uio:prep_write(sock:fd(), buf))
    assert(uio:discard())
    assert.equal(buf:read(1), 'f')
    assert.equal(ur:wait(0), 0)
    assert.equal(#buf, 2)

    -- test that the buffer is in use until the discarded operation is finished
    uio = ur:new_io()
    assert(uio:prep_write(sock:fd(), buf))
    assert.equal(ur:wait(0), 0)
    assert(uio:discard())
    n, err = buf:read()
    assert.is_nil(n)
    assert.equal(err.type, errno.EINPROGRESS)
    assert.equal(ur:wait(0), 0)
    assert.equal(buf:read(1), 'o')

    -- test that the data written by the discarded operation is not removed
    assert.equal(read_after(peer, nfill, 0), '')
    uio = ur:new_io()
    assert(uio:prep_write(sock:fd(), buf))
    assert.equal(ur:wait(1), 1)
    assert(uio:discard())
    assert.equal(ur:wait(0), 0)
    assert.equal(peer:read(), 'o')
    assert.equal(buf:read(), 'o')

    -- test that the buffer is available after the ring is closed
    fill(ur, sock)
    for _, b in ipairs({
        buf,
        assert(uring.new_buf('bar', 'baz')),
    }) do
        b:write('barbaz')
        assert(ur:new_io():prep_write(sock:fd(), b))
        assert.equal(ur:wait(0), 0)
        assert.is_true(ur:close())
        assert.equal(b:read(), 'barbaz')
        ur = assert(uring.new())
    end
end

function testcase.prep_write_with_renew()
    local ur = assert(uring.new())
    local sock, peer = assert(socketpair())
    local uio = ur:new_io()
    local buf = assert(uring.new_buf(8))
    local nfill = fill(ur, sock)

    assert.equal(buf:write('foo'), 3)
    assert(uio:prep_write(sock:fd(), buf))
    assert.equal(ur:wait(0), 0)

    run_in_child(function()
        -- test that the data remains after the operation is consumed
        assert.is_true(ur:renew())
        local _, err = buf:read()
        assert.equal(err.type, errno.EINPROGRESS)
        _, err = consume(ur, uio)
        assert.equal(err.type, errno.ECANCELED)
        assert.equal(buf:read(), 'foo')
    end)

    -- test that the operation of the parent process is not affected
    assert.equal(read_after(peer, nfill, 3), 'foo')
    assert.equal(consume(ur, uio), 3)
    assert.equal(#buf, 0)
end

-- open the file, and return the result of the operation
local function openat(ur, ...)
    local uio = ur:new_io()
    assert.is_true(uio:prep_openat(...))
    local fd, err = consume(ur, uio)
    if fd then
        add_fd(fd)
    end
    return fd, err
end

local function read_file(path)
    local f = assert(io.open(path))
    local str = f:read('*a')
    f:close()
    return str
end

local function count_fds(path)
    local n = 0
    readdir('/proc/self/fd', function(name)
        local st = getstat('/proc/self/fd/' .. name)
        local file = getstat(path)
        if st and st.ino == file.ino and st.dev == file.dev then
            n = n + 1
        end
    end)
    return n
end

function testcase.prep_openat()
    local ur = assert(uring.new())
    local path = os.tmpname()
    local uio = ur:new_io('hello')

    -- write the string at the current position, and then read the rest
    local function access(fd, str)
        local wio = ur:new_io()
        local wbuf = assert(uring.new_buf(str))
        assert(wio:prep_write(fd, wbuf))
        local nw, werr = consume(ur, wio)
        local rbuf = assert(uring.new_buf(16))
        assert(wio:prep_read(fd, rbuf, nil, 0))
        local nr, rerr = consume(ur, wio)
        return nw or werr.type, nr and (rbuf:read() or '') or rerr.type
    end

    for _, v in ipairs({
        -- mode, result of writing 'AB', result of reading, content
        {nil, errno.EBADF, 'foobar', 'foobar'},
        {'r', errno.EBADF, 'foobar', 'foobar'},
        {'rbe', errno.EBADF, 'foobar', 'foobar'},
        {'r+', 2, 'ABobar', 'ABobar'},
        {'w', 2, errno.EBADF, 'AB'},
        {'wb+', 2, 'AB', 'AB'},
        {'a', 2, errno.EBADF, 'foobarAB'},
        {'a+b', 2, 'foobarAB', 'foobarAB'},
    }) do
        local f = assert(io.open(path, 'w'))
        assert(f:write('foobar'))
        f:close()

        assert.is_true(uio:prep_openat(path, v[1]))
        assert.is_true(uio:is_pending())
        assert.equal(#ur, 1)
        assert.equal(ur:wait(1), 1)
        local op, udata, fd, err = ur:consume()
        add_fd(assert(fd, err))
        assert.rawequal(op, uio)
        assert.equal(udata, 'hello')
        assert.is_nil(err)
        assert.is_false(uio:is_pending())

        -- test that close-on-exec is set
        local cloexec, nonblock = testsock.getflags(fd)
        assert.is_true(cloexec)
        assert.is_false(nonblock)

        -- test that the file is opened in the mode
        local nw, str = access(fd, 'AB')
        assert.equal(nw, v[2])
        assert.equal(str, v[3])
        assert.equal(read_file(path), v[4])
    end
    assert(os.remove(path))
end

function testcase.prep_openat_creates_file()
    local ur = assert(uring.new())
    local path = os.tmpname()
    local mask = testsock.umask(18)

    -- test that a new file is created with the permissions
    for _, v in ipairs({
        {mode = 'w', perm = '0644'},
        {mode = 'a', arg = 384, perm = '0600'},
        {mode = 'wx', arg = 511, perm = '0755'},
        {mode = 'ax+', arg = 0, perm = '0'},
    }) do
        assert(os.remove(path))
        local fd, err = openat(ur, path, v.mode, v.arg)
        assert(fd, err)
        assert.equal(getstat(path).perm, v.perm)
    end
    testsock.umask(mask)

    -- test that return an error if the file already exists
    local fd, err = openat(ur, path, 'wx')
    assert.is_nil(fd)
    assert.equal(err.type, errno.EEXIST)

    -- test that return an error if the file does not exist
    assert(os.remove(path))
    fd, err = openat(ur, path)
    assert.is_nil(fd)
    assert.equal(err.type, errno.ENOENT)
    assert.equal(err.op, 'openat')
end

function testcase.prep_openat_with_dirfd()
    local ur = assert(uring.new())
    local path = os.tmpname()
    local dir, name = path:match('^(.*)/([^/]+)$')
    local dirfd = assert(openat(ur, dir))

    -- test that a relative path is based on the directory
    local fd, err = openat(ur, name, 'r', nil, dirfd)
    assert(fd, err)
    fd, err = openat(ur, name)
    assert.is_nil(fd)
    assert.equal(err.type, errno.ENOENT)

    -- test that an absolute path does not use the directory
    fd, err = openat(ur, path, 'r', nil, -1)
    assert(fd, err)
    fd, err = openat(ur, name, 'r', nil, -1)
    assert.is_nil(fd)
    assert.equal(err.type, errno.EBADF)
    assert(os.remove(path))
end

function testcase.prep_openat_references_path()
    local ur = assert(uring.new())
    local path = os.tmpname()
    local uio = ur:new_io()

    -- test that the path is kept until it is submitted
    assert(uio:prep_openat(path .. ''))
    path = path:reverse()
    for i = 1, 1000 do
        assert(uring.new_buf('/path/to/file' .. i))
    end
    collectgarbage('collect')
    collectgarbage('collect')
    local fd, err = consume(ur, uio)
    add_fd(assert(fd, err))
    assert(os.remove(path:reverse()))
end

function testcase.prep_openat_with_error()
    local ur = assert(uring.new())
    local uio = ur:new_io()

    -- test that return an error without submitting the operation
    for _, v in ipairs({
        {'/etc/passwd\0'},
        {'/etc/passwd', ''},
        {'/etc/passwd', 'x'},
        {'/etc/passwd', '+r'},
        {'/etc/passwd', 'rw'},
        {'/etc/passwd', 'rx'},
        {'/etc/passwd', 'r\0'},
        {'/etc/passwd', 'r', -1},
        {'/etc/passwd', 'r', 4096},
    }) do
        local ok, err = uio:prep_openat(v[1], v[2], v[3])
        assert.is_false(ok)
        assert.equal(err.type, errno.EINVAL)
        assert.equal(err.op, 'openat')
        assert.is_false(uio:is_pending())
        assert.equal(#ur, 0)
    end

    -- test that the other operations are completed even if the kernel fails to
    -- submit an operation
    local uios = {}
    for i, path in ipairs({
        string.rep('x', 5000),
        '/',
        '',
        '/',
    }) do
        uios[i] = ur:new_io(i)
        assert(uios[i]:prep_openat(path))
    end
    local res = {}
    while #ur > 0 do
        assert.greater(assert(ur:wait(1)), 0)
        local _, i, fd, err = ur:consume()
        res[i] = err and err.type or add_fd(fd) > 0
    end
    assert.equal(res, {
        errno.ENAMETOOLONG,
        true,
        errno.ENOENT,
        true,
    })

    -- test that return an error if the uring.io is not usable
    assert(uio:prep_openat('/'))
    local ok, err = uio:prep_openat('/')
    assert.is_false(ok)
    assert.equal(err.type, errno.EINPROGRESS)
    assert(uio:discard())
    ok, err = uio:prep_openat('/')
    assert.is_false(ok)
    assert.equal(err.type, errno.EINVAL)

    -- test that throws an error if the arguments are invalid
    err = assert.throws(uio.prep_openat, uio)
    assert.match(err, 'string expected')
    err = assert.throws(uio.prep_openat, uio, '/', 'r', 'foo')
    assert.match(err, 'number expected')
end

function testcase.prep_openat_with_cancel_and_discard()
    local ur = assert(uring.new())
    local path = os.tmpname()

    -- test that the new file descriptor is closed if the operation is discarded
    -- or the ring is closed
    for _, mode in ipairs({
        'r',
        'w',
    }) do
        local uio = ur:new_io()
        assert(uio:prep_openat(path, mode))
        assert.equal(ur:wait(1), 1)
        assert.equal(count_fds(path), 1)
        assert(uio:discard())
        assert.equal(ur:wait(0), 0)
        assert.equal(count_fds(path), 0)
    end
    local uio = ur:new_io()
    assert(uio:prep_openat(path))
    assert.equal(ur:wait(1), 1)
    assert.equal(count_fds(path), 1)
    assert.is_true(ur:close())
    assert.equal(count_fds(path), 0)

    -- test that an operation that has not been submitted is not executed
    ur = assert(uring.new())
    assert(os.remove(path))
    uio = ur:new_io()
    assert(uio:prep_openat(path, 'w'))
    assert(uio:discard())
    assert.equal(ur:wait(0), 0)
    assert.is_nil(getstat(path))

    -- test that return the EINTR error if the operation is canceled while a
    -- kernel thread is waiting for the other end of the pipe
    testsock.mkfifo(path)
    uio = ur:new_io()
    assert(uio:prep_openat(path, 'w'))
    assert.equal(ur:wait(0.05), 0)
    assert(uio:cancel())
    local fd, err = consume(ur, uio)
    assert.is_nil(fd)
    assert.equal(err.type, errno.EINTR)
    assert.equal(err.op, 'openat')

    -- test that the operation is given up in a child process, and continues in
    -- the parent process
    assert(uio:prep_openat(path, 'w'))
    assert.equal(ur:wait(0.05), 0)
    run_in_child(function()
        assert.is_true(ur:renew())
        local _, operr = consume(ur, uio)
        assert.equal(operr.type, errno.ECANCELED)
    end)
    assert(openat(assert(uring.new()), path, 'r'))
    fd, err = consume(ur, uio)
    add_fd(assert(fd, err))

    -- test that the ring can be closed while a kernel thread is waiting
    assert(uio:prep_openat(path, 'w'))
    assert(ur:wait(0))
    assert.is_true(ur:close())
    assert(os.remove(path))
end

-- open a file. it is not closed automatically.
local function open_file(ur, path)
    local uio = ur:new_io()
    assert(uio:prep_openat(path))
    return assert(consume(ur, uio))
end

-- wait until the file is closed by the discarded operations
local function wait_closed(ur, path)
    for _ = 1, 1000 do
        assert.equal(ur:wait(0), 0)
        if count_fds(path) == 0 then
            return
        end
        assert.equal(ur:wait(0.001), 0)
    end
    error('the file is still open')
end

function testcase.prep_close()
    local ur = assert(uring.new())
    local lfd, port = listen()
    local uio = ur:new_io('hello')

    -- test that a connection is closed
    local c = connect(port)
    assert(uio:prep_accept(lfd))
    local fd = assert(consume(ur, uio))
    assert.is_true(uio:prep_close(fd))
    assert.is_true(uio:is_pending())
    assert.equal(#ur, 1)
    assert.is_false(testsock.is_closed(c, 0))
    assert.equal(ur:wait(1), 1)
    local op, udata, n, err = ur:consume()
    assert.rawequal(op, uio)
    assert.equal(udata, 'hello')
    assert.equal(n, 0)
    assert.is_nil(err)
    assert.is_false(uio:is_pending())
    assert.is_true(testsock.is_closed(c, 1000))

    -- test that a file is closed
    local path = os.tmpname()
    fd = open_file(ur, path)
    assert.equal(count_fds(path), 1)
    assert(uio:prep_close(fd))
    assert.equal(consume(ur, uio), 0)
    assert.equal(count_fds(path), 0)
    assert(os.remove(path))

    -- test that return an error if the file descriptor is not open. the ring
    -- cannot be closed as well.
    for _, v in ipairs({
        fd,
        -1,
        ur:fd(),
    }) do
        assert(uio:prep_close(v))
        n, err = consume(ur, uio)
        assert.is_nil(n)
        assert.equal(err.type, errno.EBADF)
        assert.equal(err.op, 'close')
    end

    -- test that throws an error if the argument is invalid
    err = assert.throws(uio.prep_close, uio)
    assert.match(err, 'number expected')
end

function testcase.prep_close_with_cancel()
    local ur = assert(uring.new())
    local path = os.tmpname()

    -- test that the file descriptor is still open only if the operation is
    -- canceled. whether it is canceled depends on the file system.
    for _ = 1, 100 do
        local fd = open_file(ur, path)
        local uio = ur:new_io()
        assert(uio:prep_close(fd))
        assert(uio:cancel())
        local n, err = consume(ur, uio)
        if n then
            assert.equal(n, 0)
            assert.equal(count_fds(path), 0)
        else
            assert.equal(err.type, errno.ECANCELED)
            assert.equal(count_fds(path), 1)
            assert(close(fd))
        end
    end
    assert(os.remove(path))
end

function testcase.prep_close_with_discard()
    local ur = assert(uring.new())
    local path = os.tmpname()
    local lfd, port = listen()

    for _, submitted in ipairs({
        true,
        false,
    }) do
        for _ = 1, 100 do
            -- test that the file descriptor is closed without the result
            local c = connect(port)
            local uio = ur:new_io()
            assert(uio:prep_accept(lfd))
            local conn = assert(consume(ur, uio))
            for _, fd in ipairs({
                conn,
                open_file(ur, path),
            }) do
                uio = ur:new_io()
                assert(uio:prep_close(fd))
                if submitted then
                    assert(ur:wait(0))
                end
                assert.is_true(uio:discard())
                assert.is_false(uio:is_pending())
            end
            assert.equal(#ur, 0)
            wait_closed(ur, path)
            assert.is_nil(ur:consume())
            assert.is_true(testsock.is_closed(c, 1000))
        end
    end

    -- test that another file opened with the same descriptor number is not
    -- closed when the completed operation is discarded, or the ring is closed
    for _, method in ipairs({
        'discard',
        'close',
    }) do
        local ur2 = assert(uring.new())
        local uio = ur2:new_io()
        local fd = open_file(ur, path)
        assert(uio:prep_close(fd))
        assert.equal(ur2:wait(1), 1)
        local other = open_file(ur, path)
        assert.equal(other, fd)
        if method == 'discard' then
            assert(uio:discard())
            assert.equal(ur2:wait(0), 0)
        else
            assert.is_true(ur2:close())
        end
        assert.equal(count_fds(path), 1)
        assert(close(other))
    end

    -- test that the file descriptor is closed even if the operation has been
    -- canceled before it is discarded
    for _ = 1, 100 do
        local uio = ur:new_io()
        assert(uio:prep_close(open_file(ur, path)))
        assert(uio:cancel())
        assert(uio:discard())
        wait_closed(ur, path)
    end
    assert(os.remove(path))
end

function testcase.prep_close_and_close_ring()
    local path = os.tmpname()

    local function prep_all(ur)
        -- completed, canceled, running and not submitted
        for _, v in ipairs({
            {wait = 1},
            {wait = 0, method = 'cancel'},
            {wait = 0, method = 'discard'},
            {wait = 0},
            {method = 'cancel'},
            {method = 'discard'},
            {},
        }) do
            local fd = open_file(assert(uring.new()), path)
            local uio = ur:new_io()
            assert(uio:prep_close(fd))
            if v.wait then
                assert(ur:wait(v.wait))
            end
            if v.method then
                assert(uio[v.method](uio))
            end
        end
        -- the file descriptors that have not been submitted are still open
        assert.greater(count_fds(path), 2)
    end

    -- test that all file descriptors are closed when the ring is closed
    for _ = 1, 20 do
        local ur = assert(uring.new())
        prep_all(ur)
        assert.is_true(ur:close())
        assert.equal(count_fds(path), 0)
    end

    -- test that all file descriptors are closed when the ring is collected
    prep_all(assert(uring.new()))
    for _ = 1, 3 do
        collectgarbage('collect')
    end
    assert.equal(count_fds(path), 0)

    -- test that all file descriptors are closed even if the kernel fails to
    -- submit the operations
    run_in_child(function()
        local ur = assert(uring.new())
        local uio = ur:new_io()
        assert(uio:prep_close(open_file(ur, path)))
        testsock.inject_error('submit', errno.ENOMEM.code)
        ur:close()
        assert.equal(count_fds(path), 0)
    end)

    -- test that the file descriptor remains open in a child process
    local ur = assert(uring.new())
    local uio = ur:new_io()
    assert(uio:prep_close(open_file(ur, path)))
    run_in_child(function()
        assert.is_true(ur:renew())
        local _, err = consume(ur, uio)
        assert.equal(err.type, errno.ECANCELED)
        assert.equal(count_fds(path), 1)
    end)
    assert.equal(consume(ur, uio), 0)
    assert.equal(count_fds(path), 0)
    assert(os.remove(path))
end

function testcase.prep_send()
    local ur = assert(uring.new())
    local uio = ur:new_io()

    for _, nonblock in ipairs({
        false,
        true,
    }) do
        local sock, peer = assert(socketpair(nonblock))
        local buf = assert(uring.new_buf(16))

        -- test that the data is removed when the operation is consumed
        assert.equal(buf:write('hello'), 5)
        assert.is_true(uio:prep_send(sock:fd(), buf))
        assert.is_true(uio:is_pending())
        assert.equal(ur:wait(1), 1)
        assert.equal(#buf, 5)
        local op, _, n, err = ur:consume()
        assert.rawequal(op, uio)
        assert.equal(n, 5)
        assert.is_nil(err)
        assert.equal(#buf, 0)
        assert.equal(peer:read(), 'hello')

        -- test that send up to the count, and the rest of the data remains
        assert.equal(buf:write('foobar'), 6)
        assert(uio:prep_send(sock:fd(), buf, 2))
        assert.equal(consume(ur, uio), 2)
        assert.equal(#buf, 4)
        assert(uio:prep_send(sock:fd(), buf, 2 ^ 31))
        assert.equal(consume(ur, uio), 4)
        assert.equal(read_after(peer, 0, 6), 'foobar')

        -- test that wait for space even if the socket is in non-blocking mode
        fill(ur, sock)
        assert.equal(buf:write('bar'), 3)
        assert(uio:prep_send(sock:fd(), buf))
        assert.equal(ur:wait(0.01), 0)

        -- test that the data remains after the operation is canceled
        assert(uio:cancel())
        n, err = consume(ur, uio)
        assert.is_nil(n)
        assert.equal(err.type, errno.ECANCELED)
        assert.equal(err.op, 'send')
        assert.equal(buf:read(), 'bar')
        sock:close()
        peer:close()
    end
end

function testcase.prep_send_with_flags()
    local ur = assert(uring.new())
    local uio = ur:new_io()
    local sock, peer = assert(socketpair())
    local buf = assert(uring.new_buf(8))
    assert.equal(buf:write('foo'), 3)

    -- test that return an error if the flag is not supported
    local ok, err = uio:prep_send(sock:fd(), buf, nil, testsock.MSG_ZEROCOPY +
                                      testsock.MSG_DONTWAIT)
    assert.is_false(ok)
    assert.equal(err.type, errno.EOPNOTSUPP)
    assert.equal(#ur, 0)

    -- test that do not wait for space
    local nfill = fill(ur, sock)
    assert(uio:prep_send(sock:fd(), buf, nil, testsock.MSG_DONTWAIT))
    local n
    n, err = consume(ur, uio)
    assert.is_nil(n)
    assert.equal(err.type, errno.EAGAIN)
    assert.equal(#buf, 3)

    -- test that only the data already sent is removed even if canceled
    assert.equal(read_after(peer, nfill, 0), '')
    local size = nfill * 4
    local str = assert(uring.new_buf(string.rep('x', size)))
    assert(uio:prep_send(sock:fd(), str, nil, testsock.MSG_WAITALL))
    if ur:wait(0.01) == 0 then
        assert(uio:cancel())
    end
    n = assert(consume(ur, uio))
    assert.greater(n, 0)
    assert.less(n, size)
    assert.equal(#str, size - n)
end

function testcase.prep_send_datagram()
    local ur = assert(uring.new())
    local uio = ur:new_io()
    local fd, peer = testsock.dgram()
    add_fd(fd)
    add_fd(peer)

    -- test that all data is sent as a datagram
    local wrapped = assert(uring.new_buf(8))
    assert.equal(wrapped:write('ABCDEF'), 6)
    assert.equal(wrapped:read(4), 'ABCD')
    assert.equal(wrapped:write('012345'), 6)
    for _, v in ipairs({
        {
            buf = wrapped,
            'EF012345',
        },
        {
            buf = assert(uring.new_buf('foo', '', 'barbaz')),
            'foobarbaz',
        },
    }) do
        local rbuf = assert(uring.new_buf(16))
        for _, msg in ipairs(v) do
            assert(uio:prep_send(fd, v.buf))
            assert.equal(consume(ur, uio), #msg)
            assert(uio:prep_recv(peer, rbuf))
            assert.equal(consume(ur, uio), #msg)
            assert.equal(rbuf:read(), msg)
        end
        assert.equal(#v.buf, 0)
    end
end

function testcase.transfer_multiple_regions()
    local ur = assert(uring.new())
    local uio = ur:new_io()

    for _, method in ipairs({
        'prep_write',
        'prep_send',
    }) do
        local sock, peer = assert(socketpair())

        -- test that the list of the regions is kept until it is submitted, even
        -- if the buffer is referenced only by the operation
        assert(uio[method](uio, sock:fd(), assert(
                               uring.new_buf('foo', 'bar', 'baz'))))
        collectgarbage('collect')
        collectgarbage('collect')
        -- overwrite the memory that has been released
        local bufs = {}
        for i = 1, 1000 do
            bufs[i] = assert(uring.new_buf(i % 200 + 1))
            bufs[i]:write(string.rep('x', 200))
        end
        assert.equal(consume(ur, uio), 9)
        assert.equal(peer:read(), 'foobarbaz')

        -- test that up to 1024 strings are transferred by one operation
        local strs = {}
        for i = 1, 1500 do
            strs[i] = tostring(i % 10)
        end
        local data = table.concat(strs)
        local buf = assert(uring.new_buf((unpack or table.unpack)(strs)))
        assert(uio[method](uio, sock:fd(), buf))
        assert.equal(consume(ur, uio), 1024)
        assert.equal(#buf, 476)
        assert(uio[method](uio, sock:fd(), buf))
        assert.equal(consume(ur, uio), 476)
        assert.equal(#buf, 0)
        assert.equal(read_after(peer, 0, 1500), data)

        -- test that the data remains after the operation is canceled
        local nfill = fill(ur, sock)
        buf = assert(uring.new_buf('foo', 'bar', 'baz'))
        assert(uio[method](uio, sock:fd(), buf, 7))
        assert.equal(ur:wait(0), 0)
        local ok, err = buf:read()
        assert.is_nil(ok)
        assert.equal(err.type, errno.EINPROGRESS)
        assert(uio:cancel())
        local n
        n, err = consume(ur, uio)
        assert.is_nil(n)
        assert.equal(err.type, errno.ECANCELED)
        assert.equal(err.op, method:match('_(.*)$'))
        assert.equal(#buf, 9)
        assert(uio[method](uio, sock:fd(), buf, 7))
        assert.equal(ur:wait(0), 0)
        assert.equal(read_after(peer, nfill, 7), 'foobarb')
        assert.equal(consume(ur, uio), 7)
        assert.equal(buf:read(), 'az')

        -- test that only the transferred data is removed
        strs = {}
        for i = 1, 16 do
            strs[i] = string.rep(tostring(i % 10), 100000)
        end
        data = table.concat(strs)
        buf = assert(uring.new_buf((unpack or table.unpack)(strs)))
        local ntotal = 0
        local str = ''
        local nop = 0
        while #buf > 0 do
            assert(uio[method](uio, sock:fd(), buf))
            n, err = consume(ur, uio)
            ntotal = ntotal + assert(n, err)
            assert.equal(#buf, #data - ntotal)
            str = str .. read_after(peer, 0, n)
            nop = nop + 1
        end
        assert.greater(nop, 1)
        assert.is_true(str == data)

        -- test that the operation can be discarded, whether or not it has been
        -- submitted
        fill(ur, sock)
        buf = assert(uring.new_buf('foo', 'bar'))
        for _, submitted in ipairs({
            true,
            false,
        }) do
            local dio = ur:new_io()
            assert(dio[method](dio, sock:fd(), buf))
            if submitted then
                assert.equal(ur:wait(0), 0)
            end
            assert(dio:discard())
            assert.equal(ur:wait(0), 0)
            assert.equal(#ur, 0)
            assert.equal(buf:space(), 0)
            assert(uio[method](uio, sock:fd(), buf))
            assert(uio:cancel())
            n, err = consume(ur, uio)
            assert.is_nil(n)
            assert.equal(err.type, errno.ECANCELED)
        end
        assert.equal(buf:read(), 'foobar')
        sock:close()
        peer:close()
    end
end

function testcase.prep_send_with_error()
    local ur = assert(uring.new())
    local uio = ur:new_io()
    local sock, peer = assert(socketpair())
    local buf = assert(uring.new_buf(8))
    local f, fd = new_file('')

    -- test that return an error if the operation is not acceptable
    local ok, err = uio:prep_send(sock:fd(), buf)
    assert.is_false(ok)
    assert.equal(err.type, errno.ENODATA)
    assert.equal(buf:write('foo'), 3)
    ok, err = uio:prep_send(sock:fd(), buf, 0)
    assert.is_false(ok)
    assert.equal(err.type, errno.EINVAL)
    assert.equal(#ur, 0)

    -- test that the data remains if the operation failed
    assert(uio:prep_send(fd, buf))
    local n
    n, err = consume(ur, uio)
    assert.is_nil(n)
    assert.equal(err.type, errno.ENOTSOCK)
    f:close()

    -- test that SIGPIPE, which terminates the process, is not raised
    peer:close()
    run_in_child(function()
        assert.is_true(ur:renew())
        assert(uio:prep_send(sock:fd(), buf))
        n, err = consume(ur, uio)
        assert.is_nil(n)
        assert.equal(err.type, errno.EPIPE)
        assert.equal(buf:read(), 'foo')
    end)
end

function testcase.prep_send_with_buffer_in_use()
    local ur = assert(uring.new())
    local sock, peer = assert(socketpair())
    local uio = ur:new_io()
    local rio = ur:new_io()
    local buf = assert(uring.new_buf(8))
    local nfill = fill(ur, sock)
    assert.equal(buf:write('foobar'), 6)
    assert(uio:prep_send(sock:fd(), buf))
    assert.equal(ur:wait(0), 0)

    -- test that nothing can be taken by others
    for _, method in ipairs({
        'prep_send',
        'prep_write',
    }) do
        local ok, err = rio[method](rio, sock:fd(), buf)
        assert.is_false(ok)
        assert.equal(err.type, errno.EINPROGRESS)
    end
    local str, err = buf:read()
    assert.is_nil(str)
    assert.equal(err.type, errno.EINPROGRESS)

    -- test that data can be received while the data is being sent
    assert(peer:write('A'))
    assert(rio:prep_recv(sock:fd(), buf))
    assert.equal(consume(ur, rio), 1)
    assert.equal(read_after(peer, nfill, 6), 'foobar')
    assert.equal(consume(ur, uio), 6)
    assert.equal(buf:read(), 'A')

    -- test that the data sent by the discarded operation is not removed
    assert.equal(buf:write('baz'), 3)
    assert(uio:prep_send(sock:fd(), buf))
    assert.equal(ur:wait(1), 1)
    assert(uio:discard())
    assert.equal(ur:wait(0), 0)
    assert.equal(peer:read(), 'baz')
    assert.equal(#buf, 3)

    -- test that the buffer is available after the ring is closed
    fill(ur, sock)
    assert(ur:new_io():prep_send(sock:fd(), buf))
    assert.equal(ur:wait(0), 0)
    assert.is_true(ur:close())
    assert.equal(buf:read(), 'baz')
end

function testcase.copy_through_single_buffer()
    local parts = {}
    for i = 1, 20000 do
        parts[i] = tostring(i)
    end
    local data = table.concat(parts, ',')
    local ur = assert(uring.new())
    local rio = assert(ur:new_io())
    local wio = assert(ur:new_io())
    local buf = assert(uring.new_buf(1000))
    local src, infd = new_file(data)
    local dst, outfd = new_file('')
    local eof = false

    local function submit()
        if not eof and not rio:is_pending() and buf:space() > 0 then
            assert(rio:prep_read(infd, buf, 700))
        end
        if not wio:is_pending() and #buf > 0 then
            assert(wio:prep_write(outfd, buf, 300))
        end
    end

    -- test that copy a file while reading and writing at the same time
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
    assert.is_true(eof)
    assert.equal(read_all(dst), data)
    src:close()
    dst:close()
end

function testcase.buffer_is_referenced_while_in_use()
    local ur = assert(uring.new())
    local sock, peer = assert(socketpair())
    local weak = setmetatable({}, {
        __mode = 'k',
    })
    local uio = ur:new_io()

    local function start(r, io)
        local buf = assert(uring.new_buf(1024 * 1024))
        weak[buf] = true
        assert(io:prep_read(sock:fd(), buf))
        assert.is_true(io:is_pending())
        assert.greater(#r, 0)
    end

    local function count()
        collectgarbage('collect')
        collectgarbage('collect')
        local n = 0
        for _ in pairs(weak) do
            n = n + 1
        end
        return n
    end

    -- test that the buffer is referenced until the operation is consumed
    start(ur, uio)
    assert.equal(ur:wait(0), 0)
    assert.equal(count(), 1)
    assert(peer:write('hello'))
    assert.equal(ur:wait(1), 1)
    assert.equal(count(), 1)
    assert.equal(consume(ur, uio), 5)
    assert.equal(count(), 0)

    -- test that the buffer is released even if the operation is discarded
    -- before it is submitted
    start(ur, uio)
    assert(uio:discard())
    assert.equal(ur:wait(0), 0)
    assert.equal(count(), 0)

    -- test that everything is collected while the operation is running
    do
        local other = assert(uring.new())
        weak[other] = true
        start(other, other:new_io())
        assert.equal(other:wait(0), 0)
        assert(peer:write('hello'))
    end
    assert.equal(count(), 0)

    -- test that the buffer is available again after the uring is collected,
    -- whether or not the operation has been submitted
    for _, submitted in ipairs({
        true,
        false,
    }) do
        local buf = assert(uring.new_buf(8))
        do
            local other = assert(uring.new())
            assert(other:new_io():prep_read(-1, buf))
            if submitted then
                assert.equal(other:wait(1), 1)
            end
        end
        local _, err = buf:write('foo')
        assert.equal(err.type, errno.EINPROGRESS)
        assert.equal(count(), 0)
        assert.equal(buf:write('foo'), 3)
        assert.equal(buf:read(), 'foo')
    end
end

function testcase.close_with_operations()
    local lfd, port = listen()
    local sock, peer = assert(socketpair())
    local ur = assert(uring.new())
    local uios = {}
    local bufs = {}

    local function prep_read(name)
        bufs[name] = assert(uring.new_buf(8))
        uios[name] = ur:new_io()
        assert(uios[name]:prep_read(sock:fd(), bufs[name]))
    end

    -- completed
    prep_read('completed')
    assert(peer:write('hello'))
    assert.equal(ur:wait(1), 1)
    local conn = connect(port)
    uios.accept = ur:new_io()
    assert(uios.accept:prep_accept(lfd))
    assert.equal(ur:wait(1), 2)
    -- running
    prep_read('running')
    prep_read('canceled')
    prep_read('discarded')
    assert.equal(ur:wait(0), 2)
    assert(uios.canceled:cancel())
    assert(uios.discarded:discard())
    -- not submitted
    prep_read('queued')
    prep_read('queued_and_discarded')
    assert(uios.queued_and_discarded:discard())
    assert.equal(#ur, 5)

    -- test that discard all operations
    assert.is_true(ur:close())
    assert.equal(#ur, 0)
    assert.is_nil(ur:consume())
    for _, uio in pairs(uios) do
        assert.is_false(uio:is_pending())
    end
    assert.is_true(testsock.is_closed(conn, 1000))

    -- test that the buffers can be used again without the data that has been
    -- read
    local other = assert(uring.new())
    for _, buf in pairs(bufs) do
        assert.equal(#buf, 0)
        assert.is_true(buf:clear())
        assert.equal(buf:write('foo'), 3)
        assert(peer:write('bar'))
        local uio = other:new_io()
        assert(uio:prep_read(sock:fd(), buf))
        assert.equal(other:wait(1), 1)
        assert.equal(consume(other, uio), 3)
        assert.equal(buf:read(), 'foobar')
    end
end

function testcase.close_in_child()
    local lfd, port = listen()
    local sock, peer = assert(socketpair())
    local ur = assert(uring.new())
    local buf = assert(uring.new_buf(8))
    local uio = ur:new_io()
    local queued = ur:new_io()

    assert(uio:prep_read(sock:fd(), buf))
    assert.equal(ur:wait(0), 0)
    assert(queued:prep_accept(lfd))

    -- test that close only the ring of the child process, even if it has not
    -- been able to renew the ring
    for _, renew in ipairs({
        false,
        true,
    }) do
        run_in_child(function()
            if renew then
                local lim = assert(rlimit('nofile'))
                assert(rlimit('nofile', 0))
                local ok, err = ur:renew()
                assert(rlimit('nofile', lim.cur))
                assert.is_false(ok)
                assert.equal(err.type, errno.EMFILE)
                assert.equal(#ur, 2)
                assert(uio:discard())
            end
            assert.is_true(ur:close())
            assert.equal(ur:fd(), -1)
            assert.equal(#ur, 0)
            assert.is_nil(ur:consume())
            assert.is_false(uio:is_pending())
            assert.is_false(queued:is_pending())
            assert.equal(buf:write('foo'), 3)
        end)
    end

    -- test that the operations of the parent process are still running
    assert.equal(#ur, 2)
    assert(peer:write('hello'))
    assert.equal(ur:wait(1), 1)
    assert.equal(consume(ur, uio), 5)
    assert.equal(buf:read(), 'hello')
    connect(port)
    assert.equal(ur:wait(1), 1)
    add_fd(assert(consume(ur, queued)))
end

function testcase.close_with_errors()
    run_in_child(function()
        local sock, peer = assert(socketpair())
        local ur = assert(uring.new())
        local buf = assert(uring.new_buf(8))

        assert(ur:new_io():prep_read(sock:fd(), buf))
        assert.equal(ur:wait(0), 0)
        local fd = ur:fd()
        testsock.inject_error('submit', errno.EAGAIN.code)
        testsock.inject_error('sync_cancel', errno.EINVAL.code)

        -- test that the ring is not closed while the buffer is in use
        local ok, err = ur:close()
        assert.is_false(ok)
        assert.equal(err.type, errno.EAGAIN)
        assert.equal(ur:fd(), fd)
        local _, werr = buf:write('foo')
        assert.equal(werr.type, errno.EINPROGRESS)

        -- test that it can be called again
        assert(peer:write('hello'))
        assert.is_true(ur:close())
        assert.equal(ur:fd(), -1)
        assert.equal(#buf, 0)
        assert.equal(buf:write('foo'), 3)
    end)
end

function testcase.ring_closed_by_others()
    local sock, peer = assert(socketpair())
    local buf = assert(uring.new_buf(8))
    local weak = setmetatable({}, {
        __mode = 'k',
    })

    do
        local ur = assert(uring.new(1))
        local uio = ur:new_io()
        assert(uio:prep_read(sock:fd(), buf))
        assert.equal(ur:wait(0), 0)
        assert(ur:new_io():prep_accept(sock:fd()))
        assert(close(ur:fd()))

        -- test that return an error if the request cannot be queued, and the
        -- operation is still pending
        for _, method in ipairs({
            'cancel',
            'discard',
        }) do
            local ok, err = uio[method](uio)
            assert.is_false(ok)
            assert.equal(err.type, errno.EBADF)
            assert.is_true(uio:is_pending())
        end
        assert.equal(#ur, 2)

        -- test that close returns an error
        local ok, err = ur:close()
        assert.is_false(ok)
        assert.equal(err.type, errno.EBADF)
    end
    weak[buf] = true
    buf = nil
    for _ = 1, 3 do
        collectgarbage('collect')
    end

    -- test that the buffer is never released, because it is unknown whether the
    -- kernel has finished using it
    assert.is_nil(buf)
    assert.not_nil(next(weak))
    assert(peer:write('hello'))
end

function testcase.uring_collected_with_errors()
    local major = tonumber(io.lines('/proc/sys/kernel/osrelease')():match('^%d+'))

    for _, v in ipairs({
        -- the kernel cannot allocate memory for the cancel requests
        {
            errors = {
                submit = errno.EAGAIN.code,
            },
            released = major >= 6,
        },
        -- the operations cannot be canceled at once before Linux 6.0
        {
            errors = {
                sync_cancel = errno.EINVAL.code,
            },
            released = true,
        },
        -- there is no way to cancel the operations
        {
            errors = {
                submit = errno.EAGAIN.code,
                sync_cancel = errno.EINVAL.code,
            },
            released = false,
        },
    }) do
        run_in_child(function()
            local lfd, port = listen()
            local sock, peer = assert(socketpair())
            local weak = setmetatable({}, {
                __mode = 'k',
            })
            local conns = {}

            do
                -- the submission queue has 4 entries
                local ur = assert(uring.new(4))
                for i = 1, 10 do
                    local buf = assert(uring.new_buf(16))
                    weak[buf] = true
                    assert(ur:new_io():prep_read(sock:fd(), buf))
                    assert(ur:new_io():prep_accept(lfd))
                    if i <= 3 then
                        conns[i] = connect(port)
                    end
                end
                assert.greater(assert(ur:wait(1)), 0)
                -- these are not submitted
                assert(ur:new_io():prep_accept(lfd))
                local uio = ur:new_io()
                assert(uio:prep_read(sock:fd(), assert(uring.new_buf(16))))
                assert(uio:discard())
                for name, code in pairs(v.errors) do
                    testsock.inject_error(name, code)
                end
            end
            local t = nanotime()
            for _ = 1, 3 do
                collectgarbage('collect')
            end
            t = nanotime() - t

            -- test that the buffers are released if the kernel has finished
            -- using them, otherwise it gives up in a finite time
            assert.equal(next(weak) == nil, v.released)
            assert.less(t, v.released and 0.5 or 10)
            for i = 1, #conns do
                assert.is_true(testsock.is_closed(conns[i], 1000))
            end
            -- the reads must not be completed by closing the peer
            assert(peer:fd())
        end)
    end
end

function testcase.cancel()
    local ur = assert(uring.new())
    local lfd, port = listen()
    local uio = ur:new_io('hello')

    -- test that return false without an error if there is no pending operation
    local ok, err = uio:cancel()
    assert.is_false(ok)
    assert.is_nil(err)

    for _, submitted in ipairs({
        true,
        false,
    }) do
        assert(uio:prep_accept(lfd))
        if submitted then
            assert.equal(ur:wait(0), 0)
        end

        -- test that the operation is pending until it is consumed
        assert.is_true(uio:cancel())
        assert.is_true(uio:is_pending())
        assert.equal(#ur, 1)

        -- test that only the operation is returned with ECANCELED
        assert.equal(ur:wait(1), 1)
        local op, udata, fd, operr = ur:consume()
        assert.rawequal(op, uio)
        assert.equal(udata, 'hello')
        assert.is_nil(fd)
        assert.equal(operr.type, errno.ECANCELED)
        assert.is_false(uio:is_pending())
        assert.equal(#ur, 0)
        assert.is_nil(ur:consume())
        assert.equal(ur:wait(0), 0)
    end

    -- test that the uring.io can be used again
    assert(uio:prep_accept(lfd))
    connect(port)
    assert.equal(ur:wait(1), 1)
    local _, _, fd = ur:consume()
    add_fd(assert(fd))
end

function testcase.cancel_completed_operation()
    local ur = assert(uring.new())
    local lfd, port = listen()
    local uio = ur:new_io()

    -- test that return the result if the operation has been completed
    connect(port)
    assert(uio:prep_accept(lfd))
    assert.equal(ur:wait(1), 1)
    assert.is_true(uio:cancel())
    assert.equal(ur:wait(1), 1)
    local op, _, fd = ur:consume()
    add_fd(assert(fd))
    assert.rawequal(op, uio)
    -- the completion of the request follows that of the operation
    assert.is_nil(ur:consume())
    assert.equal(#ur, 0)

    -- test that wait is not woken up by the cancel request itself
    connect(port)
    assert(uio:prep_accept(lfd))
    assert.equal(ur:wait(1), 1)
    assert.is_true(uio:cancel())
    _, _, fd = ur:consume()
    add_fd(assert(fd))
    local t = nanotime()
    assert.equal(ur:wait(0.05), 0)
    assert.greater_or_equal(nanotime() - t, 0.05)

    -- test that the request does not cancel the operation prepared after it
    connect(port)
    assert(uio:prep_accept(lfd))
    assert.equal(ur:wait(1), 1)
    assert.is_true(uio:cancel())
    _, _, fd = ur:consume()
    add_fd(assert(fd))
    assert(uio:prep_accept(lfd))
    assert.equal(ur:wait(0.05), 0)
    assert.is_true(uio:is_pending())
    connect(port)
    assert.equal(ur:wait(1), 1)
    _, _, fd = ur:consume()
    add_fd(assert(fd))
end

function testcase.cancel_more_operations_than_queue_sizes()
    -- the submission queue has 4 entries, and the completion queue has 8
    local ur = assert(uring.new(4))
    local lfd, port = listen()
    local nop = 100
    local uios = {}

    for i = 1, nop do
        uios[i] = ur:new_io(i)
        assert(uios[i]:prep_accept(lfd))
    end
    assert.equal(ur:wait(0), 0)

    -- test that every operation is returned exactly once, and only the
    -- requested ones are canceled
    for i = 1, nop, 2 do
        local ok, err = uios[i]:cancel()
        while not ok do
            -- older kernels refuse requests until completions are consumed
            assert.equal(err.type, errno.EBUSY)
            local op, udata, _, operr = ur:consume()
            assert(op)
            assert.equal(operr.type, errno.ECANCELED)
            uios[udata] = false
            ok, err = uios[i]:cancel()
        end
    end
    local n = assert(ur:wait(0))
    while n > 0 do
        -- test that wait returns the exact number of operations
        for _ = 1, n do
            local op, udata, fd, err = ur:consume()
            assert.rawequal(op, uios[udata])
            assert.is_nil(fd)
            assert.equal(err.type, errno.ECANCELED)
            assert.equal(udata % 2, 1)
            uios[udata] = false
        end
        n = assert(ur:wait(0))
    end
    assert.equal(#ur, nop / 2)

    -- test that the other operations are still running
    for _ = 1, nop / 2 do
        connect(port)
    end
    while #ur > 0 do
        assert.greater(assert(ur:wait(1)), 0)
        local op, udata, fd, err = ur:consume()
        while op do
            add_fd(assert(fd, err))
            assert.equal(udata % 2, 0)
            assert.rawequal(op, uios[udata])
            uios[udata] = false
            op, udata, fd, err = ur:consume()
        end
    end
    for i = 1, nop do
        assert.is_false(uios[i])
    end
end

function testcase.discard()
    local ur = assert(uring.new())
    local lfd, port = listen()

    -- test that do nothing if there is no pending operation
    local uio = ur:new_io()
    assert.is_true(uio:discard())
    assert(uio:prep_accept(lfd))

    -- test that the operation is not returned, whether or not it has been
    -- submitted
    for _, submitted in ipairs({
        true,
        false,
    }) do
        uio = ur:new_io()
        assert(uio:prep_accept(lfd))
        if submitted then
            assert.equal(ur:wait(0), 0)
        end
        assert.is_true(uio:discard())
        assert.is_true(uio:discard())
        assert.is_false(uio:is_pending())
        assert.is_false(uio:cancel())
        assert.equal(#ur, 1)
        assert.equal(ur:wait(0), 0)
        assert.is_nil(ur:consume())

        -- test that the uring.io cannot be used again
        local ok, err = uio:prep_accept(lfd)
        assert.is_false(ok)
        assert.equal(err.type, errno.EINVAL)
    end

    -- test that the other operation is still running
    local c = connect(port)
    assert.equal(ur:wait(1), 1)
    local op, _, fd = ur:consume()
    add_fd(assert(fd))
    assert.is_false(op:is_pending())
    assert.is_false(testsock.is_closed(c, 0))
    assert.equal(#ur, 0)
end

function testcase.discard_completed_operation()
    local ur = assert(uring.new())
    local lfd, port = listen()
    local uios = {}
    local conns = {}

    for i = 1, 3 do
        uios[i] = ur:new_io(i)
        assert(uios[i]:prep_accept(lfd))
        conns[i] = connect(port)
        assert.equal(ur:wait(1), i)
    end

    -- test that the discarded operation is not counted even if it is not at the
    -- head of the queue
    assert.is_true(uios[2]:discard())
    assert.equal(#ur, 2)
    assert.equal(ur:wait(0), 2)

    -- test that only the accepted connection of the discarded one is closed
    for _, i in ipairs({
        1,
        3,
    }) do
        local op, udata, fd = ur:consume()
        add_fd(assert(fd))
        assert.rawequal(op, uios[i])
        assert.equal(udata, i)
    end
    assert.is_nil(ur:consume())
    assert.is_false(testsock.is_closed(conns[1], 0))
    assert.is_true(testsock.is_closed(conns[2], 1000))
    assert.is_false(testsock.is_closed(conns[3], 0))
end

function testcase.discard_and_close()
    local ur = assert(uring.new())

    for _, submitted in ipairs({
        true,
        false,
    }) do
        local lfd, oldport = testsock.listen()
        local uio = ur:new_io()
        assert(uio:prep_accept(lfd))
        if submitted then
            assert.equal(ur:wait(0), 0)
        end
        assert.is_true(uio:discard())
        assert(close(lfd))

        -- test that neither the discarded operation nor its cancellation affects
        -- another socket that has the same descriptor number
        local fd, port = listen()
        assert.equal(fd, lfd)
        local c = connect(port)
        local newio = ur:new_io()
        assert(newio:prep_accept(fd))
        assert.equal(ur:wait(1), 1)
        local op, _, afd = ur:consume()
        add_fd(assert(afd))
        assert.rawequal(op, newio)
        assert.is_false(testsock.is_closed(c, 0))

        -- test that the closed socket no longer accepts a connection
        assert.throws(testsock.connect, oldport)
    end
end

function testcase.wait_with_discarded_operation()
    local ur = assert(uring.new())
    local lfd = listen()

    -- test that wait is not woken up by the discarded operation
    for _, submitted in ipairs({
        true,
        false,
    }) do
        local uio = ur:new_io()
        assert(uio:prep_accept(lfd))
        if submitted then
            assert.equal(ur:wait(0), 0)
        end
        assert(uio:discard())
        local t = nanotime()
        assert.equal(ur:wait(0.05), 0)
        t = nanotime() - t
        assert.greater_or_equal(t, 0.05)
        assert.less(t, 1)
    end
end

function testcase.discard_more_operations_than_queue_sizes()
    -- the submission queue has 4 entries, and the completion queue has 8
    local ur = assert(uring.new(4))
    local lfd, port = listen()
    local nop = 100
    local weak = setmetatable({}, {
        __mode = 'k',
    })

    do
        local uios = {}
        for i = 1, nop do
            uios[i] = ur:new_io(i)
            assert(uios[i]:prep_accept(lfd))
        end
        assert.equal(ur:wait(0), 0)
        for i = 1, nop - 1 do
            local ok, err = uios[i]:discard()
            while not ok do
                -- older kernels refuse requests until completions are consumed
                assert.equal(err.type, errno.EBUSY)
                assert.is_nil(ur:consume())
                ok, err = uios[i]:discard()
            end
            weak[uios[i]] = true
        end
    end
    assert.equal(#ur, 1)

    -- test that all of them are released
    assert.equal(ur:wait(0.05), 0)
    for _ = 1, 2 do
        collectgarbage('collect')
    end
    assert.is_nil(next(weak))

    -- test that the last operation is still running
    connect(port)
    assert.equal(ur:wait(1), 1)
    local _, udata, fd = ur:consume()
    add_fd(assert(fd))
    assert.equal(udata, nop)
end

function testcase.wait_timeout()
    local ur = assert(uring.new())
    local lfd = listen()
    local uio = ur:new_io()

    -- test that return 0 after the timeout, whether or not there are
    -- operations to submit
    assert(uio:prep_accept(lfd))
    for _ = 1, 2 do
        local t = nanotime()
        assert.equal(ur:wait(0.05), 0)
        t = nanotime() - t
        assert.greater_or_equal(t, 0.05)
        assert.less(t, 1)
    end

    -- test that return immediately if the timeout is 0
    local t = nanotime()
    assert.equal(ur:wait(0), 0)
    assert.less(nanotime() - t, 0.05)
end

function testcase.wait_interrupted()
    local ur = assert(uring.new())
    local lfd = listen()
    local uio = ur:new_io()

    -- test that return 0 if a signal interrupts the wait, whether or not there
    -- are operations to submit
    assert(uio:prep_accept(lfd))
    for _ = 1, 2 do
        testsock.alarm(50)
        assert.equal(ur:wait(), 0)
    end
    assert.is_true(uio:is_pending())
end

function testcase.wait_with_unconsumed()
    local ur = assert(uring.new())
    local lfd, port = listen()

    assert(ur:new_io(1):prep_accept(lfd))
    connect(port)
    assert.equal(ur:wait(), 1)

    -- test that return immediately and keep the unconsumed operation
    assert.equal(ur:wait(), 1)

    -- test that the prepared operation is submitted without waiting
    connect(port)
    assert(ur:new_io(2):prep_accept(lfd))
    assert.equal(ur:wait(), 2)
    for i = 1, 2 do
        local _, udata, fd = ur:consume()
        add_fd(assert(fd))
        assert.equal(udata, i)
    end
end

function testcase.more_operations_than_queue_sizes()
    -- the submission queue has 4 entries, and the completion queue has 8
    local ur = assert(uring.new(4))
    local lfd, port = listen()
    local nop = 100

    -- test that operations can be prepared beyond the size of the queue
    for i = 1, nop do
        assert(ur:new_io(i):prep_accept(lfd))
    end
    assert.equal(#ur, nop)
    assert.equal(ur:wait(0), 0)

    -- test that all operations are returned exactly once even if they do not
    -- fit in the completion queue
    for _ = 1, nop do
        connect(port)
    end
    local seen = {}
    local count = 0
    while count < nop do
        assert.greater(assert(ur:wait(1)), 0)
        local op, udata, fd = ur:consume()
        while op do
            add_fd(assert(fd))
            assert.is_nil(seen[udata])
            seen[udata] = true
            count = count + 1
            op, udata, fd = ur:consume()
        end
    end
    assert.equal(count, nop)
    assert.equal(#ur, 0)
    assert.equal(ur:wait(0), 0)
end

function testcase.pending_operation_is_not_collected()
    local ur = assert(uring.new())
    local lfd, port = listen()

    -- test that a pending uring.io is returned even if it is not referenced
    assert(ur:new_io({
        name = 'foo',
    }):prep_accept(lfd))
    collectgarbage('collect')
    collectgarbage('collect')
    connect(port)
    assert.equal(ur:wait(), 1)
    local op, udata, fd = ur:consume()
    add_fd(assert(fd))
    assert.match(op, '^io%.uring%.io: ', false)
    assert.equal(udata, {
        name = 'foo',
    })
end

function testcase.uring_is_collected_with_pending_operation()
    local lfd = listen()
    local weak = setmetatable({}, {
        __mode = 'k',
    })

    -- test that instances are collected even if an operation is pending
    do
        local ur = assert(uring.new())
        local uio = ur:new_io()
        uio:udata(ur)
        assert(uio:prep_accept(lfd))
        assert.equal(ur:wait(0), 0)
        weak[ur] = true
        weak[uio] = true
    end
    for _ = 1, 3 do
        collectgarbage('collect')
    end
    assert.is_nil(next(weak))
end

function testcase.uring_closes_unconsumed_descriptors()
    local lfd, port = listen()
    local conns = {}

    -- test that the accepted connections are closed when the uring is collected,
    -- even if they do not fit in the completion queue
    do
        local ur = assert(uring.new(4))
        for i = 1, 20 do
            local uio = ur:new_io()
            assert(uio:prep_accept(lfd))
            conns[i] = connect(port)
            assert.greater(assert(ur:wait(1)), 0)
            if i % 3 == 0 then
                assert(uio:discard())
            end
        end
        -- operations in progress and not submitted
        for _ = 1, 20 do
            assert(ur:new_io():prep_accept(lfd))
        end
    end
    for _ = 1, 3 do
        collectgarbage('collect')
    end
    for i = 1, #conns do
        assert.is_true(testsock.is_closed(conns[i], 1000))
    end

    -- test that the operations no longer accept a connection
    local c = connect(port)
    assert.is_false(testsock.is_closed(c, 50))
end

function testcase.uring_collected_in_child_process()
    local ur = assert(uring.new())
    local lfd, port = listen()
    local uio = ur:new_io()

    -- one operation is completed, and the other is running
    assert(ur:new_io():prep_accept(lfd))
    local c = connect(port)
    assert.equal(ur:wait(1), 1)
    assert(uio:prep_accept(lfd))
    assert.equal(ur:wait(0), 1)

    -- test that the operations of the parent are not affected
    run_in_child(function()
        ur = nil
        uio = nil
        for _ = 1, 3 do
            collectgarbage('collect')
        end
    end)
    assert.equal(#ur, 2)
    assert.equal(ur:wait(0), 1)
    local _, _, fd = ur:consume()
    add_fd(assert(fd))
    assert.is_false(testsock.is_closed(c, 0))
    connect(port)
    assert.equal(ur:wait(1), 1)
    local op
    op, _, fd = ur:consume()
    add_fd(assert(fd))
    assert.rawequal(op, uio)
end

function testcase.renew()
    local ur = assert(uring.new())
    local lfd, port = listen()
    local running = ur:new_io('running')
    local queued = ur:new_io('queued')

    assert(running:prep_accept(lfd))
    assert.equal(ur:wait(0), 0)
    assert(queued:prep_accept(lfd))

    -- test that do nothing in the process that created the ring
    local ringfd = ur:fd()
    assert.is_true(ur:renew())
    assert.equal(ur:fd(), ringfd)
    assert.equal(#ur, 2)

    run_in_child(function()
        -- test that the operations are returned as canceled without waiting
        assert.is_true(ur:renew())
        assert.is_true(testsock.getflags(ur:fd()))
        -- the descriptor of the old ring has been closed, so it can be reused
        assert.less_or_equal(ur:fd(), ringfd)
        assert.is_true(running:is_pending())
        assert.equal(#ur, 2)
        assert.equal(ur:wait(), 2)
        local seen = {}
        for i = 1, 2 do
            local op, udata, fd, err = ur:consume()
            assert.is_nil(fd)
            assert.equal(err.type, errno.ECANCELED)
            assert.is_false(op:is_pending())
            assert.equal(#ur, 2 - i)
            seen[udata] = op
        end
        assert.rawequal(seen.running, running)
        assert.rawequal(seen.queued, queued)
        assert.is_nil(ur:consume())
        assert.equal(ur:wait(0), 0)

        -- test that the uring can be used in the child process
        local clfd, cport = listen()
        assert(running:prep_accept(clfd))
        connect(cport)
        assert.equal(ur:wait(1), 1)
        local op, udata, fd = ur:consume()
        assert(fd)
        assert.rawequal(op, running)
        assert.equal(udata, 'running')

        -- test that a second call does nothing
        assert(queued:prep_accept(clfd))
        assert.is_true(ur:renew())
        assert.equal(ur:wait(0), 0)
        assert.is_true(queued:is_pending())
    end)

    -- test that the operations of the parent process are not affected
    assert.equal(#ur, 2)
    assert.equal(ur:wait(0), 0)
    connect(port)
    connect(port)
    for _ = 1, 2 do
        assert.greater(assert(ur:wait(1)), 0)
        local op, _, fd, err = ur:consume()
        assert(op)
        add_fd(assert(fd, err))
    end
    assert.equal(#ur, 0)
end

function testcase.renew_with_cancel_and_discard()
    local ur = assert(uring.new())
    local lfd = listen()
    local uios = {}

    for i = 1, 6 do
        uios[i] = ur:new_io(i)
        assert(uios[i]:prep_accept(lfd))
    end
    assert.equal(ur:wait(0), 0)
    -- the completions of these requests must not be expected in the new ring
    assert(uios[1]:cancel())
    assert(uios[2]:discard())

    run_in_child(function()
        assert.is_true(ur:renew())
        assert.equal(#ur, 5)

        -- test that the operations can be canceled or discarded
        assert.is_true(uios[3]:cancel())
        assert.is_true(uios[4]:discard())
        assert.is_false(uios[4]:is_pending())
        assert.equal(#ur, 4)

        -- test that the operations not yet returned are kept after forking
        -- the process again
        run_in_child(function()
            assert.is_true(ur:renew())
            assert.equal(#ur, 4)
            assert.equal(ur:wait(), 4)
        end)

        assert.equal(ur:wait(), 4)
        local seen = {}
        local op, udata, _, err = ur:consume()
        while op do
            assert.equal(err.type, errno.ECANCELED)
            assert.rawequal(op, uios[udata])
            seen[udata] = true
            op, udata, _, err = ur:consume()
        end
        assert.equal(seen, {
            [1] = true,
            [3] = true,
            [5] = true,
            [6] = true,
        })
        assert.equal(#ur, 0)

        -- test that nothing remains to be waited for
        local t = nanotime()
        assert.equal(ur:wait(0.05), 0)
        assert.greater_or_equal(nanotime() - t, 0.05)
        assert(uios[1]:prep_accept(lfd))

        -- test that instances are collected
        local weak = setmetatable({
            [ur] = true,
            [uios[4]] = true,
            [uios[5]] = true,
        }, {
            __mode = 'k',
        })
        ur, uios = nil, nil
        for _ = 1, 3 do
            collectgarbage('collect')
        end
        assert.is_nil(next(weak))
    end)
end

function testcase.renew_with_error()
    local ur = assert(uring.new())
    local lfd, port = listen()
    local uio = ur:new_io()

    assert(uio:prep_accept(lfd))
    assert.equal(ur:wait(0), 0)

    run_in_child(function()
        -- test that the ring of the parent process is not used even if a new
        -- ring cannot be created
        local lim = assert(rlimit('nofile'))
        assert(rlimit('nofile', 0))
        local ok, err = ur:renew()
        assert(rlimit('nofile', lim.cur))
        assert.is_false(ok)
        assert.equal(err.type, errno.EMFILE)
        assert.equal(ur:fd(), -1)
        assert.equal(#ur, 1)
        local n
        n, err = ur:wait(0)
        assert.is_nil(n)
        assert.equal(err.type, errno.EBADF)
        ok, err = ur:new_io():prep_accept(lfd)
        assert.is_false(ok)
        assert.equal(err.type, errno.EBADF)
        assert.is_nil(ur:consume())

        -- test that it can be called again
        assert.is_true(ur:renew())
        assert.equal(ur:wait(), 1)
        local op, _, _, operr = ur:consume()
        assert.rawequal(op, uio)
        assert.equal(operr.type, errno.ECANCELED)
    end)

    connect(port)
    assert.equal(ur:wait(1), 1)
    local _, _, fd = ur:consume()
    add_fd(assert(fd))
end

function testcase.methods_after_gc()
    local lfd = listen()
    local res

    -- test that the methods do not crash even if they are called from a
    -- finalizer that runs after the ring has been closed
    do
        local obj
        if newproxy then
            obj = newproxy(true)
        else
            obj = setmetatable({}, {
                __gc = true,
            })
        end
        local ur = assert(uring.new())
        local uio = ur:new_io()
        getmetatable(obj).__gc = function()
            local ok, perr = uio:prep_accept(lfd)
            local canceled = uio:cancel()
            local renewed, rerr = ur:renew()
            local n, werr = ur:wait(0)
            res = {
                ok = ok,
                perr = perr,
                n = n,
                werr = werr,
                canceled = canceled,
                renewed = renewed,
                rerr = rerr,
                op = ur:consume(),
            }
        end
    end
    for _ = 1, 3 do
        collectgarbage('collect')
    end
    assert.is_table(res)
    assert.is_false(res.ok)
    assert.equal(res.perr.type, errno.EBADF)
    assert.is_false(res.canceled)
    assert.is_false(res.renewed)
    assert.equal(res.rerr.type, errno.EBADF)
    assert.is_nil(res.n)
    assert.equal(res.werr.type, errno.EBADF)
    assert.is_nil(res.op)
end
