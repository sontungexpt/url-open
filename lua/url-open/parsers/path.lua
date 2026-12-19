--- Detect filesystem paths in any buffer.
---
--- Supported path forms:
---
---   1. Home-directory paths:   `~/file.lua`, `~/projects/`, `~user/file.lua`,
---      `~user/projects/`, `~user/` (existing sibling home directory)
---   2. Absolute paths:         `/etc/hosts`, `/usr/local/bin/`
---   3. Explicit relative:      `./file.lua`, `../projects/file.lua`, `../..`
---      (no file extension required)
---   4. Implicit relative:      `src/main.lua`, `src/.gitignore`, `src/Makefile`,
---      `project/src/module/`. Files need a recognizable name or extension;
---      directories need a trailing separator and two non-empty components.
---   5. Environment variables:  `$HOME/f.lua`, `${HOME}/f.lua`, `$ROOT/src/`
---      (must be defined and followed by a separator).
---   6. Windows paths:          `C:\Users\u\f.lua`, `C:/Users/u/f.lua`,
---      `\Windows\System32`, `/Windows/System32`, `\\server\share\f.lua`,
---      `\\server\share`, `%USERPROFILE%\f.lua`. Volume-rooted paths inherit the
---      buffer's drive or share. Drive-relative `C:file.lua` is unsupported.
---   7. Quoted paths:           `"a b/file.lua"`, `'a b/file.lua'`,
---      `` `a b/file.lua` ``, `"relative dir/sub dir/"`. Quoting permits spaces;
---      candidates still go through classification and command-text checks.
---   8. HTML/XML resource attributes: src, href, poster, data, action,
---      formaction, cite, background, longdesc, manifest, xlink:href. Quoted or
---      unquoted values inside single-line start tags; query/fragment excluded.
---
--- Rejected: URI schemes and SCP references (URL parser's job), host-like heads,
--- MIME types, dates (`2026/12/02`), globs (`* ? [] {} ^ |`), double-separator
--- roots (except UNC), unquoted paths containing spaces, quoted command text.
---
--- Resolution: `~` uses `uv.os_homedir()`; `~user` is the current user or an
--- existing sibling home; env vars are expanded explicitly (undefined or empty
--- invalidates the candidate); relative paths use the buffer's directory (or the
--- cwd for unnamed, non-file and URI-named buffers). Results are absolute and
--- lexically normalized (symlinks are not resolved). No existence checks while
--- scanning; `verify_on_conflict` checks existence when candidates overlap.
---
--- All positions are 0-based byte offsets with an exclusive end column.
---
--- Pipeline (one pass per stage, each gated by a cheap test on the line):
---   1. markup    `<...>` tags: attribute values are scanned right away, then
---                the whole tag is blanked out of the line.
---   2. quoted    quoted strings containing spaces are scanned, then blanked.
---   3. tokens    what is left is split on delimiters; only tokens that contain
---                a separator are ever looked at.
--- Blanking (replacing a range with spaces) keeps every column intact and means
--- stages 2 and 3 never need to know about earlier stages.

local uv = vim.uv or vim.loop
local fs, api = vim.fs, vim.api

local str_byte, str_find, str_sub = string.byte, string.find, string.sub
local str_match, str_gsub = string.match, string.gsub
local str_lower, str_rep, str_reverse, concat = string.lower, string.rep, string.reverse, table.concat

local fs_access, fs_stat = uv.fs_access, uv.fs_stat
local fs_abspath, fs_normalize = fs.abspath, fs.normalize
local os_getenv = uv.os_getenv

local shared = require("url-open.parsers.shared.util")
local BYTE = shared.BYTE
local MIME_TYPES = shared.MIME_TYPES
local trim_trailing_punctuation = shared.trim_trailing_punctuation
local is_ascii_space = shared.is_ascii_space
local is_alpha = shared.is_alpha
local is_alnum = shared.is_alnum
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
local BACKTICK = 96

---@type table<integer, boolean>
local SEP = {
    [BYTE.SLASH] = true,
    [BYTE.BACKSLASH] = is_windows,
}

local SEP_PATTERN = is_windows and "[/\\]" or "/"
local SEP_PLAIN = not is_windows -- lets `str_find` do a literal search for "/"
local TRAILING_SEPS = SEP_PATTERN .. "+$"
local LAST_COMPONENT = "^.*" .. SEP_PATTERN .. "(.*)$"
local COMPONENT = is_windows and "[^/\\]+" or "[^/]+"

local DATE_PATTERN = "^%d%d%d%d" .. SEP_PATTERN .. "%d%d" .. SEP_PATTERN .. "%d%d" .. SEP_PATTERN .. "?$"
local DRIVE_PATTERN = "^%a:[/\\]"
local UNC_PATTERN = "^\\\\[%w._-]+\\[%w._$-]+"
local URI_PATTERN = "^[%a][%w+.-]*://"

--- Terminal `..` followed only by prose punctuation.
local DOTDOT_TAIL = "^(.*" .. SEP_PATTERN .. ")%.%.([!\"',.:;<>?%)%]}]*)$"

--- Separators and the characters after which a path may start (`key=path`).
local SCAN_PATTERN = is_windows and "[=%(%[{,;|/\\]" or "[=%(%[{,;|/]"
local TOKEN_END = "[%s<>'\"`,;|]"
local QUOTE_PATTERN = "[\"'`]"
local TAG_OPEN_PATTERN = "<[/!?%a_\128-\255]"
local COMMAND_OPTION_PATTERN = "%s+%-%-?[%a][%w_%-]*[%s=]"
local COMMAND_RELATIVE_PATTERN = "%s+%.%.?" .. SEP_PATTERN
local NOT_QUOTED_PATH = "[^%w._+@\128-\255%-" .. (is_windows and "/\\" or "/") .. " ~()']"

--- Common glob/regex metacharacters, including bracket character classes.
local GLOB = "[%*%?|%^{}%[%]]"
--- Same guard, allowing the braces in a `${VAR}` root.
local GLOB_NO_BRACES = "[%*%?|%^%[%]]"

local ALNUM = "[%w\128-\255]"
local PLAIN_HEAD = "^[%w._@\128-\255][%w._+@\128-\255%-]*"
local TILDE_USER = "^~[%w._+@\128-\255%-]+"
local SCP_DOMAIN = "^[%a\128-\255]+%.[%a\128-\255]+:" -- what follows `user@` in `user@host.tld:`
local FILE_PATTERN = "[^.]+%.[%w_+%-\128-\255]*[%a\128-\255][%w_+%-\128-\255]*$"
local DOTFILE_PATTERN = "^%.[%w_%-\128-\255]*[%a\128-\255][%w_%-\128-\255]*$"

-- Markup: a name must be followed by a delimiter.
local NAME = "^[%a_:\128-\255][%w_:%-.\128-\255]*"
local ATTR = NAME .. "()[%s=/>]"
local ATTR_PI = NAME .. "()[%s=/>?]"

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

---@type table<integer, true>
local IS_COMPONENT = {
    [BYTE.DOT] = true,
    [BYTE.UNDERSCORE] = true,
    [BYTE.HYPHEN] = true,
    [BYTE.PLUS] = true,
    [BYTE.AT] = true,
}

---@type table<integer, true>
local TRIM_TAIL = {
    [BYTE.DOT] = true,
    [BYTE.COMMA] = true,
    [BYTE.COLON] = true,
    [BYTE.SEMICOLON] = true,
    [BYTE.BANG] = true,
    [BYTE.QUESTION] = true,
    [BYTE.SINGLE_QUOTE] = true,
    [BYTE.DOUBLE_QUOTE] = true,
    [BYTE.CLOSE_ROUND] = true,
    [BYTE.CLOSE_SQUARE] = true,
    [BYTE.CLOSE_BRACE] = true,
    [BYTE.GT] = true,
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

-- ============================================================================
-- String predicates
-- ============================================================================

--- Count non-empty components, capped at three.
---@param value string
---@return integer
local function count_components(value)
    local count, init = 0, 1

    while count < 3 do
        local _, stop = str_find(value, COMPONENT, init)

        if not stop then break end

        count, init = count + 1, stop + 1
    end

    return count
end

--- Whether a path consists only of `..` segments.
---@param value string
---@return boolean
local function is_parent_chain(value)
    while value ~= ".." do
        value = str_match(value, "^%.%." .. SEP_PATTERN .. "(.*)$")

        if not value then return false end
        if value == "" then return true end
    end

    return true
end

--- Implicit relative shape: a recognizable file, or a directory with a trailing
--- separator and at least two components.
---@param value string
---@return boolean
local function is_implicit_relative(value)
    local base = str_match(value, LAST_COMPONENT) or value

    if base == "" then return count_components(value) >= 2 end

    return FILE_NAMES[base] == true
        or (str_find(base, ".", 1, true) ~= nil and (str_find(base, FILE_PATTERN) or str_find(base, DOTFILE_PATTERN)) ~= nil)
end

--- Whether the first component is dots, `user@...`, a hostname, or (when
--- `value` is given) a MIME type such as `image/png`.
---@param head string
---@param value? string
---@return boolean
local function is_noise_head(head, value)
    if str_find(head, "^%.+$") or str_find(head, "^[^@]+@") then return true end

    local lower = str_lower(head)

    if str_find(lower, "^www%.") or HOST_TLDS[str_match(lower, "%.(%a+)$") or ""] then return true end

    return value ~= nil
        and MIME_TYPES[lower] == true
        and SEP[str_byte(value, #lower + 1)] == true
        and count_components(value) <= 2
end

--- Whether a standalone string belongs to the URL parser: `scheme://`, SCP-style
--- `user@host.tld:`, or any colon before the first separator. Colons after the
--- first separator (`src/a.lua:12`) stay eligible.
---@param raw string
---@param separator? integer index of the first separator, when already known
---@return boolean
local function is_non_path_reference(raw, separator)
    local colon = str_find(raw, ":", 1, true)

    if not colon then return false end

    if str_byte(raw, colon + 1) == BYTE.SLASH and str_byte(raw, colon + 2) == BYTE.SLASH then return true end

    -- A Windows drive prefix is a filesystem root, not a URI scheme.
    if
        is_windows
        and SEP[str_byte(raw, colon + 1)]
        and is_alpha(str_byte(raw, colon - 1))
        and (colon == 2 or BOUNDARY[str_byte(raw, colon - 2)])
    then
        return false
    end

    local at = str_find(raw, "@", 1, true)

    while at and at < colon do
        if at > 1 and is_alpha(str_byte(raw, at - 1)) and str_find(raw, SCP_DOMAIN, at + 1) then return true end

        at = str_find(raw, "@", at + 1, true)
    end

    separator = separator or str_find(raw, SEP_PATTERN)

    return not separator or colon < separator
end

--- Closing quote of the quote at `open`; skips escaped quotes and apostrophes
--- inside words (`don't`).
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

--- Replace flat `{ first, last, ... }` ranges with spaces; columns are unchanged.
---@param line string
---@param ranges integer[]
---@return string
local function blank(line, ranges)
    local parts, prev = {}, 1

    for i = 1, #ranges, 2 do
        parts[#parts + 1] = str_sub(line, prev, ranges[i] - 1)
        parts[#parts + 1] = str_rep(" ", ranges[i + 1] - ranges[i] + 1)
        prev = ranges[i + 1] + 1
    end

    parts[#parts + 1] = str_sub(line, prev)

    return concat(parts)
end

-- ============================================================================
-- Classification
-- ============================================================================

--- Classify a bare token. `normalized` is a precomputed absolute path for rooted
--- kinds, so resolution can skip work.
---@param value string
---@return string|nil kind
---@return string|nil normalized
local function classify_token(value)
    local b1, b2, b3 = str_byte(value, 1, 3)
    local kind, prefix_len, _, finish

    if b1 == BYTE.TILDE then
        if SEP[b2] then
            kind, prefix_len = "tilde", 2
        else
            _, finish = str_find(value, TILDE_USER)

            if not (finish and SEP[str_byte(value, finish + 1)]) then return end

            kind, prefix_len = "tilde_user", finish + 1
        end
    elseif b1 == BYTE.SLASH then
        if b2 == BYTE.SLASH then return end -- ambiguous root / protocol-relative URL

        kind, prefix_len = "absolute", 1
    elseif is_windows and b1 == BYTE.BACKSLASH then
        if b2 ~= BYTE.BACKSLASH then
            kind, prefix_len = "absolute", 1
        elseif str_find(value, UNC_PATTERN) then
            kind, prefix_len = "unc", 2
        else
            return
        end
    elseif is_windows and str_find(value, DRIVE_PATTERN) then
        kind, prefix_len = "drive", 3
    elseif b1 == BYTE.DOT and (SEP[b2] or (b2 == BYTE.DOT and SEP[b3])) then
        kind, prefix_len = "relative", b2 == BYTE.DOT and 3 or 2
    elseif b1 == BYTE.DOLLAR then
        _, finish = str_find(value, "^%${[%a_][%w_]*}")

        if not finish then _, finish = str_find(value, "^%$[%a_][%w_]*") end
        if not (finish and SEP[str_byte(value, finish + 1)]) then return end

        kind, prefix_len = "env", finish + 1
    elseif b1 == BYTE.PERCENT then
        if not is_windows then return end

        _, finish = str_find(value, "^%%[%a_][%w_()]*%%")

        if not (finish and SEP[str_byte(value, finish + 1)]) then return end

        kind, prefix_len = "env", finish + 1
    else
        _, finish = str_find(value, PLAIN_HEAD)

        if not (finish and SEP[str_byte(value, finish + 1)]) then return end
        if not is_implicit_relative(value) or is_noise_head(str_sub(value, 1, finish), value) then return end

        kind, prefix_len = "relative", 0
    end

    if str_find(value, kind == "env" and GLOB_NO_BRACES or GLOB) then return end

    local body = str_sub(value, prefix_len + 1)

    if kind == "env" and str_find(body, "[{}]") then return end
    if body == "" then return ROOT_KINDS[kind] and kind or nil end
    if not str_find(body, ALNUM) and not (kind == "relative" and is_parent_chain(body)) then return end

    -- A lone Windows root separator still needs the buffer's volume.
    if (kind == "absolute" or kind == "drive" or kind == "unc") and not (is_windows and SEP[b1] and not SEP[b2]) then
        return kind, fs_normalize(value, NORMALIZE_OPTS)
    end

    return kind
end

--- Classify a cleaned candidate; nil means it is not credible as a path.
---
--- `mode` selects how much context the candidate comes with:
---   * nil      bare token: must look like a path on its own.
---   * "attr"   resource attribute value: a bare relative value is accepted
---              (`app.manifest`) unless it is noise.
---   * "quoted" quoted string: spaces are allowed, command-like text is not,
---              and an implicit relative path still needs a recognizable shape.
---@param value string
---@param mode? "attr"|"quoted"
---@return string|nil kind
---@return string|nil normalized
local function classify(value, mode)
    if #value < 2 or str_find(value, DATE_PATTERN) then return end

    if
        mode == "quoted"
        and (
            is_non_path_reference(value)
            or str_find(value, COMMAND_OPTION_PATTERN)
            or str_find(value, COMMAND_RELATIVE_PATTERN)
            or str_find(value, NOT_QUOTED_PATH)
        )
    then
        return
    end

    local kind, normalized = classify_token(value)

    if kind or not mode then return kind, normalized end

    -- Rooted values `classify_token` rejected are rejected for a reason.
    local first = str_byte(value, 1)

    if SEP[first] or first == BYTE.TILDE or first == BYTE.DOLLAR or first == BYTE.PERCENT then return end
    if str_find(value, GLOB) then return end

    local separator = str_find(value, SEP_PATTERN)

    if mode == "quoted" and not (separator and is_implicit_relative(value)) then return end
    if is_noise_head(separator and str_sub(value, 1, separator - 1) or value, value) then return end

    return "relative"
end

-- ============================================================================
-- Candidates inside a token
-- ============================================================================

--- Trim prose punctuation but keep a terminal `..` component (`../..`).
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

--- Strip trailing prose punctuation and `:line[:col]` suffixes.
---@param value string
---@return string
local function clean(value)
    if TRIM_TAIL[str_byte(value, #value)] then value = trim_path_punctuation(value) end

    if str_find(value, ":", 1, true) then
        local suffix = str_find(value, ":%d+:?%d*$")
        if suffix then
            value = str_sub(value, 1, suffix - 1)
            if TRIM_TAIL[str_byte(value, #value)] then value = trim_path_punctuation(value) end
        end
    end

    return value
end

--- Where a candidate may start for a SCAN_PATTERN hit, or nil.
---
--- A path can only begin at the token start (always tried first), right after a
--- boundary character (`key=path`, `f(path)`), or at a `./` / `../` that follows
--- something that is neither a path component nor a separator (`!./x`).
---@param raw string
---@param index integer
---@return integer|nil
local function candidate_start(raw, index)
    if not SEP[str_byte(raw, index)] then return index + 1 end

    local start = index - 1

    if str_byte(raw, start) ~= BYTE.DOT then return nil end
    if str_byte(raw, start - 1) == BYTE.DOT then start = start - 1 end

    local before = str_byte(raw, start - 1)

    if SEP[before] or IS_COMPONENT[before] or is_alnum(before) then return nil end

    return start
end

--- First path inside one token.
---@param raw string
---@return integer|nil offset 1-based start inside `raw`
---@return string|nil kind
---@return string|nil value cleaned path text
---@return string|nil normalized
local function find_path(raw)
    local value = clean(raw)
    local kind, normalized = classify(value)

    if kind then return 1, kind, value, normalized end

    local index = 0

    while true do
        index = str_find(raw, SCAN_PATTERN, index + 1)

        if not index then return end

        local start = candidate_start(raw, index)

        if start then
            value = clean(str_sub(raw, start))
            kind, normalized = classify(value)

            if kind then return start, kind, value, normalized end
        end
    end
end

-- ============================================================================
-- Resolution
-- ============================================================================

-- Per-call state; `parse` is never re-entered.
local cur_buf, cur_dir, cur_links

--- Directory for relative paths; computed once per call, and only if needed.
---@return string
local function base_dir()
    if cur_dir then return cur_dir end

    local name = api.nvim_buf_get_name(cur_buf)

    if name ~= "" and api.nvim_get_option_value("buftype", { buf = cur_buf }) == "" and not str_find(name, URI_PATTERN) then
        cur_dir = fs_abspath(str_find(name, TRAILING_SEPS) and name or fs.dirname(name))
    else
        cur_dir = uv.cwd() or "/"
    end

    return cur_dir
end

local function env_lookup(name)
    local result = os_getenv(name)

    if result ~= nil and result ~= "" then return result end
end

--- Expand `$VAR`, `${VAR}` and `%VAR%`; nil if any stays undefined.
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

    -- The only fs_stat in normal resolution: verifies a sibling home directory.
    local sibling = fs.joinpath(fs.dirname(home), user)
    local stat = fs_stat(sibling)

    return stat and stat.type == "directory" and sibling or nil
end

--- Absolute, lexically normalized target (no filesystem access).
---@param value string
---@param kind string
---@param normalized? string precomputed absolute path
---@return string|nil
local function to_target(value, kind, normalized)
    if normalized then return normalized end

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
        value = expand_env(value)
    end

    if not value or value == "" or str_find(value, URI_PATTERN) then return nil end

    local first, second = str_byte(value, 1, 2)

    if is_windows and SEP[first] and not SEP[second] then
        local base = base_dir()
        local volume = str_match(base, "^%a:") or str_match(base, "^[/\\][/\\][^/\\]+[/\\][^/\\]+")

        if not volume then return nil end

        value = volume .. value
    elseif not (SEP[first] or (is_windows and str_find(value, DRIVE_PATTERN))) then
        value = fs.joinpath(base_dir(), value)
    end

    return fs_normalize(value, NORMALIZE_OPTS)
end

---@param col_start integer 0-based
---@param value string
---@param kind string
---@param normalized? string
local function emit(col_start, value, kind, normalized)
    local target = to_target(value, kind, normalized)

    if not target then return end

    local links = cur_links

    if not links then
        links = {}
        cur_links = links
    end

    links[#links + 1] = { col_start = col_start, col_end = col_start + #value, target = target, kind = "path" }
end

-- ============================================================================
-- Markup (HTML/XML)
-- ============================================================================

--- Parse one start/end tag beginning at `open`.
--- Returns the closing `>` (or the end of the line for an unterminated quote)
--- and a flat `{ first, last, ... }` list of resource-attribute value ranges.
--- Returns nil when the text is not a well-formed single-line tag.
---@param line string
---@param open integer
---@return integer|nil close
---@return integer[]|nil attrs
local function parse_tag(line, open)
    local first = str_byte(line, open + 1)
    local pi = first == BYTE.QUESTION
    local special = pi or first == BYTE.BANG
    local pos = open + (first == BYTE.SLASH and 2 or 1)
    local _, name_end

    if special then
        _, name_end = str_find(line, "^[^%s/>]*", pos)
    else
        _, name_end = str_find(line, NAME, pos)

        if not name_end then return nil end
    end

    local byte = str_byte(line, name_end + 1)

    if byte == BYTE.GT then return name_end + 1 end

    if byte == BYTE.SLASH then
        local close = skip_space(line, name_end + 2)

        return str_byte(line, close) == BYTE.GT and close or nil
    end

    if not is_ascii_space(byte) then return nil end

    local collect = not special and first ~= BYTE.SLASH
    local attr_pattern = pi and ATTR_PI or ATTR
    local attrs

    pos = name_end + 1

    while true do
        pos = skip_space(line, pos)
        byte = str_byte(line, pos)

        if not byte then return nil end
        if byte == BYTE.GT then return pos, attrs end

        if byte == BYTE.SLASH or (pi and byte == BYTE.QUESTION) then
            local close = skip_space(line, pos + 1)

            if str_byte(line, close) == BYTE.GT then return close, attrs end
            if byte == BYTE.SLASH then return nil end
        end

        if byte == BYTE.EQUALS or (pi and byte == BYTE.QUESTION) then
            pos = pos + 1
        else
            local attr_start, _, attr_stop = str_find(line, attr_pattern, pos)

            if not attr_start then return nil end

            local value_first, value_last

            pos = skip_space(line, attr_stop)

            if str_byte(line, pos) == BYTE.EQUALS then
                pos = skip_space(line, pos + 1)

                local quote = str_byte(line, pos)

                if quote == BYTE.DOUBLE_QUOTE or quote == BYTE.SINGLE_QUOTE then
                    local close = str_find(line, quote == BYTE.DOUBLE_QUOTE and '"' or "'", pos + 1, true)

                    if not close then return #line end

                    value_first, value_last, pos = pos + 1, close - 1, close + 1
                else
                    value_first = pos
                    pos = str_find(line, "[%s>]", pos) or #line + 1
                    value_last = pos - 1
                end
            end

            if
                collect
                and value_first
                and value_first <= value_last
                and PATH_ATTRIBUTES[str_lower(str_sub(line, attr_start, attr_stop - 1))]
            then
                attrs = attrs or {}
                attrs[#attrs + 1] = value_first
                attrs[#attrs + 1] = value_last
            end
        end
    end
end

--- Flat `{ open, close, ... }` tag ranges and flat attribute-value ranges.
---@param line string
---@return integer[]|nil tags
---@return integer[]|nil attrs
local function collect_markup(line)
    local tags, attrs, init = nil, nil, 1

    while true do
        local open = str_find(line, TAG_OPEN_PATTERN, init)

        if not open then break end

        local close, found

        if str_byte(line, open + 1) == BYTE.BANG and str_sub(line, open, open + 3) == "<!--" then
            close = str_find(line, "-->", open + 4, true)
            close = close and close + 2 or #line
        elseif str_sub(line, open, open + 8) == "<![CDATA[" then
            close = str_find(line, "]]>", open + 9, true)
            close = close and close + 2 or #line
        else
            close, found = parse_tag(line, open)
        end

        if not close then
            init = open + 1
        else
            tags = tags or {}
            tags[#tags + 1] = open
            tags[#tags + 1] = close

            if found then
                attrs = attrs or {}

                for i = 1, #found do
                    attrs[#attrs + 1] = found[i]
                end
            end

            init = close + 1
        end
    end

    return tags, attrs
end

-- ============================================================================
-- Scan stages
-- ============================================================================

---@param line string
---@param attrs integer[]
local function scan_attributes(line, attrs)
    for i = 1, #attrs, 2 do
        local first, last = skip_space(line, attrs[i]), attrs[i + 1]

        -- Exclude URI query and fragment suffixes.
        local cut = str_find(line, "[#?]", first)

        if cut and cut <= last then last = cut - 1 end
        if first <= last then last = skip_space_backwards(line, last) end

        if first <= last then
            local raw = str_sub(line, first, last)

            if not is_non_path_reference(raw) then
                local value = clean(raw)
                local kind, normalized = classify(value, "attr")

                if kind then emit(first - 1, value, kind, normalized) end
            end
        end
    end
end

--- Quoted strings containing whitespace. Returns the ranges it consumed.
---@param line string
---@return integer[]|nil
local function scan_quoted(line)
    local init, ranges = 1, nil

    while true do
        local open = str_find(line, QUOTE_PATTERN, init)

        if not open then return ranges end

        init = open + 1

        if not is_alnum(str_byte(line, open - 1)) then
            local close = find_quote_end(line, open)

            if close then
                init = close + 1

                local first, last = open + 1, close - 1

                -- Markdown code span holding an independently quoted path:
                --   `"path with spaces/file.lua"`
                if str_byte(line, open) == BACKTICK then
                    local inner = str_byte(line, first)

                    if
                        (inner == BYTE.DOUBLE_QUOTE or inner == BYTE.SINGLE_QUOTE)
                        and str_byte(line, last) == inner
                    then
                        first, last = first + 1, last - 1
                    end
                end

                local inner = first <= last and str_sub(line, first, last)

                if inner and str_find(inner, "%s") then
                    local value = clean(inner)
                    local kind, normalized = classify(value, "quoted")

                    if kind then emit(first - 1, value, kind, normalized) end

                    ranges = ranges or {}
                    ranges[#ranges + 1] = open
                    ranges[#ranges + 1] = close
                end
            elseif str_find(line, SEP_PATTERN, open + 1, SEP_PLAIN) then
                -- Unterminated quote: the rest of the line is quoted prose.
                ranges = ranges or {}
                ranges[#ranges + 1] = open
                ranges[#ranges + 1] = #line

                return ranges
            end
        end
    end
end

--- Tokens that contain a separator. The scan jumps from separator to separator
--- and only looks at the token around each hit, so the prose in between costs
--- nothing and every step is linear in the line length.
---@param line string
local function scan_tokens(line)
    local len, init = #line, 1

    while true do
        local sep = str_find(line, SEP_PATTERN, init, SEP_PLAIN)

        if not sep then return end

        local stop = (str_find(line, TOKEN_END, sep) or len + 1) - 1
        -- Nearest delimiter before the separator, found in C on the reversed gap.
        local back = str_find(str_reverse(str_sub(line, init, sep - 1)), TOKEN_END)
        local start = back and sep - back + 1 or init

        init = stop + 1

        if stop > start then
            local raw = str_sub(line, start, stop)

            if not is_non_path_reference(raw, sep - start + 1) then
                local offset, kind, value, normalized = find_path(raw)

                if offset then emit(start + offset - 2, value, kind, normalized) end
            end
        end
    end
end

-- ============================================================================
-- Parser
-- ============================================================================

---@type url-open.Parser
return {
    --- Validate existence only when this candidate conflicts with another.
    verify_on_conflict = function(_, _bufnr, link) return fs_access(link.target, 0) == true end,

    parse = function(_, line, bufnr, _row)
        local has_sep = str_find(line, SEP_PATTERN, 1, SEP_PLAIN)
        local tags, attrs

        if str_find(line, "<", 1, true) then tags, attrs = collect_markup(line) end

        if not (has_sep or attrs) then return nil end

        cur_buf, cur_dir, cur_links = bufnr, nil, nil

        if attrs then scan_attributes(line, attrs) end

        if has_sep then
            if tags then line = blank(line, tags) end

            local quoted = str_find(line, QUOTE_PATTERN) and scan_quoted(line)

            if quoted then line = blank(line, quoted) end

            scan_tokens(line)
        end

        local links = cur_links

        cur_buf, cur_links = nil, nil

        return links
    end,
}
