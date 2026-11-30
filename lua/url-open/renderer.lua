local pairs = pairs
local api = vim.api


local nvim_set_hl = api.nvim_set_hl
local nvim_buf_set_extmark = api.nvim_buf_set_extmark
local nvim_buf_clear_namespace = api.nvim_buf_clear_namespace

--- @class url-open.Renderer
local M = {}

--- @type table<string, vim.api.keyset.highlight>
local BUILTIN_HIGHLIGHT_GROUPS = {
    UrlOpenLink = { underline = true, default = true },
    UrlOpenLinkActive = {
        fg = "#9DB6C8",
        sp = "#7893A8",
        ctermfg = 110,
        underline = true,
        default = true,
    },
}

--- Define a built-in highlight group the first time rendering needs it.
local function define_builtin_group()
    for name, attrs in pairs(BUILTIN_HIGHLIGHT_GROUPS) do
        nvim_set_hl(0, name, attrs)
    end
end

define_builtin_group()

api.nvim_create_autocmd("ColorScheme", {
    group = api.nvim_create_augroup("__url-open-renderer__", { clear = true }),
    callback = define_builtin_group,
})


--- Clear viewport links in a buffer range.
---
--- @param bufnr integer
--- @param namespace integer
--- @param start_row? integer 0-based inclusive
--- @param end_row? integer 0-based exclusive
function M.clear(bufnr, namespace, start_row, end_row)
    if not api.nvim_buf_is_valid(bufnr) then return end
    nvim_buf_clear_namespace(bufnr, namespace, start_row or 0, end_row or -1)
end

--- Render one viewport link.
---
--- `default_hl_group` is used when the link does not set its own `hl_group`.
--- A missing final group disables the highlight.
---
--- @param bufnr integer
--- @param namespace integer
--- @param link url-open.Link
--- @param default_hl_group? string
function M.render(bufnr, namespace, link, default_hl_group)
    local hl_group = link.hl_group or default_hl_group
    if not hl_group then return end

    nvim_buf_set_extmark(bufnr, namespace, link.row, link.col_start, {
        end_col = link.col_end,
        hl_group = hl_group,
        strict = false,
    })
end

--- Render many viewport links.
---
--- @param bufnr integer
--- @param namespace integer
--- @param links url-open.Link[]
--- @param default_hl_group? string
function M.render_many(bufnr, namespace, links, default_hl_group)
    for index = 1, #links do
        M.render(bufnr, namespace, links[index], default_hl_group)
    end
end

return M
