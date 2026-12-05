--- Shared, lazy highlight definitions for url-open.
---
--- Requiring this module has no side effects. A section is defined only when
--- its feature first uses a built-in highlight group. One ColorScheme autocmd
--- restores only sections that have actually been activated.
--- Requires Neovim 0.11+.

local api = vim.api
local pairs = pairs

local M = {}

-- One low-saturation palette shared by the opener UI and inline links.
-- These groups are intentionally independent of LSP, Treesitter, and
-- diagnostic highlight namespaces. `default = true` respects user overrides.
local PALETTE = {
    opener = {
        UrlOpenFloat = { link = "NormalFloat" },
        UrlOpenFloatBorder = { link = "FloatBorder" },
        UrlOpenFloatBorderInfo = { fg = "#758F91" },
        UrlOpenFloatBorderWarning = { fg = "#B58E5D" },
        UrlOpenFloatTitle = { link = "FloatTitle" },
        UrlOpenFloatTitleInfo = { fg = "#A9C0C0", bg = "#24231F", bold = true },
        UrlOpenFloatTitleWarning = { fg = "#D8AD70", bg = "#24231F", bold = true },
        UrlOpenFloatLabel = { fg = "#A9A49A", bold = true },
        UrlOpenFloatInfo = { fg = "#BBC5C0" },
        UrlOpenFloatWarning = { fg = "#D8AD70" },
        UrlOpenFloatUrl = { fg = "#91B5BF", underline = true },
        UrlOpenFloatPath = { fg = "#B0BE9A" },
        UrlOpenFloatFooter = { link = "FloatFooter" },
        UrlOpenFloatBanner = { fg = "#A6AAA0" },
        UrlOpenFloatBannerWarning = { fg = "#D8AD70", bold = true },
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

local active = {}
api.nvim_create_autocmd("ColorScheme", {
    group = api.nvim_create_augroup("url-open.highlights", { clear = true }),
    callback = function()
        for section in pairs(active) do
            for name, colors in pairs(PALETTE[section]) do
                colors.default = true
                api.nvim_set_hl(0, name, colors)
            end
        end
    end,
})

--- Activate one palette section. Repeated calls are effectively free.
---@param section "opener"|"links"
function M.ensure(section)
    if active[section] then
        return
    end
    active[section] = true

    for name, colors in pairs(PALETTE[section]) do
        colors.default = true
        api.nvim_set_hl(0, name, colors)
    end
end


return M
