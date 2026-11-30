--- Python package names in requirements files, pyproject.toml, and Pipfile.

local api = vim.api
local str_find, str_sub = string.find, string.sub

local PYPI_URL = "https://pypi.org/project/"

local REQ_PATTERN = "^%s*()([%w][%w%-_%.]*)%s*[~<>=!;%[@]"
local REQ_END_PATTERN = "^%s*()([%w][%w%-_%.]*)%s*$"
local KEY_PATTERN = "^%s*()([%w][%w%-_%.]*)%s*="
local QUOTED_PATTERN = "[\"']()([%w][%w%-_%.]*)[~<>=!;%[@%s\"]"
local SECTION_PATTERN = "^%s*%[([^%]]+)%]"
local ARRAY_PATTERN = "dependencies%s*=%s*%["

local SKIP = {
	python = true,
	Python = true,
	python_version = true,
	Python_version = true,
}

local function file_kind(bufnr)
	local name = api.nvim_buf_get_name(bufnr)
	if str_find(name, "requirements.*%.txt$") then return "requirements" end
	if str_find(name, "pyproject%.toml$") then return "toml" end
	if str_find(name, "Pipfile$") then return "pipfile" end
end

local function section_at(bufnr, row)
	for current = row, 0, -1 do
		local line = api.nvim_buf_get_lines(bufnr, current, current + 1, false)[1] or ""
		local section = line:match(SECTION_PATTERN)
		if section then return section end
	end
end

local function dependency_section(section)
	if not section then return false end
	if section == "packages" or section == "dev-packages" then return true end
	return str_find(section, "dependencies", 1, true) ~= nil
end

local function in_array(bufnr, row)
	local active, depth = false, 0

	for current = 0, row - 1 do
		local line = api.nvim_buf_get_lines(bufnr, current, current + 1, false)[1] or ""

		if not active and str_find(line, ARRAY_PATTERN) then
			active, depth = true, 1
			local open = str_find(line, "[", 1, true)
			line = str_sub(line, open + 1)
		end

		if active then
			local quote
			for index = 1, #line do
				local byte = str_sub(line, index, index)
				if quote then
					if byte == quote then quote = nil end
				elseif byte == '"' or byte == "'" then
					quote = byte
				elseif byte == "[" then
					depth = depth + 1
				elseif byte == "]" then
					depth = depth - 1
					if depth <= 0 then active = false break end
				end
			end
		end
	end

	return active
end

local function add_link(links, count, pos, name)
	if not pos or name == "" or SKIP[name] then return count end
	count = count + 1
	links[count] = {
		col_start = pos - 1,
		col_end = pos - 1 + #name,
		url = PYPI_URL .. name .. "/",
	}
	return count
end

--- @type url-open.Parser
return {
	parse = function (_, line, bufnr, row)
		local kind = file_kind(bufnr)
		if not kind then return {} end

		local links, count = {}, 0

		if kind == "requirements" then
			local _, _, pos, name = str_find(line, REQ_PATTERN)
			if not pos then
				_, _, pos, name = str_find(line, REQ_END_PATTERN)
			end
			count = add_link(links, count, pos, name)
			return links
		end

		if dependency_section(section_at(bufnr, row)) then
			local _, _, pos, name = str_find(line, KEY_PATTERN)
			count = add_link(links, count, pos, name)
		end

		if kind == "toml" and (str_find(line, ARRAY_PATTERN) or in_array(bufnr, row)) then
			local init = 1
			while true do
				local start_pos, end_pos, pos, name = str_find(line, QUOTED_PATTERN, init)
				if not start_pos then break end
				count = add_link(links, count, pos, name)
				init = end_pos + 1
			end
		end

		return links
	end,
}
