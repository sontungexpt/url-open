--- JVM dependency URL helpers (shared by Maven/Gradle parsers).
---
--- Supported outputs:
---   - Maven Central artifact URL
---   - Google Maven artifact URL (for Android/Google groups)
---   - JitPack URL (for com.gitee.* groups)
---   - Gradle plugin marker URL
---
--- API:
---   artifact(group, artifact) -> string
---   plugin(plugin_id) -> string
---
--- @module 'url-open.parsers.jvm.shared.repo_url'

local str_find = string.find

local MAVEN_URL = "https://central.sonatype.com/artifact/"
local GOOGLE_MAVEN_URL = "https://maven.google.com/web/index.html#"
local JITPACK_URL = "https://jitpack.io/#"
local GRADLE_PLUGIN_SUFFIX = ".gradle.plugin"

local M = {}

--- Whether a Maven group/plugin namespace is hosted on Google Maven.
---@param group string Maven group or plugin id
---@return boolean ok
local function is_google_maven_group(group)
	return str_find(group, "^androidx%.") ~= nil
		or str_find(group, "^com%.android%.") ~= nil
		or str_find(group, "^com%.google%.android%.") ~= nil
		or group == "com.google.firebase"
		or str_find(group, "^com%.google%.firebase%.") ~= nil
		or group == "com.google.gms"
		or str_find(group, "^com%.google%.gms%.") ~= nil
end

--- Build the repository URL for a Maven artifact.
---@param group string Maven group id
---@param artifact string Maven artifact id
---@return string url
function M.artifact(group, artifact)
	if is_google_maven_group(group) then
		return GOOGLE_MAVEN_URL .. group .. ":" .. artifact
	end
	if str_find(group, "^com%.gitee%.") then
		return JITPACK_URL .. group .. "/" .. artifact
	end
	return MAVEN_URL .. group .. "/" .. artifact
end

--- Build the repository URL for a Gradle plugin marker artifact.
---@param plugin_id string Gradle plugin id
---@return string url
function M.plugin(plugin_id)
	local marker = plugin_id .. GRADLE_PLUGIN_SUFFIX
	if is_google_maven_group(plugin_id) then
		return GOOGLE_MAVEN_URL .. plugin_id .. ":" .. marker
	end
	return MAVEN_URL .. plugin_id .. "/" .. marker
end

return M
