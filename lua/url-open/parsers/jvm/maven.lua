--- Maven parser: finds Java dependencies/plugins/parents in `pom.xml`.
---
--- Supported formats (examples):
---   <dependency>
---     <groupId>org.slf4j</groupId>
---     <artifactId>slf4j-api</artifactId>
---     <version>2.0.0</version>
---   </dependency>
---
--- Behavior:
---   - Links `<artifactId>` when paired with a `<groupId>` in the same coord block.
---   - Coord blocks: dependency/plugin/parent/extension/reportPlugin.
---   - Ignores project-level metadata and unmatched artifacts.
---   - Maps coordinates to Maven Central / Google Maven / JitPack URLs.
---
--- API:
---   parse(parser, line, bufnr, row) -> url-open.Link[]|nil
---
--- @module 'url-open.parsers.jvm.maven'

local api = vim.api
local str_find = string.find

local create_buffer_scan = require("url-open.parsers.shared").create_buffer_scan
local repo_url = require("url-open.parsers.jvm.shared.repo_url")

local buffer_scan = create_buffer_scan()

local GROUP_PATTERN = "<groupId%s*>%s*([%w][%w%.%-_]*)%s*</groupId%s*>"
local ARTIFACT_PATTERN = "<artifactId%s*>%s*()([%w][%w%.%-_]*)%s*</artifactId%s*>"
local TAG_OPEN_PATTERN = "<([%a]+)%f[%s>]"
local TAG_CLOSE_PATTERN = "</([%a]+)%s*>"

---@type table<string, true>
local COORD_BLOCK = { dependency = true, plugin = true, parent = true, extension = true, reportPlugin = true }

--- Find next coord-block open tag.
---@param line string
---@param init integer
---@return integer|nil start_pos
---@return integer|nil end_pos
local function find_block_open(line, init)
	local s, e, tag = str_find(line, TAG_OPEN_PATTERN, init)
	while s and not COORD_BLOCK[tag] do
		s, e, tag = str_find(line, TAG_OPEN_PATTERN, e + 1)
	end
	return s, e
end

--- Find next coord-block close tag.
---@param line string
---@param init integer
---@return integer|nil start_pos
---@return integer|nil end_pos
local function find_block_close(line, init)
	local s, e, tag = str_find(line, TAG_CLOSE_PATTERN, init)
	while s and not COORD_BLOCK[tag] do
		s, e, tag = str_find(line, TAG_CLOSE_PATTERN, e + 1)
	end
	return s, e
end

--- Build row-indexed links for Maven coordinate blocks.
---@param bufnr integer Buffer handle
---@return table<integer, url-open.Link[]> links_by_row
local function build_maven_links(bufnr)
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local links_by_row = {}
	local depth = 0
	local group

	for i = 1, #lines do
		local line = lines[i]
		local row = i - 1
		local init = 1

		while init <= #line do
			local group_s, group_e, group_id, art_s, art_e, art_col, artifact_id
			if depth > 0 then
				group_s, group_e, group_id = str_find(line, GROUP_PATTERN, init)
				art_s, art_e, art_col, artifact_id = str_find(line, ARTIFACT_PATTERN, init)
			end
			local open_s, open_e = find_block_open(line, init)
			local close_s, close_e = find_block_close(line, init)

			-- Pick earliest tag on this line.
			local pos, kind = group_s, "group"
			if art_s and (not pos or art_s < pos) then pos, kind = art_s, "artifact" end
			if open_s and (not pos or open_s < pos) then pos, kind = open_s, "open" end
			if close_s and (not pos or close_s < pos) then pos, kind = close_s, "close" end
			if not pos then break end

			if kind == "open" then
				depth = depth + 1
				group = nil
				init = open_e + 1
			elseif kind == "close" then
				if depth > 0 then depth = depth - 1 end
				group = nil
				init = close_e + 1
			elseif kind == "group" then
				if depth > 0 then group = group_id end
				init = group_e + 1
			else
				if depth > 0 and group then
					local row_links = links_by_row[row]
					if not row_links then row_links = {}; links_by_row[row] = row_links end
					local col = art_col - 1
					row_links[#row_links + 1] = { col_start = col, col_end = col + #artifact_id, target = repo_url.artifact(group, artifact_id) }
				end
				init = art_e + 1
			end
		end
	end

	return links_by_row
end

---@type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		if not str_find(line, "<artifactId", 1, true) then return nil end
		return buffer_scan(bufnr, build_maven_links)[row]
	end,
}
