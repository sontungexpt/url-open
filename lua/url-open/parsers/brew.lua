--- Homebrew formulae and casks in Brewfiles.

local str_sub = string.sub

local shared = require("url-open.parsers.shared.util")
local trim_punctuation = shared.trim_trailing_punctuation

local FORMULA_URL = "https://formulae.brew.sh/formula/"
local CASK_URL = "https://formulae.brew.sh/cask/"

--- @type url-open.Parser
return {
	pattern = {
		"brew [\"']()([^%s\"']+)[\"']",
		"cask [\"']()([^%s\"']+)[\"']",
	},
	resolve = function(_, match)
		local prefix = str_sub(match.value, 1, 4) == "brew" and FORMULA_URL or CASK_URL
		local captures = match.captures

		local pos = captures[1]
		--- @cast pos integer

		local name = captures[2]
		--- @cast name string
		name = trim_punctuation(name)
		if name == "" then return nil end

		local col = match.col_start + pos - 1
		return {
			col_start = col,
			col_end = col + #name,
			url = prefix .. name,
		}
	end,
}
