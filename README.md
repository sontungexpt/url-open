# url-open

Open URLs, local paths, and package references from Neovim without netrw. Put the cursor on a link and press `gx` (or a mapping of your own). `url-open` highlights detected targets as you type, understands manifests from npm, PyPI, Cargo, RubyGems, Go, Composer, NuGet, Maven/Gradle, Docker, Nix, and GitHub, and asks before opening the target in your default application or in Neovim.

Easy to use, easy to configure, easy to extend.

<p align="center">
  <img src="https://img.shields.io/badge/neovim-0.11+-green" alt="Neovim">
</p>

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

No configuration is required — `opts = {}` uses the default config and creates native mappings (`gx`, `<C-LeftMouse>`). You can also call `open_url_under_cursor()` directly.

## Setup

The smallest working config:

```lua
require("url-open").setup({})
```

## Usage

- Press `gx` on a link/path to open it.
- Or `<C-LeftMouse>` to open a link by click (only when the click is on a link).
- Links are highlighted in visible rows; the active link is the one `gx` will open.
- If `confirm.enabled = true` (default), url-open asks/checks before opening.

To use your own mapping, see [Native keymap](#native-keymap).

### Default config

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

## Detection

### Any file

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

### Local paths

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

### Built-in parsers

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
| `gradle_catalog` | `libs.versions.toml`, `lib.versions.toml`, `libs.version.toml`, `lib.version.toml` | Maven Central / Google Maven / JitPack artifacts and Gradle plugin markers           |
| `nix`            | `*.nix`, `flake.lock`                                                              | GitHub/GitLab/SourceHut flake refs, `nixpkgs#package`, and `flake.lock` GitHub nodes |

> The `github` parser only runs inside the Neovim config folder
> (`XDG_CONFIG_HOME/nvim`, or `%LOCALAPPDATA%\nvim` on Windows), the Zsh config
> folder (`ZDOTDIR`), or any file named `.zshrc`. Other parsers only run on the
> files listed above.

For manual parser fixtures and expected valid/invalid matches, see
[`docs/test/README.md`](./docs/test/README.md).

## Extending

### When to use parsers vs providers

- **Parsers**: best for text in the buffer that can be detected from lines/filename (URLs, file paths, package names, issue refs). They run on buffer text and are simple to add.
- **Providers**: best for external or async sources (LSP, index, remote API). They return cached links for a range and refresh asynchronously via `invalidate_highlighting()`.

### Parser config

Every parser is a key in `parsers`. Disable a built-in with `false`:

```lua
require("url-open").setup({
    parsers = {
        github = false,
        docker = false,
    },
})
```

Parser-specific options live under that parser's `config`. These are free-form
and unused by `url-open` itself — they are only passed through to your parser
via `parser.config`, so a custom parser can read its own options there:

```lua
require("url-open").setup({
    parsers = {
        npm = {
            config = {
                -- My own custom npm parser could read `excluded_names` here.
            },
        },
    },
})
```

> Parser option lists are used as given. They are not merged with defaults.

### Custom parsers

A parser is a plain Lua table. Register it under a key in `parsers`:

```lua
require("url-open").setup({
    parsers = {
        myparser = { ... your parser fields ... },
    },
})
```

You can define it inline, or keep it in its own file and point `path` at it (the module is `require`d only when the parser first runs).

### Choosing `pattern` vs `parse`

| Approach                             | Best for                                                                                                    | How it works                                                                                                                                                                                            |
| ------------------------------------ | ----------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **`pattern`** (+ optional `resolve`) | Simple one-link-per-match formats (ticket IDs, issue refs, package names, or text that is already a URL)    | `url-open` finds every Lua pattern match in the line. With `resolve`, your function turns each match into a `Link`; without it, the whole match is used as-is as both the URL and the highlighted range |
| **`parse`**                          | One line → several links, custom ranges, or context-aware logic (e.g. only inside a `dependencies` section) | You get the whole line and return every `Link` yourself                                                                                                                                                 |

If both are set, both run and their results are combined.

`resolve` is optional. When it is omitted, each match is accepted as:

```lua
{
    col_start = match.col_start,
    col_end   = match.col_end,
    target    = match.value, -- the whole matched text
}
```

In other words, a pattern that already matches a full URL needs no resolver at
all. Add `resolve` only when you need to rewrite the match, use its captures,
set a custom `hl_group`, move the link to another `row`, or reject a match by
returning `nil`.

### Parser fields

The canonical type declarations live in `lua/url-open/_type.lua`.

**Where to put fields:**

- In the config entry (`parsers.<name>` / `providers.<name>`): `enabled`, `path`, `config` (and optionally `name`, `priority`, `hl_group`).
- In a lazy module (`path = "..."`): implementation callbacks like `pattern`, `resolve`, `parse`, `verify_on_conflict` (parsers) or `attach`, `detach`, `provide` (providers). These can also be inline.
- Do **not** put `enabled`, `path`, or `config` in a lazy module.

| Field                 | Type                                                                                                                                              | Purpose                                                                                                                                                                                                     |
| --------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `name?`               | `string`                                                                                                                                          | Source name. Defaults to the key in `parsers`/`providers`.                                                                                                                                                  |
| `enabled?`            | `boolean` \| `string` \| `string[]` \| `fun(bufnr: integer, bufname: string): boolean\|nil`                                                     | Runs only when `true`, when a Lua pattern matches the buffer name, or when the function returns `true`. Absent means off.                                                                                   |
| `priority?`           | `number` \| `fun(source: url-open.Source, bufnr: integer, link: url-open.ResolvedLink): number\|nil`                                            | Default priority for this source's links; lower wins overlaps before span length is considered. If missing, it falls back to `math.huge`.                                                                   |
| `hl_group?`           | `string`                                                                                                                                          | Default highlight group for links from this source (a link's own `hl_group` wins).                                                                                                                          |
| `config?`             | `table<string, any>`                                                                                                                              | Free-form options passed to your parser/provider (unused by `url-open` itself).                                                                                                                             |
| `path?`               | `string`                                                                                                                                          | Lazy require path to a parser/provider module. The module is loaded on first use.                                                                                                                           |
| `pattern?`            | `string` \| `string[]` \| `fun(parser: url-open.ParserSpec, line: string, bufnr: integer, row: integer): url-open.Parser.Pattern\|nil, boolean?` | Lua pattern(s) to search each line with. Function form may return `(patterns, is_final)`; when `is_final` is truthy, later patterns are skipped.                                                            |
| `resolve?`            | `fun(parser: url-open.ParserSpec, match: url-open.PatternMatch, line: string, bufnr: integer, row: integer): url-open.Link\|nil`                | Turns one `pattern` match into a `Link`. Optional: without it, the whole match becomes the target. Return `nil` to ignore it.                                                                               |
| `verify_on_conflict?` | `fun(source: url-open.Source, bufnr: integer, link: url-open.ResolvedLink): boolean\|nil`                                                         | Verifies an overlapping match to reject false positives (e.g. a path that does not exist), letting the next candidate be considered. Return `true` to accept; `false` or `nil` lets the next candidate try. |
| `parse?`              | `fun(parser: url-open.ParserSpec, line: string, bufnr: integer, row: integer): url-open.Link[]\|nil`                                            | Full control: return every link found in `line`.                                                                                                                                                            |

### Match (`PatternMatch`) and link (`Link`) shapes

`resolve` receives the whole match text and every pattern capture:

```lua
--- match
{
    col_start = 0,
    col_end = 8,
    value = "PROJ-123",
    pattern = "%f[%w][A-Z]+%-%d+%f[%W]",
    captures = { n = 1, [1] = "PROJ-123" },
}
```

`captures` is always present; `captures.n` is `0` when the pattern has no captures.
Empty captures `()` are position numbers, normal captures are strings, and
unmatched optional captures are `nil`; use `captures.n` as the exact count.

Your `parse` or `resolve` must return a link:

```lua
--- link
{ col_start = 0, col_end = 8, target = "https://example.com/123", kind = "url", hl_group = "MyLink", row = 0 }
```

- `col_start` / `col_end`: 0-based byte columns (inclusive start, exclusive end).
- `target`: the target to open. Must not be empty.
- `kind?`: optional hint, `"url"` or `"path"`. When omitted, url-open auto-detects.
- `hl_group?`: highlight group; defaults to the built-in `UrlOpenLink` group (`UrlOpenLinkActive` when it is the active link).
- `row?`: 0-based row override; defaults to the row being parsed.
- `priority?`: lower wins overlaps; overrides the parser/provider's default priority. If missing, resolution falls back to `math.huge`.

### Example 1: inline `pattern` + `resolve` (ticket ID)

Open `PROJ-123` as a Jira ticket:

```lua
require("url-open").setup({
    parsers = {
        jira = {
            priority = 50,
            pattern = "%f[%w][A-Z]+%-%d+%f[%W]",
            resolve = function(_, match)
                return {
                    col_start = match.col_start,
                    col_end   = match.col_end,
                    target    = "https://jira.example.com/browse/" .. match.value,
                    kind      = "url",
                }
            end,
        },
    },
})
```

Return `nil` from `resolve` to ignore a match.

### Example 2: inline `parse` (several links per line)

`parse` gives you the whole line and returns every link:

```lua
require("url-open").setup({
    parsers = {
        myparser = {
            parse = function(_, line, bufnr, row)
                local links = {}
                -- your logic: scan `line`, build link tables
                return links
            end,
        },
    },
})
```

### Example 3: parser module (separate file)

For a larger parser, return the table from its own file:

```lua
-- lua/parsers/jira.lua
return {
    pattern = "%f[%w][A-Z]+%-%d+%f[%W]",
    resolve = function(_, match)
        return {
            col_start = match.col_start,
            col_end   = match.col_end,
            target    = "https://jira.example.com/browse/" .. match.value,
            kind      = "url",
        }
    end,
}
```

Then reference it by module path:

```lua
require("url-open").setup({
    parsers = {
        jira = { path = "parsers.jira", priority = 50 },
    },
})
```

### Per-buffer gating with `enabled`

For simple filename gates, `enabled` accepts a Lua pattern or a list of
patterns. These are matched against the full buffer name with `string.find`:

```lua
require("url-open").setup({
    parsers = {
        my_nix = {
            enabled = { "%.nix$", "flake%.lock$" },
            path = "url-open.parsers.nix",
        },
    },
})
```

Use a function when you need more control. It receives the buffer number and
buffer name:

```lua
require("url-open").setup({
    parsers = {
        cargo = {
            enabled = function(_, bufname)
                return vim.fs.basename(bufname) == "Cargo.toml"
            end,
            path = "url-open.parsers.cargo",
        },
    },
})
```

### Providers

Providers add links from external sources (for example LSP).

Built-in provider:

- `lsp` (`url-open.providers.lsp`, disabled by default): uses `textDocument/documentLink` from attached LSP clients that support it. Only links with a `target` are used.

Enable it:

```lua
require("url-open").setup({
  providers = {
    lsp = { enabled = true },
  },
})
```

Custom provider example:

```lua
require("url-open").setup({
    providers = {
        lsp = { enabled = true }, -- enable the built-in LSP provider

        my_provider = {
            enabled = true, -- or function(bufnr, bufname) / Lua pattern / pattern list
            priority = 20,
            attach = function(provider) end,
            detach = function(provider) end,
            provide = function(provider, bufnr, first_row, last_row)
                -- return cached links in [first_row, last_row)
                return {
                    { row = first_row, col_start = 0, col_end = 4, target = "https://example.com", kind = "url" },
                }
            end,
        },
    },
})
```

Disable a built-in or custom provider with `providers = { name = false }`.

### Overlapping links

When links on the same row overlap, they compete (parsers and providers share
the same rules).

Resolution order:

1. Lower `priority` wins (a link's own `priority` overrides the source default).
2. Longer ranges win when priorities are equal.
3. Earlier discovery order breaks remaining ties.

A link that overlaps an already accepted link is skipped. Any other candidate
can be checked by the source's optional `verify_on_conflict` callback (for
example, reject a path that does not exist). If it returns `true`, the link is
accepted; `false` or `nil` lets the next candidate try.

```lua
require("url-open").setup({
    parsers = {
        my_path = {
            path = "parsers.my_path",
            priority = 13,
            -- reject links whose target does not exist, so a lower-ranked
            -- candidate can take over the same range
            verify_on_conflict = function(_, bufnr, link)
                return vim.fn.filereadable(link.target) == 1
            end,
        },
    },
})
```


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
url_open.invalidate_highlighting(0)                -- mark current buffer dirty (re-scan)
url_open.invalidate_highlighting(bufnr, first, last) -- mark buffer range dirty (0-based, exclusive end)
```

For `enable_highlighting`/`disable_highlighting`, `nil` applies globally, `0`
means the current buffer, and any other number targets that buffer.
`refresh_highlighting(win)` and `invalidate_highlighting(bufnr, ...)` require a
window/buffer number (`0` for current).

No user commands are registered. Native mappings are created by default;
see [Native keymap](#native-keymap) to replace or disable them.

## Autocmds

`url-open` emits `User` autocmds:

```lua
vim.api.nvim_create_autocmd("User", {
  pattern = "UrlOpenHighlightStart",
  callback = function(args)
    local bufnr = args.data.buf
  end,
})

vim.api.nvim_create_autocmd("User", {
  pattern = "UrlOpenConfirmStart",
  callback = function(args)
    local bufnr = args.data.buf
  end,
})
```

- `UrlOpenHighlightStart`: before a highlight flush pass for a buffer.
- `UrlOpenConfirmStart`: before opening the confirm UI.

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

## Contributing

Because I follow minimalism, I only support the features I actually use.

If you need more, open an issue or pull request with a clear example of the
link you want opened.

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

## License

This project is licensed under the MIT License — see the [LICENSE](./LICENSE)
file for details.
