--- Dockerfile parser: finds Docker Hub image references in `FROM` instructions.
---
--- Supported formats (examples):
---   FROM ubuntu
---   FROM ubuntu:24.04
---   FROM ubuntu@sha256:<digest>
---   FROM user/image:tag
---   FROM --platform=linux/amd64 alpine
---   FROM --platform=$BUILDPLATFORM golang:1.24 AS build
---
--- Behavior:
---   - Resolves only unqualified Docker Hub image names.
---   - Skips registry-qualified refs, dynamic refs, and `scratch`.
---   - Validates tag/digest syntax but links to the image page (without tag/digest).
---   - Uses Docker Hub `/_/` namespace for official images.
---
--- API:
---   pattern = { ... }
---   resolve(parser, match) -> url-open.Link|nil
---
--- @module 'url-open.parsers.docker'

local str_byte, str_find, str_sub = string.byte, string.find, string.sub

local shared = require("url-open.parsers.shared")
local is_ascii_alpha = shared.is_ascii_alpha
local is_ascii_alnum = shared.is_ascii_alnum
local is_ascii_lower_alnum = shared.is_ascii_lower_alnum
local is_horizontal_space = shared.is_horizontal_space
local BYTE = shared.BYTE

local DOCKER_USER_URL = "https://hub.docker.com/r/"
local DOCKER_IMAGE_URL = "https://hub.docker.com/_/"

--- Validate a Docker repo name component (lowercase alnum, separators . _ __ -+).
---@param value string
---@return boolean ok
local function is_valid_component(value)
	local len = #value
	if len == 0 or not is_ascii_lower_alnum(str_byte(value, 1)) or not is_ascii_lower_alnum(str_byte(value, len)) then
		return false
	end

	local i = 1
	while i <= len do
		local b = str_byte(value, i)
		if is_ascii_lower_alnum(b) then
			i = i + 1
		elseif b == BYTE.DOT then
			i = i + 1
			if not is_ascii_lower_alnum(str_byte(value, i)) then return false end
		elseif b == BYTE.UNDERSCORE then
			i = i + 1
			if str_byte(value, i) == BYTE.UNDERSCORE then i = i + 1 end
			if not is_ascii_lower_alnum(str_byte(value, i)) then return false end
		elseif b == BYTE.HYPHEN then
			repeat i = i + 1 until str_byte(value, i) ~= BYTE.HYPHEN
			if not is_ascii_lower_alnum(str_byte(value, i)) then return false end
		else
			return false
		end
	end
	return true
end

---@param tag string
---@return boolean ok
local function is_valid_tag(tag)
	return #tag > 0 and #tag <= 128 and str_find(tag, "^[A-Za-z0-9_][A-Za-z0-9_.%-]*$") ~= nil
end

---@param algorithm string
---@return boolean ok
local function is_valid_digest_algorithm(algorithm)
	local len = #algorithm
	if len == 0 or not is_ascii_alpha(str_byte(algorithm, 1)) then return false end

	local i = 1
	while i <= len do
		local b = str_byte(algorithm, i)
		if is_ascii_alnum(b) then
			i = i + 1
		elseif b == BYTE.HYPHEN or b == BYTE.UNDERSCORE or b == BYTE.DOT or b == BYTE.PLUS then
			i = i + 1
			if not is_ascii_alpha(str_byte(algorithm, i)) then return false end -- separator must be followed by alpha
		else
			return false
		end
	end
	return true
end

---@param digest string
---@return boolean ok
local function is_valid_digest(digest)
	local colon = str_find(digest, ":", 1, true)
	if not colon then return false end
	local algorithm = str_sub(digest, 1, colon - 1)
	local encoded = str_sub(digest, colon + 1)
	return is_valid_digest_algorithm(algorithm)
		and #encoded >= 32 and #encoded % 2 == 0
		and str_find(encoded, "^[%x]+$") ~= nil
end

--- Extract repo name from image ref (strips tag/digest). Returns nil when invalid.
---@param ref string
---@return string|nil name
local function parse_image_reference(ref)
	if ref == "" then return nil end

	local name_end = #ref
	local at = str_find(ref, "@", 1, true)
	if at then
		if str_find(ref, "@", at + 1, true) or not is_valid_digest(str_sub(ref, at + 1)) then return nil end
		name_end = at - 1
	end

	-- Tag is after last ':' that comes after last '/'.
	local last_slash = 0
	local slash = str_find(ref, "/", 1, true)
	while slash and slash < name_end do
		last_slash = slash
		slash = str_find(ref, "/", slash + 1, true)
	end

	local colon = str_find(ref, ":", last_slash + 1, true)
	if colon and colon < name_end then
		if not is_valid_tag(str_sub(ref, colon + 1, name_end)) then return nil end
		name_end = colon - 1
	end

	local name = str_sub(ref, 1, name_end)
	if name == "" or #name > 255 then return nil end
	return name
end

--- Resolve unqualified Docker Hub name to URL.
---@param name string
---@return string|nil url
local function resolve_docker_hub_url(name)
	local slash = str_find(name, "/", 1, true)
	local namespace, repo

	if slash then
		if str_find(name, "/", slash + 1, true) then return nil end
		namespace, repo = str_sub(name, 1, slash - 1), str_sub(name, slash + 1)
		-- Reject registry-qualified refs (domain/port/localhost).
		if namespace == "localhost" or str_find(namespace, ".", 1, true) or str_find(namespace, ":", 1, true) then
			return nil
		end
		if not is_valid_component(namespace) then return nil end
	else
		repo = name
	end

	if not is_valid_component(repo) then return nil end
	if not namespace and repo == "scratch" then return nil end

	if not namespace or namespace == "library" then
		return DOCKER_IMAGE_URL .. repo .. "/"
	end
	return DOCKER_USER_URL .. namespace .. "/" .. repo .. "/"
end

---@type url-open.Parser
return {
	-- 1=1-based ref start, 2=image ref
	pattern = {
		"^[ \t]*[Ff][Rr][Oo][Mm][ \t]+%-%-platform=[^ \t]+[ \t]+()([%w%._:/@%+%-]+)",
		"^[ \t]*[Ff][Rr][Oo][Mm][ \t]+()([%w%._:/@%+%-]+)",
	},

	resolve = function(_, match, line)
		local pos, ref = match.captures[1], match.captures[2]
		if type(pos) ~= "number" or type(ref) ~= "string" then return nil end

		-- Reject partial tokens (e.g. `alpine#invalid`).
		local next_byte = str_byte(line, match.col_end + 1)
		if next_byte and not is_horizontal_space(next_byte) then return nil end

		local name = parse_image_reference(ref)
		if not name then return nil end
		local url = resolve_docker_hub_url(name)
		if not url then return nil end

		local col_start = pos - 1
		return { col_start = col_start, col_end = col_start + #name, target = url, kind = "url" }
	end,
}
