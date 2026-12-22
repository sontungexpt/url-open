--- Shared parser utilities (small helpers used by built-in parsers).
---
--- What this module provides:
---   - Byte constants (`BYTE`) and common char checks (`is_ascii_*`, `is_*space`, etc.)
---   - String scan helpers (`skip_space`, `find_quote_end`, `trim_trailing_punctuation`, ...)
---   - Buffer scan cache helpers (`create_buffer_scan`, `row_in_ranges`, ...)
---
--- Notes:
---   - This module only provides low-level mechanics.
---   - Parsers still own URL/target decisions, validation policy, and link ranges.
---
--- API:
---   create_buffer_scan() -> scan(bufnr, compute) -> any
---   row_in_ranges(ranges, row) -> boolean
---   find_quote_end/is_* / trim_trailing_punctuation / ...
---
--- @module 'url-open.parsers.shared'

local str_byte, str_sub = string.byte, string.sub
local bit = bit or require("bit")
local rshift = bit.rshift

local M = {}

-- ============================================================================
-- Constants
-- ============================================================================

local BYTE = {
	TAB = 9,
	LF = 10,
	CR = 13,
	SPACE = 32,

	BANG = 33,
	DOUBLE_QUOTE = 34,
	HASH = 35,
	DOLLAR = 36,
	PERCENT = 37,
	AMPERSAND = 38,
	SINGLE_QUOTE = 39,
	OPEN_ROUND = 40,
	CLOSE_ROUND = 41,
	PLUS = 43,
	COMMA = 44,
	HYPHEN = 45,
	DOT = 46,
	SLASH = 47,
	DIGIT_0 = 48,
	DIGIT_9 = 57,
	COLON = 58,
	SEMICOLON = 59,
	LT = 60,
	EQUALS = 61,
	GT = 62,
	QUESTION = 63,
	AT = 64,
	UPPER_A = 65,
	UPPER_Z = 90,
	OPEN_SQUARE = 91,
	BACKSLASH = 92,
	CLOSE_SQUARE = 93,
	CARET = 94,
	UNDERSCORE = 95,
	LOWER_A = 97,
	LOWER_Z = 122,
	OPEN_BRACE = 123,
	PIPE = 124,
	CLOSE_BRACE = 125,
	TILDE = 126,

	UTF8_START = 128,
}

M.BYTE = BYTE

-- MIME top-level types, shared by parsers that must reject `type/subtype`
-- references such as `image/png` or `application/json`.
---@type table<string, true>
local MIME_TYPES = {
	application = true,
	audio = true,
	font = true,
	image = true,
	message = true,
	model = true,
	multipart = true,
	text = true,
	video = true,
}

M.MIME_TYPES = MIME_TYPES

---@type table<integer, true>
local TRAILING_PUNCTUATION = {
	[BYTE.BANG] = true,
	[BYTE.DOUBLE_QUOTE] = true,
	[BYTE.SINGLE_QUOTE] = true,
	[BYTE.COMMA] = true,
	[BYTE.DOT] = true,
	[BYTE.COLON] = true,
	[BYTE.SEMICOLON] = true,
	[BYTE.LT] = true,
	[BYTE.GT] = true,
	[BYTE.QUESTION] = true,
	[BYTE.CLOSE_ROUND] = true,
	[BYTE.CLOSE_SQUARE] = true,
	[BYTE.CLOSE_BRACE] = true,
}

---@type table<integer, integer>
local BRACKET_INDEX = {
	[BYTE.CLOSE_ROUND] = 1,
	[BYTE.CLOSE_SQUARE] = 2,
	[BYTE.CLOSE_BRACE] = 3,
}

-- ============================================================================
-- Byte helpers
-- ============================================================================

--- Whether a byte is ASCII whitespace.
---@param byte integer|nil
---@return boolean
local function is_ascii_space(byte)
	return byte == BYTE.SPACE
		or (byte ~= nil and byte >= BYTE.TAB and byte <= BYTE.CR)
end
M.is_ascii_space = is_ascii_space

--- Whether a byte is horizontal ASCII whitespace.
---@param byte integer|nil
---@return boolean
local function is_horizontal_space(byte)
	return byte == BYTE.SPACE or byte == BYTE.TAB
end
M.is_horizontal_space = is_horizontal_space

--- Whether a byte is an ASCII line-break character.
---
--- Both CR and LF are rejected because either can introduce a new line
--- in line-oriented formats and protocols.
---@param byte integer|nil
---@return boolean
local function is_ascii_line_break(byte)
	return byte == BYTE.CR or byte == BYTE.LF
end
M.is_ascii_line_break = is_ascii_line_break

--- Whether a string contains a raw ASCII CR or LF character.
---
--- This detects literal line-break bytes only. It does not decode percent
--- escapes, backslash escapes, or other encoded representations.
---
--- Apply this to untrusted extracted values before passing them to
--- line-oriented consumers or constructing output from those values.
---@param value string
---@return boolean
function M.contains_line_break(value)
	for index = 1, #value do
		local b = str_byte(value, index)
		if b == BYTE.CR or b == BYTE.LF then
			return true
		end
	end
	return false
end

--- Whether a byte is an ASCII digit.
---@param byte integer|nil
---@return boolean
local function is_ascii_digit(byte)
	return byte ~= nil and byte >= BYTE.DIGIT_0 and byte <= BYTE.DIGIT_9
end
M.is_ascii_digit = is_ascii_digit

--- Whether a byte is a lowercase ASCII letter.
---@param byte integer|nil
---@return boolean
local function is_ascii_lower(byte)
	return byte ~= nil and byte >= BYTE.LOWER_A and byte <= BYTE.LOWER_Z
end
M.is_ascii_lower = is_ascii_lower

--- Whether a byte is an uppercase ASCII letter.
---@param byte integer|nil
---@return boolean
local function is_ascii_upper(byte)
	return byte ~= nil and byte >= BYTE.UPPER_A and byte <= BYTE.UPPER_Z
end
M.is_ascii_upper = is_ascii_upper

--- Whether a byte is an ASCII letter.
---@param byte integer|nil
---@return boolean
local function is_ascii_alpha(byte)
	return is_ascii_lower(byte) or is_ascii_upper(byte)
end
M.is_ascii_alpha = is_ascii_alpha

--- Whether a byte is an ASCII letter or digit.
---@param byte integer|nil
---@return boolean
local function is_ascii_alnum(byte)
	return is_ascii_alpha(byte) or is_ascii_digit(byte)
end
M.is_ascii_alnum = is_ascii_alnum

--- Whether a byte is an ASCII letter or UTF-8 byte.
---@param byte integer|nil
---@return boolean
local function is_alpha(byte)
	return is_ascii_alpha(byte) or (byte ~= nil and byte >= BYTE.UTF8_START)
end
M.is_alpha = is_alpha

--- Whether a byte is an ASCII letter or digit, or UTF-8 byte.
---@param byte integer|nil
---@return boolean
local function is_alnum(byte)
	return is_ascii_alnum(byte) or (byte ~= nil and byte >= BYTE.UTF8_START)
end
M.is_alnum = is_alnum

--- Whether a byte is a lowercase ASCII letter or digit.
---@param byte integer|nil
---@return boolean
local function is_ascii_lower_alnum(byte)
	return is_ascii_lower(byte) or is_ascii_digit(byte)
end
M.is_ascii_lower_alnum = is_ascii_lower_alnum

--- Whether a byte can occur in an ASCII identifier.
--- Allowed bytes: letters, digits, `.`, `-`, `_`.
---@param byte integer|nil
---@return boolean
local function is_ascii_identifier_byte(byte)
	return is_ascii_alnum(byte)
		or byte == BYTE.HYPHEN
		or byte == BYTE.DOT
		or byte == BYTE.UNDERSCORE
end
M.is_ascii_identifier_byte = is_ascii_identifier_byte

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
		local mid = rshift(low + high, 1)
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
    ---@class witch-colors.parsers.shared.BufferScanEntry
    ---@field tick? integer
    ---@field value any

    ---@alias witch-colors.parsers.shared.BufferScan table<integer, witch-colors.parsers.shared.BufferScanEntry>

    -- Shared BufWipeout cleanup (one autocmd for all tracked buffer tables) ----

    ---@type table<integer, any>[]
    local tracked = {}
    local cleanup_registered = false

    local function track(t)
        tracked[#tracked + 1] = t
        if not cleanup_registered then
            cleanup_registered = true
            vim.api.nvim_create_autocmd("BufWipeout", {
                callback = function(args)
                    local bufnr = args.buf
                    for i = 1, #tracked do
                        tracked[i][bufnr] = nil
                    end
                end,
            })
        end
        return t
    end

    -- Per-buffer raw state ----------------------------------------------------

    ---Create a per-buffer raw state table (no tick validation).
    ---Cleared on BufWipeout via the shared buffer cleanup autocmd.
    ---@generic V
    ---@return table<integer, V>
    function M.create_buffer_state()
        return track({})
    end

    -- Per-buffer scan cache ---------------------------------------------------

    ---Create a cached per-buffer scan function (keyed by changedtick).
    ---
    ---The optional `is_cache_valid` callback is checked on cache hits (same tick) to
    ---support external invalidation (e.g. dependency/file state changed).
    ---@generic R
    ---@param is_cache_valid? fun(value: R, bufnr: integer): boolean
    ---@return fun(bufnr: integer, build: fun(bufnr: integer, cached: R|nil): R, force: nil|boolean): R
    function M.create_buffer_scan(is_cache_valid)
        ---@type witch-colors.parsers.shared.BufferScan
        local scans = track({})

        -- Custom validation.
        if is_cache_valid then
            return function(bufnr, build, force)
                local cached = scans[bufnr]

                if not force and cached and is_cache_valid(cached.value, bufnr) then
                    return cached.value
                end

                local value = build(bufnr, cached and cached.value)
                scans[bufnr] = { value = value }

                return value
            end
        end

        -- Changedtick validation.
        return function(bufnr, build, force)
            local tick = vim.api.nvim_buf_get_changedtick(bufnr)
            local cached = scans[bufnr]

            if not force and cached and cached.tick == tick then
                return cached.value
            end

            local value = build(bufnr, cached and cached.value)
            scans[bufnr] = {
                tick = tick,
                value = value,
            }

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

		if byte == BYTE.OPEN_ROUND then
			round = round - 1
		elseif byte == BYTE.CLOSE_ROUND then
			round = round + 1
		elseif byte == BYTE.OPEN_SQUARE then
			square = square - 1
		elseif byte == BYTE.CLOSE_SQUARE then
			square = square + 1
		elseif byte == BYTE.OPEN_BRACE then
			curly = curly - 1
		elseif byte == BYTE.CLOSE_BRACE then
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
