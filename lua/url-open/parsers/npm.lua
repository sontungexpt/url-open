--- npm package names in package.json dependency sections.

local api = vim.api
local str_find, str_match = string.find, string.match

local shared = require("url-open.parsers.shared.util")
local buffer_scan = shared.create_buffer_scan()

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


--- Scan the whole buffer once and record which rows sit directly inside a
--- dependency section (`{ "dependencies": { <here> } }`, brace depth 2).
---
--- Parsing a row then costs one table lookup instead of a rescan from the top
--- of the file for every parsed line.
---
--- @param bufnr integer
--- @return table<integer, true> rows keyed by 1-based row
local function dependency_rows(bufnr)
	return buffer_scan(bufnr, function()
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

		return rows
	end)
end

--- @type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		-- Cheap line shape check first; most lines are not `"name"` entries.
		local pos, name = str_match(line, ENTRY_PATTERN)
		if not pos then return nil end

		if not dependency_rows(bufnr)[row + 1] then return nil end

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
