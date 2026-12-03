--- Detect quoted GitHub `owner/repository` references in any buffer.
---
--- Recognizes matching single-quoted or double-quoted strings containing
--- exactly one owner and one repository component.
---
--- Common contexts (examples, not an exhaustive list):
---   * Vim-Plug specifications:
---     `Plug 'owner/repository'`
---   * Packer specifications:
---     `use 'owner/repository'`
---   * lazy.nvim specifications:
---     `{ 'owner/repository' }`
---   * Other plugin-manager specifications using the same shorthand.
---   * GitHub references in ordinary strings, tables, lists, and configuration
---     files, regardless of the surrounding command or syntax.
---
--- Accepted forms:
---   * `'owner/repository'`
---   * `"owner/repository"`
---   * `'owner/repository.git'`
---   * `"owner/repository.git"`
---
--- Matching rules:
---   * The opening and closing quotes must match.
---   * Owner names follow GitHub username/organization naming rules.
---   * Repository names follow GitHub repository naming rules.
---   * Only one `owner/repository` level is recognized.
---   * The repository may have an optional `.git` suffix, which is removed
---     from the generated GitHub URL.
---   * Only the reference inside the quotes is highlighted.
---
--- Limitations:
---   * Does not recognize unquoted `owner/repository` references.
---   * Does not parse plugin-manager commands or configuration semantics;
---     it recognizes the quoted reference independently of its context.
---   * Does not recognize full URLs, SSH clone URLs, or nested repository paths.
---   * Repository existence, accessibility, and visibility are not checked.

local GITHUB_URL = "https://github.com/"

-- GitHub limits.
local MAX_OWNER_LEN = 39
local MAX_REPO_LEN = 100

local shared = require("url-open.parsers.shared.util")
local BYTE = shared.BYTE
local GIT_SUFFIX = ".git"
local WIKI_SUFFIX = ".wiki"

local type = type
local str_byte, str_find, str_sub = string.byte, string.find, string.sub
local str_lower = string.lower

-- MIME top-level types are rejected to reduce `type/subtype` false positives.
---@type table<string, true>
local NOT_OWNERS = {
	application = true,
	audio = true,
	font = true,
	image = true,
	message = true,
	model = true,
	multipart = true,
	text = true,
	video = true,
}

--- Validate a GitHub username or organization name.
---
--- Allowed:
---   * ASCII letters and digits.
---   * Single hyphens between characters.
---
--- @param owner string
--- @return boolean
local function is_valid_owner(owner)
	local len = #owner

	if len == 0 or len > MAX_OWNER_LEN then
		return false
	end

	if NOT_OWNERS[str_lower(owner)] then
		return false
	end

	if str_byte(owner, 1) == BYTE.HYPHEN or str_byte(owner, len) == BYTE.HYPHEN then
		return false
	end

	return not str_find(owner, "--", 1, true)
end

--- Normalize the conventional Git clone suffix.
---
--- GitHub removes `.git` when it appears at the end of a repository
--- name, and plugin specifications commonly include this suffix.
---
--- @param repo string
--- @return string
local function strip_git_suffix(repo)
	if #repo >= #GIT_SUFFIX and str_sub(repo, -#GIT_SUFFIX) == GIT_SUFFIX then
		return str_sub(repo, 1, #repo - #GIT_SUFFIX)
	end

	return repo
end

--- Validate a normalized GitHub repository name.
---
--- The pattern already restricts characters to ASCII letters, digits,
--- periods, hyphens and underscores.
---
--- @param repo string
--- @return boolean
local function is_valid_repo(repo)
	local len = #repo

	if len == 0 or len > MAX_REPO_LEN then
		return false
	end

	-- Reject path traversal components.
	if repo == "." or repo == ".." then
		return false
	end

	local lower = str_lower(repo)

	-- `.wiki` is reserved for the repository wiki.
	-- A second `.git` suffix cannot represent a valid repository name.
	return str_sub(lower, -#WIKI_SUFFIX) ~= WIKI_SUFFIX
		and str_sub(lower, -#GIT_SUFFIX) ~= GIT_SUFFIX
end

---@type url-open.Parser
return {
	--- The same quote must open and close the string (`%1`).
	---
	--- Owner excludes `.` and `_`, rejecting filesystem-like references
	--- such as `./repo` and `my_mod/repo`.
	---
	--- Repository allows GitHub's ASCII naming characters.
	pattern = "([\"'])([A-Za-z0-9%-]+)/([A-Za-z0-9._%-]+)%1",
	resolve = function(_, match)
		local owner, repo = match.captures[2], match.captures[3]

		if type(owner) ~= "string" or type(repo) ~= "string" then
			return nil
		end

		if not is_valid_owner(owner) then
			return nil
		end

		local name = strip_git_suffix(repo)

		if not is_valid_repo(name) then
			return nil
		end

		-- Exclude the surrounding quotes from the highlighted range.
		-- Keep the original `.git` text highlighted when present.
		local col_start = match.col_start + 1

		return {
			col_start = col_start,
			col_end = col_start + #owner + 1 + #repo,
			url = GITHUB_URL .. owner .. "/" .. name,
		}
	end,
}
