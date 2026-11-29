--- Ruby gem names in Gemfile / gems.rb.

local str_sub = string.sub

local shared = require("url-open.parsers.shared.util")
local trim_punctuation = shared.trim_trailing_punctuation
local make_decoration = shared.make_decoration

local GEM_URL = "https://rubygems.org/gems/"

--- @type url-open.Parser
return {
	pattern = { "gem ['\"][^'\"]+['\"]" },
	resolve = function (_, match)
		local name = trim_punctuation(str_sub(match.value, 6, -2))
		return make_decoration(match, name, 5, GEM_URL .. name)
	end,
}
