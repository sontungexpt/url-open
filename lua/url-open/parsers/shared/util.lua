--- Small shared mechanics for built-in parsers.
---
--- Parsers import only the helpers they need. This module does not decide URLs,
--- patterns, exclusions, link ranges, or validation policy.

local str_byte, str_sub = string.byte, string.sub

local api = vim.api

local M = {}

do
	--- Caches keyed by buffer, cleared when any parser scan is first used.
	local buffer_scans = {}
	local wipe_cleanup_registered = false

	--- Create a cached, per-buffer scan function.
	---
	--- `build` is called only on a miss; its single return value is stored and
	--- reused until the buffer changes or is wiped. The first scan cache registers
	--- the single shared `BufWipeout` cleanup for all of them.
	---
	--- @return fun(bufnr: integer, build: fun(bufnr: integer): any): any
	function M.create_buffer_scan()
		--- @type table<integer, { tick: integer, value: any }>
		local scans = {}
		buffer_scans[#buffer_scans + 1] = scans

		if not wipe_cleanup_registered then
			wipe_cleanup_registered = true

			api.nvim_create_autocmd("BufWipeout", {
				group = api.nvim_create_augroup("url-open-parser-scans", { clear = true }),
				callback = function(args)
					for index = 1, #buffer_scans do
						buffer_scans[index][args.buf] = nil
					end
				end,
			})
		end

		return function(bufnr, build)
			local tick = api.nvim_buf_get_changedtick(bufnr)
			local scan = scans[bufnr]
			if scan and scan.tick == tick then return scan.value end

			local value = build(bufnr)
			scans[bufnr] = { tick = tick, value = value }
			return value
		end
	end
end

local TRAILING_PUNCTUATION = {
	[33] = true,
	[39] = true,
	[44] = true,
	[46] = true,
	[58] = true,
	[59] = true,
	[60] = true,
	[62] = true,
	[63] = true,
	[93] = true,
	[125] = true,
	[34] = true,
	[41] = true,
}

local MATCHING_OPEN = {
	[41] = 40,
	[93] = 91,
	[125] = 123,
}

--- Whether `closing` has more closers than openers in `value[1..len]`.
local function unbalanced_bracket(value, len, closing)
	local opening = MATCHING_OPEN[closing]
	local balance = 0

	for index = 1, len do
		local byte = str_byte(value, index)
		if byte == opening then
			balance = balance - 1
		elseif byte == closing then
			balance = balance + 1
		end
	end

	return balance > 0
end

--- Strip trailing prose punctuation without cutting balanced brackets.
function M.trim_trailing_punctuation(value)
	local original_len = #value
	local len = original_len

	-- Fast path: most URLs do not end in punctuation. An empty string yields a
	-- nil byte, which is a valid (missing) key for a read.
	if not TRAILING_PUNCTUATION[str_byte(value, len)] then return value end

	while len > 0 do
		local byte = str_byte(value, len)
		if not TRAILING_PUNCTUATION[byte] then break end

		if MATCHING_OPEN[byte] and not unbalanced_bracket(value, len, byte) then
			break
		end

		len = len - 1
	end

	if len == original_len then return value end
	return str_sub(value, 1, len)
end

return M
