--- Python package names in requirements files, pyproject.toml, and Pipfile.
---
--- 1. Requirements files:
---    Recognizes `.txt` files whose filename contains `requirements`
---    (case-insensitive).
---
---    Supported declarations:
---      * `requests`
---      * `requests>=2.31`
---      * `requests==2.31`
---      * `requests~=2.31`
---      * `requests!=2.31`
---      * `requests<=2.31`
---      * `requests<2.31`
---      * `requests[security]>=2.31`
---      * `requests>=2.31; python_version >= "3.10"`
---      * `requests @ https://example.com/requests.whl`
---
---    Leading whitespace is supported. Each requirement must be declared
---    on a single line.
---
--- 2. pyproject.toml:
---    Recognizes dependency declarations in:
---
---      * PEP 621 dependency arrays:
---        [project]
---        dependencies = ["requests>=2.31", "flask>=3.0"]
---
---      * Poetry dependency tables:
---        [tool.poetry.dependencies]
---        requests = "^2.31"
---        flask = ">=3.0"
---
---      * Poetry development dependency tables:
---        [tool.poetry.group.dev.dependencies]
---        pytest = "^8.0"
---
---      * Other dependency sections whose table name contains
---        `dependencies`.
---
---      * Multiline `dependencies = [...]` arrays.
---
---    Dependency arrays support quoted requirement strings, nested brackets,
---    comments, and escaped quotes.
---
--- 3. Pipfile:
---    Recognizes package declarations in:
---
---      * [packages]
---      * [dev-packages]
---
---    Both bare and quoted package keys are supported:
---      * `requests = "*"`
---      * `flask = ">=3.0"`
---      * `"some-package" = "*"`
---
--- Package-name recognition:
---    * Names start with an alphanumeric character.
---    * Remaining characters may contain letters, digits, `.`, `-`, `_`.
---    * Version specifiers, extras, markers, and direct-reference suffixes
---      are excluded from the generated PyPI link.
---    * `python` and `python_version` are excluded case-insensitively.
---
--- Limitations:
---    * Dynamic package names are not resolved.
---    * Editable installs and VCS declarations without a package name
---      are not recognized.
---    * Requirements-file continuation lines are not supported.
---    * TOML multiline strings and complete TOML syntax are not parsed.
---    * Dependency arrays are recognized by their `dependencies = [` key.
---
--- Links point to `https://pypi.org/project/<package>/`.
---
--- All positions use 0-based byte offsets with an exclusive ending column.

local api = vim.api

local str_byte, str_find, str_match, str_sub =
    string.byte, string.find, string.match, string.sub
local str_lower = string.lower

local shared = require("url-open.parsers.shared.util")
local find_quote_end = shared.find_quote_end
local skip_space = shared.skip_space
local buffer_scan = shared.create_buffer_scan()

local PYPI_URL = "https://pypi.org/project/"
local DEPENDENCIES_KEY = "dependencies"

local BYTE = shared.BYTE

-- ============================================================================
-- Patterns
-- ============================================================================

--- Distribution names followed by a requirement specifier.
local REQ_PATTERN = "^%s*()([%w][%w%-_%.]*)%s*[~<>=!;%[@]"

--- Bare distribution names.
local REQ_END_PATTERN = "^%s*()([%w][%w%-_%.]*)%s*$"

--- Bare dependency keys.
local KEY_PATTERN = "^%s*()([%w][%w%-_%.]*)%s*="

--- Quoted dependency keys.
local QUOTED_KEY_PATTERN = "^%s*([\"'])()([%w][%w%-_%.]*)%1%s*="

--- TOML section headers.
local SECTION_PATTERN = "^%s*%[([^%]]+)%]"

---@type table<string, true>
local SKIP = {
    python = true,
    python_version = true,
}

-- ============================================================================
-- File detection
-- ============================================================================

---@param value string
---@param suffix string
---@return boolean
local function ends_with(value, suffix)
    return #value >= #suffix
        and str_sub(value, -#suffix) == suffix
end

---@param bufnr integer
---@return string|nil kind
local function file_kind(bufnr)
    local name = str_lower(api.nvim_buf_get_name(bufnr))

    if ends_with(name, "pyproject.toml") then
        return "toml"
    end

    if ends_with(name, "pipfile") then
        return "pipfile"
    end

    if str_find(name, "requirements", 1, true)
        and ends_with(name, ".txt")
    then
        return "requirements"
    end
end

-- ============================================================================
-- Dependency recognition
-- ============================================================================

--- Whether a TOML/Pipfile section contains dependency declarations.
---@param section string|nil
---@return boolean
local function dependency_section(section)
    return section == "packages"
        or section == "dev-packages"
        or (section ~= nil and str_find(section, DEPENDENCIES_KEY, 1, true) ~= nil)
end

--- Find the opening bracket of a dependencies array outside strings/comments.
---@param line string
---@return integer|nil open
local function find_dependency_array_open(line)
    local index = 1
    local len = #line
    local key_len = #DEPENDENCIES_KEY

    while index <= len do
        local byte = str_byte(line, index)

        if byte == BYTE.HASH then
            return nil
        end

        if byte == BYTE.DOUBLE_QUOTE or byte == BYTE.SINGLE_QUOTE then
            local escape = byte == BYTE.DOUBLE_QUOTE and BYTE.BACKSLASH or nil
            local _, next_pos = find_quote_end(line, index, escape)

            if not next_pos then
                return nil
            end

            index = next_pos

        elseif byte == str_byte(DEPENDENCIES_KEY, 1)
            and str_sub(line, index, index + key_len - 1) == DEPENDENCIES_KEY
        then
            local pos = skip_space(line, index + key_len)

            if str_byte(line, pos) == BYTE.EQUALS then
                pos = skip_space(line, pos + 1)

                if str_byte(line, pos) == BYTE.OPEN_SQUARE then
                    return pos
                end
            end

            index = index + key_len
        else
            index = index + 1
        end
    end
end

--- Scan one line of a TOML dependency array.
---
--- Tracks nested arrays while ignoring brackets inside strings and comments.
---@param line string
---@param pos integer starting 1-based position
---@param depth integer current array nesting depth
---@return boolean active
---@return integer depth
local function scan_array_line(line, pos, depth)
    local len = #line

    while pos <= len do
        local byte = str_byte(line, pos)

        if byte == BYTE.HASH then
            break
        end

        if byte == BYTE.DOUBLE_QUOTE or byte == BYTE.SINGLE_QUOTE then
            local escape = byte == BYTE.DOUBLE_QUOTE and BYTE.BACKSLASH or nil
            local _, next_pos = find_quote_end(line, pos, escape)

            if not next_pos then
                break
            end

            pos = next_pos

        elseif byte == BYTE.OPEN_SQUARE then
            depth = depth + 1
            pos = pos + 1

        elseif byte == BYTE.CLOSE_SQUARE then
            depth = depth - 1

            if depth == 0 then
                return false, 0
            end

            pos = pos + 1

        else
            pos = pos + 1
        end
    end

    return depth > 0, depth
end

---@class url-open.parser.Pypi.DependencyState
---@field sections table<integer, string>
---@field arrays table<integer, true>

--- Build the cached dependency-section and array state for one buffer.
---
--- Section and array membership are stored using 1-based line indices.
--- Array membership includes both opening and closing lines.
---@param bufnr integer
---@return url-open.parser.Pypi.DependencyState
local function build_dependency_state(bufnr)
    local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local sections, arrays = {}, {}

    local section
    local array_active, array_depth = false, 0

    for index = 1, #lines do
        local line = lines[index]

        if not array_active then
            local found = str_match(line, SECTION_PATTERN)

            if found then
                section = found
            end
        end

        sections[index] = section

        if array_active then
            arrays[index] = true
            array_active, array_depth = scan_array_line(line, 1, array_depth)
        else
            local open = find_dependency_array_open(line)

            if open then
                arrays[index] = true
                array_active, array_depth = scan_array_line(line, open + 1, 1)
            end
        end
    end

    return {
        sections = sections,
        arrays = arrays,
    }
end

--- Retrieve cached dependency state.
---@param bufnr integer
---@return url-open.parser.Pypi.DependencyState
local function dependency_state(bufnr)
    return buffer_scan(bufnr, build_dependency_state)
end

-- ============================================================================
-- Package extraction
-- ============================================================================

--- Extract a package name from a requirement string.
---@param value string
---@return integer|nil pos 1-based byte position
---@return string|nil name
local function requirement_name(value)
    local _, _, pos, name = str_find(value, REQ_PATTERN)

    if not pos then
        _, _, pos, name = str_find(value, REQ_END_PATTERN)
    end

    return pos, name
end

--- Extract a package assignment key.
---@param line string
---@return integer|nil pos 1-based byte position
---@return string|nil name
local function dependency_key(line)
    local _, _, pos, name = str_find(line, KEY_PATTERN)

    if not pos then
        _, _, pos, name = str_find(line, QUOTED_KEY_PATTERN)
    end

    return pos, name
end

-- ============================================================================
-- Link creation
-- ============================================================================

---@param links url-open.Link[]
---@param count integer
---@param pos integer|nil 1-based byte position
---@param name string|nil
---@return integer count
local function add_link(links, count, pos, name)
    if not pos or not name or SKIP[str_lower(name)] then
        return count
    end

    count = count + 1

    local col_start = pos - 1

    links[count] = {
        col_start = col_start,
        col_end = col_start + #name,
        target = PYPI_URL .. name .. "/",
        kind = "url",
    }

    return count
end

--- Extract package declarations from a TOML dependency array.
---
--- Only quoted strings are considered. Comments and escaped quotes are
--- handled by the shared quoted-string scanner.
---@param line string
---@param links url-open.Link[]
---@param count integer
---@return integer count
local function parse_dependency_array(line, links, count)
    local index = 1
    local len = #line

    while index <= len do
        local byte = str_byte(line, index)

        if byte == BYTE.HASH then
            break
        end

        if byte == BYTE.DOUBLE_QUOTE or byte == BYTE.SINGLE_QUOTE then
            local escape = byte == BYTE.DOUBLE_QUOTE and BYTE.BACKSLASH or nil
            local close, next_pos = find_quote_end(line, index, escape)

            if not close then
                break
            end

            local value = str_sub(line, index + 1, close - 1)
            local pos, name = requirement_name(value)

            if pos then
                -- Convert the position inside the string to a line position.
                count = add_link(links, count, index + pos, name)
            end

            index = next_pos
        else
            index = index + 1
        end
    end

    return count
end

-- ============================================================================
-- Parser
-- ============================================================================

---@type url-open.Parser
return {
    parse = function(_, line, bufnr, row)
        local kind = file_kind(bufnr)

        if not kind then
            return nil
        end

        local links, count = {}, 0

        if kind == "requirements" then
            local pos, name = requirement_name(line)
            count = add_link(links, count, pos, name)

        else
            local state = dependency_state(bufnr)
            local row_index = row + 1

            if dependency_section(state.sections[row_index]) then
                local pos, name = dependency_key(line)
                count = add_link(links, count, pos, name)
            end

            if kind == "toml" and state.arrays[row_index] then
                count = parse_dependency_array(line, links, count)
            end
        end

        return count > 0 and links or nil
    end,
}
