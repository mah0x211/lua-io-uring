local testcase = require('testcase')
local assert = require('assert')
local uring = require('io.uring')

if not uring.usable() then
    return
end

local errno = require('errno')
local rlimit = require('testcase.rlimit')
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

function testcase.after_each()
    for _, fd in ipairs(fds) do
        testsock.close(fd)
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
            local n, werr = ur:wait(0)
            res = {
                ok = ok,
                perr = perr,
                n = n,
                werr = werr,
                canceled = canceled,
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
    assert.is_nil(res.n)
    assert.equal(res.werr.type, errno.EBADF)
    assert.is_nil(res.op)
end
