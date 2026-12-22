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
local row_in_ranges = shared.row_in_ranges
local BYTE = shared.BYTE

local GO_URL = "https://pkg.go.dev/"

-- Go module path chars (plus `!` for escaped uppercase). Version must follow.
local MODULE_PATH = "[A-Za-z0-9][A-Za-z0-9._!~+/%-]*"
local VERSION = "v[A-Za-z0-9.+%-]+"

-- Captures: 1 = 1-based module path start, 2 = module path
local BLOCK_PATTERN = "^%s*()(" .. MODULE_PATH .. ")%s+" .. VERSION
local LINE_PATTERN = "^%s*require%s+()(" .. MODULE_PATH .. ")%s+" .. VERSION
local OPEN_PATTERN = "^%s*require%s*%(%s*$"
local CLOSE_PATTERN = "^%s*%)"

--- Validate Go module path (no empty/`.`/`..` components, no leading/trailing dot).
---@param path string Module path
---@return boolean ok True when path is valid
local function is_valid_module_path(path)
	if path == "" then return false end

	local start = 1
	local len = #path
	for i = 1, len + 1 do
		local b = i <= len and str_byte(path, i) or BYTE.SLASH
		if b == BYTE.SLASH then
			local first = str_byte(path, start)
			local last = str_byte(path, i - 1)
			local comp_len = i - start
			if comp_len == 0 or first == BYTE.DOT or last == BYTE.DOT then return false end
			start = i + 1
		end
	end
	return true
end

--- Build flat half-open ranges for lines inside `require (...)` blocks.
---@param bufnr integer Buffer handle
---@return integer[] ranges Flat {start,end,...} 0-based ranges (end exclusive)
local function build_require_ranges(bufnr)
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local ranges = {}
	local in_block = false
	local first_row

	for i = 1, #lines do
		local line = lines[i]
		if in_block then
			if str_find(line, CLOSE_PATTERN) then
				ranges[#ranges + 1] = first_row
				ranges[#ranges + 1] = i
				in_block = false
			end
		elseif str_find(line, OPEN_PATTERN) then
			first_row = i -- next line is first block row
			in_block = true
		end
	end

	if in_block then
		ranges[#ranges + 1] = first_row
		ranges[#ranges + 1] = #lines
	end
	return ranges
end

--- Match a module path + version from a line pattern.
---@param line string Source line
---@param pattern string Lua pattern
---@return integer|nil col 1-based module path start
---@return string|nil path Module path
local function match_dependency(line, pattern)
	local _, finish, col, path = str_find(line, pattern)
	if not col or not path then return nil end

	local next_byte = str_byte(line, finish + 1)
	if next_byte and not is_ascii_space(next_byte) then return nil end
	if not is_valid_module_path(path) then return nil end

	return col, path
end

---@type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		-- Single-line `require ...` (no buffer scan needed).
		local col, path = match_dependency(line, LINE_PATTERN)
		if col then
			local start = col - 1
			return { { col_start = start, col_end = start + #path, target = GO_URL .. path, kind = "url" } }
		end

		-- Block entry: `module version` inside require (...)
		col, path = match_dependency(line, BLOCK_PATTERN)
		if not col then return nil end
		if not row_in_ranges(buffer_scan(bufnr, build_require_ranges), row) then return nil end

		local start = col - 1
		return { { col_start = start, col_end = start + #path, target = GO_URL .. path, kind = "url" } }
	end,
}
