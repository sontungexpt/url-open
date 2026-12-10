local vim = vim
local api = vim.api

local NAMESPACE = api.nvim_create_namespace("url-open-confirm")

-- User-facing action keys. These are the single source of truth for the
-- confirmation keymaps, footer labels, and inline instructions so the prompt
-- always shows the exact, case-sensitive key that is bound.
local KEY_YES = "y"
local KEY_NO = "n"
local KEY_DEFAULT_APP = "O"

---@param prompt url-open.confirm.Prompt
---@param on_choice fun(choice: boolean|string)
---@return nil
local function confirm(prompt, on_choice, printable)
	-- =========================================================================
	-- Layout
	-- =========================================================================

	local body = vim.split(prompt.text, "\n", { plain = true })
	local max_width = math.max(1, math.min(76, vim.o.columns - 4))
	local widths = {}
	local longest = 0

	for index, line in ipairs(body) do
		local line_width = vim.fn.strdisplaywidth(line)
		widths[index] = line_width
		longest = math.max(longest, line_width)
	end

	local width = math.min(max_width, math.max(math.min(54, max_width), longest + 6))
	local text_width = math.max(1, width - 4)

	local lines = { "" }
	local wrapped = 0

	for index, line in ipairs(body) do
		local display_width = widths[index] + 2
		wrapped = wrapped + math.max(1, math.ceil(display_width / text_width))
		lines[#lines + 1] = "  " .. line
	end

	lines[#lines + 1] = ""

	local height_limit = math.max(1, math.min(20, vim.o.lines - vim.o.cmdheight - 6))
	local height = math.min(height_limit, wrapped + 2)
	local row = math.max(0, math.floor((vim.o.lines - vim.o.cmdheight - height - 2) / 2))
	local col = math.max(0, math.floor((vim.o.columns - width - 2) / 2))

	local default_yes = prompt.default_yes
	local warning = prompt.warning == true

	local title = prompt.title or "CONFIRM ACTION"
	local title_hl = warning and "UrlOpenConfirmTitleWarning" or "UrlOpenConfirmTitle"
	local border_hl = warning and "UrlOpenConfirmBorderWarning" or "UrlOpenConfirmBorder"

	-- =========================================================================
	-- Buffer
	-- =========================================================================

	local buf = api.nvim_create_buf(false, true)

	vim.bo[buf].filetype = "url-open"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false

	api.nvim_buf_set_lines(buf, 0, -1, false, lines)

	local function mark(line, first, last, group)
		if first < last then
			api.nvim_buf_set_extmark(buf, NAMESPACE, line, first, {
				end_col = last,
				hl_group = group,
				priority = 120,
			})
		end
	end

	for index, line in ipairs(body) do
		local rendered = lines[index + 1]
		if line:sub(1, 9) == "Warning: " then
			mark(index, 2, #rendered, "UrlOpenConfirmWarning")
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
				mark(index, first - 1, last, "UrlOpenConfirmLink")
			end
		end
	end

	vim.bo[buf].modifiable = false
	vim.bo[buf].readonly = true

	-- =========================================================================
	-- Footer
	-- =========================================================================

	local footer = {}

	local function add_action(key, label, is_default)
		if #footer > 0 then
			footer[#footer + 1] = { "  ", "UrlOpenConfirmFooter" }
		end

		local display_key = is_default and ("[" .. key .. "]") or key
		footer[#footer + 1] = {
			display_key .. " " .. label,
			"UrlOpenConfirmFooter",
		}
	end

	add_action(KEY_YES, "Yes", default_yes)
	add_action(KEY_NO, "No", not default_yes)
	if prompt.unsafe_file then
		add_action(KEY_DEFAULT_APP, "Default app (unsafe)", false)
	end

	-- =========================================================================
	-- Window
	-- =========================================================================

	local opened, win = pcall(api.nvim_open_win, buf, true, {
		relative = "editor",
		row = row,
		col = col,
		width = width,
		height = height,
		style = "minimal",
		border = "rounded",
		focusable = true,
		zindex = 60,
		title = {
			{ title, title_hl },
		},
		title_pos = "center",
		footer = footer,
		footer_pos = "center",
	})

	if not opened or win == 0 then
		if api.nvim_buf_is_valid(buf) then
			api.nvim_buf_delete(buf, { force = true })
		end

		error(
			opened and "url-open could not create the confirmation window" or tostring(win),
			0
		)
	end

	vim.wo[win].wrap = true
	vim.wo[win].linebreak = true
	vim.wo[win].breakindent = true
	vim.wo[win].number = false
	vim.wo[win].relativenumber = false
	vim.wo[win].signcolumn = "no"
	vim.wo[win].foldcolumn = "0"
	vim.wo[win].cursorline = false
	vim.wo[win].spell = false
	vim.wo[win].list = false
	vim.wo[win].foldenable = false
	vim.wo[win].scrolloff = 1

	vim.wo[win].winhighlight = table.concat({
		"Normal:NormalFloat",
		"FloatBorder:" .. border_hl,
		"FloatTitle:" .. title_hl,
		"FloatFooter:UrlOpenConfirmFooter",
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

		if api.nvim_win_is_valid(win) then
			api.nvim_win_close(win, true)
		end

		if api.nvim_buf_is_valid(buf) then
			api.nvim_buf_delete(buf, { force = true })
		end

		on_choice(choice)
	end

	-- Closing the window without choosing always means rejection.
	api.nvim_create_autocmd("WinClosed", {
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

	local opts = {
		buffer = buf,
		nowait = true,
		silent = true,
	}

	local yes = function()
		choose(true)
	end

	local no = function()
		choose(false)
	end

	vim.keymap.set("n", KEY_YES, yes, opts)
	vim.keymap.set("n", KEY_NO, no, opts)
	vim.keymap.set("n", "q", no, opts)
	vim.keymap.set("n", "<Esc>", no, opts)
	vim.keymap.set("n", "<C-c>", no, opts)
	if prompt.unsafe_file then
		vim.keymap.set("n", KEY_DEFAULT_APP, function() choose("os") end, opts)
	end
	vim.keymap.set("n", "<CR>", function() choose(default_yes) end, opts)
end

return {
	confirm = confirm,
	KEY_YES = KEY_YES,
	KEY_NO = KEY_NO,
	KEY_DEFAULT_APP = KEY_DEFAULT_APP,
}
