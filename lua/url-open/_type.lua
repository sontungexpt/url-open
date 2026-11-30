--- Type declarations for url-open. Runtime values are plain Lua tables.
--- All columns are 0-based byte offsets, all rows are 0-based buffer rows.


--- One match of a Lua pattern in a line. Handlers get the whole match and every
--- capture. `captures` is always a table; `n` is 0 when the pattern has no
--- captures. Empty captures `()` are position numbers, normal captures are
--- strings, and unmatched optional captures are nil.
---
---@alias url-open.PatternMatch.Capture string|integer|nil
---@alias url-open.PatternMatch.Captures { n: integer, [integer]: url-open.PatternMatch.Capture }
---
---@class url-open.PatternMatch
---@field col_start integer first byte of the match (inclusive)
---@field col_end   integer byte after the match (exclusive)
---@field value     string the matched text
---@field pattern   string the Lua pattern that produced the match
---@field captures  url-open.PatternMatch.Captures captures in pattern order; `n` is authoritative

--- A link produced by a parser. Pattern-only parsers get `col_start`,
--- `col_end` and `url` from the match; `resolve` and `parse` must set them.
---
--- Core rejects a link that is empty, outside its row, outside the parsed
--- range, or overlapping a link from a higher-priority parser.
---
---@class url-open.Link
---@field col_start integer first byte of the link text (inclusive)
---@field col_end   integer byte after the link text (exclusive)
---@field url       string target passed to `vim.ui.open`; must not be empty
---@field hl_group? string highlight group for this link; defaults to the configured one
---@field row?      integer row the link sits on; defaults to the row being parsed

--- Implementation fields. Lazy parser modules provide only these.
---
--- Simple case: `pattern` (+ optional `resolve`). Use `parse` for custom
--- scanning, non-Lua regexes, or merging several match sources. `parse` and
--- `pattern` are independent: when both are set, both run and may produce links.
---
---@alias url-open.Parser.Pattern string|string[] one Lua pattern or a list of them
---@class url-open.Parser
---@field parse?    fun(parser: url-open.Parser, line: string, bufnr: integer, row: integer): url-open.Link[]|nil returns every link found in `line`; owns its ranges
---@field pattern?  url-open.Parser.Pattern|fun(parser: url-open.Parser, line: string, bufnr: integer, row: integer): url-open.Parser.Pattern|nil Lua pattern(s) to search `line` with; a function can choose them per line
---@field resolve?  fun(parser: url-open.Parser, match: url-open.PatternMatch, bufnr: integer, row: integer): url-open.Link|nil turns a match into a link; nil rejects the match; without it the whole match is the URL

--- A parser config entry, identified by its key in `parsers`.
---
--- Control metadata lives here, never in a lazy parser module. A parser that
--- conflicts with an accepted parser wins only with higher priority, from
--- either side of the declaration; equal priorities keep config order.
---
---@class url-open.ParserSpec : url-open.Parser
---@field name?      string parser name; defaults to its key in `parsers`
---@field enabled?   boolean|string|string[]|fun(bufnr: integer): boolean|nil run only when true, when the buffer name matches a Lua pattern, or when the function returns true; absent means off
---@field priority?  number|fun(a: url-open.ParserSpec, b: url-open.ParserSpec, bufnr: integer): boolean lower runs first and wins overlaps; a function returns true when `a` goes before `b`; defaults to 999
---@field config?    table<string, any> free-form options for the parser's own use
---@field path?      string module whose implementation fields are loaded lazily on first access
---@field conflicts? string[] parser names skipped when this parser is enabled

---@class url-open.Config.Excluded
---@field filetypes? string[] filetypes where highlighting and opening are off
---@field buftypes?  string[] buftypes where highlighting and opening are off
---@field buffer?    fun(bufnr: integer): boolean|nil return true to exclude this buffer
---
--- A buffer can also opt out with `vim.b[bufnr].url_open_disabled = true`.

---@class url-open.Config.Highlight
---@field enabled boolean draw this highlight
---@field hl_group string highlight group used for links without their own `hl_group`

---@class url-open.Config.HighlightGroups
---@field link   url-open.Config.Highlight every link in the visible rows
---@field active url-open.Config.Highlight the link the cursor would open

---@class url-open.Config
---@field exact_cursor_match boolean true: pick a link only when the cursor is on it; false: fall back to the nearest link to the right, then the last one on the row
---@field native_mapping boolean create a native `gx` keymap that opens the URL under the cursor
---@field highlight url-open.Config.HighlightGroups highlight settings
---@field excluded  url-open.Config.Excluded buffers to skip
---@field parsers   table<string, url-open.ParserSpec|false> parsers by name; `false` disables one

--- Highlight options accepted by `setup()` / `override()`.
---
---@class url-open.HighlightOptions
---@field enabled?  boolean draw this highlight
---@field hl_group? string highlight group for links without their own

---@class url-open.Options
---@field exact_cursor_match? boolean see `url-open.Config`
---@field native_mapping? boolean see `url-open.Config`
---@field highlight? { link?: url-open.HighlightOptions, active?: url-open.HighlightOptions } highlight overrides
---@field excluded?  url-open.Config.Excluded buffers to skip
---@field parsers?   table<string, url-open.ParserSpec|false> parser overrides; `false` disables one
