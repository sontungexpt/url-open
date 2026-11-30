--- npm package names in package.json dependency sections.

local api = vim.api
local type = type
local str_find, str_match = string.find, string.match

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

--- Shared result for rows without a link. Callers only read it.
local EMPTY = {}

--- Per-buffer scan result, valid while `changedtick` is unchanged.
--- @type table<integer, { tick: integer, rows: table<integer, true> }>
local scans = {}

local cleanup_registered = false

--- Forget a buffer's scan when the buffer is wiped.
---
--- Registered on the first scan, so the autocmd exists only once this parser
--- has actually been used.
local function ensure_scan_cleanup()
	if cleanup_registered then return end
	cleanup_registered = true

	api.nvim_create_autocmd("BufWipeout", {
		group = api.nvim_create_augroup("url-open-npm-scans", { clear = true }),
		callback = function(args) scans[args.buf] = nil end,
	})
end

--- Scan the whole buffer once and record which rows sit directly inside a
--- dependency section (`{ "dependencies": { <here> } }`, brace depth 2).
---
--- Parsing a row then costs one table lookup instead of a rescan from the top
--- of the file for every parsed line.
---
--- @param bufnr integer
--- @return table<integer, true> rows keyed by 1-based row
local function dependency_rows(bufnr)
	local tick = api.nvim_buf_get_changedtick(bufnr)
	local scan = scans[bufnr]
	if scan and scan.tick == tick then return scan.rows end

	ensure_scan_cleanup()

	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local rows = {}
	local depth = 0
	local in_section = false

	for index = 1, #lines do
		local line = lines[index]

		-- State before this line decides whether the line is an entry.
		if in_section and depth == 2 then rows[index] = true end

		-- A section can only start on a line at the top object level.
		if not in_section and depth == 1 then
			local name = str_match(line, SECTION_PATTERN)
			if name and DEPENDENCY_SECTIONS[name] then in_section = true end
		end

		-- Most lines have no braces; skip counting for them.
		if str_find(line, "[{}]") then
			for byte_index = 1, #line do
				local byte = line:byte(byte_index)
				if byte == 123 then
					depth = depth + 1
				elseif byte == 125 then
					depth = depth - 1
				end
			end

			if in_section and depth <= 1 then in_section = false end
		end
	end

	scans[bufnr] = { tick = tick, rows = rows }
	return rows
end

--- Whether `name` is listed in the parser's `excluded_names` option.
---
--- @param config table|nil
--- @param name string
--- @return boolean
local function is_excluded_name(config, name)
	local names = config and config.excluded_names
	if names == nil then return false end
	if type(names) == "string" then return names == name end
	if type(names) ~= "table" then return false end

	for index = 1, #names do
		if names[index] == name then return true end
	end

	return false
end

--- @type url-open.Parser
return {
	parse = function(parser, line, bufnr, row)
		-- Cheap line shape check first; most lines are not `"name"` entries.
		local pos, name = str_match(line, ENTRY_PATTERN)
		if not pos then return EMPTY end

		if not dependency_rows(bufnr)[row + 1] then return EMPTY end
		if is_excluded_name(parser.config, name) then return EMPTY end

		local col = pos - 1
		return {
			{
				col_start = col,
				col_end = col + #name,
				url = NPM_URL .. name,
			},
		}
	end,
}
