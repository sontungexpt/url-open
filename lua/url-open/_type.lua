--- Type declarations for url-open. Runtime values are plain Lua tables.
--- All columns are 0-based byte offsets, and all rows are 0-based buffer rows.

--- One match of a Lua pattern in a line. Handlers receive the whole match and
--- every capture. `captures` is always present; `n` is authoritative because
--- optional captures may be nil.
---
---@alias url-open.PatternMatch.Capture string|integer|nil
---@alias url-open.PatternMatch.Captures { n: integer, [integer]: url-open.PatternMatch.Capture }
---
---@class url-open.PatternMatch
---@field col_start integer first byte of the match (inclusive)
---@field col_end   integer byte after the match (exclusive)
---@field value     string matched text
---@field pattern   string Lua pattern that produced the match
---@field captures  url-open.PatternMatch.Captures captures in pattern order

--- A link produced by a parser.
---
--- Pattern-only parsers receive `col_start`, `col_end`, and `url` from the
--- match. `parse` and `resolve` must provide these fields themselves.
---
--- Overlapping links on the same row are grouped into clusters. A link that
--- overlaps nothing is accepted directly. Inside a cluster, candidates compete
--- in this order:
---   1. Lower `priority` wins.
---   2. Longer ranges win when priorities are equal.
---   3. Earlier discovery order breaks remaining ties.
---
--- A candidate overlapping an already accepted link is skipped. Any other
--- candidate is passed to its parser's optional `accept_on_conflict` callback.
--- If the callback rejects it, its range stays available to lower-ranked
--- candidates.
---
---@class url-open.Link
---@field col_start integer first byte of the link text (inclusive)
---@field col_end   integer byte after the link text (exclusive)
---@field url       string target passed to `vim.ui.open`; must not be empty
---@field hl_group? string highlight group for this link; defaults to the configured one
---@field row?      integer row the link sits on; defaults to the row being parsed
---@field priority? number lower wins overlaps; overrides the parser's default priority, then defaults to 999

--- A Lua pattern or a list of Lua patterns.
---@alias url-open.Parser.Pattern string|string[]

--- Parser implementation callbacks.
---
--- A parser can use `parse`, `pattern` with optional `resolve`, or both.
--- When both `parse` and `pattern` are set, both sources run and may produce
--- competing candidates. Lines longer than 4096 bytes are not parsed.
---
---@class url-open.Parser
--- Return every link found in the line. The parser owns each link's range.
---@field parse? fun(parser: url-open.ParserSpec, line: string, bufnr: integer, row: integer): url-open.Link[]|nil
--- Lua pattern(s) to search in the line; a function may choose patterns per line.
---@field pattern? url-open.Parser.Pattern|fun(parser: url-open.ParserSpec, line: string, bufnr: integer, row: integer): url-open.Parser.Pattern|nil
--- Turn a pattern match into a link; nil rejects that match. Without `resolve`,
--- the whole match becomes the URL.
---@field resolve? fun(parser: url-open.ParserSpec, match: url-open.PatternMatch, line: string, bufnr: integer, row: integer): url-open.Link|nil
--- Verify an overlapping match to prevent false positives (e.g. a path
--- that does not exist), allowing another matching candidate to be considered.
--- Return `true` to accept it; `false` or `nil` lets the next candidate try.
---@field verify_on_conflict? fun(parser: url-open.ParserSpec, link: url-open.Link, bufnr: integer): boolean|nil

--- A parser config entry, identified by its key in `parsers`.
---
--- Configuration metadata lives here, not in a lazy parser module.
---
---@alias url-open.ParserSpec.Priority number|fun(bufnr: integer): number|nil
---@alias url-open.ParserSpec.Enabled boolean|string|string[]|fun(bufnr: integer): boolean|nil
---@class url-open.ParserSpec : url-open.Parser
---@field name?      string parser name; defaults to its key in `parsers`
---@field enabled?   url-open.ParserSpec.Enabled run only when true, when the buffer name matches a Lua pattern, or when the function returns true; absent means off
---@field priority?  url-open.ParserSpec.Priority default priority for this parser's links; lower values win before span length is considered; a function is called once per pass and should be cheap; non-numbers fall back to 999
---@field config?    table<string, any> free-form options for the parser's own use
---@field path?      string module whose implementation callbacks are loaded lazily

---@class url-open.Config.Excluded
---@field filetypes? string[] filetypes where highlighting and opening are off
---@field buftypes?  string[] buftypes where highlighting and opening are off
---@field buffer?    fun(bufnr: integer): boolean|nil return true to exclude this buffer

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
