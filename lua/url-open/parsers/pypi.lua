--- Python package names in requirements files, pyproject.toml, and Pipfile.

local api = vim.api
local str_byte, str_find, str_match, str_sub = string.byte, string.find, string.match, string.sub

local shared = require("url-open.parsers.shared.util")
local buffer_scan = shared.create_buffer_scan()

local PYPI_URL = "https://pypi.org/project/"

local REQ_PATTERN = "^%s*()([%w][%w%-_%.]*)%s*[~<>=!;%[@]"
local REQ_END_PATTERN = "^%s*()([%w][%w%-_%.]*)%s*$"
local KEY_PATTERN = "^%s*()([%w][%w%-_%.]*)%s*="
local QUOTED_PATTERN = "[\"']()([%w][%w%-_%.]*)[~<>=!;%[@%s\"]"
local SECTION_PATTERN = "^%s*%[([^%]]+)%]"
local ARRAY_PATTERN = "dependencies%s*=%s*%["

local DOUBLE_QUOTE, SINGLE_QUOTE = 34, 39
local LBRACKET, RBRACKET = 91, 93

local SKIP = {
	python = true,
	Python = true,
	python_version = true,
	Python_version = true,
}

---@class url-open.parser.Pypi.DependencyState
---@field sections table<integer, string|nil>
---@field arrays table<integer, true>

--- @param value string
--- @param suffix string
--- @return boolean
local function ends_with(value, suffix)
	return #value >= #suffix and str_sub(value, #value - #suffix + 1) == suffix
end

local function file_kind(bufnr)
	local name = api.nvim_buf_get_name(bufnr)
	if str_find(name, "requirements", 1, true) and ends_with(name, ".txt") then return "requirements" end
	if ends_with(name, "pyproject.toml") then return "toml" end
	if ends_with(name, "Pipfile") then return "pipfile" end
end

local function dependency_section(section)
	if not section then return false end
	if section == "packages" or section == "dev-packages" then return true end
	return str_find(section, "dependencies", 1, true) ~= nil
end

--- Scan the buffer once for section headers and dependency arrays.
--- Section at a row includes that row's header; array membership is decided by
--- earlier rows, so the row is stamped before its own text is processed.
---
--- @param bufnr integer
--- @return url-open.parser.Pypi.DependencyState
local function dependency_state(bufnr)
	return buffer_scan(bufnr, function()
		local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
		local sections, arrays = {}, {}
		local section, array_active, depth = nil, false, 0

		for index = 1, #lines do
			arrays[index] = array_active or nil

			local line = lines[index]
			local found = str_match(line, SECTION_PATTERN)
			if found then section = found end
			sections[index] = section

			if not array_active and str_find(line, ARRAY_PATTERN) then
				array_active, depth = true, 1
				local open = str_find(line, "[", 1, true)
				line = str_sub(line, open + 1)
			end

			if array_active then
				local len = #line
				local byte_index = 1

				while byte_index <= len do
					local byte = str_byte(line, byte_index)

					if byte == DOUBLE_QUOTE or byte == SINGLE_QUOTE then
						local _, next_pos = shared.find_quote_end(line, byte_index)

						if not next_pos then break end

						byte_index = next_pos

					elseif byte == LBRACKET then
						depth = depth + 1
						byte_index = byte_index + 1

					elseif byte == RBRACKET then
						depth = depth - 1

						if depth <= 0 then
							array_active = false
							break
						end

						byte_index = byte_index + 1

					else
						byte_index = byte_index + 1
					end
				end
			end
		end

		return { sections = sections, arrays = arrays }
	end)
end

local function add_link(links, count, pos, name)
	if not pos or name == "" or SKIP[name] then return count end
	count = count + 1
	links[count] = {
		col_start = pos - 1,
		col_end = pos - 1 + #name,
		url = PYPI_URL .. name .. "/",
	}
	return count
end

--- @type url-open.Parser
return {
	parse = function (_, line, bufnr, row)
		local kind = file_kind(bufnr)
		if not kind then return nil end

		local links, count = {}, 0

		if kind == "requirements" then
			local _, _, pos, name = str_find(line, REQ_PATTERN)
			if not pos then
				_, _, pos, name = str_find(line, REQ_END_PATTERN)
			end
			count = add_link(links, count, pos, name)
			if count == 0 then return nil end
			return links
		end

		local scan = dependency_state(bufnr)

		if dependency_section(scan.sections[row + 1]) then
			local _, _, pos, name = str_find(line, KEY_PATTERN)
			count = add_link(links, count, pos, name)
		end

		if kind == "toml" and (str_find(line, ARRAY_PATTERN) or scan.arrays[row + 1]) then
			local init = 1
			while true do
				local start_pos, end_pos, pos, name = str_find(line, QUOTED_PATTERN, init)
				if not start_pos then break end
				count = add_link(links, count, pos, name)
				init = end_pos + 1
			end
		end

		if count == 0 then return nil end
		return links
	end,
}
