--
-- Copyright (C) 2016-present Masatoshi Fukunaga
--
-- Permission is hereby granted, free of charge, to any person obtaining a copy
-- of this software and associated documentation files (the "Software"), to deal
-- in the Software without restriction, including without limitation the rights
-- to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
-- copies of the Software, and to permit persons to whom the Software is
-- furnished to do so, subject to the following conditions:
--
-- The above copyright notice and this permission notice shall be included in
-- all copies or substantial portions of the Software.
--
-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
-- IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
-- FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.  IN NO EVENT SHALL THE
-- AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
-- LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
-- OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
-- THE SOFTWARE.
--
-- lib/runq.lua
-- lua-act
-- Created by Masatoshi Teruya on 16/12/24.
--
--- file scope variables
local rawset = rawset
local type = type
local is_unsigned = require('act.aux').is_unsigned
local new_timewheel = require('act.timewheel')
local gettime = require('time.clock').gettime
local sleep = require('time.sleep')
--- constants
local OP_RUNQ = require('act.aux').OP_RUNQ
--- position of the callee that is waiting for the deadline
local IN_WHEEL = 0

--- @class act.runq
--- @field wheel act.timewheel callees waiting for the deadline
--- @field ready table<integer, act.callee|false> callees to be called in the next pass
--- @field nready integer number of slots used in the ready
--- @field batch table<integer, act.callee|false> callees being called in the current pass
--- @field positions table<act.callee, integer> positions in the ready or the batch
--- @field nqueued integer number of callees in the ready and the batch
local RunQ = {}

function RunQ:__newindex()
    error('attempt to protected value', 2)
end

--- init
--- @return act.runq
function RunQ:init()
    rawset(self, 'wheel', new_timewheel(gettime()))
    rawset(self, 'ready', {})
    rawset(self, 'nready', 0)
    rawset(self, 'batch', {})
    rawset(self, 'positions', {})
    rawset(self, 'nqueued', 0)
    return self
end

--- expire moves the callees whose deadline has been reached to the ready
--- @param self act.runq
--- @param now number
--- @return integer n number of callees moved
local function expire(self, now)
    local ready = self.ready
    local nready = self.nready
    local n = self.wheel:expire(now, ready)
    if n > 0 then
        local positions = self.positions
        for pos = nready + 1, nready + n do
            positions[ready[pos]] = pos
        end
        self.nready = nready + n
        self.nqueued = self.nqueued + n
    end
    return n
end

--- push a callee to be called in the next pass, or after sec seconds
--- @param callee act.callee
--- @param sec? number
function RunQ:push(callee, sec)
    -- check arguments
    assert(callee and type(callee.call) == 'function',
           'callee must have a call method')
    assert(sec == nil or is_unsigned(sec), 'sec must be unsigned number or nil')
    assert(self.positions[callee] == nil, 'callee is already registered')

    if sec == nil or sec == 0 then
        -- no deadline is needed to call as soon as possible
        local pos = self.nready + 1
        self.ready[pos] = callee
        self.positions[callee] = pos
        self.nready = pos
        self.nqueued = self.nqueued + 1
        return
    end
    self.wheel:add(callee, gettime() + sec)
    self.positions[callee] = IN_WHEEL
end

--- remove
--- @param callee act.callee
function RunQ:remove(callee)
    local pos = self.positions[callee]
    if not pos then
        return
    end

    self.positions[callee] = nil
    if pos == IN_WHEEL then
        self.wheel:remove(callee)
        return
    end

    self.nqueued = self.nqueued - 1
    if self.batch[pos] == callee then
        self.batch[pos] = false
    else
        self.ready[pos] = false
    end
end

--- consume calls all callees that are ready at the start of this pass.
--- callees pushed during this pass are left to the next pass so that the caller
--- can check for events between passes.
--- @return number sec
---| -1 no callee is in the queue
---| 0 callees are ready to call
---| >0 seconds until the next call. it may be earlier than the next deadline
function RunQ:consume()
    local wheel = self.wheel
    if wheel:len() > 0 then
        local now = gettime()
        if expire(self, now) == 0 and self.nready == 0 then
            -- return immediately if there is nothing to call in this pass
            return wheel:next(now)
        end
    elseif self.nready == 0 then
        return -1
    end

    local batch = self.ready
    local nbatch = self.nready
    local positions = self.positions
    self.ready = self.batch
    self.nready = 0
    self.batch = batch
    for pos = 1, nbatch do
        local callee = batch[pos]
        batch[pos] = nil
        if callee then
            positions[callee] = nil
            self.nqueued = self.nqueued - 1
            -- call by runq
            callee:call(OP_RUNQ)
        end
    end

    if self.nqueued > 0 then
        return 0
    elseif wheel:len() > 0 then
        -- return remaining seconds of next deadline
        return wheel:next(gettime())
    end
    return -1
end

--- sleep until at least one callee is ready to call
--- @return boolean ok
--- @return any err
function RunQ:sleep()
    local wheel = self.wheel

    -- NOTE: the wheel may request to call the expire method earlier than the
    -- earliest deadline, so it must be repeated until a callee is expired.
    while self.nqueued == 0 and wheel:len() > 0 do
        local now = gettime()
        if expire(self, now) == 0 then
            local _, err = sleep(wheel:next(now))
            if err then
                return false, err
            end
        end
    end
    return true
end

--- len returns the number of callees in the queue
--- @return integer ncallee
function RunQ:len()
    return self.nqueued + self.wheel:len()
end

return {
    new = require('metamodule').new(RunQ),
}
