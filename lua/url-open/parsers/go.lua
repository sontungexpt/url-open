--- Go module paths in go.mod require blocks and require lines.

local api = vim.api
local str_find = string.find

local GO_URL = "https://pkg.go.dev/"

local BLOCK_PATTERN = "^%s*()([%w%.%-_/!~+]+)%s+v[%w%.%-+]+"
local LINE_PATTERN = "^%s*require%s+()([%w%.%-_/!~+]+)%s+v[%w%.%-+]+"

local function in_require_block(bufnr, row)
	local in_block = false

	for current = 0, row - 1 do
		local line = api.nvim_buf_get_lines(bufnr, current, current + 1, false)[1] or ""
		if str_find(line, "^%s*require%s*%(%s*$") then in_block = true end
		if in_block and str_find(line, "^%s*%)") then in_block = false end
	end

	return in_block
end

local function links_for(pos, path)
	if not pos then return {} end
	return {
		{
			col_start = pos - 1,
			col_end = pos - 1 + #path,
			url = GO_URL .. path,
		},
	}
end

--- @type url-open.Parser
return {
	parse = function (_, line, bufnr, row)
		if in_require_block(bufnr, row) then
			local _, _, pos, path = str_find(line, BLOCK_PATTERN)
			return links_for(pos, path)
		end

		local _, _, pos, path = str_find(line, LINE_PATTERN)
		return links_for(pos, path)
	end,
}
