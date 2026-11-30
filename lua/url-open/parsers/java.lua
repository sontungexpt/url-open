--- Java dependencies in Maven poms and Gradle Groovy build files.

local api = vim.api
local str_find, str_match = string.find, string.match

local MAVEN_URL = "https://central.sonatype.com/artifact/"

local COORD_PATTERN = "[\"']()([%w][%w%.%-_]*):([%w][%w%.%-_]*):[%w%.%-_+]+()[\"']"
local GROUP_PATTERN = "<groupId%s*>%s*([%w][%w%.%-_]*)%s*</groupId%s*>"
local ARTIFACT_PATTERN = "<artifactId%s*>%s*()([%w][%w%.%-_]*)%s*</artifactId%s*>"

local function maven_group(bufnr, row)
	for current = row, math.max(0, row - 12), -1 do
		local line = api.nvim_buf_get_lines(bufnr, current, current + 1, false)[1] or ""
		local group = str_match(line, GROUP_PATTERN)
		if group then return group end
		if str_find(line, "<dependency%s*>") or str_find(line, "</dependency%s*>") then return nil end
	end
end

local function coord_link(line)
	local _, _, pos, group, artifact, close = str_find(line, COORD_PATTERN)
	if not pos then return nil end

	return {
		{
			col_start = pos - 1,
			col_end = close - 1,
			url = MAVEN_URL .. group .. "/" .. artifact,
		},
	}
end

--- @type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		if str_find(line, "<artifactId") then
			local _, _, pos, artifact = str_find(line, ARTIFACT_PATTERN)
			if not pos then return nil end

			local group = str_match(line, GROUP_PATTERN) or maven_group(bufnr, row)
			if not group then return nil end

			return {
				{
					col_start = pos - 1,
					col_end = pos - 1 + #artifact,
					url = MAVEN_URL .. group .. "/" .. artifact,
				},
			}
		end

		return coord_link(line)
	end,
}
