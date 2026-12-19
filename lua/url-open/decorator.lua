local pairs, tonumber, setmetatable = pairs, tonumber, setmetatable
local math_huge, math_max, math_min = math.huge, math.max, math.min
local tbl_sort, tbl_insert, tbl_move = table.sort, table.insert, table.move

local api, fn, defer_fn = vim.api, vim.fn, vim.defer_fn

local nvim_buf_set_extmark = api.nvim_buf_set_extmark
local nvim_buf_del_extmark = api.nvim_buf_del_extmark
local nvim_buf_get_extmarks = api.nvim_buf_get_extmarks
local nvim_buf_clear_namespace = api.nvim_buf_clear_namespace

---@module "url-open.highlights"
local Highlights = {}
setmetatable(Highlights, {
    __index = function(_, key)
        Highlights = require("url-open.highlights")
        Highlights.ensure("links")
        return Highlights[key]
    end,
})

---@module "url-open.scanner"
local Scanner = {}
setmetatable(Scanner, {
    __index = function(_, key)
        Scanner = require("url-open.scanner")
        return Scanner[key]
    end,
})

local Config = require("url-open.config")
local config = Config.current
local is_excluded = Config.is_excluded

local AUGROUP = "url-open.decorator"
local LINK_NS = api.nvim_create_namespace("url-open_link")
local ACTIVE_NS = api.nvim_create_namespace("url-open_link-active")
local DEBOUNCE_MS = 100

---@class url-open.decorator
local M = {}

--- @param bufnr integer
--- @return integer
local function resolve_bufnr(bufnr)
    return bufnr == 0 and api.nvim_get_current_buf() or bufnr
end

-- ============================================================================
-- Extmarks
-- ============================================================================
-- Every extmark call lives in this section. `set_active_mark` and
-- `sync_link_marks` need a valid, loaded buffer (callers check once). The
-- `clear_*` functions tolerate an invalid buffer: cleanup may run late.

--- Draw one extmark, or move an existing one when `id` is given.
--- @param bufnr integer
--- @param ns integer
--- @param link url-open.RowResolvedLink
--- @param hl_group string
--- @param id? integer
--- @return integer id
local function draw(bufnr, ns, link, hl_group, id)
    return nvim_buf_set_extmark(bufnr, ns, link.row, link.col_start, {
        id = id,
        end_col = link.col_end,
        hl_group = hl_group,
        invalidate = true,
        undo_restore = false,
        strict = false,
    })
end

--- Highlight the link under the cursor. Pass the previous id to move the mark
--- in place. Always uses the active group, even if a parser set `link.hl_group`.
--- @param bufnr integer
--- @param link url-open.RowResolvedLink
--- @param id? integer
--- @return integer id
local function set_active_mark(bufnr, link, id)
    return draw(bufnr, ACTIVE_NS, link, Highlights.LINK_ACTIVE, id)
end

--- @param bufnr integer
local function clear_active_mark(bufnr)
    if api.nvim_buf_is_valid(bufnr) then
        nvim_buf_clear_namespace(bufnr, ACTIVE_NS, 0, -1)
    end
end

--- @param bufnr integer
--- @param first_row? integer 0-based inclusive (default: buffer start)
--- @param last_row? integer 0-based exclusive (default: buffer end)
local function clear_link_marks(bufnr, first_row, last_row)
    if api.nvim_buf_is_valid(bufnr) then
        nvim_buf_clear_namespace(bufnr, LINK_NS, first_row or 0, last_row or -1)
    end
end

--- Remove every mark the plugin owns in a buffer.
--- @param bufnr integer
local function clear_marks(bufnr)
    if not api.nvim_buf_is_valid(bufnr) then return end
    clear_link_marks(bufnr)
    clear_active_mark(bufnr)
end

--- Make the marks in `[first_row, last_row)` equal to `links`.
---
--- Equal marks stay, different ones are fixed in place, stale ones are deleted,
--- missing ones are drawn. `links` MUST be sorted by (row, col_start) and
--- non-overlapping, which is what `Scanner.collect` returns; `get_extmarks` has
--- the same order, so one merge pass is enough.
---
--- @param bufnr integer
--- @param first_row integer
--- @param last_row integer
--- @param links url-open.RowResolvedLink[]
--- @param link_count integer valid entries in `links`
local function sync_link_marks(bufnr, first_row, last_row, links, link_count)
    -- `last_row - 1 == -1` would mean "end of buffer" and wipe unrelated marks.
    if first_row >= last_row then return end

    if link_count == 0 then
        nvim_buf_clear_namespace(bufnr, LINK_NS, first_row, last_row)
        return
    end

    local marks = nvim_buf_get_extmarks(bufnr, LINK_NS, { first_row, 0 }, { last_row - 1, -1 }, { details = true })
    --- @cast marks vim.api.keyset.get_extmark_item[]
    local mark_count = #marks
    if mark_count == 0 then
        for i = 1, link_count do
            local link = links[i]
            draw(bufnr, LINK_NS, link, link.hl_group or Highlights.LINK)
        end
        return
    end

    local m, l = 1, 1

    while m <= mark_count and l <= link_count do
        local mark, link = marks[m], links[l]
        --- @cast mark vim.api.keyset.get_extmark_item -- m <= mark_count
        local link_row = link.row

        local mark_row, mark_col, link_col = mark[2], mark[3], link.col_start

        if mark_row < link_row or (mark_row == link_row and mark_col < link_col) then
            nvim_buf_del_extmark(bufnr, LINK_NS, mark[1]) -- stale
            m = m + 1
        elseif mark_row > link_row or mark_col > link_col then
            draw(bufnr, LINK_NS, link, link.hl_group or Highlights.LINK) -- new
            l = l + 1
        else
            local details = mark[4]
            --- @cast details vim.api.keyset.extmark_details -- `details = true`
            local hl_group = link.hl_group or Highlights.LINK

            if details.end_col ~= link.col_end
                or details.end_row ~= link_row
                or details.hl_group ~= hl_group
            then
                draw(bufnr, LINK_NS, link, hl_group, mark[1]) -- same start, differs
            end
            m, l = m + 1, l + 1
        end
    end

    for i = m, mark_count do
        local mark = marks[i]
        --- @cast mark vim.api.keyset.get_extmark_item
        nvim_buf_del_extmark(bufnr, LINK_NS, mark[1])
    end

    for i = l, link_count do
        local link = links[i]
        draw(bufnr, LINK_NS, link, link.hl_group or Highlights.LINK)
    end
end

-- ============================================================================
-- State
-- ============================================================================

--- @class(private) url-open.decorator.DirtyRange
--- @field [1] integer 0-based inclusive row
--- @field [2] number 0-based exclusive row, possibly math.huge

--- @class(private) url-open.decorator.BufferState
--- @field token table|nil set while attached; rejects stale attach callbacks
--- @field disabled true|nil buffer opted out of highlighting
--- @field dirty url-open.decorator.DirtyRange[]|nil rows waiting for the next flush

--- The highlight under the cursor. Parsed links are cached by the scanner.
--- @class(private) url-open.decorator.Cursor
--- @field win integer|nil window that owns the highlight
--- @field bufnr integer|nil
--- @field row integer|nil 0-based
--- @field link url-open.RowResolvedLink|nil link currently highlighted
--- @field mark integer|nil extmark id of that highlight
--- @field dirty? boolean an edit touched the row; the highlight needs redoing

--- @type boolean
local enabled = false

--- @type url-open.decorator.Cursor
local cursor = {}

local INVALID_BUFFER_STATE = setmetatable({}, {
    __newindex = function()
        error("url-open: cannot set state for an invalid buffer")
    end,
})

--- Buffer number to state, created on first index. Never nil.
--- Invalid buffer numbers return a shared read-only sentinel (no leak).
--- @type table<integer, url-open.decorator.BufferState>
local buffers = setmetatable({}, {
    __index = function(t, bufnr)
        if not api.nvim_buf_is_valid(bufnr) then
            return INVALID_BUFFER_STATE
        end
        local state = {}
        t[bufnr] = state
        return state
    end,
})

--- @param bufnr integer
--- @return boolean
local function is_skipped(bufnr)
    if not api.nvim_buf_is_loaded(bufnr) then return true end
    return is_excluded(bufnr)
        or buffers[bufnr].disabled == true
        or (type(config.highlight) == "table"
            and config.highlight.link == false
            and config.highlight.active == false)
end

-- ============================================================================
-- Cursor highlight
-- ============================================================================

--- Remove the drawn highlight, keep the tracked row.
local function clear_active()
    if not cursor.link then return end

    local bufnr = cursor.bufnr
    --- @cast bufnr integer -- set together with `cursor.link`
    clear_active_mark(bufnr)
    cursor.link, cursor.mark = nil, nil
end

--- Clear tracked cursor state.
local function forget_cursor()
    require("table.clear")(cursor)
end

--- Remove the highlight and forget the row. With `bufnr`, only if it owns them.
--- @param bufnr? integer
local function reset_cursor(bufnr)
    if bufnr and cursor.bufnr ~= bufnr then return end
    clear_active()
    forget_cursor()
end

--- Highlight the link `gx` would open.
--- @param force? boolean ignore every cache
local function update_active(force)
    if not enabled then return end

    if type(config.highlight) == "table"
        and config.highlight.active == false
    then
        reset_cursor()
        return
    end

    local win = api.nvim_get_current_win()
    local bufnr = api.nvim_win_get_buf(win)

    if is_skipped(bufnr) then
        reset_cursor()
        return
    end

    local pos = api.nvim_win_get_cursor(win)
    local row, col = pos[1] - 1, pos[2]
    local same_row = cursor.bufnr == bufnr and cursor.row == row

    if not same_row then
        -- Another buffer or row: drop the old highlight, then track the new row.
        clear_active()
        cursor.bufnr, cursor.row, cursor.dirty = bufnr, row, nil
    end

    local previous = cursor.link
    local can_reuse = not force and same_row and not cursor.dirty

    -- Still inside the highlighted link (possibly in another window): no work.
    if can_reuse and previous and previous.col_start <= col and col < previous.col_end then
        cursor.win = win
        return
    end

    local link = Scanner.pick(Scanner.row_links(bufnr, row, force), col)

    -- Reparsed to the same link: keep the mark.
    if can_reuse and previous and link
        and previous.col_start == link.col_start
        and previous.col_end == link.col_end
        and previous.target == link.target
    then
        cursor.win, cursor.link = win, link
        return
    end

    if not link and not previous then
        cursor.win, cursor.dirty = nil, nil
        return
    end

    -- Clear only when nothing replaces it; otherwise the mark is moved in place.
    if previous and not link then clear_active() end

    cursor.win = link and win or nil
    cursor.link = link
    if link then
        cursor.mark = set_active_mark(bufnr, link, previous and cursor.mark or nil)
    end

    cursor.dirty = nil
end

-- ============================================================================
-- Buffer lifecycle
-- ============================================================================

--- Drop pending work and every mark of a buffer.
--- @param bufnr integer
local function clear_buffer(bufnr)
    local state = rawget(buffers, bufnr)
    if state then state.dirty = nil end
    if cursor.bufnr == bufnr then forget_cursor() end
    Scanner.invalidate(bufnr)
    clear_marks(bufnr)
end

--- Forget everything about a buffer that is going away.
--- @param bufnr integer
local function forget_buffer(bufnr)
    buffers[bufnr] = nil
    reset_cursor(bufnr)
    Scanner.invalidate(bufnr)
end

-- ============================================================================
-- Drawing
-- ============================================================================

--- Visible rows of a window as a half-open range.
--- @param win integer
--- @param line_count integer
--- @return integer|nil first
--- @return integer|nil last
local function visible_rows(win, line_count)
    -- `line(expr, winid)` is window-specific; returns 0 for invalid window.
    local first_line = fn.line("w0", win)
    local last_line = fn.line("w$", win)
    if first_line == 0 or last_line == 0 then
        return nil
    end

    -- `w0` is 1-based; subtract 1 for 0-based inclusive.
    -- `w$` is 1-based inclusive; that value is also a 0-based exclusive end.
    local first_row = first_line - 1
    local last_row = math_min(last_line, line_count)

    if first_row >= last_row then
        return nil
    end

    return first_row, last_row
end

--- Redraw the links of a row range. The buffer must be valid and loaded.
--- @param bufnr integer
--- @param first_row integer
--- @param last_row integer
--- @param parsers? url-open.ParserSpec[]
--- @param providers? url-open.ProviderSpec[]
local function draw_range(bufnr, first_row, last_row, parsers, providers)
    local links, count = Scanner.collect_links(bufnr, first_row, last_row, parsers, providers)
    sync_link_marks(bufnr, first_row, last_row, links, count)
end

-- ============================================================================
-- Deferred flush
-- ============================================================================

--- @param a integer[]
--- @param b integer[]
--- @return boolean
local function range_starts_before(a, b)
    return a[1] < b[1]
end

--- Collect merged visible row ranges for a buffer in the current tabpage.
---@param bufnr integer
---@return integer[][] ranges
---@return integer count
local function collect_visible_ranges(bufnr)
    local line_count = api.nvim_buf_line_count(bufnr)
    local wins = api.nvim_tabpage_list_wins(0)
    local ranges, raw_count = {}, 0

    for i = 1, #wins do
        local win = wins[i]
        if api.nvim_win_get_buf(win) == bufnr then
            local first_row, last_row = visible_rows(win, line_count)
            if first_row then
                --- @cast last_row integer
                raw_count = raw_count + 1
                ranges[raw_count] = { first_row, last_row }
            end
        end
    end

    if raw_count < 2 then return ranges, raw_count end

    tbl_sort(ranges, range_starts_before)

    local merged_count = 1
    for i = 2, raw_count do
        local current = ranges[merged_count]
        local next_range = ranges[i]
        if next_range[1] <= current[2] then
            if next_range[2] > current[2] then current[2] = next_range[2] end
        else
            merged_count = merged_count + 1
            ranges[merged_count] = next_range
        end
    end

    for i = merged_count + 1, raw_count do ranges[i] = nil end
    return ranges, merged_count
end

--- Draw dirty rows that are currently visible, then refresh cursor link if needed.
---@param bufnr integer
---@param dirty_ranges url-open.decorator.DirtyRange[]
local function flush_dirty(bufnr, dirty_ranges)
    local state = buffers[bufnr]
    if state.dirty ~= dirty_ranges then return end -- stale scheduled flush
    state.dirty = nil                              -- consume before rendering so new dirty ranges can reschedule

    if not enabled or is_skipped(bufnr) then
        clear_buffer(bufnr)
        return
    end

    api.nvim_exec_autocmds("User", {
        pattern = "UrlOpenHighlightStart",
        modeline = false,
        data = { buf = bufnr },
    })

    if type(config.highlight) == "table"
        and config.highlight.link == false
    then
        clear_link_marks(bufnr)
    else
        local visible_ranges, visible_count = collect_visible_ranges(bufnr)
        if visible_count == 0 then return end

        local parsers = Scanner.enabled_parsers(bufnr)
        local providers = Scanner.enabled_providers(bufnr)

        local dirty_count = #dirty_ranges
        local visible_i, dirty_i = 1, 1
        while visible_i <= visible_count and dirty_i <= dirty_count do
            local visible = visible_ranges[visible_i]
            local dirty = dirty_ranges[dirty_i]
            local first_row = math_max(visible[1], dirty[1])
            local last_row = math_min(visible[2], dirty[2])

            if first_row < last_row then
                draw_range(bufnr, first_row, last_row, parsers, providers)
            end

            if visible[2] < dirty[2] then
                visible_i = visible_i + 1
            else
                dirty_i = dirty_i + 1
            end
        end
    end

    if cursor.bufnr == bufnr and cursor.dirty and api.nvim_get_current_buf() == bufnr then
        update_active()
    end
end

--- Queue rows for the next flush. Keeps dirty ranges sorted/non-overlapping/non-adjacent.
---@param bufnr integer
---@param first_row integer
---@param last_row number exclusive, possibly math.huge
---@param immediate? boolean
local function mark_dirty(bufnr, first_row, last_row, immediate)
    if first_row >= last_row then return end

    local state = buffers[bufnr]
    local ranges = state.dirty
    local is_new = ranges == nil
    if is_new then
        ranges = {}
        state.dirty = ranges
    end
    --- @cast ranges url-open.decorator.DirtyRange[]
    local count = #ranges

    local rshift = (bit or require("bit")).rshift
    local lo, hi = 1, count + 1
    while lo < hi do
        local mid = rshift(lo + hi, 1)
        if ranges[mid][2] < first_row then
            lo = mid + 1
        else
            hi = mid
        end
    end

    hi = lo
    while hi <= count and ranges[hi][1] <= last_row do
        hi = hi + 1
    end

    local touched = hi - lo
    if touched == 0 then
        tbl_insert(ranges, lo, { first_row, last_row })
    else
        local range = ranges[lo]
        range[1] = math_min(range[1], first_row)
        range[2] = math_max(ranges[hi - 1][2], last_row)

        local shift = touched - 1
        if shift > 0 then
            local dst = lo + 1
            if tbl_move then
                tbl_move(ranges, hi, count + shift, dst)
            else
                for i = dst, count do ranges[i] = ranges[i + shift] end
            end
        end
    end

    local dispatch = function()
        flush_dirty(bufnr, ranges)
    end

    if immediate then
        if vim.in_fast_event() then
            vim.schedule(dispatch)
        else
            flush_dirty(bufnr, ranges)
        end
    elseif is_new then
        defer_fn(dispatch, DEBOUNCE_MS)
    end
end

-- ============================================================================
-- Buffer tracking
-- ============================================================================

--- Attach to a buffer once for the module lifetime.
--- @param bufnr integer
local function attach(bufnr)
    if buffers[bufnr].token then return end

    local token = {}

    local ok = api.nvim_buf_attach(bufnr, false, {
        on_lines = function(_, buf, tick, first_row, last_row, new_last_row)
            local state = buffers[buf]
            if state.token ~= token then return true end

            if not enabled or is_skipped(buf) then
                state.token = nil
                clear_buffer(buf)
                return true
            end

            -- Extmarks follow inserted/deleted lines, but lines that shift into
            -- the viewport were never drawn, so a structural change dirties
            -- everything below (clipped to the viewport at flush time).
            local structural = last_row ~= new_last_row
            mark_dirty(buf, first_row, structural and math_huge or math_max(new_last_row, first_row + 1))

            Scanner.on_edit(buf, tick, first_row, last_row, new_last_row)

            if cursor.bufnr == buf and cursor.row
                and first_row <= cursor.row
                and (cursor.row < last_row or structural)
            then
                cursor.dirty = true
            end
        end,

        on_changedtick = function(_, buf, tick)
            if buffers[buf].token ~= token then return end
            Scanner.on_tick(buf, tick)
        end,

        on_reload = function(_, buf)
            if buffers[buf].token ~= token or not enabled then return end

            if is_skipped(buf) then
                clear_buffer(buf)
                return
            end

            mark_dirty(buf, 0, math_huge)
            Scanner.invalidate(buf)
            if cursor.bufnr == buf then cursor.dirty = true end
        end,

        -- One attachment per buffer, so no token check is needed here.
        on_detach = function(_, buf)
            if buffers[buf].token == token then
                forget_buffer(buf)
            end
        end,
    })

    if ok then buffers[bufnr].token = token end
end

-- ============================================================================
-- Window scheduling
-- ============================================================================

--- Run shared checks and read the window's visible range.
---@param win integer
---@return integer|nil bufnr
---@return integer|nil first_row 0-based inclusive
---@return integer|nil last_row 0-based exclusive
local function prepare_window(win)
    if not enabled or not api.nvim_win_is_valid(win) then return end

    local bufnr = api.nvim_win_get_buf(win)
    if is_skipped(bufnr) then
        clear_buffer(bufnr)
        return
    end

    local first_row, last_row = visible_rows(win, api.nvim_buf_line_count(bufnr))
    if not first_row then return end
    --- @cast last_row integer

    attach(bufnr)
    return bufnr, first_row, last_row
end

--- Queue the whole visible range of a window.
---@param win integer
local function schedule_window(win, immediate)
    local bufnr, first_row, last_row = prepare_window(win)
    if not bufnr then return end
    --- @cast first_row integer
    --- @cast last_row integer
    mark_dirty(bufnr, first_row, last_row, immediate)
end

--- Queue the rows newly exposed in a window reported by WinScrolled.
---
--- Assumes the bottom moved by as many lines as the top (`change.topline`).
---
---@param win integer
---@param change { topline: integer, width: integer, height: integer }
local function schedule_scrolled_window(win, change)
    local bufnr, first_row, last_row = prepare_window(win)
    if not bufnr then return end
    --- @cast first_row integer
    --- @cast last_row integer

    local delta = change.topline

    if change.width ~= 0 or change.height ~= 0 then
        -- Resized: queue everything visible.
        mark_dirty(bufnr, first_row, last_row)
    elseif delta < 0 then
        -- Scrolled up: `-delta` new rows at the top.
        mark_dirty(bufnr, first_row, math_min(last_row, first_row - delta))
    elseif delta > 0 then
        -- Scrolled down: `delta` new rows at the bottom.
        mark_dirty(bufnr, math_max(first_row, last_row - delta), last_row)
    end
    -- delta == 0: no new lines (e.g. horizontal scroll), nothing to do.
end

--- Queue every window of the current tab, or only those showing `bufnr`.
--- @param bufnr? integer
local function schedule_tab(bufnr)
    if not enabled then return end

    local wins = api.nvim_tabpage_list_wins(0)
    for i = 1, #wins do
        local win = wins[i]
        if not bufnr or api.nvim_win_get_buf(win) == bufnr then
            schedule_window(win)
        end
    end
end

--- Queue newly exposed rows for windows reported by WinScrolled.
local function schedule_scrolled_windows()
    for key, change in pairs(vim.v.event) do
        local win = key ~= "all" and tonumber(key)
        if win then schedule_scrolled_window(win, change) end
    end
end

-- ============================================================================
-- Public API
-- ============================================================================


--- Enable highlighting. No argument: everywhere. With `bufnr` (0 = current):
--- only that buffer.
--- @param bufnr? integer
function M.enable(bufnr)
    if bufnr then
        bufnr = resolve_bufnr(bufnr)
        if not api.nvim_buf_is_valid(bufnr) then return end
        buffers[bufnr].disabled = nil
        if enabled then
            schedule_tab(bufnr)
            if api.nvim_get_current_buf() == bufnr then
                update_active(true)
            end
        end
        return
    end

    -- Only `disabled` is reset: `token` and `dirty` must survive.
    for _, state in pairs(buffers) do
        state.disabled = nil
    end

    if not enabled then
        enabled = true

        api.nvim_create_autocmd({
            "BufWipeout",
            "BufWinEnter",
            "WinEnter",
            "WinScrolled",
            "TabEnter",
            "CursorMoved",
            "CursorMovedI",
        }, {
            group = api.nvim_create_augroup(AUGROUP, { clear = true }),
            callback = function(args)
                local event = args.event
                if event == "BufWipeout" then
                    buffers[args.buf] = nil
                elseif event == "WinScrolled" then
                    schedule_scrolled_windows()
                elseif event == "TabEnter" then
                    schedule_tab()
                    update_active()
                elseif event == "BufWinEnter" then
                    schedule_window(api.nvim_get_current_win())
                    update_active()
                else
                    update_active()
                end
            end,
        })
    end

    schedule_tab()
    update_active(true)
end

--- Re-scan visible rows in a window.
---@param win integer 0 or nil for current window
function M.refresh(win, immediate)
    vim.validate("win", win, "number")
    if not enabled then return end
    win = win == 0 and api.nvim_get_current_win() or win
    schedule_window(win, immediate)
    update_active(true)
end

--- Mark buffer rows for re-scan/highlight refresh.
--- Useful for async producers that update link data.
---@param bufnr integer 0 or nil for current buffer
---@param first_row? integer 0-based inclusive (default 0)
---@param last_row? integer|number 0-based exclusive (default: end of buffer)
function M.invalidate(bufnr, first_row, last_row)
    vim.validate("bufnr", bufnr, "number")
    if not enabled then return end

    bufnr = resolve_bufnr(bufnr)
    first_row = first_row or 0
    last_row = last_row or math_huge
    mark_dirty(bufnr, first_row, last_row)

    if cursor.bufnr == bufnr then
        local row = cursor.row
        if row and row >= first_row and row < last_row then
            cursor.dirty = true
            Scanner.invalidate(bufnr)
        end
    end
end

--- Disable highlighting. No argument: everywhere. With `bufnr` (0 = current):
--- only that buffer, until it is wiped or `enable` is called for it.
--- @param bufnr? integer
function M.disable(bufnr)
    if bufnr then
        bufnr = resolve_bufnr(bufnr)
        if not api.nvim_buf_is_valid(bufnr) then return end
        buffers[bufnr].disabled = true
        clear_buffer(bufnr)
        return
    end

    if not enabled then
        require("url-open.notifier").info("url-open already disabled")
        return
    end
    enabled = false

    -- Reset in place: replacing `buffers` would lose `token` and attach twice.
    -- Only attached buffers can hold marks, so only those are cleared.
    for buf, state in pairs(buffers) do
        state.disabled = nil
        state.dirty = nil -- stale timers fail the identity check in `flush`
        if state.token then clear_marks(buf) end
    end

    forget_cursor()
    Scanner.detach_providers()

    pcall(api.nvim_del_augroup_by_name, AUGROUP)
end

return M
