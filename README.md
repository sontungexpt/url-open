# url-open

Open URLs, local paths, and package references from Neovim without netrw. Put the cursor on a link and press `gx` (or a mapping of your own). `url-open` highlights detected targets as you type, understands manifests from npm, PyPI, Cargo, RubyGems, Go, Composer, NuGet, Maven/Gradle, Docker, Nix, and GitHub, and asks before opening the target in your default application or in Neovim.

Easy to use, easy to configure, easy to extend.

<p align="center">
  <img src="https://img.shields.io/badge/neovim-0.11+-green" alt="Neovim">
</p>

## Contents

- [Preview](#preview)
- [Features](#features)
- [Requirements](#requirements)
- [Installation](#installation)
- [Quick start (beginner)](#quick-start-beginner)
- [Built-in parsers](#built-in-parsers)
- [Built-in providers](#built-in-providers)
- [Detection examples](#detection-examples)
- [Opening and safety](#opening-and-safety)
- [Cursor matching](#cursor-matching)
- [Highlights](#highlights)
- [Skipped buffers](#skipped-buffers)
- [Common config (copy/paste)](#common-config-copypaste)
- [Default config](#default-config)
- [Lua API](#lua-api)
- [Autocmds](#autocmds)
- [Troubleshooting](#troubleshooting)
- [Extend (cookbook)](#extend-cookbook)
- [Migration from v1](#migration-from-v1)
- [Contributing](#contributing)
- [License](#license)

## Preview

| Detect & highlight                      | Open under cursor                       |
| --------------------------------------- | --------------------------------------- |
| ![preview1](./docs/readme/preview1.png) | ![preview2](./docs/readme/preview2.png) |

https://github.com/user-attachments/assets/35026989-32fa-412c-a057-c421171cb370

## Features

- 🔗 **Highlights as you type** — see what the cursor would open before you press the key
- 🌐 **Deep URL detection** — schemes, `<...>` autolinks, Markdown links, and nested parentheses in any file
- 📦 **Package-aware** — GitHub, npm, Homebrew, Cargo, RubyGems, Docker, PyPI, Go, Composer, NuGet, Java, Kotlin, and Nix flake refs/packages
- 📁 **Local paths** — `~/file`, absolute, Windows drive/UNC, env-var, and relative paths
- 🎯 **Cursor control** — exact match or the familiar next-link-on-the-row behavior
- ⌨️ **Native mappings** — `gx` and `<C-LeftMouse>` by default; disable and bind your own if you prefer
- 🧩 **Custom parsers/providers** — add your own link sources in one table entry

## Requirements

- **Neovim >= 0.11**

## Installation

```lua
-- lazy.nvim
{
    "sontungexpt/url-open",
    event = "VeryLazy",
    opts = {},         -- passed to require("url-open").setup()
}
```

```lua
-- vim.pack (Neovim 0.12+)
-- Note: unlike lazy.nvim, vim.pack does not call setup() for you.
vim.pack.add({
    { src = "https://github.com/sontungexpt/url-open" },
})
require("url-open").setup({})
```

No configuration is required. With `opts = {}`, url-open uses defaults and creates `gx` / `<C-LeftMouse>` for you.

## Quick start (beginner)

1. Install the plugin (see above) and run setup:

```lua
require("url-open").setup({})
```

2. Open any file that contains a URL/path (for example a `README.md` or `package.json`).
3. Move your cursor onto the link.
4. Press `gx` to open it.

What you should see:
- Detected links are highlighted.
- The link under your cursor is the one that will open.
- A small confirmation may appear before opening (this is normal; it is a safety check).

Useful defaults:
- `gx` = open link under cursor
- `<C-LeftMouse>` = click to open a link
- `confirm.enabled = true` = ask/check before opening (recommended)

Need custom links? See [COOKBOOK.md](./COOKBOOK.md).
Want your own keymap? See [Native keymap](#native-keymap).

## Built-in parsers

These work out of the box (no config needed).

| Parser           | Where it works                                                                     | Opens                                                                                |
| ---------------- | ---------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| `urls`           | any file                                                                           | explicit schemes, autolinks, Markdown links                                          |
| `path`           | any file                                                                           | local filesystem paths (home, absolute, Windows, UNC, env-var, relative)             |
| `github`         | Neovim / Zsh config folders, `.zshrc`                                              | `https://github.com/owner/repo`                                                      |
| `npm`            | `package.json`                                                                     | npm package pages                                                                    |
| `brew`           | `Brewfile`                                                                         | Homebrew formula pages                                                               |
| `cargo`          | `Cargo.toml`                                                                       | crates.io crate pages                                                                |
| `rubygems`       | `Gemfile`, `gems.rb`                                                               | RubyGems gem pages                                                                   |
| `docker`         | `Dockerfile`, `Containerfile`                                                      | Docker Hub images                                                                    |
| `pypi`           | `requirements*.txt`, `pyproject.toml`, `Pipfile`                                   | PyPI projects                                                                        |
| `go`             | `go.mod`                                                                           | pkg.go.dev modules                                                                   |
| `composer`       | `composer.json`                                                                    | Packagist packages                                                                   |
| `nuget`          | `*.csproj`, `*.fsproj`, `*.vbproj`, `packages.config`                              | NuGet packages                                                                       |
| `maven`          | `pom.xml`                                                                          | Maven Central artifacts                                                              |
| `gradle`         | `*.gradle`, `*.gradle.kts`                                                         | Maven Central / Google Maven / JitPack artifacts                                     |
| `gradle_alias`   | `*.gradle`, `*.gradle.kts`                                                         | Resolves `libs.*` aliases via nearest `libs.versions.toml`                           |
| `gradle_catalog` | `libs.versions.toml`, `lib.versions.toml`, `libs.version.toml`, `lib.version.toml` | Maven Central / Google Maven / JitPack artifacts and Gradle plugin markers           |
| `nix`            | `*.nix`, `flake.lock`                                                              | GitHub/GitLab/SourceHut flake refs, `nixpkgs#package`, and `flake.lock` GitHub nodes |

> The `github` parser only runs inside the Neovim config folder
> (`XDG_CONFIG_HOME/nvim`, or `%LOCALAPPDATA%\nvim` on Windows), the Zsh config
> folder (`ZDOTDIR`), or any file named `.zshrc`. Other parsers only run on the
> files listed above.

For manual parser fixtures and expected valid/invalid matches, see
[`docs/test/README.md`](./docs/test/README.md).

## Built-in providers

Providers add links from external sources.

| Provider | Default | Source | Notes |
| -------- | ------- | ------ | ----- |
| `lsp`    | disabled | `url-open.providers.lsp` | Uses `textDocument/documentLink` from attached LSP clients that support it. Only links with a `target` are used. |

Enable it:

```lua
require("url-open").setup({
  providers = {
    lsp = { enabled = true },
  },
})
```
## Detection examples

### Any file (`urls` parser)

| Text                            | Opens                      |
| ------------------------------- | -------------------------- |
| `https://example.com/docs`      | `https://example.com/docs` |
| `<https://example.com>`         | `https://example.com`      |
| `[docs](https://example.com)`   | `https://example.com`      |
| `ftp://host/file`, `ssh://host` | the URL as written         |
| `file:///tmp/a`                 | the local path `/tmp/a`    |
| `www.example.com`               | `https://www.example.com`  |

Explicit URL schemes and `www.` links are detected. Bare host names such as
`example.com` are not treated as URLs.

### Local paths (`path` parser)

Local paths are detected in any file. By default, before opening a path,
`url-open` asks for confirmation and opens it in your default application or in
Neovim. The
plugin also finds paths in HTML/XML resource attributes (`src`, `href`,
`poster`, `data`, `action`, `formaction`, `cite`, `background`, `longdesc`,
`manifest`, `xlink:href`) and in quoted strings that contain spaces.

| Text                                                | Opens                                                      |
| --------------------------------------------------- | ---------------------------------------------------------- |
| `~/path/to/file`, `~\\path\\to\\file`               | the path with `~` expanded to the home directory           |
| `~root/notes.txt`                                   | the named user's home directory                            |
| `/tmp/file`, `./file`, `../file`                    | the matching file or folder                                |
| `dir/sub/file.txt`, `src/init.lua`                  | the relative path, resolved against the buffer's directory |
| `C:\\Users\\me\\file`, `C:/Users/me/file`           | the Windows path (Windows only)                            |
| `\\\\server\\share\\file`                           | the UNC path (Windows only)                                |
| `$HOME/file`, `${HOME}/file`, `%USERPROFILE%\\file` | the path with the environment variable expanded            |
| `<a href="docs/file.md">link</a>`                   | `docs/file.md` extracted from the HTML attribute           |
| `"~/My Documents/report.pdf"`                       | the quoted path with spaces resolved                       |

Quoted paths may contain spaces: `"~/My Documents/report.pdf"` and
`` `~/My Documents/report.pdf` `` both work.

False positives are guarded: URI schemes, `user@host:` references, MIME types
(`image/png`), host-like names (`www.example.com`, `example.com`), ISO dates,
and glob/regex characters are not treated as paths. Extensionless absolute
paths are only accepted if their root is in the allowlist (`/tmp`, `/etc`,
`/usr`, …) or the target exists on disk. Quoted relative paths need a file-like
tail or a trailing directory separator unless the target exists.

A bare relative path such as `foo/bar` is intentionally skipped to avoid
matching package references and URL fragments; use a file extension or another
separator to make it explicit.

## Opening and safety

**Recommended (default):** keep `confirm.enabled = true`.

### What happens when opening

#### `confirm.enabled = true` (default, recommended)

Before opening, url-open checks the target and shows a small confirmation when needed.

- Safe links/files can be opened normally.
- Text files can open in Neovim (useful when you don't want your OS to open them in another app).
- Risky files can be opened in Neovim instead of being sent to your OS app.
- Suspicious links/targets can be blocked from opening.

Keys in the prompt: `y` = Yes, `n` = No, `Enter` = default choice (`No` by default; set `default_yes = true` to make it `Yes`). For risky file targets, `O` opens with the default app.

`confirm.mode` controls when the prompt appears:

- `"ask"` (default): ask before opening.
- `"trust_safe"`: don't ask for safe targets; ask for risky/blocked targets.

```lua
require("url-open").setup({
    confirm = { mode = "trust_safe" },
})
```

- `"safe_only"`: never ask. Open safe targets automatically; risky files open in Neovim; unsafe links/targets are not opened.

```lua
require("url-open").setup({
    confirm = { mode = "safe_only" },
})
```

> **Note:** Safety detection is best-effort and may miss or misclassify a target
> (for example unknown formats, disguised extensions, or active content outside
> scanned bounds). For untrusted links/files, keep `mode = "ask"`.

#### `confirm.enabled = false`

url-open skips the confirmation and safety check, and sends the target directly to your OS/default app.

```lua
require("url-open").setup({
    confirm = { enabled = false },
})
```

Use this only if you trust the targets. Unlike `safe_only`, this mode does not
redirect risky files to Neovim.

To use a custom opener command, set `cmd`. It can be:

- an argv list (table) — the target is appended automatically
- a function `(target) -> argv, raw_cmd?` — returns argv; if `raw_cmd == true` it is used as-is, otherwise target is appended

If `cmd` is `nil` (default), the OS handler is used.

```lua
require("url-open").setup({
    cmd = { "xdg-open" }, -- becomes: { "xdg-open", target }
    -- cmd = { "firefox", "--new-tab" }
    -- cmd = function(target)
    --     return { "firefox", "--new-tab", target }, true -- raw_cmd: use as-is
    -- end
})
```

For risky files (executable/active content), `url-open` shows a warning:

- `y` — open in Neovim (safer; binary files are read-only)
- `O` — open with the default application (may run code/actions)

Text files open in Neovim after confirmation. Binary files (for example PNG
images) open with the default application after confirmation. `confirm.split`
controls where Neovim opens files: `"left"`, `"right"`, `"above"`, or `"below"`.
Missing or invalid targets are reported as errors.

## Cursor matching

Enabled by default, the cursor picks the link under it, then the next link to
the right, then the last link on the row. This is close to the usual `gx`
behavior.

For a stricter rule, open a link only when the cursor is directly on it:

```lua
require("url-open").setup({
    exact_cursor_match = true,
})
```

### Native keymap

`url-open` creates native mappings by default (`native_mapping = true`):

- `gx` opens the URL or path chosen at the cursor.
- `<C-LeftMouse>` clicks then opens only when the click is on a link (exact match, no missing-link warning).

If you prefer your own mapping, disable it:

```lua
require("url-open").setup({
    native_mapping = false,
})

vim.keymap.set("n", "gx", function()
    require("url-open").open_url_under_cursor()
end, { desc = "Open URL under cursor" })

vim.keymap.set("n", "<C-LeftMouse>", "<LeftMouse><Cmd>lua require('url-open').open_url_under_cursor({ exact_cursor_match = true, notify_missing = false })<CR>", {
    silent = true,
    desc = "Open link (Ctrl+click)",
})
```

The active highlight always shows the link that will open.

## Highlights

### Inline links

Two highlight groups are used for detected links:

| Group               | Meaning                        | Default style                                                  |
| ------------------- | ------------------------------ | -------------------------------------------------------------- |
| `UrlOpenLink`       | every detected link            | underline, colorscheme foreground                              |
| `UrlOpenLinkActive` | the link the cursor would open | soft blue-gray (`#9DB6C8`, cterm 110) with `#7893A8` underline |

They are defined lazily with `default = true`, so your colorscheme wins. To
style them yourself:

```lua
vim.api.nvim_set_hl(0, "UrlOpenLink", { fg = "#7aa2f7", underline = true })
vim.api.nvim_set_hl(0, "UrlOpenLinkActive", { fg = "#ff9e64", bold = true, underline = true })
```

The group names are fixed; style them with `vim.api.nvim_set_hl` as shown
above.

Set `link = false` or `active = false` to hide that highlight. Detection and
opening still work.

### Confirm UI

The confirmation window uses these groups:

| Group                         | Purpose                      | Default style                |
| ----------------------------- | ---------------------------- | ---------------------------- |
| `UrlOpenConfirmBorder`        | normal window border         | links to `FloatBorder`       |
| `UrlOpenConfirmBorderWarning` | warning window border        | `#B58E5D`                    |
| `UrlOpenConfirmTitle`         | normal window title          | links to `FloatTitle`        |
| `UrlOpenConfirmTitleWarning`  | warning window title         | `#D8AD70` on `#24231F`, bold |
| `UrlOpenConfirmFooter`        | action keys and labels       | links to `FloatFooter`       |
| `UrlOpenConfirmLink`          | `Host:` and `Target:` values | `#91B5BF`                    |
| `UrlOpenConfirmWarning`       | warning text                 | `#D8AD70`, bold              |

These groups are defined with `default = true` too. Override any of them
directly:

```lua
vim.api.nvim_set_hl(0, "UrlOpenConfirmBorderWarning", { fg = "#E0A458" })
vim.api.nvim_set_hl(0, "UrlOpenConfirmLink", { fg = "#7aa2f7", bold = true })
```

All groups are activated only when their feature is first used and are restored
after a `ColorScheme` change.

## Skipped buffers

Explorers, prompts, and notifications are skipped by default. To replace the
lists:

```lua
require("url-open").setup({
    excluded = {
        filetypes = { "NvimTree", "neo-tree", "oil", "notify" },
        buftypes  = { "prompt" },
        buffer = function(bufnr)
            return false -- return true to skip this buffer
        end,
    },
})
```

To skip a single buffer at runtime, use the Lua API:

```lua
require("url-open").disable_highlighting(0)     -- current buffer
require("url-open").disable_highlighting(bufnr) -- specific buffer
require("url-open").enable_highlighting(0)      -- resume current buffer
require("url-open").enable_highlighting(bufnr)  -- resume specific buffer
require("url-open").enable_highlighting()       -- resume every buffer
```

## Common config (copy/paste)

```lua
require("url-open").setup({
  -- Ask less, but still protect against risky/unsafe targets:
  -- confirm = { mode = "trust_safe" },

  -- Enable LSP document links (textDocument/documentLink):
  -- providers = { lsp = { enabled = true } },

  -- Disable ONE built-in parser you don't want:
  -- parsers = { path = { enabled = false } },

  -- Disable ALL built-in parsers (no parser-based link detection):
  -- parsers = false,

  -- Disable ALL providers (for example, LSP links):
  -- providers = false,

  -- Use your own keymap instead of gx / <C-LeftMouse>:
  -- native_mapping = false,
})
```

> Newbie tip: `parsers` find links from text patterns (URLs, package names, file paths, etc.).
> `providers` come from external sources (like LSP). If you don't want one group at all, set it to `false`.

## Default config

You can skip this section if `setup({})` is enough for you.

The defaults are shown below for reference. You only need to include the keys
you want to change.

```lua
require("url-open").setup({
    -- When true, a link opens only if the cursor is directly on it.
    -- When false, the cursor picks the link under it, then the next one
    -- to the right, then the last one on the row.
    exact_cursor_match = false,

    -- Create a native `gx` keymap that opens the link under the cursor.
    -- Enabled by default; set to `false` if you prefer your own mapping.
    native_mapping = true,

    -- System command used to open URLs/paths.
    -- string[]: target is appended automatically.
    -- function(target): returns argv; return `true` as 2nd value to use argv as-is (no append).
    -- nil: use the OS default.
    cmd = nil,
    -- cmd = { "xdg-open" }  -- -> { "xdg-open", target }
    -- cmd = function(target) return { "xdg-open", target }, true end

    -- Confirmation before opening.
    confirm = {
        enabled = true,      -- true: check and ask before opening (recommended)
                             -- false: open directly with your OS/default app
        split = "right",     -- where a file opens in Neovim: "left" | "right" | "above" | "below"
        default_yes = false, -- Enter chooses No by default; set true to choose Yes
        mode = "ask",        -- "ask" | "trust_safe" | "safe_only"
    },

    -- Highlight groups. Defined lazily with `default = true`, so your
    -- colorscheme wins. Set `false` to hide that style.
    highlight = {
        link   = true,
        active = true,
    },

    -- Buffers where detection and highlighting are skipped.
    excluded = {
        filetypes = { "NvimTree", "neo-tree", "oil", "notify" },
        buftypes  = { "prompt" },
        buffer = nil, -- or function(bufnr) return true end to skip a buffer
    },

    -- Built-in parsers.
    parsers = {
        --- Default parser priorities start at 100000 (spaced to leave room for custom parsers).
        urls = {
            path = "url-open.parsers.urls",
            enabled = true,
            priority = 100000,
        },

        -- Any file: local filesystem paths.
        path = {
            path = "url-open.parsers.path",
            enabled = true,
            priority = 100010,
        },

        -- Neovim / Zsh config folders and any .zshrc.
        github = {
            path = "url-open.parsers.github",
            enabled = function(_, bufname)
                local basename = vim.fs.basename(bufname)
                if basename == ".zshrc" then
                    return true
                end

                local zsh = vim.env.ZDOTDIR
                if not zsh or zsh == "" then
                    zsh = vim.fs.joinpath(vim.env.XDG_CONFIG_HOME or "~/.config", "zsh")
                end

                for _, root in ipairs({ vim.fn.stdpath("config"), zsh }) do
                    if vim.fs.relpath(vim.fs.normalize(root), bufname) then
                        return true
                    end
                end

                return false
            end,
            priority = 100020,
        },

        npm = {
            path = "url-open.parsers.npm",
            enabled = "package%.json$",
        },

        brew = {
            path = "url-open.parsers.brew",
            enabled = "Brewfile$",
        },

        cargo = {
            path = "url-open.parsers.cargo",
            enabled = "Cargo%.toml$",
        },

        rubygems = {
            path = "url-open.parsers.rubygems",
            enabled = { "Gemfile$", "gems%.rb$" },
        },

        docker = {
            path = "url-open.parsers.docker",
            enabled = { "Dockerfile$", "Containerfile$" },
        },

        pypi = {
            path = "url-open.parsers.pypi",
            enabled = { "requirements.*%.txt$", "pyproject%.toml$", "Pipfile$" },
        },

        go = {
            path = "url-open.parsers.go",
            enabled = "go%.mod$",
        },

        composer = {
            path = "url-open.parsers.composer",
            enabled = "composer%.json$",
        },

        nuget = {
            path = "url-open.parsers.nuget",
            enabled = { "%.csproj$", "%.fsproj$", "%.vbproj$", "packages%.config$" },
        },

        -- Java and Kotlin Maven dependencies.
        maven = {
            path = "url-open.parsers.jvm.maven",
            enabled = "pom%.xml$",
        },

        -- Java and Kotlin Gradle dependencies (Groovy and Kotlin DSL).
        gradle = {
            path = "url-open.parsers.jvm.gradle",
            enabled = { "%.gradle$", "%.gradle%.kts$" },
        },

        -- Gradle catalog aliases (libs.*) in build scripts.
        gradle_alias = {
            path = "url-open.parsers.jvm.gradle-alias",
            enabled = { "%.gradle$", "%.gradle%.kts$" },
        },

        -- Gradle version catalogs (libs.versions.toml).
        gradle_catalog = {
            path = "url-open.parsers.jvm.gradle-catalog",
            enabled = "libs?%.versions?%.toml$",
        },

        nix = {
            path = "url-open.parsers.nix",
            enabled = { "%.nix$", "flake%.lock$" },
        },
    },

    -- Link providers (see "Providers").
    providers = {
        lsp = {
            path = "url-open.providers.lsp",
            enabled = false,
        },
    },
})
```

> **Updating config:** include only the keys you want to change. Nested tables
> are merged; lists are replaced, not appended. Calling `setup()` again layers
> changes on top of the current config.

## Lua API

```lua
local url_open = require("url-open")

url_open.setup(opts)                  -- configure + start highlighting
url_open.open_url_under_cursor()      -- open the link chosen by the cursor
url_open.open_url_under_cursor({      -- optional overrides
    exact_cursor_match = true,        -- only when cursor/click is on the link
    notify_missing = false,           -- suppress "No link found under cursor"
})
url_open.enable_highlighting()        -- enable globally, resume every buffer
url_open.enable_highlighting(0)       -- resume only the current buffer
url_open.enable_highlighting(bufnr)   -- resume only that buffer
url_open.disable_highlighting()       -- disable globally, clear all marks
url_open.disable_highlighting(0)      -- disable only the current buffer
url_open.disable_highlighting(bufnr)  -- disable only that buffer
url_open.refresh_highlighting(0)                   -- re-scan visible rows in the current window
url_open.refresh_highlighting(win)                 -- re-scan visible rows in a window
url_open.invalidate_highlighting(0)                -- mark buffer rows dirty (refresh highlights if enabled)
url_open.invalidate_highlighting(bufnr, first, last) -- mark range dirty (0-based, exclusive end)
url_open.invalidate(0)                             -- clear scanner cache + refresh highlights (use for async providers)
url_open.invalidate(bufnr, first, last)            -- same, for a range
```

For `enable_highlighting`/`disable_highlighting`, `nil` applies globally, `0`
means the current buffer, and any other number targets that buffer.
`refresh_highlighting(win)` requires a window number (`0` for current).
`invalidate_highlighting(bufnr, ...)` and `invalidate(bufnr, ...)` require a
buffer number (`0` for current).

No user commands are registered. Native mappings are created by default;
see [Native keymap](#native-keymap) to replace or disable them.

## Autocmds

`url-open` emits a `User` autocmd when it defines its highlight groups for the
first time (lazy, on first use). This is useful for colorscheme/theme plugins
that apply highlights lazily (e.g. [`witch`](https://github.com/sontungexpt/witch)), so they can define `url-open`
groups at the right time:

```lua
vim.api.nvim_create_autocmd("User", {
  pattern = "UrlOpenThemeLoad",
  callback = function()
    -- define/override url-open highlight groups here
  end,
})
```

## Troubleshooting

- With `exact_cursor_match = true`, put the cursor directly on a highlighted
  link. Otherwise the active highlight shows what will open.
- Check that the buffer is not in `excluded.filetypes`, `excluded.buftypes`, or
  your `excluded.buffer` function, and was not disabled via `disable_highlighting(bufnr)`.
- If `<C-LeftMouse>` does nothing, your terminal/GUI may not pass Ctrl+click to Neovim.
- For the `lsp` provider, make sure it is enabled and an attached LSP supports `textDocument/documentLink`.
- Config changes are applied by `setup()`. With lazy.nvim, edit `opts` and
  restart Neovim.
- After disabling highlights, call `require("url-open").enable_highlighting()`.
- If a URL or file does not open, check that your system has a default
  application for it.

## Extend (cookbook)

See **[COOKBOOK.md](./COOKBOOK.md)** for copy-paste starters, full type reference, and parser/provider rules.

### When to use parsers vs providers

- **Parser**: use this when the link is written in the file text (example: `PROJ-123`, package name, custom URL pattern).
- **Provider**: use this when links come from somewhere else (example: LSP, API, background scan). Provider returns cached results and refreshes later.

### Quick custom parser

```lua
require("url-open").setup({
  parsers = {
    jira = {
      -- matches: PROJ-123
      pattern = "%f[%w][A-Z]+%-%d+%f[%W]",
      resolve = function(_, match)
        return {
          col_start = match.col_start,
          col_end = match.col_end,
          target = "https://jira.example.com/browse/" .. match.value, -- open this URL
          kind = "url",
        }
      end,
    },
  },
})
```

### Quick custom provider

```lua
require("url-open").setup({
  providers = {
    my_provider = {
      enabled = true,
      provide = function(_, bufnr, first_row, last_row)
        -- return cached links for [first_row, last_row)
        return {
          { row = first_row, col_start = 0, col_end = 4, target = "https://example.com", kind = "url" },
        }
      end,
    },
  },
})
```

For async providers: return cached data now, fetch in background, then call `require("url-open").invalidate(bufnr)`. See [COOKBOOK.md](./COOKBOOK.md).

> **Field placement (recommended):** in setup spec put `enabled` and `path` (and `config` overrides when needed); in lazy module put behavior (`pattern/resolve/parse` or `attach/detach/provide`, plus `priority`/`hl_group`/`verify_on_conflict`) and default `config`. On lazy load, spec `config` is merged into module `config` (spec wins). Specs can contain any fields, but this keeps loading lazy.

Example (default config in lazy module, override in spec):

```lua
-- lua/my/jira.lua
return {
  config = { base = "https://jira.example.com/browse/" },
  pattern = "%f[%w][A-Z]+%-%d+%f[%W]",
  resolve = function(parser, match)
    return {
      col_start = match.col_start,
      col_end = match.col_end,
      target = parser.config.base .. match.value,
      kind = "url",
    }
  end,
}

-- setup
require("url-open").setup({
  parsers = {
    jira = {
      path = "my.jira",
      enabled = true,
      config = { base = "https://jira.myco.com/browse/" }, -- overrides module default
    },
  },
})
```

## Migration from v1

`url-open` v2 is a rewrite of the parser system. Most config keys changed —
copying the v1 config table will not work. Here is how to port your setup.

### Installation

**v1** (lazy load with a command):

```lua
{
    "sontungexpt/url-open",
    event = "VeryLazy",
    cmd = "URLOpenUnderCursor",
    config = function()
        local status_ok, url_open = pcall(require, "url-open")
        if not status_ok then return end
        url_open.setup({})
    end,
},
```

**v2** (lazy load, no command):

```lua
{
    "sontungexpt/url-open",
    event = "VeryLazy",
    opts = {},
},
```

### Keymap

v2 registers no commands, but it does create a native `gx` mapping by default
(`native_mapping = true`), so the v1 `:URLOpenUnderCursor` mapping is no longer
needed. To use your own mapping instead, disable the native one:

```lua
require("url-open").setup({ native_mapping = false })

vim.keymap.set("n", "gx", function()
    require("url-open").open_url_under_cursor()
end, { desc = "Open URL under cursor" })
```

### Configuration

| v1 option                                            | v2 replacement           | Notes                                                                                               |
| ---------------------------------------------------- | ------------------------ | --------------------------------------------------------------------------------------------------- |
| `open_app`                                           | `cmd`                    | Command argv list (target appended), or function `(target) -> full argv`; `nil` uses the OS default |
| `open_only_when_cursor_on_url`                       | `exact_cursor_match`     | Same meaning, renamed                                                                               |
| `highlight_url.all_urls`                             | `highlight.link`         | `boolean`; style `UrlOpenLink` instead of setting `fg`/`bg`/`underline`                             |
| `highlight_url.cursor_move`                          | `highlight.active`       | `boolean`; style `UrlOpenLinkActive` instead of setting `fg`/`bg`/`underline`                       |
| `deep_pattern`                                       | Built into `urls` parser | Always on                                                                                           |
| `extra_patterns`                                     | Custom parsers           | See [Custom parsers](#custom-parsers)                                                               |
| `:URLOpenHighlightAll` / `:URLOpenHighlightAllClear` | Removed                  | Automatic highlighting handles this                                                                 |

**v1 config:**

```lua
require("url-open").setup({
    open_app = "default",
    open_only_when_cursor_on_url = false,
    highlight_url = {
        all_urls = { enabled = false, fg = "#21d5ff", underline = true },
        cursor_move = { enabled = true, fg = "#199eff", underline = true },
    },
    deep_pattern = false,
    extra_patterns = { ... },
})
```

**v2 equivalent:**

```lua
require("url-open").setup({
    exact_cursor_match = false,
    cmd = nil, -- or { "firefox" } / function() return { "firefox" } end
    highlight = {
        link   = true,
        active = true,
    },
})
```

Inline link groups are defined with `default = true`, so your colorscheme
wins. See [Highlights](#highlights) for the confirmation window groups. To style them
yourself:

```lua
vim.api.nvim_set_hl(0, "UrlOpenLink", { fg = "#7aa2f7", underline = true })
vim.api.nvim_set_hl(0, "UrlOpenLinkActive", { fg = "#ff9e64", bold = true, underline = true })
```

### Custom parsers (replaces `extra_patterns`)

v1's `extra_patterns` used `pattern` + `prefix`/`suffix` to build URLs. In v2,
write a custom parser:

```lua
-- v1 extra_patterns (npm package):
-- { pattern = '["]([%w@%-%._/]+)["]:%s*"[^"]*%d[%d%.]*", prefix = "https://www.npmjs.com/package/" }

-- v2 equivalent:
require("url-open").setup({
    parsers = {
        npm = {
            enabled = function(_, bufname)
                return vim.fs.basename(bufname) == "package.json"
            end,
            pattern = "[\"']([%w@%-%._/]+)[\"']",
            resolve = function(_, match)
                return {
                    col_start = match.col_start,
                    col_end   = match.col_end,
                    target    = "https://www.npmjs.com/package/" .. match.value,
                    kind      = "url",
                }
            end,
        },
    },
})
```

## Contributing

Issues and pull requests are welcome. For feature requests or parser ideas,
include a clear example of the link/text you want supported and the expected
result.

## License

This project is licensed under the MIT License — see the [LICENSE](./LICENSE)
file for details.
