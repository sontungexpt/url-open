# url-open

Open URLs from Neovim without netrw. `url-open` detects URL candidates in the
visible part of a buffer, highlights them with extmarks, and opens the URL
chosen by the cursor with your system browser.

<p align="center">
  <img src="https://img.shields.io/badge/neovim-0.10+-green" alt="Neovim">
</p>

## What it does

- Highlights explicit schemes (`https://`, `ftp://`, `file://`, `ssh://`, ...),
  `user@host.tld:` URLs, `<...>` autolinks, and Markdown links with one `urls`
  parser
- Opens `owner/repo` references such as `Plug 'nvim-lua/plenary.nvim'`
- Opens npm, Homebrew, Cargo, RubyGems, and Docker package references
- Lets users add their own parsers through the same Lua API
- Renders only the visible viewport and refreshes only dirty row ranges

## Installation

```lua
{
  "sontungexpt/url-open",
  event = "VeryLazy",
  config = function()
    require("url-open").setup({})
  end,
}
```

## Architecture

The plugin is organized like `witch-colors`:

- `config.lua` holds defaults, read-only `current`, deep `override`, buffer
  exclusion rules, and all source metadata (`path`, `enabled`, `priority`,
  `config`).
- `core.lua` lazily loads sources, sorts them by priority, tracks dirty row
  intervals, clips them to the visible viewport, manages buffer/window
  attachments, and opens URLs.
- Buffer text changes are tracked with `api.nvim_buf_attach` (`on_lines`,
  `on_reload`, `on_detach`). Viewport changes are handled by window autocmds.
- `renderer.lua` owns the namespaces and extmark highlight groups. Main URL
  marks and the cursor mark use separate namespaces. Highlight attributes use
  witch-colors-style bit masks and escaped, stable group names; colors are
  resolved through `nvim_get_color_by_name()` and cached.
- `parsers/*.lua` contains one lazy URL source per file. Shared parser helpers
  live in `parsers/shared/util.lua` and are loaded with the first source.
- `require("url-open")` itself loads no other plugin modules; `config.lua`,
  `core.lua`, and `renderer.lua` are required only when used.

## Configuration

URLs are opened with `vim.ui.open` only.

Defaults:

```lua
require("url-open").setup({
  -- When true, a URL opens only if the cursor is inside it.
  -- When false, the URL under the cursor or the next URL to its right opens.
  open_only_on_url = false,

  highlight = {
    base = {
      enabled = true,
      hl_group = "UrlOpen",
    },
    active = {
      enabled = true,
      hl_group = "UrlOpenActive",
    },
  },

  excluded = {
    filetypes = { "NvimTree", "neo-tree", "oil", "TelescopePrompt", "notify" },
    buftypes = { "terminal", "prompt" },
    buffer = nil, -- function(bufnr) -> boolean
  },

  parsers = {
    urls = {
      path = "url-open.parsers.urls",
      enabled = true,
      priority = 1,
    },
  },
})
```

Highlighting uses named highlight groups. The plugin defines `UrlOpen` and
`UrlOpenActive` with `default = true`, so colorschemes and user `highlight`
commands override them. Set `hl_group` to your own group name to customize the
base or active URL style:

```lua
vim.api.nvim_set_hl(0, "MyUrl", { fg = "#ff9500", underline = true })
vim.api.nvim_set_hl(0, "MyUrlActive", { fg = "#0ff0f0", underline = true })

require("url-open").setup({
  highlight = {
    base = { hl_group = "MyUrl" },
    active = { hl_group = "MyUrlActive" },
  },
})
```

Omit `hl_group` to inherit the configured group. Use `enabled = false` on
`base` or `active` to disable that style while leaving detection active.

### Sources

Each entry under `parsers` accepts:

- `enabled`: `boolean` or `fun(bufnr): boolean|nil`, defaults to `true`
- `priority`: lower numbers are processed first, or `fun(a, b, bufnr): boolean`
  to place parser `a` before parser `b`
- `path`: module loaded lazily on first use
- `config`: source-specific options
- `pattern`: Lua pattern(s), or `fun(parser, line, bufnr, row): patterns`
- `resolve`: turns one match into a link table
- `parse`: turns one line into an array of link tables; return `{}` for none
- `false`: disables a built-in source

The easiest custom handler is `pattern`, with or without `resolve`. Without
`resolve`, the whole match becomes the URL and its match range becomes
`col_start` / `col_end`. With `resolve`, the handler receives the whole match as
`match.value` with `match.col_start` / `match.col_end`. Core does not store
captures. If a parser needs a smaller part, extract it inside `resolve` with
`string.match` or `string.sub`. `resolve` must return `col_start`, `col_end`,
and `url`, or `nil` to reject the match.

Built-in sources, in priority order:

| Source | File | Purpose |
| --- | --- | --- |
| `urls` | `parsers/urls.lua` | deep Vim regex for explicit schemes, `user@host.tld:` URLs, `<...>` autolinks, and Markdown links |
| `github` | `parsers/github.lua` | `"owner/repo"` references |
| `npm` | `parsers/npm.lua` | package names in `package.json` |
| `brew` | `parsers/brew.lua` | formulae and casks in Brewfiles |
| `cargo` | `parsers/cargo.lua` | dependency names in `Cargo.toml` |
| `rubygems` | `parsers/rubygems.lua` | gems in `Gemfile` / `gems.rb` |
| `docker` | `parsers/docker.lua` | images in `Dockerfile` / `Containerfile` |

The `urls` source uses the deep Vim regex plus `<...>` autolinks and Markdown
links. Bare
`www.example.com` and `example.com/path` text is not treated as a URL.

### Custom parser handler

```lua
require("url-open").setup({
  parsers = {
    jira = {
      priority = 50,
      pattern = "%f[%w](%u+%-%d+)%f[%W]",
      resolve = function(_, match)
        return {
          col_start = match.col_start,
          col_end = match.col_end,
          url = "https://jira.example.com/browse/" .. match.value,
        }
      end,
    },
  },
})
```

A link table must include `col_start`, `col_end`, and `url`. Core fills `row`
with the parsed row when the parser omits it; a parser may return `row` to place
the link on another row. Built-in parsers that wrap values in quotes or brackets
do their own extraction inside `resolve`.

A parser `hl_group` replaces `highlight.base` and `highlight.active` for that
link, including when the cursor is on it. The configured group is used
only when the parser returns no `hl_group`.

```lua
vim.api.nvim_set_hl(0, "JiraUrl", { fg = "#ff9500", underline = true })

resolve = function(_, match)
  return {
    col_start = match.col_start,
    col_end = match.col_end,
    url = "https://jira.example.com/browse/" .. match.value,
    hl_group = "JiraUrl",
  }
end
```

There is no generic extra-pattern source. To support a new format, define a
custom parser with `pattern` + `resolve`, or `parse` when one line can produce
multiple URLs.

## Usage

No user commands or mappings are registered by default. Highlighting starts
after `setup()` and refreshing happens automatically. Opening is available
through the Lua API:

```lua
local url_open = require("url-open")

url_open.setup({})
url_open.open_url_under_cursor()
url_open.disable_highlighting()
url_open.enable_highlighting()
```

If you want a command or mapping, define it yourself:

```lua
vim.keymap.set("n", "gx", function()
  require("url-open").open_url_under_cursor()
end)
```

## Contributing

Pull requests are welcome. For major changes, please open an issue first.

## License

MIT
