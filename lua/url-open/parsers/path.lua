--- Detect filesystem paths in any buffer.
---
--- Supported path forms:
---
---   1. Home-directory paths:
---      * `~/file.lua`
---      * `~/projects/`
---      * `~user/file.lua`
---      * `~user/projects/`
---      * `~user/` (existing sibling home directory)
---
---   2. Absolute paths:
---      * `/etc/hosts`
---      * `/usr/local/bin/`
---      * `/home/user/projects/file.lua`
---
---   3. Explicit relative paths:
---      * `./file.lua`
---      * `./src/main.lua`
---      * `./directory/`
---      * `../file.lua`
---      * `../projects/file.lua`
---      * `../..`
---      * `../../..`
---
---      These paths do not require a file extension.
---
---   4. Implicit relative paths:
---      * `src/main.lua`
---      * `config/nvim/init.lua`
---      * `project/src/module/`
---      * `src/.gitignore`
---      * `src/Makefile`
---
---      File candidates must have a recognizable filename or extension.
---      Directory candidates must have a trailing separator and at least
---      two non-empty path components.
---
---   5. Environment-variable paths:
---      * `$HOME/file.lua`
---      * `${HOME}/projects/file.lua`
---      * `$PROJECT_ROOT/src/`
---
---      Environment variables must be defined and followed by a path
---      separator.
---
---   6. Windows paths:
---      * Drive-rooted: `C:\Users\user\file.lua`
---      * Forward-slash drive paths: `C:/Users/user/file.lua`
---      * Current-volume roots: `\Windows\System32`
---      * Forward-slash volume roots: `/Windows/System32`
---      * UNC paths: `\\server\share\file.lua`
---      * UNC share roots: `\\server\share`
---      * Environment variables: `%USERPROFILE%\file.lua`
---
---      Current-volume roots are resolved using the buffer's drive or
---      network share. Drive-relative paths such as `C:file.lua` are
---      not supported.
---
---   7. Quoted paths:
---      * `"path with spaces/file.lua"`
---      * `'path with spaces/file.lua'`
---      * `` `path with spaces/file.lua` ``
---      * `"relative directory/sub directory/"`
---
---      Quoting permits spaces in path components. Quoted candidates
---      still undergo path classification and command-like text checks.
---
---   8. HTML/XML resource attributes:
---      * `src="assets/image.png"`
---      * `href="styles/main.css"`
---      * `poster="media/preview.png"`
---      * `data="resources/document.pdf"`
---      * `action="/submit"`
---      * `formaction="handlers/upload.php"`
---      * `cite="references/article.html"`
---      * `background="images/background.png"`
---      * `longdesc="descriptions/chart.html"`
---      * `manifest="app.manifest"`
---      * `xlink:href="images/icon.svg"`
---
---      Both quoted and unquoted attribute values are supported.
---      Resource values are scanned only within single-line start tags.
---      Query strings and fragments are excluded from the path candidate.
---
--- Classification and rejection:
---   * URI schemes and SCP-style references belong to the URL parser:
---     `https://example.com`, `ssh://host/path`, `git@github.com:user/repo`.
---   * Host-like references are rejected to avoid treating domains as paths.
---   * MIME references such as `image/png` and `application/json` are rejected.
---   * Date-like values such as `2026/12/02` are rejected.
---   * Glob and wildcard syntax is rejected: `*`, `?`, `[]`, `{}`, `^`, `|`.
---   * Ambiguous double-separator roots are rejected, except supported
---     Windows UNC paths.
---   * Unquoted paths containing spaces are not treated as one path.
---   * Quoted command-like arguments and unsupported path forms are rejected.
---
--- Resolution and validation:
---   * `~` uses `uv.os_homedir()`.
---   * `~user` resolves the current user or an existing sibling home directory.
---   * `$VAR`, `${VAR}`, and Windows `%VAR%` are expanded explicitly.
---   * Undefined or empty environment variables invalidate the candidate.
---   * Relative paths use the named buffer's directory when available;
---     otherwise, they use `uv.cwd()`.
---   * Non-file buffers and URI-named buffers use the current working directory.
---   * Windows volume-rooted paths inherit the buffer's drive or UNC share.
---   * Returned paths are absolute and lexically normalized.
---   * Normalization does not resolve symbolic links.
---   * Normal scanning does not check filesystem existence.
---     Existence is checked through `verify_on_conflict` when candidates overlap.
---   * Resolving `~user` may use `uv.fs_stat()` to verify the sibling directory.
---
--- All positions use 0-based byte offsets with an exclusive ending column.

local uv = vim.uv or vim.loop
local fs, api = vim.fs, vim.api

local str_byte, str_find, str_sub = string.byte, string.find, string.sub
local str_match, str_gsub = string.match, string.gsub
local str_lower = string.lower

local fs_access, fs_stat = uv.fs_access, uv.fs_stat
local fs_abspath, fs_normalize = fs.abspath, fs.normalize
local os_getenv = uv.os_getenv

local shared = require("url-open.parsers.shared.util")
local trim_trailing_punctuation = shared.trim_trailing_punctuation
local is_ascii_space = shared.is_ascii_space
local is_alpha = shared.is_alpha
local is_alnum = shared.is_alnum
local MIME_TYPES = shared.MIME_TYPES
local skip_space = shared.skip_space
local skip_space_backwards = shared.skip_space_backwards

-- ============================================================================
-- Constants
-- ============================================================================

local is_windows = (function()
    local s = uv.os_uname().sysname:lower()
    return not not (s:find("windows") or s:find("mingw"))
end)()
local NORMALIZE_OPTS = { expand_env = false }

local BYTE = shared.BYTE
local BACKTICK = 96

---@type table<integer, boolean>
local SEP = {
    [BYTE.SLASH] = true,
    [BYTE.BACKSLASH] = is_windows,
}

local SEP_PATTERN = is_windows and "[/\\\\]" or "/"
local TRAILING_SEPS = SEP_PATTERN .. "+$"
local LAST_COMPONENT = "^.*" .. SEP_PATTERN .. "(.*)$"

local DATE_PATTERN = "^%d%d%d%d" .. SEP_PATTERN .. "%d%d" .. SEP_PATTERN .. "%d%d" .. SEP_PATTERN .. "?$"
local DRIVE_PATTERN = "^%a:[/\\\\]"
local UNC_PATTERN = "^\\\\[%w._-]+\\[%w._$-]+"
local URI_PATTERN = "^[%a][%w+.-]*://"

--- Terminal `..` followed only by prose punctuation.
local DOTDOT_TAIL = "^(.*" .. SEP_PATTERN .. ")%.%.([!\"',.:;<>?%)%]}]*)$"

local SCAN_PATTERN = is_windows and "[~/\\\\$%%=%(%[{,;|]" or "[~/$=%(%[{,;|]"
local TOKEN_PATTERN = "[^%s<>'\"`,;|]+"
local QUOTE_PATTERN = "[\"'`]"
local TAG_OPEN_PATTERN = "<[/!?%a_\128-\255]"
local COMMAND_OPTION_PATTERN = "%s+%-%-?[%a][%w_%-]*[%s=]"
local COMMAND_RELATIVE_PATTERN = "%s+%.%.?" .. SEP_PATTERN

--- Common glob/regex metacharacters, including bracket character classes.
local GLOB = "[%*%?|%^{}%[%]]"

--- Same guard, allowing the braces in a `${VAR}` root.
local GLOB_NO_BRACES = "[%*%?|%^%[%]]"

local PLAIN_HEAD = "^[%w._@\128-\255][%w._+@\128-\255%-]*"
local TILDE_USER = "^~[%w._+@\128-\255%-]+"

---@type table<integer, true>
local BOUNDARY = {
    [BYTE.EQUALS] = true,
    [BYTE.OPEN_ROUND] = true,
    [BYTE.OPEN_SQUARE] = true,
    [BYTE.OPEN_BRACE] = true,
    [BYTE.COMMA] = true,
    [BYTE.SEMICOLON] = true,
    [BYTE.PIPE] = true,
}

---@type table<string, true>
local ROOT_KINDS = {
    tilde = true,
    tilde_user = true,
    env = true,
    drive = true,
}

---@type table<string, true>
local FILE_NAMES = {
    Makefile = true,
    makefile = true,
    Dockerfile = true,
    LICENSE = true,
    README = true,
    Rakefile = true,
    Gemfile = true,
    Justfile = true,
    Procfile = true,
    Vagrantfile = true,
    Jenkinsfile = true,
    CODEOWNERS = true,
    Brewfile = true,
}

local FILE_PATTERN = "[^.]+%.[%w_+%-\128-\255]*[%a\128-\255][%w_+%-\128-\255]*$"
local DOTFILE_PATTERN = "^%.[%w_%-\128-\255]*[%a\128-\255][%w_%-\128-\255]*$"

---@type table<string, true>
local HOST_TLDS = {
    com = true,
    org = true,
    net = true,
    io = true,
    dev = true,
    edu = true,
    gov = true,
    info = true,
    ai = true,
    xyz = true,
    me = true,
    uk = true,
    de = true,
    nl = true,
    fr = true,
    eu = true,
    ru = true,
    cn = true,
    jp = true,
}

---@type table<string, true>
local PATH_ATTRIBUTES = {
    src = true,
    href = true,
    poster = true,
    data = true,
    action = true,
    formaction = true,
    cite = true,
    background = true,
    longdesc = true,
    manifest = true,
    ["xlink:href"] = true,
}

---@type table<integer, true>
local IS_COMPONENT = {
    [BYTE.DOT] = true,
    [BYTE.UNDERSCORE] = true,
    [BYTE.HYPHEN] = true,
    [BYTE.PLUS] = true,
    [BYTE.AT] = true,
}

-- ============================================================================
-- Byte helpers
-- ============================================================================

---@param byte integer|nil
---@return boolean
local function is_component(byte) return IS_COMPONENT[byte] == true or is_alnum(byte) end

-- Quoted paths allow components, separators, spaces, `~`, `(`, `)` and `'`.
local NOT_QUOTED_PATH = "[^%w._+@\128-\255%-" .. (is_windows and "/\\\\" or "/") .. " ~()']"
local COMPONENT_RUN = "^[%w._+@\128-\255%-]*"
local ALNUM = "[%w\128-\255]"
-- `user@host.tld:` (SCP-style): what must follow the `@`.
local SCP_DOMAIN = "^[%a\128-\255]+%.[%a\128-\255]+:"

---@param value string
---@return boolean
local function is_quoted_path(value) return not str_find(value, NOT_QUOTED_PATH) end

---@param line string
---@param first integer
---@param last integer
---@return boolean
local function is_name(line, first, last)
    if last < first then return false end
    local byte = str_byte(line, first)
    if not (is_alpha(byte) or byte == BYTE.UNDERSCORE or byte == BYTE.COLON or (byte and byte >= 128)) then
        return false
    end
    for i = first + 1, last do
        byte = str_byte(line, i)
        if not (is_alnum(byte) or byte == BYTE.UNDERSCORE or byte == BYTE.COLON
            or byte == BYTE.HYPHEN or byte == BYTE.DOT or (byte and byte >= 128)) then
            return false
        end
    end
    return true
end

---@param value string
---@return boolean
local function has_alnum(value) return str_find(value, ALNUM) ~= nil end

-- ============================================================================
-- Small helpers
-- ============================================================================

--- Count non-empty components, capped at three.
---@param value string
---@return integer
local function count_components(value)
    local count, inside = 0, false

    for index = 1, #value do
        if SEP[str_byte(value, index)] then
            inside = false
        elseif not inside then
            count = count + 1

            if count == 3 then return count end

            inside = true
        end
    end

    return count
end

--- Whether a relative path contains only explicit parent-directory segments.
---@param value string
---@return boolean
local function is_parent_chain(value)
    local index, len = 1, #value

    while index <= len do
        if str_byte(value, index) ~= BYTE.DOT or str_byte(value, index + 1) ~= BYTE.DOT then return false end

        index = index + 2

        if index <= len then
            if not SEP[str_byte(value, index)] then return false end

            index = index + 1
        end
    end

    return len > 0
end

---@param value string
---@return string
local function last_component(value) return str_match(value, LAST_COMPONENT) or value end

---@param base string|nil
---@return boolean
local function looks_like_file(base)
    if not base or base == "" then return false end

    if FILE_NAMES[base] then return true end

    if not str_find(base, ".", 1, true) then return false end

    return str_find(base, FILE_PATTERN) ~= nil or str_find(base, DOTFILE_PATTERN) ~= nil
end

---@param lower string
---@return boolean
local function is_host_like(lower)
    return str_find(lower, "^www%.") ~= nil or HOST_TLDS[str_match(lower, "%.(%a+)$") or ""] == true
end

---@param value string
---@param lower string
---@return boolean
local function is_mime_reference(value, lower)
    return MIME_TYPES[lower] == true
        and SEP[str_byte(value, #lower + 1)] == true
        and count_components(value) <= 2
end

---@param value string
---@param head string
---@return boolean
local function is_noise_head(value, head)
    if str_find(head, "^%.+$") or str_find(head, "^[^@]+@") then return true end

    local lower = str_lower(head)

    return is_host_like(lower) or is_mime_reference(value, lower)
end

--- Whether a token belongs to the URL parser rather than the path parser.
---
--- URI-like colon prefixes and SCP-style `user@host.tld:` references are
--- filtered here. Colons after the first path separator remain eligible.
---@param raw string
---@param first? integer token start (1-based)
---@param last? integer token end (1-based, inclusive)
---@param separator? integer known first separator in the token
---@return boolean
local function is_non_path_reference(raw, first, last, separator)
    first, last = first or 1, last or #raw

    local colon = str_find(raw, ":", first, true)

    if not colon or colon > last then return false end

    -- The generic URL parser owns scheme-based URLs.
    if colon + 2 <= last
        and str_byte(raw, colon + 1) == BYTE.SLASH
        and str_byte(raw, colon + 2) == BYTE.SLASH
    then
        return true
    end

    -- A Windows drive prefix is a filesystem root, not a URI scheme.
    if is_windows
        and SEP[str_byte(raw, colon + 1)]
        and is_alpha(str_byte(raw, colon - 1))
        and (colon == first + 1 or BOUNDARY[str_byte(raw, colon - 2)])
    then
        return false
    end

    -- SCP-style `user@host.tld:`
    local at = str_find(raw, "@", first, true)
    if at and at < colon then
        while at and at < colon do
            if at > first and is_alpha(str_byte(raw, at - 1)) then
                local _, finish = str_find(raw, SCP_DOMAIN, at + 1)
                if finish and finish <= last then return true end
            end
            at = str_find(raw, "@", at + 1, true)
        end
    end

    separator = separator or str_find(raw, SEP_PATTERN, first)
    return not separator or separator > last or colon < separator
end

--- Find a matching quote, respecting escapes and apostrophes in contractions.
---@param line string
---@param open integer
---@return integer|nil
local function find_quote_end(line, open)
    local quote, init = str_sub(line, open, open), open + 1

    while true do
        local close = str_find(line, quote, init, true)

        if not close then return nil end

        if quote == "'" then
            if not is_alnum(str_byte(line, close + 1)) then return close end
        else
            local pos = close - 1

            while str_byte(line, pos) == BYTE.BACKSLASH do
                pos = pos - 1
            end

            if (close - 1 - pos) % 2 == 0 then return close end
        end

        init = close + 1
    end
end

-- ============================================================================
-- Classification
-- ============================================================================

--- Classify a cleaned candidate; nil means it is not credible as a path.
---@param value string
---@return string|nil kind
---@return string|nil normalized precomputed absolute path
local function classify(value)
    if #value < 2 or str_find(value, DATE_PATTERN) then return nil end

    local b1, b2, b3 = str_byte(value, 1, 3)
    local kind, prefix_len

    if b1 == BYTE.TILDE then
        if SEP[b2] then
            kind, prefix_len = "tilde", 2
        else
            local _, finish = str_find(value, TILDE_USER)

            if not finish or not SEP[str_byte(value, finish + 1)] then return nil end

            kind, prefix_len = "tilde_user", finish + 1
        end
    elseif b1 == BYTE.SLASH then
        -- Reject ambiguous double-slash roots, including protocol-relative URLs.
        if b2 == BYTE.SLASH then return nil end

        kind, prefix_len = "absolute", 1
    elseif is_windows and b1 == BYTE.BACKSLASH then
        if b2 == BYTE.BACKSLASH then
            if not str_find(value, UNC_PATTERN) then return nil end

            kind, prefix_len = "unc", 2
        else
            kind, prefix_len = "absolute", 1
        end
    elseif is_windows and str_find(value, DRIVE_PATTERN) then
        kind, prefix_len = "drive", 3
    elseif b1 == BYTE.DOT and ((b2 == BYTE.DOT and SEP[b3]) or SEP[b2]) then
        kind, prefix_len = "relative", b2 == BYTE.DOT and 3 or 2
    elseif b1 == BYTE.DOLLAR then
        local _, finish = str_find(value, "^%${[%a_][%w_]*}")

        if not finish then
            _, finish = str_find(value, "^%$[%a_][%w_]*")
        end

        if not finish or not SEP[str_byte(value, finish + 1)] then return nil end

        kind, prefix_len = "env", finish + 1
    elseif b1 == BYTE.PERCENT then
        if not is_windows then return nil end

        local _, finish = str_find(value, "^%%[%a_][%w_()]*%%")

        if not finish or not SEP[str_byte(value, finish + 1)] then return nil end

        kind, prefix_len = "env", finish + 1
    else
        local _, finish = str_find(value, PLAIN_HEAD)

        if not finish or not SEP[str_byte(value, finish + 1)] then return nil end

        local base = last_component(value)

        if
            not (looks_like_file(base) or (base == "" and count_components(value) >= 2))
            or is_noise_head(value, str_sub(value, 1, finish))
        then
            return nil
        end

        kind, prefix_len = "relative", 0
    end

    if str_find(value, kind == "env" and GLOB_NO_BRACES or GLOB) then return nil end

    local body = str_sub(value, prefix_len + 1)

    if kind == "env" and str_find(body, "[{}]") then return nil end

    if body == "" then return ROOT_KINDS[kind] and kind or nil end

    if not has_alnum(body) and not (kind == "relative" and is_parent_chain(body)) then return nil end

    -- Normalize rooted paths without touching the filesystem.
    -- A single Windows root separator still needs the buffer's volume.
    local normalized

    if kind == "absolute" or kind == "drive" or kind == "unc" then
        local volume_root = is_windows and SEP[b1] and not SEP[b2]

        if not volume_root then normalized = fs_normalize(value, NORMALIZE_OPTS) end
    end

    return kind, normalized
end

--- Resource attributes provide stronger path context than ordinary prose.
---@param value string
---@return string|nil kind
---@return string|nil normalized precomputed absolute path
local function classify_attribute(value)
    if str_find(value, DATE_PATTERN) then return nil end

    local kind, normalized = classify(value)

    if kind then return kind, normalized end

    if str_find(value, GLOB) then return nil end

    local first, second = str_byte(value, 1, 2)

    if SEP[first] then
        -- A double separator is either a valid UNC path handled above
        -- or an ambiguous network-style reference.
        if SEP[second] then return nil end

        local body = str_gsub(str_sub(value, 2), TRAILING_SEPS, "")

        if body == "" or not has_alnum(body) then return nil end

        return "absolute"
    end

    local head = str_match(value, "^" .. (is_windows and "[^/\\]+" or "[^/]+"))

    if head and is_noise_head(value, head) then return nil end

    if first == BYTE.TILDE or first == BYTE.DOLLAR or first == BYTE.PERCENT then return nil end

    -- Resource attributes have stronger path context than ordinary prose.
    return "relative"
end

--- Classify a quoted path; quoting permits spaces but not command-like text.
---@param value string
---@return string|nil kind
---@return string|nil normalized precomputed absolute path
local function classify_quoted(value)
    if
        is_non_path_reference(value)
        or str_find(value, COMMAND_OPTION_PATTERN)
        or str_find(value, COMMAND_RELATIVE_PATTERN)
        or str_find(value, DATE_PATTERN)
        or str_find(value, GLOB)
        or not is_quoted_path(value)
    then
        return nil
    end

    -- Preserve explicit, absolute, home and environment-rooted paths.
    local kind, normalized = classify(value)

    if kind then return kind, normalized end

    -- Implicit relative paths need a separate check because their components
    -- may contain spaces, which PLAIN_HEAD intentionally does not accept.
    local separator = str_find(value, SEP_PATTERN)

    if not separator or separator == 1 then return nil end

    if is_noise_head(value, str_sub(value, 1, separator - 1)) then return nil end

    -- Implicit relative directories require a trailing separator
    -- and at least two non-empty components.
    if str_find(value, TRAILING_SEPS) then return count_components(value) >= 2 and "relative" or nil end

    -- Implicit relative files require a recognizable filename.
    return looks_like_file(last_component(value)) and "relative" or nil
end

-- ============================================================================
-- Cleaning
-- ============================================================================

--- Trim prose punctuation but preserve a terminal `..` component.
---@param value string
---@return string
local function trim_path_punctuation(value)
    local trimmed = trim_trailing_punctuation(value)

    if trimmed == value then return value end

    local head, tail = str_match(value, DOTDOT_TAIL)

    if not head then return trimmed end

    local at = #head + 1
    local protected = trim_trailing_punctuation(head .. "\1" .. tail)

    return str_sub(protected, 1, at - 1) .. ".." .. str_sub(protected, at + 1)
end

---@param value string
---@return string
local TRIM_TAIL = {
    [BYTE.DOT]=true, [BYTE.COMMA]=true, [BYTE.COLON]=true, [BYTE.SEMICOLON]=true,
    [BYTE.BANG]=true, [BYTE.QUESTION]=true, [BYTE.SINGLE_QUOTE]=true,
    [BYTE.DOUBLE_QUOTE]=true, [BYTE.CLOSE_ROUND]=true, [BYTE.CLOSE_SQUARE]=true,
    [BYTE.CLOSE_BRACE]=true, [BYTE.GT]=true,
}

local function clean(value)
    if TRIM_TAIL[str_byte(value, #value)] then value = trim_path_punctuation(value) end
    if str_find(value, ":", 1, true) then
        local suffix = str_find(value, ":%d+:?%d*$")
        if suffix then value = trim_path_punctuation(str_sub(value, 1, suffix - 1)) end
    end
    return value
end

-- ============================================================================
-- Candidate scanning
-- ============================================================================

--- Start of a path candidate at a scanner hit, or nil.
---@param raw string
---@param index integer
---@return integer|nil
local function candidate_start(raw, index)
    local byte = str_byte(raw, index)

    if BOUNDARY[byte] then return index + 1 end

    local previous, start = str_byte(raw, index - 1), index

    if SEP[byte] and previous == BYTE.DOT then
        start = index - 1

        if str_byte(raw, start - 1) == BYTE.DOT then start = start - 1 end

        if SEP[str_byte(raw, start - 1)] then return nil end
    elseif previous and not BOUNDARY[previous] then
        return nil
    end

    if is_component(str_byte(raw, start - 1)) then return nil end

    return start
end

--- Cheap structural check before allocating a candidate substring.
---@param raw string
---@param start integer
---@return boolean
local function may_start_path(raw, start)
    local first, second, third = str_byte(raw, start, start + 2)

    if first == BYTE.TILDE or first == BYTE.SLASH or first == BYTE.DOLLAR then return true end

    if
        is_windows
        and (
            first == BYTE.BACKSLASH
            or first == BYTE.PERCENT
            or (is_alpha(first) and second == BYTE.COLON and SEP[third])
        )
    then
        return true
    end

    if first == BYTE.DOT and (SEP[second] or (second == BYTE.DOT and SEP[third])) then return true end

    -- PLAIN_HEAD is anchored to the beginning of its subject. Scan bytes
    -- directly because `start` may be inside the token.
    if not (is_alnum(first) or first == BYTE.DOT or first == BYTE.UNDERSCORE or first == BYTE.AT) then
        return false
    end

    local _, finish = str_find(raw, COMPONENT_RUN, start + 1)

    if not SEP[str_byte(raw, finish + 1)] then return false end

    -- Reject common noise before copying the remaining suffix.
    local head = str_sub(raw, start, finish)

    return not str_find(head, "^%.+$")
        and not str_find(head, "^[^@]+@")
        and not is_host_like(str_lower(head))
end

--- Find the first path in one token.
---@param raw string
---@return integer|nil start 1-based byte offset inside `raw`
---@return string|nil kind
---@return string|nil value cleaned path text
---@return string|nil normalized precomputed absolute path
local function find_path(raw)
    local value = clean(raw)
    local kind, normalized = classify(value)

    if kind then return 1, kind, value, normalized end

    local len, index, tried = #raw, 0, 1

    while true do
        index = str_find(raw, SCAN_PATTERN, index + 1)

        if not index then return nil end

        local start = candidate_start(raw, index)

        if start and start ~= tried and start <= len then
            tried = start

            if may_start_path(raw, start) then
                value = clean(str_sub(raw, start))
                kind, normalized = classify(value)

                if kind then return start, kind, value, normalized end
            end
        end
    end
end

-- ============================================================================
-- Resolution
-- ============================================================================

local function env_lookup(name)
    local result = os_getenv(name)

    if result ~= nil and result ~= "" then return result end
end

---@param value string
---@return string|nil
local function expand_env(value)
    value = str_gsub(value, "%${([%a_][%w_]*)}", env_lookup)
    value = str_gsub(value, "%$([%a_][%w_]*)", env_lookup)

    if is_windows then value = str_gsub(value, "%%([%a_][%w_()]*)%%", env_lookup) end

    if str_find(value, "$", 1, true) then return nil end

    if is_windows and str_find(value, "%%[%a_][%w_()]*%%") then return nil end

    return value
end

---@param user string
---@return string|nil
local function user_home(user)
    if str_find(user, "^%.+$") then return nil end

    local home = uv.os_homedir()

    if not home or home == "" then return nil end

    local passwd = uv.os_get_passwd and uv.os_get_passwd()

    if passwd and passwd.username == user then return passwd.homedir or home end

    -- The only fs_stat used by normal path resolution.
    -- It verifies the uncommon sibling-home lookup.
    local sibling = fs.joinpath(fs.dirname(home), user)
    local stat = fs_stat(sibling)

    return stat and stat.type == "directory" and sibling or nil
end

---@param value string
---@param kind string
---@return string|nil
local function resolve(value, kind)
    if kind == "tilde" then
        local home = uv.os_homedir()

        if not home or home == "" then return nil end

        value = home .. str_sub(value, 2)
    elseif kind == "tilde_user" then
        local finish = str_find(value, SEP_PATTERN, 2)
        local home = finish and user_home(str_sub(value, 2, finish - 1))

        if not home then return nil end

        value = home .. str_sub(value, finish)
    end

    if str_find(value, "$", 1, true) or (is_windows and str_find(value, "%", 1, true)) then
        return expand_env(value)
    end

    return value
end

---@param path string
---@return boolean
local function is_absolute_path(path)
    local first, second = str_byte(path, 1, 2)

    if first == BYTE.SLASH then return true end

    return is_windows
        and ((first == BYTE.BACKSLASH and second == BYTE.BACKSLASH) or str_find(path, DRIVE_PATTERN) ~= nil)
        or false
end

---@param bufnr integer
---@return string
local function buffer_base_dir(bufnr)
    local name = api.nvim_buf_get_name(bufnr)

    if
        name ~= ""
        and api.nvim_get_option_value("buftype", { buf = bufnr }) == ""
        and not str_find(name, URI_PATTERN)
    then
        local dir = str_find(name, TRAILING_SEPS) and name or fs.dirname(name)

        -- Lexically make the directory absolute; no filesystem lookup.
        return fs_abspath(dir)
    end

    return uv.cwd() or "/"
end

---@class(private) url-open.parser.Path.PathScan
---@field bufnr integer
---@field base_dir? string
---@field links? url-open.Link[]

---@class(private) url-open.parser.Path.AttributeRange
---@field start integer
---@field finish integer

---@param scan url-open.parser.Path.PathScan
---@return string
local function get_base_dir(scan)
    local dir = scan.base_dir

    if not dir then
        dir = buffer_base_dir(scan.bufnr)
        scan.base_dir = dir
    end

    return dir
end

--- Return an absolute, lexically normalized path.
---@param value string
---@param kind string
---@param scan url-open.parser.Path.PathScan
---@param normalized? string precomputed absolute path
---@return string|nil
local function normalize_path(value, kind, scan, normalized)
    if normalized then return normalized end

    local resolved = resolve(value, kind)

    if not resolved or resolved == "" or str_find(resolved, URI_PATTERN) then return nil end

    local volume_root = is_windows and SEP[str_byte(resolved, 1)] and not SEP[str_byte(resolved, 2)]

    if volume_root then
        local base = get_base_dir(scan)

        local volume = str_match(base, "^%a:") or str_match(base, "^[/\\\\][/\\\\][^/\\\\]+[/\\\\][^/\\\\]+")

        if not volume then return nil end

        resolved = volume .. resolved
    elseif not is_absolute_path(resolved) then
        resolved = fs.joinpath(get_base_dir(scan), resolved)
    end

    return fs_normalize(resolved, NORMALIZE_OPTS)
end

---@param scan url-open.parser.Path.PathScan
---@param col_start integer
---@param value string
---@param kind string
---@param normalized? string precomputed absolute path
local function emit_path(scan, col_start, value, kind, normalized)
    local target = normalize_path(value, kind, scan, normalized)
    if not target then return end

    local links = scan.links
    if not links then
        links = {}
        scan.links = links
    end

    links[#links + 1] = {
        col_start = col_start,
        col_end = col_start + #value,
        target = target,
        kind = "path",
    }
end

-- ============================================================================
-- HTML/XML markup
-- ============================================================================

--- Parse one start/end tag. Returns closing `>`, unterminated-quote flag, and resource attrs.
---@param line string
---@param open integer
---@return integer|nil close
---@return boolean unterminated_quote
---@return url-open.parser.Path.AttributeRange[]|nil attributes
local function parse_tag(line, open)
    local len = #line
    local first = str_byte(line, open + 1)
    local collect = first ~= BYTE.SLASH and first ~= BYTE.BANG and first ~= BYTE.QUESTION
    local attributes
    local pos = open + 1
    local name_start = pos
    if first == BYTE.SLASH then
        name_start = open + 2
        pos = name_start
    end

    while pos <= len do
        local byte = str_byte(line, pos)
        if byte == BYTE.GT or is_ascii_space(byte) then break end
        if byte == BYTE.SLASH then
            local next_pos = skip_space(line, pos + 1)
            if str_byte(line, next_pos) == BYTE.GT then
                if first ~= BYTE.BANG and first ~= BYTE.QUESTION and not is_name(line, name_start, pos - 1) then
                    return nil, false
                end
                return next_pos, false, attributes
            end
            return nil, false
        end
        pos = pos + 1
    end

    if pos > len then return nil, false end
    if first ~= BYTE.BANG and first ~= BYTE.QUESTION and not is_name(line, name_start, pos - 1) then
        return nil, false
    end
    if str_byte(line, pos) == BYTE.GT then return pos, false, attributes end

    while pos <= len do
        pos = skip_space(line, pos)
        local byte = str_byte(line, pos)
        if not byte then return nil, false end
        if byte == BYTE.GT then return pos, false, attributes end

        if byte == BYTE.SLASH or (byte == BYTE.QUESTION and first == BYTE.QUESTION) then
            local next_pos = skip_space(line, pos + 1)
            if str_byte(line, next_pos) == BYTE.GT then return next_pos, false, attributes end
            if byte == BYTE.SLASH then return nil, false end
        end

        local attr_start = pos
        while pos <= len do
            byte = str_byte(line, pos)
            if is_ascii_space(byte) or byte == BYTE.EQUALS or byte == BYTE.SLASH or byte == BYTE.GT
                or (byte == BYTE.QUESTION and first == BYTE.QUESTION) then
                break
            end
            pos = pos + 1
        end

        local attr_end = pos - 1
        if attr_end < attr_start then
            pos = pos + 1
        else
            if not is_name(line, attr_start, attr_end) then return nil, false end

            pos = skip_space(line, pos)
            local value_first, value_last
            if str_byte(line, pos) == BYTE.EQUALS then
                pos = skip_space(line, pos + 1)
                local quote = str_byte(line, pos)
                if quote == BYTE.DOUBLE_QUOTE or quote == BYTE.SINGLE_QUOTE then
                    local close_quote = str_find(line, quote == BYTE.DOUBLE_QUOTE and '"' or "'", pos + 1, true)
                    if not close_quote then return nil, true end
                    value_first, value_last = pos + 1, close_quote - 1
                    pos = close_quote + 1
                else
                    value_first = pos
                    while pos <= len do
                        byte = str_byte(line, pos)
                        if is_ascii_space(byte) or byte == BYTE.GT then break end
                        pos = pos + 1
                    end
                    value_last = pos - 1
                end
            end

            if collect and value_first and value_first <= value_last
                and PATH_ATTRIBUTES[str_lower(str_sub(line, attr_start, attr_end))] then
                attributes = attributes or {}
                attributes[#attributes + 1] = { start = value_first, finish = value_last }
            end
        end
    end

    return nil, false
end

---@param line string
---@param open integer
---@return integer|nil close
---@return url-open.parser.Path.AttributeRange[]|nil attributes
local function find_markup_end(line, open)
    if str_sub(line, open, open + 3) == "<!--" then
        local finish = str_find(line, "-->", open + 4, true)
        return finish and finish + 2 or #line
    end

    if str_sub(line, open, open + 8) == "<![CDATA[" then
        local finish = str_find(line, "]]>", open + 9, true)
        return finish and finish + 2 or #line
    end

    local close, unterminated, attributes = parse_tag(line, open)

    if close then return close, attributes end

    return unterminated and #line or nil
end

---@param line string
---@return integer[]|nil tag_ranges
---@return url-open.parser.Path.AttributeRange[]|nil attributes
local function collect_markup(line)
    local ranges, attrs, init = nil, nil, 1
    while true do
        local open = str_find(line, TAG_OPEN_PATTERN, init)
        if not open then break end

        local close, found = find_markup_end(line, open)
        if not close then
            init = open + 1
        else
            ranges = ranges or {}
            ranges[#ranges + 1] = open
            ranges[#ranges + 1] = close
            if found then
                if attrs then
                    for i = 1, #found do attrs[#attrs + 1] = found[i] end
                else
                    attrs = found
                end
            end
            init = close + 1
        end
    end
    return ranges, attrs
end

-- ============================================================================
-- Scan passes
-- ============================================================================

---@param scan url-open.parser.Path.PathScan
---@param line string original line
---@param attributes url-open.parser.Path.AttributeRange[]
local function scan_attributes(scan, line, attributes)
    for index = 1, #attributes do
        local attribute = attributes[index]
        local first, last = skip_space(line, attribute.start), attribute.finish

        if first <= last then last = skip_space_backwards(line, last) end

        -- Remove URI query and fragment suffixes.
        for position = first, last do
            local byte = str_byte(line, position)

            if byte == BYTE.HASH or byte == BYTE.QUESTION then
                last = position - 1
                break
            end
        end

        if first <= last then last = skip_space_backwards(line, last) end

        if first <= last and not is_non_path_reference(line, first, last) then
            local value = clean(str_sub(line, first, last))

            if value ~= "" then
                local kind, normalized = classify_attribute(value)

                if kind then emit_path(scan, first - 1, value, kind, normalized) end
            end
        end
    end
end

---@param pos integer
---@param ranges? integer[]
---@param idx integer
---@return boolean
---@return integer
local function in_ranges(pos, ranges, idx)
    if not ranges then return false, idx end
    while idx <= #ranges do
        local s, e = ranges[idx], ranges[idx + 1]
        if pos > e then
            idx = idx + 2
        elseif pos >= s then
            return true, idx
        else
            return false, idx
        end
    end
    return false, idx
end

---@param scan url-open.parser.Path.PathScan
---@param line string
---@param tag_ranges? integer[]
---@return integer[]|nil ranges
local function scan_quoted(scan, line, tag_ranges)
    local init, tag_idx = 1, 1
    local ranges

    while true do
        local open = str_find(line, QUOTE_PATTERN, init)
        if not open then break end
        init = open + 1

        local in_tag
        in_tag, tag_idx = in_ranges(open, tag_ranges, tag_idx)
        if not in_tag and not is_alnum(str_byte(line, open - 1)) then
            local close = find_quote_end(line, open)
            if close then
                init = close + 1
                local first, finish = open + 1, close - 1
                local quote = str_byte(line, open)

                -- Markdown code spans may contain an independently quoted path:
                --   `"path with spaces/file.lua"`
                if quote == BACKTICK then
                    local inner_quote = str_byte(line, first)
                    if (inner_quote == BYTE.DOUBLE_QUOTE or inner_quote == BYTE.SINGLE_QUOTE)
                        and str_byte(line, finish) == inner_quote then
                        first = first + 1
                        finish = finish - 1
                    end
                end

                if first <= finish then
                    local inner = str_sub(line, first, finish)
                    if str_find(inner, "%s") then
                        local value = clean(inner)
                        local kind, normalized = classify_quoted(value)
                        if kind then emit_path(scan, first - 1, value, kind, normalized) end
                        ranges = ranges or {}
                        ranges[#ranges + 1] = open
                        ranges[#ranges + 1] = close
                    end
                end
            elseif str_find(line, SEP_PATTERN, open + 1) then
                ranges = ranges or {}
                ranges[#ranges + 1] = open
                ranges[#ranges + 1] = #line
                return ranges
            end
        end
    end

    return ranges
end

---@param scan url-open.parser.Path.PathScan
---@param line string
---@param tag_ranges? integer[]
---@param quote_ranges? integer[]
local function scan_tokens(scan, line, tag_ranges, quote_ranges)
    local init, sep_at, tag_idx, quote_idx = 1, 0, 1, 1

    while true do
        local s, e = str_find(line, TOKEN_PATTERN, init)
        if not s then return end
        init = e + 1

        local inside = false
        if tag_ranges then inside, tag_idx = in_ranges(s, tag_ranges, tag_idx) end
        if not inside and quote_ranges then inside, quote_idx = in_ranges(s, quote_ranges, quote_idx) end

        if not inside then
            if sep_at < s then
                sep_at = str_find(line, SEP_PATTERN, s)
                if not sep_at then return end
            end
            if sep_at <= e and not is_non_path_reference(line, s, e, sep_at) then
                local start, kind, value, normalized = find_path(str_sub(line, s, e))
                if start then emit_path(scan, s + start - 2, value, kind, normalized) end
            end
        end
    end
end

-- ============================================================================
-- Parser
-- ============================================================================

-- Reused by every `parse` call (never re-entered); holds no state between calls.
---@type url-open.parser.Path.PathScan
local SCAN = {}

---@type url-open.Parser
return {
    --- Validate existence only when this candidate conflicts with another.
    verify_on_conflict = function(_, link, _bufnr) return fs_access(link.target, 0) == true end,

    parse = function(_, line, bufnr, _row)
        local has_sep = str_find(line, SEP_PATTERN)
        local tag_ranges, attributes
        if str_find(line, "<", 1, true) then
            tag_ranges, attributes = collect_markup(line)
        end

        if not attributes and not has_sep then return nil end

        local scan = SCAN
        scan.bufnr, scan.base_dir, scan.links = bufnr, nil, nil

        if attributes then scan_attributes(scan, line, attributes) end
        if not has_sep then return scan.links end

        local quote_ranges
        if str_find(line, QUOTE_PATTERN) then
            quote_ranges = scan_quoted(scan, line, tag_ranges)
        end
        scan_tokens(scan, line, tag_ranges, quote_ranges)

        return scan.links
    end,
}
