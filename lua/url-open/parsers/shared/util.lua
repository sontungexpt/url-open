--- Small shared mechanics for built-in parsers.
---
--- Parsers import only the helpers they need. This module does not decide URLs,
--- patterns, exclusions, or validation policy.

local type = type
local str_byte, str_find, str_sub = string.byte, string.find, string.sub
local str_match, str_lower = string.match, string.lower

local Util = {}

local TRAILING_PUNCTUATION = {
	[33] = true, [39] = true, [44] = true, [46] = true, [58] = true,
	[59] = true, [60] = true, [62] = true, [63] = true, [93] = true,
	[125] = true, [34] = true, [41] = true,
}

local MATCHING_OPEN = {
	[41] = 40,
	[93] = 91,
	[125] = 123,
}

local function unbalanced_bracket(value, len, closing)
	local opening = MATCHING_OPEN[closing]
	local open_count, close_count = 0, 0

	for index = 1, len do
		local byte = str_byte(value, index)
		if byte == opening then
			open_count = open_count + 1
		elseif byte == closing then
			close_count = close_count + 1
		end
	end

	return close_count > open_count
end

--- Strip trailing prose punctuation without cutting balanced brackets.
function Util.trim_trailing_punctuation(value)
	local original_len = #value
	local len = original_len

	while len > 0 do
		local byte = str_byte(value, len)
		if not TRAILING_PUNCTUATION[byte] then break end

		if MATCHING_OPEN[byte] and not unbalanced_bracket(value, len, byte) then
			break
		end

		len = len - 1
	end

	if len == original_len then return value end
	return str_sub(value, 1, len)
end

--- Extract only the scheme and host needed for URL validation.
local function scheme_and_host(value)
	local colon = str_find(value, ":", 1, true)
	local scheme
	local rest = value

	if colon then
		local candidate = str_sub(value, 1, colon - 1)
		if str_match(candidate, "^[%a][%w+%.%-]*$") then
			scheme = candidate
			rest = str_sub(value, colon + 1)
		end
	end

	local cut = str_find(rest, "#", 1, true) or (#rest + 1)
	local query = str_find(rest, "?", 1, true)
	if query and query < cut then cut = query end
	local before_query = str_sub(rest, 1, cut - 1)

	if str_sub(before_query, 1, 2) ~= "//" then return scheme, nil end

	local boundary = str_find(before_query, "/", 3, true) or (#before_query + 1)
	local authority = str_sub(before_query, 3, boundary - 1)

	local host = authority
	for index = #authority, 1, -1 do
		if str_byte(authority, index) == 64 and index < #authority then
			host = str_sub(authority, index + 1)
			break
		end
	end

	local len = #host
	local digit_end = len
	local has_digits = false

	while digit_end > 0 do
		local byte = str_byte(host, digit_end)
		if byte < 48 or byte > 57 then break end
		has_digits = true
		digit_end = digit_end - 1
	end

	if has_digits and digit_end > 0 and str_byte(host, digit_end) == 58 then
		host = str_sub(host, 1, digit_end - 1)
	end

	if str_byte(host, 1) == 91 then
		local close = str_find(host, "]", 2, true)
		if close then host = str_sub(host, 2, close - 1) end
	end

	return scheme, host ~= "" and host or nil
end

--- Check whether a value has an openable scheme or host.
function Util.is_openable_url(value, schemes)
	if value == "" then return false end

	local scheme, host = scheme_and_host(value)

	if scheme then
		if type(schemes) == "table" and #schemes > 0 then
			local lower = str_lower(scheme)
			for index = 1, #schemes do
				if lower == str_lower(schemes[index]) then return true end
			end
			return false
		end
		return true
	end

	return host ~= nil
end

--- Build a decoration for the highlighted part of a match.
function Util.make_decoration(match, value, offset, url)
	if value == "" then return nil end

	local col_start = match.col_start + (offset or 0)
	local col_end = col_start + #value
	if col_end <= col_start then return nil end

	return {
		col_start = col_start,
		col_end = col_end,
		url = url or value,
	}
end

return Util
