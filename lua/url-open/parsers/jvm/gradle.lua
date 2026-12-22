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

local dependency_url = require("url-open.parsers.jvm.shared.dependency_url")

local COORD_PATTERN =
	"([\"'])([%w][%w%.%-_]*):([%w][%w%.%-_]*):[%w%.%-_+]+%1"

--- @type url-open.Parser
return {
	pattern = COORD_PATTERN,

	resolve = function(_, match)
		local group = match.captures[2]
		---@cast group string

		local artifact = match.captures[3]
		---@cast artifact string

		return {
			col_start = match.col_start + 1,
			col_end = match.col_end - 1,
			target = dependency_url.artifact(group, artifact),
			kind = "url",
		}
	end,
}
