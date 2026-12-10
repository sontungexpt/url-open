--- Shared, lazy highlight definitions for url-open.
---
--- Requiring this module has no side effects. A section is defined only when
--- its feature first uses a built-in highlight group. One ColorScheme autocmd
--- restores only sections that have actually been activated.
--- Requires Neovim 0.11+.

local api = vim.api
local pairs = pairs

local M = {}

-- One low-saturation palette shared by the confirm UI and inline links.
-- These groups are intentionally independent of LSP, Treesitter, and
-- diagnostic highlight namespaces. `default = true` respects user overrides.
local PALETTE = {
    confirm = {
        UrlOpenConfirmBorder = { link = "FloatBorder" },
        UrlOpenConfirmBorderWarning = { fg = "#B58E5D" },
        UrlOpenConfirmTitle = { link = "FloatTitle" },
        UrlOpenConfirmTitleWarning = { fg = "#D8AD70", bg = "#24231F", bold = true },
        UrlOpenConfirmFooter = { link = "FloatFooter" },
        UrlOpenConfirmLink = { fg = "#91B5BF" },
        UrlOpenConfirmBanner = { fg = "#A6AAA0" },
        UrlOpenConfirmWarning = { fg = "#D8AD70", bold = true },
    },
    links = {
        UrlOpenLink = { underline = true },
        UrlOpenLinkActive = {
            fg = "#9DB6C8",
            sp = "#7893A8",
            ctermfg = 110,
            underline = true,
        },
    },
}

--- Loads the palette for a given section.
--- @param palette table<string, vim.api.keyset.highlight>
local function load_palette(palette)
    for name, colors in pairs(palette) do
        colors.default = true
        api.nvim_set_hl(0, name, colors)
    end
end

local active = {}
api.nvim_create_autocmd("ColorScheme", {
    group = api.nvim_create_augroup("url-open.colorscheme", { clear = true }),
    callback = function()
        for section in pairs(active) do
            load_palette(PALETTE[section])
        end
    end,
})

--- Activate one palette section. Repeated calls are effectively free.
---@param section "confirm"|"links"
function M.ensure(section)
    if active[section] then
        return
    end
    active[section] = true
    load_palette(PALETTE[section])
end


return M
