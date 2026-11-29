--- Cargo dependency names in Cargo.toml.

local api = vim.api
local str_find = string.find

local shared = require("url-open.parsers.shared.util")
local trim_punctuation = shared.trim_trailing_punctuation
local make_decoration = shared.make_decoration

local CRATE_URL = "https://crates.io/crates/"

local KEY_PATTERN = "^%s*()([%w%-_]+)%s*="
local SECTION_PATTERN = "^%s*%[([^%]]+)%]"

--- Only keys under a `dependencies` section are crate names.
local function in_deps(bufnr, row)
	for current = row, 0, -1 do
		local line = api.nvim_buf_get_lines(bufnr, current, current + 1, false)[1] or ""
		local section = line:match(SECTION_PATTERN)
		if section then return section:match("dependencies$") ~= nil end
	end
	return false
end

--- @type url-open.Parser
return {
	parse = function (_, line, bufnr, row)
		if not in_deps(bufnr, row) then return {} end

		local _, _, pos, raw = str_find(line, KEY_PATTERN)
		if not pos then return {} end

		local name = trim_punctuation(raw)
		local match = { col_start = 0, value = line, pattern = KEY_PATTERN }
		local decor = make_decoration(match, name, pos - 1, CRATE_URL .. name)
		if not decor then return {} end
		return { decor }
	end,
}
