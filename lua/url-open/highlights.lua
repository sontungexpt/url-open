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
        UrlOpenUINormal = { fg = "#D6D1C7", bg = "#24231F" },
        UrlOpenUIBorder = { fg = "#5B584F" },
        UrlOpenUIBorderInfo = { fg = "#758F91" },
        UrlOpenUIBorderWarning = { fg = "#B58E5D" },
        UrlOpenUITitle = { fg = "#D6D1C7", bg = "#24231F", bold = true },
        UrlOpenUITitleInfo = { fg = "#A9C0C0", bg = "#24231F", bold = true },
        UrlOpenUITitleWarning = { fg = "#D8AD70", bg = "#24231F", bold = true },
        UrlOpenUILabel = { fg = "#A9A49A", bold = true },
        UrlOpenUIInfo = { fg = "#BBC5C0" },
        UrlOpenUIWarning = { fg = "#D8AD70" },
        UrlOpenUIUrl = { fg = "#91B5BF", underline = true },
        UrlOpenUIPath = { fg = "#B0BE9A" },
        UrlOpenUIKeyYes = { fg = "#B9CBA3", bg = "#343B30", bold = true },
        UrlOpenUIKeyNo = { fg = "#D09A91", bg = "#3C302E", bold = true },
        UrlOpenUIKeyCancel = { fg = "#D1B18A", bg = "#393329", bold = true },
        UrlOpenUIKeyDefault = { fg = "#B7AED0", bg = "#34313E", bold = true },
        UrlOpenUIFooter = { fg = "#9D998F" },
        UrlOpenUIBanner = { fg = "#A6AAA0" },
        UrlOpenUIBannerWarning = { fg = "#D8AD70", bold = true },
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
