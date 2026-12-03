--- Small shared mechanics for built-in parsers.
---
--- Parsers import only the helpers they need. This module does not decide URLs,
--- patterns, exclusions, link ranges, or validation policy.

local str_byte, str_sub = string.byte, string.sub
local floor = math.floor
local api = vim.api

local M = {}

-- ============================================================================
-- Constants
-- ============================================================================

local BANG = 33
local DOUBLE_QUOTE = 34
local SINGLE_QUOTE = 39
local COMMA = 44
local HYPHEN = 45
local DOT = 46
local DIGIT_0, DIGIT_9 = 48, 57
local COLON = 58
local SEMICOLON = 59
local LT = 60
local GT = 62
local QUESTION = 63
local UPPER_A, UPPER_Z = 65, 90
local UNDERSCORE = 95
local LOWER_A, LOWER_Z = 97, 122
local TAB, CR, SPACE = 9, 13, 32

local OPEN_ROUND, CLOSE_ROUND = 40, 41
local OPEN_SQUARE, CLOSE_SQUARE = 91, 93
local OPEN_CURLY, CLOSE_CURLY = 123, 125

---@type table<integer, true>
local TRAILING_PUNCTUATION = {
	[BANG] = true,
	[DOUBLE_QUOTE] = true,
	[SINGLE_QUOTE] = true,
	[COMMA] = true,
	[DOT] = true,
	[COLON] = true,
	[SEMICOLON] = true,
	[LT] = true,
	[GT] = true,
	[QUESTION] = true,
	[CLOSE_ROUND] = true,
	[CLOSE_SQUARE] = true,
	[CLOSE_CURLY] = true,
}

---@type table<integer, integer>
local BRACKET_INDEX = {
	[CLOSE_ROUND] = 1,
	[CLOSE_SQUARE] = 2,
	[CLOSE_CURLY] = 3,
}

-- ============================================================================
-- Byte helpers
-- ============================================================================

--- Whether a byte is ASCII whitespace.
---@param byte integer|nil
---@return boolean
function M.is_ascii_space(byte)
	return byte == SPACE or (byte ~= nil and byte >= TAB and byte <= CR)
end

--- Whether a byte is horizontal ASCII whitespace.
---@param byte integer|nil
---@return boolean
function M.is_horizontal_space(byte)
	return byte == SPACE or byte == TAB
end

--- Whether a byte is an ASCII digit.
---@param byte integer|nil
---@return boolean
function M.is_ascii_digit(byte)
	return byte ~= nil and byte >= DIGIT_0 and byte <= DIGIT_9
end

--- Whether a byte is a lowercase ASCII letter.
---@param byte integer|nil
---@return boolean
function M.is_ascii_lower(byte)
	return byte ~= nil and byte >= LOWER_A and byte <= LOWER_Z
end

--- Whether a byte is an uppercase ASCII letter.
---@param byte integer|nil
---@return boolean
function M.is_ascii_upper(byte)
	return byte ~= nil and byte >= UPPER_A and byte <= UPPER_Z
end

--- Whether a byte is an ASCII letter.
---@param byte integer|nil
---@return boolean
function M.is_ascii_alpha(byte)
	return M.is_ascii_lower(byte) or M.is_ascii_upper(byte)
end

--- Whether a byte is an ASCII letter or digit.
---@param byte integer|nil
---@return boolean
function M.is_ascii_alnum(byte)
	return M.is_ascii_alpha(byte) or M.is_ascii_digit(byte)
end

--- Whether a byte is a lowercase ASCII letter or digit.
---@param byte integer|nil
---@return boolean
function M.is_ascii_lower_alnum(byte)
	return M.is_ascii_lower(byte) or M.is_ascii_digit(byte)
end

--- Whether a byte can occur in an ASCII identifier.
--- Allowed bytes: letters, digits, `.`, `-`, `_`.
---@param byte integer|nil
---@return boolean
function M.is_ascii_identifier_byte(byte)
	return M.is_ascii_alnum(byte)
		or byte == HYPHEN
		or byte == DOT
		or byte == UNDERSCORE
end

-- ============================================================================
-- Scan helpers
-- ============================================================================

---@param predicate fun(byte: integer|nil): boolean
---@return fun(line: string, pos: integer): integer
local function make_skip(predicate)
	return function(line, pos)
		while predicate(str_byte(line, pos)) do
			pos = pos + 1
		end

		return pos
	end
end

--- Skip ASCII whitespace and return the next 1-based byte position.
M.skip_space = make_skip(M.is_ascii_space)

--- Skip horizontal ASCII whitespace and return the next 1-based byte position.
M.skip_horizontal_space = make_skip(M.is_horizontal_space)

--- Skip ASCII whitespace backwards and return the previous 1-based position.
---@param line string
---@param pos integer
---@return integer
function M.skip_space_backwards(line, pos)
	while pos >= 1 and M.is_ascii_space(str_byte(line, pos)) do
		pos = pos - 1
	end

	return pos
end

-- ============================================================================
-- Range helpers
-- ============================================================================

--- Whether a zero-based row belongs to sorted, flat, half-open ranges.
---
--- Ranges are stored as:
---   { first_1, last_1, first_2, last_2, ... }
---
---@param ranges integer[]
---@param row integer
---@return boolean
function M.row_in_ranges(ranges, row)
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
-- Buffer scan cache
-- ============================================================================

do
	---@type table<integer, table<integer, { tick: integer, value: any }>>
	local buffer_scans = {}

	local cleanup_registered = false

	--- Create a cached, per-buffer scan function.
	---
	--- The builder runs on a cache miss or when the buffer changes.
	--- Each scanner owns its cache; one shared BufWipeout autocmd clears them.
	---
	---@return fun(bufnr: integer, build: fun(bufnr: integer): any): any
	function M.create_buffer_scan()
		---@type table<integer, { tick: integer, value: any }>
		local scans = {}

		buffer_scans[#buffer_scans + 1] = scans

		if not cleanup_registered then
			cleanup_registered = true

			api.nvim_create_autocmd("BufWipeout", {
				group = api.nvim_create_augroup("url-open-parser-scans", {
					clear = true,
				}),
				callback = function(args)
					for index = 1, #buffer_scans do
						buffer_scans[index][args.buf] = nil
					end
				end,
			})
		end

		return function(bufnr, build)
			local tick = api.nvim_buf_get_changedtick(bufnr)
			local scan = scans[bufnr]

			if scan and scan.tick == tick then
				return scan.value
			end

			local value = build(bufnr)
			scans[bufnr] = { tick = tick, value = value }

			return value
		end
	end
end

-- ============================================================================
-- Quoted-string helpers
-- ============================================================================

--- Find the closing quote of a quoted string.
---
--- `escape` is the byte that escapes the next byte, or nil when escaping
--- is not supported by the quoted format.
---
---@param line string
---@param open integer 1-based opening quote position
---@param escape integer|nil
---@return integer|nil close 1-based closing quote position
---@return integer|nil next_pos position after the closing quote
function M.find_quote_end(line, open, escape)
	local quote = str_byte(line, open)

	if quote == nil then
		return nil
	end

	local index = open + 1
	local len = #line

	while index <= len do
		local byte = str_byte(line, index)

		if byte == quote then
			return index, index + 1
		end

		index = index + (escape ~= nil and byte == escape and 2 or 1)
	end
end

-- ============================================================================
-- Punctuation helpers
-- ============================================================================

--- Return closing-minus-opening balances for (), [], and {}.
--- Positive balances represent unmatched closing brackets.
---@param value string
---@param len integer
---@return integer round
---@return integer square
---@return integer curly
local function get_bracket_balances(value, len)
	local round, square, curly = 0, 0, 0

	for index = 1, len do
		local byte = str_byte(value, index)

		if byte == OPEN_ROUND then
			round = round - 1
		elseif byte == CLOSE_ROUND then
			round = round + 1
		elseif byte == OPEN_SQUARE then
			square = square - 1
		elseif byte == CLOSE_SQUARE then
			square = square + 1
		elseif byte == OPEN_CURLY then
			curly = curly - 1
		elseif byte == CLOSE_CURLY then
			curly = curly + 1
		end
	end

	return round, square, curly
end

--- Strip trailing prose punctuation without cutting balanced brackets.
---
--- Bracket balances are calculated only when a trailing closing bracket
--- needs to be checked.
---@param value string
---@return string
function M.trim_trailing_punctuation(value)
	local len = #value

	if not TRAILING_PUNCTUATION[str_byte(value, len)] then
		return value
	end

	local balances

	while len > 0 do
		local byte = str_byte(value, len)

		if not TRAILING_PUNCTUATION[byte] then
			break
		end

		local bracket = BRACKET_INDEX[byte]

		if bracket then
			if not balances then
				balances = { get_bracket_balances(value, len) }
			end

			if balances[bracket] <= 0 then
				break
			end

			balances[bracket] = balances[bracket] - 1
		end

		len = len - 1
	end

	return len == #value and value or str_sub(value, 1, len)
end

return M
