--- Cargo dependency names in Cargo.toml.

local api = vim.api
local floor = math.floor
local str_find, str_match = string.find, string.match

local shared = require("url-open.parsers.shared.util")
local buffer_scan = shared.create_buffer_scan()

local CRATE_URL = "https://crates.io/crates/"

-- Key characters are `[%w%-_]`, so the name never ends in prose punctuation
-- and needs no trimming.
local KEY_PATTERN = "^%s*()([%w%-_]+)%s*="
local SECTION_PATTERN = "^%s*%[([^%]]+)%]"


--- Whether a section header belongs to a dependency section.
---
--- Supports `[dependencies]`, `[dev-dependencies]`,
--- `[build-dependencies]`, and target/workspace-qualified sections.
---
--- @param section string
--- @return boolean
local function is_dependency_section(section)
	local name = str_match(section, "([%w%-_]+)%s*$")

	return name == "dependencies"
		or name == "dev-dependencies"
		or name == "build-dependencies"
end

--- Scan the buffer once and cache dependency section ranges.
--- The nearest section header above a row determines its membership.
---
--- @param bufnr integer
--- @return { ranges: integer[], count: integer }
local function dependency_ranges(bufnr)
	return buffer_scan(bufnr, function()
		local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
		local ranges = {}
		local count = 0
		local in_deps = false
		local start_row = 0

		for index = 1, #lines do
			local line = lines[index]

			-- Cheap plain check before running the section pattern.
			if str_find(line, "[", 1, true) then
				local section = str_match(line, SECTION_PATTERN)

				if section then
					local next_in_deps = is_dependency_section(section)

					if in_deps and not next_in_deps then
						count = count + 1
						ranges[count * 2 - 1] = start_row
						ranges[count * 2] = index - 1
					elseif not in_deps and next_in_deps then
						start_row = index - 1
					end

					in_deps = next_in_deps
				end
			end
		end

		-- Close the final dependency section at the end of the buffer.
		if in_deps then
			count = count + 1
			ranges[count * 2 - 1] = start_row
			ranges[count * 2] = #lines
		end

		return { ranges = ranges, count = count }
	end)
end

--- Check whether a zero-based row belongs to a dependency section.
---
--- @param ranges integer[]
--- @param count integer
--- @param row integer
--- @return boolean
local function is_dependency_row(ranges, count, row)
	local low, high = 1, count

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

--- @type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		-- Cheap line shape check first; most lines are not `key =` entries.
		local col, name = str_match(line, KEY_PATTERN)
		if not col then return nil end

		-- Only keys under a dependency section are crate names.
		local scan = dependency_ranges(bufnr)
		if not is_dependency_row(scan.ranges, scan.count, row) then return nil end

		col = col - 1

		return {
			{
				col_start = col,
				col_end = col + #name,
				url = CRATE_URL .. name,
			},
		}
	end,
}
