--- Docker/container image references in Dockerfiles.

local str_find, str_match, str_sub = string.find, string.match, string.sub

local shared = require("url-open.parsers.shared.util")
local trim_punctuation = shared.trim_trailing_punctuation

local DOCKER_USER_URL = "https://hub.docker.com/r/"
local DOCKER_IMAGE_URL = "https://hub.docker.com/_/"

local PATTERNS = { "^FROM%s+[%w%.%-_:/]+" }

--- Reject registry-qualified images such as ghcr.io/owner/image:tag.
local function is_hub(name)
	local slash = str_find(name, "/", 1, true)
	local registry = slash and str_sub(name, 1, slash - 1) or ""
	return not (str_find(registry, ".", 1, true) or str_find(registry, ":", 1, true))
end

--- Get the image name before its tag.
local function name_before_tag(ref)
	local last = 0
	local slash = str_find(ref, "/", 1, true)
	while slash do
		last = slash
		slash = str_find(ref, "/", slash + 1, true)
	end

	local colon = str_find(ref, ":", last + 1, true)
	if not colon then return nil end
	return str_sub(ref, 1, colon - 1)
end

--- @type url-open.Parser
return {
	pattern = PATTERNS,
	resolve = function (_, match)
		local _, _, pos = str_find(match.value, "^FROM%s+()")
		if not pos then return nil end

		local ref = str_match(str_sub(match.value, pos), "^[%w%.%-_:/]+")
		if not ref then return nil end

		local raw = name_before_tag(ref)
		if not raw then return nil end

		local name = trim_punctuation(raw)
		if name == "" then return nil end
		if not is_hub(name) then return nil end

		local prefix = str_find(name, "/", 1, true) and DOCKER_USER_URL or DOCKER_IMAGE_URL
		local col = match.col_start + pos - 1
		return {
			col_start = col,
			col_end = col + #name,
			url = prefix .. name .. "/",
		}
	end,
}
