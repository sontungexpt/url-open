--- Shared, lazy highlight definitions for url-open.
---
--- Requiring this module has no side effects. A section is defined only when
--- its feature first uses a built-in highlight group. One ColorScheme autocmd
--- restores only sections that have actually been activated.
--- Requires Neovim 0.11+.

local api = vim.api
local pairs = pairs

local M = {}

-- ============================================================================
-- Group names (single source of truth)
-- ============================================================================

M.LINK = "UrlOpenLink"
M.LINK_ACTIVE = "UrlOpenLinkActive"

M.CONFIRM_BORDER = "UrlOpenConfirmBorder"
M.CONFIRM_BORDER_WARNING = "UrlOpenConfirmBorderWarning"
M.CONFIRM_TITLE = "UrlOpenConfirmTitle"
M.CONFIRM_TITLE_WARNING = "UrlOpenConfirmTitleWarning"
M.CONFIRM_FOOTER = "UrlOpenConfirmFooter"
M.CONFIRM_LINK = "UrlOpenConfirmLink"
M.CONFIRM_WARNING = "UrlOpenConfirmWarning"

-- ============================================================================
-- Palette
-- ============================================================================

-- One low-saturation palette shared by the confirm UI and inline links.
-- These groups are intentionally independent of LSP, Treesitter, and
-- diagnostic highlight namespaces. `default = true` (applied in `define`)
-- respects user overrides.
--- @type table<string, table<string, vim.api.keyset.highlight>>
local PALETTE = {
    confirm = {
        [M.CONFIRM_BORDER] = { link = "FloatBorder" },
        [M.CONFIRM_BORDER_WARNING] = { fg = "#B58E5D" },
        [M.CONFIRM_TITLE] = { link = "FloatTitle" },
        [M.CONFIRM_TITLE_WARNING] = { fg = "#D8AD70", bg = "#24231F", bold = true },
        [M.CONFIRM_FOOTER] = { link = "FloatFooter" },
        [M.CONFIRM_LINK] = { fg = "#91B5BF" },
        [M.CONFIRM_WARNING] = { fg = "#D8AD70", bold = true },
    },
    links = {
        [M.LINK] = { underline = true },
        [M.LINK_ACTIVE] = {
            fg = "#9DB6C8",
            sp = "#7893A8",
            ctermfg = 110,
            underline = true,
        },
    },
}

-- ============================================================================
-- Internals
-- ============================================================================


--- Define every group of a section without mutating the palette.
--- @param section string
local function define(section)
    for name, spec in pairs(PALETTE[section]) do
        spec.default = true
        api.nvim_set_hl(0, name, spec)
    end
end

--- Sections that have been activated so far.
--- @type table<string, true>
local active = {}

api.nvim_create_autocmd("ColorScheme", {
    group = api.nvim_create_augroup("url-open.colorscheme", { clear = true }),
    callback = function()
        for section in pairs(active) do
            define(section)
        end
    end,
})

-- ============================================================================
-- Public API
-- ============================================================================

--- Activate one palette section. Repeated calls are effectively free.
--- @param section "confirm"|"links"
function M.ensure(section)
    if active[section] then return end
    active[section] = true
    define(section)
end

return M
