--- PyPI parser: finds Python package names in dependency files.
---
--- Supported files / formats (examples):
---   1. requirements*.txt
---      requests
---      requests>=2.31
---      requests[security]>=2.31
---
---   2. pyproject.toml
---      [project] dependencies = ["requests>=2.31", "flask>=3.0"]
---      [tool.poetry.dependencies] requests = "^2.31"
---      [tool.poetry.group.dev.dependencies] pytest = "^8.0"
---
---   3. Pipfile
---      [packages] requests = "*"
---      [dev-packages] pytest = "*"
---
--- Behavior:
---   - Detects package names (not versions/extras/markers).
---   - Supports multiline dependency arrays in pyproject.toml.
---   - Skips Python itself (`python`, `python_version`).
---   - Returns PyPI project URLs.
---
--- API:
---   parse(parser, line, bufnr, row) -> url-open.Link[]|nil
---
--- @module 'url-open.parsers.pypi'

local api = vim.api
local str_byte, str_find, str_match, str_sub = string.byte, string.find, string.match, string.sub
local str_lower = string.lower

local shared = require("url-open.parsers.shared")
local buffer_scan = shared.create_buffer_scan()
local find_quote_end = shared.find_quote_end
local skip_space = shared.skip_space
local BYTE = shared.BYTE

local PYPI_URL = "https://pypi.org/project/"

-- Distribution name, then specifier/start of extras/marker/url, or end-of-line.
local REQ_PATTERN = "^%s*()([%w][%w%-_%.]*)%s*[~<>=!;%[@]"
local REQ_END_PATTERN = "^%s*()([%w][%w%-_%.]*)%s*$"
local KEY_PATTERN = '^%s*()([%w][%w%-_%.]*)%s*='
local QUOTED_KEY_PATTERN = '^%s*(["\'])()([%w][%w%-_%.]*)%1%s*='
local SECTION_PATTERN = "^%s*%[([^%]]+)%]"

---@type table<string, true>
local SKIP_NAMES = { python = true, python_version = true }

--- Detect supported file kind by buffer name.
---@param bufnr integer Buffer handle
---@return "toml"|"pipfile"|"requirements"|nil kind
local function file_kind(bufnr)
	local name = str_lower(api.nvim_buf_get_name(bufnr))
	if str_sub(name, -14) == "pyproject.toml" then return "toml" end
	if str_sub(name, -7) == "pipfile" then return "pipfile" end
	if str_sub(name, -4) == ".txt" and str_find(name, "requirements", 1, true) then return "requirements" end
end

--- Whether a TOML/Pipfile section contains dependency declarations.
---@param section string|nil Section name
---@return boolean ok
local function is_dependency_section(section)
	return section == "packages"
		or section == "dev-packages"
		or (section ~= nil and str_find(section, "dependencies", 1, true) ~= nil)
end

--- Find `dependencies = [` on a line (outside strings/comments).
---@param line string Source line
---@return integer|nil open 1-based index of `[`
local function find_dependency_array_open(line)
	local i, len = 1, #line
	while i <= len do
		local b = str_byte(line, i)
		if b == BYTE.HASH then
			return nil
		elseif b == BYTE.DOUBLE_QUOTE or b == BYTE.SINGLE_QUOTE then
			local esc = b == BYTE.DOUBLE_QUOTE and BYTE.BACKSLASH or nil
			local _, next_pos = find_quote_end(line, i, esc)
			if not next_pos then return nil end
			i = next_pos
		elseif b == 100 --[[d]] and str_sub(line, i, i + 11) == "dependencies" then
			local pos = skip_space(line, i + 12)
			if str_byte(line, pos) == BYTE.EQUALS then
				pos = skip_space(line, pos + 1)
				if str_byte(line, pos) == BYTE.OPEN_SQUARE then return pos end
			end
			i = i + 12
		else
			i = i + 1
		end
	end
end

--- Scan one line inside a TOML dependency array (tracks nested `[]`).
---@param line string Source line
---@param pos integer 1-based start position
---@param depth integer Current array depth
---@return boolean active True if still inside array
---@return integer depth New depth
local function scan_array_line(line, pos, depth)
	local len = #line
	while pos <= len do
		local b = str_byte(line, pos)
		if b == BYTE.HASH then
			break
		elseif b == BYTE.DOUBLE_QUOTE or b == BYTE.SINGLE_QUOTE then
			local esc = b == BYTE.DOUBLE_QUOTE and BYTE.BACKSLASH or nil
			local _, next_pos = find_quote_end(line, pos, esc)
			if not next_pos then break end
			pos = next_pos
		elseif b == BYTE.OPEN_SQUARE then
			depth = depth + 1
			pos = pos + 1
		elseif b == BYTE.CLOSE_SQUARE then
			depth = depth - 1
			if depth == 0 then return false, 0 end
			pos = pos + 1
		else
			pos = pos + 1
		end
	end
	return depth > 0, depth
end

---@class url-open.parser.Pypi.DependencyState
---@field sections table<integer, string|nil>
---@field arrays table<integer, true|nil>

--- Build cached section/array membership for the buffer.
---@param bufnr integer Buffer handle
---@return url-open.parser.Pypi.DependencyState state
local function build_dependency_state(bufnr)
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local sections, arrays = {}, {}
	local section
	local in_array, depth = false, 0

	for i = 1, #lines do
		local line = lines[i]
		if not in_array then
			local found = str_match(line, SECTION_PATTERN)
			if found then section = found end
		end
		sections[i] = section

		if in_array then
			arrays[i] = true
			in_array, depth = scan_array_line(line, 1, depth)
		else
			local open = find_dependency_array_open(line)
			if open then
				arrays[i] = true
				in_array, depth = scan_array_line(line, open + 1, 1)
			end
		end
	end

	return { sections = sections, arrays = arrays }
end

--- Extract package name from a requirement string.
---@param value string Requirement value
---@return integer|nil pos 1-based byte position in `value`
---@return string|nil name Package name
local function requirement_name(value)
	local _, _, pos, name = str_find(value, REQ_PATTERN)
	if not pos then _, _, pos, name = str_find(value, REQ_END_PATTERN) end
	return pos, name
end

--- Extract package key from a TOML/Pipfile assignment line.
---@param line string Source line
---@return integer|nil pos 1-based byte position in line
---@return string|nil name Package name
local function dependency_key(line)
	local _, _, pos, name = str_find(line, KEY_PATTERN)
	if not pos then _, _, pos, name = str_find(line, QUOTED_KEY_PATTERN) end
	return pos, name
end

--- Append a PyPI link when name is valid.
---@param links url-open.Link[] Output list
---@param pos integer|nil 1-based name start
---@param name string|nil Package name
local function add_link(links, pos, name)
	if not pos or not name or SKIP_NAMES[str_lower(name)] then return end
	local col_start = pos - 1
	links[#links + 1] = { col_start = col_start, col_end = col_start + #name, target = PYPI_URL .. name .. "/", kind = "url" }
end

--- Extract quoted requirement strings from a dependency-array line.
---@param line string Source line
---@param links url-open.Link[] Output list
local function parse_dependency_array(line, links)
	local i, len = 1, #line
	while i <= len do
		local b = str_byte(line, i)
		if b == BYTE.HASH then
			break
		elseif b == BYTE.DOUBLE_QUOTE or b == BYTE.SINGLE_QUOTE then
			local esc = b == BYTE.DOUBLE_QUOTE and BYTE.BACKSLASH or nil
			local close, next_pos = find_quote_end(line, i, esc)
			if not close then break end
			local value = str_sub(line, i + 1, close - 1)
			local pos, name = requirement_name(value)
			if pos then add_link(links, i + pos, name) end
			i = next_pos
		else
			i = i + 1
		end
	end
end

---@type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		local kind = file_kind(bufnr)
		if not kind then return nil end

		local links = {}

		if kind == "requirements" then
			local pos, name = requirement_name(line)
			add_link(links, pos, name)
		else
			local state = buffer_scan(bufnr, build_dependency_state)
			local row_index = row + 1

			if is_dependency_section(state.sections[row_index]) then
				local pos, name = dependency_key(line)
				add_link(links, pos, name)
			end
			if kind == "toml" and state.arrays[row_index] then
				parse_dependency_array(line, links)
			end
		end

		return links[1] and links or nil
	end,
}
