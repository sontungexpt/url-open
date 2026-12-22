--- Gradle version catalog parser: finds dependencies/plugins in `libs.versions.toml`.
---
--- Supported:
---   guava = "com.google.guava:guava:33.0.0-jre"
---   junit = { module = "org.junit.jupiter:junit-jupiter", version.ref = "junit" }
---   kotlin = { group = "org.jetbrains.kotlin", name = "kotlin-stdlib", version = "2.0.0" }
---   kotlin-jvm = { id = "org.jetbrains.kotlin.jvm", version.ref = "kotlin" }
---
--- Behavior:
---   - Line-oriented scan (no section-position dependency).
---   - Detects module/group+name/id fields and short `group:artifact:version` coords.
---   - Ignores comments and multiline-string bodies.
---   - Maps to Maven Central / Google Maven / JitPack URLs.
---
--- API:
---   parse(parser, line, bufnr, row) -> url-open.Link[]|nil
---
--- @module 'url-open.parsers.jvm.gradle-catalog'

local api = vim.api
local str_byte, str_sub = string.byte, string.sub
local str_find, str_match = string.find, string.match

local shared = require("url-open.parsers.shared")
local buffer_scan = shared.create_buffer_scan()
local find_quote_end = shared.find_quote_end
local repo_url = require("url-open.parsers.jvm.shared.repo_url")
local BYTE = shared.BYTE

-- "group:artifact:version" (captures: quote, value_start(1-based), group, artifact)
local SHORT_COORD_PATTERN = "([\"'])()([%w][%w%.%-_]*):([%w][%w%.%-_]*):[%w%.%-_+]+%1"
-- module = "group:artifact"
local MODULE_PATTERN = 'module%s*=%s*(["\'])()([%w][%w%.%-_]*):([%w][%w%.%-_]*)%1'
-- group/name/id = "value"
local GROUP_PATTERN = 'group%s*=%s*(["\'])()([%w][%w%.%-_]*)%1'
local NAME_PATTERN = 'name%s*=%s*(["\'])()([%w][%w%.%-_]*)%1'
local ID_PATTERN = 'id%s*=%s*(["\'])()([%w][%w%.%-_]*)%1'
local IDENTIFIER_PATTERN = "^[%w][%w%.%-_]*$"

--- Add a link to row-indexed table.
---@param links_by_row table<integer, url-open.Link[]>
---@param row integer
---@param col_start integer
---@param col_end integer
---@param target string
local function add_link(links_by_row, row, col_start, col_end, target)
	local links = links_by_row[row]
	if not links then links = {}; links_by_row[row] = links end
	links[#links + 1] = { col_start = col_start, col_end = col_end, target = target }
end

--- Find closing triple quote.
---@param line string
---@param quote integer
---@param pos integer
---@return integer|nil next_pos
local function find_multiline_end(line, quote, pos)
	local len = #line
	while pos <= len do
		local c = str_byte(line, pos)
		if quote == BYTE.DOUBLE_QUOTE and c == BYTE.BACKSLASH then
			pos = pos + 2
		elseif c == quote and str_byte(line, pos + 1) == quote and str_byte(line, pos + 2) == quote then
			return pos + 3
		else
			pos = pos + 1
		end
	end
end

--- Advance past quoted strings; returns active multiline quote when unterminated.
---@param line string
---@param init? integer
---@return integer|nil quote
local function find_unclosed_multiline(line, init)
	local pos = init or 1
	local len = #line
	while pos <= len do
		local b = str_byte(line, pos)
		if b == BYTE.HASH then
			return nil
		elseif b == BYTE.DOUBLE_QUOTE or b == BYTE.SINGLE_QUOTE then
			if str_byte(line, pos + 1) == b and str_byte(line, pos + 2) == b then
				local p = pos + 3
				local closed = nil
				while p <= len do
					local c = str_byte(line, p)
					if b == BYTE.DOUBLE_QUOTE and c == BYTE.BACKSLASH then
						p = p + 2
					elseif c == b and str_byte(line, p + 1) == b and str_byte(line, p + 2) == b then
						pos = p + 3
						closed = true
						break
					else
						p = p + 1
					end
				end
				if not closed then return b end
			else
				local _, next_pos = find_quote_end(line, pos, b == BYTE.DOUBLE_QUOTE and BYTE.BACKSLASH or nil)
				if not next_pos then return nil end
				pos = next_pos
			end
		else
			pos = pos + 1
		end
	end
end

--- Strip trailing comment outside quoted strings.
---@param line string
---@return string
local function strip_comment(line)
	local pos = 1
	local len = #line
	while pos <= len do
		local b = str_byte(line, pos)
		if b == BYTE.HASH then
			return str_sub(line, 1, pos - 1)
		elseif b == BYTE.DOUBLE_QUOTE or b == BYTE.SINGLE_QUOTE then
			local _, next_pos = find_quote_end(line, pos, b == BYTE.DOUBLE_QUOTE and BYTE.BACKSLASH or nil)
			if not next_pos then return line end
			pos = next_pos
		else
			pos = pos + 1
		end
	end
	return line
end

local MAX_GROUP_NAME_DISTANCE = 6

--- Build row-indexed links for Gradle version catalog.
---@param bufnr integer
---@return table<integer, url-open.Link[]> links_by_row
local function build_catalog_links(bufnr)
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local links_by_row = {}
	local pending_group, pending_group_row, pending_group_col, pending_group_end
	local multiline_quote

	for i = 1, #lines do
		local line = lines[i]
		local row = i - 1

		if multiline_quote then
			local next_pos = find_multiline_end(line, multiline_quote, 1)
			if next_pos then
				multiline_quote = find_unclosed_multiline(line, next_pos)
			end
		elseif not str_find(line, "^%s*#") then
			local code = str_find(line, "#", 1, true) and strip_comment(line) or line

			-- module = "group:artifact"
			local _, me, _q, vstart, group, artifact = str_find(code, MODULE_PATTERN)
			if group and artifact then
				add_link(links_by_row, row, vstart - 1, me - 1, repo_url.artifact(group, artifact))
			end

			-- short "group:artifact:version"
			local _, se, _q2, sv, g, a = str_find(code, SHORT_COORD_PATTERN)
			if g and a then
				add_link(links_by_row, row, sv - 1, se - 1, repo_url.artifact(g, a))
			end

			-- plugin id = "..."
			local _, ie, _q3, iv, id = str_find(code, ID_PATTERN)
			if id and str_match(id, IDENTIFIER_PATTERN) then
				add_link(links_by_row, row, iv - 1, ie - 1, repo_url.plugin(id))
			end

			-- group/name pairing (same line or nearby lines)
			local _, ge, _q4, gv_start, gv = str_find(code, GROUP_PATTERN)
			if gv and str_match(gv, IDENTIFIER_PATTERN) then
				pending_group, pending_group_row, pending_group_col, pending_group_end = gv, row, gv_start - 1, ge - 1
			elseif pending_group and (row - pending_group_row) > MAX_GROUP_NAME_DISTANCE then
				pending_group = nil
			end

			local _, ne, _q5, nv_start, nv = str_find(code, NAME_PATTERN)
			if nv and str_match(nv, IDENTIFIER_PATTERN) and pending_group and (row - pending_group_row) <= MAX_GROUP_NAME_DISTANCE then
				local target = repo_url.artifact(pending_group, nv)
				add_link(links_by_row, pending_group_row, pending_group_col, pending_group_end, target)
				add_link(links_by_row, row, nv_start - 1, ne - 1, target)
				pending_group, pending_group_row, pending_group_col, pending_group_end = nil, nil, nil, nil
			end

			if str_find(line, '"""', 1, true) or str_find(line, "'''", 1, true) then
				multiline_quote = find_unclosed_multiline(line)
			end
		end
	end

	return links_by_row
end

---@type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		if not str_find(line, "=", 1, true) and not str_find(line, ":", 1, true) then return nil end
		return buffer_scan(bufnr, build_catalog_links)[row]
	end,
}
