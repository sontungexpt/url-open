--- Java and Kotlin dependencies in Gradle Groovy and Kotlin DSL files.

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
