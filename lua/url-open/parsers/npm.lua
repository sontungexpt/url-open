--- npm package names in package.json dependency sections.

local api = vim.api
local str_byte, str_sub = string.byte, string.sub
local str_find, str_match = string.find, string.match

local buffer_scan = require("url-open.parsers.shared.util").create_buffer_scan()

local NPM_URL = "https://www.npmjs.com/package/"

local DOUBLE_QUOTE, BACKSLASH = 34, 92
local OPEN_BRACE, CLOSE_BRACE = 123, 125
local COLON = 58
local SPACE, TAB, CR = 32, 9, 13

local DEPENDENCY_SECTIONS = {
	dependencies = true,
	devDependencies = true,
	peerDependencies = true,
	optionalDependencies = true,
	overrides = true,
}

local PACKAGE_PATTERN = "^[%w@%-%._/]+$"

--- Skip JSON whitespace.
---@param line string
---@param pos integer
---@return integer
local function skip_space(line, pos)
	while true do
		local byte = str_byte(line, pos)

		if byte ~= SPACE and byte ~= TAB and byte ~= CR then
			break
		end

		pos = pos + 1
	end

	return pos
end

--- Find the closing quote of a JSON string.
---
--- Escaped quotes and backslashes are skipped without interpreting them
--- as string delimiters.
---@param line string
---@param open integer
---@return integer|nil close
---@return integer|nil next_pos
local function find_string_end(line, open)
	local pos = open + 1
	local len = #line

	while pos <= len do
		local byte = str_byte(line, pos)

		if byte == BACKSLASH then
			pos = pos + 2
		elseif byte == DOUBLE_QUOTE then
			return pos, pos + 1
		else
			pos = pos + 1
		end
	end
end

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
			url = NPM_URL .. name,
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
				if byte == SPACE or byte == TAB or byte == CR or byte == COLON then
					pos = pos + 1

				elseif byte == OPEN_BRACE then
					depth = depth + 1
					section = pending_section
					section_depth = depth
					pending_section = nil
					pos = pos + 1

				else
					pending_section = nil
				end

			elseif byte == DOUBLE_QUOTE then
				local close, next_pos = find_string_end(line, pos)
				if not close then break end

				-- Only JSON strings followed by a colon are property keys.
				local colon_pos = skip_space(line, next_pos)

				if str_byte(line, colon_pos) == COLON then
					local name = str_sub(line, pos + 1, close - 1)

					if depth == 1 then
						-- Only dependency sections at the root JSON object.
						if DEPENDENCY_SECTIONS[name] then
							local value_pos = skip_space(line, colon_pos + 1)

							-- Set immediately when possible. Otherwise the
							-- opening brace may follow on the next line.
							if str_byte(line, value_pos) == OPEN_BRACE then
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

			elseif byte == OPEN_BRACE then
				depth = depth + 1
				pos = pos + 1

			elseif byte == CLOSE_BRACE then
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
		if not str_find(line, '"', 1, true)
			or not str_find(line, ":", 1, true)
		then
			return nil
		end

		return buffer_scan(bufnr, build_dependency_links)[row]
	end,
}
