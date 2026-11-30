--- GitHub `owner/repository` references in quotes (Plug, use, lazy, plain strings).

local shared = require("url-open.parsers.shared.util")
local trim_punctuation = shared.trim_trailing_punctuation

local GITHUB_URL = "https://github.com/"

--- @type url-open.Parser
return {
	pattern = {
		"[\"']([%w%.%-_]+/[%w%.%-_]+)[\"']",
	},
	resolve = function(_, match)
		local captures = match.captures

		local repo = captures[1]
		--- @cast repo string
		repo = trim_punctuation(repo)
		if repo == "" then return nil end

		local col = match.col_start + 1
		return {
			col_start = col,
			col_end = col + #repo,
			url = GITHUB_URL .. repo,
		}
	end,
}
