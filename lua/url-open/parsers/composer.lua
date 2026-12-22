--- Composer parser: finds PHP package names in `composer.json`.
---
--- Supported formats (examples):
---   "require": {
---     "php": ">=8.1",
---     "laravel/framework": "^11.0"
---   },
---   "require-dev": {
---     "phpunit/phpunit": "^11.0"
---   }
---
--- Behavior:
---   - Scans only root `require` / `require-dev` object sections.
---   - Accepts Composer package names in `vendor/package` form (Packagist packages).
---   - Skips platform requirements (e.g. `php`, `ext-json`) without vendor/package form.
---   - Uses per-buffer cached dependency ranges (by changedtick).
---
--- API:
---   parse(parser, line, bufnr, row) -> url-open.Link[]|nil
---
--- @module 'url-open.parsers.composer'

local api = vim.api

local str_byte, str_find, str_sub = string.byte, string.find, string.sub

local shared = require("url-open.parsers.shared")
local buffer_scan = shared.create_buffer_scan()
local is_ascii_lower_alnum = shared.is_ascii_lower_alnum
local is_ascii_space = shared.is_ascii_space
local row_in_ranges = shared.row_in_ranges
local skip_space = shared.skip_space
local BYTE = shared.BYTE

local PACKAGIST_URL = "https://packagist.org/packages/"

-- Captures: 1 = 1-based name start, 2 = vendor/package name
local ENTRY_PATTERN = '^[ \t]*"()([a-z0-9][a-z0-9._%-]*/[a-z0-9][a-z0-9._%-]*)"[ \t]*:'

--- Validate one package-name component.
--- Vendor: single `.` `_` `-` separators. Package: also allows `--`.
---@param value string Full package name
---@param first integer 1-based component start
---@param last integer 1-based component end
---@param allow_double_hyphen boolean Whether `--` is allowed
---@return boolean ok True when component is valid
local function is_valid_component(value, first, last, allow_double_hyphen)
	if not is_ascii_lower_alnum(str_byte(value, first)) or not is_ascii_lower_alnum(str_byte(value, last)) then
		return false
	end

	local i = first
	while i <= last do
		local b = str_byte(value, i)
		if is_ascii_lower_alnum(b) then
			i = i + 1
		elseif b == BYTE.DOT or b == BYTE.UNDERSCORE or b == BYTE.HYPHEN then
			if allow_double_hyphen and b == BYTE.HYPHEN and str_byte(value, i + 1) == BYTE.HYPHEN then
				i = i + 2
			else
				i = i + 1
			end
			-- separator must be followed by alnum
			if not is_ascii_lower_alnum(str_byte(value, i)) then return false end
		else
			return false
		end
	end

	return true
end

--- Validate a complete Composer package name (`vendor/package`).
---@param name string Package name
---@return boolean ok True when package name is valid
local function is_valid_package(name)
	local slash = str_find(name, "/", 1, true)
	if not slash or str_find(name, "/", slash + 1, true) then return false end
	return is_valid_component(name, 1, slash - 1, false)
		and is_valid_component(name, slash + 1, #name, true)
end

---@param line string Source line
---@param open integer Opening quote position
---@param close integer Closing quote position
---@return boolean is_dep_key True for root `"require"` / `"require-dev"`
local function is_dependency_key(line, open, close)
	local len = close - open - 1
	if len == 7 then return str_sub(line, open + 1, close - 1) == "require" end
	if len == 11 then return str_sub(line, open + 1, close - 1) == "require-dev" end
	return false
end

---@class url-open.parser.Composer.ScanState
---@field depth integer Current JSON container nesting depth
---@field pending boolean Waiting to see the value of a root dependency key
---@field section_depth integer|nil Active dependency object depth

--- Scan one JSON line and update state.
---@param line string Source line
---@param state url-open.parser.Composer.ScanState Mutable scan state
---@return nil
local function scan_json_line(line, state)
	local i, len = 1, #line

	while i <= len do
		local b = str_byte(line, i)

		if state.pending then
			if is_ascii_space(b) or b == BYTE.COLON then
				i = i + 1
			elseif b == BYTE.OPEN_BRACE and state.depth == 1 then
				state.depth = state.depth + 1
				state.section_depth = state.depth
				state.pending = false
				i = i + 1
			else
				-- Value is not an object; reprocess this byte normally.
				state.pending = false
			end

		elseif b == BYTE.DOUBLE_QUOTE then
			local close = shared.find_quote_end(line, i, BYTE.BACKSLASH)
			if not close then return end -- invalid/multiline JSON string

			if state.depth == 1 then
				local after = skip_space(line, close + 1)
				if str_byte(line, after) == BYTE.COLON then
					state.pending = is_dependency_key(line, i, close)
				end
			end
			i = close + 1

		elseif b == BYTE.OPEN_BRACE or b == BYTE.OPEN_SQUARE then
			state.depth = state.depth + 1
			i = i + 1

		elseif b == BYTE.CLOSE_BRACE then
			if state.section_depth == state.depth then state.section_depth = nil end
			state.depth = state.depth - 1
			i = i + 1

		elseif b == BYTE.CLOSE_SQUARE then
			state.depth = state.depth - 1
			i = i + 1

		else
			i = i + 1
		end
	end
end

--- Build flat half-open ranges for rows inside root require/require-dev objects.
---@param bufnr integer Buffer handle
---@return integer[] ranges Flat {start,end,...} 0-based ranges (end exclusive)
local function build_dependency_ranges(bufnr)
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local ranges = {}
	---@type url-open.parser.Composer.ScanState
	local state = { depth = 0, pending = false }
	local range_start

	for row = 0, #lines - 1 do
		local eligible = state.section_depth ~= nil and state.depth == state.section_depth
		if eligible then
			range_start = range_start or row
		elseif range_start ~= nil then
			ranges[#ranges + 1] = range_start
			ranges[#ranges + 1] = row
			range_start = nil
		end

		scan_json_line(lines[row + 1], state)
	end

	if range_start ~= nil then
		ranges[#ranges + 1] = range_start
		ranges[#ranges + 1] = #lines
	end
	return ranges
end

---@type url-open.Parser
return {
	--- Parse one composer.json line and return a Packagist link when matched.
	---@param _ url-open.ParserSpec
	---@param line string Source line
	---@param bufnr integer Buffer handle
	---@param row integer 0-based row index
	---@return url-open.Link[]|nil links
	parse = function(_, line, bufnr, row)
		local _, _, col, name = str_find(line, ENTRY_PATTERN)
		if not col or not name or not is_valid_package(name) then return nil end

		if not row_in_ranges(buffer_scan(bufnr, build_dependency_ranges), row) then return nil end

		local start = col - 1
		return { { col_start = start, col_end = start + #name, target = PACKAGIST_URL .. name, kind = "url" } }
	end,
}
