--- GitHub `owner/repository` references in quotes (Plug, use, lazy, plain strings).

local str_sub = string.sub

local shared = require("url-open.parsers.shared.util")
local trim_punctuation = shared.trim_trailing_punctuation
local make_decoration = shared.make_decoration

local GITHUB_URL = "https://github.com/"

--- @type url-open.Parser
return {
	pattern = {
		"[\"'][%w%.%-_]+/[%w%.%-_]+[\"']",
	},
	resolve = function (_, match)
		local repo = trim_punctuation(str_sub(match.value, 2, -2))
		return make_decoration(match, repo, 1, GITHUB_URL .. repo)
	end,
}
