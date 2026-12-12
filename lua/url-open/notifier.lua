local Notifier = {}

local levels = vim.log.levels
local notify = vim.notify
local schedule = vim.schedule

function Notifier.info(message, opts)
	schedule(function()
		notify(message, levels.INFO, opts or { title = "url-open" })
	end)
end

function Notifier.warn(message, opts)
	schedule(function()
		notify(message, levels.WARN, opts or { title = "url-open" })
	end)
end

function Notifier.error(message, opts)
	schedule(function()
		notify(message, levels.ERROR, opts or { title = "url-open" })
	end)
end

return Notifier
