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
---@field priority? integer lower wins overlaps; overrides the parser's default priority

--- A link with a resolved 0-based buffer row.
---@class url-open.RowResolvedLink : url-open.Link
---@field row integer 0-based row the link sits on

--- A Lua pattern or a list of Lua patterns.
---@alias url-open.Parser.Pattern string|string[]

-- Shared parser/provider source types

---@alias url-open.Source.Priority number|fun(source: url-open.Source, bufnr: integer, link: url-open.RowResolvedLink): number|nil

---Return true to accept a link when it conflicts
---@alias url-open.Source.VerifyOnConflict fun(source: url-open.Source, bufnr: integer, link: url-open.RowResolvedLink): boolean|nil .

--- Fields shared by parser and provider implementations.
---@class url-open.Source
---@field name? string name; defaults to its key in config
---@field path? string module whose implementation callbacks are loaded lazily
---@field priority? url-open.Source.Priority Lower wins when links overlap.
---@field verify_on_conflict? url-open.Source.VerifyOnConflict
---@field hl_group? string highlight group to use for link highlighting
---@field config? table default source options (lazy module may define defaults; spec config overrides on load)

---@alias url-open.SourceSpec.Enabled boolean|string|string[]|fun(bufnr: integer, bufname: string): boolean|nil
--- Fields shared by parser and provider config entries.
---@class url-open.SourceSpec : url-open.Source
---@field enabled? url-open.SourceSpec.Enabled

-- Parsers

--- Parser implementation callbacks.
---@class url-open.Parser
---@field parse? fun(parser: url-open.ParserSpec, line: string, bufnr: integer, row: integer): url-open.Link[]|nil
---@field pattern? url-open.Parser.Pattern|fun(parser: url-open.ParserSpec, line: string, bufnr: integer, row: integer): url-open.Parser.Pattern|nil, boolean?
---@field resolve? fun(parser: url-open.ParserSpec, match: url-open.PatternMatch, line: string, bufnr: integer, row: integer): url-open.Link|nil

--- Keyword list for `cond` lazy-load gate.
--- Plain string matching by default (`plain ~= false`); set `lowered = true` to lowercase the line before matching (needles should be lowercase).
---@class url-open.ParserSpec.Cond
---@field [integer] string
---@field plain? boolean Use plain text match (default true)
---@field lowered? boolean Lowercase line before matching

--- Parser config entry (keyed in `config.parsers`).
---@generic C : table
---@class url-open.ParserSpec<C> : url-open.SourceSpec, url-open.Parser
---@field config? C parser options; overrides lazy-module `config` on load
---@field cond? string|url-open.ParserSpec.Cond|fun(parser: url-open.ParserSpec, line: string, bufnr: integer, row: integer): boolean One-time lazy-load gate (spec-only). Checked per line until it passes once; after pass the parser loads and `cond` is never evaluated again.

-- Providers

--- Provider implementation callbacks.
--- Providers are cache/event-driven: `provide()` should read cached data only.
--- When cache is stale, update it asynchronously and call `require("url-open").invalidate_highlighting(bufnr, first_row, last_row)`.
---@class url-open.Provider : url-open.Source
---@field attach?  fun(provider: url-open.ProviderSpec) Called when the provider resolves as enabled. Not called again while attached.
---@field detach?  fun(provider: url-open.ProviderSpec) Called when an attached provider resolves as disabled.
---@field provide? fun(provider: url-open.ProviderSpec, bufnr: integer, first_row: integer, last_row: integer): url-open.Link[]|nil Return cached links for the range.

--- Provider config entry (keyed in `config.providers`).
---@generic C : table
---@class url-open.ProviderSpec<C> : url-open.SourceSpec, url-open.Provider
---@field config? C provider options; overrides lazy-module `config` on load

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
---@field providers table<string, url-open.ProviderSpec|false> providers by name; `false` disables one

---@class url-open.Options
---@field exact_cursor_match? boolean see `url-open.Config`
---@field native_mapping? boolean see `url-open.Config`
---@field cmd? string[]|fun(path: string): (string[]|nil, boolean?) see `url-open.Config`
---@field confirm? url-open.Config.Confirm|{ enabled?: boolean, split?: url-open.Config.Confirm.SplitDirection, default_yes?: boolean, mode?: url-open.Config.Confirm.Behavior } confirm overrides
---@field highlight? { link?: boolean, active?: boolean } highlight overrides
---@field excluded?  url-open.Config.Excluded buffers to skip
---@field parsers?   table<string, url-open.ParserSpec|false> parser overrides; `false` disables one
---@field providers?  table<string, url-open.ProviderSpec|false> provider overrides; `false` disables one
