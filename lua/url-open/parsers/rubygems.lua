--- Ruby gem names in Gemfile / gems.rb.

local shared = require("url-open.parsers.shared.util")
local trim_punctuation = shared.trim_trailing_punctuation

local GEM_URL = "https://rubygems.org/gems/"

--- @type url-open.Parser
return {
	pattern = { "gem ['\"]()([^'\"]+)['\"]" },
	resolve = function(_, match)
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
			url = GEM_URL .. name,
		}
	end,
}
