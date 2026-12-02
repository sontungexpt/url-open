--- Generic URL source backed by the original deep Vim regex.
---
--- One parser handles explicit schemes, `user@host.tld:` URLs, and Markdown
--- angle-bracket autolinks, so detection rules stay in one place.

local str_find, str_sub = string.find, string.sub
local str_byte, str_match, str_lower = string.byte, string.match, string.lower

local shared = require("url-open.parsers.shared.util")
local trim_punctuation = shared.trim_trailing_punctuation

-- Parentheses are valid URL characters, including nested parentheses.
-- Unmatched trailing closing parentheses are handled by trim_punctuation.
local DEEP_PATTERN = [[\v\c%(%(h?ttps?|ftp|file|ssh|git)://|[a-z]+[@][a-z]+[.][a-z]+:)%([&:#*@~%_\-=?!+;()/0-9a-z]+%(%([.;/?]|[.][.]+)[&:#*@~%_\-=?!+()/0-9a-z]+|:\d+|,%(%(%(h?ttps?|ftp|file|ssh|git)://|[a-z]+[@][a-z]+[.][a-z]+:)@![0-9a-z]+))*|\([&:#*@~%_\-=?!+;/.()0-9a-z]*\)|\[[&:#*@~%_\-=?!+;/.()0-9a-z]*\]|\{%([&:#*@~%_\-=?!+;/.()0-9a-z]*|\{[&:#*@~%_\-=?!+;/.()0-9a-z]*\})\})+]]
local DEEP_REGEX = vim.regex(DEEP_PATTERN)

local ANGLE_PATTERN = "<[^%s<>]+>"
local ANGLE_SCHEMES = { "http", "https", "ftp", "mailto", "tel", "data", "ssh", "git" }

-- Precomputed scheme lookup set for O(1) scheme matching (angle autolinks).
local ANGLE_SCHEME_SET = {}
for i = 1, #ANGLE_SCHEMES do
    local s = ANGLE_SCHEMES[i]
    ANGLE_SCHEME_SET[s] = true
    ANGLE_SCHEME_SET[s:lower()] = true
end

--- Host of an authority (`user@host:port`, `[v6]:port`), or nil when empty.
local function host_of(authority)
	-- Greedy `.*@` takes the last '@' that still leaves a non-empty host.
	local host = str_match(authority, "^.*@(.+)$") or authority

	-- Drop a trailing ":port".
	local digit_end = #host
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

	-- Unwrap an IPv6 literal.
	if str_byte(host, 1) == 91 then
		local close = str_find(host, "]", 2, true)
		if close then host = str_sub(host, 2, close - 1) end
	end

	return host ~= "" and host or nil
end

--- Check whether a value has an openable scheme or host.
local function is_openable_url(value, schemes)
	if value == "" then return false end

	local scheme = str_match(value, "^([%a][%w+%.%-]*):")

	-- A scheme decides the result alone; the host is never needed then.
	if scheme then
		if schemes == nil then return true end

		-- Fast path: schemes is a table. Use O(1) set lookup when possible,
		-- otherwise fall back to linear scan for custom scheme lists.
		if schemes == ANGLE_SCHEMES then
			return ANGLE_SCHEME_SET[scheme] == true or ANGLE_SCHEME_SET[scheme:lower()] == true
		end

		local count = #schemes
		if count == 0 then return true end

		local lower = str_lower(scheme)
		for index = 1, count do
			local allowed = schemes[index]
			if allowed == scheme or allowed == lower or str_lower(allowed) == lower then
				return true
			end
		end
		return false
	end

	-- Without a scheme only a protocol-relative "//host" URL is openable.
	local authority = str_match(value, "^//([^/?#]*)")
	if not authority then return false end

	return host_of(authority) ~= nil
end

--- Build a URL match from its zero-based starting column.
local function build(col_start, raw, schemes)
	local url = trim_punctuation(raw)
	if url == "" then return nil end
	if schemes and not is_openable_url(url, schemes) then return nil end

	return {
		col_start = col_start,
		col_end = col_start + #url,
		url = url,
	}
end

--- @type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		local line_len = #line

		-- Detect scheme-based and host-based URLs.
		local deep, deep_count = {}, 0
		local init = 0

		while init < line_len do
			local rel_start, rel_end = DEEP_REGEX:match_line(bufnr, row, init)
			if not rel_start then break end

			local start_col = init + rel_start
			local end_col = init + rel_end

			local link = build(start_col, str_sub(line, start_col + 1, end_col))
			if link then
				deep_count = deep_count + 1
				deep[deep_count] = link
			end

			-- Resume at the exclusive end of the previous match.
			init = end_col
		end

		-- Detect Markdown-style angle-bracket autolinks.
		local angle, angle_count = {}, 0
		local deep_index = 1
		init = 1

		while true do
			local start_pos, end_pos = str_find(line, ANGLE_PATTERN, init)
			if not start_pos then break end

			local col_start = start_pos - 1
			local col_end = end_pos

			-- Advance past deep matches that cannot overlap this candidate.
			while deep_index <= deep_count and deep[deep_index].col_end <= col_start do
				deep_index = deep_index + 1
			end

			-- Deep matches and angle candidates are ordered by position.
			local overlaps = deep_index <= deep_count
				and deep[deep_index].col_start < col_end

			if not overlaps then
				local link = build(
					start_pos,
					str_sub(line, start_pos + 1, end_pos - 1),
					ANGLE_SCHEMES
				)

				if link then
					angle_count = angle_count + 1
					angle[angle_count] = link
				end
			end

			-- string.find() uses one-based inclusive end positions.
			init = end_pos + 1
		end

		-- Reuse existing arrays when no merge is necessary.
		if deep_count == 0 then
			if angle_count == 0 then return nil end
			return angle
		end
		if angle_count == 0 then return deep end

		-- Merge both sorted collections without sorting again.
		local marks = {}
		local i, j = 1, 1
		local count = 0

		while i <= deep_count and j <= angle_count do
			if deep[i].col_start <= angle[j].col_start then
				count = count + 1
				marks[count] = deep[i]
				i = i + 1
			else
				count = count + 1
				marks[count] = angle[j]
				j = j + 1
			end
		end

		while i <= deep_count do
			count = count + 1
			marks[count] = deep[i]
			i = i + 1
		end

		while j <= angle_count do
			count = count + 1
			marks[count] = angle[j]
			j = j + 1
		end

		return marks
	end,
}
