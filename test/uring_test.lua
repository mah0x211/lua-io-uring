local testcase = require('testcase')
local assert = require('assert')
local uring = require('io.uring')

if not uring.usable() then
    function testcase.usable()
        -- test that return false on unsupported platform
        assert.is_false(uring.usable())
    end

    function testcase.new()
        -- test that throws an error on a platform without io_uring, and that
        -- return an error if the system does not permit to use it
        local ok, ur, err = pcall(uring.new)
        if ok then
            assert.is_nil(ur)
            assert.not_nil(err)
        else
            assert.match(ur, 'io_uring is not supported on this platform')
        end
    end

    function testcase.new_buf()
        -- test that throws an error on a platform without io_uring
        local ok, buf = pcall(uring.new_buf, 1)
        if not ok then
            assert.match(buf, 'io_uring is not supported on this platform')
        end
    end

    return
end

local errno = require('errno')
local readdir = require('testcase.readdir')
local rlimit = require('testcase.rlimit')

local function count_fds()
    local n = 0
    readdir('/proc/self/fd', function()
        n = n + 1
    end)
    return n
end

local function count_mappings()
    local n = 0
    for line in io.lines('/proc/self/maps') do
        if line:find('io_uring', 1, true) then
            n = n + 1
        end
    end
    return n
end

local function get_queue_sizes(ur)
    local sizes = {}
    for line in io.lines('/proc/self/fdinfo/' .. ur:fd()) do
        local name, mask = line:match('^(%a+)Mask:%s*(0x%x+)')
        if name then
            sizes[name] = tonumber(mask) + 1
        end
    end
    return sizes.Sq, sizes.Cq
end

function testcase.usable()
    -- test that return true on supported platform
    assert.is_true(uring.usable())
end

function testcase.new()
    -- test that create a new ring
    local ur = assert(uring.new())
    assert.match(ur, '^io%.uring: ', false)
end

function testcase.new_with_sqsize()
    -- test that the completion queue is twice as large as the submission queue
    for _, v in ipairs({
        {
            sq = 256,
            cq = 512,
        },
        {
            sqsize = 1,
            sq = 1,
            cq = 2,
        },
        {
            -- rounded up to a power of two
            sqsize = 5000,
            sq = 8192,
            cq = 16384,
        },
        {
            sqsize = 32768,
            sq = 32768,
            cq = 65536,
        },
    }) do
        local ur = assert(uring.new(v.sqsize))
        local sq, cq = get_queue_sizes(ur)
        assert.equal(sq, v.sq)
        assert.equal(cq, v.cq)
    end

    -- test that return an error if the size is out of range
    for _, sqsize in ipairs({
        -1,
        0,
        32769,
        2 ^ 32 + 1,
    }) do
        local ur, err = uring.new(sqsize)
        assert.is_nil(ur)
        assert.equal(err.type, errno.EINVAL)
    end

    -- test that throws an error if the size is not an integer
    local err = assert.throws(uring.new, 'foo')
    assert.match(err, 'number expected')
end

function testcase.new_with_error()
    local lim = assert(rlimit('nofile'))

    -- test that return an error if a descriptor cannot be allocated
    assert(rlimit('nofile', 0))
    local usable = uring.usable()
    local ur, err = uring.new()
    assert(rlimit('nofile', lim.cur))
    assert.is_false(usable)
    assert.is_nil(ur)
    assert.equal(err.type, errno.EMFILE)
end

function testcase.fd()
    local ur1 = assert(uring.new())
    local ur2 = assert(uring.new())

    -- test that return the descriptor of each ring
    assert.is_uint(ur1:fd())
    assert.is_uint(ur2:fd())
    assert.not_equal(ur1:fd(), ur2:fd())

    -- test that the close-on-exec flag is set
    local flags
    for line in io.lines('/proc/self/fdinfo/' .. ur1:fd()) do
        flags = flags or line:match('^flags:%s*(%d+)')
    end
    -- O_CLOEXEC is 02000000
    assert.equal(math.floor(tonumber(flags, 8) / tonumber('2000000', 8)) % 2, 1)
end

function testcase.close()
    collectgarbage('collect')
    local nfd = count_fds()
    local nmap = count_mappings()
    local ur = assert(uring.new())
    local uio = ur:new_io()

    -- test that release the descriptor and mappings
    assert.is_true(ur:close())
    assert.equal(count_fds(), nfd)
    assert.equal(count_mappings(), nmap)
    assert.equal(ur:fd(), -1)
    assert.equal(#ur, 0)

    -- test that do nothing if it is already closed
    assert.is_true(ur:close())

    -- test that the ring cannot be used
    for _, fn in ipairs({
        function()
            return ur:wait()
        end,
        function()
            return ur:renew()
        end,
        function()
            return uio:prep_accept(0)
        end,
        function()
            return ur:new_io():prep_read(0, assert(uring.new_buf(1)))
        end,
    }) do
        local ok, err = fn()
        assert(not ok)
        assert.equal(err.type, errno.EBADF)
    end
    assert.is_nil(ur:consume())
    assert.is_false(uio:is_pending())
    assert.is_false(uio:cancel())
    assert.is_true(uio:discard())
end

function testcase.release_resources()
    collectgarbage('collect')
    local nfd = count_fds()
    local nmap = count_mappings()

    -- test that usable does not leave a ring
    assert.is_true(uring.usable())
    assert.equal(count_fds(), nfd)
    assert.equal(count_mappings(), nmap)

    -- test that descriptor and mappings are released by gc
    local ur = assert(uring.new())
    assert.equal(count_fds(), nfd + 1)
    assert.greater(count_mappings(), nmap)
    assert(ur:fd())
    ur = nil -- luacheck: ignore
    collectgarbage('collect')
    collectgarbage('collect')
    assert.equal(count_fds(), nfd)
    assert.equal(count_mappings(), nmap)
end
