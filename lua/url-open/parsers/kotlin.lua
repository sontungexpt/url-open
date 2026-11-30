--- Kotlin dependencies in Gradle Kotlin DSL build files and version catalogs.

local api = vim.api
local str_find = string.find

local shared = require("url-open.parsers.shared.util")
local buffer_scan = shared.create_buffer_scan()

local MAVEN_URL = "https://central.sonatype.com/artifact/"
local GOOGLE_MAVEN_URL = "https://maven.google.com/web/index.html#"
local JITPACK_URL = "https://jitpack.io/#"
local GRADLE_PLUGIN_SUFFIX = ".gradle.plugin"

local COORD_PATTERN = "[\"']()([%w][%w%.%-_]*):([%w][%w%.%-_]*):[%w%.%-_+]+()[\"']"
local COORD_SCAN_PATTERN = "^.-" .. COORD_PATTERN

-- Version catalogs use `module = "group:artifact"` and keep the version in a
-- separate `version` / `version.ref` field. The trailing `()` capture marks the
-- closing quote, so the same link construction works for both forms.
local MODULE_PATTERN = "module%s*=%s*[\"']()([%w][%w%.%-_]*):([%w][%w%.%-_]*)()[\"']"
local MODULE_SCAN_PATTERN = "^.-" .. MODULE_PATTERN

-- The other catalog form splits the coordinate into `group` and `name`. They
-- may be on one line or on separate lines inside the same library entry.
local GROUP_PATTERN = "group%s*=%s*[\"']()([%w][%w%.%-_]*)[\"']"
local NAME_PATTERN = "name%s*=%s*[\"']()([%w][%w%.%-_]*)[\"']"
local ID_PATTERN = "id%s*=%s*[\"']()([%w][%w%.%-_]*)[\"']"
local SECTION_PATTERN = "^%s*%[([^%]]+)%]"

--- Groups published in Google Maven rather than Maven Central.
---
--- @param group string
--- @return boolean
local function google_maven_group(group)
	if group:find("^androidx%.") or group:find("^com%.android%.")
		or group:find("^com%.google%.android%.") then
		return true
	end
	return group == "com.google.firebase" or group:find("^com%.google%.firebase%.")
		or group == "com.google.gms" or group:find("^com%.google%.gms%.")
end

--- Link a Maven coordinate to the repository that actually hosts it.
---
--- @param group string
--- @param artifact string
--- @return string
local function artifact_url(group, artifact)
	if google_maven_group(group) then
		return GOOGLE_MAVEN_URL .. group .. ":" .. artifact
	end
	if group:find("^com%.gitee%.") then
		return JITPACK_URL .. group .. "/" .. artifact
	end
	return MAVEN_URL .. group .. "/" .. artifact
end

--- Link a plugin ID to its marker artifact page instead of the plugin portal,
--- which does not list every ID Gradle can resolve.
---
--- @param plugin_id string
--- @return string
local function plugin_url(plugin_id)
	local marker = plugin_id .. GRADLE_PLUGIN_SUFFIX
	if google_maven_group(plugin_id) then
		return GOOGLE_MAVEN_URL .. plugin_id .. ":" .. marker
	end
	return MAVEN_URL .. plugin_id .. "/" .. marker
end

--- Scan once per buffer revision and index links by zero-based row.
---
--- @param bufnr integer
--- @return table<integer, url-open.Link[]>
local function catalog_links(bufnr)
	return buffer_scan(bufnr, function()
		local links_by_row = {}
		local section
		local pending

		--- @param row integer 0-based
		--- @param col_start integer
		--- @param col_end integer
		--- @param url string
		local function add(row, col_start, col_end, url)
			local row_links = links_by_row[row]
			if not row_links then
				row_links = {}
				links_by_row[row] = row_links
			end

			row_links[#row_links + 1] = {
				col_start = col_start,
				col_end = col_end,
				url = url,
			}
		end

		for row, line in ipairs(api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
			local zero = row - 1
			local found_coordinate = false

			local header = str_find(line, SECTION_PATTERN)
			if header then
				section = line:match(SECTION_PATTERN)
				pending = nil
			else
				-- A new library alias ends any unfinished group/name pair.
				local alias = line:match("^%s*([%w%-_]+)%s*=")
				if alias and alias ~= "group" and alias ~= "name"
					and alias ~= "module" and alias ~= "version" then
					pending = nil
				end

				local _, _, pos, group, artifact, close = str_find(line, COORD_SCAN_PATTERN)
				if pos then
					--- @cast group string
					--- @cast artifact string
					--- @cast close integer
					add(zero, pos - 1, close - 1, artifact_url(group, artifact))
					found_coordinate = true
				end

				local _, _, module_pos, module_group, module_name, module_close =
					str_find(line, MODULE_SCAN_PATTERN)
				if module_pos then
					--- @cast module_group string
					--- @cast module_name string
					--- @cast module_close integer
					add(zero, module_pos - 1, module_close - 1,
						artifact_url(module_group, module_name))
					found_coordinate = true
				end

				if found_coordinate then pending = nil end

				if section == "libraries" then
					local _, _, group_pos, field_group = str_find(line, GROUP_PATTERN)
					if group_pos then
						--- @cast field_group string
						pending = pending or {}
						pending.group = field_group
						pending.group_row = zero
						pending.group_col = group_pos - 1
					end

					local _, _, name_pos, field_name = str_find(line, NAME_PATTERN)
					if name_pos then
						--- @cast field_name string
						pending = pending or {}
						pending.name = field_name
						pending.name_row = zero
						pending.name_col = name_pos - 1
					end

					if pending and pending.group and pending.name then
						local url = artifact_url(pending.group, pending.name)
						add(pending.group_row, pending.group_col,
							pending.group_col + #pending.group, url)
						add(pending.name_row, pending.name_col,
							pending.name_col + #pending.name, url)
						pending = nil
					end
				elseif section == "plugins" then
					local _, _, id_pos, plugin_id = str_find(line, ID_PATTERN)
					if id_pos then
						--- @cast plugin_id string
						local col = id_pos - 1
						add(zero, col, col + #plugin_id, plugin_url(plugin_id))
					end
				end
			end
		end

		return links_by_row
	end)
end

--- @type url-open.Parser
return {
	parse = function(_, _, bufnr, row)
		return catalog_links(bufnr)[row]
	end,
}
