--- Cargo dependency names in Cargo.toml.
---
--- Recognizes dependencies declared directly in:
---   * [dependencies]
---   * [dev-dependencies]
---   * [build-dependencies]
---   * [workspace.dependencies]
---   * [target.'cfg(...)'.dependencies]
---   * [target.<triple>.dependencies]
---
--- Also recognizes detailed dependency tables:
---   * [dependencies.crate]
---   * [dev-dependencies.crate]
---   * [build-dependencies.crate]
---   * [workspace.dependencies.crate]
---   * [target.'cfg(...)'.dependencies.crate]
---
--- Bare, quoted, and dotted TOML dependency keys are supported.
--- Workspace inheritance keys such as `crate.workspace = true` are supported.
---
--- Dependency aliases using `package = "..."` are not resolved to their
--- original package names; the declared dependency key is used instead.
---
--- Only crate names matching the basic ASCII naming constraints are recognized.

local api = vim.api
local str_byte, str_sub = string.byte, string.sub

local shared = require("url-open.parsers.shared.util")
local BYTE = shared.BYTE

local is_ascii_alpha = shared.is_ascii_alpha
local is_ascii_alnum = shared.is_ascii_alnum
local skip_space = shared.skip_horizontal_space
local find_quote_end = shared.find_quote_end
local row_in_ranges = shared.row_in_ranges
local buffer_scan = shared.create_buffer_scan()

local CRATE_URL = "https://crates.io/crates/"
local MAX_CRATE_NAME_LEN = 64

---@type table<string, true>
local DEPENDENCY_SECTIONS = {
    dependencies = true,
    ["dev-dependencies"] = true,
    ["build-dependencies"] = true,
}

-- ============================================================================
-- TOML key parsing
-- ============================================================================

--- Whether a byte is allowed in a bare TOML key.
---@param byte integer|nil
---@return boolean
local function is_bare_key_byte(byte)
    return is_ascii_alnum(byte)
        or byte == BYTE.HYPHEN
        or byte == BYTE.UNDERSCORE
end

--- Find the end of a TOML quoted key.
--- Only basic (double-quoted) strings support backslash escapes;
--- literal (single-quoted) strings do not.
---@param text string
---@param open integer 1-based opening quote position
---@return integer|nil close
---@return integer|nil next_pos
local function find_toml_quote_end(text, open)
    local escape = str_byte(text, open) == BYTE.DOUBLE_QUOTE
        and BYTE.BACKSLASH
        or nil

    return find_quote_end(text, open, escape)
end

--- Parse one bare or quoted TOML key component.
---
--- The returned start position points to the key content, excluding quotes.
--- Quoted key escapes are skipped when locating the closing quote. Their
--- contents are intentionally not decoded.
---@param text string
---@param pos integer
---@return string|nil key
---@return integer|nil key_start
---@return integer|nil next_pos
local function parse_key_component(text, pos)
    local quote = str_byte(text, pos)

    if quote == BYTE.DOUBLE_QUOTE or quote == BYTE.SINGLE_QUOTE then
        local close, next_pos = find_toml_quote_end(text, pos)

        if not close then
            return nil
        end

        return str_sub(text, pos + 1, close - 1), pos + 1, next_pos
    end

    local start = pos

    while is_bare_key_byte(str_byte(text, pos)) do
        pos = pos + 1
    end

    if pos == start then
        return nil
    end

    return str_sub(text, start, pos - 1), start, pos
end

--- Parse a dotted TOML key path.
---
--- The path must consume the entire string except whitespace.
--- Returns the key components as written and their content positions.
--- Quoted key escapes are preserved rather than decoded.
---@param text string
---@return string[]|nil keys
---@return integer[]|nil starts
local function parse_key_path(text)
    local keys, starts = {}, {}
    local pos = skip_space(text, 1)
    local len = #text

    while true do
        local key, key_start, next_pos = parse_key_component(text, pos)

        if not key then
            return nil
        end

        keys[#keys + 1] = key
        starts[#starts + 1] = key_start

        pos = skip_space(text, next_pos)

        if str_byte(text, pos) == BYTE.DOT then
            pos = skip_space(text, pos + 1)
        elseif pos > len then
            return keys, starts
        else
            return nil
        end
    end
end

--- Parse a TOML table or array-of-tables header.
---
--- Handles quoted keys and closing brackets inside quoted components.
--- Returns the parsed path, the absolute position immediately after the
--- opening bracket(s), whether the header is an array of tables, and the
--- key content positions relative to `content_start`.
---@param line string
---@return string[]|nil keys
---@return integer|nil content_start
---@return boolean|nil is_array
---@return integer[]|nil starts
local function parse_table_header(line)
    local pos = skip_space(line, 1)

    if str_byte(line, pos) ~= BYTE.OPEN_SQUARE then
        return nil
    end

    local is_array = str_byte(line, pos + 1) == BYTE.OPEN_SQUARE
    local content_start = pos + (is_array and 2 or 1)
    local index = content_start
    local len = #line
    local close_pos

    while index <= len do
        local byte = str_byte(line, index)

        if byte == BYTE.DOUBLE_QUOTE or byte == BYTE.SINGLE_QUOTE then
            local _, next_pos = find_toml_quote_end(line, index)

            if not next_pos then
                return nil
            end

            index = next_pos
        elseif byte == BYTE.CLOSE_SQUARE then
            close_pos = index

            if is_array then
                if str_byte(line, index + 1) ~= BYTE.CLOSE_SQUARE then
                    return nil
                end

                index = index + 2
            else
                index = index + 1
            end

            break
        else
            index = index + 1
        end
    end

    if not close_pos then
        return nil
    end

    -- Only whitespace and an optional comment may follow the header.
    index = skip_space(line, index)

    local trailing = str_byte(line, index)

    if trailing ~= nil and trailing ~= BYTE.HASH then
        return nil
    end

    local keys, starts = parse_key_path(
        str_sub(line, content_start, close_pos - 1)
    )

    if not keys then
        return nil
    end

    return keys, content_start, is_array, starts
end

-- ============================================================================
-- Cargo section recognition
-- ============================================================================

--- Whether a TOML table path is a Cargo dependency table.
---
--- Accepted structures:
---   dependencies
---   workspace.dependencies
---   target.<selector>.dependencies
---@param keys string[]
---@param count integer
---@return boolean
local function is_dependency_table(keys, count)
    if count == 1 then
        return DEPENDENCY_SECTIONS[keys[1]] == true
    end

    if count == 2 then
        return keys[1] == "workspace"
            and keys[2] == "dependencies"
    end

    return count == 3
        and keys[1] == "target"
        and keys[2] ~= ""
        and DEPENDENCY_SECTIONS[keys[3]] == true
end

--- Whether a name matches the basic ASCII crate-name constraints.
---@param name string
---@return boolean
local function is_crate_name(name)
    local len = #name

    if len == 0 or len > MAX_CRATE_NAME_LEN then
        return false
    end

    if not is_ascii_alpha(str_byte(name, 1)) then
        return false
    end

    for index = 2, len do
        if not is_bare_key_byte(str_byte(name, index)) then
            return false
        end
    end

    return true
end

--- Extract the crate name from a detailed dependency table header.
---
--- For example:
---   [dependencies.serde]
---   [dependencies."serde"]
---   [target.'cfg(unix)'.dependencies.serde]
---@param keys string[]
---@param starts integer[]
---@return string|nil name
---@return integer|nil name_start
local function dependency_table_name(keys, starts)
    local count = #keys

    if count < 2 or not is_dependency_table(keys, count - 1) then
        return nil
    end

    local name = keys[count]

    if not is_crate_name(name) then
        return nil
    end

    return name, starts[count]
end

-- ============================================================================
-- Dependency declaration parsing
-- ============================================================================

--- Parse the first crate key from a dependency assignment.
---
--- Supports:
---   serde = "1"
---   "serde" = "1"
---   serde.workspace = true
---   serde.version = "1"
---   serde . workspace = true
---
--- Only the first key component is used as the dependency name.
---
--- This is intentionally separate from parse_key_path(): direct declarations
--- only need the first component, avoiding key/position array allocations.
---@param line string
---@return string|nil name
---@return integer|nil name_start
local function parse_dependency_key(line)
    local pos = skip_space(line, 1)
    local name, name_start, next_pos = parse_key_component(line, pos)

    if not name or not is_crate_name(name) then
        return nil
    end

    pos = skip_space(line, next_pos)

    -- Consume any additional dotted key components.
    while str_byte(line, pos) == BYTE.DOT do
        pos = skip_space(line, pos + 1)

        local component, _, after = parse_key_component(line, pos)

        if not component then
            return nil
        end

        pos = skip_space(line, after)
    end

    -- The complete dotted key must be followed by an assignment.
    if str_byte(line, pos) ~= BYTE.EQUALS then
        return nil
    end

    return name, name_start
end

-- ============================================================================
-- Dependency-section ranges
-- ============================================================================

--- Build sorted, half-open ranges for direct dependency declarations.
---
--- A dependency section remains active until another table header appears.
--- Detailed dependency tables and array-of-tables headers are not included.
--- Header rows are excluded from the ranges.
--- Called only when the buffer's changedtick invalidates the cache.
---@param bufnr integer
---@return integer[] ranges
local function build_dependency_ranges(bufnr)
    local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local ranges = {}

    local in_dependencies = false
    local first_row = 0

    for index = 1, #lines do
        local keys, _, is_array = parse_table_header(lines[index])

        if keys then
            -- Close the previous section before processing the new header.
            if in_dependencies then
                local last_row = index - 1

                if first_row < last_row then
                    ranges[#ranges + 1] = first_row
                    ranges[#ranges + 1] = last_row
                end
            end

            in_dependencies = not is_array
                and is_dependency_table(keys, #keys)

            -- The first declaration can only appear on the next row.
            if in_dependencies then
                first_row = index
            end
        end
    end

    -- Finish the final dependency section.
    if in_dependencies and first_row < #lines then
        ranges[#ranges + 1] = first_row
        ranges[#ranges + 1] = #lines
    end

    return ranges
end

--- Retrieve cached dependency-section ranges.
---@param bufnr integer
---@return integer[] ranges
local function dependency_ranges(bufnr)
    return buffer_scan(bufnr, build_dependency_ranges)
end

-- ============================================================================
-- Link creation
-- ============================================================================

---@param col integer 0-based column
---@param name string crate name
---@return url-open.Link
local function make_link(col, name)
    return {
        col_start = col,
        col_end = col + #name,
        target = CRATE_URL .. name,
        kind = "url",
    }
end

-- ============================================================================
-- Parser
-- ============================================================================

---@type url-open.Parser
return {
    parse = function(_, line, bufnr, row)
        -- Detailed dependency tables declare the crate name in the header.
        local keys, content_start, is_array, starts = parse_table_header(line)

        if keys then
            if not is_array then
                --- @cast content_start integer
                --- @cast starts integer[]

                local name, name_start = dependency_table_name(keys, starts)

                if name then
                    --- @cast name_start integer

                    return {
                        make_link(content_start + name_start - 2, name),
                    }
                end
            end

            return nil
        end

        -- Most lines are not dependency assignments.
        local name, name_start = parse_dependency_key(line)

        if not name then
            return nil
        end

        -- Only declarations inside recognized dependency sections are crates.
        if not row_in_ranges(dependency_ranges(bufnr), row) then
            return nil
        end

        return {
            make_link(name_start - 1, name),
        }
    end,
}
