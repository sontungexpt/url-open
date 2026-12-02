--- GitHub `owner/repository` references in quotes (Plug, use, lazy, plain strings).

local GITHUB_URL = "https://github.com/"

-- GitHub limits.
local MAX_OWNER_LEN = 39
local MAX_REPO_LEN = 100

-- MIME top-level types look like `owner/repo` but are not GitHub owners.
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

--- Owners are alphanumeric with single inner hyphens.
---
--- @param owner string
--- @return boolean
local function is_valid_owner(owner)
	if #owner > MAX_OWNER_LEN or NOT_OWNERS[owner] then return false end

	return not (owner:find("^%-") or owner:find("%-$") or owner:find("%-%-"))
end

--- @type url-open.Parser
return {
	-- The same quote must open and close the string (`%1`), and the owner
	-- part cannot contain `.` or `_`, which rejects paths like `./a` or `my_mod/a`.
	pattern = {
		"([\"'])([A-Za-z0-9%-]+/[A-Za-z0-9._%-]+)%1",
	},
	resolve = function(_, match, line)
		local text = match.captures[2]
		--- @cast text string

		-- The pattern guarantees exactly one `/`.
		local slash = text:find("/", 1, true)
		local owner, repo = text:sub(1, slash - 1), text:sub(slash + 1)

		if not is_valid_owner(owner) then return nil end

		-- `Plug 'user/repo.git'` is common; GitHub serves the page without it.
		local name = (repo:gsub("%.git$", ""))
		if name == "" or name == "." or name == ".." or #repo > MAX_REPO_LEN then
			return nil
		end

		-- Highlight the text between the quotes, not the quotes themselves.
		local col = match.col_start + 1
		return {
			col_start = col,
			col_end = col + #text,
			url = GITHUB_URL .. owner .. "/" .. name,
		}
	end,
}
