--- Trailing-edge debouncing on top of libuv timers.
---
--- Every call restarts the countdown; only the arguments of the latest call are
--- delivered, on the main loop, once `delay` milliseconds pass without another call.

local uv, api = vim.uv or vim.loop, vim.api
local tbl_unpack = table.unpack or vim.F.unpack_len
local tbl_pack = table.pack or vim.F.pack_len

local M = {}

--- Internal key used by non-keyed debouncers. A fresh table cannot collide with user keys.
---@type table
local SINGLE_KEY = {}

---@class (private) witch-colors.util.debounce.Entry
---@field timer uv.uv_timer_t Handle reused for as long as the key stays pending
---@field generation integer Incremented on every call to invalidate queued callbacks

---@alias (private) witch-colors.util.debounce.Timers table<any, witch-colors.util.debounce.Entry>

---@class (private) witch-colors.util.debounce.State
---@field timers witch-colors.util.debounce.Timers
---@field keyed boolean

--- State of each debounced function, used by `M.cancel`.
--- Weak keys: this registry does not keep a debounced function alive.
---@type table<function, witch-colors.util.debounce.State>
local debouncers = setmetatable({}, { __mode = "k" })

--- Set of timer tables belonging to buffer-bound keyed debouncers.
---@type table<witch-colors.util.debounce.Timers, boolean>
local buffer_timers = setmetatable({}, { __mode = "k" })

--- Whether the shared `BufWipeout` autocmd has been created.
local wipeout_registered = false

-- -----------------------------------------------------------------------------
-- Creation
-- -----------------------------------------------------------------------------

---@generic F: function
---@param fn F
---@param delay integer Milliseconds
---@param keyed boolean Whether the first argument selects an independent timer
---@param buffer? boolean Whether keys are buffer numbers to clean up on wipeout
---@return F
local function create(fn, delay, keyed, buffer)
    assert(type(fn) == "function", "debounce: fn must be a function")
    assert(
        type(delay) == "number" and delay >= 0 and delay % 1 == 0,
        "debounce: delay must be a non-negative integer"
    )

    --- Holds only the keys that currently have a pending call.
    ---@type witch-colors.util.debounce.Timers
    local timers = {}

    ---@param ... any
    local function debounced(...)
        local args = tbl_pack(...)
        local key = SINGLE_KEY

        if keyed then
            key = args[1]
            assert(key ~= nil, "debounce: key must not be nil")
        end

        local entry = timers[key]
        if not entry then
            entry = {
                timer = assert(uv.new_timer(), "debounce: failed to create timer"),
                generation = 0,
            }
            timers[key] = entry
        end

        entry.generation = entry.generation + 1
        local generation = entry.generation

        -- Starting an active timer reschedules it. The generation check is still
        -- needed because the previous callback may already sit in the main-loop queue.
        entry.timer:start(delay, 0, vim.schedule_wrap(function()
            -- Stale: cancelled, wiped out, already delivered, or superseded.
            if timers[key] ~= entry or entry.generation ~= generation then
                return
            end

            -- Release before calling `fn`, so `fn` may safely call `debounced`
            -- again, and an error raised by `fn` cannot leak the handle.
            timers[key] = nil
            entry.timer:close()

            fn(tbl_unpack(args))
        end))
    end

    debouncers[debounced] = {
        timers = timers,
        keyed = keyed,
    }

    -- Pending calls keyed by a buffer number are dropped when that buffer is wiped out.
    if buffer then
        buffer_timers[timers] = true

        -- One autocmd serves every buffer-bound debouncer.
        if not wipeout_registered then
            wipeout_registered = true

            api.nvim_create_autocmd("BufWipeout", {
                callback = function(ev)
                    for active in pairs(buffer_timers) do
                        local pending = active[ev.buf]

                        if pending then
                            active[ev.buf] = nil
                            pending.timer:stop()
                            pending.timer:close()
                        end
                    end
                end,
            })
        end
    end

    return debounced
end

-- -----------------------------------------------------------------------------
-- Public API
-- -----------------------------------------------------------------------------

--- Debounce `fn` with a single shared timer.
---@generic F: function
---@param fn F
---@param delay integer Milliseconds
---@return F
function M.single(fn, delay)
    return create(fn, delay, false)
end

--- Debounce `fn` separately for each distinct first argument (the key).
--- The key is also passed on to `fn`.
---@generic F: function
---@param fn F
---@param delay integer Milliseconds
---@param opts? { buffer?: boolean } Set `buffer` when keys are buffer numbers
---@return F
function M.keyed(fn, delay, opts)
    assert(opts == nil or type(opts) == "table", "debounce: opts must be a table")
    assert(
        opts == nil or opts.buffer == nil or type(opts.buffer) == "boolean",
        "debounce: opts.buffer must be a boolean"
    )

    return create(fn, delay, true, opts and opts.buffer)
end

--- Cancel a pending call. Functions not created by this module are ignored.
---@param debounced function
---@param key? any Required for keyed debouncers, ignored otherwise
function M.cancel(debounced, key)
    assert(type(debounced) == "function", "debounce: debounced must be a function")

    local state = debouncers[debounced]
    if not state then
        return
    end

    if state.keyed then
        assert(key ~= nil, "debounce: key is required")
    else
        key = SINGLE_KEY
    end

    local entry = state.timers[key]
    if entry then
        -- A callback already queued on the main loop will see the entry is gone.
        state.timers[key] = nil
        entry.timer:stop()
        entry.timer:close()
    end
end

-- Calling the module itself is shorthand for `M.single`.
return setmetatable(M, {
    __call = function(_, fn, delay)
        return M.single(fn, delay)
    end,
})
