local vim = vim
local type, pairs, tonumber = type, pairs, tonumber
local getmetatable, setmetatable = getmetatable, setmetatable

local str_find, str_sub, str_byte = string.find, string.sub, string.byte
local huge, max, min = math.huge, math.max, math.min
local tbl_pack, tbl_sort = table.pack or vim.F.pack_len, table.sort
local api, fn, defer_fn = vim.api, vim.fn, vim.defer_fn

local M = {}

-- ============================================================================
-- Dependencies
-- ============================================================================

--- Lazy load the renderer on first use.
--- @type url-open.Renderer
local Renderer = {}
setmetatable(Renderer, {
    __index = function(_, key)
        Renderer = require("url-open.renderer")
        return Renderer[key]
    end,
})

local Config = require("url-open.config")
local config = Config.current
local is_excluded = Config.is_excluded

-- ============================================================================
-- Constants
-- ============================================================================

local AUGROUP_NAME = "url-open"
local DEBOUNCE_MS = 100
local BASE_NAMESPACE = api.nvim_create_namespace("url-open")
local CURSOR_NAMESPACE = api.nvim_create_namespace("url-open-cursor")
local BYTE_CARET = 94 -- "^"

-- ============================================================================
-- State
-- ============================================================================

--- @class url-open.core.DirtyInterval
--- @field first integer 0-based inclusive buffer row
--- @field last number 0-based exclusive buffer row, possibly math.huge

--- Parsed row under the cursor plus the highlight drawn for it.
---
--- @class url-open.core.Cursor
--- @field win integer|nil window owning the highlight
--- @field bufnr integer|nil buffer of the parsed row
--- @field row integer|nil 0-based parsed row
--- @field tick integer|nil changedtick when the row was parsed
--- @field links url-open.Link[]|nil links from the parsed row sorted by `col_start`
--- @field link url-open.Link|nil link currently highlighted

--- @class url-open.core.State
--- @field enabled boolean whether automatic highlighting is active
--- @field disabled table<integer, true> buffers opted out of highlighting
--- @field attached table<integer, table> buffer to token used to reject stale attach callbacks
--- @field dirty table<integer, url-open.core.DirtyInterval[]> buffer to pending dirty rows
--- @field cursor url-open.core.Cursor parsed cursor row and its highlight
local state = {
    enabled = false,
    disabled = {},
    attached = {},
    dirty = {},
    cursor = {},
}

--- Whether a buffer is skipped, either by config or by an explicit disable.
--- @param bufnr integer
--- @return boolean
local function is_buffer_skipped(bufnr)
    return is_excluded(bufnr) or state.disabled[bufnr] == true
end

-- ============================================================================
-- Lazy sources
-- ============================================================================

--- Metatable `__index` of a lazy parser: resolve a missing field from the
--- parser's module.
---
--- Loads the module on first access and replaces itself with the loaded
--- module in the parser's metatable.
---
--- @param parser url-open.ParserSpec
--- @param key any
--- @return any
local function lazy_parser_index(parser, key)
    local path = parser.path

    --- Recheck to ensure the path is still existing to avoid user change this value after the parser is loaded.
    if not path then return nil end

    --- No need to use `pcall` here, the parser module must exist.
    --- If it doesn't, `require` will throw an error before this point.
    --- So the user will see the error message instead of a silent failure to let them know the parser is invalid and must be fixed.
    local module = require(path)

    --- Update the metatable to let the parser resolve lazy fields directly from the module.
    local mt = getmetatable(parser)
    mt.__index = module

    --- Protect the metatable from being modified after the module is loaded.
    mt.__metatable = path

    return module[key]
end

--- Attach a lazy metatable to a configured source.
---
--- @param parser url-open.ParserSpec
--- @return url-open.ParserSpec
local function lazy_parser(parser)
    if parser.path and not getmetatable(parser) then
        return setmetatable(parser, {
            __index = lazy_parser_index,
        })
    end

    return parser
end

--- Whether parser `a` should be processed before parser `b`.
---
--- Numbers sort ascending. A function priority is a comparator receiving both
--- config entries and the current buffer, and returns true when `a` comes
--- first. Metadata is read from the parser entry.
---
--- @param a url-open.ParserSpec
--- @param b url-open.ParserSpec
--- @param bufnr integer
--- @return boolean
local function priority_before(a, b, bufnr)
    local a_priority, b_priority = a.priority, b.priority
    if type(a_priority) == "function" then return a_priority(a, b, bufnr) == true end
    if type(b_priority) == "function" then return not b_priority(b, a, bufnr) end

    return (a_priority or 999) < (b_priority or 999)
end

--- Whether a parser's `enabled` setting opts it in for a buffer.
---
--- `true` always enables. A function is called with the buffer number. A string
--- or string array is matched as a Lua pattern against the buffer name.
---
--- @param enabled boolean|string|string[]|fun(bufnr: integer): boolean|nil
--- @param bufnr integer
--- @param bufname string
--- @return boolean
local function is_parser_enabled(enabled, bufnr, bufname)
    if enabled == true then return true end

    local enabled_type = type(enabled)
    if enabled_type == "function" then
        return enabled(bufnr) == true
    elseif enabled_type == "string" then
        return str_find(bufname, enabled) ~= nil
    elseif enabled_type == "table" then
        for i = 1, #enabled do
            local pattern = enabled[i]
            if str_find(bufname, pattern) ~= nil then
                return true
            end
        end
    end

    return false
end

--- Get enabled parsers sorted by ascending priority.
---
--- Parsers are not enabled implicitly: `enabled` must be true, a function
--- returning true, or a buffer-name pattern that matches. Gate and conflict
--- metadata are read before lazy metatables are attached. Each enabled parser
--- defaults its `name` to its key in `parsers`.
--- The symmetric conflict map is built during that same pass. A parser that
--- conflicts with an accepted parser is skipped, no matter which side declared
--- it. Equal priorities keep iteration order. When no enabled parser declares
--- conflicts, the conflict filter is skipped entirely.
---
--- @param bufnr integer
--- @return url-open.ParserSpec[] parsers
--- @return integer count
local function sorted_enabled_parsers(bufnr)
    local result = {}
    local conflicts_by_name = nil -- created only when a conflict is declared
    local count = 0
    local bufname = api.nvim_buf_get_name(bufnr)

    -- Pass 1: gate parsers, assign names, build the symmetric conflict map,
    -- and insert enabled parsers in priority order.
    for key, parser in pairs(config.parsers) do
        if parser then
            --- @cast parser url-open.ParserSpec
            -- No implicit enable: true, a passing predicate, or a buffer-name
            -- pattern match opts the parser in.
            if is_parser_enabled(parser.enabled, bufnr, bufname) then
                if not parser.name then parser.name = key end
                local name = parser.name
                --- @cast name string

                -- Store both directions so the later filter needs only lookups.
                local conflict_names = parser.conflicts
                --- @cast conflict_names string[]|nil
                if conflict_names then
                    for conflict_index = 1, #conflict_names do
                        local other = conflict_names[conflict_index]
                        conflicts_by_name = conflicts_by_name or {}

                        local own = conflicts_by_name[name]
                        if not own then
                            own = {}
                            conflicts_by_name[name] = own
                        end
                        own[other] = true

                        local theirs = conflicts_by_name[other]
                        if not theirs then
                            theirs = {}
                            conflicts_by_name[other] = theirs
                        end
                        theirs[name] = true
                    end
                end

                local position = count + 1

                -- Insertion sort keeps equal priorities in config iteration order.
                while position > 1 and priority_before(parser, result[position - 1], bufnr) do
                    result[position] = result[position - 1]
                    position = position - 1
                end

                result[position] = lazy_parser(parser)
                count = count + 1
            end
        end
    end

    -- Fast path: no conflicts declared, so no filter pass is needed.
    if not conflicts_by_name then
        return result, count
    end

    -- Pass 2: walk in priority order; accepting a parser blocks its conflicts.
    local accepted, blocked, accepted_count = {}, {}, 0

    for index = 1, count do
        local parser = result[index]
        local name = parser.name
        --- @cast name string

        if not blocked[name] then
            accepted_count = accepted_count + 1
            accepted[accepted_count] = parser

            local related = conflicts_by_name[name]
            if related then
                for other in pairs(related) do
                    blocked[other] = true
                end
            end
        end
    end

    return accepted, accepted_count
end

-- ============================================================================
-- Matching
-- ============================================================================

--- Build one match record, preserving every capture returned by `str_find`.
---
--- `captures` is always present; `captures.n` is 0 when the pattern has no
--- captures. Empty captures `()` are numbers, normal captures are strings, and
--- unmatched optional captures are nil.
---
--- @param str string
--- @param pattern string
--- @param start_pos integer|nil
--- @param end_pos integer|nil
--- @vararg url-open.PatternMatch.Capture
--- @return url-open.PatternMatch|nil
local function make_match(str, pattern, start_pos, end_pos, ...)
    if not start_pos then return nil end
    --- @cast start_pos integer
    --- @cast end_pos integer

    --- @type url-open.PatternMatch.Captures
    local captures = tbl_pack(...)

    --- @type url-open.PatternMatch
    return {
        col_start = start_pos - 1,
        col_end = end_pos,
        value = str_sub(str, start_pos, end_pos),
        pattern = pattern,
        captures = captures,
    }
end

--- Find every non-empty match of the given Lua patterns in a line.
---
--- Matches keep the whole text and every capture: without `resolve`, the whole
--- match is the URL; with one, the resolver owns the returned link.
---
--- @param str string
--- @param patterns url-open.Parser.Pattern
--- @return url-open.PatternMatch[]|nil
--- @return integer count
local function find_pattern_matches(str, patterns)
    local str_len = #str
    if str_len == 0 then return nil, 0 end

    local pattern_list = type(patterns) == "table" and patterns or nil
    --- @cast pattern_list string[]|nil
    local pattern_count = pattern_list and #pattern_list or 1
    local matches = nil
    local count = 0

    for index = 1, pattern_count do
        local pattern = pattern_list and pattern_list[index] or patterns
        if type(pattern) == "string" then
            --- @cast pattern string
            -- `string.find` anchors `^` at `init`, so an anchored pattern may only
            -- match once, at the start of the line.
            local anchored = str_byte(pattern, 1) == BYTE_CARET
            local init = 1

            while init <= str_len + 1 do
                local match = make_match(str, pattern, str_find(str, pattern, init))
                if not match then break end

                if match.col_end >= match.col_start + 1 then
                    count = count + 1
                    matches = matches or {}
                    matches[count] = match
                    init = match.col_end + 1
                else
                    init = match.col_start + 2
                end

                if anchored then break end
            end
        end
    end

    return matches, count
end

--- Collect normalized links from a half-open row range.
---
--- Links must land inside the range, so the caller's `clear` of the same range
--- always removes everything drawn from it.
---
--- @param bufnr integer
--- @param first_row integer
--- @param last_row integer
--- @param parsers url-open.ParserSpec[]
--- @param parser_count integer
--- @param default_hl_group? string
--- @return url-open.Link[] links
--- @return integer count
local function collect_links(bufnr, first_row, last_row, parsers, parser_count, default_hl_group)
    local lines = api.nvim_buf_get_lines(bufnr, first_row, last_row, false)

    local links, accepted_by_row = {}, {}
    local link_count = 0

    --- Normalize and accept one candidate. A parser-supplied row is kept,
    --- otherwise the parsed row is used. Candidates overlapping an accepted link
    --- are rejected, so earlier parsers (higher priority) win. Wrong parser
    --- types may error; only invalid values are skipped.
    ---
    --- @param candidate url-open.Link
    --- @param row integer 0-based parsed row
    local function accept_link(candidate, row)
        local target_row = candidate.row or row
        candidate.row = target_row

        -- Rows outside the range (or fractional) have no entry in `lines`.
        local target_line = lines[target_row - first_row + 1]
        if not target_line then return end

        local first, last = candidate.col_start, candidate.col_end
        if #candidate.url == 0 or first < 0 or last <= first or last > #target_line then return end

        local accepted = accepted_by_row[target_row]
        if not accepted then
            accepted = {}
            accepted_by_row[target_row] = accepted
        end

        for index = 1, #accepted do
            local other = accepted[index]
            if first < other.col_end and last > other.col_start then return end
        end

        if candidate.hl_group == nil then candidate.hl_group = default_hl_group end

        link_count = link_count + 1
        links[link_count] = candidate
        accepted[#accepted + 1] = candidate
    end

    for line_index = 1, #lines do
        local line = lines[line_index]
        if line ~= "" then
            local row = first_row + line_index - 1

            for parser_index = 1, parser_count do
                local parser = parsers[parser_index]

                local parse = parser.parse
                if parse then
                    -- `parse` handlers own their ranges and always return an array.
                    local parsed = parse(parser, line, bufnr, row)
                    if parsed then
                        for index = 1, #parsed do
                            accept_link(parsed[index], row)
                        end
                    end
                end

                local patterns = parser.pattern
                if type(patterns) == "function" then
                    patterns = patterns(parser, line, bufnr, row)
                end

                if patterns then
                    local matches, match_count = find_pattern_matches(line, patterns)
                    local resolve = parser.resolve
                    --- @cast matches url-open.PatternMatch[]

                    for index = 1, match_count do
                        local match = matches[index]
                        --- @type url-open.Link|nil
                        local candidate

                        if resolve then
                            candidate = resolve(parser, match, bufnr, row)
                        else
                            candidate = {
                                col_start = match.col_start,
                                col_end = match.col_end,
                                url = match.value,
                            }
                        end

                        -- Resolver `nil` rejects the match.
                        if candidate then accept_link(candidate, row) end
                    end
                end
            end
        end
    end

    return links, link_count
end

-- ============================================================================
-- Cursor row cache and link
-- ============================================================================

--- Sort links by their first column.
---
--- @param a url-open.Link
--- @param b url-open.Link
--- @return boolean
local function compare_links_by_col_start(a, b)
    return a.col_start < b.col_start
end

--- Choose the link that best matches a byte column.
---
--- `links` must be sorted by `col_start`; they never overlap, so `col_end` is
--- ascending too. The first link ending after `col` either contains it
--- or is the first one to its right. Unless `open_only_on_url` is set, a column
--- past every URL falls back to the last one on the row. Highlighting and
--- opening both use this, so the highlight always shows what will be opened.
---
--- @param links url-open.Link[]
--- @param col integer 0-based byte column
--- @return url-open.Link|nil
local function pick_link(links, col)
    local count = #links
    local only_on_url = config.exact_cursor_match

    for index = 1, count do
        local link = links[index]

        if col < link.col_end then
            if link.col_start <= col or not only_on_url then return link end
            return nil
        end
    end

    if count > 0 and not only_on_url then return links[count] end
    return nil
end

--- Remove only the drawn highlight; the parsed row stays cached.
local function clear_cursor_highlight()
    local c = state.cursor
    if not c.link then return end

    if api.nvim_buf_is_valid(c.bufnr) then Renderer.clear(c.bufnr, CURSOR_NAMESPACE) end
    c.link = nil
end

--- Forget the cached row without touching extmarks.
local function forget_cursor_state()
    local c = state.cursor
    c.win, c.bufnr, c.row, c.tick, c.links, c.link = nil, nil, nil, nil, nil, nil
end

--- Remove the highlight and forget the cached row.
---
--- With `bufnr`, nothing happens unless the cursor state belongs to it.
---
--- @param bufnr? integer
local function clear_cursor_state(bufnr)
    local c = state.cursor
    if bufnr and c.bufnr ~= bufnr then return end

    clear_cursor_highlight()
    forget_cursor_state()
end

--- Return the sorted links for one row.
---
--- Cursor highlighting and open-under-cursor both need the links for the row
--- the cursor is on, so this is their single entry point. It returns the cached
--- table when that cache still describes this exact buffer row; otherwise it
--- parses the row again and stores the result for later calls.
---
--- The cache is keyed by buffer, row, and `changedtick`. `changedtick` grows on
--- every buffer edit, so edits invalidate the cached links without any explicit
--- clearing. `force` bypasses the cache when the caller must see fresh parser
--- output after events such as a reload or a colorscheme change.
---
--- Links are sorted by `col_start` because `pick_link` and extmark rendering
--- expect left-to-right order. The count is returned with the array so callers
--- can avoid a second `#links`.
---
--- @param bufnr integer
--- @param row integer 0-based
--- @param hl_group? string default highlight group for links without one
--- @param force? boolean skip the cache
--- @return url-open.Link[] links
--- @return integer count
local function row_links(bufnr, row, hl_group, force)
    local c = state.cursor

    -- Reuse the same table when possible. Keeping object identity lets
    -- refresh_cursor_link() skip a redraw when the picked link is unchanged.
    if not force and c.links
        and c.bufnr == bufnr
        and c.row == row
        and c.tick == api.nvim_buf_get_changedtick(bufnr)
    then
        return c.links, #c.links
    end

    -- A different buffer or row cannot reuse the cursor cache. Reset also drops
    -- the highlight tied to the old location.
    if c.bufnr ~= bufnr or c.row ~= row then clear_cursor_state() end

    -- Parse only this row. Parsers may still place a link on another row by
    -- returning `row`; collect_links() handles that case.
    local parsers, parser_count = sorted_enabled_parsers(bufnr)
    local links, count = collect_links(bufnr, row, row + 1, parsers, parser_count, hl_group)

    -- Sort once here so both highlighting and opening consume the same order.
    if count > 1 then tbl_sort(links, compare_links_by_col_start) end

    -- Stamp the cache with the buffer state that produced these links.
    c.bufnr, c.row, c.tick, c.links = bufnr, row, api.nvim_buf_get_changedtick(bufnr), links

    return links, count
end

--- Refresh only the URL the cursor would open.
---
--- @param force? boolean
local function refresh_cursor_link(force)
    if not state.enabled then return end

    local active = config.highlight.active
    if active.enabled == false then
        clear_cursor_state()
        return
    end

    local win = api.nvim_get_current_win()
    local bufnr = api.nvim_win_get_buf(win)

    if not api.nvim_buf_is_loaded(bufnr) or is_buffer_skipped(bufnr) then
        clear_cursor_state()
        return
    end

    local pos = api.nvim_win_get_cursor(win)
    local row, col = pos[1] - 1, pos[2]

    local c = state.cursor

    -- Cursor still inside the highlighted URL: it always wins, nothing changes.
    -- `row_links` clears the cache when the buffer or row changed.
    local shown = c.link
    if not force and shown
        and c.bufnr == bufnr and c.row == row and c.win == win
        and shown.col_start <= col and col < shown.col_end
    then
        return
    end

    local link = pick_link(row_links(bufnr, row, active.hl_group, force), col)

    -- Same target as before (the cache keeps object identity): no redraw.
    if not force and link == c.link and c.win == win then return end

    -- `render` adds an extmark without a stable id, so drop the previous one.
    -- `row_links` may already have cleared it after a buffer/row change.
    clear_cursor_highlight()

    c.win = link and win or nil
    c.link = link
    if link then Renderer.render(bufnr, CURSOR_NAMESPACE, link) end
end

-- ============================================================================
-- Rendering
-- ============================================================================

--- Render links in a visible, half-open row range.
---
--- @param bufnr integer
--- @param first_row integer
--- @param last_row integer
--- @param parsers url-open.ParserSpec[]
--- @param parser_count integer
local function render_links_in_range(bufnr, first_row, last_row, parsers, parser_count)
    Renderer.clear(bufnr, BASE_NAMESPACE, first_row, last_row)

    local l = config.highlight.link
    if l.enabled == false or parser_count == 0 then return end

    local links, count = collect_links(bufnr, first_row, last_row, parsers, parser_count, l.hl_group)
    if count > 0 then Renderer.render_many(bufnr, BASE_NAMESPACE, links) end
end

--- Get the visible rows of a window.
---
--- @param win integer
--- @param line_count integer
--- @return integer|nil first
--- @return integer|nil last
local function visible_row_range(win, line_count)
    local info = fn.getwininfo(win)[1]
    if not info then return nil, nil end

    local first = info.topline - 1
    local last = min(info.botline, line_count)

    if first >= last then return nil, nil end

    return first, last
end

--- Clear every highlight mark owned by a buffer.
---
--- @param bufnr integer
local function clear_buffer_highlights(bufnr)
    Renderer.clear(bufnr, BASE_NAMESPACE)
    Renderer.clear(bufnr, CURSOR_NAMESPACE)
end

--- Clear all state and links owned by a buffer.
---
--- @param bufnr integer
local function clear_buffer_state(bufnr)
    state.dirty[bufnr] = nil
    if state.cursor.bufnr == bufnr then forget_cursor_state() end
    clear_buffer_highlights(bufnr)
end

--- Forget all plugin state for a buffer that is going away.
---
--- @param bufnr integer
local function forget_buffer(bufnr)
    state.attached[bufnr] = nil
    state.dirty[bufnr] = nil
    state.disabled[bufnr] = nil
    clear_cursor_state(bufnr)
end

-- ============================================================================
-- Deferred rendering
-- ============================================================================

--- Flush dirty rows, clipped to the currently visible viewport.
---
--- @param bufnr integer
--- @param expected url-open.core.DirtyInterval[]
local function flush_dirty_rows(bufnr, expected)
    if state.dirty[bufnr] ~= expected then return end

    -- Consume the batch before rendering so callbacks can queue a fresh batch.
    state.dirty[bufnr] = nil

    if not state.enabled or not api.nvim_buf_is_loaded(bufnr) then return end

    if is_buffer_skipped(bufnr) then
        clear_buffer_state(bufnr)
        return
    end

    local line_count = api.nvim_buf_line_count(bufnr)
    local ranges = {}
    local range_count = 0

    -- A buffer can appear in multiple windows in the current tab.
    local winnrs = api.nvim_tabpage_list_wins(0)
    for i = 1, #winnrs do
        local win = winnrs[i]
        if api.nvim_win_get_buf(win) == bufnr then
            local first, last = visible_row_range(win, line_count)

            if first then
                --- @cast last integer
                for index = 1, #expected do
                    local dirty = expected[index]
                    local range_first = max(first, dirty.first)
                    local range_last = min(last, dirty.last)

                    if range_first < range_last then
                        range_count = range_count + 1
                        ranges[range_count] = { range_first, range_last }
                    end
                end
            end
        end
    end

    if range_count > 0 then
        if range_count > 1 then
            tbl_sort(ranges, function(a, b) return a[1] < b[1] end)
        end

        -- Enabled parsers are resolved once and shared by every clipped range.
        local parsers, parser_count = sorted_enabled_parsers(bufnr)

        -- Adjacent or overlapping clipped ranges are rendered in one pass.
        local first, last = ranges[1][1], ranges[1][2]

        for index = 2, range_count do
            local range = ranges[index]

            if range[1] <= last then
                if range[2] > last then last = range[2] end
            else
                render_links_in_range(bufnr, first, last, parsers, parser_count)
                first, last = range[1], range[2]
            end
        end

        render_links_in_range(bufnr, first, last, parsers, parser_count)
    end

    -- An edit may have dropped the highlight; restore it for the current buffer.
    if api.nvim_get_current_buf() == bufnr then refresh_cursor_link(true) end
end

--- Add rows to the pending render batch.
---
--- The first call starts one flush after `DEBOUNCE_MS`. Later calls merge
--- intervals into the same batch without restarting the timer.
---
--- @param bufnr integer
--- @param first_row integer
--- @param last_row number 0-based exclusive row, possibly math.huge
local function mark_dirty_rows(bufnr, first_row, last_row)
    local dirty = state.dirty[bufnr]

    if not dirty then
        dirty = {}
        state.dirty[bufnr] = dirty

        defer_fn(function()
            flush_dirty_rows(bufnr, dirty)
        end, DEBOUNCE_MS)
    end

    local index = #dirty

    -- Merge only overlapping or touching intervals.
    while index > 0 do
        local range = dirty[index]

        if first_row <= range.last and last_row >= range.first then
            first_row = min(first_row, range.first)
            last_row = max(last_row, range.last)

            local last_index = #dirty
            dirty[index] = dirty[last_index]
            dirty[last_index] = nil
            index = #dirty
        else
            index = index - 1
        end
    end

    dirty[#dirty + 1] = { first = first_row, last = last_row }
end

-- ============================================================================
-- Buffer attach
-- ============================================================================

--- Attach once per buffer for the module lifetime.
---
--- @param bufnr integer
local function attach_buffer_tracking(bufnr)
    if state.attached[bufnr] then return end

    local token = {}

    local ok = api.nvim_buf_attach(bufnr, false, {
        on_lines = function(_, buf, _, first_row, last_row, new_last_row)
            if state.attached[buf] ~= token then return true end

            if not state.enabled or is_buffer_skipped(buf) then
                state.attached[buf] = nil
                clear_buffer_state(buf)
                return true
            end

            if last_row ~= new_last_row then
                mark_dirty_rows(buf, first_row, huge)
            else
                mark_dirty_rows(buf, first_row, max(new_last_row, first_row + 1))
            end

            -- The parsed row validates itself through changedtick; only the drawn
            -- highlight can be wrong, and only for edits at or above its row.
            local c = state.cursor
            if c.bufnr == buf and first_row <= c.row then clear_cursor_highlight() end
        end,

        on_reload = function(_, buf)
            if state.attached[buf] ~= token or not state.enabled then return end

            if is_buffer_skipped(buf) then
                clear_buffer_state(buf)
                return
            end

            mark_dirty_rows(buf, 0, huge)
            clear_cursor_state(buf)
        end,

        on_detach = function(_, buf)
            if state.attached[buf] == token then
                forget_buffer(buf)
            end
        end,
    })

    if ok then state.attached[bufnr] = token end
end

-- ============================================================================
-- Window scheduling
-- ============================================================================

--- Schedule rows for a window.
---
--- Without `change` the whole visible range is invalidated. With a
--- `WinScrolled` delta, only the strips that were not visible before are.
---
--- @param win integer
--- @param change? { topline?: integer, botline?: integer } WinScrolled delta
local function schedule_window_render(win, change)
    if not api.nvim_win_is_valid(win) then return end

    local bufnr = api.nvim_win_get_buf(win)
    if not api.nvim_buf_is_loaded(bufnr) then return end

    if is_buffer_skipped(bufnr) then
        clear_buffer_state(bufnr)
        return
    end

    local first, last = visible_row_range(win, api.nvim_buf_line_count(bufnr))
    if not first then return end
    --- @cast last integer

    attach_buffer_tracking(bufnr)

    local dtop, dbot = change and change.topline, change and change.botline
    if not (dtop and dbot) then
        mark_dirty_rows(bufnr, first, last)
        return
    end

    -- Previous range is the current one minus the scroll delta.
    local old_first, old_last = first - dtop, last - dbot

    if first < old_first then mark_dirty_rows(bufnr, first, min(last, old_first)) end
    if last > old_last then mark_dirty_rows(bufnr, max(first, old_last), last) end
end

--- Schedule rendering for every window in the active tab, or only windows
--- showing `bufnr` when provided.
---
--- @param bufnr? integer
local function schedule_tabpage_windows(bufnr)
    if not state.enabled then return end

    local winnrs = api.nvim_tabpage_list_wins(0)
    for i = 1, #winnrs do
        local win = winnrs[i]
        if not bufnr or api.nvim_win_get_buf(win) == bufnr then
            schedule_window_render(win)
        end
    end
end

-- ============================================================================
-- Public API
-- ============================================================================

--- Resolve an API `bufnr`: 0 means the current buffer.
---
--- @param bufnr? integer
--- @return integer|nil
local function resolve_bufnr(bufnr)
    if bufnr == 0 then return api.nvim_get_current_buf() end
    return bufnr
end

--- Enable automatic URL highlighting.
---
--- With no argument, enable globally and re-enable every buffer. With `bufnr`,
--- re-enable only that buffer; pass 0 for the current buffer.
---
--- @param bufnr? integer 0 for current buffer, nil for all buffers
function M.enable_highlighting(bufnr)
    bufnr = resolve_bufnr(bufnr)

    -- Per-buffer: clear the opt-out and restore its visible marks.
    if bufnr then
        if not api.nvim_buf_is_valid(bufnr) then return end

        state.disabled[bufnr] = nil
        if state.enabled then
            schedule_tabpage_windows(bufnr)
            if api.nvim_get_current_buf() == bufnr then refresh_cursor_link(true) end
        end
        return
    end

    -- Global: re-enable every buffer, registering autocmds on a cold start.
    state.disabled = {}

    if state.enabled then
        schedule_tabpage_windows()
        refresh_cursor_link(true)
        return
    end
    state.enabled = true

    local group = api.nvim_create_augroup(AUGROUP_NAME, { clear = true })

    api.nvim_create_autocmd({
        "BufWipeout",
        "BufWinEnter",
        "WinEnter",
        "BufEnter",
        "WinScrolled",
        "TabEnter",
        "CursorMoved",
        "CursorMovedI",
    }, {
        group = group,
        callback = function(args)
            local event = args.event
            if event == "BufWipeout" then
                forget_buffer(args.buf)
            elseif event == "WinScrolled" then
                for key, change in pairs(vim.v.event) do
                    -- Event dictionary keys are strings; window IDs are numeric.
                    local win = key ~= "all" and tonumber(key)
                    if win then schedule_window_render(win, change) end
                end
            elseif event == "TabEnter" then
                schedule_tabpage_windows()
                refresh_cursor_link(true)
            elseif event == "CursorMoved" or event == "CursorMovedI" then
                refresh_cursor_link()
            elseif event == "WinEnter" or event == "BufEnter" then
                refresh_cursor_link(true)
            else -- BufWinEnter
                schedule_window_render(api.nvim_get_current_win())
                refresh_cursor_link(true)
            end
        end,
    })

    schedule_tabpage_windows()
    refresh_cursor_link()
end

--- Disable automatic URL highlighting.
---
--- With no argument, disable globally. With `bufnr`, disable only that buffer;
--- pass 0 for the current buffer. A per-buffer disable persists until the
--- buffer is wiped or `enable_highlighting` is called for it (or globally).
---
--- @param bufnr? integer 0 for current buffer, nil for all buffers
function M.disable_highlighting(bufnr)
    bufnr = resolve_bufnr(bufnr)

    -- Per-buffer: remember it and clear its marks.
    if bufnr then
        if not api.nvim_buf_is_valid(bufnr) then return end

        state.disabled[bufnr] = true
        clear_buffer_state(bufnr)
        return
    end

    -- Global: always tear down and clear every mark, even when already off.
    state.enabled = false
    state.disabled = {}

    -- Stale debounce callbacks fail the identity check after this replacement.
    state.dirty = {}
    forget_cursor_state()

    pcall(api.nvim_del_augroup_by_name, AUGROUP_NAME)

    local bufnrs = api.nvim_list_bufs()
    for i = 1, #bufnrs do
        local buffer = bufnrs[i]
        if api.nvim_buf_is_valid(buffer) then clear_buffer_highlights(buffer) end
    end
end

--- Open the URL chosen by the cursor position.
function M.open_url_under_cursor()
    local logger = require("url-open.logger")
    local win = api.nvim_get_current_win()
    local bufnr = api.nvim_win_get_buf(win)
    local pos = api.nvim_win_get_cursor(win)
    local url

    if api.nvim_buf_is_loaded(bufnr) and not is_buffer_skipped(bufnr) then
        -- Same highlight group as the cursor refresh: the cached links are shared.
        local links = row_links(bufnr, pos[1] - 1, config.highlight.active.hl_group)
        local link = pick_link(links, pos[2])
        url = link and link.url
    end

    if not url then
        logger.warn("No URL found")
        return
    end

    -- `vim.ui.open` is the only opener; a failure is logged, never retried.
    local process, error_message = vim.ui.open(url)
    if not process or error_message then
        logger.error("Failed to open " .. url .. (error_message and (": " .. error_message) or ""))
        return
    end

    logger.info("Opening " .. url)
end

--- Setup the plugin.
---
--- @param opts? url-open.Options
function M.setup(opts)
    if opts then Config.override(opts) end

    if config.native_mapping then
        vim.keymap.set("n", "gx", function()
            M.open_url_under_cursor()
        end, { desc = "Open URL under cursor" })
    end

    M.enable_highlighting()
end

return M
