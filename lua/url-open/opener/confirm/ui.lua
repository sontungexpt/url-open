local vim = vim
local CONFIRM_NS = vim.api.nvim_create_namespace("url-open.confirm")

--- @class url-open.opener.confirm.ui
local M = {}

-- User-facing action keys (single source of truth for keymaps/footer).
local KEY_YES = "y"
local KEY_NO = "n"
local KEY_DEFAULT_APP = "O"

---@param prompt url-open.confirm.Prompt
---@param on_choice fun(choice: boolean|string)
---@return boolean|nil ok
---@return string|nil err
function M.open(prompt, on_choice)
    local api, fn = vim.api, vim.fn
    local max, min, floor, ceil = math.max, math.min, math.floor, math.ceil


    local Highlights = require("url-open.highlights")

    local body = vim.split(prompt.text, "\n", { plain = true })
    local columns, lines_total, cmdheight = vim.o.columns, vim.o.lines, vim.o.cmdheight
    local max_width = max(1, min(76, columns - 4))
    local longest, widths = 0, {}
    for i = 1, #body do
        local w = fn.strdisplaywidth(body[i])
        widths[i] = w
        if w > longest then longest = w end
    end

    local width = min(max_width, max(min(54, max_width), longest + 6))
    local text_width = max(1, width - 4)
    local lines, wrapped = { "" }, 0
    for i = 1, #body do
        wrapped = wrapped + max(1, ceil((widths[i] + 2) / text_width))
        lines[i + 1] = "  " .. body[i]
    end
    lines[#lines + 1] = ""

    local height = min(max(1, min(20, lines_total - cmdheight - 6)), wrapped + 2)
    local row = max(0, floor((lines_total - cmdheight - height - 2) / 2))
    local col = max(0, floor((columns - width - 2) / 2))
    local warning = prompt.warning == true
    local default_yes = prompt.default_yes == true

    local buf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)

    for i = 1, #body do
        local line, rendered = body[i], lines[i + 1]
        if line:sub(1, 9) == "Warning: " then
            api.nvim_buf_set_extmark(buf, CONFIRM_NS, i, 2, {
                end_col = #rendered,
                hl_group = Highlights.CONFIRM_WARNING,
                priority = 120
            })
        end
        local value = (line:sub(1, 6) == "Host: " and prompt.host) or (line:sub(1, 8) == "Target: " and prompt.target) or
            nil
        if value then
            local first, last = rendered:find(value, 1, true)
            if first then
                api.nvim_buf_set_extmark(buf, CONFIRM_NS, i, first - 1, {
                    end_col = last,
                    hl_group = Highlights.CONFIRM_LINK,
                    priority = 120
                })
            end
        end
    end
    local bopt = vim.bo[buf]
    bopt.buftype = "nofile"
    bopt.filetype = "url-open"
    bopt.bufhidden = "wipe"
    bopt.swapfile = false
    bopt.modifiable = false
    bopt.readonly = true

    local hl = Highlights.CONFIRM_FOOTER
    local footer = {
        { (default_yes and ("[" .. KEY_YES .. "]") or KEY_YES) .. " Yes",    hl },
        { "  ",                                                                  hl },
        { ((not default_yes) and ("[" .. KEY_NO .. "]") or KEY_NO) .. " No", hl },
    }

    if prompt.allow_os_open then
        footer[4] = { "  ", hl }
        footer[5] = { KEY_DEFAULT_APP .. " " .. (prompt.warning and "Default app (unsafe)" or "Default app"), hl }
    end

    api.nvim_exec_autocmds("User", {
        pattern = "UrlOpenConfirmStart",
        modeline = false,
        data = { buf = buf },
    })

    Highlights.ensure("confirm")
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
        title = { { prompt.title or "CONFIRM ACTION", warning and Highlights.CONFIRM_TITLE_WARNING or Highlights.CONFIRM_TITLE } },
        title_pos = "center",
        footer = footer,
        footer_pos = "center",
    })
    if not opened or win == 0 then
        if api.nvim_buf_is_valid(buf) then api.nvim_buf_delete(buf, { force = true }) end
        return nil, opened and "url-open could not create the confirmation window" or tostring(win)
    end

    local wopt = vim.wo[win]
    wopt.wrap, wopt.linebreak, wopt.breakindent = true, true, true
    wopt.number, wopt.relativenumber, wopt.cursorline, wopt.spell, wopt.list, wopt.foldenable = false, false, false,
        false, false, false
    wopt.signcolumn, wopt.foldcolumn, wopt.scrolloff = "no", "0", 1
    wopt.winhighlight = "Normal:NormalFloat,FloatBorder:"
        .. (warning and Highlights.CONFIRM_BORDER_WARNING or Highlights.CONFIRM_BORDER)
        .. ",FloatTitle:" .. (warning and Highlights.CONFIRM_TITLE_WARNING or Highlights.CONFIRM_TITLE)
        .. ",FloatFooter:" .. Highlights.CONFIRM_FOOTER


    local chosen
    local function choose(choice)
        if chosen then return end
        chosen = true
        if api.nvim_win_is_valid(win) then api.nvim_win_close(win, true) end
        if api.nvim_buf_is_valid(buf) then api.nvim_buf_delete(buf, { force = true }) end
        on_choice(choice)
    end

    api.nvim_create_autocmd("WinClosed", {
        pattern = tostring(win),
        once = true,
        callback = function() choose(false) end
    })

    local kopts = { buffer = buf, nowait = true, silent = true }
    local function no() choose(false) end
    local keymap_set = vim.keymap.set
    keymap_set("n", KEY_YES, function() choose(true) end, kopts)
    keymap_set("n", KEY_NO, no, kopts)
    keymap_set("n", "q", no, kopts)
    keymap_set("n", "<Esc>", no, kopts)
    keymap_set("n", "<C-c>", no, kopts)
    if prompt.allow_os_open then keymap_set("n", KEY_DEFAULT_APP, function() choose("os") end, kopts) end
    keymap_set("n", "<CR>", function() choose(default_yes) end, kopts)
    return true
end

return M
