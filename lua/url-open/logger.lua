local Logger = {}

local levels = vim.log.levels
local notify = vim.notify
local schedule = vim.schedule

function Logger.info(message, opts)
	schedule(function()
		notify(message, levels.INFO, opts or { title = "url-open" })
	end)
end

function Logger.warn(message, opts)
	schedule(function()
		notify(message, levels.WARN, opts or { title = "url-open" })
	end)
end

function Logger.error(message, opts)
	schedule(function()
		notify(message, levels.ERROR, opts or { title = "url-open" })
	end)
end

return Logger
