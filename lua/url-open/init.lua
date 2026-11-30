local UrlOpen = {}

--- Setup the plugin.
---
--- @param opts? url-open.Options
function UrlOpen.setup(opts)
	if opts then
		require("url-open.config").override(opts)
	end

	local cfg = require("url-open.config").current
	if cfg.native_mapping then
		vim.keymap.set("n", "gx", function()
			require("url-open.core").open_url_under_cursor()
		end, { desc = "Open URL under cursor" })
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
