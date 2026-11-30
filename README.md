# url-open

Open URLs from Neovim without netrw. Put the cursor on a highlighted link and
press your own keymap. `url-open` passes the link to `vim.ui.open`, so your
system browser handles it.

<p align="center">
  <img src="https://img.shields.io/badge/neovim-0.10+-green" alt="Neovim">
</p>

No commands or mappings are added by default. You decide how to trigger it.

## Features

- 🔗 **Highlights links as you type** — see what the cursor would open
- 🌐 **Understands normal URLs** — `https://`, `ftp://`, `file://`, `ssh://`,
  `git://`, `<...>` autolinks, and Markdown links
- 📦 **Opens package references** — GitHub, npm, Homebrew, Cargo, RubyGems,
  Docker, PyPI, Go, Composer, and NuGet
- 🎯 **Cursor control** — open only when the cursor is on a link, or let it pick
  the next one on the line
- ⌨️ **Your keymap** — no default mapping to fight with
- 🧩 **Custom parsers** — teach it your own ticket, issue, or docs links
- ⚡ **Lightweight** — parser code loads only when needed

## Requirements

- Neovim 0.10+

## Installation

### lazy.nvim

```lua
{
  "sontungexpt/url-open",
  event = "VeryLazy",
  opts = {}, -- applies the defaults and starts highlighting
}
```

### vim.pack (Neovim 0.12+)

```lua
vim.pack.add({
  { src = "https://github.com/sontungexpt/url-open" },
})

require("url-open").setup({})
```

## Add a keymap

`url-open` does not create one for you. A familiar choice is `gx`:

```lua
vim.keymap.set("n", "gx", function()
  require("url-open").open_url_under_cursor()
end, { desc = "Open URL under cursor" })
```

Pick any key you like. Highlighting starts after `setup()` and updates
automatically.

## What it opens

| Text in your buffer | Opens |
| --- | --- |
| `https://example.com/docs` | `https://example.com/docs` |
| `<https://example.com>` | `https://example.com` |
| `[docs](https://example.com)` | `https://example.com` |
| `Plug 'nvim-lua/plenary.nvim'` | `https://github.com/nvim-lua/plenary.nvim` |
| `"lodash"` in `package.json` dependencies | `https://www.npmjs.com/package/lodash` |
| `brew "jq"` in a Brewfile | `https://formulae.brew.sh/formula/jq` |
| `serde = "1"` under `[dependencies]` in `Cargo.toml` | `https://crates.io/crates/serde` |
| `gem "rails"` in a Gemfile | `https://rubygems.org/gems/rails` |
| `FROM ruby:3.2` in a Dockerfile | `https://hub.docker.com/_/ruby/` |
| `requests==2.31.0` in `requirements.txt` | `https://pypi.org/project/requests/` |
| `github.com/foo/bar v1.2.3` in `go.mod` | `https://pkg.go.dev/github.com/foo/bar` |
| `"laravel/framework"` in `composer.json` require | `https://packagist.org/packages/laravel/framework` |
| `<PackageReference Include="Newtonsoft.Json" .../>` | `https://www.nuget.org/packages/Newtonsoft.Json/` |

The generic URL parser handles explicit schemes, `<...>` autolinks, and Markdown
links. Bare text such as `www.example.com` is not treated as a URL.

Package references are file-aware:

- GitHub `owner/repo` references: Neovim config folder
  (`XDG_CONFIG_HOME/nvim`, or `%LOCALAPPDATA%\nvim` on Windows) and Zsh config
  folder (`ZDOTDIR`)
- npm: `package.json`
- Homebrew: `Brewfile`
- Cargo: `Cargo.toml`
- RubyGems: `Gemfile`, `gems.rb`
- Docker: `Dockerfile`, `Containerfile`
- PyPI: `requirements*.txt`, `pyproject.toml`, `Pipfile`
- Go: `go.mod`
- Composer: `composer.json`
- NuGet: `*.csproj`, `*.fsproj`, `*.vbproj`, `packages.config`

## Cursor behavior

By default, the cursor picks the link under it, the next link to the right, or
the last link on the row. This gives `url-open` a familiar `gx` feeling. The
active highlight always shows what will be opened.

If you want a stricter rule, set `exact_cursor_match = true`. Then a link opens
only when the cursor is directly on it:

```lua
require("url-open").setup({
  exact_cursor_match = true,
})
```

## Customize highlights

Two built-in groups are used:

- `UrlOpenLink` — every detected link
- `UrlOpenActive` — the link the cursor would open

They use `default = true`, so your colorscheme or `vim.api.nvim_set_hl` wins:

```lua
vim.api.nvim_set_hl(0, "UrlOpenLink", { fg = "#7aa2f7", underline = true })
vim.api.nvim_set_hl(0, "UrlOpenActive", { fg = "#ff9e64", bold = true, underline = true })
```

You can also point the plugin at your own groups:

```lua
require("url-open").setup({
  highlight = {
    link = { hl_group = "MyUrl" },
    active = { hl_group = "MyUrlActive" },
  },
})
```

Set `enabled = false` on `link` or `active` to stop drawing that highlight.
Detection and opening still work.

## Turn parsers on or off

Use the parser name as the key. Set it to `false` to disable it:

```lua
require("url-open").setup({
  parsers = {
    github = false,
    docker = false,
  },
})
```

Some parsers accept their own options. For example, you can hide specific npm
package names:

```lua
require("url-open").setup({
  parsers = {
    npm = {
      config = {
        excluded_names = { "internal-tool", "legacy-package" },
      },
    },
  },
})
```

Provide the full list you want; parser option lists are not merged.

## Skip certain buffers

By default, highlighting and opening are skipped in file explorers, prompts,
terminals, and notification buffers. Customize it if needed:

```lua
require("url-open").setup({
  excluded = {
    filetypes = { "NvimTree", "neo-tree", "oil", "TelescopePrompt", "notify" },
    buftypes = { "terminal", "prompt" },
    buffer = function(bufnr)
      return false -- return true to skip this buffer
    end,
  },
})
```

## Add your own URL format

A small `pattern` plus `resolve` is usually enough. For example, make
`PROJ-123` open a Jira ticket:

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
          url = "https://jira.example.com/browse/" .. match.value,
        }
      end,
    },
  },
})
```

`col_start` and `col_end` are 0-based byte columns of the text to highlight.
`url` is the link passed to `vim.ui.open`. Return `nil` from `resolve` to ignore
a match.

If one line can produce several links, use `parse` instead of `pattern`.

## Lua API

| Function | What it does |
| --- | --- |
| `setup(opts)` | Apply options and start highlighting |
| `open_url_under_cursor()` | Open the link chosen by the cursor |
| `enable_highlighting()` | Start highlighting again |
| `disable_highlighting()` | Stop highlighting and clear the marks |

There are no user commands. Define your own command or mapping if you want one.

## If something does not work

- Make sure the cursor is actually on a highlighted link when
  `exact_cursor_match = true`. Otherwise the active highlight shows the link
  that will open.
- Check that the buffer is not in `excluded.filetypes`, `excluded.buftypes`, or
  your `excluded.buffer` function.
- Call `require("url-open").enable_highlighting()` after disabling it.
- `url-open` uses `vim.ui.open` only; it has no fallback opener.

## License

MIT
