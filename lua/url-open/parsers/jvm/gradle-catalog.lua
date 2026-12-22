--- Gradle version catalog parser: finds dependencies/plugins in `libs.versions.toml`.
---
--- Supported formats (examples):
---   [libraries]
---   guava = "com.google.guava:guava:33.0.0-jre"
---   junit = { module = "org.junit.jupiter:junit-jupiter", version.ref = "junit" }
---   kotlin = { group = "org.jetbrains.kotlin", name = "kotlin-stdlib", version = "2.0.0" }
---
---   [plugins]
---   kotlin-jvm = { id = "org.jetbrains.kotlin.jvm", version.ref = "kotlin" }
---
--- Behavior:
---   - Parses TOML catalog entries in `[libraries]` and `[plugins]` sections.
---   - Supports short coordinates and module/group+name forms (including multiline strings).
---   - Maps artifacts/plugins to Maven Central / Google Maven / JitPack URLs.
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
local is_ascii_identifier_byte = shared.is_ascii_identifier_byte
local is_horizontal_space = shared.is_horizontal_space
local skip_horizontal_space = shared.skip_horizontal_space
local dependency_url = require("url-open.parsers.jvm.shared.dependency_url")

local SECTION_PATTERN = "^%s*%[([^%]]+)%]"

-- A short library coordinate: alias = "group:artifact:version".
-- The closing quote must match the opening quote.
local SHORT_COORD_PATTERN =
	"([\"'])()([%w][%w%.%-_]*):([%w][%w%.%-_]*):[%w%.%-_+]+%1"

local MODULE_PATTERN = "^([%w][%w%.%-_]*):([%w][%w%.%-_]*)$"
local IDENTIFIER_PATTERN = "^[%w][%w%.%-_]*$"

local BYTE = shared.BYTE
local TRIPLE_QUOTE_LEN = 3

---@class url-open.parser.GradleCatalog.Entry
---@field section string
---@field depth integer
---@field array_depth integer
---@field multiline_quote? integer
---@field group? string
---@field group_row? integer
---@field group_col? integer
---@field group_end? integer
---@field name? string
---@field name_row? integer
---@field name_col? integer
---@field name_end? integer

--- Find the end of a triple-quoted string, returning the position after it.
---@param line string
---@param quote integer
---@param pos integer 1-based byte position to start scanning
---@return integer|nil next_pos
local function find_multiline_quote_end(line, quote, pos)
	local len = #line

	while pos <= len do
		local byte = str_byte(line, pos)

		if quote == BYTE.DOUBLE_QUOTE and byte == BYTE.BACKSLASH then
			pos = pos + 2

		elseif byte == quote then
			local run_end = pos
			while str_byte(line, run_end) == quote do
				run_end = run_end + 1
			end

			if run_end - pos >= TRIPLE_QUOTE_LEN then
				return run_end
			end

			pos = run_end

		else
			pos = pos + 1
		end
	end
end

--- Find the end of a TOML string.
---
--- Returns the exclusive value end, the position after the closing
--- delimiter, and whether the string uses multiline delimiters.
---
--- Four- and five-quote closing runs are handled by treating the final
--- three quotes as the delimiter.
---@param line string
---@param open integer
---@return integer|nil value_end
---@return integer|nil next_pos
---@return boolean multiline
local function find_string_end(line, open)
	local quote = str_byte(line, open)
	local multiline = str_byte(line, open + 1) == quote
		and str_byte(line, open + 2) == quote

	if not multiline then
		local escape = quote == BYTE.DOUBLE_QUOTE and BYTE.BACKSLASH or nil
		local close, next_pos = shared.find_quote_end(line, open, escape)
		return close, next_pos, false
	end

	local next_pos = find_multiline_quote_end(line, quote, open + TRIPLE_QUOTE_LEN)

	if next_pos then
		return next_pos - TRIPLE_QUOTE_LEN, next_pos, true
	end

	return nil, nil, true
end

--- Find the end of a multiline string on a subsequent row.
---@param line string
---@param quote integer
---@param init? integer
---@return integer|nil next_pos
local function find_multiline_string_end(line, quote, init)
	return find_multiline_quote_end(line, quote, init or 1)
end

--- Find an unterminated multiline string outside an active inline table.
---
--- This prevents section-looking text inside multiline values from changing
--- the current TOML section.
---@param line string
---@param init? integer
---@return integer|nil quote
local function find_open_multiline_string(line, init)
	local pos = init or 1
	local len = #line

	while pos <= len do
		local byte = str_byte(line, pos)

		if byte == BYTE.HASH then
			break

		elseif byte == BYTE.DOUBLE_QUOTE or byte == BYTE.SINGLE_QUOTE then
			local _, next_pos, multiline = find_string_end(line, pos)

			if not next_pos then
				return multiline and byte or nil
			end

			pos = next_pos

		else
			pos = pos + 1
		end
	end
end

--- Return the RHS position of a TOML key assignment.
---
--- Supports ordinary bare keys and quoted keys. The key itself is not needed
--- by callers, so no key string is allocated.
---@param line string
---@return integer|nil
local function assignment_value_start(line)
	local pos = skip_horizontal_space(line, 1)
	local byte = str_byte(line, pos)

	if byte == BYTE.DOUBLE_QUOTE or byte == BYTE.SINGLE_QUOTE then
		local _, next_pos, multiline = find_string_end(line, pos)
		if not next_pos or multiline then return nil end

		pos = next_pos
	else
		local first = pos

		repeat
			pos = pos + 1
		until not is_ascii_identifier_byte(str_byte(line, pos))

		if pos == first then return nil end
	end

	pos = skip_horizontal_space(line, pos)
	if str_byte(line, pos) ~= BYTE.EQUALS then return nil end

	return skip_horizontal_space(line, pos + 1)
end

--- Read a possible TOML key without allocating its contents unless needed.
---
--- For quoted strings that are not keys, returns nil and the position
--- following the string so the scanner can skip them.
---@param line string
---@param pos integer
---@return integer|nil key_start
---@return integer|nil key_end
---@return integer|nil next_pos
---@return boolean multiline
local function read_key(line, pos)
	local byte = str_byte(line, pos)

	if byte == BYTE.DOUBLE_QUOTE or byte == BYTE.SINGLE_QUOTE then
		local value_end, next_pos, multiline = find_string_end(line, pos)

		if not next_pos then
			return nil, nil, nil, multiline
		end

		if multiline then
			return nil, nil, next_pos, true
		end

		return pos + 1, value_end - 1, next_pos, false
	end

	if not is_ascii_identifier_byte(byte) then
		return nil, nil, pos + 1, false
	end

	local first = pos

	repeat
		pos = pos + 1
	until not is_ascii_identifier_byte(str_byte(line, pos))

	return first, pos - 1, pos, false
end

--- Scan an inline table, processing assignments only at its direct depth.
---
--- Nested tables and arrays are skipped for field extraction. Strings and
--- comments are ignored when tracking structural delimiters.
---@param line string
---@param init integer
---@param entry url-open.parser.GradleCatalog.Entry
---@param row integer
---@param process_field fun(entry: url-open.parser.GradleCatalog.Entry, key: string, line: string, value_start: integer, value_end: integer, row: integer)
---@return boolean closed
---@return boolean invalid
local function scan_inline_table(line, init, entry, row, process_field)
	local pos = init
	local len = #line
	local depth = entry.depth
	local array_depth = entry.array_depth

	-- Resume a multiline string before scanning table structure.
	if entry.multiline_quote then
		local next_pos = find_multiline_string_end(line, entry.multiline_quote)
		if not next_pos then return false, false end

		entry.multiline_quote = nil
		pos = next_pos
	end

	while pos <= len do
		local byte = str_byte(line, pos)

		if is_horizontal_space(byte) or byte == BYTE.COMMA then
			pos = pos + 1

		elseif byte == BYTE.HASH then
			break

		elseif byte == BYTE.OPEN_BRACE then
			depth = depth + 1
			pos = pos + 1

		elseif byte == BYTE.CLOSE_BRACE then
			depth = depth - 1
			pos = pos + 1

			if depth == 0 then
				entry.depth = 0
				entry.array_depth = array_depth
				return true, false
			end

		elseif byte == BYTE.OPEN_SQUARE then
			array_depth = array_depth + 1
			pos = pos + 1

		elseif byte == BYTE.CLOSE_SQUARE then
			if array_depth > 0 then
				array_depth = array_depth - 1
			end

			pos = pos + 1

		elseif is_ascii_identifier_byte(byte) or byte == BYTE.DOUBLE_QUOTE or byte == BYTE.SINGLE_QUOTE then
			local key_start, key_end, next_pos, multiline = read_key(line, pos)

			if not next_pos then
				if multiline then
					entry.multiline_quote = byte
					entry.depth = depth
					entry.array_depth = array_depth
					return false, false
				end

				return false, true
			end

			if key_start then
				local value_pos = skip_horizontal_space(line, next_pos)

				if str_byte(line, value_pos) == BYTE.EQUALS then
					value_pos = skip_horizontal_space(line, value_pos + 1)

					local value_quote = str_byte(line, value_pos)

					if value_quote == BYTE.DOUBLE_QUOTE or value_quote == BYTE.SINGLE_QUOTE then
						local value_end, value_next, value_multiline =
							find_string_end(line, value_pos)

						if not value_next then
							if value_multiline then
								entry.multiline_quote = value_quote
								entry.depth = depth
								entry.array_depth = array_depth
								return false, false
							end

							return false, true
						end

						if depth == 1 and array_depth == 0 then
							process_field(
								entry,
								str_sub(line, key_start, key_end),
								line,
								value_pos + (value_multiline and TRIPLE_QUOTE_LEN or 1),
								value_end,
								row
							)
						end

						pos = value_next
					else
						-- Nested table, array or scalar value.
						pos = value_pos
					end
				else
					pos = next_pos
				end
			else
				pos = next_pos
			end

		else
			pos = pos + 1
		end
	end

	entry.depth = depth
	entry.array_depth = array_depth

	return false, false
end

--- Build a row-indexed link collection for a version catalog.
---@param bufnr integer
---@return table<integer, url-open.Link[]>
local function build_catalog_links(bufnr)
	local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
	local links_by_row = {}

	local section
	---@type url-open.parser.GradleCatalog.Entry|nil
	local entry

	-- Multiline strings outside an active inline table.
	local outer_multiline_quote

	---@param row integer
	---@param col_start integer
	---@param col_end integer
	---@param url string
	local function add(row, col_start, col_end, url)
		local links = links_by_row[row]

		if not links then
			links = {}
			links_by_row[row] = links
		end

		links[#links + 1] = {
			col_start = col_start,
			col_end = col_end,
			target = url,
			kind = "url",
		}
	end

	--- Process a recognized field within an inline table.
	---@param current url-open.parser.GradleCatalog.Entry
	---@param key string
	---@param line string
	---@param value_start integer
	---@param value_end integer exclusive 1-based position
	---@param row integer
	local function process_field(current, key, line, value_start, value_end, row)
		if current.section == "libraries" then
			if key == "module" then
				local value = str_sub(line, value_start, value_end - 1)
				local group, artifact = str_match(value, MODULE_PATTERN)

				if group then
					add(
						row,
						value_start - 1,
						value_end - 1,
						dependency_url.artifact(group, artifact)
					)
				end

			elseif key == "group" or key == "name" then
				local value = str_sub(line, value_start, value_end - 1)
				if not str_match(value, IDENTIFIER_PATTERN) then return end

				if key == "group" then
					current.group = value
					current.group_row = row
					current.group_col = value_start - 1
					current.group_end = value_end - 1
				else
					current.name = value
					current.name_row = row
					current.name_col = value_start - 1
					current.name_end = value_end - 1
				end

				-- Both group and name are independently openable.
				if current.group and current.name then
					local url = dependency_url.artifact(current.group, current.name)

					add(
						current.group_row,
						current.group_col,
						current.group_end,
						url
					)

					add(
						current.name_row,
						current.name_col,
						current.name_end,
						url
					)

					current.group, current.group_row = nil, nil
					current.group_col, current.group_end = nil, nil
					current.name, current.name_row = nil, nil
					current.name_col, current.name_end = nil, nil
				end
			end

		elseif current.section == "plugins" and key == "id" then
			local plugin_id = str_sub(line, value_start, value_end - 1)

			if str_match(plugin_id, IDENTIFIER_PATTERN) then
				add(
					row,
					value_start - 1,
					value_end - 1,
					dependency_url.plugin(plugin_id)
				)
			end
		end
	end

	for index = 1, #lines do
		local line = lines[index]
		local row = index - 1

		if outer_multiline_quote then
			-- Do not interpret section-looking text inside a multiline string.
			local next_pos = find_multiline_string_end(line, outer_multiline_quote)

			if next_pos then
				outer_multiline_quote =
					find_open_multiline_string(line, next_pos)
			end

		elseif entry and entry.multiline_quote then
			local closed, invalid = scan_inline_table(
				line,
				1,
				entry,
				row,
				process_field
			)

			if closed or invalid then
				entry = nil
			end

		else
			local header = str_match(line, SECTION_PATTERN)

			if header then
				section = header
				entry = nil

			elseif entry then
				-- Recover from an unterminated inline table when a new
				-- section header is encountered.
				local closed, invalid = scan_inline_table(
					line,
					1,
					entry,
					row,
					process_field
				)

				if closed or invalid then
					entry = nil
				end

			elseif section == "libraries" or section == "plugins" then
				local rhs = assignment_value_start(line)

				if rhs then
					-- Short notation: alias = "group:artifact:version".
					if section == "libraries" then
						local match_start, match_end, _, value_start, group, artifact =
							str_find(line, SHORT_COORD_PATTERN, rhs)

						if match_start == rhs then
							add(
								row,
								value_start - 1,
								match_end - 1,
								dependency_url.artifact(group, artifact)
							)
						end
					end

					-- Inline table notation.
					if str_byte(line, rhs) == BYTE.OPEN_BRACE then
						local current = {
							section = section,
							depth = 1,
							array_depth = 0,
						}

						local closed, invalid = scan_inline_table(
							line,
							rhs + 1,
							current,
							row,
							process_field
						)

						if not closed and not invalid then
							entry = current
						end
					end
				end
			end

			-- Track multiline strings in sections that are not currently
			-- being parsed as an inline table.
			if not entry then
				outer_multiline_quote = find_open_multiline_string(line)
			end
		end
	end

	return links_by_row
end

--- Scan once per buffer revision and return links for the requested row.
---@type url-open.Parser
return {
	parse = function(_, line, bufnr, row)
		-- Every supported catalog declaration is an assignment.
		if not str_find(line, "=", 1, true) then
			return nil
		end

		return buffer_scan(bufnr, build_catalog_links)[row]
	end,
}
