--- PHP package names in composer.json dependency sections.
---
--- Recognizes package declarations in:
---   * `require`
---   * `require-dev`
---
--- Package names use Composer's lowercase `vendor/package` syntax.
--- Platform requirements without a vendor component are excluded.
---
--- Dependency-section ranges are cached per buffer changedtick.

local api = vim.api

local floor = math.floor
local str_byte, str_find, str_sub = string.byte, string.find, string.sub

local buffer_scan = require("url-open.parsers.shared.util").create_buffer_scan()

local PACKAGIST_URL = "https://packagist.org/packages/"

-- ============================================================================
-- Constants
-- ============================================================================

local DOUBLE_QUOTE, BACKSLASH = 34, 92
local OPEN_BRACE, CLOSE_BRACE, COLON = 123, 125, 58

local REQUIRE = "require"
local REQUIRE_DEV = "require-dev"

-- Captures:
--   1. 1-based byte offset of the package name
--   2. Complete vendor/package name
local ENTRY_PATTERN =
	'^[ \t]*"()([a-z0-9][a-z0-9._%-]*/[a-z0-9][a-z0-9._%-]*)"[ \t]*:'

-- ============================================================================
-- Package validation
-- ============================================================================

--- Whether a byte is a lowercase ASCII letter or digit.
---@param byte integer|nil
---@return boolean
local function is_lower_alnum(byte)
	return byte ~= nil
		and ((byte >= 48 and byte <= 57)
			or (byte >= 97 and byte <= 122))
end

--- Validate one Composer package-name component.
---
--- Vendor:
---   * Single `.`, `_`, or `-` separators.
---
--- Package:
---   * Single `.`, `_`, or `-` separators.
---   * Double hyphens are also permitted.
---
---@param value string
---@param first integer
---@param last integer
---@param allow_double_hyphen boolean
---@return boolean
local function is_valid_component(value, first, last, allow_double_hyphen)
	if not is_lower_alnum(str_byte(value, first))
		or not is_lower_alnum(str_byte(value, last))
	then
		return false
	end

	local index = first

	while index <= last do
		local byte = str_byte(value, index)

		if is_lower_alnum(byte) then
			index = index + 1

		elseif byte == 46 or byte == 95 or byte == 45 then
			if allow_double_hyphen
				and byte == 45
				and str_byte(value, index + 1) == 45
			then
				index = index + 2
			else
				index = index + 1
			end

			if not is_lower_alnum(str_byte(value, index)) then
				return false
			end

		else
			return false
		end
	end

	return true
end

--- Validate a complete Composer package name.
---@param name string
---@return boolean
local function is_valid_package(name)
	local slash = str_find(name, "/", 1, true)

	if not slash or str_find(name, "/", slash + 1, true) then
		return false
	end

	return is_valid_component(name, 1, slash - 1, false)
		and is_valid_component(name, slash + 1, #name, true)
end

-- ============================================================================
-- JSON scanning
-- ============================================================================

---@param byte integer|nil
---@return boolean
local function is_json_space(byte)
	return byte == 32 or (byte ~= nil and byte >= 9 and byte <= 13)
end

--- Find the closing quote of a JSON string.
---
--- Escaped quotes are skipped, so braces inside strings never affect
--- dependency-section depth.
---@param line string
---@param open integer
---@return integer|nil
local function json_string_end(line, open)
	local index = open + 1
	local len = #line

	while index <= len do
		local byte = str_byte(line, index)

		if byte == DOUBLE_QUOTE then
			return index
		elseif byte == BACKSLASH then
			index = index + 2
		else
			index = index + 1
		end
	end
end

--- Skip JSON whitespace and return the next 1-based byte position.
---@param line string
---@param index integer
---@return integer
local function skip_json_space(line, index)
	while is_json_space(str_byte(line, index)) do
		index = index + 1
	end

	return index
end

--- Whether a root-level JSON key is a dependency section.
---@param line string
---@param open integer opening quote position
---@param close integer closing quote position
---@return boolean
local function is_dependency_key(line, open, close)
	local len = close - open - 1

	if len == #REQUIRE then
		return str_sub(line, open + 1, close - 1) == REQUIRE
	elseif len == #REQUIRE_DEV then
		return str_sub(line, open + 1, close - 1) == REQUIRE_DEV
	end

	return false
end

---@class ComposerScanState
---@field depth integer current JSON object nesting depth
---@field pending boolean waiting for a dependency object value
---@field section_depth integer|nil active dependency object depth
---@field first_row integer|nil first row inside the active section

--- Scan one JSON line, updating the shared lexical state.
---
--- The scanner ignores braces inside JSON strings and only recognizes
--- root-level `require` and `require-dev` object properties.
---@param line string
---@param row integer zero-based row
---@param state ComposerScanState
---@param ranges integer[] output interval array
local function scan_json_line(line, row, state, ranges)
	local index, len = 1, #line

	while index <= len do
		local byte = str_byte(line, index)

		if state.pending then
			if is_json_space(byte) or byte == COLON then
				index = index + 1

			elseif byte == OPEN_BRACE and state.depth == 1 then
				state.depth = state.depth + 1
				state.section_depth = state.depth
				state.first_row = row + 1
				state.pending = false
				index = index + 1

			else
				-- The property value is not an object.
				state.pending = false
			end

		elseif byte == DOUBLE_QUOTE then
			local close = json_string_end(line, index)

			if not close then
				-- Invalid or multiline JSON string; do not interpret
				-- the remainder of this line as structural JSON.
				return
			end

			if state.depth == 1 then
				local after = skip_json_space(line, close + 1)

				if str_byte(line, after) == COLON then
					state.pending = is_dependency_key(line, index, close)
				end
			end

			index = close + 1

		elseif byte == OPEN_BRACE then
			state.depth = state.depth + 1
			index = index + 1

		elseif byte == CLOSE_BRACE then
			if state.section_depth == state.depth then
				-- Include the closing row; it cannot match an entry.
				ranges[#ranges + 1] = state.first_row
				ranges[#ranges + 1] = row + 1

				state.section_depth = nil
				state.first_row = nil
			end

			state.depth = state.depth - 1
			index = index + 1

		else
			index = index + 1
		end
	end
end

-- ============================================================================
-- Dependency section ranges
-- ============================================================================

--- Build flat, sorted, half-open ranges for direct dependency-section rows.
---
--- Ranges are stored as:
---   { first_1, last_1, first_2, last_2, ... }
---
--- Rows nested inside dependency values are excluded.
--- The opening section row itself is excluded.
---@param bufnr integer
---@return integer[] ranges
local function build_dependency_ranges(bufnr)
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local ranges = {}

	---@type ComposerScanState
	local state = {
		depth = 0,
		pending = false,
	}

	local range_start

	for row = 0, #lines - 1 do
		-- Record membership before processing the current row, matching
		-- the section semantics of the original parser.
		local eligible = state.section_depth ~= nil
			and state.depth == state.section_depth

		if eligible then
			if not range_start then
				range_start = row
			end
		elseif range_start then
			ranges[#ranges + 1] = range_start
			ranges[#ranges + 1] = row
			range_start = nil
		end

		scan_json_line(lines[row + 1], row, state, ranges)
	end

	if range_start then
		ranges[#ranges + 1] = range_start
		ranges[#ranges + 1] = #lines
	end

	-- Handle a dependency section still open at the end of the buffer.
	if state.section_depth and state.first_row then
		local last = ranges[#ranges]

		if last == nil or last < #lines then
			ranges[#ranges + 1] = state.first_row
			ranges[#ranges + 1] = #lines
		end
	end

	return ranges
end

--- Retrieve cached dependency-section ranges.
---
--- Stable callback avoids allocating a new builder closure per parsed line.
---@param bufnr integer
---@return integer[] ranges
local function dependency_ranges(bufnr)
	return buffer_scan(bufnr, build_dependency_ranges)
end

--- Check whether a zero-based row belongs to a dependency section.
---@param ranges integer[]
---@param row integer
---@return boolean
local function is_dependency_row(ranges, row)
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
-- Parser
-- ============================================================================

---@type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		-- Most JSON lines are not package entries.
		local _, _, col, name = str_find(line, ENTRY_PATTERN)

		if not col or not is_valid_package(name) then
			return nil
		end

		-- Only direct entries in root require/require-dev sections are linked.
		local ranges = dependency_ranges(bufnr)

		if not is_dependency_row(ranges, row) then
			return nil
		end

		local start = col - 1

		return {
			{
				col_start = start,
				col_end = start + #name,
				url = PACKAGIST_URL .. name,
			},
		}
	end,
}
