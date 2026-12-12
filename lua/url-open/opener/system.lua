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
---@field is_uri? boolean Whether the input is a URI; nil enables automatic detection.
---@field buffer? false|url-open.opener.SystemOpts.Buffer Open local files in Neovim; false or nil uses the OS handler.

---Open a URL or local path with the system handler.
---@param path string
---@param opts? url-open.opener.SystemOpts
---@param on_done fun(ok: boolean, result: string)
---@overload fun(path: any, on_done: fun(ok: boolean, result: string))
function M.open(path, opts, on_done)
    vim.validate("path", path, "string")

    if type(opts) == "function" then
        on_done = opts
        opts = nil
    end

    opts = opts or {}

    local is_uri = opts.is_uri
    if is_uri == nil then is_uri = vim.uri.parse(path) ~= nil end

    if not is_uri then path = vim.fs.normalize(path) end

    local buffer_opts = opts.buffer

    if buffer_opts and not is_uri then
        vim.schedule(function()
            local buf = vim.fn.bufadd(path)

            if buf == 0 then
                on_done(false, "could not prepare buffer for " .. path)
                return
            end

            if vim.bo[buf].buftype ~= "" then
                on_done(false, "buffer is already associated with a special buffer")
                return
            end
            vim.bo[buf].buflisted = true
            vim.bo[buf].binary = buffer_opts.binary or false

            if buffer_opts.readonly then
                vim.bo[buf].readonly = true
                vim.bo[buf].modifiable = false
            end

            -- Use Neovim's normal file reader, then display the named buffer in a split.
            vim.bo[buf].modeline = false
            local old_modelines, old_exrc = vim.o.modelines, vim.o.exrc
            vim.o.modelines, vim.o.exrc = 0, false

            vim.fn.bufload(buf)
            if buffer_opts.split then
                vim.api.nvim_open_win(buf, true, { split = buffer_opts.split })
            else
                vim.api.nvim_set_current_buf(buf)
            end

            vim.o.modelines, vim.o.exrc = old_modelines, old_exrc

            on_done(true, "opened file" .. path)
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
            on_done(false, err or "no system opener found")
            return
        end
        cmd = vim.list_slice(open_cmd)
        table.insert(cmd, path)
    end

    vim.system(cmd, { text = true, detach = true }, function(obj)
        vim.schedule(function()
            if obj.code == 0 and (obj.signal or 0) == 0 then
                on_done(true, "Open " .. path .. "successfully")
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
