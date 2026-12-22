--- URL parser: finds URL-like text on a line.
---
--- What this file does:
---   - Looks at one line of text and returns link candidates it finds.
---   - It does NOT decide if a link is safe.
---   - It does NOT open links. (The opener/core handles safety + opening.)
---
--- Supported formats (examples):
---   1. Normal URLs with `://`
---      https://example.com/path?q=1#frag
---      http://example.com
---      http://[::1]:8080/
---      https://user:pass@example.com:8443/path
---      ftp://files.example.com/pub/file.txt
---      ssh://git@example.com/repo.git
---      ws://localhost:3000/socket
---      file:///tmp/file.txt
---      git+https://github.com/user/repo.git
---
---   2. Special scheme URLs (no `://`)
---      mailto:user@example.com?subject=Hi
---      tel:+1-555-123-4567
---      sms:+15551234567
---      geo:37.77,-122.41
---      magnet:?xt=urn:btih:abc
---      urn:isbn:0451450523
---      data:text/plain;base64,aGk=
---      webcal://calendar.example.com/feed.ics
---      doi:10.1000/182
---
---   3. Git/SCP style (`user@host:path`)
---      git@github.com:user/repo.git
---      deploy@my-host.example.com:srv/app
---
---   4. `www.` links (opened as `https://...`)
---      www.example.com
---      www.example.com/docs/getting-started
---
---   5. Plain email addresses (opened as `mailto:...`)
---      user@example.com
---      support+bugs@example.co.uk
---
---   6. Protocol-relative links (`//...`, only in safe text contexts; opened as `https://...`)
---      //cdn.example.com/app.js
---      <script src="//cdn.example.com/lib.js">
---
---   7. Links inside angle brackets `<...>`
---      <https://example.com/path?q=1>
---      <mailto:user@example.com>
---      <tel:+15551234567>
---      <git@github.com:user/repo.git>
---      <//cdn.example.com/app.js>
---
--- Notes (important behavior):
---   - Works one line at a time (no multi-line URL detection).
---   - Keeps Unicode/UTF-8 URL text (IRI-friendly); does not convert to punycode.
---   - Stops at spaces/quotes and common CJK/fullwidth punctuation.
---   - Handles comma-separated URLs carefully (splits only when the next part looks like a URL).
---   - Trims trailing punctuation and extra closing brackets like `)` `]` `}` when needed.
---
--- API:
---   parse(parser, line, bufnr, row) -> url-open.Link[]|nil
---
--- @module 'url-open.parsers.urls'

local bit = bit or require("bit")
local bor = bit.bor
local str_find, str_sub, str_byte = string.find, string.sub, string.byte
local str_match, str_lower = string.match, string.lower

local shared = require("url-open.parsers.shared")
local trim_trailing_punctuation, BYTE = shared.trim_trailing_punctuation, shared.BYTE

-- ============================================================================
-- Patterns
-- ============================================================================

-- URL body. Trailing junk is trimmed afterwards; `,` and `'` are cut by
-- `find_url_end` when they end a URL.
local CHARS = "%w&:#*@~%%_%-=?!+;()/%[%]{}$,'\128-\255"
local TAIL = "[" .. CHARS .. "][" .. CHARS .. ".]*"
local LOCAL = "[%w._%%+%-]+"
local EMAIL_TAIL = "@%a[%w%-]*%.[%w.%-]*%a%a"
local SCP_HEAD = "[%w._%-]+"
local SCP_TAIL = "@[%w%-]+%.[%w.%-]*%a:"
local WWW_GATE = "[wW][wW][wW]%.[^./]+%.[^./]"

-- `%f[%w]` anchors at the start of a word. COLON captures the scheme and
-- covers `scheme://`, `file:/` and opaque `scheme:body` in a single pass.
local COLON = "%f[%w](%a[%w+.%-]*):" .. TAIL
local SCP = "%f[%w]" .. SCP_HEAD .. SCP_TAIL .. TAIL
local WWW = "%f[%w][wW][wW][wW]%." .. TAIL
local EMAIL = "%f[%w]" .. LOCAL .. EMAIL_TAIL
local PROTO = "//" .. TAIL
local EMAIL_ONLY = "^" .. LOCAL .. EMAIL_TAIL .. "$"
local SCP_ONLY = "^" .. SCP_HEAD .. SCP_TAIL .. "."

-- Schemes written `scheme:body` (no `//`), lowercase.
local OPAQUE = {
    mailto = true, tel = true, sms = true, smsto = true, mms = true, geo = true,
    magnet = true, urn = true, news = true, data = true, javascript = true, vbscript = true,
    xmpp = true, sip = true, sips = true, callto = true, facetime = true, skype = true,
    bitcoin = true, webcal = true, ["view-source"] = true, blob = true, doi = true,
}

-- Punctuation and spaces that end a URL (UTF-8 literals).
local STOP = {
    ["。"] = true, ["、"] = true, ["，"] = true, ["；"] = true, ["："] = true, ["！"] = true,
    ["？"] = true, ["（"] = true, ["）"] = true, ["「"] = true, ["」"] = true, ["『"] = true,
    ["』"] = true, ["【"] = true, ["】"] = true, ["《"] = true, ["》"] = true, ["〈"] = true,
    ["〉"] = true, ["“"] = true, ["”"] = true, ["‘"] = true, ["’"] = true, ["…"] = true,
    ["\227\128\128"] = true, ["\194\160"] = true,
}

-- ============================================================================
-- Acceptance checks on the trimmed text
--
-- All share the signature (url, line, s, scheme) so `find_links` can call them
-- alike: `s` is the one-based start of the match in `line`, `scheme` is lowercase.
-- ============================================================================

--- Validate scheme URL (`scheme://...`, `file:/...`, or opaque `scheme:...`).
---@param url string Candidate URL text
---@param _line string|nil Source line (unused)
---@param _s integer|nil Match start (unused)
---@param scheme string Lowercase scheme name
---@return boolean valid True when URL shape is valid for this scheme
local function is_scheme_url(url, _line, _s, scheme)
    local rest = #scheme + 2 -- index of the first byte after `scheme:`

    if scheme == "file" then return str_find(url, "^/+[^/]", rest) ~= nil end
    if str_find(url, "^//[^.]", rest) then return true end
    if not OPAQUE[scheme] then return false end
    if scheme == "data" then
        return str_find(url, "^[;,]", rest) ~= nil or str_find(url, "^[%w.+%-]+/", rest) ~= nil
    end
    return str_find(url, "^[^/]", rest) ~= nil
end

--- Validate SCP-style ref (`user@host:path`).
---@param url string Candidate URL text
---@return boolean valid True when it still looks like SCP syntax
local function is_scp(url)
    return str_find(url, SCP_ONLY) ~= nil
end

--- Validate `www.*` URL and reject tails of longer host/URL.
---@param url string Candidate URL text
---@param line string Full source line
---@param s integer 1-based match start
---@return boolean valid True when this is a standalone www URL
local function is_www(url, line, s)
    return not (s > 1 and str_find(line, "^[.@_/%-]", s - 1))
        and str_find(url, "^" .. WWW_GATE) ~= nil
end

--- Validate protocol-relative URL (`//host/...`) in a safe context.
---@param url string Candidate URL text
---@param line string Full source line
---@param s integer 1-based match start
---@return boolean valid True when context and host look valid
local function is_proto(url, line, s)
    return s > 1 and str_find(line, "^[\"'(=%[{,]", s - 1) ~= nil
        and (str_find(url, "^//[%w%-]+%.[%w.%-]") or str_find(url, "^//%[")) ~= nil
end

-- ============================================================================
-- Angle-bracket autolinks
-- ============================================================================

--- Resolve `<...>` autolink content to a target.
---@param inner string Text inside angle brackets
---@return string|nil target URL/target to open, or nil
local function find_autolink(inner)
    local scheme = str_match(inner, "^(%a[%w+.%-]*):")
    if scheme then
        return is_scheme_url(inner, nil, nil, str_lower(scheme)) and inner or nil
    end
    if str_find(inner, EMAIL_ONLY) then return "mailto:" .. inner end
    if str_find(inner, SCP_ONLY) then return inner end

    -- Protocol-relative: a host is required once userinfo and port are removed.
    -- IPv6 literals need no special case: `[::1]:80` keeps `[::1]`.
    local authority = str_match(inner, "^//([^/?#]*)")
    local host = authority and str_match(authority, "[^@]*$")
    return host and host ~= "" and not str_find(host, "^:%d*$") and inner or nil
end

-- ============================================================================
-- Scanning
-- ============================================================================

--- Quick check whether line may contain `www.` (any case mix).
---@param line string Source line
---@return integer|nil pos Position of `ww` pair, or nil
local function has_www(line)
    return str_find(line, "ww", 1, true) or str_find(line, "wW", 1, true)
        or str_find(line, "Ww", 1, true) or str_find(line, "WW", 1, true)
end

--- Check whether line may contain a scheme URL candidate.
---@param line string Source line
---@return boolean has_candidate True when `:/` or known opaque scheme is present
local function has_scheme(line)
    if str_find(line, ":/", 1, true) then return true end

    local colon = str_find(line, ":", 1, true)
    while colon do
        for i = colon - 1, colon > 11 and colon - 11 or 1, -1 do
            local byte = str_byte(line, i)
            local folded = bor(byte, 32)
            if folded >= 97 and folded <= 122 then
                if OPAQUE[str_lower(str_sub(line, i, colon - 1))] then return true end
            elseif byte ~= BYTE.HYPHEN then
                break
            end
        end
        colon = str_find(line, ":", colon + 1, true)
    end
    return false
end

--- Check if another URL starts at `pos` (for comma-split handling).
---@param value string Matched URL text
---@param pos integer 1-based byte position
---@return integer|nil start Match start position when URL starts here
local function has_url_start(value, pos)
    return str_find(value, "^[wW][wW][wW]%.", pos)
        or str_find(value, "^%a[%w+.%-]*://", pos)
        or str_find(value, "^[mM][aA][iI][lL][tT][oO]:", pos)
        or str_find(value, "^[%w._%%+%-]+@", pos)
end

--- Where a match must end, as a byte count: the position before the first cut.
--- A cut is a `,` before another URL, a `'` closing a quoted URL, or a STOP
--- sequence (lead byte >= 194). A plain byte loop can be JIT compiled. A match
--- always starts with an ASCII body byte, so the scan starts at byte 2.
---
--- @param value string matched text
--- @param quoted boolean whether the match starts right after a `'`
--- @return integer end_pos
local function find_url_end(value, quoted)
    for i = 2, #value do
        local byte = str_byte(value, i)
        if byte >= 194 then
            if STOP[str_sub(value, i, i + 2)] or STOP[str_sub(value, i, i + 1)] then return i - 1 end
        elseif byte == BYTE.COMMA then
            if has_url_start(value, i + 1) then return i - 1 end
        elseif quoted and byte == BYTE.SINGLE_QUOTE then
            return i - 1
        end
    end
    return #value
end

--- Append one link (create list on demand).
---@param links url-open.Link[]|nil Existing links list
---@param col_start integer 0-based link start column
---@param length integer Link length in bytes
---@param target string URL/target to open
---@return url-open.Link[] links Links list
local function add_link(links, col_start, length, target)
    links = links or {}
    links[#links + 1] = { col_start = col_start, col_end = col_start + length, target = target, kind = "url" }
    return links
end

--- Find every match of one pattern and append the resulting links.
---
--- @param links? url-open.Link[]
--- @param line string
--- @param pattern string a leading capture, when present, is the scheme
--- @param needle? string plain text every match contains; once it is gone from the rest of the line, the scan stops
--- @param is_valid? fun(url: string, line: string, s: integer, scheme: string|nil): boolean
--- @param prefix? string text added in front of the target (range is unchanged)
--- @return url-open.Link[]|nil
local function find_links(links, line, pattern, needle, is_valid, prefix)
    local init = 1
    while not needle or str_find(line, needle, init, true) do
        local s, e, scheme = str_find(line, pattern, init)
        if not s then break end

        local value = str_sub(line, s, e)
        -- a match starting at a quote-preceded position ends at the next `'`
        local len = find_url_end(value, str_byte(line, s - 1) == BYTE.SINGLE_QUOTE)
        if len < #value then
            value = str_sub(value, 1, len)
            e = s + len - 1 -- resume at the cut so the next URL is found
        end
        init = e + 1

        local url = trim_trailing_punctuation(value)
        if not is_valid or is_valid(url, line, s, scheme and str_lower(scheme)) then
            links = add_link(links, s - 1, #url, prefix and prefix .. url or url)
        elseif scheme and str_find(value, "://", 1, true) then
            init = s + #scheme + 1 -- `xs:http://a.com` hides a real URL
        end
    end
    return links
end

--- @type url-open.Parser
return {
    parse = function(_, line)
        -- Cheap plain checks first: most lines contain none of these. Each gate
        -- is a necessary condition for its pass, nothing more.
        local colon = str_find(line, ":", 1, true)
        local at = str_find(line, "@", 1, true)
        local slashes = str_find(line, "//", 1, true)
        local www = has_www(line) and str_find(line, WWW_GATE)
        if not (colon or at or slashes or www) then return nil end

        local links

        -- Angle links come first: on an identical range the earlier candidate
        -- wins, and brackets keep punctuation that trimming would drop. They
        -- always need `:`, `@` or `//`.
        if (colon or at or slashes) and str_find(line, "<", 1, true) then
            local pos, last, inner = str_find(line, "<([^%s<>]+)>")
            while pos do
                local url = find_autolink(inner)
                -- `pos` (one-based '<') equals the zero-based column of the first URL byte.
                if url then links = add_link(links, pos, #inner, url) end
                pos, last, inner = str_find(line, "<([^%s<>]+)>", last + 1)
            end
        end

        if colon and has_scheme(line) then
            links = find_links(links, line, COLON, ":", is_scheme_url)
        end
        if at then
            if colon and str_find(line, SCP_TAIL) then links = find_links(links, line, SCP, "@", is_scp) end
            if str_find(line, EMAIL_TAIL) then links = find_links(links, line, EMAIL, "@", nil, "mailto:") end
        end
        if www then links = find_links(links, line, WWW, nil, is_www, "https://") end
        if slashes and str_find(line, "[\"'(=%[{,]//") then
            links = find_links(links, line, PROTO, "//", is_proto)
        end

        return links
    end,
}
