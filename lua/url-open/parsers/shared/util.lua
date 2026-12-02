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

local OPEN_ROUND, CLOSE_ROUND = 40, 41
local OPEN_SQUARE, CLOSE_SQUARE = 91, 93
local OPEN_CURLY, CLOSE_CURLY = 123, 125

local TRAILING_PUNCTUATION = {
    [33] = true,  -- !
    [34] = true,  -- "
    [39] = true,  -- '
    [44] = true,  -- ,
    [46] = true,  -- .
    [58] = true,  -- :
    [59] = true,  -- ;
    [60] = true,  -- <
    [62] = true,  -- >
    [63] = true,  -- ?
    [CLOSE_ROUND] = true,
    [CLOSE_SQUARE] = true,
    [CLOSE_CURLY] = true,
}

--- Return closing-minus-opening balances for (), [], and {}.
--- A positive balance means there are unmatched closing brackets.
local function get_bracket_balances(value, len)
    local round, square, curly = 0, 0, 0

    for index = 1, len do
        local byte = str_byte(value, index)

        if byte == OPEN_ROUND then
            round = round - 1
        elseif byte == CLOSE_ROUND then
            round = round + 1
        elseif byte == OPEN_SQUARE then
            square = square - 1
        elseif byte == CLOSE_SQUARE then
            square = square + 1
        elseif byte == OPEN_CURLY then
            curly = curly - 1
        elseif byte == CLOSE_CURLY then
            curly = curly + 1
        end
    end

    return round, square, curly
end

--- Strip trailing prose punctuation without cutting balanced brackets.
function M.trim_trailing_punctuation(value)
    local original_len = #value
    local len = original_len

    -- Most URLs do not end in punctuation.
    -- Avoid scanning the string unless trimming is necessary.
    if not TRAILING_PUNCTUATION[str_byte(value, len)] then
        return value
    end

    -- Calculate balances once, only when a trailing closing bracket
    -- needs checking. Update them as closing brackets are removed.
    local round_balance, square_balance, curly_balance

    while len > 0 do
        local byte = str_byte(value, len)
        if not TRAILING_PUNCTUATION[byte] then break end

        if byte == CLOSE_ROUND then
            if round_balance == nil then
                round_balance, square_balance, curly_balance =
                    get_bracket_balances(value, len)
            end

            if round_balance <= 0 then break end
            round_balance = round_balance - 1

        elseif byte == CLOSE_SQUARE then
            if square_balance == nil then
                round_balance, square_balance, curly_balance =
                    get_bracket_balances(value, len)
            end

            if square_balance <= 0 then break end
            square_balance = square_balance - 1

        elseif byte == CLOSE_CURLY then
            if curly_balance == nil then
                round_balance, square_balance, curly_balance =
                    get_bracket_balances(value, len)
            end

            if curly_balance <= 0 then break end
            curly_balance = curly_balance - 1
        end

        len = len - 1
    end

    if len == original_len then return value end
    return str_sub(value, 1, len)
end

return M
