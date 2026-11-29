--- npm package names in package.json dependency sections.

local api = vim.api
local type, list_contains = type, vim.list_contains
local str_find = string.find

local shared = require("url-open.parsers.shared.util")
local make_decoration = shared.make_decoration

local NPM_URL = "https://www.npmjs.com/package/"

local ENTRY_PATTERN = '^%s*"()([%w@%-%._/]+)"'
local SECTION_PATTERN = '"([%w_%-]+)"%s*:%s*{'

local DEPENDENCY_SECTIONS = {
	dependencies = true,
	devDependencies = true,
	peerDependencies = true,
	optionalDependencies = true,
	overrides = true,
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

local function excluded(config)
	local names = config and config.excluded_names or {}
	if type(names) == "string" then names = { names } end
	return type(names) == "table" and names or {}
end

--- @type url-open.Parser
return {
	parse = function (parser, line, bufnr, row)
		local section, depth, section_depth = section_at(bufnr, row)
		if not section or depth ~= section_depth + 1 then return {} end

		local _, _, pos, name = str_find(line, ENTRY_PATTERN)
		if not pos then return {} end
		if list_contains(excluded(parser.config), name) then return {} end

		local match = { col_start = 0, value = line, pattern = ENTRY_PATTERN }
		local decor = make_decoration(match, name, pos - 1, NPM_URL .. name)
		if not decor then return {} end
		return { decor }
	end,
}
