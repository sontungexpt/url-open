--- Central configuration.
---
--- Source metadata (lazy `path`, `enabled`, `priority`, and `config`) lives
--- here, exactly like the parser configuration in witch-colors. Source
--- modules are not required until one of their implementation fields is read.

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
        ---@type "ask"|"trust_safe"|"safe_only"
        mode = "ask",
    },

    highlight = {
        link = true,
        active = true,
    },

    excluded = {
        filetypes = { "NvimTree", "neo-tree", "oil", "TelescopePrompt", "notify" },
        buftypes = { "terminal", "prompt" },
        buffer = nil,
    },

    parsers = {
        urls = {
            path = "url-open.parsers.urls",
            enabled = true,
            priority = 1,
        },

        -- Any file: local filesystem paths.
        path = {
            path = "url-open.parsers.path",
            enabled = true,
            priority = 2,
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
            priority = 3,
        },

        npm = {
            path = "url-open.parsers.npm",
            enabled = "package%.json$",
            priority = 4,
        },

        brew = {
            path = "url-open.parsers.brew",
            enabled = "Brewfile$",
            priority = 5,
        },

        cargo = {
            path = "url-open.parsers.cargo",
            enabled = "Cargo%.toml$",
            priority = 6,
        },

        rubygems = {
            path = "url-open.parsers.rubygems",
            enabled = { "Gemfile$", "gems%.rb$" },
            priority = 7,
        },

        docker = {
            path = "url-open.parsers.docker",
            enabled = { "Dockerfile$", "Containerfile$" },
            priority = 8,
        },

        pypi = {
            path = "url-open.parsers.pypi",
            enabled = { "requirements.*%.txt$", "pyproject%.toml$", "Pipfile$" },
            priority = 9,
        },

        go = {
            path = "url-open.parsers.go",
            enabled = "go%.mod$",
            priority = 10,
        },

        composer = {
            path = "url-open.parsers.composer",
            enabled = "composer%.json$",
            priority = 11,
        },

        nuget = {
            path = "url-open.parsers.nuget",
            enabled = { "%.csproj$", "%.fsproj$", "%.vbproj$", "packages%.config$" },
            priority = 12,
        },

        -- Java and Kotlin Maven dependencies.
        maven = {
            path = "url-open.parsers.jvm.maven",
            enabled = "pom%.xml$",
            priority = 13,
        },

        -- Java and Kotlin Gradle dependencies (Groovy and Kotlin DSL).
        gradle = {
            path = "url-open.parsers.jvm.gradle",
            enabled = { "%.gradle$", "%.gradle%.kts$" },
            priority = 14,
        },

        -- Gradle version catalogs (libs.versions.toml).
        gradle_catalog = {
            path = "url-open.parsers.jvm.gradle-catalog",
            enabled = "libs?%.versions?%.toml$",
            priority = 15,
        },

        nix = {
            path = "url-open.parsers.nix",
            enabled = { "%.nix$", "flake%.lock$" },
            priority = 16,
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
    local filetype = api.nvim_get_option_value("filetype", opts)

    if buftype == "nofile" and filetype == "url-open" then return true end

    if excluded.buftypes
        and list_contains(excluded.buftypes, buftype)
    then
        return true
    end

    if excluded.filetypes
        and list_contains(excluded.filetypes, filetype)
    then
        return true
    end

    if excluded.buffer and excluded.buffer(bufnr) then return true end

    return false
end

--- Read-only view of the active configuration.
---
--- @type url-open.Config
M.current = setmetatable({}, {
    __index = config,

    __newindex = function()
        error("url-open config is read-only; call override(opts)")
    end,

    __pairs = function()
        return pairs(config)
    end,

    __metatable = false,
})

--- Apply overrides recursively.
---
--- @param override url-open.Options|nil
--- @return url-open.Config
M.override = function(override)
    if override == nil then
        return M.current
    end

    if type(override.opener) == "table" then
        vim.notify(
            "url-open: `opener` was renamed to `confirm`; please update your config",
            vim.log.levels.WARN,
            { title = "url-open" }
        )
        override.confirm = override.opener
        override.opener = nil
    end

    for key, value in pairs(override) do
        config[key] = merge(config[key], value)
    end

    return M.current
end

return M
