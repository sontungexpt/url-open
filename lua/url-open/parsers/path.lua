--- System paths in any buffer.
---
--- Covers home-relative (`~/file`, `~user/file`), POSIX absolute (`/tmp/file`),
--- Windows drives (`C:\file`, `C:/file`), UNC (`\\server\share\file`),
--- environment variables (`$HOME/file`, `${HOME}/file`, `%VAR%\file`), and
--- relative paths (`./file`, `../file`, `dir/sub/file`).
---
--- HTML/XML tag spans are ignored, so closing tags such as `</div>` and
--- attribute values such as `src="/assets/icon.png"` are not local paths.
---
--- Links are passed unchanged to `vim.ui.open`, which expands `~/` and `$VAR`
--- itself. The two forms it does not expand (`~user` and braced/percent env
--- vars) are normalized here so every supported format opens correctly.

local str_byte, str_find, str_sub = string.byte, string.find, string.sub
local str_gsub = string.gsub
local tbl_sort = table.sort

local shared = require("url-open.parsers.shared.util")
local trim_punctuation = shared.trim_trailing_punctuation

local TILDE = 126
local DOLLAR = 36
local PERCENT = 37
local DOT = 46
local COLON = 58
local SLASH = 47
local BACKSLASH = 92
local LBRACE = 123
local DOUBLE_QUOTE = 34
local SINGLE_QUOTE = 39
local GT = 62

local TOKEN_PATTERN = '[^%s<>\'"`]+'
local QUOTED_PATTERN = '["\'`]([^"\'`]+)["\'`]'

local ENV_BRACED_PATTERN = "%${([%w_]+)}"
local ENV_DOLLAR_PATTERN = "%$([%w_]+)"
local ENV_PERCENT_PATTERN = "%%([%w_]+)%%"

--- Find HTML/XML tag spans, ignoring `>` inside quoted attribute values.
---
--- @param line string
--- @return table[] spans 1-based inclusive `{ start, end }` spans
--- @return integer count
local function tag_spans(line)
	local spans, count = {}, 0
	local line_len = #line
	local init = 1

	while init <= line_len do
		local open = str_find(line, "<", init, true)
		if not open then break end

		local quote = nil
		local close = nil

		for pos = open + 1, line_len do
			local byte = str_byte(line, pos)

			if quote then
				if byte == quote then quote = nil end
			elseif byte == DOUBLE_QUOTE or byte == SINGLE_QUOTE then
				quote = byte
			elseif byte == GT then
				close = pos
				break
			end
		end

		if close then
			count = count + 1
			spans[count] = { open, close }
			init = close + 1
		else
			init = open + 1
		end
	end

	return spans, count
end

--- Whether `[first, last]` intersects one of the spans.
---
--- @param spans table[]
--- @param count integer
--- @param first integer 1-based
--- @param last integer 1-based inclusive
--- @return boolean
local function intersects_spans(spans, count, first, last)
	for index = 1, count do
		local span = spans[index]
		if first <= span[2] and last >= span[1] then return true end
	end

	return false
end

--- @param byte integer|nil
--- @return boolean
local function is_separator(byte)
	return byte == SLASH or byte == BACKSLASH
end

--- @param byte integer|nil
--- @return boolean
local function is_alpha(byte)
	return byte ~= nil and ((byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122))
end

--- @param byte integer|nil
--- @return boolean
local function is_digit(byte)
	return byte ~= nil and byte >= 48 and byte <= 57
end

--- @param byte integer|nil
--- @return boolean
local function is_alnum(byte)
	return is_alpha(byte) or is_digit(byte)
end

--- Characters allowed in a plain path component.
---
--- @param byte integer|nil
--- @return boolean
local function is_component(byte)
	return is_alnum(byte) or byte == DOT or byte == 95 or byte == 45 or byte == 43
end

--- @param byte integer|nil
--- @return boolean
local function is_env_char(byte)
	return is_alnum(byte) or byte == 95
end

--- Recognize the prefix of a system path.
---
--- @param value string
--- @return string|nil kind
--- @return integer prefix_len number of bytes before the path body
local function classify(value)
	local len = #value
	if len == 0 then return nil, 0 end

	local b1, b2, b3 = str_byte(value, 1, 3)

	-- `~`, `~/file`, `~\file`, and `~user/file`.
	if b1 == TILDE then
		if len == 1 then return "tilde", 1 end
		if is_separator(b2) then return "tilde", 2 end

		for index = 2, len do
			local byte = str_byte(value, index)

			if is_separator(byte) then
				if index > 2 then return "tilde_user", index end
				return nil, 0
			end

			if not is_component(byte) then return nil, 0 end
		end

		return nil, 0
	end

	-- POSIX absolute and `//server/share` UNC.
	if b1 == SLASH then
		if b2 == SLASH then return "unc", 2 end
		return "absolute", 1
	end

	-- Windows UNC.
	if b1 == BACKSLASH and b2 == BACKSLASH then return "unc", 2 end

	-- Windows drive, including drive-relative `C:file`.
	if is_alpha(b1) and b2 == COLON then return "drive", 2 end

	-- `./file`, `.\file`, `../file`, `..\file`.
	if b1 == DOT then
		if b2 == DOT and is_separator(b3) then return "relative", 3 end
		if is_separator(b2) then return "relative", 2 end
	end

	-- `$NAME`, `${NAME}`, and `%NAME%`.
	if b1 == DOLLAR then
		if b2 == LBRACE then
			local close = str_find(value, "}", 3, true)
			if close then return "env", close end
			return nil, 0
		end

		local index = 2
		while index <= len and is_env_char(str_byte(value, index)) do
			index = index + 1
		end

		if index > 2 then return "env", index - 1 end
		return nil, 0
	end

	if b1 == PERCENT then
		local close = str_find(value, "%", 2, true)
		if close and close > 2 then return "env", close end
		return nil, 0
	end

	-- Plain relative path: component(s), separator, component(s).
	if is_component(b1) then
		local separator = 0

		for index = 2, len do
			local byte = str_byte(value, index)

			if is_separator(byte) then
				-- Two or more separators are sufficient to establish a path.
				if separator > 0 then return "relative", 0 end
				separator = index
			elseif separator == 0 and not is_component(byte) then
				-- A colon before the first separator is a scheme or a
				-- `user@host:` reference, not a path.
				return nil, 0
			end
		end

		if separator > 0 then
			-- Skip host-like `www.example.com/path` while keeping real files
			-- such as `src/init.lua`.
			if not str_find(value, ".", separator + 1, true) then return nil, 0 end
			return "relative", 0
		end
	end

	return nil, 0
end

--- Whether a candidate has a real path body. A bare `~`, `$VAR`, or `%VAR%`
--- still points at a directory and is accepted.
---
--- @param value string
--- @param kind string
--- @param prefix_len integer
--- @return boolean
local function is_valid_path(value, kind, prefix_len)
	if prefix_len == 0 then return #value > 0 end
	if prefix_len >= #value then return kind == "tilde" or kind == "env" end

	for index = prefix_len + 1, #value do
		if is_component(str_byte(value, index)) then return true end
	end

	return false
end

--- Reject schemes and `user@host:` references before looking for paths.
---
--- @param raw string
--- @return boolean
local function is_non_path_reference(raw)
	local colon = str_find(raw, ":", 1, true)
	if not colon then return false end

	local first = str_byte(raw, 1)

	-- Detect schemes without allocating a Lua pattern match result.
	if is_alpha(first) and colon > 2 then
		local index = 2

		while index < colon do
			local byte = str_byte(raw, index)
			if not is_alnum(byte) and byte ~= 43 and byte ~= DOT and byte ~= 45 then
				break
			end
			index = index + 1
		end

		if index == colon then return true end
	end

	-- A single-letter prefix is a Windows drive, not a scheme.
	if is_alpha(first) and colon == 2 then return false end

	local separator = str_find(raw, "/", 1, true)
	local backslash = str_find(raw, "\\", 1, true)

	if backslash and (not separator or backslash < separator) then
		separator = backslash
	end

	return not separator or colon < separator
end

--- Find the first path in one token. Explicit path markers are tried after a
--- whole-token match so `prefix(~/file)` still yields the embedded path.
---
--- @param raw string
--- @return integer|nil start 1-based byte inside `raw`
--- @return string|nil kind
--- @return string|nil value
--- @return integer prefix_len
local function find_path(raw)
	if is_non_path_reference(raw) then return nil, nil, nil, 0 end

	local kind, prefix_len = classify(raw)
	if kind then return 1, kind, raw, prefix_len end

	for index = 1, #raw do
		local byte = str_byte(raw, index)
		local marked = byte == TILDE
			or byte == SLASH
			or byte == BACKSLASH
			or byte == DOLLAR
			or byte == PERCENT

		if byte == DOT and is_separator(str_byte(raw, index + 1)) then
			marked = true
		end

		-- A marker embedded in a word belongs to that word, not to a path.
		if index > 1 and is_component(str_byte(raw, index - 1)) then
			marked = false
		end

		if marked then
			local value = str_sub(raw, index)
			kind, prefix_len = classify(value)

			if kind then return index, kind, value, prefix_len end
		end
	end

	return nil, nil, nil, 0
end

--- Normalize the forms `vim.ui.open` would otherwise expand incorrectly.
---
--- @param value string
--- @param kind string
--- @return string
local function normalize(value, kind)
	if kind == "tilde_user" then
		local separator = str_find(value, "[/\\]", 2)
		if separator then
			local user = str_sub(value, 2, separator - 1)
			local ok, home = pcall(vim.fn.expand, "~" .. user)

			if ok and home ~= "" and home ~= "~" .. user then
				return home .. str_sub(value, separator)
			end
		end
	elseif kind == "env" then
		value = str_gsub(value, ENV_BRACED_PATTERN, function(name)
			return vim.env[name] or "${" .. name .. "}"
		end)

		value = str_gsub(value, ENV_DOLLAR_PATTERN, function(name)
			return vim.env[name] or ("$" .. name)
		end)

		value = str_gsub(value, ENV_PERCENT_PATTERN, function(name)
			return vim.env[name] or ("%" .. name .. "%")
		end)
	end

	return value
end

--- Emit one link if the candidate is a valid path.
---
--- @param links table|nil
--- @param count integer
--- @param col integer 0-based link start
--- @param kind string
--- @param value string
--- @param prefix_len integer
--- @return table|nil links
--- @return integer count
local function add_link(links, count, col, kind, value, prefix_len)
	value = trim_punctuation(value)
	if not is_valid_path(value, kind, prefix_len) then return links, count end

	links = links or {}
	count = count + 1

	links[count] = {
		col_start = col,
		col_end = col + #value,
		url = normalize(value, kind),
	}

	return links, count
end

--- @type url-open.Parser
return {
	parse = function(_, line)
		local links, count = nil, 0
		local skip, skip_count = tag_spans(line)

		-- Quoted paths may contain spaces, so they are handled before the
		-- whitespace token pass and their tokens are skipped afterwards.
		local init = 1

		while true do
			local start_pos, end_pos, inner = str_find(line, QUOTED_PATTERN, init)
			if not start_pos then break end

			init = end_pos + 1

			if not intersects_spans(skip, skip_count, start_pos, end_pos) then
				local path_start, kind, value, prefix_len = find_path(inner)
				if path_start == 1 then
					--- @cast kind string
					--- @cast value string
					local before = count

					links, count = add_link(links, count, start_pos, kind, value, prefix_len)

					if count > before then
						skip_count = skip_count + 1
						skip[skip_count] = { start_pos, end_pos }
					end
				end
			end
		end

		-- Token scan with a moving pointer through sorted skip spans.
		if skip_count > 1 then
			tbl_sort(skip, function(a, b) return a[1] < b[1] end)
		end

		init = 1
		local skip_index = 1

		while true do
			local start_pos, end_pos = str_find(line, TOKEN_PATTERN, init)
			if not start_pos then break end

			init = end_pos + 1

			-- Discard spans that end before this token.
			while skip_index <= skip_count and skip[skip_index][2] < start_pos do
				skip_index = skip_index + 1
			end

			-- Only the current span can overlap this token.
			local overlaps = skip_index <= skip_count
				and start_pos <= skip[skip_index][2]
				and end_pos >= skip[skip_index][1]

			if not overlaps then
				local raw = str_sub(line, start_pos, end_pos)
				local path_start, kind, value, prefix_len = find_path(raw)

				if path_start then
					--- @cast kind string
					--- @cast value string
					links, count = add_link(
						links,
						count,
						start_pos + path_start - 2,
						kind,
						value,
						prefix_len
					)
				end
			end
		end

		return links
	end,
}
