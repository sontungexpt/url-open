local type, pairs, ipairs, tonumber = type, pairs, ipairs, tonumber
local getmetatable, setmetatable = getmetatable, setmetatable
local str_find, str_sub = string.find, string.sub
local huge, max, min = math.huge, math.max, math.min
local sort = table.sort

local vim = vim
local api, fn, defer_fn = vim.api, vim.fn, vim.defer_fn

local M = {}

-- ============================================================================
-- Dependencies
-- ============================================================================

--- Lazy load the renderer on first use.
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
--- @field decorations url-open.Decoration[]|nil row decorations sorted by `col_start`
--- @field hit url-open.Decoration|nil decoration currently highlighted

--- @class url-open.core.State
--- @field enabled boolean whether automatic highlighting is active
--- @field attached table<integer, table> buffer to token used to reject stale attach callbacks
--- @field dirty table<integer, url-open.core.DirtyInterval[]> buffer to pending dirty rows
--- @field cursor url-open.core.Cursor parsed cursor row and its highlight
local state = {
	enabled = false,
	attached = {},
	dirty = {},
	cursor = {},
}

-- ============================================================================
-- Lazy sources
-- ============================================================================

--- Resolve implementation fields of a lazy source on first access.
---
--- @param parser url-open.Parser
--- @param key any
--- @return any
local function lazy_parser_index(parser, key)
	local path = parser.path
	if not path then return nil end

	-- No pcall: an invalid source path must be visible to the user.
	local module = require(path)

	-- This callback only runs through the attached metatable.
	local mt = getmetatable(parser)
	if type(mt) ~= "table" then return nil end

	mt.__index = module
	mt.__metatable = path

	return module[key]
end

--- Attach a lazy metatable to a configured source.
---
--- @param parser url-open.Parser
--- @return url-open.Parser
local function lazy_parser(parser)
	if parser.path and not getmetatable(parser) then
		return setmetatable(parser, { __index = lazy_parser_index })
	end

	return parser
end

--- Whether parser `a` should be processed before parser `b`.
---
--- Numbers sort ascending. A function priority is a comparator receiving both
--- parsers and the current buffer, and returns true when `a` comes first.
---
--- @param a url-open.Parser
--- @param b url-open.Parser
--- @param bufnr integer
--- @return boolean
local function priority_before(a, b, bufnr)
	local a_priority, b_priority = a.priority, b.priority
	if type(a_priority) == "function" then return a_priority(a, b, bufnr) == true end
	if type(b_priority) == "function" then return not b_priority(b, a, bufnr) end

	return (a_priority or 999) < (b_priority or 999)
end

--- Get enabled parsers sorted by ascending priority.
---
--- @param bufnr integer
--- @return url-open.Parser[] parsers
--- @return integer count
local function sorted_enabled_parsers(bufnr)
	local result = {}
	local count = 0

	for _, parser in pairs(config.parsers) do
		if type(parser) == "table" then
			local enabled = parser.enabled

			if enabled == nil or enabled == true or (type(enabled) == "function" and enabled(bufnr)) then
				local position = count + 1

				-- Equal priorities keep configuration order.
				while position > 1 and priority_before(parser, result[position - 1], bufnr) do
					result[position] = result[position - 1]
					position = position - 1
				end

				result[position] = lazy_parser(parser)
				count = count + 1
			end
		end
	end

	return result, count
end

-- ============================================================================
-- Matching
-- ============================================================================

--- Find every non-empty match of the given Lua patterns in a line.
---
--- Matches stay intentionally simple: without `resolve`, the whole match is
--- the URL; with one, the resolver owns the returned decoration.
---
--- @param str string
--- @param patterns url-open.Patterns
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
			local init = 1

			while init <= str_len + 1 do
				local start_pos, end_pos = str_find(str, pattern, init)
				if not start_pos then break end
				--- @cast end_pos integer

				if end_pos >= start_pos then
					count = count + 1
					matches = matches or {}
					matches[count] = {
						col_start = start_pos - 1,
						col_end = end_pos,
						value = str_sub(str, start_pos, end_pos),
						pattern = pattern,
					}
					init = end_pos + 1
				else
					init = start_pos + 1
				end
			end
		end
	end

	return matches, count
end

--- Collect normalized URL candidates from a half-open row range.
---
--- @param bufnr integer
--- @param first_row integer
--- @param last_row integer
--- @param parsers url-open.Parser[]
--- @param parser_count integer
--- @param default_hl_group? string
--- @return url-open.Decoration[] decorations
--- @return integer count
local function collect_decorations(bufnr, first_row, last_row, parsers, parser_count, default_hl_group)
	local lines = api.nvim_buf_get_lines(bufnr, first_row, last_row, false)

	local decorations = {}
	local count = 0
	-- Index of the first decoration accepted on the current row.
	local row_start = 1

	--- Normalize and accept one typed decoration.
	---
	--- Wrong parser types are allowed to error; only invalid values are skipped.
	--- Parser highlight groups are kept as-is; the default group fills missing ones.
	--- Overlaps with decorations already accepted on this row are rejected, so
	--- earlier parsers (higher priority) win.
	---
	--- @param decor url-open.DecorationInput
	--- @param row integer 0-based buffer row
	--- @param line_len integer byte length of the row
	local function accept_decoration(decor, row, line_len)
		local first, last = decor.col_start, decor.col_end
		if #decor.url == 0 or first < 0 or last > line_len or last <= first then return end

		for index = row_start, count do
			local other = decorations[index]
			if first < other.col_end and last > other.col_start then return end
		end

		--- @cast decor url-open.Decoration
		decor.row = row
		if decor.hl_group == nil then decor.hl_group = default_hl_group end

		count = count + 1
		decorations[count] = decor
	end

	for line_index = 1, #lines do
		local line = lines[line_index]
		if line ~= "" then
			local row = first_row + line_index - 1
			local line_len = #line
			row_start = count + 1

			for parser_index = 1, parser_count do
				local parser = parsers[parser_index]
				local parse = parser.parse

				if parse then
					-- `parse` handlers own their ranges and always return an array.
					local parsed = parse(parser, line, bufnr, row)

					if type(parsed) == "table" then
						--- @cast parsed url-open.DecorationInput[]
						for index = 1, #parsed do
							accept_decoration(parsed[index], row, line_len)
						end
					end
				else
					local patterns = parser.pattern

					if type(patterns) == "function" then
						patterns = patterns(parser, line, bufnr, row)
					end

					local matches, match_count
					if patterns then matches, match_count = find_pattern_matches(line, patterns) end

					local resolve = parser.resolve

					if matches then
						--- @cast match_count integer
						for index = 1, match_count do
							local match = matches[index]
							--- @type url-open.DecorationInput|nil
							local decor

							if resolve then
								decor = resolve(parser, match, bufnr, row)
							else
								decor = {
									col_start = match.col_start,
									col_end = match.col_end,
									url = match.value,
								}
							end

							-- Resolver `nil` rejects the match.
							if decor then accept_decoration(decor, row, line_len) end
						end
					end
				end
			end
		end
	end

	return decorations, count
end

-- ============================================================================
-- Cursor row cache and decoration
-- ============================================================================

--- Sort decorations by their first column.
---
--- @param a url-open.Decoration
--- @param b url-open.Decoration
--- @return boolean
local function compare_decorations_by_col(a, b)
	return a.col_start < b.col_start
end

--- Choose the decoration that best matches a byte column.
---
--- Decorations are sorted by `col_start`; they never overlap, so `col_end` is
--- ascending too. The first decoration ending after `col` either contains it
--- or is the first one to its right. Unless `open_only_on_url` is set, a column
--- past every URL falls back to the last one on the row. Highlighting and
--- opening both use this, so the highlight always shows what will be opened.
---
--- @param decorations url-open.Decoration[]
--- @param col integer 0-based byte column
--- @return url-open.Decoration|nil
local function pick_decoration(decorations, col)
	local count = #decorations
	local only_on_url = config.open_only_on_url

	if count > 1 then sort(decorations, compare_decorations_by_col) end

	for index = 1, count do
		local decoration = decorations[index]

		if col < decoration.col_end then
			if decoration.col_start <= col or not only_on_url then return decoration end
			return nil
		end
	end

	if count > 0 and not only_on_url then return decorations[count] end
	return nil
end

--- Return the parsed decorations of a row while the buffer is unchanged.
---
--- `changedtick` grows on every buffer change, so no explicit invalidation is
--- needed for edits.
---
--- @param bufnr integer
--- @param row integer 0-based
--- @return url-open.Decoration[]|nil
--- @return integer count
local function find_cached_row_decorations(bufnr, row)
	local c = state.cursor
	if c.decorations
		and c.bufnr == bufnr
		and c.row == row
		and c.tick == api.nvim_buf_get_changedtick(bufnr)
	then
		return c.decorations, #c.decorations
	end
	return nil, 0
end

--- Remove only the drawn highlight; the parsed row stays cached.
local function clear_cursor_hit()
	local c = state.cursor
	if not c.hit then return end

	if api.nvim_buf_is_valid(c.bufnr) then Renderer.clear(c.bufnr, CURSOR_NAMESPACE) end
	c.hit = nil
end

--- Remove the highlight and forget the cached row.
---
--- With `bufnr`, nothing happens unless the cursor state belongs to it.
---
--- @param bufnr? integer
local function reset_cursor(bufnr)
	local c = state.cursor
	if bufnr and c.bufnr ~= bufnr then return end

	clear_cursor_hit()
	c.win, c.bufnr, c.row, c.tick, c.decorations = nil, nil, nil, nil, nil
end

--- Refresh only the URL the cursor would open.
---
--- @param force? boolean
local function refresh_cursor_decoration(force)
	if not state.enabled then return end

	local active = config.highlight.active
	if active.enabled == false then
		reset_cursor()
		return
	end

	local win = api.nvim_get_current_win()
	local bufnr = api.nvim_win_get_buf(win)

	if not api.nvim_buf_is_loaded(bufnr) or is_excluded(bufnr) then
		reset_cursor()
		return
	end

	local pos = api.nvim_win_get_cursor(win)
	local row, col = pos[1] - 1, pos[2]

	local c = state.cursor
	if c.bufnr ~= bufnr or c.row ~= row then reset_cursor() end

	-- Cursor still inside the highlighted URL: it always wins, nothing changes.
	local hit = c.hit
	if not force and hit and c.win == win and hit.col_start <= col and col < hit.col_end then
		return
	end

	-- Moving along the same unchanged row reuses the parsed decorations.
	local decorations = not force and find_cached_row_decorations(bufnr, row) or nil
	if not decorations then
		local parsers, parser_count = sorted_enabled_parsers(bufnr)
		decorations = collect_decorations(bufnr, row, row + 1, parsers, parser_count, active.hl_group)

		c.bufnr = bufnr
		c.row = row
		c.tick = api.nvim_buf_get_changedtick(bufnr)
		c.decorations = decorations
	end

	local decoration = pick_decoration(decorations, col)
	if not decoration then
		clear_cursor_hit()
		return
	end

	-- Same target as before (the cache keeps object identity): no redraw.
	if not force and decoration == c.hit and c.win == win then return end

	c.win = win
	c.hit = decoration

	-- `render` does not clear older marks of the namespace.
	Renderer.clear(bufnr, CURSOR_NAMESPACE)
	Renderer.render(bufnr, CURSOR_NAMESPACE, decoration)
end

-- ============================================================================
-- Rendering
-- ============================================================================

--- Render decorations in a visible, half-open row range.
---
--- @param bufnr integer
--- @param first_row integer
--- @param last_row integer
--- @param parsers url-open.Parser[]
--- @param parser_count integer
local function render_decorations_in_range(bufnr, first_row, last_row, parsers, parser_count)
	Renderer.clear(bufnr, BASE_NAMESPACE, first_row, last_row)

	local base_config = config.highlight.url
	if base_config.enabled == false or parser_count == 0 then return end

	local decorations, count = collect_decorations(bufnr, first_row, last_row, parsers, parser_count, base_config.hl_group)
	if count > 0 then Renderer.render_many(bufnr, BASE_NAMESPACE, decorations) end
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

--- Clear all state and decorations owned by a buffer.
---
--- @param bufnr integer
local function clear_buffer_state(bufnr)
	state.dirty[bufnr] = nil
	Renderer.clear(bufnr, BASE_NAMESPACE)
	reset_cursor(bufnr)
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

	if is_excluded(bufnr) then
		clear_buffer_state(bufnr)
		return
	end

	local line_count = api.nvim_buf_line_count(bufnr)
	local ranges = {}
	local range_count = 0

	-- A buffer can appear in multiple windows in the current tab.
	for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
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
			sort(ranges, function(a, b) return a[1] < b[1] end)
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
				render_decorations_in_range(bufnr, first, last, parsers, parser_count)
				first, last = range[1], range[2]
			end
		end

		render_decorations_in_range(bufnr, first, last, parsers, parser_count)
	end

	-- An edit may have dropped the highlight; restore it for the current buffer.
	if api.nvim_get_current_buf() == bufnr then refresh_cursor_decoration(true) end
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

			if not state.enabled or is_excluded(buf) then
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
			if c.bufnr == buf and first_row <= c.row then clear_cursor_hit() end
		end,

		on_reload = function(_, buf)
			if state.attached[buf] ~= token or not state.enabled then return end

			if is_excluded(buf) then
				clear_buffer_state(buf)
				return
			end

			mark_dirty_rows(buf, 0, huge)
			reset_cursor(buf)
		end,

		on_detach = function(_, buf)
			if state.attached[buf] == token then
				state.attached[buf] = nil
				state.dirty[buf] = nil
				reset_cursor(buf)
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

	if is_excluded(bufnr) then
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

--- Full render for every window in the active tab.
local function schedule_tabpage_windows()
	if not state.enabled then return end

	for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
		schedule_window_render(win)
	end
end

-- ============================================================================
-- Public API
-- ============================================================================

--- Enable automatic URL highlighting.
function M.enable_highlighting()
	if state.enabled then return end
	state.enabled = true

	local group = api.nvim_create_augroup(AUGROUP_NAME, { clear = true })

	api.nvim_create_autocmd({
		"BufWinEnter",
		"WinEnter",
		"BufEnter",
		"WinScrolled",
		"TabEnter",
		"CursorMoved",
		"CursorMovedI",
		"BufLeave",
		"WinLeave",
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
				refresh_cursor_decoration(true)
			elseif event == "CursorMoved" or event == "CursorMovedI" then
				refresh_cursor_decoration()
			elseif event == "BufLeave" or event == "WinLeave" then
				reset_cursor()
			elseif event == "WinEnter" or event == "BufEnter" then
				refresh_cursor_decoration(true)
			else
				schedule_window_render(api.nvim_get_current_win())
				refresh_cursor_decoration(true)
			end
		end,
	})

	schedule_tabpage_windows()
	refresh_cursor_decoration()
end

--- Disable automatic URL highlighting and clear every decoration.
function M.disable_highlighting()
	if not state.enabled then return end
	state.enabled = false

	-- Stale debounce callbacks fail the identity check after this replacement.
	state.dirty = {}
	reset_cursor()

	pcall(api.nvim_del_augroup_by_name, AUGROUP_NAME)

	for _, bufnr in ipairs(api.nvim_list_bufs()) do
		if api.nvim_buf_is_valid(bufnr) then
			Renderer.clear(bufnr, BASE_NAMESPACE)
			Renderer.clear(bufnr, CURSOR_NAMESPACE)
		end
	end
end

--- Open the URL chosen by the cursor position.
function M.open_url_under_cursor()
	local win = api.nvim_get_current_win()
	local bufnr = api.nvim_win_get_buf(win)
	local cursor = api.nvim_win_get_cursor(win)
	local row, col = cursor[1] - 1, cursor[2]
	local url

	if api.nvim_buf_is_loaded(bufnr) and not is_excluded(bufnr) then
		local decorations, count = find_cached_row_decorations(bufnr, row)
		if not decorations then
			local parsers, parser_count = sorted_enabled_parsers(bufnr)
			decorations, count = collect_decorations(bufnr, row, row + 1, parsers, parser_count)
		end

		if count > 0 then
			local decoration = pick_decoration(decorations, col)
			url = decoration and decoration.url
		end
	end

	if not url then
		require("url-open.logger").warn("No URL found")
		return
	end

	local logger = require("url-open.logger")

	-- `vim.ui.open` is the only opener; a failure is logged, never retried.
	local process, error_message = vim.ui.open(url)
	if not process or error_message then
		logger.error("Failed to open " .. url .. (error_message and (": " .. error_message) or ""))
		return
	end

	logger.info("Opening " .. url)
end

return M
