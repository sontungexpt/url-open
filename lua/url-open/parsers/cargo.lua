--- Cargo dependency names in Cargo.toml.
---
--- Recognizes dependencies declared directly in:
---   * [dependencies]
---   * [dev-dependencies]
---   * [build-dependencies]
---   * [workspace.dependencies]
---   * [target.'cfg(...)'.dependencies]
---   * [target.<triple>.dependencies]
---
--- Also recognizes detailed dependency tables:
---   * [dependencies.crate]
---   * [dev-dependencies.crate]
---   * [build-dependencies.crate]
---   * [target.'cfg(...)'.dependencies.crate]
---   * [workspace.dependencies.crate]
---
--- Dependency names are linked to crates.io.
--- Dependency aliases using `package = "..."` are not resolved to their
--- original package names; the declared dependency key is used instead.
---
--- Only ASCII crate names accepted by crates.io are recognized.

local api = vim.api

local floor = math.floor
local str_find, str_match, str_sub = string.find, string.match, string.sub

local buffer_scan = require("url-open.parsers.shared.util").create_buffer_scan()

local CRATE_URL = "https://crates.io/crates/"
local MAX_CRATE_NAME_LEN = 64

local KEY_PATTERN = "^%s*()([A-Za-z][A-Za-z0-9_%-]*)%s*="
local SECTION_PATTERN = "^%s*%[()([^%]]+)%]"

---@type table<string, true>
local DEPENDENCY_SECTIONS = {
	dependencies = true,
	["dev-dependencies"] = true,
	["build-dependencies"] = true,
}

--- Whether a section is a Cargo dependency table.
---
--- Recognizes root dependency tables, workspace dependencies,
--- and target-qualified dependency tables.
---@param section string
---@return boolean
local function is_dependency_section(section)
	if DEPENDENCY_SECTIONS[section] or section == "workspace.dependencies" then
		return true
	end

	local name = str_match(section, "%.([%w_%-]+)$")

	if not name or not DEPENDENCY_SECTIONS[name] then
		return false
	end

	local prefix_len = #section - #name - 1

	-- Target selectors can contain dots and quoted cfg expressions.
	return prefix_len > 7 and str_sub(section, 1, 7) == "target."
end

--- Extract a dependency name from a detailed dependency table.
---
--- For example:
---   [dependencies.serde]
---   [target.'cfg(unix)'.dependencies.serde]
---
---@param section string
---@return string|nil name
---@return integer|nil name_start 1-based byte offset inside section
local function dependency_table_name(section)
	local first, _, name = str_find(section, "([A-Za-z][A-Za-z0-9_%-]*)$")

	if not first or #name > MAX_CRATE_NAME_LEN then
		return nil
	end

	local prefix = str_sub(section, 1, first - 2)

	if not is_dependency_section(prefix) then
		return nil
	end

	return name, first
end

--- Build flat, sorted, half-open dependency-section ranges.
---
--- A section remains active until the next section header.
--- Called only when the buffer's changedtick invalidates the cache.
---
---@param bufnr integer
---@return integer[] ranges alternating inclusive starts and exclusive ends
local function build_dependency_ranges(bufnr)
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local ranges = {}

	local in_deps = false
	local first_row = 0

	for index = 1, #lines do
		local line = lines[index]

		-- Avoid running the section pattern on ordinary lines.
		if str_find(line, "[", 1, true) then
			local _, section = str_match(line, SECTION_PATTERN)

			if section then
				local next_in_deps = is_dependency_section(section)

				if in_deps and not next_in_deps then
					ranges[#ranges + 1] = first_row
					ranges[#ranges + 1] = index - 1

				elseif not in_deps and next_in_deps then
					first_row = index - 1
				end

				in_deps = next_in_deps
			end
		end
	end

	-- Close the final dependency section at the end of the buffer.
	if in_deps then
		ranges[#ranges + 1] = first_row
		ranges[#ranges + 1] = #lines
	end

	return ranges
end

--- Retrieve cached dependency-section ranges.
---
--- The build callback is defined once instead of allocating a new closure
--- on every parsed line.
---@param bufnr integer
---@return integer[] ranges
local function dependency_ranges(bufnr)
	return buffer_scan(bufnr, build_dependency_ranges)
end

--- Check whether a zero-based row belongs to a dependency section.
---
--- Ranges are sorted, non-overlapping, and half-open.
---@param ranges integer[]
---@param row integer
---@return boolean
local function is_dependency_row(ranges, row)
	local low, high = 1, #ranges / 2

	while low <= high do
		local mid = floor((low + high) / 2)
		local first = ranges[mid * 2 - 1]
		local last = ranges[mid * 2]

		if row < first then
			high = mid - 1
		elseif row >= last then
			low = mid + 1
		else
			return true
		end
	end

	return false
end

---@param col integer 0-based column
---@param name string crate name
---@return url-open.Link
local function make_link(col, name)
	return {
		col_start = col,
		col_end = col + #name,
		url = CRATE_URL .. name,
	}
end

--- @type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		-- Detailed dependency tables store the crate name in their header.
		if str_find(line, "[", 1, true) then
			local section_pos, section = str_match(line, SECTION_PATTERN)

			if section then
				local name, name_start = dependency_table_name(section)

				if name then
					return {
						make_link(section_pos + name_start - 2, name),
					}
				end
			end
		end

		-- Most lines are not dependency declarations.
		local col, name = str_match(line, KEY_PATTERN)

		if not col or #name > MAX_CRATE_NAME_LEN then
			return nil
		end

		-- Only keys inside recognized dependency sections are crate names.
		local ranges = dependency_ranges(bufnr)

		if not is_dependency_row(ranges, row) then
			return nil
		end

		return {
			make_link(col - 1, name),
		}
	end,
}
