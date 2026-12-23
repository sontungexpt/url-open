--- Gradle catalog alias parser: resolves `libs.*` accessors in build.gradle(.kts).
---
--- Supported:
---   implementation(libs.guava)
---   implementation(libs.commons.lang3)
---   alias(libs.plugins.kotlin.jvm)
---
--- Behavior:
---   - Finds `libs.<accessor...>` in Gradle build files.
---   - Resolves alias from nearest `gradle/libs.versions.toml` (or `libs.versions.toml`).
---   - Maps library aliases to artifact URLs, plugin aliases to plugin marker URLs.
---   - Skips `libs.bundles.*` and `libs.versions.*`.
---
--- @module 'url-open.parsers.jvm.gradle-alias'

local api, fs, uv = vim.api, vim.fs, (vim.uv or vim.loop)
local str_find, str_gmatch, str_match, str_sub = string.find, string.gmatch, string.match, string.sub
local str_lower, str_gsub = string.lower, string.gsub

local lazy = require("url-open.util.lazy")
local shared = require("url-open.parsers.shared")

local CATALOG = "gradle/libs.versions.toml"
local CATALOG_FALLBACK = "libs.versions.toml"
local ACCESSOR_PATTERN = "()[lL][iI][bB][sS]%.([%a][%w_%.%-]*)"

---@class url-open.parser.GradleAlias.Catalog
---@field libs table<string, string>
---@field plugins table<string, string>

---@type table<string, url-open.parser.GradleAlias.Catalog>
local catalog_cache = {}

--- @module "url-open.util.file"
local file = lazy.require("url-open.util.file", function(m)
	m.register_derived(catalog_cache)
end)

--- @module "url-open.parsers.jvm.shared.repo_url"
local repo_url = lazy.require("url-open.parsers.jvm.shared.repo_url")

---@type table<integer, string|false>
local catalog_path_by_buf = shared.create_buffer_state()

--- Normalize alias/accessor for comparison (Gradle splits on [-_.], case-insensitive).
---@param s string
---@return string
local function normalize_key(s)
	return (str_gsub(str_lower(s), "[-_.]", ""))
end

--- Parse catalog text into alias maps.
---@param text string
---@return url-open.parser.GradleAlias.Catalog
local function parse_catalog(text)
	local libs, plugins, groups = {}, {}, {}
	local cur, in_table

	local function set_lib(alias, group, name)
		if group then groups[alias] = group end
		group = group or groups[alias]
		if group and name then libs[alias] = repo_url.artifact(group, name) end
	end

	for line in str_gmatch(text .. "\n", "([^\n]*)\n") do
		if not str_find(line, "^%s*#") then
			local key = str_find(line, "=", 1, true) and str_match(line, '^%s*([%w][%w%-%_%.]*)%s*=') or nil

			if key and not in_table then
				local base, field = str_match(key, "^(.-)%.([%a]+)$")
				local is_field = field == "module" or field == "id" or field == "group" or field == "name"
				if base and is_field and base ~= "" then
					if str_find(base, "libraries.", 1, true) == 1 then base = str_sub(base, 11)
					elseif str_find(base, "plugins.", 1, true) == 1 then base = str_sub(base, 9) end
					local alias = normalize_key(base)
					if field == "module" then
						local g, a = str_match(line, '=%s*["\']([%w][%w%.%-_]*):([%w][%w%.%-_]*)["\']')
						if g and a then libs[alias] = repo_url.artifact(g, a) end
					elseif field == "id" then
						local pid = str_match(line, '=%s*["\']([%w][%w%.%-_]*)["\']')
						if pid then plugins[alias] = repo_url.plugin(pid) end
					else
						local v = str_match(line, '=%s*["\']([%w][%w%.%-_]*)["\']')
						if v then set_lib(alias, field == "group" and v or nil, field == "name" and v or nil) end
					end
					cur = nil
				else
					cur = normalize_key(key)
					in_table = str_find(line, "{", 1, true) ~= nil
					local g, a = str_match(line, '=%s*["\']([%w][%w%.%-_]*):([%w][%w%.%-_]*):[^"\']+["\']')
					if g and a then libs[cur], cur, in_table = repo_url.artifact(g, a), nil, false
					elseif not in_table then cur = nil end
				end
			end

			if cur and key then
				local mg, ma = str_match(line, 'module%s*=%s*["\']([%w][%w%.%-_]*):([%w][%w%.%-_]*)["\']')
				if mg and ma then
					libs[cur] = repo_url.artifact(mg, ma)
				else
					local pid = str_match(line, 'id%s*=%s*["\']([%w][%w%.%-_]*)["\']')
					if pid then
						plugins[cur] = repo_url.plugin(pid)
					else
						local gv = str_match(line, 'group%s*=%s*["\']([%w][%w%.%-_]*)["\']')
						local nv = str_match(line, 'name%s*=%s*["\']([%w][%w%.%-_]*)["\']')
						if gv or nv then set_lib(cur, gv, nv) end
					end
				end
			end

			if in_table and str_find(line, "}", 1, true) then cur, in_table = nil, false end
		end
	end

	return { libs = libs, plugins = plugins }
end


--- Resolve catalog for buffer (path cached per buffer, content cached by util.file).
---@param bufnr integer
---@return url-open.parser.GradleAlias.Catalog|nil
local function get_catalog(bufnr)
	local path = catalog_path_by_buf[bufnr]
	if path == nil then
		local name = api.nvim_buf_get_name(bufnr)
		local dir = fs.dirname(name)
		if not dir or dir == "" then dir = uv.cwd() end
		path = (dir and dir ~= "") and fs.find({ CATALOG, CATALOG_FALLBACK }, { upward = true, type = "file", path = dir })[1] or false
		catalog_path_by_buf[bufnr] = path
	end
	if not path then return nil end

	local cached = catalog_cache[path]
	if cached then return cached end
	local text = file.read(path)
	if not text then return nil end
	local parsed = parse_catalog(text)
	catalog_cache[path] = parsed
	return parsed
end


---@type url-open.Parser
return {
	parse = function(_, line, bufnr, _)
		if not str_find(line, "libs.", 1, true) then return nil end
		local catalog = get_catalog(bufnr)
		if not catalog then return nil end

		local links
		local init = 1
		while true do
			local s, accessor = str_match(line, ACCESSOR_PATTERN, init)
			if not s then break end
			init = s + 5 + #accessor

			local target
			if str_find(accessor, "bundles.", 1, true) == 1 or str_find(accessor, "versions.", 1, true) == 1 then
				target = nil
			elseif str_find(accessor, "plugins.", 1, true) == 1 then
				target = catalog.plugins[normalize_key(string.sub(accessor, 9))]
			else
				target = catalog.libs[normalize_key(accessor)]
			end

			if target then
				local col_start = s - 1
				links = links or {}
				links[#links + 1] = { col_start = col_start, col_end = col_start + 5 + #accessor, target = target }
			end
		end

		return links
	end,
}
