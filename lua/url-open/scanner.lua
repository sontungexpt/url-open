local type, pairs, select = type, pairs, select
local getmetatable, setmetatable = getmetatable, setmetatable
local str_find, str_lower, str_sub, str_byte = string.find, string.lower, string.sub, string.byte
local tbl_pack, tbl_sort, tbl_move = table.pack or vim.F.pack_len, table.sort, table.move

local api = vim.api
local math_huge = math.huge

local Config = require("url-open.config")
local config = Config.current

---@class (private) url-open.scanner.RowResolvedLink.LINK_SOURCE_KEY
local LINK_SOURCE_KEY = {}

--- Private key: marks a parser whose `cond` lazy-load gate has already passed.
local COND_PASSED = {}

---@class (private) url-open.scanner.RowResolvedLink : url-open.RowResolvedLink
---@field [url-open.scanner.RowResolvedLink.LINK_SOURCE_KEY] any Internal source stored under LINK_SOURCE_KEY.

local M = {}

-- ============================================================================
-- Lazy module specs
-- ============================================================================

--- `__index` of a lazy spec: load its module on first use, then read from it.
--- @param spec url-open.SourceSpec
--- @param key any
local function lazy_index(spec, key)
    local path = spec.path
    if not path then return nil end

    -- No pcall: a broken path should raise, not fail silently.
    local module = require(path)
    local spec_config = rawget(spec, "config")
    local module_config = module.config
    if type(spec_config) == "table" and type(module_config) == "table" then
        module.config = Config.merge(module_config, spec_config)
        --- Let it get merged config from module and skip spec config
        spec.config = nil
    end

    local mt = getmetatable(spec)
    mt.__index = module
    mt.__metatable = path -- lock the metatable once loaded

    return module[key]
end

--- @generic T : url-open.SourceSpec
--- @param spec T
--- @return T
local function lazy(spec)
    if spec.path and not getmetatable(spec) then
        return setmetatable(spec, { __index = lazy_index })
    end
    return spec
end


-- ============================================================================
-- Enabled check
-- ============================================================================

--- Shared enable check for parsers/providers.
---
--- - `true`: enabled
--- - function: `setting(bufnr, bufname)` must return true
--- - string: matched against the buffer name as a Lua pattern
--- - string[]: any pattern matched against the buffer name
---
--- @param setting any
--- @param bufnr integer
--- @param bufname string
--- @return boolean
local function is_enabled(setting, bufnr, bufname)
    if setting == true then return true end

    local kind = type(setting)
    if kind == "table" then
        for i = 1, #setting do
            if str_find(bufname, setting[i]) ~= nil then return true end
        end
    elseif kind == "string" then
        return str_find(bufname, setting) ~= nil
    elseif kind == "function" then
        return setting(bufnr, bufname) == true
    end

    return false
end

-- ============================================================================
-- Parsers
-- ============================================================================

--- Parsers enabled for a buffer. Order only breaks ties between equal links.
--- @param bufnr integer
--- @return url-open.ParserSpec[]
--- @return integer count
function M.enabled_parsers(bufnr)
    local parsers, count = {}, 0
    local parser_specs = config.parsers
    if type(parser_specs) ~= "table" then return parsers, 0 end

    local bufname = api.nvim_buf_get_name(bufnr)

    for name, parser in pairs(parser_specs) do
        if type(parser) == "table" and is_enabled(parser.enabled, bufnr, bufname) then
            ---@cast parser url-open.ParserSpec
            parser.name = parser.name or name
            parser = lazy(parser)
            count = count + 1
            parsers[count] = parser
        end
    end

    return parsers, count
end

-- ============================================================================
-- Providers
-- ============================================================================

--- @type table<url-open.ProviderSpec, boolean>
local attached_providers = {}

--- @param provider url-open.ProviderSpec
local function attach_provider(provider)
    if attached_providers[provider] then return end

    local attach = provider.attach
    if type(attach) == "function" then
        attach(provider)
    end

    attached_providers[provider] = true
end

--- @param provider url-open.ProviderSpec
local function detach_provider(provider)
    if not attached_providers[provider] then return end

    local detach = provider.detach
    if type(detach) == "function" then
        detach(provider)
    end

    attached_providers[provider] = nil
end


--- Detach all attached providers.
function M.detach_providers()
    for provider in pairs(attached_providers) do
        detach_provider(provider)
    end
end

--- Resolve enabled providers for a buffer and sync attach/detach lifecycle.
--- @param bufnr integer
--- @return url-open.ProviderSpec[]
--- @return integer count
function M.enabled_providers(bufnr)
    local result, count = {}, 0
    local providers = config.providers

    if type(providers) ~= "table" then
        for provider in pairs(attached_providers) do
            detach_provider(provider)
        end
        return result, 0
    end

    local bufname = api.nvim_buf_get_name(bufnr)
    local seen = {}

    for name, provider in pairs(providers) do
        if type(provider) == "table" then
            seen[provider] = true
            provider.name = provider.name or name
            provider = lazy(provider)

            if is_enabled(provider.enabled, bufnr, bufname) then
                attach_provider(provider)
                count = count + 1
                result[count] = provider
            else
                detach_provider(provider)
            end
        end
    end

    for provider in pairs(attached_providers) do
        if not seen[provider] then
            detach_provider(provider)
        end
    end

    return result, count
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

--- Normalize a link in place for overlap resolution.
--- @param link url-open.Link
--- @param source url-open.Source
--- @param row integer
--- @return url-open.scanner.RowResolvedLink
local function normalize_link(link, source, row)
    link.row = link.row or row
    link.hl_group = link.hl_group or source.hl_group
    link[LINK_SOURCE_KEY] = source

    ---@cast link url-open.scanner.RowResolvedLink
    return link
end

--- Resolve link priority lazily (only when conflict resolution needs it).
--- @param bufnr integer
--- @param link url-open.scanner.RowResolvedLink
--- @return number
local function link_priority(bufnr, link)
    local p = link.priority
    if p ~= nil then return p end

    local source = link[LINK_SOURCE_KEY]
    local sp = source and source.priority
    if type(sp) == "function" then
        p = sp(source, bufnr, link)
    else
        p = sp
    end

    if p == nil then p = math_huge end
    link.priority = p
    return p
end

--- Sort by position; longer span first when starts match.
--- @param a url-open.RowResolvedLink
--- @param b url-open.RowResolvedLink
--- @return boolean
local function by_position(a, b)
    if a.row ~= b.row then return a.row < b.row end
    if a.col_start ~= b.col_start then return a.col_start < b.col_start end
    return (a.col_end - a.col_start) > (b.col_end - b.col_start)
end

--- Stronger conflicting link first.
--- @param bufnr integer
--- @param a url-open.RowResolvedLink
--- @param b url-open.RowResolvedLink
--- @return boolean
local function wins_over(bufnr, a, b)
    local pa, pb = link_priority(bufnr, a), link_priority(bufnr, b)
    if pa ~= pb then return pa < pb end

    local la, lb = a.col_end - a.col_start, b.col_end - b.col_start
    if la ~= lb then return la > lb end

    return a.col_start < b.col_start
end

-- ============================================================================
-- Collection
-- ============================================================================

--- Collect parser links for a row range.
---
--- `links`/`count` can be passed to append into an existing buffer.
---
--- @param bufnr integer
--- @param first_row integer
--- @param lines string[]
--- @param parsers url-open.ParserSpec[]
--- @param links? url-open.RowResolvedLink[]
--- @param count? integer
--- @return url-open.RowResolvedLink[]
--- @return integer
function M.collect_parser_links(bufnr, first_row, lines, parsers, links, count)
    links = links or {}
    count = count or #links

    local line_count = #lines
    if not parsers or line_count == 0 then return links, count end

    -- Lowercase lines on demand (only when a parser uses `cond.lowered`).
    local lowered_lines = setmetatable({}, {
        __index = function(t, i)
            local lowered = str_lower(lines[i])
            t[i] = lowered
            return lowered
        end,
    })

    for p = 1, #parsers do
        local parser = parsers[p]

        -- rawget: cond must be in setup spec (do not lazy-load module for it).
        local cond = rawget(parser, "cond")
        local cond_passed = cond == nil or parser[COND_PASSED] == true

        local cond_type, cond_count, cond_lowered, cond_plain = nil, 0, false, true
        if not cond_passed then
            cond_type = type(cond)
            if cond_type == "table" then
                cond_count, cond_lowered, cond_plain = #cond, cond.lowered == true, cond.plain ~= false
            end
        end

        local parse, resolve, pattern, pattern_callable
        if cond_passed then
            parse = parser.parse
            resolve = parser.resolve
            pattern = parser.pattern
            pattern_callable = type(pattern) == "function"
        end

        for i = 1, line_count do
            local line = lines[i]
            if line ~= "" then
                local row = first_row + i - 1

                local should_run = cond_passed
                if not should_run then
                    if cond_count > 0 then
                        local subject = cond_lowered and lowered_lines[i] or line
                        for j = 1, cond_count do
                            if str_find(subject, cond[j], 1, cond_plain) then
                                should_run = true
                                break
                            end
                        end
                    elseif cond_type == "function" then
                        should_run = cond(parser, line, bufnr, row) == true
                    elseif cond_type == "string" then
                        should_run = str_find(line, cond, 1, cond_plain) ~= nil
                    end

                    if should_run then
                        parser[COND_PASSED] = true
                        cond_passed = true
                        parse = parser.parse
                        resolve = parser.resolve
                        pattern = parser.pattern
                        pattern_callable = type(pattern) == "function"
                    end
                end

                if should_run then
                    if parse then
                        local parsed = parse(parser, line, bufnr, row)
                        if parsed then
                            for k = 1, #parsed do
                                local link = parsed[k]
                                if link then
                                    local target_row = link.row or row
                                    local target_line = lines[target_row - first_row + 1]
                                    if target_line and link.target ~= "" and link.col_end > link.col_start and link.col_end <= #target_line then
                                        count = count + 1
                                        links[count] = normalize_link(link, parser, target_row)
                                    end
                                end
                            end
                        end
                    end

                    local line_pattern, is_final = pattern, false
                    if pattern_callable then
                        --- @cast pattern function
                        line_pattern, is_final = pattern(parser, line, bufnr, row)
                        if is_final then
                            pattern = line_pattern
                            pattern_callable = false
                        end
                    end

                    if line_pattern then
                        --- @cast line_pattern url-open.Parser.Pattern
                        local matches, match_count = find_matches(line, line_pattern)
                        --- @cast matches url-open.PatternMatch[]
                        for k = 1, match_count do
                            local match = matches[k]
                            local link
                            if resolve then
                                link = resolve(parser, match, line, bufnr, row)
                            else
                                link = { col_start = match.col_start, col_end = match.col_end, target = match.value }
                            end

                            if link then
                                local target_row = link.row or row
                                local target_line = lines[target_row - first_row + 1]
                                if target_line and link.target ~= "" and link.col_end > link.col_start and link.col_end <= #target_line then
                                    count = count + 1
                                    links[count] = normalize_link(link, parser, target_row)
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    return links, count
end

--- Collect provider links for a row range.
--- Providers are cache/event-driven: `provide()` must read cached data only.
---
--- @param bufnr integer
--- @param first_row integer
--- @param last_row integer
--- @param providers? url-open.ProviderSpec[]
--- @param links? url-open.RowResolvedLink[]
--- @param count? integer
--- @return url-open.RowResolvedLink[]
--- @return integer
function M.collect_provider_links(bufnr, first_row, last_row, providers, links, count)
    links = links or {}
    count = count or #links
    if not providers then return links, count end

    for i = 1, #providers do
        local provider = providers[i]
        local provide = provider.provide
        if provide then
            local provided = provide(provider, bufnr, first_row, last_row)
            if provided then
                for j = 1, #provided do
                    local link = provided[j]
                    local target_row = link.row or first_row
                    if target_row >= first_row and target_row < last_row
                        and link.target ~= ""
                        and link.col_end > link.col_start
                    then
                        count = count + 1
                        links[count] = normalize_link(link, provider, target_row)
                    end
                end
            end
        end
    end

    return links, count
end

--- Resolve overlaps across link lists.
---
--- Non-conflicting links are accepted without priority/verify calls.
--- Conflicting links are resolved lazily: lower priority wins, then longer
--- span, then leftmost start. A blocked link is dropped without calling its
--- source. An unblocked link is accepted unless `verify_on_conflict` returns a
--- non-true value.
---
--- @param bufnr integer
--- @param ... url-open.RowResolvedLink[]|nil
--- @return url-open.RowResolvedLink[] links
--- @return integer count
function M.resolve_overlaps(bufnr, ...)
    local items = {}
    local total = 0
    local clean = true
    local prev_row, prev_end = -1, 0

    for list_index = 1, select("#", ...) do
        local list = select(list_index, ...)
        if list then
            for i = 1, #list do
                local link = list[i]
                local col_start, col_end = link.col_start, link.col_end
                if col_end > col_start then
                    total = total + 1
                    items[total] = link

                    if clean then
                        local row = link.row
                        if row < prev_row or (row == prev_row and col_start < prev_end) then
                            clean = false
                        else
                            prev_row, prev_end = row, col_end
                        end
                    end
                end
            end
        end
    end

    if clean or total < 2 then return items, total end
    tbl_sort(items, by_position)

    local links, count = {}, 0
    local i = 1
    while i <= total do
        local head = items[i]
        local row, cluster_end = head.row, head.col_end
        local stop = i

        while stop < total do
            local next_link = items[stop + 1]
            if next_link.row ~= row or next_link.col_start >= cluster_end then break end
            if next_link.col_end > cluster_end then cluster_end = next_link.col_end end
            stop = stop + 1
        end

        if stop == i then
            count = count + 1
            links[count] = head
        else
            local accepted, accepted_count = {}, 0
            for _ = i, stop do
                local best, best_i
                for k = i, stop do
                    local candidate = items[k]
                    if candidate and (not best or wins_over(bufnr, candidate, best)) then
                        best, best_i = candidate, k
                    end
                end
                if not best then break end
                items[best_i] = nil

                local blocked = false
                for k = 1, accepted_count do
                    local kept = accepted[k]
                    if not (best.col_start >= kept.col_end or best.col_end <= kept.col_start) then
                        blocked = true
                        break
                    end
                end

                if not blocked then
                    local source = best[LINK_SOURCE_KEY]
                    local verify = source and source.verify_on_conflict
                    if not verify or verify(source, bufnr, best) == true then
                        accepted_count = accepted_count + 1
                        accepted[accepted_count] = best
                    end
                end
            end

            if accepted_count > 1 then tbl_sort(accepted, by_position) end
            if tbl_move then
                tbl_move(accepted, 1, accepted_count, count + 1, links)
                count = count + accepted_count
            else
                for k = 1, accepted_count do
                    count = count + 1
                    links[count] = accepted[k]
                end
            end
        end

        i = stop + 1
    end

    return links, count
end

--- Collect the links of a row range.
---
--- The result is non-overlapping and every link has `row` set.
---
--- @param bufnr integer
--- @param first_row integer 0-based inclusive
--- @param last_row integer 0-based exclusive
--- @param parsers? url-open.ParserSpec[]
--- @param providers? url-open.ProviderSpec[]
--- @return url-open.RowResolvedLink[] links
--- @return integer count
function M.collect_links(bufnr, first_row, last_row, parsers, providers)
    if first_row >= last_row then return {}, 0 end

    local links = {}
    if parsers and next(parsers) then
        local lines = api.nvim_buf_get_lines(bufnr, first_row, last_row, false)
        if #lines > 0 then
            M.collect_parser_links(bufnr, first_row, lines, parsers, links)
        end
    end

    M.collect_provider_links(bufnr, first_row, last_row, providers, links)
    if not next(links) then return links, 0 end

    return M.resolve_overlaps(bufnr, links)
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
--- @param links url-open.RowResolvedLink[]
--- @param col integer 0-based byte column
--- @param exact? boolean override config.exact_cursor_match
--- @return url-open.RowResolvedLink|nil
function M.pick(links, col, exact)
    local count = #links
    if exact == nil then exact = config.exact_cursor_match end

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
--- @return url-open.RowResolvedLink[]
function M.row_links(bufnr, row, force)
    local tick = api.nvim_buf_get_changedtick(bufnr)

    if not force and row_cache.bufnr == bufnr and row_cache.row == row and row_cache.tick == tick then
        return row_cache.links
    end

    local parsers = M.enabled_parsers(bufnr)
    local providers = M.enabled_providers(bufnr)
    local links = M.collect_links(bufnr, row, row + 1, parsers, providers)

    row_cache.bufnr, row_cache.row, row_cache.tick, row_cache.links = bufnr, row, tick, links
    return links
end

--- The link `gx` would open at a position.
--- @param bufnr integer
--- @param row integer 0-based
--- @param col integer 0-based byte column
--- @param exact? boolean override config.exact_cursor_match
--- @return url-open.RowResolvedLink|nil
function M.link_at(bufnr, row, col, exact)
    return M.pick(M.row_links(bufnr, row), col, exact)
end

--- Drop the cache (reload, buffer gone). Omit `bufnr` to always drop it.
--- @param bufnr? integer
function M.invalidate(bufnr)
    if bufnr and row_cache.bufnr ~= bufnr then return end
    row_cache.bufnr, row_cache.row, row_cache.tick, row_cache.links = nil, nil, nil, nil
end

return M
