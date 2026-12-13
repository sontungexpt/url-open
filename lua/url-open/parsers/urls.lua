--- URL source parser built from Lua patterns only.
---
--- The parser RECOGNISES every format below. It never decides whether a link
--- is safe: `opener.lua` does (allowlist for the OS, text view for the rest).
--- Overlaps between candidates and range validation are settled by the core,
--- so this file only produces candidates.
---
--- SUPPORTED FORMATS
---
--- 1. `scheme://body` with ANY scheme (letter, then letters, digits, `+`, `.`,
---    `-`; case-insensitive)
---      https://example.com/path?q=1&r=2#frag     HTTP://EXAMPLE.COM
---      ftp:// ftps:// ssh:// git:// sftp:// ws:// wss:// irc:// ...
---      http://[::1]:8080/             (IPv6 literal and port)
---      https://host.com/a%20b         (percent-encoding)
---      https://host.com/a_(b)         (balanced brackets are kept)
---      https://maps.com/@37.77,-122.41,15z   (commas inside the URL)
---      https://ja.wikipedia.org/wiki/日本     (non-ASCII, IRI)
---      git+https://host.com/repo      (the whole text is the link)
---    The scheme starts at a word boundary, so `sftp://x` is one `sftp` link.
---
--- 2. File URLs: `file:///path`, `file:/path`, `file://localhost/path`
---
--- 3. Opaque schemes `scheme:body` (see OPAQUE): mailto, tel, sms, smsto, mms,
---    geo, magnet, urn, news, data, javascript, vbscript, xmpp, sip, sips,
---    callto, facetime, skype, bitcoin, webcal, view-source, blob, doi
---      mailto:user@host.com?subject=Hi%20there   tel:+1-555-123-4567
---      geo:37.77,-122.41   magnet:?xt=urn:btih:abc   urn:isbn:0451450523
---      data:text/plain;base64,aGk=   data:,hello   javascript:void(0)
---    `data:` needs `;`, `,` or a media type (`a/b`) right after it, so
---    `{data:1}` is not a link.
---
--- 4. SCP-style `user@host.tld:path` (subdomains, digits and `-` allowed; the
---    host must end in a letter, so `pkg@1.2.3:` is not SCP)
---      git@github.com:user/repo.git     deploy-user@my-host.example.com:srv/app
---
--- 5. `www.` links without a scheme (opened as https://...)
---
--- 6. Bare email addresses (opened as mailto:...); the domain must start with
---    a letter and end in 2+ letters, so `pkg@1.0.0-beta` is not an email
---
--- 7. Bare protocol-relative `//host.tld/path` (opened as https://...), only
---    right after `"` `'` `(` `=` `[` `{` or `,`, and only with a dotted or
---    IPv6 host (so `// comment` and `//TODO` are not links)
---      <script src="//cdn.example.com/a.js">     [t](//example.com/x)
---
--- 8. Angle-bracket autolinks `<uri>` (no spaces, no `<` or `>` inside;
---    punctuation inside the brackets is kept)
---      <https://x.com>  <mailto:a@b.com>  <tel:+123>  <file:///tmp/x>
---      <sftp://h/x>  <data:text/plain,hi>  <magnet:?xt=...>
---      <user@host.com>  <git@github.com:user/repo.git>  <//host.com/path>
---    `scheme:` without `//` must be one of OPAQUE, so `<xs:element>` and
---    `<std::vector>` are not links.
---
--- SPLITTING AND TRIMMING (formats 1-7)
---    * `https://a.com,https://b.com` gives two links: a comma is a cut point
---      only when a URL (scheme, `www.`, `mailto:`, `user@`) follows it.
---    * A URL that starts right after a `'` ends at the next `'`.
---    * A URL ends at CJK punctuation, curly quotes, an ellipsis, U+3000 and a
---      no-break space (see STOPS).
---    * Trailing `. , : ; ! ? ' " < >` are dropped, and so are unmatched
---      `)` `]` `}` (for example the `)` of Markdown `[t](https://x.com)`).
---    * Matches left with no target (`http://`, `file:/`, `mailto:`) are dropped.
---    * A `www.` link right after `.`, `@`, `-`, `_` or `/` is skipped.
---
--- URL BODY CHARACTERS
---    Letters, digits, bytes >= 128, and  & : # * @ ~ % _ - = ? ! + ; ( ) / [ ]
---    { } $ , '  and `.` (the first character cannot be `.`). The URL stops at
---    whitespace, `"`, `` ` ``, `|`, `\`, `^`, `<` and `>`.
---
--- NOT RECOGNISED
---    * Schemes without `//` that are not in OPAQUE (`foo:bar` is just text).
---    * SCP-style hosts without a dot (`git@myserver:repo.git`).
---    * Dotted names without `www.` (`example.com/path`): too many false
---      positives in code (`obj.method`, `file.txt`).
---    * URLs wrapped over several lines (the parser works one line at a time).
---    * Internationalised domain names are recognised, not converted to punycode.
---
--- Keep this file saved as UTF-8: `STOPS` contains literal CJK characters.

local str_find, str_sub, str_byte = string.find, string.sub, string.byte
local str_match, str_lower, str_gmatch = string.match, string.lower, string.gmatch

local function lower_ascii(s)
    return (str_find(s, "%u")) and str_lower(s) or s
end

local shared = require("url-open.parsers.shared.util")
local trim_trailing_punctuation = shared.trim_trailing_punctuation
local BYTE = shared.BYTE

-- ============================================================================
-- Patterns
-- ============================================================================

-- URL body. Trailing junk is trimmed afterwards; `,` and `'` are cut by
-- `cut_point` when they end a URL.
local CHARS = "%w&:#*@~%%_%-=?!+;()/%[%]{}$,'\128-\255"
local TAIL = "[" .. CHARS .. "][" .. CHARS .. ".]*" -- first char cannot be '.'

local LOCAL = "[%w._%%+%-]+"
local EMAIL_TAIL = "@%a[%w%-]*%.[%w.%-]*%a%a"
local SCP_HEAD = "[%w._%-]+"
local SCP_TAIL = "@[%w%-]+%.[%w.%-]*%a:"

-- `%f[%w]` anchors at the start of a word. COLON captures the scheme and
-- covers `scheme://`, `file:/` and opaque `scheme:body` in a single pass.
local COLON = "%f[%w](%a[%w+.%-]*):" .. TAIL
local SCP = "%f[%w]" .. SCP_HEAD .. SCP_TAIL .. TAIL
local WWW = "%f[%w][wW][wW][wW]%." .. TAIL
local EMAIL = "%f[%w]" .. LOCAL .. EMAIL_TAIL
local PROTO = "//" .. TAIL

-- Necessary conditions: a pass can only emit a link if its gate matches the
-- line, so a failing gate skips the whole pass without changing the result.
local COLON_GATE = ":[" .. CHARS .. "]"
local WWW_GATE = "[wW][wW][wW]%.[^./]+%.[^./]"
local PROTO_GATE = "[\"'(=%[{,]//"

local EMAIL_ONLY = "^" .. LOCAL .. EMAIL_TAIL .. "$"
local SCP_ONLY = "^" .. SCP_HEAD .. SCP_TAIL .. "."

-- Schemes written `scheme:body` (no `//`), lowercase.
local OPAQUE = {
    mailto = true,
    tel = true,
    sms = true,
    smsto = true,
    mms = true,
    geo = true,
    magnet = true,
    urn = true,
    news = true,
    data = true,
    javascript = true,
    vbscript = true,
    xmpp = true,
    sip = true,
    sips = true,
    callto = true,
    facetime = true,
    skype = true,
    bitcoin = true,
    webcal = true,
    ["view-source"] = true,
    blob = true,
    doi = true,
}

-- Bytes that may sit right before a bare `//host`: " ' ( = [ { ,
local PROTO_BEFORE = {
    [BYTE.DOUBLE_QUOTE] = true,
    [BYTE.SINGLE_QUOTE] = true,
    [BYTE.OPEN_ROUND] = true,
    [BYTE.EQUALS] = true,
    [BYTE.OPEN_SQUARE] = true,
    [BYTE.OPEN_BRACE] = true,
    [BYTE.COMMA] = true,
}

-- Bytes that, right before `www.`, mean it is the tail of something longer: . @ - _ /
local WWW_BLOCKED_BEFORE = {
    [BYTE.DOT] = true,
    [BYTE.AT] = true,
    [BYTE.HYPHEN] = true,
    [BYTE.UNDERSCORE] = true,
    [BYTE.SLASH] = true,
}

-- Punctuation and spaces that end a URL (UTF-8 literals).
local STOPS = {
    "。", "、", "，", "；", "：", "！", "？", "（", "）",
    "「", "」", "『", "』", "【", "】", "《", "》", "〈", "〉",
    "“", "”", "‘", "’", "…",
    "\227\128\128", -- U+3000 ideographic space
    "\194\160",  -- U+00A0 no-break space
}

-- ============================================================================
-- Acceptance checks on the trimmed text
--
-- All share the signature (url, before, scheme) so `scan` can call them alike.
-- ============================================================================

--- `scheme://x`, `file:/x` or `scheme:body` for an OPAQUE scheme.
--- `scheme` is lowercase and is the start of `url`.
local function accept_colon(url, _, scheme)
    local rest = #scheme + 2 -- index of the first byte after `scheme:`

    if scheme == "file" then return str_find(url, "^/+[^/]", rest) ~= nil end
    if str_find(url, "^//[^.]", rest) then return true end
    if not OPAQUE[scheme] then return false end

    if scheme == "data" then
        return str_find(url, "^[;,]", rest) ~= nil or str_find(url, "^[%w.+%-]+/", rest) ~= nil
    end

    return str_find(url, "^[^/]", rest) ~= nil
end

--- `user@host.tld:x`: trimming may have removed what followed the colon.
local function accept_scp(url)
    return str_find(url, SCP_ONLY) ~= nil
end

--- `www.host.tld`, unless it is the tail of a longer host or URL.
local function accept_www(url, before)
    return not WWW_BLOCKED_BEFORE[before]
        and str_find(url, "^[wW][wW][wW]%.[^./]+%.[^./]") ~= nil
end

--- `//host.tld/x` right after a quote, bracket or `=`, with a real host.
local function accept_proto(url, before)
    return PROTO_BEFORE[before] == true
        and (str_find(url, "^//[%w%-]+%.[%w.%-]") ~= nil or str_find(url, "^//%[") ~= nil)
end

-- ============================================================================
-- Angle-bracket autolinks
-- ============================================================================

--- Whether an authority has a host once userinfo and port are removed.
--- IPv6 literals need no special case: `[::1]:80` keeps `[::1]`.
local function has_host(authority)
    local host = str_match(authority, "[^@]*$")
    return host ~= "" and not str_find(host, "^:%d*$")
end

--- Target for an angle-bracket candidate, or nil when it is not a link.
local function angle_target(inner)
    local scheme = str_match(inner, "^(%a[%w+.%-]*):")
    if scheme then
        return accept_colon(inner, nil, lower_ascii(scheme)) and inner or nil
    end

    if str_find(inner, EMAIL_ONLY) then return "mailto:" .. inner end
    if str_find(inner, SCP_ONLY) then return inner end

    -- Protocol-relative: a host is required.
    local authority = str_match(inner, "^//([^/?#]*)")
    return authority and has_host(authority) and inner or nil
end

-- ============================================================================
-- Scanning
-- ============================================================================

--- Whether a URL starts at `pos`: a comma right before it ends the previous one.
local function starts_url(value, pos)
    local b = str_byte(value, pos)
    if not b then return false end
    if b >= BYTE.UPPER_A and b <= BYTE.UPPER_Z then b = b + 32 end
    if b >= 97 and b <= 122 then -- [a-z]
        if b == 119 then      -- w: www or scheme (e.g. wss://)
            return str_find(value, "^[wW][wW][wW]%.", pos) ~= nil
                or str_find(value, "^%a[%w+.%-]*://", pos) ~= nil
                or str_find(value, "^[%w._%%+%-]+@", pos) ~= nil
        end
        return str_find(value, "^%a[%w+.%-]*://", pos) ~= nil
            or str_find(value, "^[mM][aA][iI][lL][tT][oO]:", pos) ~= nil
            or str_find(value, "^[%w._%%+%-]+@", pos) ~= nil
    end
    if (b >= 48 and b <= 57) or b == 95 or b == 46 or b == 45 or b == 37 or b == 43 then -- [0-9_.-%+]
        return str_find(value, "^[%w._%%+%-]+@", pos) ~= nil
    end
    return false
end

--- Where a match must end, as a byte count: before the closing quote of a
--- quoted URL, before a comma that starts another URL, or before CJK punctuation.
--- A match always starts with an ASCII byte, so the result is at least 1.
---
--- @param value string matched text
--- @param before integer|nil byte right before the match
--- @return integer keep
local function cut_point(value, before)
    local keep = #value

    if before == BYTE.SINGLE_QUOTE then
        local quote = str_find(value, "'", 1, true)
        if quote then keep = quote - 1 end
    end

    local comma = str_find(value, ",", 1, true)
    while comma and comma <= keep do
        if starts_url(value, comma + 1) then
            keep = comma - 1
            break
        end
        comma = str_find(value, ",", comma + 1, true)
    end

    if str_find(value, "[\128-\255]", 1) then
        for i = 1, #STOPS do
            local stop = str_find(value, STOPS[i], 1, true)
            if stop and stop <= keep then keep = stop - 1 end
        end
    end

    return keep
end

--- Find every match of one pattern and append the resulting links.
---
--- @param line string
--- @param pattern string a leading capture, when present, is the scheme
--- @param accept? fun(url: string, before: integer|nil, scheme: string|nil): boolean
--- @param prefix? string text added in front of the target (range is unchanged)
--- @param links? url-open.Link[]
--- @return url-open.Link[]|nil
local function scan(line, pattern, accept, prefix, links)
    local init = 1

    while true do
        local s, e, scheme = str_find(line, pattern, init)
        if not s then return links end

        local before = s > 1 and str_byte(line, s - 1) or nil
        local value = str_sub(line, s, e)
        local keep = cut_point(value, before)

        if keep < #value then
            value = str_sub(value, 1, keep)
            e = s + keep - 1 -- resume at the cut so the next URL is found
        end
        init = e + 1

        local url = trim_trailing_punctuation(value)

        if not accept or accept(url, before, scheme and lower_ascii(scheme)) then
            links = links or {}
            links[#links + 1] = {
                col_start = s - 1,
                col_end = s - 1 + #url,
                target = prefix and (prefix .. url) or url,
                kind = "url",
            }
        elseif scheme and str_find(value, "://", 1, true) then
            -- `xs:http://a.com`: the rejected prefix hides a real URL.
            init = s + #scheme + 1
        end
    end
end

--- @type url-open.Parser
return {
    parse = function(_, line)
        -- Cheap plain checks first: most lines contain none of these. An angle
        -- link always needs `:`, `@` or `//`, so `<` is not part of this guard.
        local colon = str_find(line, ":", 1, true)
        local at = str_find(line, "@", 1, true)
        local slashes = str_find(line, "//", 1, true)
        local www = str_find(line, WWW_GATE)

        if not (colon or at or slashes or www) then return nil end

        local links

        -- Angle links come first: on an identical range the earlier candidate
        -- wins, and brackets keep punctuation that trimming would drop.
        if str_find(line, "<", 1, true) then
            for pos, inner in str_gmatch(line, "()<([^%s<>]+)>") do
                local url = angle_target(inner)
                -- `pos` (one-based '<') equals the zero-based column of the first URL byte.
                if url then
                    links = links or {}
                    links[#links + 1] = { col_start = pos, col_end = pos + #inner, target = url, kind = "url" }
                end
            end
        end

        if colon and str_find(line, COLON_GATE) then
            links = scan(line, COLON, accept_colon, nil, links)
        end

        if at then
            if colon and str_find(line, SCP_TAIL) then links = scan(line, SCP, accept_scp, nil, links) end
            if str_find(line, EMAIL_TAIL) then links = scan(line, EMAIL, nil, "mailto:", links) end
        end

        if www then links = scan(line, WWW, accept_www, "https://", links) end
        if slashes and str_find(line, PROTO_GATE) then links = scan(line, PROTO, accept_proto, nil, links) end

        return links
    end,
}
