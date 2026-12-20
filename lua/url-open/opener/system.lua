local vim = vim
local type = type

local M = {}

---@class url-open.opener.SystemOpts.Buffer
---@field split? "above"|"below"|"left"|"right" Open in a new window.
---@field readonly? boolean Open the buffer as read-only.
---@field binary? boolean Treat the file as a binary file.

---@class url-open.opener.SystemOpts
---@field cmd? string[] Custom system command argv.
---@field raw_cmd? boolean When true, use `cmd` as-is (do not append target).
---@field kind? "url"|"path" Target kind; nil enables automatic detection.
---@field buffer? false|url-open.opener.SystemOpts.Buffer Open local files in Neovim; false or nil uses the OS handler.

---Open a URL or local path with the system handler.
---@param path string
---@param opts? url-open.opener.SystemOpts
---@param on_done fun(ok: boolean, msg: string)
---@overload fun(path: any, on_done: fun(ok: boolean, msg: string))
function M.open(path, opts, on_done)
    vim.validate("path", path, "string")

    if type(opts) == "function" then
        on_done = opts
        opts = nil
    end

    opts = opts or {}

    local kind = opts.kind
    if kind == nil then kind = vim.uri.parse(path) ~= nil and "url" or "path" end

    if kind == "path" then path = vim.fs.normalize(path) end

    local buffer_opts = opts.buffer

    if buffer_opts and kind == "path" then
        vim.schedule(function()
            local buf = vim.fn.bufadd(path)

            if buf == 0 then
                on_done(false, "Could not prepare buffer for file: " .. path)
                return
            end

            if vim.bo[buf].buftype ~= "" then
                on_done(false, "Buffer is already associated with a special buffer: " .. path)
                return
            end

            vim.bo[buf].buflisted = true
            vim.bo[buf].binary = buffer_opts.binary or false

            if buffer_opts.readonly then
                vim.bo[buf].readonly = true
                vim.bo[buf].modifiable = false
            end

            -- Still allow modelines to be evaluated, but prevent expression-based options from being accepted.
            -- So the file can set some option like: vim: set tabstop=2 shiftwidth=2 expandtab:
            local old_modelineexpr, old_exrc = vim.o.modelineexpr, vim.o.exrc
            vim.o.modelineexpr, vim.o.exrc = false, false
            local ok, err = pcall(function()
                vim.fn.bufload(buf)
                if buffer_opts.split then
                    local win_id = vim.api.nvim_open_win(buf, true, { split = buffer_opts.split })
                    if win_id == 0 then
                        error("Could not open window for file: " .. path)
                    end
                else
                    vim.api.nvim_set_current_buf(buf)
                end
            end)

            vim.o.modelineexpr, vim.o.exrc = old_modelineexpr, old_exrc

            if not ok then
                on_done(false, tostring(err):gsub("^.-:%d+: ", ""))
                return
            end

            on_done(true, "Opened file: " .. path)
        end)

        return
    end

    local cmd = opts.cmd

    if cmd then
        if not opts.raw_cmd then
            cmd = vim.list_slice(cmd)
            table.insert(cmd, path)
        end
    else
        local open_cmd, err = vim.ui._get_open_cmd()
        if not open_cmd then
            on_done(false, err or "No system opener found")
            return
        end
        cmd = vim.list_slice(open_cmd)
        table.insert(cmd, path)
    end

    vim.system(cmd, { text = true, detach = true }, function(obj)
        vim.schedule(function()
            if obj.code == 0 and (obj.signal or 0) == 0 then
                on_done(true, "Opened: " .. path)
                return
            end

            local msg = vim.trim(obj.stderr or "")
            if msg == "" then msg = vim.trim(obj.stdout or "") end
            if msg == "" then
                msg = (obj.signal or 0) ~= 0 and ("signal " .. obj.signal) or ("exit code " .. obj.code)
            end

            on_done(false, msg)
        end)
    end)
end

return M
