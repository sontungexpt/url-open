local pairs = pairs
local api = vim.api

local nvim_set_hl = api.nvim_set_hl
local nvim_buf_set_extmark = api.nvim_buf_set_extmark
local nvim_buf_clear_namespace = api.nvim_buf_clear_namespace

local BUILTIN_HIGHLIGHT_GROUPS = {
	UrlOpenNormal = { underline = true, default = true },
	UrlOpenActive = { fg = "#0ff0f0", underline = true, default = true },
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

local M = {}

--- Clear viewport decorations in a buffer range.
---
--- @param bufnr integer
--- @param namespace integer
--- @param start_row? integer 0-based inclusive
--- @param end_row? integer 0-based exclusive
function M.clear(bufnr, namespace, start_row, end_row)
	if not api.nvim_buf_is_valid(bufnr) then return end
	nvim_buf_clear_namespace(bufnr, namespace, start_row or 0, end_row or -1)
end

--- Render one viewport decoration.
---
--- A missing `hl_group` disables the highlight.
---
--- @param bufnr integer
--- @param namespace integer
--- @param decoration url-open.Decoration
function M.render(bufnr, namespace, decoration)
	local hl_group = decoration.hl_group
	if not hl_group then return end

	nvim_buf_set_extmark(bufnr, namespace, decoration.row, decoration.col_start, {
		end_col = decoration.col_end,
		hl_group = hl_group,
		strict = false,
	})
end

--- Render many viewport decorations.
---
--- @param bufnr integer
--- @param namespace integer
--- @param decorations url-open.Decoration[]
function M.render_many(bufnr, namespace, decorations)
	for index = 1, #decorations do
		M.render(bufnr, namespace, decorations[index])
	end
end

return M
