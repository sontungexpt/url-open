--- PHP package names in composer.json dependency sections.

local api = vim.api
local str_byte, str_find, str_match = string.byte, string.find, string.match

local shared = require("url-open.parsers.shared.util")
local buffer_scan = shared.create_buffer_scan()

local PACKAGIST_URL = "https://packagist.org/packages/"

local ENTRY_PATTERN = '^%s*"()([%w%-%._/]+)"'
local SECTION_PATTERN = '"([%w_%-]+)"%s*:%s*{'

local DEPENDENCY_SECTIONS = {
	require = true,
	["require-dev"] = true,
}

--- Count braces without building throwaway strings.
local function braces(line)
	local open, close = 0, 0

	for index = 1, #line do
		local byte = str_byte(line, index)
		if byte == 123 then
			open = open + 1
		elseif byte == 125 then
			close = close + 1
		end
	end

	return open, close
end

--- Scan the buffer once and record the section state before every row.
--- A section header only affects later rows, so each row is stamped before
--- its own text is processed.
---
--- @param bufnr integer
--- @return { sections: table<integer, string|nil>, depths: table<integer, integer>, section_depths: table<integer, integer|nil> }
local function dependency_state(bufnr)
	return buffer_scan(bufnr, function()
		local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
		local sections, depths, section_depths = {}, {}, {}
		local section, depth, section_depth = nil, 0, nil

		for index = 1, #lines do
			sections[index] = section
			depths[index] = depth
			section_depths[index] = section_depth

			local line = lines[index]
			if not section and depth == 1 then
				local name = str_match(line, SECTION_PATTERN)
				if name and DEPENDENCY_SECTIONS[name] then
					section = name
					section_depth = depth
				end
			end

			local open, close = braces(line)
			depth = depth + open - close
			if section and depth <= section_depth then section = nil end
		end

		return { sections = sections, depths = depths, section_depths = section_depths }
	end)
end

--- @type url-open.Parser
return {
	parse = function (_, line, bufnr, row)
		local scan = dependency_state(bufnr)
		local section = scan.sections[row + 1]
		local depth = scan.depths[row + 1]
		local section_depth = scan.section_depths[row + 1]

		if not section or depth ~= section_depth + 1 then return nil end

		local _, _, pos, name = str_find(line, ENTRY_PATTERN)
		if not pos or not str_find(name, "/", 1, true) then return nil end

		local col = pos - 1
		return {
			{
				col_start = col,
				col_end = col + #name,
				url = PACKAGIST_URL .. name,
			},
		}
	end,
}
