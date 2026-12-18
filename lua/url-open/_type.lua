--- Type declarations for url-open. Runtime values are plain Lua tables.
--- All columns are 0-based byte offsets; all rows are 0-based buffer rows.

--- One match of a Lua pattern in a line.
---@alias url-open.PatternMatch.Capture string|integer|nil
---@alias url-open.PatternMatch.Captures { n: integer, [integer]: url-open.PatternMatch.Capture }

---@class url-open.PatternMatch
---@field col_start integer first byte of the match (inclusive)
---@field col_end   integer byte after the match (exclusive)
---@field value     string matched text
---@field pattern   string Lua pattern that produced the match
---@field captures  url-open.PatternMatch.Captures captures in pattern order

--- A link produced by a parser.
---@class url-open.Link
---@field col_start integer first byte of the link text (inclusive)
---@field col_end   integer byte after the link text (exclusive)
---@field target    string target to open; must not be empty
---@field kind?     "url"|"path" Optional parser hint for target classification: "url" or "path"
---@field hl_group? string highlight group; defaults to the built-in link group
---@field row?      integer row the link sits on; defaults to the row being parsed
---@field priority? number lower wins overlaps; overrides the parser's default priority

--- A link with a resolved 0-based buffer row.
---@class url-open.ResolvedLink : url-open.Link
---@field row integer 0-based row the link sits on

--- A Lua pattern or a list of Lua patterns.
---@alias url-open.Parser.Pattern string|string[]

--- Parser implementation callbacks.
---@class url-open.Parser
---@field parse? fun(parser: url-open.ParserSpec, line: string, bufnr: integer, row: integer): url-open.Link[]|nil
---@field pattern? url-open.Parser.Pattern|fun(parser: url-open.ParserSpec, line: string, bufnr: integer, row: integer): url-open.Parser.Pattern|nil
---@field resolve? fun(parser: url-open.ParserSpec, match: url-open.PatternMatch, line: string, bufnr: integer, row: integer): url-open.Link|nil
---@field verify_on_conflict? fun(parser: url-open.ParserSpec, link: url-open.Link, bufnr: integer): boolean|nil

--- A parser config entry, identified by its key in `parsers`.
---@alias url-open.ParserSpec.Priority number|fun(bufnr: integer): number|nil
---@alias url-open.ParserSpec.Enabled boolean|string|string[]|fun(bufnr: integer, bufname: string): boolean|nil
---
---@generic C : table
---@class url-open.ParserSpec<C> : url-open.Parser
---@field name?      string parser name; defaults to its key in `parsers`
---@field enabled?   url-open.ParserSpec.Enabled run only when true, when the buffer name matches a Lua pattern, or when the function returns true; absent means off
---@field priority?  url-open.ParserSpec.Priority default priority for this parser's links; lower values win before span length is considered; non-numbers fall back to 999
---@field config?    C parser-owned options
---@field path?      string module whose implementation callbacks are loaded lazily

---@class url-open.Config.Excluded
---@field filetypes? string[] filetypes where highlighting and opening are off
---@field buftypes?  string[] buftypes where highlighting and opening are off
---@field buffer?    fun(bufnr: integer): boolean|nil return true to exclude this buffer

---@class url-open.Config.HighlightGroups
---@field link   boolean draw every link in the visible rows
---@field active boolean draw the link the cursor would open

---@alias url-open.Config.Confirm.SplitDirection "left"|"right"|"above"|"below"
---@alias url-open.Config.Confirm.Behavior "ask"|"trust_safe"|"safe_only"

---@class url-open.Config.Confirm
---@field enabled boolean Show confirmation/safety UI before opening.
---@field split? url-open.Config.Confirm.SplitDirection Where Neovim views open; defaults to right.
---@field default_yes? boolean Preselect Yes when true, or No when false.
---@field mode? url-open.Config.Confirm.Behavior Confirmation behavior: "ask" prompts as needed; "trust_safe" skips prompts for safe targets; "safe_only" skips prompts and allows only safe actions.

---@class url-open.Config
---@field exact_cursor_match boolean true: pick a link only when the cursor is on it; false: fall back to the nearest link to the right, then the last one on the row
---@field native_mapping boolean create a native `gx` keymap that opens the URL under the cursor
---@field cmd? string[]|fun(path: string): (string[]|nil, boolean?) Custom system command. string[] appends target; function receives target and returns argv plus optional `raw_cmd` flag (true = use argv as-is). nil uses the OS default.
---@field confirm url-open.Config.Confirm Confirmation/safety UI options
---@field highlight url-open.Config.HighlightGroups highlight settings
---@field excluded  url-open.Config.Excluded buffers to skip
---@field parsers   table<string, url-open.ParserSpec|false> parsers by name; `false` disables one

---@class url-open.Options
---@field exact_cursor_match? boolean see `url-open.Config`
---@field native_mapping? boolean see `url-open.Config`
---@field cmd? string[]|fun(path: string): (string[]|nil, boolean?) see `url-open.Config`
---@field confirm? url-open.Config.Confirm|{ enabled?: boolean, split?: url-open.Config.Confirm.SplitDirection, default_yes?: boolean, mode?: url-open.Config.Confirm.Behavior } confirm overrides
---@field highlight? { link?: boolean, active?: boolean } highlight overrides
---@field excluded?  url-open.Config.Excluded buffers to skip
---@field parsers?   table<string, url-open.ParserSpec|false> parser overrides; `false` disables one
