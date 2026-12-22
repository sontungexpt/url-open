--- Cargo parser: finds crate dependency names in `Cargo.toml`.
---
--- Supported formats (examples):
---   [dependencies]
---   serde = "1"
---   serde_json = { version = "1" }
---   my-crate.workspace = true
---
---   [dev-dependencies]
---   tokio = { version = "1", features = ["full"] }
---
---   [target.'cfg(unix)'.dependencies]
---   nix = "0.28"
---
---   [dependencies.serde]
---   version = "1"
---
--- Behavior:
---   - Recognizes dependency keys in dependencies/dev-dependencies/build-dependencies,
---     workspace.dependencies, and target.*.dependencies sections (including table forms).
---   - Supports bare, quoted, and dotted TOML keys.
---   - Uses same-line `package = "..."` alias when present; otherwise uses the key name.
---   - Skips obvious same-line `path`/`git` deps (when no package alias) to avoid wrong crates.io links.
---   - Returns crates.io URLs.
---
--- API:
---   parse(parser, line, bufnr, row) -> url-open.Link[]|nil
---
--- @module 'url-open.parsers.cargo'

local api = vim.api
local str_byte, str_sub = string.byte, string.sub
local str_find, str_match = string.find, string.match

local shared = require("url-open.parsers.shared")
local buffer_scan = shared.create_buffer_scan()
local find_quote_end = shared.find_quote_end
local is_ascii_alnum = shared.is_ascii_alnum
local row_in_ranges = shared.row_in_ranges
local skip_horizontal_space = shared.skip_horizontal_space

local BYTE = shared.BYTE

local CRATE_URL = "https://crates.io/crates/"
local MAX_CRATE_NAME_LEN = 64

local DEPENDENCY_SECTIONS = {
	dependencies = true,
	["dev-dependencies"] = true,
	["build-dependencies"] = true,
}

--- True if `byte` is allowed in an unquoted TOML key (`A-Z a-z 0-9 _ -`).
---@param byte integer|nil Byte value
---@return boolean ok True when byte is valid in an unquoted TOML key
local function is_bare_key_byte(byte)
	return is_ascii_alnum(byte) or byte == BYTE.HYPHEN or byte == BYTE.UNDERSCORE
end

--- Find the closing quote of a TOML key.
--- Double quotes may use backslash escapes; single quotes do not.
---@param text string Source line/text
---@param open integer 1-based index of opening quote
---@return integer|nil close 1-based index of closing quote
---@return integer|nil next_pos 1-based index after closing quote
local function toml_quote_end(text, open)
	local escape = str_byte(text, open) == BYTE.DOUBLE_QUOTE and BYTE.BACKSLASH or nil
	return find_quote_end(text, open, escape)
end

--- Parse one TOML key piece (bare key or quoted key).
---
--- Example:
---   serde        -> "serde"
---   "serde-json" -> "serde-json"
---
---@param text string Source line/text
---@param pos integer 1-based parse position
---@return string|nil key Key text (without quotes)
---@return integer|nil key_start 1-based start of key text
---@return integer|nil next_pos 1-based position after this key piece
local function parse_key_component(text, pos)
	local quote = str_byte(text, pos)
	if quote == BYTE.DOUBLE_QUOTE or quote == BYTE.SINGLE_QUOTE then
		local close, next_pos = toml_quote_end(text, pos)
		if not close then return nil end
		return str_sub(text, pos + 1, close - 1), pos + 1, next_pos
	end

	local start = pos
	while is_bare_key_byte(str_byte(text, pos)) do
		pos = pos + 1
	end
	if pos == start then return nil end
	return str_sub(text, start, pos - 1), start, pos
end

--- Parse a dotted TOML key path (e.g. `workspace.dependencies`).
---
--- The whole string must be a valid key path (spaces allowed).
---
---@param text string Dotted key text
---@return string[]|nil keys Key parts in order
---@return integer[]|nil starts 1-based start position for each key part
local function parse_key_path(text)
	local keys, starts = {}, {}
	local pos = skip_horizontal_space(text, 1)
	local len = #text

	while true do
		local key, key_start, next_pos = parse_key_component(text, pos)
		if not key then return nil end
		---@cast key_start integer
		---@cast next_pos integer

		keys[#keys + 1] = key
		starts[#starts + 1] = key_start
		pos = skip_horizontal_space(text, next_pos)

		local b = str_byte(text, pos)
		if b == BYTE.DOT then
			pos = skip_horizontal_space(text, pos + 1)
		elseif pos > len then
			return keys, starts
		else
			return nil -- unexpected trailing text
		end
	end
end

--- Parse a TOML table header line.
---
--- Examples:
---   [dependencies]
---   [workspace.dependencies]
---   [[bin]]  (array-of-tables)
---
---@param line string Source line
---@return string[]|nil keys Parsed header key path
---@return integer|nil content_start 1-based position right after `[` or `[[`
---@return boolean|nil is_array True for `[[...]]`
---@return integer[]|nil starts 1-based key starts (relative to header content)
local function parse_table_header(line)
	local pos = skip_horizontal_space(line, 1)
	if str_byte(line, pos) ~= BYTE.OPEN_SQUARE then return nil end

	local is_array = str_byte(line, pos + 1) == BYTE.OPEN_SQUARE
	local content_start = pos + (is_array and 2 or 1)
	local index = content_start
	local len = #line
	local close_pos

	-- Find the closing `]` / `]]` while skipping quoted keys.
	while index <= len do
		local byte = str_byte(line, index)
		if byte == BYTE.DOUBLE_QUOTE or byte == BYTE.SINGLE_QUOTE then
			local _, next_pos = toml_quote_end(line, index)
			if not next_pos then return nil end
			index = next_pos
		elseif byte == BYTE.CLOSE_SQUARE then
			close_pos = index
			if is_array then
				if str_byte(line, index + 1) ~= BYTE.CLOSE_SQUARE then return nil end
				index = index + 2
			else
				index = index + 1
			end
			break
		else
			index = index + 1
		end
	end

	if not close_pos then return nil end

	-- Allow only whitespace/comment after the header.
	index = skip_horizontal_space(line, index)
	local trailing = str_byte(line, index)
	if trailing ~= nil and trailing ~= BYTE.HASH then return nil end

	local keys, starts = parse_key_path(str_sub(line, content_start, close_pos - 1))
	if not keys then return nil end
	return keys, content_start, is_array, starts
end

--- True when a TOML table path is a Cargo dependency list table.
---
--- Accepted:
---   [dependencies]
---   [workspace.dependencies]
---   [target.<...>.dependencies]
---
---@param keys string[] Header key path parts
---@param count integer Number of parts to check
---@return boolean ok True when path is a dependency table
local function is_dependency_table(keys, count)
	if count == 1 then return DEPENDENCY_SECTIONS[keys[1]] == true end
	if count == 2 then return keys[1] == "workspace" and keys[2] == "dependencies" end
	return count == 3 and keys[1] == "target" and keys[2] ~= "" and DEPENDENCY_SECTIONS[keys[3]] == true
end

--- Basic Cargo crate-name check (used to avoid false positives).
---@param name string Candidate crate name
---@return boolean ok True when name looks like a crate name
local function is_crate_name(name)
	return #name > 0
		and #name <= MAX_CRATE_NAME_LEN
		and str_match(name, "^[%a][%w%-_]*$") ~= nil
end

--- Get same-line package alias from inline table/value, if present.
---
--- Example:
---   foo = { package = "real-name", version = "1" }  -> "real-name"
---
---@param line string Source line
---@return string|nil crate_name Alias package name, or nil when none
local function package_alias(line)
	local name = str_match(line, 'package%s*=%s*"([%a][%w%-_]*)"')
		or str_match(line, "package%s*=%s*'([%a][%w%-_]*)'")
	if name and #name <= MAX_CRATE_NAME_LEN then
		return name
	end
end

--- Get crate name from a detailed dependency table header.
---
--- Example:
---   [dependencies.serde] -> ("serde", start)
---   [target.'cfg(unix)'.dependencies.nix] -> ("nix", start)
---
---@param keys string[] Header key path parts
---@param starts integer[] 1-based start positions for key parts
---@return string|nil name Crate name
---@return integer|nil name_start 1-based key start in header content
local function dependency_table_name(keys, starts)
	local count = #keys
	if count < 2 or not is_dependency_table(keys, count - 1) then return nil end

	local name = keys[count]
	if not is_crate_name(name) then return nil end
	return name, starts[count]
end

--- Parse a dependency assignment line and return the dependency key.
---
--- Examples:
---   serde = "1"
---   serde.workspace = true
---   "serde" = { version = "1" }
---
--- We return only the first key part (`serde`) as the crate key.
---
---@param line string Source line
---@return string|nil key Dependency key (crate key)
---@return integer|nil key_start 1-based key start in line
local function parse_dependency_key(line)
	local pos = skip_horizontal_space(line, 1)
	local key, key_start, next_pos = parse_key_component(line, pos)
	if not key or not is_crate_name(key) then return nil end
	---@cast key_start integer
	---@cast next_pos integer

	pos = skip_horizontal_space(line, next_pos)
	-- Allow dotted keys like `serde.workspace = true`.
	while str_byte(line, pos) == BYTE.DOT do
		pos = skip_horizontal_space(line, pos + 1)
		local component, _, after = parse_key_component(line, pos)
		if not component then return nil end
		---@cast after integer
		pos = skip_horizontal_space(line, after)
	end

	-- Must be an assignment (`=`), not just a key.
	if str_byte(line, pos) ~= BYTE.EQUALS then return nil end
	return key, key_start
end

--- Build row ranges where direct dependency assignments are valid.
---
--- Returned format is a flat list of half-open ranges:
---   { start_row1, end_row1, start_row2, end_row2, ... }
---
--- Example:
---   [dependencies]      <- header (not included)
---   serde = "1"         <- included
---   [package]           <- closes previous range
---
---@param bufnr integer Buffer handle
---@return integer[] ranges Flat half-open 0-based row ranges
local function build_dependency_ranges(bufnr)
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local ranges = {}
	local in_dependencies = false
	local first_row = 0

	for i = 1, #lines do
		local keys, _, is_array = parse_table_header(lines[i])
		if keys then
			-- Close previous dependency section when a new table starts.
			if in_dependencies then
				local last_row = i - 1
				if first_row < last_row then
					ranges[#ranges + 1] = first_row
					ranges[#ranges + 1] = last_row
				end
			end

			in_dependencies = not is_array and is_dependency_table(keys, #keys)
			if in_dependencies then
				first_row = i -- first possible assignment row
			end
		end
	end

	-- Close final section at end of file.
	if in_dependencies and first_row < #lines then
		ranges[#ranges + 1] = first_row
		ranges[#ranges + 1] = #lines
	end
	return ranges
end

---@type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		-- Case 1: table header like `[dependencies.serde]`
		local keys, content_start, is_array, starts = parse_table_header(line)
		if keys then
			if not is_array then
				local name, name_start = dependency_table_name(keys, starts)
				if name then
					local col = content_start + name_start - 2
					return { { col_start = col, col_end = col + #name, target = CRATE_URL .. name, kind = "url" } }
				end
			end
			return nil
		end

		-- Case 2: assignment inside a dependency section (`serde = "1"`)
		if not str_find(line, "=", 1, true) then return nil end

		local key, name_start = parse_dependency_key(line)
		if not key then return nil end
		if not row_in_ranges(buffer_scan(bufnr, build_dependency_ranges), row) then return nil end

		local name = package_alias(line)
		if not name then
			-- Path/git deps usually aren't crates.io packages.
			if str_find(line, "path%s*=") or str_find(line, "git%s*=") then return nil end
			name = key
		end

		local col = name_start - 1
		return { { col_start = col, col_end = col + #key, target = CRATE_URL .. name, kind = "url" } }
	end,
}
