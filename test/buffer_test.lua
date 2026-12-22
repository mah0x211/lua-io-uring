local testcase = require('testcase')
local assert = require('assert')
local uring = require('io.uring')

if not uring.usable() then
    return
end

local errno = require('errno')

function testcase.new_buf()
    -- test that create a buffer with the capacity
    local buf = assert(uring.new_buf(10))
    assert.match(buf, '^io%.uring%.buffer: ', false)
    assert.equal(#buf, 0)
    assert.equal(buf:space(), 10)

    -- test that return an error if the size is less than 1
    for _, size in ipairs({
        0,
        -1,
    }) do
        local err
        buf, err = uring.new_buf(size)
        assert.is_nil(buf)
        assert.equal(err.type, errno.EINVAL)
    end

    -- test that throws an error if the arguments are invalid
    local err = assert.throws(uring.new_buf)
    assert.match(err, 'integer or string expected')
    err = assert.throws(uring.new_buf, {})
    assert.match(err, 'integer or string expected')
    err = assert.throws(uring.new_buf, 1, 'foo')
    assert.match(err, 'no argument expected after the size')
    err = assert.throws(uring.new_buf, 'foo', 1)
    assert.match(err, 'string expected')
end

function testcase.write_and_read()
    local buf = assert(uring.new_buf(8))

    -- test that return nil if the buffer is empty
    assert.is_nil(buf:read())
    assert.is_nil(buf:read(0))

    -- test that only the part that fits in the space is stored
    assert.equal(buf:write(''), 0)
    assert.equal(buf:write('hello'), 5)
    assert.equal(#buf, 5)
    assert.equal(buf:space(), 3)
    assert.equal(buf:write('world'), 3)
    assert.equal(#buf, 8)
    assert.equal(buf:space(), 0)
    assert.equal(buf:write('!'), 0)

    -- test that take the data up to the specified size
    assert.equal(buf:read(0), '')
    assert.equal(#buf, 8)
    assert.equal(buf:read(3), 'hel')
    assert.equal(#buf, 5)
    assert.equal(buf:space(), 3)
    assert.equal(buf:read(100), 'lowor')
    assert.equal(#buf, 0)
    assert.equal(buf:space(), 8)
    assert.is_nil(buf:read())

    -- test that binary data is kept
    assert.equal(buf:write('a\0b\0'), 4)
    assert.equal(buf:read(), 'a\0b\0')

    -- test that throws an error if the arguments are invalid
    local err = assert.throws(buf.read, buf, -1)
    assert.match(err, 'must not be negative')
    err = assert.throws(buf.read, buf, 'foo')
    assert.match(err, 'number expected')
    err = assert.throws(buf.write, buf)
    assert.match(err, 'string expected')
end

function testcase.wrap_around()
    -- test that the order of the data is kept at any position and size
    for cap = 1, 7 do
        local buf = assert(uring.new_buf(cap))
        local expect = ''
        local c = 0
        for i = 1, 200 do
            local str = ''
            for _ = 1, i % (cap + 2) do
                str = str .. string.char(65 + c % 26)
                c = c + 1
            end
            local n = buf:write(str)
            assert.equal(n, math.min(#str, cap - #expect))
            expect = expect .. str:sub(1, n)
            assert.equal(#buf, #expect)
            assert.equal(buf:space(), cap - #expect)

            n = i % 3 + 1
            local res = buf:read(n)
            assert.equal(res or '', expect:sub(1, n))
            expect = expect:sub(n + 1)
        end
        assert.equal(buf:read() or '', expect)
    end
end

function testcase.clear()
    local buf = assert(uring.new_buf(8))

    -- test that remove all data
    assert.is_true(buf:clear())
    assert.equal(buf:write('foobar'), 6)
    assert.equal(buf:read(4), 'foob')
    assert.equal(buf:write('bazqu'), 5)
    assert.is_true(buf:clear())
    assert.equal(#buf, 0)
    assert.equal(buf:space(), 8)
    assert.is_nil(buf:read())
    assert.equal(buf:write('hello'), 5)
    assert.equal(buf:read(), 'hello')
end

function testcase.new_buf_with_strings()
    -- test that the buffer contains the string, and nothing can be added
    local str = 'hello world'
    local buf = assert(uring.new_buf(str))
    assert.equal(#buf, 11)
    assert.equal(buf:space(), 0)
    assert.equal(buf:read(6), 'hello ')
    assert.equal(#buf, 5)
    assert.equal(buf:space(), 0)
    local n, err = buf:write('x')
    assert.is_nil(n)
    assert.equal(err.type, errno.EPERM)
    assert.equal(buf:read(), 'world')
    assert.is_nil(buf:read())
    assert.equal(str, 'hello world')

    -- test that nothing can be added even after it becomes empty
    assert.equal(buf:space(), 0)
    n, err = buf:write('x')
    assert.is_nil(n)
    assert.equal(err.type, errno.EPERM)

    -- test that an empty string makes an empty buffer
    buf = assert(uring.new_buf(''))
    assert.equal(#buf, 0)
    assert.is_nil(buf:read())
    n, err = buf:write('x')
    assert.is_nil(n)
    assert.equal(err.type, errno.EPERM)

    -- test that two or more strings are handled as a single piece of data
    local all = 'foobarbazqux'
    for i = 1, #all do
        buf = assert(uring.new_buf('', 'foo', 'b', '', 'arbaz', 'qux', ''))
        assert.equal(#buf, #all)
        local pos = 1
        while pos <= #all do
            assert.equal(buf:read(i), all:sub(pos, pos + i - 1))
            pos = pos + i
            assert.equal(#buf, math.max(#all - pos + 1, 0))
        end
        assert.is_nil(buf:read())
    end

    -- test that remove all data
    buf = assert(uring.new_buf('foo', 'bar'))
    assert.equal(buf:read(1), 'f')
    assert.is_true(buf:clear())
    assert.equal(#buf, 0)
    assert.is_nil(buf:read())
end

function testcase.release_strings()
    local size = 1024 * 1024

    local function new_string(c)
        -- Lua 5.5 does not count the memory of a large string created by the
        -- string.rep, so concatenate it to create another string
        return c:rep(size - 1) .. c
    end

    local function get_mbytes()
        collectgarbage('collect')
        collectgarbage('collect')
        return math.floor(collectgarbage('count') / 1024 + 0.5)
    end

    -- test that the strings are kept while they are needed
    local base = get_mbytes()
    local buf = assert(uring.new_buf(new_string('a'), new_string('b'),
                                     new_string('c')))
    assert.equal(get_mbytes() - base, 3)

    -- test that each string is released when all of its data has been taken
    local str = buf:read(size - 1)
    assert.equal(str, ('a'):rep(size - 1))
    str = nil
    assert.equal(get_mbytes() - base, 3)
    assert.equal(buf:read(2), 'ab')
    assert.equal(get_mbytes() - base, 2)

    -- test that the rest are released by clear
    assert.is_true(buf:clear())
    assert.equal(get_mbytes() - base, 0)
    assert.equal(#buf, 0)
    assert.is_nil(str)
end
