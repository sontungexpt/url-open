# Parser fixtures

These files are small, realistic fixtures for manually testing the built-in
parsers. They are intentionally named and arranged to satisfy each parser's
filename gate.

## How to test

1. Start Neovim with the plugin loaded.
2. Open one fixture, for example:

   ```sh
   nvim docs/test/npm/package.json
   ```

3. Place the cursor on each expected match.
4. Confirm that it is highlighted and that `gx` opens the expected URL.
5. Confirm that examples marked as negative cases are not highlighted.

For parser-specific testing, temporarily disable the other parsers in your
configuration when overlapping matches make the result ambiguous. The
`urls` and `path` fixtures are intentionally broad and can overlap with
package or repository-looking text.

The filenames intentionally match the built-in parser gates. `github/.zshrc`
also exercises the special GitHub parser gate for `.zshrc` files.

## Valid cases

| Fixture                                                                  | Parser           | Expected valid matches                                                                                                                                                                                                                             |
| ------------------------------------------------------------------------ | ---------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [`urls.txt`](urls.txt)                                                   | `urls`           | Any `scheme://`, supported opaque schemes, file URL variants, SCP subdomains/digits/hyphens, bare `www.` and email links, context gated protocol relative URLs, angle autolinks, quoted URLs, comma splitting, UTF-8 text and CJK stop punctuation |
| [`paths.txt`](paths.txt)                                                 | `path`           | All platforms: `~/projects/url-open/README.md`, `/tmp/url-open.log`, `"~/My Documents/report.pdf"`. Windows only: `C:/Users/me/file.txt`, `%USERPROFILE%\Documents\notes.txt`, `\\server\share\file.txt`                                           |
| [`github/.zshrc`](github/.zshrc)                                         | `github`         | `'owner/repository'`, `"another-owner/another.repository"`, `'owner/repository.git'`                                                                                                                                                               |
| [`npm/package.json`](npm/package.json)                                   | `npm`            | `@scope/package`, `react`, `typescript`, `react-dom`, `fsevents`, `nested-package`, `parent-package`, `child-package` (nested override)                                                                                                     |
| [`brew/Brewfile`](brew/Brewfile)                                         | `brew`           | `brew "git"`, `brew "ripgrep"`, `cask "firefox"`                                                                                                                                                                                                   |
| [`cargo/Cargo.toml`](cargo/Cargo.toml)                                   | `cargo`          | `serde`, `tokio`, `serde_renamed` (package alias -> `serde_json`), `pretty_assertions`, `anyhow`, `libc`, `openssl`                                                                                                                              |
| [`rubygems/Gemfile`](rubygems/Gemfile)                                   | `rubygems`       | `gem "rails"`, `gem 'rspec'`, `gem("rubocop")`                                                                                                                                                                                                     |
| [`docker/Dockerfile`](docker/Dockerfile)                                 | `docker`         | `ubuntu:24.04`, `nginx:1.25`, `example/web-app:2.0`, the Ubuntu digest, `golang:1.23`                                                                                                                                                              |
| [`pypi/requirements-dev.txt`](pypi/requirements-dev.txt)                 | `pypi`           | `requests`, `httpx`, `pytest`, `urllib3`                                                                                                                                                                                                           |
| [`pypi/pyproject.toml`](pypi/pyproject.toml)                             | `pypi`           | `requests`, `packaging`, `pytest`                                                                                                                                                                                                                  |
| [`pypi/Pipfile`](pypi/Pipfile)                                           | `pypi`           | `requests`, `httpx`, `pytest`                                                                                                                                                                                                                      |
| [`go/go.mod`](go/go.mod)                                                 | `go`             | `github.com/pkg/errors`, `golang.org/x/tools`, `github.com/stretchr/testify`                                                                                                                                                                       |
| [`composer/composer.json`](composer/composer.json)                       | `composer`       | `laravel/framework`, `guzzlehttp/guzzle`, `phpunit/phpunit`                                                                                                                                                                                        |
| [`nuget/Example.csproj`](nuget/Example.csproj)                           | `nuget`          | `Newtonsoft.Json`, `Serilog`, `FluentAssertions`                                                                                                                                                                                                   |
| [`nuget/packages.config`](nuget/packages.config)                         | `nuget`          | `Newtonsoft.Json`, `NUnit`                                                                                                                                                                                                                         |
| [`maven/pom.xml`](maven/pom.xml)                                         | `maven`          | `org.apache.commons:commons-lang3`, `org.junit.jupiter:junit-jupiter`                                                                                                                                                                              |
| [`gradle/build.gradle`](gradle/build.gradle)                             | `gradle`         | `com.google.guava:guava`, `org.junit.jupiter:junit-jupiter`, `com.android.tools.build:gradle`                                                                                                                                                      |
| [`gradle/build.gradle.kts`](gradle/build.gradle.kts)                     | `gradle`, `gradle_alias` | literal coords + catalog aliases (`libs.guava`, `libs.junit.jupiter`, `libs.androidx.core.ktx`, `libs.plugins.kotlin.jvm`) via [`gradle/gradle/libs.versions.toml`](gradle/gradle/libs.versions.toml)                                              |
| [`gradle-catalog/libs.versions.toml`](gradle-catalog/libs.versions.toml) | `gradle_catalog` | `com.google.guava:guava`, `org.apache.commons:commons-lang3`, `com.android.application`, `org.jetbrains.kotlin.jvm`                                                                                                                                |
| [`nix/flake.nix`](nix/flake.nix)                                         | `nix`            | `github:NixOS/nixpkgs`, `gitlab:example/project`, `sourcehut:~example/project`, `nixpkgs#hello`                                                                                                                                                    |
| [`nix/flake.lock`](nix/flake.lock)                                       | `nix`            | The `NixOS`/`nixpkgs` GitHub node                                                                                                                                                                                                                  |

## Invalid or ignored cases

| Fixture                                                                  | Expected invalid/ignored match                                                                                                                                                                                                      |
| ------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [`urls.txt`](urls.txt)                                                   | `example.com/path`, unknown opaque `foo:bar`, XML/C++ looking angle text, malformed data URLs, no-target scheme prefixes, malformed email and empty-host angle links, protocol relative URLs without an allowed preceding character |
| [`paths.txt`](paths.txt)                                                 | `foo/bar`, `www.example.com/path`                                                                                                                                                                                                   |
| [`github/.zshrc`](github/.zshrc)                                         | `"not a repository URL"`                                                                                                                                                                                                            |
| [`npm/package.json`](npm/package.json)                                   | Root metadata fields (`name`, `version`) and `scripts` entries outside dependency sections                                                                                                                                                 |
| [`brew/Brewfile`](brew/Brewfile)                                         | `tap "homebrew/core"`                                                                                                                                                                                                               |
| [`cargo/Cargo.toml`](cargo/Cargo.toml)                                   | `[package]` metadata (`name`/`version`), and `path`/`git` deps without `package` alias                                                                                                                                                  |
| [`rubygems/Gemfile`](rubygems/Gemfile)                                   | `source "https://rubygems.org"` as a gem declaration                                                                                                                                                                                |
| [`docker/Dockerfile`](docker/Dockerfile)                                 | `ghcr.io/example/other:latest`                                                                                                                                                                                                      |
| [`pypi/requirements-dev.txt`](pypi/requirements-dev.txt)                 | `python_version >= "3.11"`                                                                                                                                                                                                          |
| [`pypi/pyproject.toml`](pypi/pyproject.toml)                             | Project `name` and metadata outside dependency arrays                                                                                                                                                                               |
| [`pypi/Pipfile`](pypi/Pipfile)                                           | `[[source]]` and its URL                                                                                                                                                                                                            |
| [`go/go.mod`](go/go.mod)                                                 | `module example.com/fixture` and `go 1.23`                                                                                                                                                                                          |
| [`composer/composer.json`](composer/composer.json)                       | Top-level metadata and platform requirements (`php`, `ext-json`)                                                                                                                                                                         |
| [`nuget/Example.csproj`](nuget/Example.csproj)                           | The XML-commented `Commented.Package` reference                                                                                                                                                                                     |
| [`nuget/packages.config`](nuget/packages.config)                         | XML declaration and `<packages>` container                                                                                                                                                                                          |
| [`maven/pom.xml`](maven/pom.xml)                                         | `<description>Non-coordinate XML text</description>`                                                                                                                                                                                |
| [`gradle/build.gradle`](gradle/build.gradle)                             | `"not a coordinate"`                                                                                                                                                                                                                |
| [`gradle/build.gradle.kts`](gradle/build.gradle.kts)                     | `"not a coordinate"`                                                                                                                                                                                                                |
| [`gradle-catalog/libs.versions.toml`](gradle-catalog/libs.versions.toml) | `guava = "33.2.1-jre"` and `kotlin = "2.0.0"` under `[versions]`                                                                                                                                                                    |
| [`nix/flake.nix`](nix/flake.nix)                                         | Ordinary local Nix identifiers such as `self` and `nixpkgs.legacyPackages...`                                                                                                                                                       |
| [`nix/flake.lock`](nix/flake.lock)                                       | Non-GitHub nodes (e.g. `path` type) and metadata fields                                                                                                                                                                                  |

## LSP documentLink provider

[`lsp-documentlink.html`](lsp-documentlink.html) is a manual fixture for the
`lsp` provider (`textDocument/documentLink`).

Enable the provider:

```lua
require("url-open").setup({
  providers = {
    lsp = { enabled = true },
  },
})
```

How to test:

1. Open `docs/test/lsp-documentlink.html` with an LSP attached that supports
   `textDocument/documentLink` (for example `html` / `vscode-html-language-server`).
2. Confirm the links are highlighted and `gx` opens the expected URL.

Quick checks:

```vim
" Clients supporting documentLink
:lua print(vim.inspect(vim.tbl_map(function(c) return c.name end, vim.lsp.get_clients({ bufnr = 0, method = 'textDocument/documentLink' }))))

" Raw documentLink response
:lua vim.lsp.buf_request(0, 'textDocument/documentLink', { textDocument = vim.lsp.util.make_text_document_params(0) }, function(err, res) print(err and vim.inspect(err) or vim.inspect(res)) end)
```

Notes:

- The provider uses only document links that include a `target`.
- Common candidates: `html`, `cssls`, `jsonls` (sometimes), `svelte`,
  `volar`/Vue, `astro`, `lemminx`.
- Many language servers (e.g. `lua_ls`, `gopls`, `rust_analyzer`) often do not
  provide useful document links.
