--- Cargo dependency names in Cargo.toml.

local api = vim.api
local floor = math.floor
local str_find, str_match = string.find, string.match

local CRATE_URL = "https://crates.io/crates/"

-- Key characters are `[%w%-_]`, so the name never ends in prose punctuation
-- and needs no trimming.
local KEY_PATTERN = "^%s*()([%w%-_]+)%s*="
local SECTION_PATTERN = "^%s*%[([^%]]+)%]"

--- Shared result for rows without a link. Callers only read it.
---@type url-open.Link[]
local EMPTY = {}

--- Per-buffer dependency section ranges, valid while `changedtick` is unchanged.
--- Ranges use alternating zero-based inclusive starts and exclusive ends.
---@type table<integer, { tick: integer, ranges: integer[], count: integer }>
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
		group = api.nvim_create_augroup("url-open-cargo-scans", { clear = true }),
		callback = function(args)
			scans[args.buf] = nil
		end,
	})
end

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
--- @return integer[] ranges alternating inclusive starts and exclusive ends
--- @return integer count number of ranges
local function dependency_ranges(bufnr)
	local tick = api.nvim_buf_get_changedtick(bufnr)
	local scan = scans[bufnr]

	if scan and scan.tick == tick then
		return scan.ranges, scan.count
	end

	ensure_scan_cleanup()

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

	scans[bufnr] = {
		tick = tick,
		ranges = ranges,
		count = count,
	}

	return ranges, count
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
		if not col then return EMPTY end

		-- Only keys under a dependency section are crate names.
		local ranges, count = dependency_ranges(bufnr)
		if not is_dependency_row(ranges, count, row) then return EMPTY end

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
