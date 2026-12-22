--- Nix parser: finds flake references, nixpkgs package targets, and flake.lock GitHub nodes.
---
--- Supported formats (examples):
---   github:owner/repo
---   gitlab:group/repo
---   sourcehut:~user/repo
---   nixpkgs#ripgrep
---
---   # flake.lock (GitHub locked node)
---   "locked": { "owner": "NixOS", "repo": "nixpkgs", ... "type": "github" }
---
--- Behavior:
---   - Detects GitHub/GitLab/SourceHut flake refs and nixpkgs package refs in Nix text.
---   - Detects GitHub locked nodes in `flake.lock` JSON (with host support).
---   - Validates owner/repo/host shapes before emitting links.
---
--- API:
---   parse(parser, line, bufnr, row) -> url-open.Link[]|nil
---
--- @module 'url-open.parsers.nix'

local api = vim.api

local str_byte, str_find, str_sub, str_gsub = string.byte, string.find, string.sub, string.gsub

local shared = require("url-open.parsers.shared")
local buffer_scan = shared.create_buffer_scan()
local is_ascii_alnum = shared.is_ascii_alnum
local is_ascii_identifier_byte = shared.is_ascii_identifier_byte
local is_ascii_space = shared.is_ascii_space
local skip_space = shared.skip_space
local trim_trailing_punctuation = shared.trim_trailing_punctuation

local BYTE = shared.BYTE

local GITHUB, GITLAB, SOURCEHUT, NIXPKGS = "github:", "gitlab:", "sourcehut:", "nixpkgs#"
local GITHUB_HOST, GITLAB_HOST, SOURCEHUT_HOST = "github.com", "gitlab.com", "git.sr.ht"
local NIXPKGS_URL = "https://search.nixos.org/packages?channel=unstable&show="

local MAX_OWNER_LEN, MAX_REPO_LEN, MAX_HOST_LEN = 39, 100, 253

-- flake.lock key ids
local KEY_NODES, KEY_LOCKED, KEY_ORIGINAL = 1, 2, 3
local KEY_OWNER, KEY_REPO, KEY_TYPE, KEY_HOST = 4, 5, 6, 7

--- GitHub owner/org rules: alnum or single hyphens, no leading/trailing hyphen.
---@param owner string Owner/org name
---@return boolean valid True when owner is valid
local function is_valid_github_owner(owner)
	local len = #owner
	if len == 0 or len > MAX_OWNER_LEN then return false end
	if not is_ascii_alnum(str_byte(owner, 1)) or not is_ascii_alnum(str_byte(owner, len)) then return false end

	for i = 1, len do
		local b = str_byte(owner, i)
		if b == BYTE.HYPHEN then
			-- Consecutive hyphen ("--") is invalid.
			if str_byte(owner, i - 1) == BYTE.HYPHEN then return false end
		elseif not is_ascii_alnum(b) then
			return false
		end
	end
	return true
end

--- Validate a repo/path component (letters/digits/._-), must contain an alnum.
---@param value string Component text (repo or path segment)
---@param max_len? integer Max allowed length (defaults to MAX_REPO_LEN)
---@return boolean valid True when component is valid
local function is_valid_component(value, max_len)
	local len = #value
	if len == 0 or len > (max_len or MAX_REPO_LEN) or value == "." or value == ".." then return false end

	local has_alnum = false
	for i = 1, len do
		local b = str_byte(value, i)
		if not is_ascii_identifier_byte(b) then return false end
		if is_ascii_alnum(b) then has_alnum = true end
	end
	return has_alnum
end

--- Basic hostname check (labels separated by dots; alnum/hyphen inside labels).
---@param host string Hostname (e.g. github.com)
---@return boolean valid True when host looks valid
local function is_valid_host(host)
	local len = #host
	if len == 0 or len > MAX_HOST_LEN then return false end

	local label_start = 1
	for i = 1, len + 1 do
		local b = i <= len and str_byte(host, i) or BYTE.DOT
		if b == BYTE.DOT then
			local label_len = i - label_start
			if label_len == 0 or label_len > 63
				or not is_ascii_alnum(str_byte(host, label_start))
				or not is_ascii_alnum(str_byte(host, i - 1)) then
				return false
			end
			label_start = i + 1
		elseif not is_ascii_alnum(b) and b ~= BYTE.HYPHEN then
			return false
		end
	end
	return true
end

--- Split `owner/repo` into exactly two parts.
---@param ref string Reference like `owner/repo`
---@return string|nil owner Left side (owner/group)
---@return string|nil repo Right side (repo)
local function split_reference(ref)
	local slash = str_find(ref, "/", 1, true)
	if not slash or str_find(ref, "/", slash + 1, true) then return nil end -- must have exactly 1 slash
	return str_sub(ref, 1, slash - 1), str_sub(ref, slash + 1)
end

--- Decode GitLab subgroup separators (`%2F`) and validate each path component.
---@param owner string Encoded owner/group path
---@return string|nil decoded Decoded owner path, or nil if invalid
local function decode_gitlab_owner(owner)
	local decoded = str_gsub(owner, "%%2[Ff]", "/")
	if str_find(decoded, "%", 1, true) then return nil end -- reject unknown percent-encoding

	local first = 1
	while true do
		local slash = str_find(decoded, "/", first, true)
		local part = slash and str_sub(decoded, first, slash - 1) or str_sub(decoded, first)
		if not is_valid_component(part) then return nil end
		if not slash then return decoded end
		first = slash + 1
	end
end

--- Read optional `?host=` / `&host=` from the current reference token.
---@param line string Full source line
---@param match url-open.PatternMatch Matched flake ref
---@param default string Host to use when no host param is present
---@return string|nil host Valid host, or nil when host param is invalid
local function reference_host(line, match, default)
	local tail = str_sub(line, match.col_end + 1)
	local stop = str_find(tail, "[%s\"'`]")
	if stop then tail = str_sub(tail, 1, stop - 1) end

	local _, finish, host = str_find(tail, "[?&]host=([A-Za-z0-9%.%-]+)")
	if not host then
		return str_find(tail, "[?&]host=") and nil or default
	end
	local next_byte = str_byte(tail, finish + 1)
	if next_byte and next_byte ~= BYTE.AMPERSAND then return nil end
	return is_valid_host(host) and host or nil
end

-- ============================================================================
-- flake.lock scanning (small JSON object walker)
--
-- We only care about GitHub nodes in:
--   "nodes": { "<name>": { "locked"/"original": { owner, repo, type, host } } }
-- ============================================================================


---@class(private) url-open.parser.Nix.LockFrame
---@field nodes boolean True for the root `"nodes"` object
---@field node boolean True for one node object inside `"nodes"`
---@field collect boolean True for `locked`/`original` object (where we collect fields)
---@field key? integer Pending JSON key id (set when we saw `"key":`)
---@field type? string "github" / other source type
---@field owner? string GitHub owner
---@field repo? string GitHub repo
---@field repo_row? integer 0-based row of repo value
---@field repo_col? integer 0-based column of repo value
---@field host? string Optional GitHub-compatible host

--- Compare a JSON key slice with a literal string.
---@param text string Source text
---@param first integer 1-based key start index (inside quotes)
---@param last integer 1-based key end index (inside quotes)
---@param value string Literal key name to compare
---@return boolean equal True when slice equals value
local function json_key_equals(text, first, last, value)
	return last - first + 1 == #value and str_sub(text, first, last) == value
end

--- Map a JSON key string to a small id we care about (or nil to ignore).
---@param text string Source text
---@param first integer 1-based key start index
---@param last integer 1-based key end index
---@param frame url-open.parser.Nix.LockFrame Current object frame
---@param depth integer Current object nesting depth
---@return integer|nil key_id Key constant (KEY_*), or nil if not relevant
local function json_key_kind(text, first, last, frame, depth)
	if depth == 1 then
		if json_key_equals(text, first, last, "nodes") then return KEY_NODES end
	elseif frame.node then
		-- Inside one node object: look for locked/original metadata blocks.
		if json_key_equals(text, first, last, "locked") then return KEY_LOCKED end
		if json_key_equals(text, first, last, "original") then return KEY_ORIGINAL end
	elseif frame.collect then
		-- Inside locked/original: collect fields used to build a GitHub URL.
		if json_key_equals(text, first, last, "owner") then return KEY_OWNER end
		if json_key_equals(text, first, last, "repo") then return KEY_REPO end
		if json_key_equals(text, first, last, "type") then return KEY_TYPE end
		if json_key_equals(text, first, last, "host") then return KEY_HOST end
	end
end

--- Emit a link for a collected locked/original GitHub node.
---@param links table<integer, url-open.Link[]> Output map: row -> links
---@param frame url-open.parser.Nix.LockFrame Collected node metadata
---@return nil # no return value
local function add_lock_link(links, frame)
	if frame.type ~= "github" or not frame.owner or not frame.repo or frame.repo_row == nil or frame.repo_col == nil then return end
	local host = frame.host or GITHUB_HOST
	if not is_valid_github_owner(frame.owner) or not is_valid_component(frame.repo, MAX_REPO_LEN) or not is_valid_host(host) then return end

	local row_links = links[frame.repo_row] or {}
	links[frame.repo_row] = row_links
	row_links[#row_links + 1] = {
		col_start = frame.repo_col,
		col_end = frame.repo_col + #frame.repo,
		target = "https://" .. host .. "/" .. frame.owner .. "/" .. frame.repo,
		kind = "url",
	}
end

--- Build GitHub links from `locked`/`original` node objects in flake.lock.
--- Scans lines as plain text (fast enough, no JSON parser dependency).
---@param bufnr integer Buffer handle
---@return table<integer, url-open.Link[]> links_by_row Map of row -> link list
local function build_lock_links(bufnr)
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local links = {}
	---@type url-open.parser.Nix.LockFrame[]
	local stack = {}
	local depth = 0

	for row = 0, #lines - 1 do
		local line = lines[row + 1]
		local i, len = 1, #line

		while i <= len do
			local b = str_byte(line, i)

			if b == BYTE.DOUBLE_QUOTE then
				local close = shared.find_quote_end(line, i, BYTE.BACKSLASH)
				if not close then break end

				local frame = stack[depth]
				if frame then
					local after = skip_space(line, close + 1)
					if str_byte(line, after) == BYTE.COLON then
						-- This quoted string is an object key.
						frame.key = json_key_kind(line, i + 1, close - 1, frame, depth)
					else
						-- This quoted string is a value; store it only if we need this key.
						local key = frame.key
						if frame.collect and key then
							local value = str_sub(line, i + 1, close - 1)
							if key == KEY_OWNER then frame.owner = value
							elseif key == KEY_REPO then
								frame.repo, frame.repo_row, frame.repo_col = value, row, i -- i = 0-based content start
							elseif key == KEY_TYPE then frame.type = value
							elseif key == KEY_HOST then frame.host = value
							end
						end
						frame.key = nil
					end
				end
				i = close + 1

			elseif b == BYTE.OPEN_BRACE then
				-- Enter a JSON object and classify what this object represents.
				local parent = stack[depth]
				local key = parent and parent.key
				if parent then parent.key = nil end
				depth = depth + 1
				stack[depth] = {
					nodes = depth == 2 and key == KEY_NODES, -- root.nodes
					node = parent ~= nil and parent.nodes == true, -- root.nodes.<name>
					collect = parent ~= nil and parent.node == true and (key == KEY_LOCKED or key == KEY_ORIGINAL),
				}
				i = i + 1

			elseif b == BYTE.CLOSE_BRACE then
				-- Leaving an object: if it was locked/original, try to emit a link.
				local frame = stack[depth]
				if frame and frame.collect then add_lock_link(links, frame) end
				stack[depth] = nil
				if depth > 0 then depth = depth - 1 end
				i = i + 1

			else
				-- `[`, numbers, bools, null etc. consume a pending key; `:`/`,`/space don't.
				if b == BYTE.OPEN_SQUARE or (b ~= BYTE.COLON and b ~= BYTE.COMMA and not is_ascii_space(b)) then
					local frame = stack[depth]
					if frame then frame.key = nil end
				end
				i = i + 1
			end
		end
	end

	return links
end

--- Return cached links only for an actual `flake.lock` buffer.
---@param bufnr integer Buffer handle
---@return table<integer, url-open.Link[]>|nil links_by_row Cached row map, or nil when buffer is not flake.lock
local function lock_links(bufnr)
	local name = api.nvim_buf_get_name(bufnr)
	if name == "flake.lock" or str_find(name, "[/\\]flake%.lock$") then
		return buffer_scan(bufnr, build_lock_links)
	end
end

-- ============================================================================
-- Parser
-- ============================================================================

---@type url-open.Parser
return {
	parse = function(_, _, bufnr, row)
		local links = lock_links(bufnr)
		return links and links[row]
	end,

	pattern = {
		"%f[%w_]github:([A-Za-z0-9%-]+/[A-Za-z0-9._%-]+)",
		"%f[%w_]gitlab:([%w._%-%%]+/[%w._%-]+)", -- %2F = subgroup separator
		"%f[%w_]sourcehut:(~[A-Za-z0-9._%-]+/[A-Za-z0-9._%-]+)",
		"%f[%w_]nixpkgs#([A-Za-z0-9._%-]+)",
	},

	resolve = function(_, match, line)
		local ref = match.captures[1]
		if type(ref) ~= "string" then return nil end
		ref = trim_trailing_punctuation(ref)
		if ref == "" then return nil end

		local value = match.value
		local prefix, url

		-- Pick URL builder by flake ref prefix.
		if str_sub(value, 1, #GITHUB) == GITHUB then
			prefix = GITHUB
			local host = reference_host(line, match, GITHUB_HOST)
			local owner, repo = split_reference(ref)
			if not (host and owner and repo and is_valid_github_owner(owner) and is_valid_component(repo, MAX_REPO_LEN)) then
				return nil
			end
			url = "https://" .. host .. "/" .. owner .. "/" .. repo

		elseif str_sub(value, 1, #GITLAB) == GITLAB then
			prefix = GITLAB
			local host = reference_host(line, match, GITLAB_HOST)
			local owner, repo = split_reference(ref)
			owner = owner and decode_gitlab_owner(owner) or nil
			if not (host and owner and repo and is_valid_component(repo, MAX_REPO_LEN)) then
				return nil
			end
			url = "https://" .. host .. "/" .. owner .. "/" .. repo

		elseif str_sub(value, 1, #SOURCEHUT) == SOURCEHUT then
			prefix = SOURCEHUT
			local host = reference_host(line, match, SOURCEHUT_HOST)
			local owner, repo = split_reference(ref)
			if not (host and owner and repo and str_byte(owner, 1) == BYTE.TILDE
				and is_valid_component(str_sub(owner, 2), MAX_OWNER_LEN)
				and is_valid_component(repo, MAX_REPO_LEN)) then
				return nil
			end
			url = "https://" .. host .. "/" .. owner .. "/" .. repo

		else
			prefix = NIXPKGS
			url = NIXPKGS_URL .. ref
		end

		local col_start = match.col_start + #prefix
		return { col_start = col_start, col_end = col_start + #ref, target = url, kind = "url" }
	end,
}
