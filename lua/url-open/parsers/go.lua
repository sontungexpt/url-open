--- Go module paths in go.mod require blocks and require lines.

local api = vim.api
local str_find = string.find

local GO_URL = "https://pkg.go.dev/"

local BLOCK_PATTERN = "^%s*()([%w%.%-_/!~+]+)%s+v[%w%.%-+]+"
local LINE_PATTERN = "^%s*require%s+()([%w%.%-_/!~+]+)%s+v[%w%.%-+]+"
local OPEN_PATTERN = "^%s*require%s*%(%s*$"
local CLOSE_PATTERN = "^%s*%)"

--- Shared result for rows without a link. Callers only read it.
local EMPTY = {}

--- Per-buffer require-block rows, valid while `changedtick` is unchanged.
--- Rows are keyed by 1-based line number.
--- @type table<integer, { tick: integer, rows: table<integer, true> }>
local scans = {}

local cleanup_registered = false

--- Forget a buffer's scan when the buffer is wiped.
local function ensure_scan_cleanup()
	if cleanup_registered then return end
	cleanup_registered = true

	api.nvim_create_autocmd("BufWipeout", {
		group = api.nvim_create_augroup("url-open-go-scans", { clear = true }),
		callback = function(args)
			scans[args.buf] = nil
		end,
	})
end

--- Scan the buffer once and record which rows sit inside a `require (...)` block.
--- A row's membership is decided by earlier lines, so the `require (` line and
--- the closing `)` line behave exactly as they did with a per-row rescan.
---
--- @param bufnr integer
--- @return table<integer, true> rows keyed by 1-based row
local function require_rows(bufnr)
	local tick = api.nvim_buf_get_changedtick(bufnr)
	local scan = scans[bufnr]
	if scan and scan.tick == tick then return scan.rows end

	ensure_scan_cleanup()

	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local rows = {}
	local in_block = false

	for index = 1, #lines do
		local line = lines[index]

		-- Decide this row before processing its own text.
		if in_block then rows[index] = true end

		if str_find(line, OPEN_PATTERN) then in_block = true end
		if in_block and str_find(line, CLOSE_PATTERN) then in_block = false end
	end

	scans[bufnr] = { tick = tick, rows = rows }
	return rows
end

local function links_for(pos, path)
	if not pos then return {} end
	return {
		{
			col_start = pos - 1,
			col_end = pos - 1 + #path,
			url = GO_URL .. path,
		},
	}
end

--- @type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		if require_rows(bufnr)[row + 1] then
			local _, _, pos, path = str_find(line, BLOCK_PATTERN)
			return links_for(pos, path)
		end

		local _, _, pos, path = str_find(line, LINE_PATTERN)
		return links_for(pos, path)
	end,
}
