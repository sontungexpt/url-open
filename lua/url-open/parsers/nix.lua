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

local str_byte, str_find = string.byte, string.find
local str_sub, str_gsub = string.sub, string.gsub
local tbl_concat = table.concat

local shared = require("url-open.parsers.shared")
local buffer_scan = shared.create_buffer_scan()
local trim_trailing_punctuation = shared.trim_trailing_punctuation
local is_ascii_alnum = shared.is_ascii_alnum
local is_ascii_identifier_byte = shared.is_ascii_identifier_byte
local is_ascii_space = shared.is_ascii_space
local skip_space = shared.skip_space

-- ============================================================================
-- Constants
-- ============================================================================

local GITHUB = "github:"
local GITLAB = "gitlab:"
local SOURCEHUT = "sourcehut:"
local NIXPKGS = "nixpkgs#"

local GITHUB_HOST = "github.com"
local GITLAB_HOST = "gitlab.com"
local SOURCEHUT_HOST = "git.sr.ht"

local NIXPKGS_URL = "https://search.nixos.org/packages?channel=unstable&show="

local BYTE = shared.BYTE

local MAX_OWNER_LEN = 39
local MAX_REPO_LEN = 100
local MAX_HOST_LEN = 253
local MAX_HOST_LABEL_LEN = 63

-- JSON object-key identifiers.
local KEY_NODES = 1
local KEY_LOCKED = 2
local KEY_ORIGINAL = 3
local KEY_OWNER = 4
local KEY_REPO = 5
local KEY_TYPE = 6
local KEY_HOST = 7

-- ============================================================================
-- Reference patterns
-- ============================================================================

local GITHUB_PATTERN =
	"%f[%w_]github:([A-Za-z0-9%-]+/[A-Za-z0-9._%-]+)"

-- `%2F` represents an encoded subgroup separator in GitLab references.
local GITLAB_PATTERN =
	"%f[%w_]gitlab:([%w._%-%%]+/[%w._%-]+)"

local SOURCEHUT_PATTERN =
	"%f[%w_]sourcehut:(~[A-Za-z0-9._%-]+/[A-Za-z0-9._%-]+)"

local NIXPKGS_PATTERN =
	"%f[%w_]nixpkgs#([A-Za-z0-9._%-]+)"

-- ============================================================================
-- Validation
-- ============================================================================

--- Validate GitHub username or organization naming rules.
---@param owner string
---@return boolean
local function is_valid_github_owner(owner)
	local len = #owner

	if len == 0 or len > MAX_OWNER_LEN then
		return false
	end

	if not is_ascii_alnum(str_byte(owner, 1))
		or not is_ascii_alnum(str_byte(owner, len))
	then
		return false
	end

	for index = 1, len do
		local byte = str_byte(owner, index)

		if byte == BYTE.HYPHEN then
			if str_byte(owner, index - 1) == HYPHEN
				or str_byte(owner, index + 1) == BYTE.HYPHEN
			then
				return false
			end
		elseif not is_ascii_alnum(byte) then
			return false
		end
	end

	return true
end

--- Validate a repository or namespace component.
---@param value string
---@param max_len? integer
---@return boolean
local function is_valid_component(value, max_len)
	local len = #value

	if len == 0 or len > (max_len or MAX_REPO_LEN)
		or value == "." or value == ".."
	then
		return false
	end

	local has_alnum = false

	for index = 1, len do
		local byte = str_byte(value, index)

		if not is_ascii_identifier_byte(byte) then
			return false
		end

		if is_ascii_alnum(byte) then
			has_alnum = true
		end
	end

	return has_alnum
end

--- Validate a hostname, including custom hosting instances.
---@param host string
---@return boolean
local function is_valid_host(host)
	local len = #host

	if len == 0 or len > MAX_HOST_LEN then
		return false
	end

	local label_start = 1

	for index = 1, len + 1 do
		local byte = index <= len and str_byte(host, index) or BYTE.DOT

		if byte == BYTE.DOT then
			local label_len = index - label_start

			if label_len == 0 or label_len > MAX_HOST_LABEL_LEN
				or not is_ascii_alnum(str_byte(host, label_start))
				or not is_ascii_alnum(str_byte(host, index - 1))
			then
				return false
			end

			label_start = index + 1
		elseif not is_ascii_alnum(byte) and byte ~= BYTE.HYPHEN then
			return false
		end
	end

	return true
end

--- Split a reference into exactly two literal path components.
---@param ref string
---@return string|nil owner
---@return string|nil repo
local function split_reference(ref)
	local slash = str_find(ref, "/", 1, true)

	if not slash or str_find(ref, "/", slash + 1, true) then
		return nil
	end

	return str_sub(ref, 1, slash - 1), str_sub(ref, slash + 1)
end

--- Decode GitLab's percent-encoded subgroup separators.
---@param owner string
---@return string|nil
local function decode_gitlab_owner(owner)
	local decoded = str_gsub(owner, "%%2[Ff]", "/")

	-- No other percent-encoded forms are supported by this parser.
	if str_find(decoded, "%", 1, true) then
		return nil
	end

	local first = 1

	while true do
		local slash = str_find(decoded, "/", first, true)
		local component = slash
			and str_sub(decoded, first, slash - 1)
			or str_sub(decoded, first)

		if not is_valid_component(component) then
			return nil
		end

		if not slash then
			break
		end

		first = slash + 1
	end

	return decoded
end

-- ============================================================================
-- Host resolution
-- ============================================================================

--- Read an optional `host` query parameter following a flake reference.
---@param line string
---@param match url-open.PatternMatch
---@param default string
---@return string|nil
local function reference_host(line, match, default)
	local tail = str_sub(line, match.col_end + 1)

	-- Limit inspection to the current reference token.
	local stop = str_find(tail, "[%s\"'`]")
	if stop then
		tail = str_sub(tail, 1, stop - 1)
	end

	local _, finish, host =
		str_find(tail, "[?&]host=([A-Za-z0-9%.%-]+)")

	if not host then
		return str_find(tail, "[?&]host=") and nil or default
	end

	local next_byte = str_byte(tail, finish + 1)

	if next_byte and next_byte ~= BYTE.AMPERSAND then
		return nil
	end

	return is_valid_host(host) and host or nil
end

-- ============================================================================
-- flake.lock JSON scanning
-- ============================================================================

---@class url-open.parser.Nix.LockFrame
---@field nodes boolean
---@field node boolean
---@field collect boolean
---@field key? integer
---@field type? string
---@field owner? string
---@field repo? string
---@field repo_row? integer
---@field repo_col? integer
---@field host? string

---@param text string
---@param first integer
---@param last integer
---@param value string
---@return boolean
local function json_key_equals(text, first, last, value)
	return last - first + 1 == #value
		and str_sub(text, first, last) == value
end

--- Identify only JSON keys relevant to the lock-file structure.
---@param text string
---@param first integer
---@param last integer
---@param frame url-open.parser.Nix.LockFrame
---@param depth integer
---@return integer|nil
local function json_key_kind(text, first, last, frame, depth)
	if depth == 1 then
		if json_key_equals(text, first, last, "nodes") then
			return KEY_NODES
		end
	elseif frame.node then
		if json_key_equals(text, first, last, "locked") then
			return KEY_LOCKED
		end

		if json_key_equals(text, first, last, "original") then
			return KEY_ORIGINAL
		end
	elseif frame.collect then
		if json_key_equals(text, first, last, "owner") then
			return KEY_OWNER
		end

		if json_key_equals(text, first, last, "repo") then
			return KEY_REPO
		end

		if json_key_equals(text, first, last, "type") then
			return KEY_TYPE
		end

		if json_key_equals(text, first, last, "host") then
			return KEY_HOST
		end
	end
end

---@param links table<integer, url-open.Link[]>
---@param frame url-open.parser.Nix.LockFrame
local function add_lock_link(links, frame)
	if frame.type ~= "github"
		or type(frame.owner) ~= "string"
		or type(frame.repo) ~= "string"
		or not frame.repo_row
		or not is_valid_github_owner(frame.owner)
		or not is_valid_component(frame.repo, MAX_REPO_LEN)
	then
		return
	end

	local host = frame.host or GITHUB_HOST

	if not is_valid_host(host) then
		return
	end

	local row_links = links[frame.repo_row]

	if not row_links then
		row_links = {}
		links[frame.repo_row] = row_links
	end

	row_links[#row_links + 1] = {
		col_start = frame.repo_col,
		col_end = frame.repo_col + #frame.repo,
		target = "https://" .. host .. "/" .. frame.owner .. "/" .. frame.repo,
		kind = "url",
	}
end

--- Build GitHub links from `locked` and `original` node objects.
---
--- Object scope is tracked explicitly, so fields from different nodes
--- or different specifications cannot accidentally be combined.
---
--- The scan is performed only once per changedtick by `buffer_scan`.
---@param bufnr integer
---@return table<integer, url-open.Link[]>
local function build_lock_links(bufnr)
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)

	if #lines == 0 then
		return {}
	end

	local text = tbl_concat(lines, "\n")
	local text_len = #text

	---@type table<integer, url-open.Link[]>
	local links = {}

	---@type url-open.parser.Nix.LockFrame[]
	local stack = {}
	local depth = 0

	local index = 1
	local row, line_index, line_start = 0, 1, 1
	local next_line_start = #(lines[1] or "") + 2

	while index <= text_len do
		-- Maintain the original zero-based row and byte-column positions.
		while line_index < #lines and index >= next_line_start do
			line_index = line_index + 1
			row = line_index - 1
			line_start = next_line_start
			next_line_start = line_start + #lines[line_index] + 1
		end

		local byte = str_byte(text, index)

		if byte == BYTE.DOUBLE_QUOTE then
			local close = shared.find_quote_end(text, index, BYTE.BACKSLASH)

			if not close then
				break
			end

			-- Determine whether the string is an object key or value.
			local after = skip_space(text, close + 1)

			local frame = stack[depth]

			if frame then
				if str_byte(text, after) == BYTE.COLON then
					frame.key = json_key_kind(
						text,
						index + 1,
						close - 1,
						frame,
						depth
					)
				else
					local key = frame.key

					if frame.collect then
						if key == KEY_OWNER then
							frame.owner = str_sub(text, index + 1, close - 1)

						elseif key == KEY_REPO then
							frame.repo = str_sub(text, index + 1, close - 1)
							frame.repo_row = row
							frame.repo_col = index - line_start + 1

						elseif key == KEY_TYPE then
							frame.type = str_sub(text, index + 1, close - 1)

						elseif key == KEY_HOST then
							frame.host = str_sub(text, index + 1, close - 1)
						end
					end

					frame.key = nil
				end
			end

			index = close + 1

		elseif byte == BYTE.OPEN_BRACE then
			local parent = stack[depth]
			local key = parent and parent.key

			if parent then
				parent.key = nil
			end

			local child_depth = depth + 1

			---@type url-open.parser.Nix.LockFrame
			stack[child_depth] = {
				-- The root's `nodes` object contains node objects.
				nodes = depth == 1 and key == KEY_NODES,

				-- Each direct object inside `nodes` represents one node.
				node = parent ~= nil and parent.nodes or false,

				-- Only these direct node properties contain fetcher metadata.
				collect = parent ~= nil
					and parent.node
					and (key == KEY_LOCKED or key == KEY_ORIGINAL)
					or false,
			}

			depth = child_depth
			index = index + 1

		elseif byte == BYTE.CLOSE_BRACE then
			local frame = stack[depth]

			if frame and frame.collect then
				add_lock_link(links, frame)
			end

			stack[depth] = nil
			depth = depth - 1
			index = index + 1

		elseif byte == BYTE.OPEN_SQUARE then
			-- Arrays are not lock-node metadata objects.
			local frame = stack[depth]

			if frame then
				frame.key = nil
			end

			index = index + 1

		else
			-- Colons and commas preserve the pending key; primitive values
			-- consume it. Whitespace is ignored.
			if byte ~= BYTE.COLON and byte ~= BYTE.COMMA and not is_ascii_space(byte) then
				local frame = stack[depth]

				if frame then
					frame.key = nil
				end
			end

			index = index + 1
		end
	end

	return links
end

--- Return cached links only for an actual `flake.lock` buffer.
---@param bufnr integer
---@return table<integer, url-open.Link[]>|nil
local function lock_links(bufnr)
	local name = api.nvim_buf_get_name(bufnr)

	if name ~= "flake.lock"
		and not str_find(name, "[/\\\\]flake%.lock$")
	then
		return nil
	end

	return buffer_scan(bufnr, build_lock_links)
end

-- ============================================================================
-- Flake reference resolution
-- ============================================================================

---@type url-open.Parser
return {
	parse = function(_, _, bufnr, row)
		local links = lock_links(bufnr)
		return links and links[row]
	end,

	pattern = {
		GITHUB_PATTERN,
		GITLAB_PATTERN,
		SOURCEHUT_PATTERN,
		NIXPKGS_PATTERN,
	},

	resolve = function(_, match, line)
		local ref = match.captures[1]

		if type(ref) ~= "string" then
			return nil
		end

		ref = trim_trailing_punctuation(ref)

		if ref == "" then
			return nil
		end

		local value = match.value
		local prefix, host, url

		-- GitHub.
		if str_sub(value, 1, #GITHUB) == GITHUB then
			prefix = GITHUB
			host = reference_host(line, match, GITHUB_HOST)

			local owner, repo = split_reference(ref)

			if not host or not owner
				or not is_valid_github_owner(owner)
				or not is_valid_component(repo, MAX_REPO_LEN)
			then
				return nil
			end

			url = "https://" .. host .. "/" .. owner .. "/" .. repo

		-- GitLab, including URL-encoded nested subgroup paths.
		elseif str_sub(value, 1, #GITLAB) == GITLAB then
			prefix = GITLAB
			host = reference_host(line, match, GITLAB_HOST)

			local owner, repo = split_reference(ref)

			if not host or not owner then
				return nil
			end

			owner = decode_gitlab_owner(owner)

			if not owner or not is_valid_component(repo, MAX_REPO_LEN) then
				return nil
			end

			url = "https://" .. host .. "/" .. owner .. "/" .. repo

		-- SourceHut.
		elseif str_sub(value, 1, #SOURCEHUT) == SOURCEHUT then
			prefix = SOURCEHUT
			host = reference_host(line, match, SOURCEHUT_HOST)

			local owner, repo = split_reference(ref)

			if not host or not owner or str_byte(owner, 1) ~= BYTE.TILDE then
				return nil
			end

			if not is_valid_component(str_sub(owner, 2), MAX_OWNER_LEN)
				or not is_valid_component(repo, MAX_REPO_LEN)
			then
				return nil
			end

			url = "https://" .. host .. "/" .. owner .. "/" .. repo

		-- Nixpkgs package search.
		else
			prefix = NIXPKGS
			url = NIXPKGS_URL .. ref
		end

		-- Highlight the reference body, excluding the flake scheme.
		local col_start = match.col_start + #prefix

		return {
			col_start = col_start,
			col_end = col_start + #ref,
			target = url,
			kind = "url",
		}
	end,
}
