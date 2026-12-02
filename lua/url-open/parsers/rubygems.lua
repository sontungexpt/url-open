--- Ruby gem declarations in Gemfile / gems.rb.
---
--- Recognizes:
---   * `gem 'rails'`
---   * `gem "rails", "~> 8.0"`
---   * `gem("rails")`
---   * `gem ("rails", require: false)`
---   * Indented declarations inside group/source blocks.
---
--- Gem names allow ASCII letters, digits, periods, hyphens and underscores.
--- Dynamic names, interpolated strings, and multiline declarations are skipped.

local str_find = string.find

local GEM_URL = "https://rubygems.org/gems/"

-- Captures:
--   1. Opening quote
--   2. 1-based byte position of the name
--   3. Gem name
--
-- `%1` requires the closing quote to match the opening quote.
local GEM_PATTERN = "^[ \t]*gem[ \t]+([\"'])()([A-Za-z0-9._%-]+)%1"

-- Parenthesized form: gem("rails")
local PAREN_GEM_PATTERN =
	"^[ \t]*gem[ \t]*%([ \t]*([\"'])()([A-Za-z0-9._%-]+)%1"

---@type url-open.Parser
return {
	pattern = {
		GEM_PATTERN,
		PAREN_GEM_PATTERN,
	},

	resolve = function(_, match)
		local pos = match.captures[2]
		local name = match.captures[3]

		if type(pos) ~= "number" or type(name) ~= "string" then
			return nil
		end

		-- RubyGems requires at least one letter in a valid gem name.
		if not str_find(name, "[A-Za-z]") then
			return nil
		end

		local col_start = pos - 1

		return {
			col_start = col_start,
			col_end = col_start + #name,
			url = GEM_URL .. name,
		}
	end,
}
