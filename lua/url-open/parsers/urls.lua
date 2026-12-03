--- Generic URL source backed by the original deep Vim regex.
---
--- One parser handles explicit schemes, SCP-style `user@host.tld:` URLs,
--- and scheme-based angle-bracket URI autolinks.

local str_find, str_sub = string.find, string.sub
local str_byte, str_match, str_lower = string.byte, string.match, string.lower

local trim_trailing_punctuation = require("url-open.parsers.shared.util").trim_trailing_punctuation

local DIGIT_0, DIGIT_9 = 48, 57
local COLON = 58
local OPEN_SQUARE = 91

-- Parentheses are valid URL characters, including nested parentheses.
-- Unmatched trailing closing parentheses are handled by trim_trailing_punctuation.
local DEEP_PATTERN = [[\v\c%(%(h?ttps?|ftp|file|ssh|git)://|[a-z]+[@][a-z]+[.][a-z]+:)%([&:#*@~%_\-=?!+;()/0-9a-z]+%(%([.;/?]|[.][.]+)[&:#*@~%_\-=?!+()/0-9a-z]+|:\d+|,%(%(%(h?ttps?|ftp|file|ssh|git)://|[a-z]+[@][a-z]+[.][a-z]+:)@![0-9a-z]+))*|\([&:#*@~%_\-=?!+;/.()0-9a-z]*\)|\[[&:#*@~%_\-=?!+;/.()0-9a-z]*\]|\{%([&:#*@~%_\-=?!+;/.()0-9a-z]*|\{[&:#*@~%_\-=?!+;/.()0-9a-z]*\})\})+]]
local DEEP_REGEX = vim.regex(DEEP_PATTERN)

local ANGLE_PATTERN = "<[^%s<>]+>"

-- Allowed schemes for angle-bracket URI autolinks.
-- Keys are lowercase; input schemes are normalized before lookup.
local ANGLE_SCHEMES = {
    http = true,
    https = true,
    ftp = true,
    mailto = true,
    tel = true,
    data = true,
    ssh = true,
    git = true,
}

--- Return the host portion of an authority, or nil when it is empty.
local function host_of(authority)
    -- Greedy `.*@` takes the last '@' that still leaves a non-empty host.
    local host = str_match(authority, "^.*@(.+)$") or authority

    -- Drop a trailing numeric port.
    local digit_end = #host
    local has_digits = false

    while digit_end > 0 do
        local byte = str_byte(host, digit_end)
        if byte < DIGIT_0 or byte > DIGIT_9 then break end

        has_digits = true
        digit_end = digit_end - 1
    end

    if has_digits and digit_end > 0 and str_byte(host, digit_end) == COLON then
        host = str_sub(host, 1, digit_end - 1)
    end

    -- Unwrap an IPv6 literal.
    if str_byte(host, 1) == OPEN_SQUARE then
        local close = str_find(host, "]", 2, true)
        if close then
            host = str_sub(host, 2, close - 1)
        end
    end

    return host ~= "" and host or nil
end

--- Check whether an angle-bracket candidate has an allowed scheme or host.
local function is_openable_angle_url(value)
    local scheme = str_match(value, "^([%a][%w+%.%-]*):")

    if scheme then
        return ANGLE_SCHEMES[str_lower(scheme)] == true
    end

    -- Without a scheme, only a protocol-relative URL with a host is accepted.
    local authority = str_match(value, "^//([^/?#]*)")
    return authority ~= nil and host_of(authority) ~= nil
end

--- Build a URL match from its zero-based starting column.
local function build(col_start, raw, angle_autolink)
    -- Angle brackets already delimit the URI, so trailing punctuation
    -- inside them must remain part of the URL.
    local url = angle_autolink and raw or trim_trailing_punctuation(raw)
    if url == "" then return nil end

    if angle_autolink and not is_openable_angle_url(url) then
        return nil
    end

    return {
        col_start = col_start,
        col_end = col_start + #url,
        url = url,
    }
end

--- @type url-open.Parser
return {
    parse = function(_, line, bufnr, row)
        local line_len = #line
        local links
        local count = 0

        -- Detect scheme-based and SCP-style URLs.
        --
        -- match_line() supports a starting byte offset without allocating
        -- a new suffix string for every subsequent match. This relies on
        -- `line` being identical to the current buffer line at `bufnr, row`.
        local init = 0

        while init < line_len do
            local rel_start, rel_end = DEEP_REGEX:match_line(bufnr, row, init)
            if not rel_start then break end

            local start_col = init + rel_start
            local end_col = init + rel_end

            local link = build(
                start_col,
                str_sub(line, start_col + 1, end_col)
            )

            if link then
                if not links then links = {} end

                count = count + 1
                links[count] = link
            end

            -- Resume at the exclusive end of the previous match.
            init = end_col
        end

        -- Detect scheme-based angle-bracket URI autolinks.
        init = 1

        while true do
            local start_pos, end_pos = str_find(line, ANGLE_PATTERN, init)
            if not start_pos then break end

            -- The one-based position of '<' is also the zero-based
            -- column of the first URL byte immediately after it.
            local link = build(
                start_pos,
                str_sub(line, start_pos + 1, end_pos - 1),
                true
            )

            if link then
                if not links then links = {} end

                count = count + 1
                links[count] = link
            end

            -- string.find() uses one-based inclusive end positions.
            init = end_pos + 1
        end

        if count == 0 then return nil end

        -- Some angle candidates may overlap deep matches. Let the central
        -- collector sort candidates and resolve those overlaps.
        return links
    end,
}
