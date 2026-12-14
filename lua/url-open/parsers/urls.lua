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
---      no-break space (see STOP).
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
--- Keep this file saved as UTF-8: `STOP` contains literal CJK characters.

local str_find, str_sub, str_byte = string.find, string.sub, string.byte
local str_match, str_lower, str_gmatch = string.match, string.lower, string.gmatch

local trim_trailing_punctuation = require("url-open.parsers.shared.util").trim_trailing_punctuation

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

local EMAIL_ONLY = "^" .. LOCAL .. EMAIL_TAIL .. "$"
local SCP_ONLY = "^" .. SCP_HEAD .. SCP_TAIL .. "."
local WWW_GATE = "[wW][wW][wW]%.[^./]+%.[^./]"
local WWW_ONLY = "^" .. WWW_GATE
local PROTO_GATE = "[\"'(=%[{,]//"

-- Bytes that can start a cut inside a match: a `,` before another URL, a `'`
-- closing a quoted URL, or the lead byte of a STOP sequence (\194 U+00A0,
-- \226 curly quotes and ellipsis, \227 CJK punctuation, \239 fullwidth forms).
local CUT = "[,\194\226\227\239]"
local CUT_QUOTED = "[',\194\226\227\239]"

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

-- Gate for the COLON pass, which only yields `:/` links (scheme://, file:/) or
-- OPAQUE schemes: the `name:` of every OPAQUE scheme, built once from OPAQUE.
local OPAQUE_COLON = {}
for name in pairs(OPAQUE) do
    OPAQUE_COLON[#OPAQUE_COLON + 1] = name .. ":"
end

-- Punctuation and spaces that end a URL (UTF-8 literals).
local STOP = {
    ["。"] = true, ["、"] = true, ["，"] = true, ["；"] = true, ["："] = true,
    ["！"] = true, ["？"] = true, ["（"] = true, ["）"] = true,
    ["「"] = true, ["」"] = true, ["『"] = true, ["』"] = true,
    ["【"] = true, ["】"] = true, ["《"] = true, ["》"] = true,
    ["〈"] = true, ["〉"] = true,
    ["“"] = true, ["”"] = true, ["‘"] = true, ["’"] = true, ["…"] = true,
    ["\227\128\128"] = true, -- U+3000 ideographic space
    ["\194\160"] = true, -- U+00A0 no-break space
}

-- ============================================================================
-- Acceptance checks on the trimmed text
--
-- All share the signature (url, line, s, scheme) so `scan` can call them alike:
-- `s` is the one-based start of the match in `line`, `scheme` is lowercase.
-- ============================================================================

--- `scheme://x`, `file:/x` or `scheme:body` for an OPAQUE scheme.
--- `url` starts with `scheme`.
local function accept_colon(url, _, _, scheme)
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

--- `www.host.tld`, unless it is the tail of a longer host or URL (after `.@-_/`).
local function accept_www(url, line, s)
    return not (s > 1 and str_find(line, "^[.@_/%-]", s - 1))
        and str_find(url, WWW_ONLY) ~= nil
end

--- `//host.tld/x` right after a quote, bracket or `=`, with a real host.
local function accept_proto(url, line, s)
    return s > 1 and str_find(line, "^[\"'(=%[{,]", s - 1) ~= nil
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
        return accept_colon(inner, nil, nil, str_lower(scheme)) and inner or nil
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

--- Whether the line may hold `www.` in any letter case: every case mix of
--- `www` contains one of these pairs, and plain finds are the cheapest test.
local function has_www(line)
    return str_find(line, "ww", 1, true) or str_find(line, "wW", 1, true)
        or str_find(line, "Ww", 1, true) or str_find(line, "WW", 1, true)
end

--- Whether a URL starts at `pos`: a comma right before it ends the previous one.
local function starts_url(value, pos)
    return str_find(value, "^[wW][wW][wW]%.", pos)
        or str_find(value, "^%a[%w+.%-]*://", pos)
        or str_find(value, "^[mM][aA][iI][lL][tT][oO]:", pos)
        or str_find(value, "^[%w._%%+%-]+@", pos)
end

--- Where a match must end, as a byte count: the position before the first cut.
--- One walk over the cut candidates replaces a separate search per kind. A match
--- always starts with an ASCII body byte, so the result is at least 1.
---
--- @param value string matched text
--- @param quoted boolean whether the match starts right after a `'`
--- @return integer keep
local function cut_point(value, quoted)
    local cut = quoted and CUT_QUOTED or CUT
    local i = str_find(value, cut)

    while i do
        local byte = str_byte(value, i)

        if byte == 39 then -- `'`, only a candidate when quoted
            return i - 1
        elseif byte == 44 then -- `,`
            if starts_url(value, i + 1) then return i - 1 end
        elseif STOP[str_sub(value, i, i + 2)] or STOP[str_sub(value, i, i + 1)] then
            return i - 1
        end

        i = str_find(value, cut, i + 1)
    end

    return #value
end

--- Find every match of one pattern and append the resulting links.
---
--- @param line string
--- @param pattern string a leading capture, when present, is the scheme
--- @param needle? string plain text every match contains; once it is gone from the rest of the line, the scan stops
--- @param accept? fun(url: string, line: string, s: integer, scheme: string|nil): boolean
--- @param prefix? string text added in front of the target (range is unchanged)
--- @param links? url-open.Link[]
--- @return url-open.Link[]|nil
local function scan(line, pattern, needle, accept, prefix, links)
    local init = 1

    while true do
        if needle and not str_find(line, needle, init, true) then return links end

        local s, e, scheme = str_find(line, pattern, init)
        if not s then return links end

        local value = str_sub(line, s, e)
        local keep = cut_point(value, s > 1 and str_byte(line, s - 1) == 39)

        if keep < #value then
            value = str_sub(value, 1, keep)
            e = s + keep - 1 -- resume at the cut so the next URL is found
        end
        init = e + 1

        local url = trim_trailing_punctuation(value)

        if not accept or accept(url, line, s, scheme and str_lower(scheme)) then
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

--- Whether the COLON pass can yield anything: `:/` or an OPAQUE scheme name.
--- The line is lowercased only when the `:/` check fails, so most lines never pay for it.
local function colon_candidate(line)
    if str_find(line, ":/", 1, true) then return true end

    local low = str_lower(line)
    for i = 1, #OPAQUE_COLON do
        if str_find(low, OPAQUE_COLON[i], 1, true) then return true end
    end

    return false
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
            for pos, inner in str_gmatch(line, "()<([^%s<>]+)>") do
                local url = angle_target(inner)
                -- `pos` (one-based '<') equals the zero-based column of the first URL byte.
                if url then
                    links = links or {}
                    links[#links + 1] = { col_start = pos, col_end = pos + #inner, target = url, kind = "url" }
                end
            end
        end

        if colon and colon_candidate(line) then
            links = scan(line, COLON, ":", accept_colon, nil, links)
        end

        if at then
            if colon and str_find(line, SCP_TAIL) then links = scan(line, SCP, "@", accept_scp, nil, links) end
            if str_find(line, EMAIL_TAIL) then links = scan(line, EMAIL, "@", nil, "mailto:", links) end
        end

        if www then links = scan(line, WWW, nil, accept_www, "https://", links) end
        if slashes and str_find(line, PROTO_GATE) then links = scan(line, PROTO, "//", accept_proto, nil, links) end

        return links
    end,
}
