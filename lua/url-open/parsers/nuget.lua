--- NuGet package references in MSBuild projects and packages.config.

local api = vim.api
local str_find = string.find

local NUGET_URL = "https://www.nuget.org/packages/"

local PATTERNS = {
	'<[Pp]ackage[Rr]eference%s+[Ii]nclude="()([%w%.%-_]+)"',
	'<[Pp]ackage[Rr]eference%s+[Uu]pdate="()([%w%.%-_]+)"',
	'<[Pp]ackage[Vv]ersion%s+[Ii]nclude="()([%w%.%-_]+)"',
	'<[Pp]ackage%s+[Ii]d="()([%w%.%-_]+)"',
}

--- @type url-open.Parser
return {
	pattern = PATTERNS,
	resolve = function(_, match, bufnr, row)
		local buffer = bufnr == 0 and api.nvim_get_current_buf() or bufnr
		local line = api.nvim_buf_is_valid(buffer)
			and api.nvim_buf_get_lines(buffer, row, row + 1, false)[1] or ""
		local comment = str_find(line, "<!--", 1, true)
		if comment and comment <= match.col_start then return nil end

		local captures = match.captures

		local pos = captures[1]
		--- @cast pos integer

		local name = captures[2]
		--- @cast name string

		local col = match.col_start + pos - 1
		return {
			col_start = col,
			col_end = col + #name,
			url = NUGET_URL .. name .. "/",
		}
	end,
}
