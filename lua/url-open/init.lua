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

local AUGROUP_NAME = "url-open-highlighting"
local LINK_NAMESPACE = api.nvim_create_namespace("url-open")
local ACTIVE_LINK_NAMESPACE = api.nvim_create_namespace("url-open-cursor")

local DEBOUNCE_MS = 100
local DEFAULT_PRIORITY = 999
local BYTE_CARET = require("url-open.parsers.shared.util").BYTE.CARET

-- ============================================================================
-- State
-- ============================================================================

--- @class url-open.BufferState.DirtyInterval
--- @field first integer 0-based inclusive buffer row
--- @field last number 0-based exclusive buffer row, possibly math.huge

--- Parsed row under the cursor plus the highlight drawn for it.
---
--- @class url-open.Cursor
--- @field win integer|nil window owning the highlight
--- @field bufnr integer|nil buffer of the parsed row
--- @field row integer|nil 0-based parsed row
--- @field tick integer|nil changedtick when the row was parsed
--- @field links url-open.Link[]|nil links from the parsed row sorted by `col_start`
--- @field link url-open.Link|nil link currently highlighted
--- @field dirty? boolean active cursor highlight needs reconciliation after an edit

--- Everything tracked for a single buffer.
---
--- @class url-open.BufferState
--- @field token table|nil set while attached, used to reject stale attach callbacks
--- @field disabled true|nil buffer opted out of highlighting
--- @field dirty url-open.BufferState.DirtyInterval[]|nil pending dirty rows

--- Whether automatic highlighting is active.
--- @type boolean
local enabled = false

--- Parsed cursor row and its highlight.
--- @type url-open.Cursor
local cursor = {}

--- Buffer number to its per-buffer state, created on first index.
---
--- Indexing never returns nil. Entries are removed by `forget_buffer`.
---
--- @type table<integer, url-open.BufferState>
local buffers = {}
do
    setmetatable(buffers, {
        __index = function(t, bufnr)
            local b = {}
            t[bufnr] = b
            return b
        end,
    })
    api.nvim_create_autocmd("BufWipeout", {
        group = api.nvim_create_augroup("url-open-bufwipeout", { clear = true }),
        callback = function(args)
            buffers[args.buf] = nil
        end,
    })
end

--- Whether a buffer is skipped, either by config or by an explicit disable.
--- @param bufnr integer
--- @return boolean
local function is_buffer_skipped(bufnr)
    return is_excluded(bufnr) or buffers[bufnr].disabled == true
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

--- Whether a parser's `enabled` setting opts it in for a buffer.
---
--- `true` always enables. A function is called with the buffer number. A string
--- or string array is matched as a Lua pattern against the buffer name.
---
--- @param setting url-open.ParserSpec.Enabled
--- @param bufnr integer
--- @param bufname string
--- @return boolean
local function is_parser_enabled(setting, bufnr, bufname)
    if setting == true then return true end

    local setting_type = type(setting)
    if setting_type == "function" then
        return setting(bufnr, bufname) == true
    elseif setting_type == "string" then
        return str_find(bufname, setting) ~= nil
    elseif setting_type == "table" then
        for i = 1, #setting do
            if str_find(bufname, setting[i]) ~= nil then
                return true
            end
        end
    end

    return false
end

--- Default priority of a parser's links.
---
--- A function is called with the buffer number. Anything but a number falls
--- back to `DEFAULT_PRIORITY`.
---
--- @param setting url-open.ParserSpec.Priority
--- @param bufnr integer
--- @return number
local function parser_priority(setting, bufnr)
    if type(setting) == "function" then setting = setting(bufnr) end
    return type(setting) == "number" and setting or DEFAULT_PRIORITY
end

--- Get the parsers enabled for a buffer.
---
--- Parsers are not enabled implicitly: `enabled` must be true, a function
--- returning true, or a buffer-name pattern that matches. `enabled` is read
--- before the lazy metatable is attached. The order is the config iteration
--- order; it only breaks ties between links that are otherwise equal, since
--- overlaps are settled per link by `collect_links`.
---
--- @param bufnr integer
--- @return url-open.ParserSpec[] parsers
--- @return integer count
local function enabled_parsers(bufnr)
    local result, count = {}, 0
    local bufname = api.nvim_buf_get_name(bufnr)

    for _, parser in pairs(config.parsers) do
        if parser and is_parser_enabled(parser.enabled, bufnr, bufname) then
            count = count + 1
            result[count] = lazy_parser(parser)
        end
    end

    return result, count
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

    return matches, count
end

--- A link waiting to be accepted.
---
--- `row`, `col_start` and `col_end` copy the link's position so sorting and
--- the overlap sweep do not repeatedly index into the link.
---
--- @class url-open.Candidate
--- @field link url-open.Link
--- @field parser url-open.ParserSpec parser that produced the link
--- @field priority number lower wins
--- @field row integer
--- @field col_start integer link.col_start
--- @field col_end integer link.col_end
--- @field order integer discovery order, earlier wins ties
--- @field resolved? boolean set while settling a cluster once it has been decided
--- @field accepted? boolean set while settling a cluster when its link is kept

--- Sort by row, then column. The discovery order keeps the sort deterministic
--- because `table.sort` is not stable.
---
--- @param a url-open.Candidate
--- @param b url-open.Candidate
--- @return boolean
local function candidate_by_position(a, b)
    if a.row ~= b.row then return a.row < b.row end
    if a.col_start ~= b.col_start then return a.col_start < b.col_start end
    return a.order < b.order
end

--- Whether `a` should be settled before `b` inside an overlapping cluster.
---
--- Lower priority first, then the longer span, then the one found first.
---
--- @param a url-open.Candidate
--- @param b url-open.Candidate
--- @return boolean
local function candidate_before(a, b)
    if a.priority ~= b.priority then return a.priority < b.priority end

    local a_length, b_length = a.col_end - a.col_start, b.col_end - b.col_start
    if a_length ~= b_length then return a_length > b_length end

    return a.order < b.order
end

--- Settle one cluster of mutually chained overlapping candidates.
---
--- Candidates are already sorted by row and starting column. Keep their original
--- order intact so accepted links can be appended without another sort.
---
--- Resolution follows `candidate_before`:
---   1. Lower priority wins.
---   2. Longer ranges win when priorities are equal.
---   3. Earlier discovery order breaks remaining ties.
---
--- A candidate is rejected immediately when it overlaps an already accepted
--- candidate. Otherwise, its parser's `verify_on_conflict` callback decides
--- whether it should be accepted:
---   * No callback: accept.
---   * Returns true: accept.
---   * Returns false or nil: reject without reserving the range.
---
--- The blocking scan uses positional ordering to stop early. Once another
--- candidate starts at or beyond `best.col_end`, all remaining candidates start
--- too far to the right to overlap `best`.
---
--- Conflict clusters are expected to be small, so selecting candidates and
--- checking accepted ranges with direct scans avoids temporary allocations
--- and the overhead of maintaining an additional index.
---
--- @param candidates url-open.Candidate[] position-sorted candidates
--- @param first_index integer first candidate of the cluster
--- @param last_index integer last candidate of the cluster
--- @param links url-open.Link[]
--- @param link_count integer
--- @param bufnr integer
--- @return integer link_count
local function settle_cluster(candidates, first_index, last_index, links, link_count, bufnr)
    -- Process every candidate exactly once, in precedence order.
    for _ = first_index, last_index do
        -- Find the highest-precedence candidate that has not been processed.
        local best

        for i = first_index, last_index do
            local candidate = candidates[i]

            if not candidate.resolved
                and (not best or candidate_before(candidate, best))
            then
                best = candidate
            end
        end

        --- @cast best url-open.Candidate

        -- Mark it immediately so the next iteration cannot select it again.
        best.resolved = true

        -- Candidate ranges use half-open intervals: [first, last).
        -- Two ranges overlap when each starts before the other's exclusive end.
        --
        -- Since candidates are sorted by starting column, there is no reason
        -- to inspect candidates starting at or beyond best.col_end.
        local blocked = false

        for i = first_index, last_index do
            local other = candidates[i]

            if other.col_start >= best.col_end then break end

            -- Only accepted candidates can block. An accepted candidate
            -- overlaps best when its exclusive end extends beyond best.col_start.
            if other.accepted and other.col_end > best.col_start then
                blocked = true
                break
            end
        end

        -- A blocked candidate is discarded without invoking its callback.
        -- Otherwise, let its parser decide whether the candidate is valid.
        if not blocked then
            local parser = best.parser
            local verify_on_conflict = parser.verify_on_conflict

            if not verify_on_conflict
                or verify_on_conflict(parser, best.link, bufnr) == true
            then
                best.accepted = true
            end
        end
    end

    -- Candidates have not been reordered, so this pass preserves positional
    -- order even though they were evaluated according to precedence.
    for i = first_index, last_index do
        local candidate = candidates[i]

        if candidate.accepted then
            link_count = link_count + 1
            links[link_count] = candidate.link
        end
    end

    return link_count
end

--- Collect valid links from a buffer range and resolve overlapping candidates.
---
--- Phase 1 - Collection:
--- Run every enabled parser against each non-empty line. Custom parsing and
--- pattern matching can both produce candidates. Validate each link and store
--- its position, priority, parser, and discovery order.
---
--- Phase 2 - Resolution:
--- Sort candidates by row and starting column, then sweep through the sorted
--- list to identify clusters of chained overlaps.
---
--- A cluster is a group of candidates on the same row whose ranges are
--- connected through overlaps. `cluster_end` tracks the furthest exclusive
--- endpoint encountered, allowing the sweep to detect chained overlaps
--- without comparing every candidate against the entire list.
---
---   * A candidate outside any cluster is accepted directly.
---   * Candidates inside a cluster compete according to `candidate_before`.
---   * `verify_on_conflict` is consulted only when no accepted candidate blocks
---     the candidate being considered.
---
--- The final links are non-overlapping and sorted by row, then by column.
---
--- @param bufnr integer
--- @param first_row integer 0-based inclusive row
--- @param last_row integer 0-based exclusive row
--- @param parsers url-open.ParserSpec[]
--- @param parser_count integer
--- @return url-open.Link[] links
--- @return integer count
local function collect_links(bufnr, first_row, last_row, parsers, parser_count)
    -- No enabled parsers or no requested rows means there is nothing to collect.
    if parser_count == 0 or first_row >= last_row then return {}, 0 end

    local lines = api.nvim_buf_get_lines(bufnr, first_row, last_row, false)
    local line_count = #lines
    if line_count == 0 then return {}, 0 end

    --- @type url-open.Candidate[]
    local candidates = {}
    local candidate_count = 0

    --- Validate and queue a parser-produced link.
    ---
    --- A parser can target the current row or override `link.row` to place the
    --- link on another row within the requested range.
    ---
    --- Coordinates are 0-based byte offsets with an exclusive ending column.
    --- Invalid positions, empty URLs, and links outside the requested lines
    --- are discarded before they enter the candidate list.
    ---
    --- @param link url-open.Link
    --- @param row integer
    --- @param parser url-open.ParserSpec
    --- @param default_priority number
    local function queue_link(link, row, parser, default_priority)
        local target_row = link.row or row
        link.row = target_row

        local target_line = lines[target_row - first_row + 1]
        if not target_line then return end

        local first, last = link.col_start, link.col_end
        if #link.url == 0 or first < 0 or last <= first or last > #target_line then return end

        -- A link-level priority overrides the parser's default priority.
        local priority = link.priority
        if type(priority) ~= "number" then priority = default_priority end

        candidate_count = candidate_count + 1
        candidates[candidate_count] = {
            link = link,
            parser = parser,
            priority = priority,
            row = target_row,
            col_start = first,
            col_end = last,
            -- Discovery order provides deterministic tie-breaking because
            -- table.sort does not guarantee stable ordering.
            order = candidate_count,
        }
    end

    -- Phase 1: collect candidates from every enabled parser.
    for parser_index = 1, parser_count do
        local parser = parsers[parser_index]
        local default_priority = parser_priority(parser.priority, bufnr)
        local parse = parser.parse
        local patterns = parser.pattern

        -- Parser iteration order determines discovery order between otherwise
        -- equal candidates.
        for line_index = 1, line_count do
            local line = lines[line_index]

            if line ~= "" then
                local row = first_row + line_index - 1

                -- A parser may implement custom extraction independently of
                -- pattern matching. Both mechanisms can produce candidates.
                if parse then
                    local parsed = parse(parser, line, bufnr, row)
                    if parsed then
                        for index = 1, #parsed do
                            queue_link(parsed[index], row, parser, default_priority)
                        end
                    end
                end

                -- Patterns can be static or generated separately for each line.
                local line_patterns = patterns
                if type(line_patterns) == "function" then
                    line_patterns = line_patterns(parser, line, bufnr, row)
                end

                if line_patterns then
                    -- Preserve the complete PatternMatch and its captures because
                    -- the resolver may need them to construct the final link.
                    local matches, match_count = find_pattern_matches(line, line_patterns)
                    --- @cast matches url-open.PatternMatch[]

                    local resolve = parser.resolve

                    for index = 1, match_count do
                        local match = matches[index]
                        --- @type url-open.Link|nil
                        local link

                        if resolve then
                            link = resolve(parser, match, line, bufnr, row)
                        else
                            link = {
                                col_start = match.col_start,
                                col_end = match.col_end,
                                url = match.value,
                            }
                        end

                        if link then
                            queue_link(link, row, parser, default_priority)
                        end
                    end
                end
            end
        end
    end

    if candidate_count == 0 then return {}, 0 end

    -- Phase 2: sort once so candidates are grouped by row and starting column.
    -- The discovery order provides deterministic ordering for equal positions.
    if candidate_count > 1 then
        tbl_sort(candidates, candidate_by_position)
    end

    local links, link_count = {}, 0
    local index = 1

    -- Sweep the sorted candidates from left to right, resolving one cluster
    -- at a time. Non-overlapping candidates bypass conflict resolution.
    while index <= candidate_count do
        local head = candidates[index]
        local cluster_row, cluster_end = head.row, head.col_end
        local stop = index

        -- Extend the current cluster while the next candidate belongs to the
        -- same row and starts before the furthest endpoint in this cluster.
        -- Updating cluster_end handles chained overlaps where a candidate
        -- overlaps a previous candidate but does not overlap the cluster head.
        while stop < candidate_count do
            local next_candidate = candidates[stop + 1]
            if next_candidate.row ~= cluster_row or next_candidate.col_start >= cluster_end then
                break
            end

            if next_candidate.col_end > cluster_end then
                cluster_end = next_candidate.col_end
            end
            stop = stop + 1
        end

        if stop == index then
            -- A singleton cannot conflict with another candidate, so accept it
            -- directly without invoking verify_on_conflict.
            link_count = link_count + 1
            links[link_count] = head.link
        else
            link_count = settle_cluster(candidates, index, stop, links, link_count, bufnr)
        end

        index = stop + 1
    end

    return links, link_count
end

-- ============================================================================
-- Cursor row cache and link
-- ============================================================================

--- Choose the link that best matches a byte column.
---
--- `links` must be sorted by `col_start`; they never overlap, so `col_end` is
--- ascending too. The first link ending after `col` either contains it
--- or is the first one to its right. Unless `exact_cursor_match` is set, a column
--- past every URL falls back to the last one on the row.
---
--- Highlighting and opening both use this, so the highlight always shows what
--- will be opened.
---
--- @param links url-open.Link[]
--- @param col integer 0-based byte column
--- @return url-open.Link|nil
local function pick_link(links, col)
    local count = #links
    local exact_cursor_match = config.exact_cursor_match

    for index = 1, count do
        local link = links[index]
        if col < link.col_end then
            if link.col_start <= col or not exact_cursor_match then return link end
            return nil
        end
    end

    if count > 0 and not exact_cursor_match then return links[count] end
    return nil
end

--- Remove only the drawn highlight; the parsed row stays cached.
local function clear_active_link()
    if not cursor.link then return end

    Renderer.clear(cursor.bufnr, ACTIVE_LINK_NAMESPACE)
    cursor.link = nil
end

--- Forget the cached row without touching extmarks.
local function forget_cursor_state()
    cursor.win, cursor.bufnr, cursor.row, cursor.tick, cursor.links, cursor.link, cursor.dirty =
        nil, nil, nil, nil, nil, nil, nil
end

--- Remove the highlight and forget the cached row.
---
--- With `bufnr`, nothing happens unless the cursor state belongs to it.
---
--- @param bufnr? integer
local function clear_cursor_state(bufnr)
    if bufnr and cursor.bufnr ~= bufnr then return end
    clear_active_link()
    forget_cursor_state()
end

--- Return the links for one row, reusing the cursor-row cache when valid.
---
--- `changedtick` determines whether parsed links are current. `dirty` has a
--- separate responsibility: it keeps the active extmark pending until
--- `render_active_link()` reconciles it. A caller such as `open_url_under_cursor()`
--- may refresh the parsed links without consuming that pending UI update.
---
--- @param bufnr integer
--- @param row integer 0-based
--- @param force? boolean skip the cache
--- @return url-open.Link[] links
local function row_links(bufnr, row, force)
    local tick = api.nvim_buf_get_changedtick(bufnr)

    if not force
        and cursor.links
        and cursor.bufnr == bufnr
        and cursor.row == row
        and cursor.tick == tick
    then
        return cursor.links
    end

    -- A different buffer or row cannot reuse the cursor cache. Reset also drops
    -- the active extmark tied to the old location.
    if cursor.bufnr ~= bufnr or cursor.row ~= row then
        clear_cursor_state()
    end

    local parsers, parser_count = enabled_parsers(bufnr)
    local links = collect_links(bufnr, row, row + 1, parsers, parser_count)

    -- Update parsed data only. Do not clear `dirty`: the active extmark may
    -- still need to be replaced even when another caller triggered this parse.
    cursor.bufnr, cursor.row, cursor.tick, cursor.links = bufnr, row, tick, links

    return links
end

--- Refresh only the URL the cursor would open.
---
--- @param force? boolean
local function render_active_link(force)
    if not enabled then return end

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
    local same_row = cursor.bufnr == bufnr and cursor.row == row
    local previous = same_row and cursor.link or nil
    local can_reuse = not force and same_row and not cursor.dirty

    -- The active extmark is buffer-scoped. Switching windows that show the same
    -- row and link only changes the owning window; it needs no redraw.
    if can_reuse and previous
        and previous.col_start <= col
        and col < previous.col_end
    then
        cursor.win = win
        return
    end

    local links = row_links(bufnr, row, force)
    local link = pick_link(links, col)

    -- Reuse the extmark when reparsing/selection yields the same link. A dirty
    -- cursor row is excluded because edits may have adjusted the old extmark.
    if can_reuse and previous and link
        and previous.col_start == link.col_start
        and previous.col_end == link.col_end
        and previous.url == link.url
    then
        cursor.win, cursor.link = win, link
        return
    end

    -- No old or new active link means there is no extmark work to perform.
    if not link and not previous then
        cursor.win = nil
        cursor.dirty = nil
        return
    end

    if previous then clear_active_link() end

    cursor.win = link and win or nil
    cursor.link = link

    if link then
        Renderer.render(bufnr, ACTIVE_LINK_NAMESPACE, link, active.hl_group)
    end

    -- Clear the invalidation only after the active extmark has been reconciled.
    cursor.dirty = nil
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
    Renderer.clear(bufnr, LINK_NAMESPACE, first_row, last_row)

    local l = config.highlight.link
    if l.enabled == false or parser_count == 0 then return end

    local links, count = collect_links(bufnr, first_row, last_row, parsers, parser_count)
    if count > 0 then Renderer.render_many(bufnr, LINK_NAMESPACE, links, l.hl_group) end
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
    Renderer.clear(bufnr, LINK_NAMESPACE)
    Renderer.clear(bufnr, ACTIVE_LINK_NAMESPACE)
end

--- Clear all state and links owned by a buffer.
---
--- @param bufnr integer
local function clear_buffer_state(bufnr)
    buffers[bufnr].dirty = nil
    if cursor.bufnr == bufnr then forget_cursor_state() end
    clear_buffer_highlights(bufnr)
end

--- Forget all plugin state for a buffer that is going away.
---
--- @param bufnr integer
local function forget_buffer(bufnr)
    buffers[bufnr] = nil
    clear_cursor_state(bufnr)
end

-- ============================================================================
-- Deferred rendering
-- ============================================================================

--- Flush dirty rows, clipped to the currently visible viewport.
---
--- @param bufnr integer
--- @param expected url-open.BufferState.DirtyInterval[]
local function flush_dirty_rows(bufnr, expected)
    local b = buffers[bufnr]
    if b.dirty ~= expected then return end

    -- Consume the batch before rendering so callbacks can queue a fresh batch.
    b.dirty = nil

    if not enabled or not api.nvim_buf_is_loaded(bufnr) then return end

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
        local parsers, parser_count = enabled_parsers(bufnr)
        local first, last = ranges[1][1], ranges[1][2]

        -- Adjacent or overlapping clipped ranges are rendered in one pass.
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

    -- Only refresh the active link when its source row was actually affected.
    -- Unrelated edits advance the cached changedtick and leave the cursor UI alone.
    if cursor.bufnr == bufnr and cursor.dirty and api.nvim_get_current_buf() == bufnr then
        render_active_link()
    end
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
    local b = buffers[bufnr]
    local dirty = b.dirty

    if not dirty then
        dirty = {}
        b.dirty = dirty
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
    local b = buffers[bufnr]
    if b.token then return end

    local token = {}

    local ok = api.nvim_buf_attach(bufnr, false, {
        on_lines = function(_, buf, changedtick, first_row, last_row, new_last_row)
            local cur = buffers[buf]
            if cur.token ~= token then return true end

            if not enabled or is_buffer_skipped(buf) then
                cur.token = nil
                clear_buffer_state(buf)
                return true
            end

            -- `on_lines` reports old and new half-open ranges. Only the new
            -- replacement rows need reparsing; extmarks below them move with
            -- inserted/deleted lines automatically.
            mark_dirty_rows(buf, first_row, max(new_last_row, first_row + 1))

            if cursor.bufnr == buf and cursor.row ~= nil then
                local structural_change = last_row ~= new_last_row
                local cursor_affected = first_row <= cursor.row
                    and (cursor.row < last_row or structural_change)

                if cursor_affected then
                    -- The active extmark must be reconciled after the edit.
                    -- `changedtick` independently invalidates the parsed-link cache.
                    cursor.dirty = true
                elseif not cursor.dirty then
                    -- The cached row's text and row number are unchanged.
                    -- Advance its tick so an edit elsewhere does not invalidate it.
                    cursor.tick = changedtick
                end
            end
        end,

        -- A changedtick can advance without text changing. Keep a valid cached
        -- cursor row in sync without parsing or rendering anything.
        on_changedtick = function(_, buf, changedtick)
            if buffers[buf].token ~= token then return end
            if cursor.bufnr == buf and not cursor.dirty then
                cursor.tick = changedtick
            end
        end,

        on_reload = function(_, buf)
            local cur = buffers[buf]
            if cur.token ~= token then return true end
            if not enabled then return end

            if is_buffer_skipped(buf) then
                clear_buffer_state(buf)
                return
            end

            mark_dirty_rows(buf, 0, huge)

            -- Reload replaces the whole buffer. Invalidate the parsed cache
            -- explicitly and keep the active extmark pending for reconciliation.
            if cursor.bufnr == buf then
                cursor.tick = nil
                cursor.dirty = true
            end
        end,

        -- Only one attachment is alive per buffer (`token` gates re-attach), so
        -- no token check is needed. Forgetting here also removes any empty entry
        -- a late callback recreated after `BufWipeout`.
        on_detach = function(_, buf)
            forget_buffer(buf)
        end,
    })

    if ok then b.token = token end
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
    if not enabled then return end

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

        buffers[bufnr].disabled = nil
        if enabled then
            schedule_tabpage_windows(bufnr)
            if api.nvim_get_current_buf() == bufnr then render_active_link(true) end
        end
        return
    end

    -- Global: re-enable every buffer, registering autocmds on a cold start.
    -- Only `disabled` is reset: `token` and `dirty` must survive.
    for _, b in pairs(buffers) do b.disabled = nil end

    if enabled then
        schedule_tabpage_windows()
        render_active_link(true)
        return
    end
    enabled = true

    local group = api.nvim_create_augroup(AUGROUP_NAME, { clear = true })
    api.nvim_create_autocmd({
        "BufWinEnter",
        "WinEnter",
        "WinScrolled",
        "TabEnter",
        "CursorMoved",
        "CursorMovedI",
    }, {
        group = group,
        callback = function(args)
            local event = args.event
            if event == "WinScrolled" then
                for key, change in pairs(vim.v.event) do
                    -- Event dictionary keys are strings; window IDs are numeric.
                    local win = key ~= "all" and tonumber(key)
                    if win then schedule_window_render(win, change) end
                end
            elseif event == "TabEnter" then
                schedule_tabpage_windows()
                render_active_link()
            elseif event == "CursorMoved" or event == "CursorMovedI" then
                render_active_link()
            elseif event == "BufWinEnter" then
                -- A newly displayed buffer needs its initial visible range.
                schedule_window_render(api.nvim_get_current_win())
                render_active_link()
            else -- WinEnter
                -- The window's buffer decorations already exist. Only update
                -- the active cursor selection; do not rescan its whole viewport.
                render_active_link()
            end
        end,
    })

    schedule_tabpage_windows()
    render_active_link()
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

        buffers[bufnr].disabled = true
        clear_buffer_state(bufnr)
        return
    end

    -- Global: always tear down and clear every mark, even when already off.
    enabled = false

    -- Reset fields in place: replacing `buffers` would lose `token` and make
    -- already-attached buffers attach a second time.
    for _, b in pairs(buffers) do
        b.disabled = nil
        -- Stale debounce callbacks fail the identity check after this reset.
        b.dirty = nil
    end
    forget_cursor_state()

    pcall(api.nvim_del_augroup_by_name, AUGROUP_NAME)

    local bufnrs = api.nvim_list_bufs()
    for i = 1, #bufnrs do
        local buffer = bufnrs[i]
        if api.nvim_buf_is_valid(buffer) then clear_buffer_highlights(buffer) end
    end
end

function M.open_url_under_cursor()
	local logger = require("url-open.logger")
	local win = api.nvim_get_current_win()
	local bufnr = api.nvim_win_get_buf(win)
	local pos = api.nvim_win_get_cursor(win)
	local url

	if api.nvim_buf_is_loaded(bufnr) and not is_buffer_skipped(bufnr) then
		-- Reuse the cursor-row cache when valid; otherwise parse this row now.
		-- `row_links()` never consumes `cursor.dirty`, so opening a link cannot
		-- suppress a pending active-extmark refresh in the deferred flush.
		local links = row_links(bufnr, pos[1] - 1)
		local link = pick_link(links, pos[2])
		url = link and link.url
	end

	if not url then
		logger.warn("No URL found")
		return
	end

	-- Delegate all opening and safety decisions to the safe opener.
	-- It may complete asynchronously when confirmation is required.
	require("url-open.opener").open(url, function(status, message)
		if status == "error" then
			logger.error(message)
		elseif status == "cancelled" then
			-- Cancellation is not an error.
			return
		else
			logger.info(message)
		end
	end)
end

--- Open the URL chosen by the cursor position.
-- function M.open_url_under_cursor()
--     local logger = require("url-open.logger")
--     local win = api.nvim_get_current_win()
--     local bufnr = api.nvim_win_get_buf(win)
--     local pos = api.nvim_win_get_cursor(win)
--     local url
--
--     if api.nvim_buf_is_loaded(bufnr) and not is_buffer_skipped(bufnr) then
--         -- Reuse the cursor-row cache when valid; otherwise parse this row now.
--         -- `row_links()` never consumes `cursor.dirty`, so opening a link cannot
--         -- suppress a pending active-extmark refresh in the deferred flush.
--         local links = row_links(bufnr, pos[1] - 1)
--         local link = pick_link(links, pos[2])
--         url = link and link.url
--     end
--
--     if not url then
--         logger.warn("No URL found")
--         return
--     end
--
--     -- `vim.ui.open` is the only opener; a failure is logged, never retried.
--     local process, error_message = vim.ui.open(url)
--     if not process or error_message then
--         logger.error("Failed to open " .. url .. (error_message and (": " .. error_message) or ""))
--         return
--     end
--
--     logger.info("Opening " .. url)
-- end

--- Setup the plugin.
---
--- @param opts? url-open.Options
function M.setup(opts)
    if opts then Config.override(opts) end

    if config.native_mapping then
        vim.keymap.set("n", "gx", M.open_url_under_cursor, {
            desc = "Open URL under cursor",
        })
    end

    M.enable_highlighting()
end

return M
