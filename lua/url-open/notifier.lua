local Notifier = {}

local levels = vim.log.levels
local notify = vim.notify
local schedule = vim.schedule

--- Notify the user of an info message.
---@param message string
---@param opts table|nil
function Notifier.info(message, opts)
	schedule(function()
		notify(message, levels.INFO, opts or { title = "url-open" })
	end)
end

--- Notify the user of a warning message.
---@param message string
---@param opts table|nil
function Notifier.warn(message, opts)
	schedule(function()
		notify(message, levels.WARN, opts or { title = "url-open" })
	end)
end

--- Notify the user of an error message.
---@param message string
---@param opts table|nil
function Notifier.error(message, opts)
	schedule(function()
		notify(message, levels.ERROR, opts or { title = "url-open" })
	end)
end

return Notifier
