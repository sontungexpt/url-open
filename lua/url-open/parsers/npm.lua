--- npm parser: finds package names in `package.json` dependency sections.
---
--- Supported formats (examples):
---   "dependencies": {
---     "react": "^18.0.0",
---     "@types/node": "^20.0.0"
---   }
---   "devDependencies": { "vitest": "^2.0.0" }
---   "peerDependencies": { "react-dom": "^18.0.0" }
---   "optionalDependencies": { "fsevents": "^2.3.3" }
---   "overrides": { "lodash": "4.17.21" }
---
--- Behavior:
---   - Scans only dependency-related sections (including nested `overrides`).
---   - Uses the JSON property key as the package name.
---   - Returns npm package URLs.
---
--- API:
---   parse(parser, line, bufnr, row) -> url-open.Link[]|nil
---
--- @module 'url-open.parsers.npm'

local api = vim.api

local str_byte, str_sub = string.byte, string.sub
local str_find, str_match = string.find, string.match

local shared = require("url-open.parsers.shared")
local buffer_scan = shared.create_buffer_scan()
local is_ascii_space = shared.is_ascii_space
local skip_space = shared.skip_space

local BYTE = shared.BYTE
local NPM_URL = "https://www.npmjs.com/package/"

local DEPENDENCY_SECTIONS = {
	dependencies = true,
	devDependencies = true,
	peerDependencies = true,
	optionalDependencies = true,
	overrides = true,
}

--- Basic npm package-name validation (enough to avoid obvious false positives).
---@param name string Package name from JSON key
---@return boolean ok True when name looks valid
local function is_package_name(name)
	if name == "." or name == ".." then return false end
	-- Scoped: @scope/name | Unscoped: name
	if str_byte(name, 1) == BYTE.AT then
		return str_match(name, "^@[%w%-%._]+/[%w%-%._]+$") ~= nil
	end
	return str_match(name, "^[%w%-%._]+$") ~= nil
end

--- Build row -> links index for dependency keys in the buffer.
---@param bufnr integer Buffer handle
---@return table<integer, url-open.Link[]> links_by_row Map of row -> link list
local function build_dependency_links(bufnr)
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local links_by_row = {}
	local depth = 0
	local section, section_depth, pending_section

	for row = 0, #lines - 1 do
		local line = lines[row + 1]
		local len = #line
		local pos = 1

		while pos <= len do
			local b = str_byte(line, pos)

			if pending_section then
				-- After `"dependencies":` wait for its `{` (may be on next line).
				if b == BYTE.OPEN_BRACE then
					depth = depth + 1
					section, section_depth, pending_section = pending_section, depth, nil
				elseif not (is_ascii_space(b) or b == BYTE.COLON) then
					pending_section = nil
				end
				pos = pos + 1

			elseif b == BYTE.DOUBLE_QUOTE then
				local close, next_pos = shared.find_quote_end(line, pos, BYTE.BACKSLASH)
				if not close then break end
				--- @cast next_pos integer

				local colon_pos = skip_space(line, next_pos)
				if str_byte(line, colon_pos) == BYTE.COLON then
					local name = str_sub(line, pos + 1, close - 1)

					if depth == 1 and DEPENDENCY_SECTIONS[name] then
						local value_pos = skip_space(line, colon_pos + 1)
						local vb = str_byte(line, value_pos)
						if vb == BYTE.OPEN_BRACE or value_pos > len then
							pending_section = name
						end
					elseif section
						and (depth == section_depth or (section == "overrides" and depth > section_depth))
						and is_package_name(name)
					then
						local row_links = links_by_row[row] or {}
						links_by_row[row] = row_links
						row_links[#row_links + 1] = {
							col_start = pos,
							col_end = close - 1,
							target = NPM_URL .. name,
							kind = "url",
						}
					end
				end
				pos = next_pos

			elseif b == BYTE.OPEN_BRACE or b == BYTE.OPEN_SQUARE then
				depth = depth + 1
				pos = pos + 1

			elseif b == BYTE.CLOSE_BRACE or b == BYTE.CLOSE_SQUARE then
				if section and depth == section_depth then section, section_depth = nil, nil end
				if depth > 0 then depth = depth - 1 end
				pos = pos + 1

			else
				pos = pos + 1
			end
		end
	end

	return links_by_row
end

---@type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		-- Fast gate: dependency entries look like `"name": ...`
		if not str_find(line, '"%s*:') then return nil end
		return buffer_scan(bufnr, build_dependency_links)[row]
	end,
}
