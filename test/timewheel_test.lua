require('luacov')
local testcase = require('testcase')
local assert = require('assert')
local new_timewheel = require('act.timewheel')

-- number of seconds until the longest deadline that fits in the wheel
local WHEEL_SEC = 64 ^ 6 / 1000

function testcase.new()
    -- test that create new timewheel
    local w = new_timewheel(100)
    assert.equal(w:len(), 0)
    assert.is_nil(w:next(100))
    assert.match(w, '^act.timewheel: ', false)

    -- test that now must be finite number
    for _, v in ipairs({
        'foo',
        math.huge,
        0 / 0,
    }) do
        local err = assert.throws(new_timewheel, v)
        assert.match(err, 'finite number expected')
    end
end

function testcase.add()
    local w = new_timewheel(100)

    -- test that add items
    w:add('a', 101)
    w:add('b', 102)
    assert.equal(w:len(), 2)

    -- test that cannot add the same item
    local err = assert.throws(w.add, w, 'a', 103)
    assert.match(err, 'item is already registered')
    assert.equal(w:len(), 2)

    -- test that item must not be nil
    err = assert.throws(w.add, w, nil, 101)
    assert.match(err, 'item must not be nil')

    -- test that deadline must be finite number
    for _, v in ipairs({
        'foo',
        math.huge,
        -math.huge,
        0 / 0,
    }) do
        err = assert.throws(w.add, w, 'c', v)
        assert.match(err, 'finite number expected')
    end
    assert.equal(w:len(), 2)
end

function testcase.remove()
    local w = new_timewheel(100)
    w:add('a', 101)
    w:add('b', 101)
    w:add('c', 101)

    -- test that remove an item
    assert.is_true(w:remove('b'))
    assert.equal(w:len(), 2)

    -- test that return false if the item is not registered
    assert.is_false(w:remove('b'))
    assert.is_false(w:remove('unknown'))
    assert.equal(w:len(), 2)

    -- test that the removed item does not expire
    local list = {}
    assert.equal(w:expire(102, list), 2)
    assert.equal(list, {
        'a',
        'c',
    })

    -- test that return false if the item is already expired
    assert.is_false(w:remove('a'))

    -- test that the removed item can be added again
    w:add('b', 103)
    assert.is_true(w:remove('b'))
    assert.is_nil(w:next(102))
    w:add('b', 104)
    list = {}
    assert.equal(w:expire(103.5, list), 0)
    assert.equal(w:expire(104, list), 1)
    assert.equal(list, {
        'b',
    })
end

function testcase.expire()
    local w = new_timewheel(100)

    -- test that items do not expire before the deadline
    w:add('a', 100.0105)
    local list = {
        'exists',
    }
    assert.equal(w:expire(100.010, list), 0)
    assert.equal(w:len(), 1)

    -- test that the deadline is rounded up to 1 ms
    assert.equal(w:expire(100.0108, list), 0)
    assert.equal(w:expire(100.0111, list), 1)
    assert.equal(w:len(), 0)

    -- test that the expired item is appended to the list
    assert.equal(list, {
        'exists',
        'a',
    })

    -- test that the item whose deadline has already passed is expired
    list = {}
    w:add('b', 99)
    w:add('c', 100.0111)
    assert.equal(w:next(100.0111), 0)
    assert.equal(w:expire(100.0121, list), 2)
    assert.equal(list, {
        'b',
        'c',
    })

    -- test that nothing happens if the time goes backwards
    w:add('d', 100.020)
    assert.equal(w:expire(50, list), 0)
    assert.equal(w:expire(100.021, list), 1)
end

function testcase.expire_in_order_of_deadline()
    -- test that items of all levels expire in order of the deadline even if the
    -- time has advanced past all deadlines at once
    local w = new_timewheel(100)
    local expected = {}
    for i, sec in ipairs({
        0.005,
        0.063,
        0.064,
        0.065,
        4.095,
        4.096,
        5,
        262.144,
        300,
        16777.216,
        20000,
        1073741.824,
        2000000,
        WHEEL_SEC - 1,
        WHEEL_SEC,
        WHEEL_SEC + 1,
        WHEEL_SEC * 2.5,
    }) do
        expected[i] = i
        w:add(i, 100 + sec)
    end
    local list = {}
    assert.equal(w:expire(100 + WHEEL_SEC * 3, list), #expected)
    assert.equal(list, expected)
    assert.equal(w:len(), 0)
end

function testcase.expire_at_level_boundaries()
    -- test that the item expires on time regardless of the current tick and the
    -- level in which it is placed
    local function sec(tick)
        -- add a fraction to avoid rounding errors
        return (tick + 0.2) / 1000
    end
    for _, start in ipairs({
        1,
        63,
        64,
        4095,
        4096,
        262143,
        262144,
    }) do
        for _, span in ipairs({
            64,
            64 ^ 2,
            64 ^ 3,
            64 ^ 4,
            64 ^ 5,
            64 ^ 6,
        }) do
            for diff = -1, 1 do
                local w = new_timewheel(sec(0))
                assert.equal(w:expire(sec(start), {}), 0)
                local tick = start + span + diff
                w:add('a', sec(tick - 1))
                w:add('b', sec(start - 1))

                local list = {}
                assert.equal(w:expire(sec(start), list), 1)
                assert.equal(w:expire(sec(tick - 1), list), 0)
                assert.equal(w:expire(sec(tick), list), 1)
                assert.equal(list, {
                    'b',
                    'a',
                })
            end
        end
    end
end

function testcase.next()
    -- test that return seconds until the slot of the item
    local w = new_timewheel(100)
    w:add('a', 100.010)
    local sec = w:next(100)
    assert.greater(sec, 0.0099)
    assert.less(sec, 0.0111)

    -- test that return 0 if the time has passed
    assert.equal(w:next(101), 0)

    -- test that the time is based on the last call of expire
    w = new_timewheel(100)
    assert.equal(w:expire(200, {}), 0)
    w:add('a', 200.030)
    sec = w:next(200)
    assert.greater(sec, 0.0299)
    assert.less(sec, 0.0311)

    -- test that the item expires on time by repeating next and expire
    for _, delay in ipairs({
        0.05,
        0.1,
        30,
        3600,
        WHEEL_SEC + 10,
    }) do
        w = new_timewheel(100)
        w:add('a', 100 + delay)
        local now = 100
        local list = {}
        local ncall = 0
        while w:len() > 0 do
            ncall = ncall + 1
            assert.less(ncall, 20)
            -- add a small number to avoid rounding errors
            now = now + w:next(now) + 0.00001
            w:expire(now, list)
        end
        assert.equal(list, {
            'a',
        })
        assert.greater_or_equal(now, 100 + delay)
        assert.less(now, 100 + delay + 0.0015)
    end
end

function testcase.next_after_remove()
    -- test that next may return the time of the removed item, and it is updated
    -- by expire
    local w = new_timewheel(100)
    w:add('a', 100.010)
    w:add('b', 130)
    assert.is_true(w:remove('a'))
    local sec = w:next(100)
    assert.less(sec, 0.0111)

    local list = {}
    assert.equal(w:expire(100.011, list), 0)
    assert.greater(w:next(100.011), 1)

    -- test that the time of the removed item is not used if all items are removed
    w = new_timewheel(100)
    w:add('a', 100.010)
    assert.is_true(w:remove('a'))
    w:add('b', 130)
    assert.greater(w:next(100), 1)
end

function testcase.add_many_items()
    -- test that the wheel holds more items than the initial capacity
    local w = new_timewheel(100)
    for _ = 1, 2 do
        local expected = {}
        for i = 1, 1000 do
            w:add(i, 101 + i / 100)
            expected[i] = i
        end
        for i = 1000, 501, -1 do
            assert.is_true(w:remove(i))
            expected[i] = nil
        end
        assert.equal(w:len(), 500)

        local list = {}
        assert.equal(w:expire(100, list), 0)
        for i = 501, 1000 do
            w:add(i, 101 + i / 100)
            expected[i] = i
        end
        assert.equal(w:len(), 1000)
        for i = 1, 1000 do
            assert(w:remove(i))
            w:add(i, 100)
        end
        assert.equal(w:expire(100.001, list), 1000)
        assert.equal(list, expected)
    end
end

function testcase.reuse_released_nodes()
    local w = new_timewheel(100)
    local function add_and_release()
        for i = 1, 1000 do
            w:add(i, 101)
        end
        for i = 1, 500 do
            w:remove(i)
        end
        assert.equal(w:expire(101, {}), 500)
        collectgarbage('collect')
        collectgarbage('collect')
        return collectgarbage('count')
    end

    -- test that the memory usage does not increase by repeating the same
    -- operations. it increases by more than 100 KB if the nodes are not reused.
    local before = add_and_release()
    for _ = 1, 10 do
        add_and_release()
    end
    assert.less(add_and_release() - before, 50)
end

function testcase.release_items()
    -- test that the items are referenced only while they are registered
    local w = new_timewheel(100)
    local weak = setmetatable({}, {
        __mode = 'k',
    })
    local function add(deadline)
        local item = {}
        weak[item] = true
        w:add(item, deadline)
        return item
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

    add(101)
    w:remove(add(102))
    assert.equal(count(), 1)
    assert.equal(w:expire(103, {}), 1)
    assert.equal(count(), 0)

    -- test that the items that refer to the wheel are collected with the wheel
    add(200).wheel = w
    assert.equal(count(), 1)
    w = nil
    assert.equal(count(), 0)
end

--- find_earliest returns the earliest deadline
--- @param deadlines table<any, number>
--- @return number? deadline nil if deadlines is empty
local function find_earliest(deadlines)
    local earliest
    for _, deadline in pairs(deadlines) do
        if not earliest or deadline < earliest then
            earliest = deadline
        end
    end
    return earliest
end

--- check throws an error if ok is false. it is used instead of the assert module
--- to reduce the test time, because it is called many times.
--- @param ok boolean
--- @param msg string
local function check(ok, msg)
    if not ok then
        error(msg, 2)
    end
end

function testcase.compare_with_simple_list()
    -- test that the result matches the invariants checked with a simple list
    -- for random operations
    local EPS = 0.000001
    -- upper limits of random seconds for deadlines and elapsed time
    local LIMITS = {
        0.01,
        0.1,
        5,
        300,
        20000,
        2000000,
        WHEEL_SEC * 2,
    }
    math.randomseed(20261223)
    for _ = 1, 5 do
        local now = math.random() * 1000000
        local w = new_timewheel(now)
        local deadlines = {}
        local nitem = 0
        local id = 0
        for _ = 1, 300 do
            local op = math.random(10)
            if op <= 5 then
                id = id + 1
                deadlines[id] = now + math.random() *
                                    LIMITS[math.random(#LIMITS)]
                nitem = nitem + 1
                w:add(id, deadlines[id])
            elseif op <= 7 then
                local item = math.random(id + 1)
                local registered = deadlines[item] ~= nil
                check(w:remove(item) == registered, 'unexpected result')
                if registered then
                    deadlines[item] = nil
                    nitem = nitem - 1
                end
            else
                now = now + math.random() * LIMITS[math.random(#LIMITS)]
                local list = {}
                check(w:expire(now, list) == #list, 'unexpected result')
                for _, item in ipairs(list) do
                    local deadline = deadlines[item]
                    check(deadline ~= nil, 'expired more than once')
                    check(deadline <= now + EPS, 'expired before deadline')
                    deadlines[item] = nil
                    nitem = nitem - 1
                end
                local earliest = find_earliest(deadlines) or now
                check(earliest + 0.001 + EPS > now, 'left over 1 ms')
                check(now + (w:next(now) or 0) <= math.max(earliest, now) +
                          0.001 + EPS, 'next exceeds the earliest deadline')
            end
            check(w:len() == nitem, 'unexpected length')
            check((w:next(now) == nil) == (nitem == 0), 'unexpected next')
        end
    end
end
