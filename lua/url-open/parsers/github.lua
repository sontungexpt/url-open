--- GitHub shorthand parser: finds quoted `owner/repo` references.
---
--- Supported formats (examples):
---   Plug 'owner/repository'
---   use "owner/repository"
---   { 'owner/repository' }
---   "owner/repository.git"
---   "owner/repository.wiki"
---
--- Behavior:
---   - Matches quoted `owner/repository` (single or double quotes).
---   - Validates GitHub owner/repo naming rules.
---   - Strips optional `.git` / `.wiki` suffix from the target URL.
---   - Highlights the original `owner/repo...` text inside quotes.
---
--- API:
---   pattern = ...
---   resolve(parser, match) -> url-open.Link|nil
---
--- @module 'url-open.parsers.github'

local str_byte, str_find, str_sub, str_lower = string.byte, string.find, string.sub, string.lower

local shared = require("url-open.parsers.shared")
local BYTE, MIME_TYPES = shared.BYTE, shared.MIME_TYPES

local GITHUB_URL = "https://github.com/"
local MAX_OWNER_LEN, MAX_REPO_LEN = 39, 100

--- GitHub owner/org: alnum or single hyphens, no leading/trailing hyphen.
---@param owner string
---@return boolean
local function is_valid_owner(owner)
	local len = #owner
	if len == 0 or len > MAX_OWNER_LEN then return false end
	if MIME_TYPES[str_lower(owner)] then return false end -- avoid "image/png"-like false positives
	if str_byte(owner, 1) == BYTE.HYPHEN or str_byte(owner, len) == BYTE.HYPHEN then return false end
	return not str_find(owner, "--", 1, true)
end

--- Strip common GitHub repo suffixes from the target name.
---@param repo string
---@return string
local function strip_repo_suffix(repo)
	local lower = str_lower(repo)
	if #lower > 4 and str_sub(lower, -4) == ".git" then return str_sub(repo, 1, -5) end
	if #lower > 5 and str_sub(lower, -5) == ".wiki" then return str_sub(repo, 1, -6) end
	return repo
end

--- Validate normalized GitHub repository name.
---@param repo string
---@return boolean
local function is_valid_repo(repo)
	local len = #repo
	if len == 0 or len > MAX_REPO_LEN or repo == "." or repo == ".." then return false end
	-- Pattern already restricts chars; reject leftover suffix forms.
	local lower = str_lower(repo)
	return not (str_sub(lower, -4) == ".git" or str_sub(lower, -5) == ".wiki")
end

---@type url-open.Parser
return {
	-- Same quote must open/close (`%1`). Owner excludes `.`/`_` to avoid path-like refs.
	pattern = "([\"'])([A-Za-z0-9%-]+)/([A-Za-z0-9._%-]+)%1",

	resolve = function(_, match)
		local owner, repo = match.captures[2], match.captures[3]
		if type(owner) ~= "string" or type(repo) ~= "string" then return nil end
		if not is_valid_owner(owner) then return nil end

		local name = strip_repo_suffix(repo)
		if not is_valid_repo(name) then return nil end

		local col_start = match.col_start + 1 -- skip opening quote
		return {
			col_start = col_start,
			col_end = col_start + #owner + 1 + #repo, -- keep original text (incl. suffix)
			target = GITHUB_URL .. owner .. "/" .. name,
			kind = "url",
		}
	end,
}
