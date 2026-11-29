--- Internal type declarations for url-open.
---
--- Runtime values are plain Lua tables. Shapes are kept inline unless an alias
--- removes real repetition.

---@alias url-open.Patterns string|string[]

--- A Lua pattern match converted to the plugin's column convention.
---
--- Handlers receive only the whole match. A parser that needs a smaller part
--- can re-run its own pattern or string logic inside `resolve`.
---
---@class url-open.PatternMatch
---@field col_start integer 0-based inclusive byte column
---@field col_end   integer 0-based exclusive byte column
---@field value     string matched text
---@field pattern   string Lua pattern that produced the match

--- A parser-produced decoration. Resolver and parse handlers must return all
--- three fields; pattern-only parsers get them from the match automatically.
---
--- A `hl_group` replaces `highlight.base` and `highlight.active` for this
--- decoration. When omitted, the configured group is used.
---
---@class url-open.DecorationInput
---@field col_start integer 0-based inclusive byte column
---@field col_end   integer 0-based exclusive byte column
---@field url       string resolved URL
---@field hl_group? string highlight group for this decoration

--- A decoration after core has added its row. Parsers never supply `row`.
---
---@class url-open.Decoration : url-open.DecorationInput
---@field row integer 0-based buffer row

--- Parser metadata. The configuration key identifies the parser; decorations
--- do not carry a parser name.
---
--- The simplest custom handler is `pattern` plus `resolve`. Use `parse` when
--- one line can produce multiple URLs or needs custom range logic.
---
---@class url-open.Parser
---@field enabled?  boolean|fun(bufnr: integer): boolean|nil defaults to true
---@field priority? integer|fun(a: url-open.Parser, b: url-open.Parser, bufnr: integer): boolean
---@field config?   table<string, any>
---@field path?     string module loaded lazily on first use
---@field pattern?  url-open.Patterns|fun(parser: url-open.Parser, line: string, bufnr: integer, row: integer): url-open.Patterns|nil
---@field parse?    fun(parser: url-open.Parser, line: string, bufnr: integer, row: integer): url-open.DecorationInput[]
---@field resolve?  fun(parser: url-open.Parser, match: url-open.PatternMatch, bufnr: integer, row: integer): url-open.DecorationInput|nil

---@class url-open.Config.Excluded
---@field filetypes? string[]
---@field buftypes?  string[]
---@field buffer?    fun(bufnr: integer): boolean|nil

---@class url-open.Config.Highlight
---@field enabled boolean
---@field hl_group string

--- Highlight fields accepted in `setup()` / `override()`.
---@class url-open.HighlightOptions
---@field enabled? boolean
---@field hl_group? string

---@class url-open.Config
---@field open_only_on_url boolean
---@field highlight table<"base"|"active", url-open.Config.Highlight>
---@field excluded url-open.Config.Excluded
---@field parsers table<string, url-open.Parser|false>

--- Partial options accepted by `setup()` / `override()`.
---@class url-open.Options
---@field open_only_on_url? boolean
---@field highlight? table<"base"|"active", url-open.HighlightOptions>
---@field excluded? url-open.Config.Excluded
---@field parsers? table<string, url-open.Parser|false>
