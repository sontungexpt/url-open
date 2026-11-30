--- PHP package names in composer.json dependency sections.

local api = vim.api
local str_byte, str_find, str_match = string.byte, string.find, string.match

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

--- Per-buffer section state, valid while `changedtick` is unchanged.
--- Arrays are keyed by 1-based row and describe the state before that row.
--- @type table<integer, { tick: integer, sections: table<integer, string|nil>, depths: table<integer, integer>, section_depths: table<integer, integer|nil> }>
local scans = {}

local cleanup_registered = false

--- Forget a buffer's scan when the buffer is wiped.
local function ensure_scan_cleanup()
	if cleanup_registered then return end
	cleanup_registered = true

	api.nvim_create_autocmd("BufWipeout", {
		group = api.nvim_create_augroup("url-open-composer-scans", { clear = true }),
		callback = function(args)
			scans[args.buf] = nil
		end,
	})
end

--- Scan the buffer once and record the section state before every row.
--- A section header only affects later rows, so each row is stamped before
--- its own text is processed.
---
--- @param bufnr integer
--- @return table<integer, string|nil> sections
--- @return table<integer, integer> depths
--- @return table<integer, integer|nil> section_depths
local function dependency_state(bufnr)
	local tick = api.nvim_buf_get_changedtick(bufnr)
	local scan = scans[bufnr]
	if scan and scan.tick == tick then
		return scan.sections, scan.depths, scan.section_depths
	end

	ensure_scan_cleanup()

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

	scans[bufnr] = {
		tick = tick,
		sections = sections,
		depths = depths,
		section_depths = section_depths,
	}
	return sections, depths, section_depths
end

--- @type url-open.Parser
return {
	parse = function (_, line, bufnr, row)
		local sections, depths, section_depths = dependency_state(bufnr)
		local section = sections[row + 1]
		local depth = depths[row + 1]
		local section_depth = section_depths[row + 1]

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
