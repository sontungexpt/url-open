--- Homebrew formulae and casks in Brewfiles.

local FORMULA_URL = "https://formulae.brew.sh/formula/"
local CASK_URL = "https://formulae.brew.sh/cask/"

-- Match actual Brewfile declarations, not arbitrary occurrences of `brew`
-- or `cask` inside comments, strings, or unrelated identifiers.
--
-- Captures:
--   1. declaration keyword
--   2. opening quote
--   3. 1-based byte position of the package name
--   4. package name
--
-- `%2` requires the closing quote to match the opening quote.
local FORMULA_PATTERN = "^[ \t]*(brew)%s+([\"'])()([^%s\"']+)%2"
local CASK_PATTERN = "^[ \t]*(cask)%s+([\"'])()([^%s\"']+)%2"

---@type url-open.Parser
return {
	pattern = {
		FORMULA_PATTERN,
		CASK_PATTERN,
	},

	resolve = function(_, match)
		local captures = match.captures
		local keyword = captures[1]
		local pos = captures[3]
		local name = captures[4]

		if type(pos) ~= "number" or type(name) ~= "string" or name == "" then
			return nil
		end

		local prefix = keyword == "brew" and FORMULA_URL
			or keyword == "cask" and CASK_URL

		if not prefix then
			return nil
		end

		return {
			col_start = pos - 1,
			col_end = pos - 1 + #name,
			target = prefix .. name,
			kind = "url",
		}
	end,
}
