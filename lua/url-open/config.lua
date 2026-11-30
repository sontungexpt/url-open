--- Central configuration.
---
--- Source metadata (lazy `path`, `enabled`, `priority`, and `config`) lives
--- here, exactly like the parser configuration in witch-colors. Source
--- modules are not required until one of their implementation fields is read.

local type, pairs = type, pairs
local str_find = string.find
local islist = vim.islist
local list_contains = vim.list_contains

local api = vim.api

local M = {}

-- ============================================================================
-- Buffer predicates used by parser `enabled` fields
-- ============================================================================

--- Matches the buffer name against a list of patterns.
---
--- @param bufnr number
--- @param name_patterns string|string[]
--- @return boolean
local function matches_buffer_name(bufnr, name_patterns)
	if not api.nvim_buf_is_valid(bufnr) then return false end

	local pattern_type = type(name_patterns)
	if pattern_type ~= "string" and pattern_type ~= "table" then return false end
	if pattern_type == "table" and #name_patterns == 0 then return false end

	local buffer_name = api.nvim_buf_get_name(bufnr)
	if pattern_type == "string" then return str_find(buffer_name, name_patterns) ~= nil end

	for index = 1, #name_patterns do
		local name_pattern = name_patterns[index]
		if type(name_pattern) == "string" and str_find(buffer_name, name_pattern) then
			return true
		end
	end

	return false
end

-- ============================================================================
-- Configuration
-- ============================================================================

---@type url-open.Config
local config = {
	exact_cursor_match = false,

	native_mapping = true,

	highlight = {
		link = {
			enabled = true,
			hl_group = "UrlOpenLink",
		},
		active = {
			enabled = true,
			hl_group = "UrlOpenLinkActive",
		},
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

		-- Any file: local filesystem paths
		path = {
			path = "url-open.parsers.path",
			enabled = true,
			priority = 2,
		},

		github = {
			path = "url-open.parsers.github",
			enabled = function(bufnr)
				-- Escape magic characters and accept either slash style.
				local function path_pattern(path)
					return (vim.pesc(path):gsub("[/\\]", "[/\\]"))
				end

				local home = vim.trim(vim.env.HOME or vim.env.USERPROFILE or "")
				local xdg = vim.trim(vim.env.XDG_CONFIG_HOME or (home ~= "" and home .. "/.config" or ""))
				local zsh = vim.trim(vim.env.ZDOTDIR or (xdg ~= "" and xdg .. "/zsh" or ""))
				local localdata = vim.trim(vim.env.LOCALAPPDATA or (home ~= "" and home .. "/AppData/Local" or ""))

				local patterns = {
					-- Any file named `.zshrc`: $HOME, $ZDOTDIR, symlink targets, dotfiles repos.
					"[/\\]%.zshrc$",
				}

				if xdg ~= "" then
					patterns[#patterns + 1] = "^" .. path_pattern(xdg) .. "[/\\]nvim[/\\]"
				end
				if localdata ~= "" then
					patterns[#patterns + 1] = "^" .. path_pattern(localdata) .. "[/\\]nvim[/\\]"
				end
				if zsh ~= "" then
					patterns[#patterns + 1] = "^" .. path_pattern(zsh) .. "[/\\]"
				end

				return matches_buffer_name(bufnr, patterns)
			end,
			priority = 3,
		},

		npm = {
			path = "url-open.parsers.npm",
			enabled = function(bufnr) return matches_buffer_name(bufnr, "package%.json$") end,
			priority = 4,
		},

		brew = {
			path = "url-open.parsers.brew",
			enabled = function(bufnr) return matches_buffer_name(bufnr, "Brewfile$") end,
			priority = 5,
		},

		cargo = {
			path = "url-open.parsers.cargo",
			enabled = function(bufnr) return matches_buffer_name(bufnr, "Cargo%.toml$") end,
			priority = 6,
		},

		rubygems = {
			path = "url-open.parsers.rubygems",
			enabled = function(bufnr)
				return matches_buffer_name(bufnr, { "Gemfile$", "gems%.rb$" })
			end,
			priority = 7,
		},

		docker = {
			path = "url-open.parsers.docker",
			enabled = function(bufnr)
				return matches_buffer_name(bufnr, { "Dockerfile$", "Containerfile$" })
			end,
			priority = 8,
		},

		pypi = {
			path = "url-open.parsers.pypi",
			enabled = function(bufnr)
				return matches_buffer_name(bufnr, { "requirements.*%.txt$", "pyproject%.toml$", "Pipfile$" })
			end,
			priority = 9,
		},

		go = {
			path = "url-open.parsers.go",
			enabled = function(bufnr) return matches_buffer_name(bufnr, "go%.mod$") end,
			priority = 10,
		},

		composer = {
			path = "url-open.parsers.composer",
			enabled = function(bufnr) return matches_buffer_name(bufnr, "composer%.json$") end,
			priority = 11,
		},

		nuget = {
			path = "url-open.parsers.nuget",
			enabled = function(bufnr)
				return matches_buffer_name(bufnr, { "%.csproj$", "%.fsproj$", "%.vbproj$", "packages%.config$" })
			end,
			priority = 12,
		},

		java = {
			path = "url-open.parsers.java",
			enabled = function(bufnr)
				return matches_buffer_name(bufnr, { "pom%.xml$", "build%.gradle$" })
			end,
			priority = 13,
		},

		kotlin = {
			path = "url-open.parsers.kotlin",
			enabled = function(bufnr)
				return matches_buffer_name(bufnr, { "build%.gradle%.kts$", "%.gradle%.kts$" })
			end,
			priority = 14,
		},

		nix = {
			path = "url-open.parsers.nix",
			enabled = function(bufnr)
				return matches_buffer_name(bufnr, { "%.nix$", "flake%.lock$" })
			end,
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

	if islist(base) or islist(user) then return user end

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
	if excluded.buftypes and list_contains(excluded.buftypes, api.nvim_get_option_value("buftype", { buf = bufnr })) then return true end
	if excluded.filetypes and list_contains(excluded.filetypes, api.nvim_get_option_value("filetype", { buf = bufnr })) then return true end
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
	if override == nil then return M.current end

	for key, value in pairs(override) do
		config[key] = merge(config[key], value)
	end

	return M.current
end

return M
