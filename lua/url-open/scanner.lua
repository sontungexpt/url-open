local type, pairs = type, pairs
local getmetatable, setmetatable = getmetatable, setmetatable
local str_find, str_sub, str_byte = string.find, string.sub, string.byte
local tbl_pack, tbl_sort = table.pack or vim.F.pack_len, table.sort
local api = vim.api

local config = require("url-open.config").current


local M = {}

-- ============================================================================
-- Parsers
-- ============================================================================

--- `__index` of a lazy parser: load its module on first use, then read from it.
--- @param parser url-open.ParserSpec
--- @param key any
local function lazy_index(parser, key)
    local path = parser.path
    if not path then return nil end

    -- No pcall: a broken parser path should raise, not fail silently.
    local module = require(path)

    local mt = getmetatable(parser)
    mt.__index = module
    mt.__metatable = path -- lock the metatable once loaded

    return module[key]
end

--- @param parser url-open.ParserSpec
--- @return url-open.ParserSpec
local function lazy_parser(parser)
    if parser.path and not getmetatable(parser) then
        return setmetatable(parser, { __index = lazy_index })
    end
    return parser
end

--- `true` enables; a function is called; a string or string[] is a Lua pattern
--- matched against the buffer name.
--- @param setting url-open.ParserSpec.Enabled
--- @param bufnr integer
--- @param bufname string
--- @return boolean
local function is_enabled(setting, bufnr, bufname)
    if setting == true then return true end

    local kind = type(setting)
    if kind == "function" then
        return setting(bufnr, bufname) == true
    elseif kind == "string" then
        return str_find(bufname, setting) ~= nil
    elseif kind == "table" then
        for i = 1, #setting do
            if str_find(bufname, setting[i]) ~= nil then return true end
        end
    end

    return false
end

--- @param setting? url-open.ParserSpec.Priority
--- @param bufnr integer
--- @return number
local function default_priority(setting, bufnr)
    if type(setting) == "function" then setting = setting(bufnr) end
    return type(setting) == "number" and setting or 999
end

--- Parsers enabled for a buffer. Order only breaks ties between equal links.
--- @param bufnr integer
--- @return url-open.ParserSpec[] parsers
--- @return integer count
function M.enabled_parsers(bufnr)
    local parsers, count = {}, 0
    local bufname = api.nvim_buf_get_name(bufnr)

    for _, parser in pairs(config.parsers) do
        if parser and is_enabled(parser.enabled, bufnr, bufname) then
            count = count + 1
            parsers[count] = lazy_parser(parser)
        end
    end

    return parsers, count
end

-- ============================================================================
-- Pattern matching
-- ============================================================================

--- One match record that keeps every capture of `string.find`.
--- @return url-open.PatternMatch|nil
local function make_match(str, pattern, start_pos, end_pos, ...)
    if not start_pos then return nil end
    --- @cast end_pos integer

    --- @type url-open.PatternMatch
    return {
        col_start = start_pos - 1,
        col_end = end_pos,
        value = str_sub(str, start_pos, end_pos),
        pattern = pattern,
        captures = tbl_pack(...),
    }
end

--- Every non-empty match of one or more Lua patterns in a line.
--- @param str string
--- @param patterns url-open.Parser.Pattern
--- @return url-open.PatternMatch[]|nil matches
--- @return integer count
local function find_matches(str, patterns)
    local str_len = #str
    if str_len == 0 then return nil, 0 end

    local list = type(patterns) == "table" and patterns or nil
    --- @cast list string[]|nil
    local pattern_count = list and #list or 1
    local matches, count = nil, 0

    for i = 1, pattern_count do
        local pattern = list and list[i] or patterns
        --- @cast pattern string
        -- `find` anchors `^` at `init`, so an anchored pattern matches only once.
        local anchored = str_byte(pattern, 1) == 94 -- "^"
        local init = 1

        while init <= str_len + 1 do
            local match = make_match(str, pattern, str_find(str, pattern, init))
            if not match then break end

            if match.col_end > match.col_start then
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

-- ============================================================================
-- Overlap resolution
-- ============================================================================

--- A link waiting to be accepted. Position is copied to avoid re-indexing.
--- @class (private) url-open.scanner.Candidate
--- @field link url-open.Link
--- @field parser url-open.ParserSpec
--- @field priority number lower wins
--- @field row integer
--- @field col_start integer
--- @field col_end integer
--- @field order integer discovery order, earlier wins ties
--- @field resolved? boolean already decided while settling a cluster
--- @field accepted? boolean kept while settling a cluster

--- Row, then column. `order` makes the unstable `table.sort` deterministic.
--- @param a url-open.scanner.Candidate
--- @param b url-open.scanner.Candidate
--- @return boolean
local function by_position(a, b)
    if a.row ~= b.row then return a.row < b.row end
    if a.col_start ~= b.col_start then return a.col_start < b.col_start end
    return a.order < b.order
end

--- Lower priority, then longer span, then earlier discovery.
--- @param a url-open.scanner.Candidate
--- @param b url-open.scanner.Candidate
--- @return boolean
local function wins_over(a, b)
    if a.priority ~= b.priority then return a.priority < b.priority end

    local a_length, b_length = a.col_end - a.col_start, b.col_end - b.col_start
    if a_length ~= b_length then return a_length > b_length end

    return a.order < b.order
end

--- Settle one cluster of chained overlapping candidates.
---
--- Candidates are visited by precedence (`wins_over`) but never reordered, so
--- accepted links come out positionally sorted. One that overlaps an accepted
--- link is dropped without calling its callback; otherwise its parser's
--- `verify_on_conflict` decides (absent or `true` accepts, anything else drops).
---
--- Clusters are small, so direct scans beat building an index.
---
--- @param candidates url-open.scanner.Candidate[] position-sorted
--- @param first integer first index of the cluster
--- @param last integer last index of the cluster
--- @param links url-open.Link[]
--- @param link_count integer
--- @param bufnr integer
--- @return integer link_count
local function settle_cluster(candidates, first, last, links, link_count, bufnr)
    for _ = first, last do
        local best
        for i = first, last do
            local candidate = candidates[i]
            if not candidate.resolved and (not best or wins_over(candidate, best)) then
                best = candidate
            end
        end
        --- @cast best url-open.scanner.Candidate

        best.resolved = true

        -- Ranges are half-open [col_start, col_end). Candidates are sorted by
        -- start, so anything starting at or after `best.col_end` cannot overlap.
        local blocked = false
        for i = first, last do
            local other = candidates[i]
            if other.col_start >= best.col_end then break end

            if other.accepted and other.col_end > best.col_start then
                blocked = true
                break
            end
        end

        if not blocked then
            local parser = best.parser
            local verify = parser.verify_on_conflict
            if not verify or verify(parser, best.link, bufnr) == true then
                best.accepted = true
            end
        end
    end

    for i = first, last do
        local candidate = candidates[i]
        if candidate.accepted then
            link_count = link_count + 1
            links[link_count] = candidate.link
        end
    end

    return link_count
end

--- Resolve overlaps in position-sorted candidates.
--- A cluster is a chain of overlapping candidates on one row; `cluster_end`
--- tracks its furthest end. Lone candidates skip conflict resolution.
---
--- @param candidates url-open.scanner.Candidate[]
--- @param count integer
--- @param bufnr integer
--- @return url-open.Link[] links
--- @return integer link_count
local function resolve_overlaps(candidates, count, bufnr)
    local links, link_count = {}, 0
    local index = 1

    while index <= count do
        local head = candidates[index]
        local cluster_row, cluster_end = head.row, head.col_end
        local stop = index

        while stop < count do
            local nxt = candidates[stop + 1]
            if nxt.row ~= cluster_row or nxt.col_start >= cluster_end then break end

            if nxt.col_end > cluster_end then cluster_end = nxt.col_end end
            stop = stop + 1
        end

        if stop == index then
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
-- Collection
-- ============================================================================

--- Run every parser over every non-empty line and queue the valid links.
---
--- A parser may override `link.row`. Coordinates are 0-based byte offsets with
--- an exclusive end; links with bad positions, an empty URL, or a row outside
--- the requested lines are dropped.
---
--- @return url-open.scanner.Candidate[] candidates
--- @return integer count
local function collect_candidates(bufnr, first_row, lines, parsers, parser_count)
    local candidates, count = {}, 0

    --- @param link url-open.Link
    --- @param row integer
    --- @param parser url-open.ParserSpec
    --- @param fallback_priority number
    local function queue(link, row, parser, fallback_priority)
        local target_row = link.row or row
        link.row = target_row

        local line = lines[target_row - first_row + 1]
        if not line then return end

        local col_start, col_end = link.col_start, link.col_end
        if #link.target == 0 or col_start < 0 or col_end <= col_start or col_end > #line then return end

        local priority = link.priority
        if type(priority) ~= "number" then priority = fallback_priority end

        count = count + 1
        candidates[count] = {
            link = link,
            parser = parser,
            priority = priority,
            row = target_row,
            col_start = col_start,
            col_end = col_end,
            order = count,
        }
    end

    for p = 1, parser_count do
        local parser = parsers[p]
        local priority = default_priority(parser.priority, bufnr)

        local parse = parser.parse
        local patterns = parser.pattern
        local resolve = parser.resolve
        local dynamic_patterns = type(patterns) == "function"

        for i = 1, #lines do
            local line = lines[i]

            if line ~= "" then
                local row = first_row + i - 1

                if parse then
                    local parsed = parse(parser, line, bufnr, row)
                    if parsed then
                        for k = 1, #parsed do queue(parsed[k], row, parser, priority) end
                    end
                end

                local line_patterns = patterns
                if dynamic_patterns then
                    --- @cast line_patterns function
                    line_patterns = line_patterns(parser, line, bufnr, row)
                end

                if line_patterns then
                    local matches, match_count = find_matches(line, line_patterns)
                    --- @cast matches url-open.PatternMatch[]

                    for k = 1, match_count do
                        local match = matches[k]
                        local link --- @type url-open.Link|nil

                        if resolve then
                            link = resolve(parser, match, line, bufnr, row)
                        else
                            link = { col_start = match.col_start, col_end = match.col_end, target = match.value }
                        end

                        if link then queue(link, row, parser, priority) end
                    end
                end
            end
        end
    end

    return candidates, count
end

--- Collect the links of a row range.
---
--- The result is non-overlapping, sorted by (row, col_start), and every link
--- has `row` set.
---
--- @param bufnr integer
--- @param first_row integer 0-based inclusive
--- @param last_row integer 0-based exclusive
--- @param parsers url-open.ParserSpec[]
--- @param parser_count integer
--- @return url-open.Link[] links
--- @return integer count
function M.collect(bufnr, first_row, last_row, parsers, parser_count)
    if parser_count == 0 or first_row >= last_row then return {}, 0 end

    local lines = api.nvim_buf_get_lines(bufnr, first_row, last_row, false)
    if #lines == 0 then return {}, 0 end

    local candidates, count = collect_candidates(bufnr, first_row, lines, parsers, parser_count)
    if count == 0 then return {}, 0 end

    if count > 1 then tbl_sort(candidates, by_position) end

    return resolve_overlaps(candidates, count, bufnr)
end

-- ============================================================================
-- Picking
-- ============================================================================

--- The link that best matches a byte column.
---
--- `links` are sorted and non-overlapping, so the first link ending after `col`
--- either contains it or is the next one to the right. Unless
--- `exact_cursor_match` is set, a column past every link picks the last one.
---
--- @param links url-open.Link[]
--- @param col integer 0-based byte column
--- @return url-open.Link|nil
function M.pick(links, col)
    local count = #links
    local exact = config.exact_cursor_match

    for i = 1, count do
        local link = links[i]
        if col < link.col_end then
            if link.col_start <= col or not exact then return link end
            return nil
        end
    end

    if count > 0 and not exact then return links[count] end
    return nil
end

-- ============================================================================
-- Cursor row cache
-- ============================================================================

--- One parsed row. It is valid only while `tick` equals the buffer's changedtick.
local row_cache = { bufnr = nil, row = nil, tick = nil, links = nil }

--- Links of one row, parsed at most once per change.
--- @param bufnr integer
--- @param row integer 0-based
--- @param force? boolean skip the cache
--- @return url-open.Link[]
function M.row_links(bufnr, row, force)
    local tick = api.nvim_buf_get_changedtick(bufnr)

    if not force and row_cache.bufnr == bufnr and row_cache.row == row and row_cache.tick == tick then
        return row_cache.links
    end

    local parsers, parser_count = M.enabled_parsers(bufnr)
    local links = M.collect(bufnr, row, row + 1, parsers, parser_count)

    row_cache.bufnr, row_cache.row, row_cache.tick, row_cache.links = bufnr, row, tick, links
    return links
end

--- The link `gx` would open at a position.
--- @param bufnr integer
--- @param row integer 0-based
--- @param col integer 0-based byte column
--- @return url-open.Link|nil
function M.link_at(bufnr, row, col)
    return M.pick(M.row_links(bufnr, row), col)
end

--- Text edit (same arguments as `on_lines`). An edit that touches or moves the
--- cached row invalidates it; any other edit only advances its tick.
--- @param bufnr integer
--- @param tick integer
--- @param first_row integer
--- @param last_row integer old exclusive end
--- @param new_last_row integer
function M.on_edit(bufnr, tick, first_row, last_row, new_last_row)
    if row_cache.bufnr ~= bufnr or not row_cache.row then return end

    if first_row <= row_cache.row and (row_cache.row < last_row or last_row ~= new_last_row) then
        row_cache.tick = nil
    elseif row_cache.tick then
        row_cache.tick = tick
    end
end

--- `changedtick` advanced without a text change.
--- @param bufnr integer
--- @param tick integer
function M.on_tick(bufnr, tick)
    if row_cache.bufnr == bufnr and row_cache.tick then row_cache.tick = tick end
end

--- Drop the cache (reload, buffer gone). Omit `bufnr` to always drop it.
--- @param bufnr? integer
function M.invalidate(bufnr)
    if not bufnr or row_cache.bufnr == bufnr then row_cache.tick = nil end
end

return M
