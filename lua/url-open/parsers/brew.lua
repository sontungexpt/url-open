--- Brewfile parser: finds Homebrew formula/cask declarations.
---
--- Supported formats (examples):
---   brew "ripgrep"
---   brew 'fd'
---   cask "visual-studio-code"
---
--- Behavior:
---   - Matches only `brew` / `cask` declaration lines.
---   - Ignores comments/strings that are not real declarations.
---   - Returns the package token range and a Homebrew formula/cask URL.
---
--- API:
---   pattern = { ... }
---   resolve(parser, match) -> url-open.Link|nil
---
--- @module 'url-open.parsers.brew'

local FORMULA_URL = "https://formulae.brew.sh/formula/"
local CASK_URL = "https://formulae.brew.sh/cask/"

---@type url-open.Parser
return {
	-- Captures: 1=keyword, 2=quote, 3=1-based name pos, 4=name (%2 matches closing quote).
	pattern = {
		"^[ \t]*(brew)%s+([\"'])()([^%s\"']+)%2",
		"^[ \t]*(cask)%s+([\"'])()([^%s\"']+)%2",
	},

	resolve = function(_, match)
		local keyword, pos, name = match.captures[1], match.captures[3], match.captures[4]
		if type(pos) ~= "number" or type(name) ~= "string" or name == "" then return nil end

		local prefix = (keyword == "brew" and FORMULA_URL) or (keyword == "cask" and CASK_URL)
		if not prefix then return nil end

		local col_start = pos - 1
		return { col_start = col_start, col_end = col_start + #name, target = prefix .. name, kind = "url" }
	end,
}
