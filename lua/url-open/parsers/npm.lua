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

local NPM_URL = "https://www.npmjs.com/package/"

local BYTE = shared.BYTE

local DEPENDENCY_SECTIONS = {
	dependencies = true,
	devDependencies = true,
	peerDependencies = true,
	optionalDependencies = true,
	overrides = true,
}

local PACKAGE_PATTERN = "^[%w@%-%._/]+$"

--- Whether a JSON property name is a plausible npm package name.
---@param name string
---@return boolean
local function is_package_name(name)
	return name ~= "."
		and name ~= ".."
		and str_match(name, PACKAGE_PATTERN) ~= nil
end

--- Build an index of package links by zero-based row.
---
--- Only direct properties inside dependency sections are indexed.
--- Nested package properties inside `overrides` are also supported.
---@param bufnr integer
---@return table<integer, url-open.Link[]>
local function build_dependency_links(bufnr)
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local links_by_row = {}

	local depth = 0
	local section
	local section_depth
	local pending_section

	---@param row integer
	---@param col_start integer
	---@param col_end integer
	---@param name string
	local function add(row, col_start, col_end, name)
		local links = links_by_row[row]

		if not links then
			links = {}
			links_by_row[row] = links
		end

		links[#links + 1] = {
			col_start = col_start,
			col_end = col_end,
			target = NPM_URL .. name,
			kind = "url",
		}
	end

	for row = 0, #lines - 1 do
		local line = lines[row + 1]
		local len = #line
		local pos = 1

		while pos <= len do
			local byte = str_byte(line, pos)

			-- A dependency section can start after its root-level key and
			-- colon, including when the opening brace is on the next line.
			if pending_section then
				if is_ascii_space(byte) or byte == BYTE.COLON then
					pos = pos + 1

				elseif byte == BYTE.OPEN_BRACE then
					depth = depth + 1
					section = pending_section
					section_depth = depth
					pending_section = nil
					pos = pos + 1

				else
					pending_section = nil
				end

			elseif byte == BYTE.DOUBLE_QUOTE then
				local close, next_pos = shared.find_quote_end(line, pos, BYTE.BACKSLASH)
				if not close then break end

				-- Only JSON strings followed by a colon are property keys.
				local colon_pos = skip_space(line, next_pos)

			if str_byte(line, colon_pos) == BYTE.COLON then
					local name = str_sub(line, pos + 1, close - 1)

					if depth == 1 then
						-- Only dependency sections at the root JSON object.
						if DEPENDENCY_SECTIONS[name] then
							local value_pos = skip_space(line, colon_pos + 1)

							-- Set immediately when possible. Otherwise the
							-- opening brace may follow on the next line.
							if str_byte(line, value_pos) == BYTE.OPEN_BRACE then
								pending_section = name
							elseif value_pos > len then
								pending_section = name
							end
						end

					elseif section and (
						depth == section_depth
						or (section == "overrides" and depth > section_depth)
					) then
						-- The package name is the property key, not its version.
						if is_package_name(name) then
							add(row, pos, close - 1, name)
						end
					end
				end

				pos = next_pos

			elseif byte == BYTE.OPEN_BRACE then
				depth = depth + 1
				pos = pos + 1

			elseif byte == BYTE.CLOSE_BRACE then
				-- Leaving the dependency object ends its context.
				if section and depth == section_depth then
					section = nil
					section_depth = nil
				end

				if depth > 0 then
					depth = depth - 1
				end

				pos = pos + 1

			else
				pos = pos + 1
			end
		end
	end

	return links_by_row
end

--- Scan once per buffer revision and return links for the requested row.
---@type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		-- A package property must contain both a quoted key and a colon.
		-- Avoid checking changedtick or building the index on unrelated rows.
		if not str_find(line, '"%s*:') then
			return nil
		end

		return buffer_scan(bufnr, build_dependency_links)[row]
	end,
}
