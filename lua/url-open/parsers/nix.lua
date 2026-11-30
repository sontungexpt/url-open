--- Flake refs, nixpkgs install targets, and flake.lock GitHub nodes in Nix files.

local api = vim.api
local str_find, str_match = string.find, string.match

local shared = require("url-open.parsers.shared.util")
local trim_punctuation = shared.trim_trailing_punctuation

local GITHUB = "github:"
local GITLAB = "gitlab:"
local SOURCEHUT = "sourcehut:"
local NIXPKGS = "nixpkgs#"

local GITHUB_URL = "https://github.com/"
local GITLAB_URL = "https://gitlab.com/"
local SOURCEHUT_URL = "https://git.sr.ht/"
local NIXPKGS_URL = "https://search.nixos.org/packages?channel=unstable&show="

local OWNER_FIELD = '"owner"%s*:%s*"([^"]+)"'
local REPO_FIELD = '"repo"%s*:%s*"()([^"]+)"'
local TYPE_FIELD = '"type"%s*:%s*"([^"]+)"'

--- Shared result for rows without a link. Callers only read it.
--- @type url-open.Link[]
local EMPTY = {}

--- Per-buffer flake.lock link rows, valid while `changedtick` is unchanged.
--- @type table<integer, { tick: integer, links: table<integer, url-open.Link[]> }>
local scans = {}

local cleanup_registered = false

--- Forget a buffer's scan when the buffer is wiped.
local function ensure_scan_cleanup()
	if cleanup_registered then return end
	cleanup_registered = true

	api.nvim_create_autocmd("BufWipeout", {
		group = api.nvim_create_augroup("url-open-nix-scans", { clear = true }),
		callback = function(args)
			scans[args.buf] = nil
		end,
	})
end

--- Collect links from a real `flake.lock` object:
--- `"owner"` + `"repo"` + `"type": "github"`.
---
--- @param bufnr integer
--- @return table<integer, url-open.Link[]>|nil links by zero-based row
local function lock_links(bufnr)
	if not api.nvim_buf_get_name(bufnr):match("flake%.lock$") then return nil end

	local tick = api.nvim_buf_get_changedtick(bufnr)
	local scan = scans[bufnr]
	if scan and scan.tick == tick then return scan.links end

	ensure_scan_cleanup()

	local links = {}
	local owner, pending = nil, nil

	for row, line in ipairs(api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
		local field_owner = str_match(line, OWNER_FIELD)
		if field_owner then owner = field_owner end

		local _, _, col, repo = str_find(line, REPO_FIELD)
		if col and repo then pending = { row = row - 1, col = col - 1, value = repo } end

		local kind = str_match(line, TYPE_FIELD)
		if kind then
			if kind == "github" and owner and pending then
				local row_links = links[pending.row]
				if not row_links then
					row_links = {}
					links[pending.row] = row_links
				end

				row_links[#row_links + 1] = {
					col_start = pending.col,
					col_end = pending.col + #pending.value,
					url = GITHUB_URL .. owner .. "/" .. pending.value,
				}
			end

			owner, pending = nil, nil
		end
	end

	scans[bufnr] = { tick = tick, links = links }
	return links
end

--- @type url-open.Parser
return {
	parse = function(_, _, bufnr, row)
		local links = lock_links(bufnr)
		return links and links[row] or EMPTY
	end,
	pattern = {
		"%f[%w]github:([A-Za-z0-9%-]+/[A-Za-z0-9._%-]+)",
		"%f[%w]gitlab:([A-Za-z0-9._%-]+/[A-Za-z0-9._%-]+)",
		"%f[%w]sourcehut:(~[A-Za-z0-9._%-]+/[A-Za-z0-9._%-]+)",
		"%f[%w]nixpkgs#([A-Za-z0-9._%-]+)",
	},
	resolve = function(_, match)
		local value = match.value
		local ref = match.captures[1]
		--- @cast ref string
		ref = trim_punctuation(ref)
		if ref == "" then return nil end

		local prefix, base
		if value:find(GITHUB, 1, true) == 1 then
			prefix, base = GITHUB, GITHUB_URL
		elseif value:find(GITLAB, 1, true) == 1 then
			prefix, base = GITLAB, GITLAB_URL
		elseif value:find(SOURCEHUT, 1, true) == 1 then
			prefix, base = SOURCEHUT, SOURCEHUT_URL
		else
			prefix, base = NIXPKGS, NIXPKGS_URL
		end

		-- Link only the ref body; flake refs may continue with a branch or output.
		local col = match.col_start + #prefix
		return {
			col_start = col,
			col_end = col + #ref,
			url = base .. ref,
		}
	end,
}
