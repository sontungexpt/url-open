--- Kotlin dependencies in Gradle Kotlin DSL build files.

local MAVEN_URL = "https://central.sonatype.com/artifact/"

local COORD_PATTERN = "[\"']()([%w][%w%.%-_]*):([%w][%w%.%-_]*):[%w%.%-_+]+()[\"']"
local COORD_SCAN_PATTERN = "^.-" .. COORD_PATTERN

--- @type url-open.Parser
return {
	pattern = COORD_SCAN_PATTERN,
	resolve = function(_, match)
		local captures = match.captures

		local pos = captures[1]
		--- @cast pos integer

		local group = captures[2]
		--- @cast group string

		local artifact = captures[3]
		--- @cast artifact string

		local close = captures[4]
		--- @cast close integer

		local col = match.col_start + pos - 1
		return {
			col_start = col,
			col_end = match.col_start + close - 1,
			url = MAVEN_URL .. group .. "/" .. artifact,
		}
	end,
}
