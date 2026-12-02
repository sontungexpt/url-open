--- Go module paths in go.mod require directives.
---
--- Recognizes:
---   * Single declarations: `require example.com/module v1.2.3`
---   * Dependency blocks: `require (...)`
---   * Indirect dependencies: `example.com/module v1.2.3 // indirect`
---   * Pseudo-versions and `+incompatible` versions.
---
--- Only dependencies inside `require` directives are recognized.
--- Replace, exclude, retract, and other directives are ignored.
---
--- Dependency-section membership is cached per buffer changedtick.

local api = vim.api

local floor = math.floor
local str_byte, str_find = string.byte, string.find

local buffer_scan = require("url-open.parsers.shared.util").create_buffer_scan()

local GO_URL = "https://pkg.go.dev/"

-- ============================================================================
-- Constants
-- ============================================================================

local SLASH, DOT = 47, 46

local OPEN_PATTERN = "^%s*require%s*%(%s*$"
local CLOSE_PATTERN = "^%s*%)"

-- Go module paths use ASCII letters, digits and these separators.
-- An escaped uppercase letter may also use `!`.
local MODULE_PATH = "[A-Za-z0-9][A-Za-z0-9._!~+/%-]*"

local VERSION = "v[A-Za-z0-9.+%-]+"

-- Captures:
--   1. 1-based byte offset of the module path
--   2. module path
local BLOCK_PATTERN = "^%s*()(" .. MODULE_PATH .. ")%s+" .. VERSION
local LINE_PATTERN = "^%s*require%s+()(" .. MODULE_PATH .. ")%s+" .. VERSION

-- ============================================================================
-- Module path validation
-- ============================================================================

--- Validate a Go module path without allocating component substrings.
---
--- Rejects empty components, "." and ".." components, and components
--- beginning or ending with a dot.
---@param path string
---@return boolean
local function is_valid_module_path(path)
	local len = #path

	if len == 0 then
		return false
	end

	local component_start = 1

	for index = 1, len + 1 do
		local byte = index <= len and str_byte(path, index) or SLASH

		if byte == SLASH then
			local first = str_byte(path, component_start)
			local last = str_byte(path, index - 1)
			local component_len = index - component_start

			if component_len == 0
				or first == DOT
				or last == DOT
			then
				return false
			end

			component_start = index + 1
		end
	end

	return true
end

-- ============================================================================
-- Dependency section scanning
-- ============================================================================

--- Build flat, sorted, half-open ranges for `require (...)` blocks.
---
--- The opening line is excluded. The closing line is included, matching
--- the original row-membership behavior.
---
--- Ranges are stored as:
---   { first_1, last_1, first_2, last_2, ... }
---
--- All rows are zero-based; the ending row is exclusive.
---@param bufnr integer
---@return integer[] ranges
local function build_require_ranges(bufnr)
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local ranges = {}

	local in_block = false
	local first_row

	for index = 1, #lines do
		local line = lines[index]

		if in_block then
			if str_find(line, CLOSE_PATTERN) then
				ranges[#ranges + 1] = first_row
				ranges[#ranges + 1] = index

				in_block = false
			end
		elseif str_find(line, OPEN_PATTERN) then
			-- The next line is the first row belonging to the block.
			first_row = index
			in_block = true
		end
	end

	-- Handle an unterminated block without discarding its remaining entries.
	if in_block then
		ranges[#ranges + 1] = first_row
		ranges[#ranges + 1] = #lines
	end

	return ranges
end

--- Retrieve cached dependency ranges.
---@param bufnr integer
---@return integer[]
local function require_ranges(bufnr)
	return buffer_scan(bufnr, build_require_ranges)
end

--- Check whether a zero-based row belongs to a require block.
---
--- Binary search avoids allocating a boolean entry for every row.
---@param ranges integer[]
---@param row integer
---@return boolean
local function is_require_row(ranges, row)
	local low, high = 1, #ranges / 2

	while low <= high do
		local mid = floor((low + high) / 2)
		local first = ranges[mid * 2 - 1]
		local last = ranges[mid * 2]

		if row < first then
			high = mid - 1
		elseif row >= last then
			low = mid + 1
		else
			return true
		end
	end

	return false
end

-- ============================================================================
-- Dependency matching
-- ============================================================================

--- Extract a module path from a dependency declaration.
---
--- The version must be followed by whitespace or the end of the line,
--- preventing partial matches of malformed version tokens.
---@param line string
---@param pattern string
---@return integer|nil col 1-based byte offset
---@return string|nil path
local function match_dependency(line, pattern)
	local _, finish, col, path = str_find(line, pattern)

	if not col or not path then
		return nil
	end

	local next_byte = str_byte(line, finish + 1)

	if next_byte and next_byte ~= 32
		and (next_byte < 9 or next_byte > 13)
	then
		return nil
	end

	if not is_valid_module_path(path) then
		return nil
	end

	return col, path
end

---@param col integer 1-based byte offset
---@param path string
---@return url-open.Link[]
local function make_link(col, path)
	local start = col - 1

	return {
		{
			col_start = start,
			col_end = start + #path,
			url = GO_URL .. path,
		},
	}
end

-- ============================================================================
-- Parser
-- ============================================================================

---@type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		-- Single-line require directives do not need the buffer cache.
		local col, path = match_dependency(line, LINE_PATTERN)

		if col then
			return make_link(col, path)
		end

		-- Reject unrelated lines before retrieving cached section ranges.
		col, path = match_dependency(line, BLOCK_PATTERN)

		if not col then
			return nil
		end

		-- Only entries inside a require block represent dependencies.
		local ranges = require_ranges(bufnr)

		if not is_require_row(ranges, row) then
			return nil
		end

		return make_link(col, path)
	end,
}
