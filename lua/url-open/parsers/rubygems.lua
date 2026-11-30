--- Ruby gem names in Gemfile / gems.rb.

local str_sub = string.sub

local shared = require("url-open.parsers.shared.util")
local trim_punctuation = shared.trim_trailing_punctuation

local GEM_URL = "https://rubygems.org/gems/"

--- @type url-open.Parser
return {
	pattern = { "gem ['\"][^'\"]+['\"]" },
	resolve = function (_, match)
		local name = trim_punctuation(str_sub(match.value, 6, -2))
		if name == "" then return nil end

		local col = match.col_start + 5
		return {
			col_start = col,
			col_end = col + #name,
			url = GEM_URL .. name,
		}
	end,
}
