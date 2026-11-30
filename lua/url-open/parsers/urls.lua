--- Generic URL source backed by the original deep Vim regex.
---
--- One parser handles explicit schemes, `user@host.tld:` URLs, and Markdown
--- angle-bracket autolinks, so detection rules stay in one place.

local str_find, str_sub = string.find, string.sub

local shared = require("url-open.parsers.shared.util")
local trim_punctuation = shared.trim_trailing_punctuation
local is_openable_url = shared.is_openable_url

local DEEP_PATTERN = [[\v\c%(%(h?ttps?|ftp|file|ssh|git)://|[a-z]+[@][a-z]+[.][a-z]+:)%([&:#*@~%_\-=?!+;/0-9a-z]+%(%([.;/?]|[.][.]+)[&:#*@~%_\-=?!+/0-9a-z]+|:\d+|,%(%(%(h?ttps?|ftp|file|ssh|git)://|[a-z]+[@][a-z]+[.][a-z]+:)@![0-9a-z]+))*|\([&:#*@~%_\-=?!+;/.0-9a-z]*\)|\[[&:#*@~%_\-=?!+;/.0-9a-z]*\]|\{%([&:#*@~%_\-=?!+;/.0-9a-z]*|\{[&:#*@~%_\-=?!+;/.0-9a-z]*\})\})+]]
local DEEP_REGEX = vim.regex(DEEP_PATTERN)

local ANGLE_PATTERN = "<[^%s<>]+>"
local ANGLE_SCHEMES = { "http", "https", "ftp", "mailto", "tel", "data", "ssh", "git" }

local function build(match, raw, offset, schemes)
	local value = trim_punctuation(raw)
	if value == "" then return nil end
	if schemes and not is_openable_url(value, schemes) then return nil end

	local col_start = match.col_start + (offset or 0)
	local col_end = col_start + #value
	if col_end <= col_start then return nil end

	return {
		col_start = col_start,
		col_end = col_end,
		url = value,
	}
end

local function overlaps(match, marks, count)
	for index = 1, count do
		local mark = marks[index]
		if match.col_start < mark.col_end and match.col_end > mark.col_start then return true end
	end
	return false
end

--- @type url-open.Parser
return {
	parse = function (_, line, bufnr, row)
		local use_buffer = row ~= nil

		local deep, deep_count = {}, 0
		local match = {}
		local init = 0

		while init <= #line do
			local rel_start, rel_end
			if use_buffer then
				rel_start, rel_end = DEEP_REGEX:match_line(bufnr, row, init)
			else
				rel_start, rel_end = DEEP_REGEX:match_str(str_sub(line, init + 1))
			end
			if not rel_start then break end

			local start_col = init + rel_start
			local end_col = init + rel_end

			match.col_start = start_col
			match.col_end = end_col
			match.value = str_sub(line, start_col + 1, end_col)
			match.pattern = DEEP_PATTERN

			local link = build(match, match.value, 0)
			if link then
				deep_count = deep_count + 1
				deep[deep_count] = link
			end

			init = end_col + 1
		end

		local angle, angle_count = {}, 0
		init = 1

		while true do
			local start_pos, end_pos = str_find(line, ANGLE_PATTERN, init)
			if not start_pos then break end

			match.col_start = start_pos - 1
			match.col_end = end_pos
			match.value = str_sub(line, start_pos, end_pos)
			match.pattern = ANGLE_PATTERN

			if not overlaps(match, deep, deep_count) then
				local link = build(match, str_sub(match.value, 2, -2), 1, ANGLE_SCHEMES)
				if link then
					angle_count = angle_count + 1
					angle[angle_count] = link
				end
			end

			init = end_pos + 1
		end

		local marks = {}
		local i, j = 1, 1
		local count = 0

		while i <= deep_count or j <= angle_count do
			if j > angle_count or (i <= deep_count and deep[i].col_start <= angle[j].col_start) then
				count = count + 1
				marks[count] = deep[i]
				i = i + 1
			else
				count = count + 1
				marks[count] = angle[j]
				j = j + 1
			end
		end

		return marks
	end,
}
