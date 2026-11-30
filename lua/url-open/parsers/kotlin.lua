--- Kotlin dependencies in Gradle Kotlin DSL build files.

local str_find = string.find

local MAVEN_URL = "https://central.sonatype.com/artifact/"

local COORD_PATTERN = "[\"']()([%w][%w%.%-_]*):([%w][%w%.%-_]*):[%w%.%-_+]+()[\"']"

--- @type url-open.Parser
return {
	parse = function(_, line)
		local _, _, pos, group, artifact, close = str_find(line, COORD_PATTERN)
		if not pos then return {} end

		return {
			{
				col_start = pos - 1,
				col_end = close - 1,
				url = MAVEN_URL .. group .. "/" .. artifact,
			},
		}
	end,
}
