--- Gradle parser: finds Java/Kotlin Maven coordinates in Gradle files.
---
--- Supported formats (examples):
---   implementation("com.google.guava:guava:33.0.0-jre")
---   implementation 'com.google.guava:guava:33.0.0-jre'
---   testImplementation("org.junit.jupiter:junit-jupiter:5.10.0")
---
--- Behavior:
---   - Matches quoted `group:artifact:version` coordinates.
---   - Maps the coordinate to a repository URL (Maven Central / Google Maven / JitPack).
---
--- API:
---   pattern = ...
---   resolve(parser, match) -> url-open.Link|nil
---
--- @module 'url-open.parsers.jvm.gradle'

local type = type
local repo_url = require("url-open.parsers.jvm.shared.repo_url")

---@type url-open.Parser
return {
    -- Captures: 1=quote, 2=group, 3=artifact (version matched but not captured)
	pattern = "([\"'])([%w][%w%.%-_]*):([%w][%w%.%-_]*):[%w%.%-_+]+%1",

	resolve = function(_, match)
		local group, artifact = match.captures[2], match.captures[3]
		if type(group) ~= "string" or type(artifact) ~= "string" then return nil end

		return {
			col_start = match.col_start + 1, -- skip quote
			col_end = match.col_end - 1,     -- skip quote
			target = repo_url.artifact(group, artifact),
		}
	end,
}
