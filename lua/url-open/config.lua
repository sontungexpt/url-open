--- Central configuration.
---
--- Source metadata (lazy `path`, `enabled`, `priority`, and `config`) lives
--- here. Source modules are not required until one of their implementation
--- fields is read.

local type, pairs = type, pairs
local islist = vim.islist
local list_contains = vim.list_contains

local api = vim.api

local M = {}

-- ============================================================================
-- Configuration
-- ============================================================================

---@type url-open.Config
local config = {
    exact_cursor_match = false,

    native_mapping = true,

    cmd = nil,

    confirm = {
        enabled = true,
        split = "right",
        default_yes = false,
        mode = "ask",
    },

    highlight = {
        link = true,
        active = true,
    },

    excluded = {
        filetypes = { "NvimTree", "neo-tree", "oil", "notify" },
        buftypes = { "prompt" },
        buffer = nil,
    },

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

        -- Gradle catalog aliases in build.gradle(.kts): libs.* -> libs.versions.toml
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

    providers = {
        lsp = {
            path = "url-open.providers.lsp",
            enabled = false,
        },
    },
}

-- ============================================================================
-- Configuration merging
-- ============================================================================

--- Deep-merge `user` into `base`.
---
--- - Maps merge recursively.
--- - Lists replace their previous values.
--- - Scalars and type changes replace values.
---
--- @param base any
--- @param user any
--- @return any
local function merge(base, user)
    if base == nil then return user end

    local base_type = type(base)
    if base_type ~= type(user) then return user end
    if base_type ~= "table" then return user end

    if islist(base) and islist(user) then return user end

    for key, value in pairs(user) do
        base[key] = merge(base[key], value)
    end

    return base
end

-- ============================================================================
-- Public API
-- ============================================================================

--- Check whether a buffer is excluded from URL processing.
---
--- @param bufnr integer
--- @return boolean
M.is_excluded = function(bufnr)
    if not api.nvim_buf_is_valid(bufnr) then return true end

    local excluded = config.excluded

    local opts = { buf = bufnr }
    local buftype = api.nvim_get_option_value("buftype", opts)
    if excluded.buftypes and list_contains(excluded.buftypes, buftype) then
        return true
    end

    local filetype = api.nvim_get_option_value("filetype", opts)
    if excluded.filetypes and list_contains(excluded.filetypes, filetype) then
        return true
    end
    if excluded.buffer and excluded.buffer(bufnr) then return true end
    if buftype == "nofile" and filetype == "url-open" then return true end
    return false
end

--- Active configuration.
---
--- @type url-open.Config
M.current = config

--- Apply overrides recursively.
---
--- @param override url-open.Options|nil
--- @return url-open.Config
M.override = function(override)
    if override == nil then
        return M.current
    end

    for key, value in pairs(override) do
        config[key] = merge(config[key], value)
    end

    return M.current
end

return M
