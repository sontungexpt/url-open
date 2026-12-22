--- Maven parser: finds Java dependencies in `pom.xml`.
---
--- Supported formats (examples):
---   <dependency>
---     <groupId>org.slf4j</groupId>
---     <artifactId>slf4j-api</artifactId>
---     <version>2.0.0</version>
---   </dependency>
---
--- Behavior:
---   - Looks for `<artifactId>...</artifactId>` and pairs it with the nearest preceding `<groupId>`.
---   - Uses a small lookback window and resets context on dependency boundaries.
---   - Maps coordinates to Maven Central / Google Maven / JitPack URLs.
---
--- API:
---   parse(parser, line, bufnr, row) -> url-open.Link[]|nil
---
--- @module 'url-open.parsers.jvm.maven'

local api = vim.api
local str_find = string.find

local create_buffer_scan = require("url-open.parsers.shared").create_buffer_scan
local dependency_url = require("url-open.parsers.jvm.shared.dependency_url")

local scan_maven_groups = create_buffer_scan()

local MAX_GROUP_LOOKBACK_ROWS = 12

local GROUP_PATTERN = "<groupId%s*>%s*([%w][%w%.%-_]*)%s*</groupId%s*>"
local ARTIFACT_PATTERN = "<artifactId%s*>%s*()([%w][%w%.%-_]*)%s*</artifactId%s*>"
local DEPENDENCY_BOUNDARY_PATTERN = "</?dependency%s*>"

--- Build a row index of the nearest preceding groupId.
---
--- The group is valid for at most 12 preceding rows, matching the original
--- lookup behavior. Dependency opening and closing tags reset the context.
---@param bufnr integer
---@return table<integer, string>
local function build_maven_groups(bufnr)
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local groups = {}
	local previous_group
	local group_row

	for index = 1, #lines do
		local row = index - 1
		local line = lines[index]

		if group_row and row - group_row > MAX_GROUP_LOOKBACK_ROWS then
			previous_group = nil
			group_row = nil
		end

		-- Store the context inherited from preceding rows.
		if previous_group then
			groups[row] = previous_group
		end

		-- Process group and dependency-boundary tags in document order.
		local init = 1

		while init <= #line do
			local group_start, group_end, group =
				str_find(line, GROUP_PATTERN, init)

			local boundary_start, boundary_end =
				str_find(line, DEPENDENCY_BOUNDARY_PATTERN, init)

			if not group_start and not boundary_start then
				break
			end

			if boundary_start and (not group_start or boundary_start < group_start) then
				previous_group = nil
				group_row = nil
				init = boundary_end + 1
			else
				previous_group = group
				group_row = row
				init = group_end + 1
			end
		end
	end

	return groups
end

--- @type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		-- Avoid accessing the buffer for unrelated lines.
		if not str_find(line, "<artifactId", 1, true) then
			return nil
		end

		local groups = scan_maven_groups(bufnr, build_maven_groups)
		local group = groups[row]
		local links
		local init = 1

		-- Resolve groupId and artifactId in document order.
		local line_len = #line

		while init <= line_len do
			local group_start, group_end, field_group =
				str_find(line, GROUP_PATTERN, init)

			local artifact_start, artifact_end, artifact_pos, artifact =
				str_find(line, ARTIFACT_PATTERN, init)

			local boundary_start, boundary_end =
				str_find(line, DEPENDENCY_BOUNDARY_PATTERN, init)

			if not group_start and not artifact_start and not boundary_start then
				break
			end

			if boundary_start
				and (not group_start or boundary_start < group_start)
				and (not artifact_start or boundary_start < artifact_start)
			then
				group = nil
				init = boundary_end + 1

			elseif group_start and (not artifact_start or group_start < artifact_start) then
				group = field_group
				init = group_end + 1

			else
				if group then
					---@cast artifact string
					---@cast artifact_pos integer

					local col = artifact_pos - 1

					links = links or {}
					links[#links + 1] = {
						col_start = col,
						col_end = col + #artifact,
						target = dependency_url.artifact(group, artifact),
						kind = "url",
					}
				end

				init = artifact_end + 1
			end
		end

		return links
	end,
}
