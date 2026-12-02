--- Flake references, nixpkgs install targets, and flake.lock GitHub nodes.

local api = vim.api

local str_byte, str_find = string.byte, string.find
local str_sub, str_gsub = string.sub, string.gsub
local tbl_concat = table.concat

local buffer_scan = require("url-open.parsers.shared.util").create_buffer_scan()
local trim_punctuation = require("url-open.parsers.shared.util").trim_trailing_punctuation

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

local DOT, HYPHEN, UNDERSCORE = 46, 45, 95
local COLON, DOUBLE_QUOTE, BACKSLASH = 58, 34, 92

local MAX_OWNER_LEN = 39
local MAX_REPO_LEN = 100
local MAX_HOST_LEN = 253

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

---@param byte integer|nil
---@return boolean
local function is_ascii_alnum(byte)
	return byte ~= nil
		and ((byte >= 48 and byte <= 57)
			or (byte >= 65 and byte <= 90)
			or (byte >= 97 and byte <= 122))
end

---@param byte integer|nil
---@return boolean
local function is_repo_char(byte)
	return is_ascii_alnum(byte)
		or byte == DOT
		or byte == HYPHEN
		or byte == UNDERSCORE
end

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

		if byte == HYPHEN then
			if str_byte(owner, index - 1) == HYPHEN
				or str_byte(owner, index + 1) == HYPHEN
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

		if not is_repo_char(byte) then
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
		local byte = index <= len and str_byte(host, index) or DOT

		if byte == DOT then
			local label_len = index - label_start

			if label_len == 0 or label_len > 63
				or not is_ascii_alnum(str_byte(host, label_start))
				or not is_ascii_alnum(str_byte(host, index - 1))
			then
				return false
			end

			label_start = index + 1
		elseif not is_ascii_alnum(byte) and byte ~= HYPHEN then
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

	if next_byte and next_byte ~= 38 then
		return nil
	end

	return is_valid_host(host) and host or nil
end

-- ============================================================================
-- flake.lock JSON scanning
-- ============================================================================

--- Find the closing quote of a JSON string.
---
--- Escaped quotes are skipped. JSON strings cannot contain raw newlines.
---@param text string
---@param open integer
---@return integer|nil
local function json_string_end(text, open)
	local index = open + 1
	local len = #text

	while index <= len do
		local byte = str_byte(text, index)

		if byte == DOUBLE_QUOTE then
			return index
		end

		if byte == BACKSLASH then
			index = index + 2
		else
			index = index + 1
		end
	end
end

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
---@param frame table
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
---@param frame table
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
		url = "https://" .. host .. "/" .. frame.owner .. "/" .. frame.repo,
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

		if byte == DOUBLE_QUOTE then
			local close = json_string_end(text, index)

			if not close then
				break
			end

			-- Determine whether the string is an object key or value.
			local after = close + 1

			while true do
				local next_byte = str_byte(text, after)

				if next_byte == 32 or next_byte == 9
					or next_byte == 10 or next_byte == 13
				then
					after = after + 1
				else
					break
				end
			end

			local frame = stack[depth]

			if frame then
				if str_byte(text, after) == COLON then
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

		elseif byte == 123 then -- {
			local parent = stack[depth]
			local key = parent and parent.key

			if parent then
				parent.key = nil
			end

			local child_depth = depth + 1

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

		elseif byte == 125 then -- }
			local frame = stack[depth]

			if frame and frame.collect then
				add_lock_link(links, frame)
			end

			stack[depth] = nil
			depth = depth - 1
			index = index + 1

		elseif byte == 91 then -- [
			-- Arrays are not lock-node metadata objects.
			local frame = stack[depth]

			if frame then
				frame.key = nil
			end

			index = index + 1

		else
			-- Colons and commas preserve the pending key; primitive values
			-- consume it. Whitespace is ignored.
			if byte ~= 58 and byte ~= 44
				and byte ~= 32 and byte ~= 9
				and byte ~= 10 and byte ~= 13
			then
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

		ref = trim_punctuation(ref)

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

			if not host or not owner or str_byte(owner, 1) ~= 126 then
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
			url = url,
		}
	end,
}
