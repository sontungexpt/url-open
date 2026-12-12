local vim = vim

local Highlights = require("url-open.highlights")
Highlights.ensure("confirm")

local CONFIRM_NS = vim.api.nvim_create_namespace("url-open.confirm")

-- User-facing action keys. These are the single source of truth for the
-- confirmation keymaps, footer labels, and inline instructions so the prompt
-- always shows the exact, case-sensitive key that is bound.
local KEY_YES = "y"
local KEY_NO = "n"
local KEY_DEFAULT_APP = "O"

---@param prompt url-open.confirm.Prompt
---@param on_choice fun(choice: boolean|string)
---@return nil
local function confirm(prompt, on_choice)
	-- =========================================================================
	-- Layout
	-- =========================================================================

	local body = vim.split(prompt.text, "\n", { plain = true })
	local columns = vim.o.columns
	local lines_total = vim.o.lines
	local cmdheight = vim.o.cmdheight

	local max_width = math.max(1, math.min(76, columns - 4))
	local widths = {}
	local longest = 0

	for i = 1, #body do
		local w = vim.fn.strdisplaywidth(body[i])
		widths[i] = w
		if w > longest then
			longest = w
		end
	end

	local width = math.min(max_width, math.max(math.min(54, max_width), longest + 6))
	local text_width = math.max(1, width - 4)

	local lines = { "" }
	local wrapped = 0

	for i = 1, #body do
		wrapped = wrapped + math.max(1, math.ceil((widths[i] + 2) / text_width))
		lines[i + 1] = "  " .. body[i]
	end

	lines[#lines + 1] = ""

	local height_limit = math.max(1, math.min(20, lines_total - cmdheight - 6))
	local height = math.min(height_limit, wrapped + 2)
	local row = math.max(0, math.floor((lines_total - cmdheight - height - 2) / 2))
	local col = math.max(0, math.floor((columns - width - 2) / 2))

	local warning = prompt.warning == true
	local default_yes = prompt.default_yes == true
	local title = prompt.title or "CONFIRM ACTION"
	local title_hl = warning and Highlights.CONFIRM_TITLE_WARNING or Highlights.CONFIRM_TITLE
	local border_hl = warning and Highlights.CONFIRM_BORDER_WARNING or Highlights.CONFIRM_BORDER
	local footer_hl = Highlights.CONFIRM_FOOTER
	local link_hl = Highlights.CONFIRM_LINK
	local warning_hl = Highlights.CONFIRM_WARNING

	-- =========================================================================
	-- Buffer
	-- =========================================================================

	local buf = vim.api.nvim_create_buf(false, true)
	local bopt = vim.bo[buf]

	bopt.filetype = "url-open"
	bopt.bufhidden = "wipe"
	bopt.swapfile = false

	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)

	for i = 1, #body do
		local line = body[i]
		local rendered = lines[i + 1]

		if line:sub(1, 9) == "Warning: " then
			vim.api.nvim_buf_set_extmark(buf, CONFIRM_NS, i, 2, {
				end_col = #rendered,
				hl_group = warning_hl,
				priority = 120,
			})
		end

		local value
		if line:sub(1, 6) == "Host: " then
			value = prompt.host
		elseif line:sub(1, 8) == "Target: " then
			value = prompt.target
		end

		if value then
			local first, last = rendered:find(value, 1, true)
			if first then
				vim.api.nvim_buf_set_extmark(buf, CONFIRM_NS, i, first - 1, {
					end_col = last,
					hl_group = link_hl,
					priority = 120,
				})
			end
		end
	end

	bopt.modifiable = false
	bopt.readonly = true

	-- =========================================================================
	-- Footer
	-- =========================================================================

	local footer = {
		{ (default_yes and ("[" .. KEY_YES .. "]") or KEY_YES) .. " Yes", footer_hl },
		{ "  ", footer_hl },
		{ ((not default_yes) and ("[" .. KEY_NO .. "]") or KEY_NO) .. " No", footer_hl },
	}
	if prompt.unsafe_file then
		footer[#footer + 1] = { "  ", footer_hl }
		footer[#footer + 1] = { KEY_DEFAULT_APP .. " Default app (unsafe)", footer_hl }
	end

	-- =========================================================================
	-- Window
	-- =========================================================================

	local opened, win = pcall(vim.api.nvim_open_win, buf, true, {
		relative = "editor",
		row = row,
		col = col,
		width = width,
		height = height,
		style = "minimal",
		border = "rounded",
		focusable = true,
		zindex = 60,
		title = { { title, title_hl } },
		title_pos = "center",
		footer = footer,
		footer_pos = "center",
	})

	if not opened or win == 0 then
		if vim.api.nvim_buf_is_valid(buf) then
			vim.api.nvim_buf_delete(buf, { force = true })
		end

		error(opened and "url-open could not create the confirmation window" or tostring(win), 0)
	end

	local wopt = vim.wo[win]
	wopt.wrap = true
	wopt.linebreak = true
	wopt.breakindent = true
	wopt.number = false
	wopt.relativenumber = false
	wopt.signcolumn = "no"
	wopt.foldcolumn = "0"
	wopt.cursorline = false
	wopt.spell = false
	wopt.list = false
	wopt.foldenable = false
	wopt.scrolloff = 1
	wopt.winhighlight = table.concat({
		"Normal:NormalFloat",
		"FloatBorder:" .. border_hl,
		"FloatTitle:" .. title_hl,
		"FloatFooter:" .. footer_hl,
	}, ",")

	-- =========================================================================
	-- Choice handling
	-- =========================================================================

	local active = true

	local function choose(choice)
		if not active then
			return
		end

		active = false

		if vim.api.nvim_win_is_valid(win) then
			vim.api.nvim_win_close(win, true)
		end

		if vim.api.nvim_buf_is_valid(buf) then
			vim.api.nvim_buf_delete(buf, { force = true })
		end

		on_choice(choice)
	end

	-- Closing the window without choosing always means rejection.
	vim.api.nvim_create_autocmd("WinClosed", {
		pattern = tostring(win),
		once = true,
		callback = function()
			if active then
				active = false
				on_choice(false)
			end
		end,
	})

	-- =========================================================================
	-- Keymaps
	-- =========================================================================

	local keymap_opts = {
		buffer = buf,
		nowait = true,
		silent = true,
	}

	local function yes()
		choose(true)
	end

	local function no()
		choose(false)
	end

	local keymap = vim.keymap.set
	keymap("n", KEY_YES, yes, keymap_opts)
	keymap("n", KEY_NO, no, keymap_opts)
	keymap("n", "q", no, keymap_opts)
	keymap("n", "<Esc>", no, keymap_opts)
	keymap("n", "<C-c>", no, keymap_opts)
	if prompt.unsafe_file then
		keymap("n", KEY_DEFAULT_APP, function()
			choose("os")
		end, keymap_opts)
	end
	keymap("n", "<CR>", function()
		choose(default_yes)
	end, keymap_opts)
end

return {
	confirm = confirm,
	KEY_YES = KEY_YES,
	KEY_NO = KEY_NO,
	KEY_DEFAULT_APP = KEY_DEFAULT_APP,
}
