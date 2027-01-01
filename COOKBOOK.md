# Cookbook: custom parsers and providers

This guide shows how to add your own link detection in `url-open`.

## Contents

- [Start here (copy/paste)](#start-here-copypaste)
- [When to use which](#when-to-use-which)
- [Spec vs source (simple)](#spec-vs-source-simple)
- [Config (easy rule)](#config-easy-rule)
- [Where fields go](#where-fields-go)
- [Common source fields (parsers & providers)](#common-source-fields-parsers--providers)
- [Link object (`url-open.Link`)](#link-object-url-openlink)
- [Pattern match object (`url-open.PatternMatch`)](#pattern-match-object-url-openpatternmatch)
- [Parser callbacks](#parser-callbacks)
- [Provider callbacks](#provider-callbacks)
- [Examples](#examples)
- [Common recipes](#common-recipes)
- [Overlapping links](#overlapping-links)

## Start here (copy/paste)

Copy one example into your `require("url-open").setup({ ... })`.

### 1) Simple parser (no module file needed)

If the matched text is already the URL you want to open, you only need `pattern`:

```lua
require("url-open").setup({
  parsers = {
    plain_url = {
      pattern = "https?://[%w%-%._~:/%?#%[%]@!$&'()*+,;%%=]+",
      -- no resolve needed: matched text becomes the target
    },
  },
})
```

If you need to convert matched text into a URL, add `resolve`:

```lua
require("url-open").setup({
  parsers = {
    jira = {
      enabled = { "%.md$", "%.txt$" }, -- optional: only in these files
      pattern = "%f[%w][A-Z]+%-%d+%f[%W]", -- matches PROJ-123
      resolve = function(_, match)
        return {
          col_start = match.col_start,
          col_end = match.col_end,
          target = "https://jira.example.com/browse/" .. match.value,
          kind = "url",
        }
      end,
    },
  },
})
```

`pattern` uses Lua patterns (not regex).

### 2) Simple provider (async/cached source)

```lua
local cache = {}

require("url-open").setup({
  providers = {
    my_provider = {
      enabled = true,

      provide = function(_, bufnr, first_row, last_row)
        local c = cache[bufnr]
        if not c then
          cache[bufnr] = { links = {} }
          -- fetch async, then update cache and refresh:
          -- cache[bufnr].links = ...
          -- require("url-open").invalidate(bufnr)
          return nil
        end

        -- return cached links for requested rows
        local out = {}
        for _, link in ipairs(c.links) do
          if link.row >= first_row and link.row < last_row then
            out[#out + 1] = link
          end
        end
        return out
      end,
    },
  },
})
```

If you only need one of these, ignore the other.

## When to use which

| Use a... | When the link comes from... | How it works |
| --- | --- | --- |
| **Parser** | Text in the buffer (line content / filename) | Runs on buffer lines and returns `Link`s |
| **Provider** | An external/async source (LSP, index, API, cache) | Returns cached `Link`s for a row range; refreshes async |

You can use both together. Results are merged and overlap-resolved.

## Spec vs source (simple)

Think of it like this:

- **Spec** = what you write in `setup()` (your config).
- **Lazy module** = a Lua file with the real parser/provider code (`path = "..."`).
- **Source** = the final object url-open runs (module + your spec settings).

You usually start with only a **spec**. Add a module file when the code gets bigger.

## Config (easy rule)

`config` is just a normal Lua table for **your own options** (not url-open options like `enabled`).

Example: a Jira parser needs a base URL.

### Option A: put config in `setup()` (simple)

```lua
require("url-open").setup({
  parsers = {
    jira = {
      enabled = true,
      pattern = "%f[%w][A-Z]+%-%d+%f[%W]",
      config = { base = "https://jira.example.com/browse/" },
      resolve = function(parser, match)
        return {
          col_start = match.col_start,
          col_end = match.col_end,
          target = parser.config.base .. match.value,
          kind = "url",
        }
      end,
    },
  },
})
```

### Option B: put default config in a lazy module, override in `setup()`

Use this when you want reusable defaults.

```lua
-- lua/my/jira.lua
local M = {}

M.config = { base = "https://jira.example.com/browse/" } -- default

M.pattern = "%f[%w][A-Z]+%-%d+%f[%W]"

function M.resolve(parser, match)
  -- config is auto-merged (spec overrides module default), so this works:
  local base = M.config.base -- or parser.config.base

  return {
    col_start = match.col_start,
    col_end = match.col_end,
    target = base .. match.value,
    kind = "url",
  }
end

return M
```

```lua
-- setup()
require("url-open").setup({
  parsers = {
    jira = {
      path = "my.jira",
      enabled = true,
      config = { base = "https://jira.myco.com/browse/" }, -- override
    },
  },
})
```

What happens:
- module has default `config`
- your spec `config` overrides it when the module is loaded
- use it in code as `parser.config` / `provider.config` (or `M.config` inside the module)

## Where fields go

Specs are plain tables, so technically any field can go in either place.
Use this split to keep startup lazy and config easy to read:

### Put in setup spec (`setup({ parsers/providers = ... })`)

| Field | Why |
| --- | --- |
| `enabled` | url-open checks this before loading the module |
| `path` | which module file to load |
| `config` | your options (or overrides for module defaults) |
| `cond` (parsers) | optional cheap gate checked before loading/running a lazy parser |

### Put in lazy module (`path = "..."`) *(recommended for code)*

| Field | What it is |
| --- | --- |
| `config` | default options for this parser/provider |
| `priority` | priority / priority function |
| `hl_group` | default highlight group |
| `verify_on_conflict` | conflict check |
| `pattern` | parser pattern(s) / pattern function |
| `resolve` | parser match -> link |
| `parse` | parser line -> links |
| `attach` | provider start hook |
| `detach` | provider stop hook |
| `provide` | provider cached links for range |

**Simple rule:** put *when/where to load* in spec (`enabled`, `path`), put *how it works* in module. `config` can be in either place (spec overrides module defaults).

## Common source fields (parsers & providers)

These fields apply to both `parsers.<name>` and `providers.<name>`.

| Field | Type | Default | Meaning |
| --- | --- | --- | --- |
| `name` | `string` | config key | Source name |
| `path` | `string` | none | Lua module to `require()` lazily for implementation callbacks |
| `enabled` | `boolean \| string \| string[] \| fun(bufnr, bufname): boolean\|nil` | disabled when missing | Enables/disables the source for a buffer |
| `priority` | `number \| fun(source, bufnr, link): number\|nil` | `math.huge` | Lower wins when links overlap |
| `hl_group` | `string` | `UrlOpenLink` (or active group when active) | Default highlight group for links from this source |
| `verify_on_conflict` | `fun(source, bufnr, link): boolean\|nil` | none | Called only during overlap conflicts; return `true` to accept, `false`/`nil` to try next candidate |
| `config` | `table` | none | Your custom options. Put defaults in lazy module and/or overrides in spec (spec wins on lazy load). Use as `parser.config` / `provider.config`. |

### `enabled` values

| Value | Behavior |
| --- | --- |
| `true` | Enabled |
| `false` / `nil` | Disabled |
| `"%.nix$"` | Enabled when Lua pattern matches the full buffer name |
| `{ "%.nix$", "flake%.lock$" }` | Enabled when any pattern matches |
| `function(bufnr, bufname) return true end` | Enabled when function returns `true` |

## Link object (`url-open.Link`)

This is the object your parser/provider returns.

**Important:**
- `row` is 0-based (first line = `0`).
- `col_start` / `col_end` are 0-based byte positions in the line.
- `col_end` is exclusive (it points *after* the last character).

```lua
-- line text: "see PROJ-123 here"
--              ^       ^
--              col_start=4
--                      col_end=12  (points after "3")
```

A parser/provider returns links with this shape:

| Field | Type | Required | Meaning |
| --- | --- | --- | --- |
| `col_start` | `integer` | ✅ | 0-based byte column, inclusive |
| `col_end` | `integer` | ✅ | 0-based byte column, exclusive |
| `target` | `string` | ✅ | Target to open (must not be empty) |
| `kind` | `"url" \| "path"` | no | Hint for opener; auto-detected when omitted |
| `hl_group` | `string` | no | Highlight group for this link (overrides source `hl_group`) |
| `row` | `integer` | no | 0-based row override; defaults to parsed/provided row |
| `priority` | `integer/number` | no | Link priority override (lower wins) |

Example:

```lua
{
  col_start = 0,
  col_end = 8,
  target = "https://example.com",
  kind = "url",
  hl_group = "MyLink",
  row = 0,
  priority = 10,
}
```

`url-open.RowResolvedLink` is the same as `Link` but `row` is present/resolved.

## Pattern match object (`url-open.PatternMatch`)

`resolve()` receives:

| Field | Type | Meaning |
| --- | --- | --- |
| `col_start` | `integer` | Match start byte (inclusive) |
| `col_end` | `integer` | Match end byte (exclusive) |
| `value` | `string` | Full matched text |
| `pattern` | `string` | Lua pattern that matched |
| `captures` | `{ n: integer, [integer]: string\|integer\|nil }` | Captures in pattern order |

Capture notes:
- `captures.n` is always the capture count.
- Normal captures are strings.
- Empty captures `()` are positions (numbers).
- Unmatched optional captures are `nil`.

Example:

```lua
{
  col_start = 0,
  col_end = 8,
  value = "PROJ-123",
  pattern = "%f[%w]([A-Z]+)%-(%d+)%f[%W]",
  captures = { n = 2, [1] = "PROJ", [2] = "123" },
}
```

## Parser callbacks

A parser can use `pattern + resolve`, `parse`, or both.

| Callback | Signature | Return | Use when |
| --- | --- | --- | --- |
| `pattern` | `string \| string[] \| fun(parser, line, bufnr, row): string\|string[]\|nil, boolean?` | pattern(s), optional `is_final` | You can find matches with Lua patterns |
| `resolve` | `fun(parser, match, line, bufnr, row): Link\|nil` | one `Link` or `nil` | Convert a pattern match to a target |
| `parse` | `fun(parser, line, bufnr, row): Link[]\|nil` | list of links | You need full custom line parsing |

### `cond` (optional, parser spec only)

`cond` is a cheap gate to avoid loading/running a parser when the buffer clearly doesn't contain it.

- Put it in the parser spec (`setup()`), not in the lazy module.
- It is checked per line until it passes once. After that, the parser is loaded and `cond` is not checked again.
- Supported forms:
  - `"keyword"`: plain string match via `string.find` (default)
  - `{ "a", "b", lowered = true }`: keyword list (any match passes). `plain` defaults to `true`; set `lowered = true` to lowercase the line first (make keywords lowercase).
  - `function(parser, line, bufnr, row): boolean`: return `true` to run.

Example:

```lua
parsers = {
  jira = {
    path = "my.jira",
    enabled = true,
    cond = { "PROJ-" }, -- cheap gate before loading module
  },
}
```

### `pattern` behavior

- url-open checks each line with your Lua pattern.
- String/list: patterns are searched in order.
- Function: return `patterns` and optional `is_final`.
  - `is_final == true` means the returned pattern is final for the current scan: url-open reuses it for remaining lines and stops calling the pattern function.
- Tip: start simple. If the full match is the URL, you don't need `resolve`.
- Lua pattern docs: `:help lua-patterns` (not regex).

### `resolve` behavior

- Return `nil` to skip a match.
- If `resolve` is omitted, url-open uses:
  ```lua
  { col_start = match.col_start, col_end = match.col_end, target = match.value }
  ```
- This is enough when the matched text is already the final URL/target.

### `parse` behavior

- Return every link found in `line`.
- Use this for multiple links per line or context-aware parsing.

## Provider callbacks

| Callback | Signature | Return | Use when |
| --- | --- | --- | --- |
| `attach` | `fun(provider)` | none | Start watching/updating external source |
| `detach` | `fun(provider)` | none | Stop watching/cleanup |
| `provide` | `fun(provider, bufnr, first_row, last_row): Link[]\|nil` | cached links for range | Return links for `[first_row, last_row)` |

### Provider rules

- `provide()` should be fast and cache-based (no blocking network/LSP wait).
- `first_row` is inclusive, `last_row` is exclusive (0-based row numbers).
- Return only links in that row range.
- When data is stale/missing, start async refresh and then call:

```lua
require("url-open").invalidate(bufnr, first_row, last_row)
```

- `attach()` runs when provider becomes enabled; `detach()` runs when it becomes disabled.
- `bufnr` is the buffer number (same value you get in Neovim autocmd callbacks as `args.buf`).

## Examples

### Parser: pattern + resolve (Jira)

```lua
require("url-open").setup({
  parsers = {
    jira = {
      priority = 50,
      pattern = "%f[%w][A-Z]+%-%d+%f[%W]",
      resolve = function(_, match)
        return {
          col_start = match.col_start,
          col_end = match.col_end,
          target = "https://jira.example.com/browse/" .. match.value,
          kind = "url",
        }
      end,
    },
  },
})
```

### Parser: full parse

```lua
require("url-open").setup({
  parsers = {
    myparser = {
      parse = function(_, line, bufnr, row)
        local links = {}
        -- collect links from line
        return links
      end,
    },
  },
})
```

### Parser: lazy module (recommended for bigger parsers)

1. Create a module file:

```lua
-- lua/parsers/jira.lua
return {
  pattern = "%f[%w][A-Z]+%-%d+%f[%W]",
  resolve = function(_, match)
    return {
      col_start = match.col_start,
      col_end = match.col_end,
      target = "https://jira.example.com/browse/" .. match.value,
      kind = "url",
    }
  end,
}
```

2. Point `path` to that module (Lua module name, not file path):

```lua
require("url-open").setup({
  parsers = {
    jira = {
      path = "parsers.jira",
      enabled = { "%.md$", "%.txt$" }, -- config-side field
      priority = 50,                    -- config-side field
    },
  },
})
```

`url-open` will `require("parsers.jira")` when needed.

### Provider: cached/async source

```lua
local cache = {} -- bufnr -> { links = ..., tick = ... }

require("url-open").setup({
  providers = {
    my_provider = {
      enabled = true,
      priority = 20,

      attach = function(_)
        -- start watchers/timers if needed
      end,

      detach = function(_)
        -- cleanup watchers/timers if needed
        cache = {}
      end,

      provide = function(_, bufnr, first_row, last_row)
        local tick = vim.api.nvim_buf_get_changedtick(bufnr)
        local c = cache[bufnr]

        -- stale/missing: refresh async, then invalidate
        if not c or c.tick ~= tick then
          cache[bufnr] = c or { links = {}, tick = -1 }
          vim.schedule(function()
            cache[bufnr] = {
              tick = tick,
              links = {
                { row = 0, col_start = 0, col_end = 4, target = "https://example.com", kind = "url" },
              },
            }
            require("url-open").invalidate(bufnr)
          end)
          return nil
        end

        -- fresh: return cached links for requested range
        local out = {}
        for _, link in ipairs(c.links) do
          if link.row >= first_row and link.row < last_row then
            out[#out + 1] = link
          end
        end
        return out
      end,
    },
  },
})
```

## Common recipes

### Disable a built-in parser/provider

```lua
require("url-open").setup({
  parsers = { github = false },
  providers = { lsp = false },
})
```

### Enable LSP document links

```lua
require("url-open").setup({
  providers = { lsp = { enabled = true } },
})
```

### Use source defaults

```lua
require("url-open").setup({
  parsers = {
    myparser = {
      priority = 50,
      hl_group = "MyLink",
      pattern = "https?://[^%s]+",
    },
  },
})
```

## Overlapping links

Parsers and providers use the same overlap rules.

1. Lower `priority` wins (link priority overrides source priority).
2. Longer range wins on tie.
3. Earlier discovery order wins on tie.

`verify_on_conflict(source, bufnr, link)` is called only for conflicts:
- return `true` to accept the candidate
- return `false`/`nil` to reject and let the next candidate try

```lua
verify_on_conflict = function(_, bufnr, link)
  return vim.fn.filereadable(link.target) == 1
end
```
