require('luacov')
local testcase = require('testcase')
local runq = require('act.runq')
local gettime = require('time.clock').gettime

function testcase.new()
    -- test that create new runq
    local q = runq.new()
    assert.equal(q:len(), 0)

    -- test that throws an error if attempt to newindex
    local err = assert.throws(function()
        q.foo = 'bar'
    end)
    assert.match(err, 'attempt to protected value')
end

function testcase.push()
    local q = runq.new()

    -- test that push callee to runq
    local callee = {
        call = function()
        end,
    }
    q:push(callee, 1)
    q:push({
        call = function()
        end,
    }, 2)
    assert.equal(q:len(), 2)

    -- test that cannot add same callee
    local err = assert.throws(q.push, q, callee, 1)
    assert.match(err, 'callee is already registered')

    -- test that callee must has a function in call field
    err = assert.throws(q.push, q, {})
    assert.match(err, 'callee must have a call method')

    -- test that sec must be unsigned number
    err = assert.throws(q.push, q, {
        call = function()
        end,
    }, -1)
    assert.match(err, 'sec must be unsigned number or nil')
end

function testcase.remove()
    local q = runq.new()
    local a = {
        call = function()
        end,
    }
    local b = {
        call = function()
        end,
    }
    q:push(a)
    q:push(b)

    -- test that remove the pushed callees
    q:remove(a)
    assert.equal(q:len(), 1)
    q:remove(b)
    assert.equal(q:len(), 0)
end

function testcase.consume()
    local q = runq.new()
    local res = {}
    local a = {
        call = function()
            res[1] = 'a'
        end,
    }
    local b = {
        call = function()
            res[2] = 'b'
        end,
    }
    local c = {
        call = function()
            res[3] = 'c'
        end,
    }
    q:push(a)
    q:push(b)
    q:push(c)

    -- test that invoking the callee.call method
    local sec = q:consume()
    while sec ~= -1 do
        sec = q:consume()
    end
    assert.equal(res, {
        'a',
        'b',
        'c',
    })

    -- test that returns remaining msec
    q:push(a, 0.1)
    assert.less_or_equal(q:consume(), 0.1)
end

function testcase.consume_all_callees_in_a_pass()
    local q = runq.new()
    local res = {}
    local function new_callee(name, fn)
        return {
            call = function(self)
                res[#res + 1] = name
                if fn then
                    fn(self)
                end
            end,
        }
    end

    -- test that all callees are called in the order they were pushed
    q:push(new_callee('a'))
    q:push(new_callee('b'), 0)
    q:push(new_callee('c'))
    assert.equal(q:len(), 3)
    assert.equal(q:consume(), -1)
    assert.equal(q:len(), 0)
    assert.equal(res, {
        'a',
        'b',
        'c',
    })

    -- test that callees pushed during the pass are called in the next pass
    res = {}
    q:push(new_callee('a', function(self)
        if #res < 3 then
            q:push(self)
        end
    end))
    q:push(new_callee('b'))
    assert.equal(q:consume(), 0)
    assert.equal(res, {
        'a',
        'b',
    })
    assert.equal(q:len(), 1)
    assert.equal(q:consume(), -1)
    assert.equal(res, {
        'a',
        'b',
        'a',
    })

    -- test that returns -1 if there is no callee
    assert.equal(q:consume(), -1)

    -- test that returns the remaining seconds after calling the callees
    res = {}
    local timer = new_callee('timer')
    q:push(timer, 10)
    q:push(new_callee('a'))
    local sec = q:consume()
    assert.greater(sec, 0)
    assert.less_or_equal(sec, 10.001)
    assert.equal(res, {
        'a',
    })
    q:remove(timer)

    -- test that all expired callees are called in a pass
    res = {}
    for i = 1, 100 do
        q:push(new_callee(i), i / 100000)
    end
    assert.equal(q:len(), 100)
    local t = gettime() + 0.005
    repeat
    until gettime() > t
    assert.equal(q:consume(), -1)
    assert.equal(#res, 100)
    assert.equal(q:len(), 0)
end

function testcase.remove_during_pass()
    local q = runq.new()
    local res = {}
    local function new_callee(name, fn)
        return {
            call = function()
                res[#res + 1] = name
                if fn then
                    fn()
                end
            end,
        }
    end

    -- test that the callee removed during the pass is not called, and that the
    -- callee pushed again is called once in the next pass
    local b = new_callee('b')
    local c = new_callee('c')
    q:push(new_callee('a', function()
        q:remove(b)
        q:remove(c)
        q:push(c)
        local err = assert.throws(q.push, q, c)
        assert.match(err, 'callee is already registered')
    end))
    q:push(b)
    q:push(c)
    assert.equal(q:consume(), 0)
    assert.equal(res, {
        'a',
    })
    assert.equal(q:len(), 1)
    assert.equal(q:consume(), -1)
    assert.equal(res, {
        'a',
        'c',
    })

    -- test that the callee waiting for the deadline can be removed and pushed
    res = {}
    q:push(b, 10)
    q:push(c, 10)
    q:push(new_callee('a', function()
        q:remove(b)
        q:push(b)
        q:remove(c)
    end))
    assert.equal(q:len(), 3)
    assert.equal(q:consume(), 0)
    assert.equal(q:consume(), -1)
    assert.equal(res, {
        'a',
        'b',
    })

    -- test that the callee removed before the pass is not called
    res = {}
    q:push(b)
    q:push(c)
    q:remove(b)
    assert.equal(q:consume(), -1)
    assert.equal(res, {
        'c',
    })

    -- test that the expired callee removed during the pass is not called
    res = {}
    q:push(new_callee('a', function()
        q:remove(b)
    end), 0.001)
    q:push(b, 0.002)
    local t = gettime() + 0.004
    repeat
    until gettime() > t
    assert.equal(q:consume(), -1)
    assert.equal(res, {
        'a',
    })

    -- test that the callee that is not registered is ignored
    q:remove(b)
    assert.equal(q:len(), 0)
end

function testcase.sleep()
    local q = runq.new()
    local callee = {
        call = function()
        end,
    }

    -- test that return immdiately if no executable callee in run-q
    local t = gettime()
    assert.is_true(q:sleep())
    t = gettime() - t
    assert.greater_or_equal(t, 0.0)
    assert.less_or_equal(t, 0.001)

    -- test that return immdiately if executable callee is in run-q
    q:push(callee)
    t = gettime()
    assert.is_true(q:sleep())
    t = gettime() - t
    assert.greater_or_equal(t, 0.0)
    assert.less_or_equal(t, 0.001)
    q:consume()

    -- test that sleep until callee is ready to execute
    q:push(callee, 0.1)
    t = gettime()
    assert.is_true(q:sleep())
    t = gettime() - t
    assert.greater_or_equal(t, 0.09)
    assert.less(t, 0.11)
end

