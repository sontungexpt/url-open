--- PHP package names in composer.json dependency sections.

local api = vim.api
local str_find = string.find

local PACKAGIST_URL = "https://packagist.org/packages/"

local ENTRY_PATTERN = '^%s*"()([%w%-%._/]+)"'
local SECTION_PATTERN = '"([%w_%-]+)"%s*:%s*{'

local DEPENDENCY_SECTIONS = {
	require = true,
	["require-dev"] = true,
}

local function braces(line)
	return select(2, line:gsub("{", "")), select(2, line:gsub("}", ""))
end

local function section_at(bufnr, row)
	local depth = 0
	local section, section_depth

	for current = 0, row - 1 do
		local line = api.nvim_buf_get_lines(bufnr, current, current + 1, false)[1] or ""

		if not section and depth == 1 then
			local name = line:match(SECTION_PATTERN)
			if name and DEPENDENCY_SECTIONS[name] then
				section = name
				section_depth = depth
			end
		end

		local open, close = braces(line)
		depth = depth + open - close
		if section and depth <= section_depth then section = nil end
	end

	return section, depth, section_depth
end

--- @type url-open.Parser
return {
	parse = function (_, line, bufnr, row)
		local section, depth, section_depth = section_at(bufnr, row)
		if not section or depth ~= section_depth + 1 then return {} end

		local _, _, pos, name = str_find(line, ENTRY_PATTERN)
		if not pos or not str_find(name, "/", 1, true) then return {} end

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
