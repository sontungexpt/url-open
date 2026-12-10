
--- System opener: opens with the OS handler via async vim.system.

local vim = vim
local type = type

---@class url-open.opener.SystemOpts
---@field cmd? string[] Custom system command argv.
---@field raw? boolean When true, use `cmd` as-is (do not append target).

local M = {}

--- Open a URL or local path with the system handler.
---@param path any
---@param opts? url-open.opener.SystemOpts
---@param on_done fun(ok: boolean, result: string)
---@overload fun(path: any, on_done: fun(ok: boolean, result: string))
function M.open(path, opts, on_done)
	if type(opts) == "function" then
		on_done = opts
		opts = nil
	end

	if type(path) ~= "string" or path == "" then
		error("url-open: path must be a non-empty string", 2)
	end

	local is_uri = path:match("%w+:") ~= nil
	if not is_uri then
		path = vim.fs.normalize(path)
	end

	local cmd = opts and opts.cmd
	if cmd then
		--- @cast opts table
		if not opts.raw then
			cmd = vim.list_extend(vim.deepcopy(cmd), { path })
		end
	else
		local open_cmd, err = vim.ui._get_open_cmd()
		if not open_cmd then
			on_done(false, err or "no system opener found")
			return
		end
		cmd = vim.list_extend(open_cmd, { path })
	end

	vim.system(cmd, { text = true, detach = true }, function(obj)
		vim.schedule(function()
			if obj.code == 0 and (obj.signal or 0) == 0 then
				on_done(true, "success")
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
