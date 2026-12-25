--- Shared highlight names/definitions for url-open.
--- Accessing a known highlight group name defines it lazily and returns it.
--- All groups are re-applied on ColorScheme.

local api = vim.api

---@type table<string, vim.api.keyset.highlight>
local defs = {
	UrlOpenLink = { underline = true },
	UrlOpenLinkActive = { fg = "#9DB6C8", sp = "#7893A8", ctermfg = 110, underline = true },

	UrlOpenConfirmBorder = { link = "FloatBorder" },
	UrlOpenConfirmBorderWarning = { fg = "#B58E5D" },
	UrlOpenConfirmTitle = { link = "FloatTitle" },
	UrlOpenConfirmTitleWarning = { fg = "#D8AD70", bold = true },
	UrlOpenConfirmFooter = { link = "FloatFooter" },
	UrlOpenConfirmLink = { fg = "#91B5BF" },
	UrlOpenConfirmWarning = { fg = "#D8AD70" },
}

local theme_load_triggered = false

---@class url-open.Highlights
---@field UrlOpenLink string
---@field UrlOpenLinkActive string
---@field UrlOpenConfirmBorder string
---@field UrlOpenConfirmBorderWarning string
---@field UrlOpenConfirmTitle string
---@field UrlOpenConfirmTitleWarning string
---@field UrlOpenConfirmFooter string
---@field UrlOpenConfirmLink string
---@field UrlOpenConfirmWarning string
return setmetatable({}, {
	__index = function(t, name)
		local spec = defs[name]
		if not spec then return nil end

		spec.default = true
		api.nvim_set_hl(0, name, spec)

		if not theme_load_triggered then
			theme_load_triggered = true
			api.nvim_create_autocmd("ColorScheme", {
				callback = function()
					for _, n in pairs(t) do
						api.nvim_set_hl(0, n, defs[n])
					end
				end,
			})
			api.nvim_exec_autocmds("User", { pattern = "UrlOpenThemeLoad", modeline = false })
		end
		t[name] = name
		return name
	end,
})
