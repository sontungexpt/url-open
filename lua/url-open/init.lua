local api = vim.api

local Config = require("url-open.config")
local config = Config.current

local M = {}

--- @param bufnr? integer 0 for current buffer, nil for all buffers
--- @see url-open.decorator.enable
function M.enable_highlighting(bufnr)
    require("url-open.decorator").enable(bufnr)
end

--- @see url-open.decorator.disable
--- @param bufnr? integer 0 for current buffer, nil for all buffers
function M.disable_highlighting(bufnr)
    require("url-open.decorator").disable(bufnr)
end

--- Re-scan visible rows in a window.
---@param win integer 0 or nil for current window
function M.refresh_highlighting(win)
    require("url-open.decorator").refresh(win)
end

--- Mark buffer rows for invalidating highlight.
---@param bufnr integer 0 or nil for current buffer
---@param first_row? integer 0-based inclusive (default 0)
---@param last_row? integer|number 0-based exclusive (default: end of buffer)
function M.invalidate_highlighting(bufnr, first_row, last_row)
    require("url-open.decorator").invalidate(bufnr, first_row, last_row)
end

--- Invalidates scanner cache and refreshes highlights when enabled.
--- Useful for async providers after updating cached data.
---@param bufnr integer 0 or nil for current buffer
---@param first_row? integer 0-based inclusive (default 0)
---@param last_row? integer|number 0-based exclusive (default: end of buffer)
function M.invalidate(bufnr, first_row, last_row)
    require("url-open.scanner").invalidate(bufnr)
    require("url-open.decorator").invalidate(bufnr, first_row, last_row)
end

--- Open the URL chosen by the cursor position.
--- @param opts? { exact_cursor_match?: boolean, notify_missing?: boolean }
function M.open_url_under_cursor(opts)
    local win = api.nvim_get_current_win()
    local bufnr = api.nvim_win_get_buf(win)

    if not api.nvim_buf_is_loaded(bufnr) or Config.is_excluded(bufnr) then
        return
    end
    local Scanner = require("url-open.scanner")
    local Notifier = require("url-open.notifier")

    local pos = api.nvim_win_get_cursor(win)
    local exact = opts and opts.exact_cursor_match
    local link = Scanner.link_at(bufnr, pos[1] - 1, pos[2], exact)
    local target = link and link.target
    local kind = link and link.kind

    if not target then
        if not (opts and opts.notify_missing == false) then
            Notifier.warn("No link found under cursor")
        end
        return
    end

    local cmd = config.cmd
    local opts = { cmd = cmd, raw_cmd = false, kind = kind }
    if type(cmd) == "function" then
        opts.cmd, opts.raw_cmd = cmd(target)
    end

    local confirm = config.confirm
    if not confirm or confirm.enabled == false then
        require("url-open.opener.system").open(target, opts, function(ok, msg)
            if ok then
                Notifier.info("Opened: " .. target)
            else
                Notifier.error(msg)
            end
        end)
    else
        require("url-open.opener.confirm").open(target, opts, function(status, msg)
            if status == "ok" then
                Notifier.info(msg)
            elseif status == "error" then
                Notifier.error(msg)
            end
        end)
    end
end

--- @param opts? url-open.Options
function M.setup(opts)
    if opts and next(opts) then Config.override(opts) end

    if config.native_mapping then
        vim.keymap.set("n", "gx", M.open_url_under_cursor, {
            desc = "Open Link under cursor",
        })

        vim.keymap.set("n", "<C-LeftMouse>", "<LeftMouse><Cmd>lua require('url-open').open_url_under_cursor({ exact_cursor_match = true, notify_missing = false })<CR>", {
            silent = true,
            desc = "Open link (Ctrl+click)",
        })
    end

    if config.highlight then
        vim.schedule(M.enable_highlighting)
    end
end

return M
