local api = vim.api
local str_find, str_match = string.find, string.match

local create_buffer_scan = require("url-open.parsers.shared.util").create_buffer_scan

local scan_maven_groups = create_buffer_scan()

local MAVEN_URL = "https://central.sonatype.com/artifact/"

local COORD_PATTERN = "[\"']()([%w][%w%.%-_]*):([%w][%w%.%-_]*):[%w%.%-_+]+[\"']"
local GROUP_PATTERN = "<groupId%s*>%s*([%w][%w%.%-_]*)%s*</groupId%s*>"
local ARTIFACT_PATTERN = "<artifactId%s*>%s*()([%w][%w%.%-_]*)%s*</artifactId%s*>"
local DEPENDENCY_BOUNDARY_PATTERN = "</?dependency%s*>"

local function build_maven_groups(bufnr)
    local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local groups = {}
    local previous_group
    local group_row

    for index = 1, #lines do
        local row = index - 1

        -- The original lookup only examines the preceding 12 lines.
        if group_row and row - group_row > 12 then
            previous_group = nil
            group_row = nil
        end

        groups[row] = previous_group

        local line = lines[index]
        local group = str_match(line, GROUP_PATTERN)

        if group then
            previous_group = group
            group_row = row
        elseif str_find(line, DEPENDENCY_BOUNDARY_PATTERN) then
            previous_group = nil
            group_row = nil
        end
    end

    return groups
end

--- @type url-open.Parser
return {
    parse = function(_, line, bufnr, row)
        -- Maven XML artifactId.
        if str_find(line, "<artifactId", 1, true) then
            local _, _, pos, artifact = str_find(line, ARTIFACT_PATTERN)

            if pos then
                local group = str_match(line, GROUP_PATTERN)

                if not group then
                    group = scan_maven_groups(bufnr, build_maven_groups)[row]
                end

                if group then
                    local col = pos - 1

                    return {
                        {
                            col_start = col,
                            col_end = col + #artifact,
                            url = MAVEN_URL .. group .. "/" .. artifact,
                        },
                    }
                end
            end
        end

        -- Gradle Groovy dependency coordinate.
        local _, match_end, pos, group, artifact =
            str_find(line, COORD_PATTERN)

        if not pos then return nil end

        return {
            {
                col_start = pos - 1,
                col_end = match_end - 1,
                url = MAVEN_URL .. group .. "/" .. artifact,
            },
        }
    end,
}
