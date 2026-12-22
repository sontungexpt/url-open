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
local is_ascii_lower_alnum = shared.is_ascii_lower_alnum
local is_ascii_alpha = shared.is_ascii_alpha
local is_ascii_alnum = shared.is_ascii_alnum
local is_horizontal_space = shared.is_horizontal_space

local DOCKER_USER_URL = "https://hub.docker.com/r/"
local DOCKER_IMAGE_URL = "https://hub.docker.com/_/"

local MAX_NAME_LEN = 255
local MAX_TAG_LEN = 128
local MIN_DIGEST_HEX_LEN = 32

local BYTE = shared.BYTE

-- Dockerfile instructions are case-insensitive.
-- Captures:
--   1. 0-based reference start + 1 (Lua position)
--   2. image reference
local IMAGE_PATTERN = "^[ \t]*[Ff][Rr][Oo][Mm][ \t]+()([%w%._:/@%+%-]+)"
local PLATFORM_PATTERN =
	"^[ \t]*[Ff][Rr][Oo][Mm][ \t]+%-%-platform=[^ \t]+[ \t]+()([%w%._:/@%+%-]+)"

-- ============================================================================
-- Validation
-- ============================================================================

--- Validate a Docker repository name component.
---
--- Supports Docker's separators:
---   * Single period: `my.image`
---   * Single or double underscore: `my_image`, `my__image`
---   * One or more hyphens: `my-image`, `my--image`
---@param value string
---@return boolean
local function is_valid_component(value)
	local len = #value

	if len == 0
		or not is_ascii_lower_alnum(str_byte(value, 1))
		or not is_ascii_lower_alnum(str_byte(value, len))
	then
		return false
	end

	local index = 1

	while index <= len do
		local byte = str_byte(value, index)

		if is_ascii_lower_alnum(byte) then
			index = index + 1

		elseif byte == BYTE.DOT then
			index = index + 1

			if not is_ascii_lower_alnum(str_byte(value, index)) then
				return false
			end

		elseif byte == BYTE.UNDERSCORE then
			index = index + 1

			if str_byte(value, index) == BYTE.UNDERSCORE then
				index = index + 1
			end

			if not is_ascii_lower_alnum(str_byte(value, index)) then
				return false
			end

		elseif byte == BYTE.HYPHEN then
			repeat
				index = index + 1
			until str_byte(value, index) ~= BYTE.HYPHEN

			if not is_ascii_lower_alnum(str_byte(value, index)) then
				return false
			end

		else
			return false
		end
	end

	return true
end

---@param tag string
---@return boolean
local function is_valid_tag(tag)
	return #tag > 0
		and #tag <= MAX_TAG_LEN
		and str_find(tag, "^[A-Za-z0-9_][A-Za-z0-9_.%-]*$") ~= nil
end

--- Validate a digest algorithm.
---@param algorithm string
---@return boolean
local function is_valid_digest_algorithm(algorithm)
	local len = #algorithm

	if len == 0 or not is_ascii_alpha(str_byte(algorithm, 1)) then
		return false
	end

	local index = 1

	while index <= len do
		local byte = str_byte(algorithm, index)

		if is_ascii_alnum(byte) then
			index = index + 1
		elseif byte == BYTE.HYPHEN or byte == BYTE.UNDERSCORE or byte == BYTE.DOT or byte == BYTE.PLUS then
			index = index + 1

			if not is_ascii_alpha(str_byte(algorithm, index)) then
				return false
			end
		else
			return false
		end
	end

	return true
end

---@param digest string
---@return boolean
local function is_valid_digest(digest)
	local colon = str_find(digest, ":", 1, true)

	if not colon then
		return false
	end

	local algorithm = str_sub(digest, 1, colon - 1)
	local encoded = str_sub(digest, colon + 1)

	return is_valid_digest_algorithm(algorithm)
		and #encoded >= MIN_DIGEST_HEX_LEN
		and #encoded % 2 == 0
		and str_find(encoded, "^[%x]+$") ~= nil
end

-- ============================================================================
-- Reference parsing
-- ============================================================================

--- Extract and validate the repository name from an image reference.
---
--- Supports:
---   * `image`
---   * `image:tag`
---   * `image@sha256:digest`
---   * `image:tag@sha256:digest`
---
---@param ref string
---@return string|nil name repository name without tag or digest
local function parse_reference(ref)
	if ref == "" then
		return nil
	end

	local name_end = #ref

	-- Digest is always the final reference component.
	local at = str_find(ref, "@", 1, true)

	if at then
		if str_find(ref, "@", at + 1, true)
			or not is_valid_digest(str_sub(ref, at + 1))
		then
			return nil
		end

		name_end = at - 1
	end

	-- A colon after the last slash separates the optional tag.
	local last_slash = 0
	local slash = str_find(ref, "/", 1, true)

	while slash and slash < name_end do
		last_slash = slash
		slash = str_find(ref, "/", slash + 1, true)
	end

	local colon = str_find(ref, ":", last_slash + 1, true)

	if colon and colon < name_end then
		local tag = str_sub(ref, colon + 1, name_end)

		if not is_valid_tag(tag) then
			return nil
		end

		name_end = colon - 1
	end

	local name = str_sub(ref, 1, name_end)

	if name == "" or #name > MAX_NAME_LEN then
		return nil
	end

	return name
end

--- Resolve an unqualified Docker Hub repository.
---
--- Single-component names refer to official images.
--- Two-component names refer to namespace/repository.
---
--- Explicit registry domains, ports, and localhost references are rejected.
---
---@param name string
---@return string|nil url
local function resolve_hub(name)
	local slash = str_find(name, "/", 1, true)
	local namespace, repository

	if slash then
		if str_find(name, "/", slash + 1, true) then
			return nil
		end

		namespace = str_sub(name, 1, slash - 1)
		repository = str_sub(name, slash + 1)

		-- Reject registry-qualified references.
		if namespace == "localhost"
			or str_find(namespace, ".", 1, true)
			or str_find(namespace, ":", 1, true)
		then
			return nil
		end

		if not is_valid_component(namespace) then
			return nil
		end
	else
		repository = name
	end

	if not is_valid_component(repository) then
		return nil
	end

	-- `scratch` is a special Docker build image, not a Hub repository.
	if not namespace and repository == "scratch" then
		return nil
	end

	-- Docker Hub's official namespace is `library`.
	if not namespace or namespace == "library" then
		return DOCKER_IMAGE_URL .. repository .. "/"
	end

	return DOCKER_USER_URL .. namespace .. "/" .. repository .. "/"
end

-- ============================================================================
-- Parser
-- ============================================================================

---@type url-open.Parser
return {
	pattern = {
		PLATFORM_PATTERN,
		IMAGE_PATTERN,
	},

	resolve = function(_, match, line)
		local pos, ref = match.captures[1], match.captures[2]

		if type(pos) ~= "number" or type(ref) ~= "string" then
			return nil
		end

		-- Do not accept partial tokens such as `alpine#invalid`.
		local next_byte = str_byte(line, match.col_end + 1)

		if next_byte and not is_horizontal_space(next_byte) then
			return nil
		end

		local name = parse_reference(ref)

		if not name then
			return nil
		end

		local url = resolve_hub(name)

		if not url then
			return nil
		end

		local col_start = pos - 1

		return {
			col_start = col_start,
			col_end = col_start + #name,
			target = url,
			kind = "url",
		}
	end,
}
