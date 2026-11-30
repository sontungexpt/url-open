--- Cargo dependency names in Cargo.toml.

local api = vim.api
local str_find, str_match = string.find, string.match

local CRATE_URL = "https://crates.io/crates/"

-- Key characters are `[%w%-_]`, so the name never ends in prose punctuation
-- and needs no trimming.
local KEY_PATTERN = "^%s*()([%w%-_]+)%s*="
local SECTION_PATTERN = "^%s*%[([^%]]+)%]"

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
		group = api.nvim_create_augroup("url-open-cargo-scans", { clear = true }),
		callback = function(args) scans[args.buf] = nil end,
	})
end

--- Scan the whole buffer once and record which rows belong to a
--- `...dependencies` section (the nearest section header above decides).
---
--- Parsing a row then costs one table lookup instead of walking up to the
--- nearest header with one `nvim_buf_get_lines` call per line.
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
	local in_deps = false

	for index = 1, #lines do
		local line = lines[index]

		-- Cheap plain check before running the section pattern.
		if str_find(line, "[", 1, true) then
			local section = str_match(line, SECTION_PATTERN)
			if section then in_deps = str_find(section, "dependencies$") ~= nil end
		end

		if in_deps then rows[index] = true end
	end

	scans[bufnr] = { tick = tick, rows = rows }
	return rows
end

--- @type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		-- Cheap line shape check first; most lines are not `key =` entries.
		local pos, name = str_match(line, KEY_PATTERN)
		if not pos then return EMPTY end

		-- Only keys under a `dependencies` section are crate names.
		if not dependency_rows(bufnr)[row + 1] then return EMPTY end

		local col = pos - 1
		return {
			{
				col_start = col,
				col_end = col + #name,
				url = CRATE_URL .. name,
			},
		}
	end,
}
