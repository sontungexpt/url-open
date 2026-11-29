--- Entry point for url-open.
---
--- Nothing is loaded until setup or one of the public helpers is called. This
--- mirrors witch-colors and keeps startup cost close to zero. No commands or
--- mappings are registered by default.

local UrlOpen = {}

--- Setup the plugin.
---
--- @param opts? url-open.Options
function UrlOpen.setup(opts)
	if opts then
		require("url-open.config").override(opts)
	end
	require("url-open.core").enable_highlighting()
end

--- Open the URL chosen by the cursor.
function UrlOpen.open_url_under_cursor()
	require("url-open.core").open_url_under_cursor()
end

--- Enable automatic URL highlighting.
function UrlOpen.enable_highlighting()
	require("url-open.core").enable_highlighting()
end

--- Disable automatic URL highlighting and clear extmarks.
function UrlOpen.disable_highlighting()
	require("url-open.core").disable_highlighting()
end

return UrlOpen
