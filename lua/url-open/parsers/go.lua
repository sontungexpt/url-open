--- Go module parser: finds module paths in `go.mod` require directives.
---
--- Supported formats (examples):
---   require github.com/gin-gonic/gin v1.10.0
---
---   require (
---     github.com/gin-gonic/gin v1.10.0
---     golang.org/x/text v0.21.0 // indirect
---   )
---
--- Behavior:
---   - Matches module paths only inside `require` directives/blocks.
---   - Supports indirect/pseudo-version/+incompatible entries.
---   - Ignores replace/exclude/retract and other directives.
---   - Uses per-buffer cached require-block ranges (by changedtick).
---
--- API:
---   parse(parser, line, bufnr, row) -> url-open.Link[]|nil
---
--- @module 'url-open.parsers.go'

local api = vim.api

local str_byte, str_find = string.byte, string.find

local shared = require("url-open.parsers.shared")
local buffer_scan = shared.create_buffer_scan()
local is_ascii_space = shared.is_ascii_space

local GO_URL = "https://pkg.go.dev/"

-- ============================================================================
-- Constants
-- ============================================================================

local BYTE = shared.BYTE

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
		local byte = index <= len and str_byte(path, index) or BYTE.SLASH

		if byte == BYTE.SLASH then
			local first = str_byte(path, component_start)
			local last = str_byte(path, index - 1)
			local component_len = index - component_start

			if component_len == 0
				or first == BYTE.DOT
				or last == BYTE.DOT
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

	if next_byte and not is_ascii_space(next_byte) then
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
			target = GO_URL .. path,
			kind = "url",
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

		if not shared.row_in_ranges(ranges, row) then
			return nil
		end

		return make_link(col, path)
	end,
}
