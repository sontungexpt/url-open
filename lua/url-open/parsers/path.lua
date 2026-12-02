--- System paths in any buffer.
---
--- Recognized:
---   * `~/f`, `~user/f` (current account or an existing sibling home directory)
---   * `/abs/f`
---   * `./f`, `../f`
---   * `dir/sub/f.ext`, `dir/sub/`
---   * `$HOME/f`, `${HOME}/f`
---   * With WINDOWS_PATHS: `C:\\f`, `C:/f`, `\\\\server\\share\\f`, `%VAR%\\f`
---   * In HTML/XML resource attributes: `src`, `href`, `poster`, `data`, etc.
---
--- False-positive guards:
---   * URI schemes and `user@host:` references are not paths
---   * HTML/XML markup is masked, but known resource attributes are extracted
---   * plain relative text paths need a file-like ending or a trailing
---     separator with at least two components
---   * common host TLDs, MIME types, ISO-style slash dates and glob/regex syntax
---     are rejected
---   * ambiguous absolute paths without an extension generally must exist;
---     a single-component absolute path in an explicit resource attribute
---     (for example `src="/src"`) is accepted as contextual evidence
---   * unset environment variables and unavailable `~user` home candidates are rejected
---   * quoted paths with spaces need a file-like or trailing-directory tail;
---     explicitly rooted candidates without either must exist on disk
---
--- Returned paths are absolute and lexically normalized. Symlinks are not
--- resolved, so non-existent candidates can still be returned when their
--- syntax is credible.
---
--- `parse` follows the shared parser contract `(parser, line, bufnr, row)`.
--- Relative paths use the named buffer's directory; unnamed/non-file buffers
--- fall back to `uv.cwd()` because the shared parser contract does not pass a cwd.

local uv = vim.uv or vim.loop
local fs = vim.fs
local api = vim.api

local str_byte, str_find, str_sub = string.byte, string.find, string.sub
local str_match, str_gsub = string.match, string.gsub
local str_lower, str_rep = string.lower, string.rep
local tbl_concat = table.concat

local fs_stat, os_getenv = uv.fs_stat, uv.os_getenv

local trim_punctuation = require("url-open.parsers.shared.util").trim_trailing_punctuation

--- Drive letters, UNC, `%VAR%` and `\\` separators. Off on POSIX because
--- `\\n`, `\\\\` and `s:var` would otherwise create false positives.
local SYSTEM_NAME = str_lower((uv.os_uname() or {}).sysname or "")
local WINDOWS_PATHS = str_find(SYSTEM_NAME, "windows", 1, true) ~= nil
	or str_find(SYSTEM_NAME, "mingw", 1, true) ~= nil

--- Stat ambiguous absolute paths such as `/data/logs` before accepting them.
local STAT_AMBIGUOUS = true

--- Longer lines (minified code, data blobs) are not scanned.
local MAX_LINE_LEN = 4096

local TILDE, DOLLAR, PERCENT, DOT, SLASH, BACKSLASH = 126, 36, 37, 46, 47, 92
local DOUBLE_QUOTE, SINGLE_QUOTE, GT = 34, 39, 62
local BANG, QUESTION = 33, 63

---@type table<integer, boolean>
local SEP = { [SLASH] = true, [BACKSLASH] = WINDOWS_PATHS }
local SEP_PATTERN = WINDOWS_PATHS and "[/\\\\]" or "/"
local SCAN_PATTERN = WINDOWS_PATHS and "[~/\\\\$%%=%(%[{,;|]" or "[~/$=%(%[{,;|]"
local TOKEN_PATTERN = "[^%s<>'\"`]+"
local QUOTE_PATTERN = "[\"'`]"
local TAG_OPEN_PATTERN = "<[/!?%a_\128-\255]"
local LAST_COMPONENT = WINDOWS_PATHS and "[^/\\]*$" or "[^/]*$"
local TRAILING_SEPS = WINDOWS_PATHS and "[/\\]+$" or "/+$"
local NON_SEPARATOR_PATTERN = WINDOWS_PATHS and "[^/\\]" or "[^/]"
local DATE_PATTERN = WINDOWS_PATHS
	and "^%d%d%d%d[/\\]%d%d[/\\]%d%d[/\\]?$"
	or "^%d%d%d%d/%d%d/%d%d/?$"
local ROOT_HEAD_PATTERN = WINDOWS_PATHS and "^[^/\\]+" or "^[^/]+"
local UNC_PATTERN = "^\\\\[%w._-]+\\[%w._$-]+"

local COMPONENT = "[%w._+@\128-\255-]"
local PLAIN_HEAD = "^[%w._@\128-\255]" .. COMPONENT .. "*"
local TILDE_USER = "^~" .. COMPONENT .. "+"

--- Bytes after which a path may start: `=`, `(`, `[`, `{`, `,`, `;`, `|`.
---@type table<integer, true>
local BOUNDARY = {
	[61] = true,
	[40] = true,
	[91] = true,
	[123] = true,
	[44] = true,
	[59] = true,
	[124] = true,
}

---@type table<string, true>
local ROOT_KINDS = { tilde = true, tilde_user = true, env = true, drive = true }

---@param words string
---@return table<string, true>
local function set(words)
	local result = {}
	for word in words:gmatch("%S+") do
		result[word] = true
	end
	return result
end

--- Root directories credible only when the candidate normalizes to the root itself.
---@type table<string, true>
local ROOT_DIRS = set([[
	tmp etc usr var home opt bin sbin dev mnt srv root proc sys lib lib64 run
	boot media Users Volumes Applications Library System nix private
]])

--- Well-known files without an extension.
---@type table<string, true>
local FILE_NAMES = set([[
	Makefile makefile Dockerfile LICENSE README Rakefile Gemfile Justfile
	Procfile Vagrantfile Jenkinsfile CODEOWNERS Brewfile
]])

--- Host suffixes, not ordinary file extensions.
---@type table<string, true>
local HOST_TLDS = set("com org net io dev edu gov info ai xyz me uk de nl fr eu ru cn jp")

--- `image/png`, `application/vnd.ms-excel`, ...
---@type table<string, true>
local MIME_TYPES = set("application audio font image message model multipart text video")

--- Resource-bearing HTML/XML attributes. `srcset` is intentionally excluded:
--- it has a list grammar and must not be treated as one path value.
---@type table<string, true>
local PATH_ATTRIBUTES = set([[
	src href poster data action formaction cite background longdesc manifest
	xlink:href
]])

---@param byte integer|nil
---@return boolean
local function is_space(byte)
	return byte == 32 or (byte ~= nil and byte >= 9 and byte <= 13)
end

---@param byte integer|nil
---@return boolean
local function is_alnum(byte)
	return byte ~= nil
		and ((byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122))
end

---@param byte integer|nil
---@return boolean
local function is_component(byte)
	return byte ~= nil
		and (is_alnum(byte) or byte == DOT or byte == 95 or byte == 45 or byte == 43 or byte == 64 or byte >= 128)
end

--- `name.ext` (the extension needs a letter), `.dotfile`, or a known name.
---@param base string|nil
---@return boolean
local function looks_like_file(base)
	if base == nil or base == "" then return false end
	if FILE_NAMES[base] or str_find(base, "^.*[^.]%.[%w_+-]*%a[%w_+-]*$") then return true end
	return str_find(base, "^%.[%w_-]*%a[%w_-]*$") ~= nil
end

--- Reject a MIME type even when followed by a trailing slash.
--- A third non-empty component makes it an ordinary path again.
---@param value string
---@param head string
---@return boolean
local function is_mime_reference(value, head)
	if not MIME_TYPES[str_lower(head)] then return false end

	local first_separator = str_find(value, SEP_PATTERN)
	if not first_separator then return false end

	local second_component = str_find(value, NON_SEPARATOR_PATTERN, first_separator + 1)
	if not second_component then return true end

	local second_separator = str_find(value, SEP_PATTERN, second_component + 1)
	if not second_separator then return true end

	return str_find(value, NON_SEPARATOR_PATTERN, second_separator + 1) == nil
end

--- Whether a colon denotes a URI scheme or `user@host:` rather than a drive.
---@param raw string
---@return boolean
local function is_non_path_reference(raw)
	local colon = str_find(raw, ":", 1, true)
	if not colon then return false end

	if WINDOWS_PATHS and SEP[str_byte(raw, colon + 1)] then
		local drive = str_byte(raw, colon - 1)
		local before_drive = str_byte(raw, colon - 2)
		local is_letter = drive ~= nil
			and ((drive >= 65 and drive <= 90) or (drive >= 97 and drive <= 122))

		-- A drive may follow a scanner boundary: `path=C:\\file`.
		if is_letter and (colon == 2 or BOUNDARY[before_drive]) then return false end
	end

	local separator = str_find(raw, SEP_PATTERN)
	return not separator or colon < separator
end

--- Classify a cleaned candidate; nil means it is not credible as a path.
--- Returns the kind and the number of bytes before the path body.
---@param value string
---@return string|nil kind
---@return integer|nil prefix_len
local function classify(value)
	if #value < 2 then return nil end

	local b1, b2, b3 = str_byte(value, 1, 3)
	---@type string|nil
	local kind
	---@type integer|nil
	local prefix_len

	if b1 == TILDE then
		-- `~/f` and `~user/f`; a bare `~` is prose.
		if SEP[b2] then
			kind, prefix_len = "tilde", 2
		else
			local _, finish = str_find(value, TILDE_USER)
			if not finish or not SEP[str_byte(value, finish + 1)] then return nil end
			kind, prefix_len = "tilde_user", finish + 1
		end
	elseif b1 == SLASH then
		-- A leading `//` is ambiguous with a protocol-relative URL. UNC paths
		-- are recognized only in their explicit Windows `\\server\\share` form.
		if b2 == SLASH then return nil end
		kind, prefix_len = "absolute", 1
	elseif b1 == BACKSLASH and WINDOWS_PATHS then
		if b2 ~= BACKSLASH or not str_find(value, UNC_PATTERN) then return nil end
		kind, prefix_len = "unc", 2
	elseif WINDOWS_PATHS and str_find(value, "^%a:[/\\\\]") then
		kind, prefix_len = "drive", 3
	elseif b1 == DOT and ((b2 == DOT and SEP[b3]) or SEP[b2]) then
		kind, prefix_len = "relative", b2 == DOT and 3 or 2
	elseif b1 == DOLLAR then
		-- Variable names start with a letter or `_`; `$1` and `$5` are not vars.
		local _, finish = str_find(value, "^%${[%a_][%w_]*}")
		if not finish then _, finish = str_find(value, "^%$[%a_][%w_]*") end
		if not finish or not SEP[str_byte(value, finish + 1)] then return nil end
		kind, prefix_len = "env", finish + 1
	elseif b1 == PERCENT then
		-- `%VAR%\\f`, but not printf's `%d/%s`.
		if not WINDOWS_PATHS then return nil end
		local _, finish = str_find(value, "^%%[%a_][%w_()]*%%")
		if not finish or not SEP[str_byte(value, finish + 1)] then return nil end
		kind, prefix_len = "env", finish + 1
	else
		-- Plain relative paths: `dir/f.ext`, `dir/sub/`, `@scope/pkg/x.d.ts`.
		local _, finish = str_find(value, PLAIN_HEAD)
		if not finish or not SEP[str_byte(value, finish + 1)] then return nil end

		local head = str_sub(value, 1, finish)
		local base = str_match(value, LAST_COMPONENT)

		-- A trailing separator is credible only after at least two non-empty
		-- components. `dir//` must not pass merely because it has two slashes.
		local component_start = str_find(value, NON_SEPARATOR_PATTERN, finish + 1)
		local second_separator = component_start and str_find(value, SEP_PATTERN, component_start + 1)
		local multi = second_separator ~= nil

		if
			str_find(value, DATE_PATTERN)
			or str_find(head, "^%.+$") -- `.../x`
			or str_find(head, "^[^@]+@") -- `user@host/x`, but keep `@types/node`
			or str_find(str_lower(head), "^www%.")
			or HOST_TLDS[str_lower(str_match(head, "%.(%a+)$") or "")]
			or is_mime_reference(value, head)
			or not (base == "" and multi or looks_like_file(base))
		then
			return nil
		end

		kind, prefix_len = "relative", 0
	end

	---@cast kind string
	---@cast prefix_len integer

	-- Glob, alternation and regex characters do not belong in openable paths.
	-- Braces are allowed only in the `${VAR}` root syntax, never in the body.
	if str_find(value, kind == "env" and "[%*%?|%^]" or "[%*%?|%^{}]") then
		return nil
	end

	local body = str_sub(value, prefix_len + 1)
	if kind == "env" and str_find(body, "[{}]") then return nil end

	-- `~/`, `~user/`, `$HOME/` and `C:\\` are valid roots on their own.
	if body == "" then
		return ROOT_KINDS[kind] and kind or nil, prefix_len
	end

	-- `/..`, `/-`, `/.` carry no filename or directory name.
	if not str_find(body, "[%w\128-\255]") then return nil end

	if kind == "absolute" then
		-- Apply the root allowlist after resolving dot segments. Otherwise a path
		-- such as `/tmp/../src` would inherit the trusted `tmp` root and then
		-- normalize to the ambiguous `/src`.
		local normalized = fs.normalize(value, { expand_env = false })
		local normalized_body = str_gsub(str_sub(normalized, 2), TRAILING_SEPS, "")
		if normalized_body == "" then return nil end

		local root = str_match(normalized_body, ROOT_HEAD_PATTERN)
		local single_component = not str_find(normalized_body, SEP_PATTERN)

		-- The allowlist makes only the root itself credible (`/tmp`, `/etc`),
		-- not every arbitrary child (`/tmp/not-a-real-path`).
		if not (single_component and ROOT_DIRS[root]) then
			local base = str_match(normalized_body, LAST_COMPONENT)

			-- `/g`, `/regex/`, `/api/v1/users`: require a file-like ending or disk hit.
			if not looks_like_file(base) and not (STAT_AMBIGUOUS and fs_stat(normalized)) then
				return nil
			end
		end
	end

	return kind, prefix_len
end

--- Preserve a terminal `..` path component while trimming surrounding prose punctuation.
---@param value string
---@return string
local function trim_path_punctuation(value)
	-- The shared helper correctly trims sentence dots, but `..` after a path
	-- separator is a real traversal component. Protect it while the helper trims
	-- punctuation around it, then restore the original two dots.
	local dotdot_start
	for index = 1, #value - 2 do
		if SEP[str_byte(value, index)] and str_byte(value, index + 1) == DOT and str_byte(value, index + 2) == DOT then
			local suffix_is_punctuation = true
			for suffix = index + 3, #value do
				local byte = str_byte(value, suffix)
				if byte ~= 33 and byte ~= 39 and byte ~= 44 and byte ~= 46 and byte ~= 58 and byte ~= 59
					and byte ~= 60 and byte ~= 62 and byte ~= 63 and byte ~= 93 and byte ~= 125
					and byte ~= 34 and byte ~= 41
				then
					suffix_is_punctuation = false
					break
				end
			end
			if suffix_is_punctuation then dotdot_start = index + 1 end
		end
	end

	if not dotdot_start then return trim_punctuation(value) end

	local sentinel = "\1"
	local protected = str_sub(value, 1, dotdot_start - 1) .. sentinel .. str_sub(value, dotdot_start + 2)
	protected = trim_punctuation(protected)
	return (protected:gsub(sentinel, "..", 1))
end

--- Remove trailing prose punctuation and cut location suffixes at the first colon.
---@param value string
---@return string
local function clean(value)
	value = trim_path_punctuation(value)

	local from = WINDOWS_PATHS and str_find(value, "^%a:[/\\]") and 3 or 1
	local colon = str_find(value, ":", from, true)
	if colon then value = trim_path_punctuation(str_sub(value, 1, colon - 1)) end

	return value
end

--- Find the first path in one token. Tries the whole token, then explicit
--- markers and plain paths following delimiters (`=`, `(`, `[`, ...).
---
---@param raw string
---@return integer|nil start 1-based byte offset inside `raw`
---@return string|nil kind
---@return string|nil value cleaned path text
local function find_path(raw)
	if is_non_path_reference(raw) then return nil end

	local value = clean(raw)
	local kind = classify(value)
	if kind then return 1, kind, value end

	local len = #raw
	---@type integer|nil
	local start = 1
	local index = 0

	while true do
		repeat
			index = str_find(raw, SCAN_PATTERN, index + 1)
			if not index then return nil end

			local byte = str_byte(raw, index)

			if BOUNDARY[byte] then
				start = index + 1
			else
				start = index

				-- Walk back over `./` and `../` so they are not cut in half.
				if SEP[byte] and str_byte(raw, index - 1) == DOT then
					start = index - 1
					if start > 1 and str_byte(raw, start - 1) == DOT then start = start - 1 end

					-- Do not reinterpret an internal `foo/../bar` or `/tmp/./x`
					-- component as a new relative path after the full candidate failed.
					if start > 1 and SEP[str_byte(raw, start - 1)] then start = nil end
				elseif SEP[byte] and start > 1 and not BOUNDARY[str_byte(raw, start - 1)] then
					-- A slash starts an absolute path only at the token start or after
					-- an explicit delimiter. Otherwise `prefix~/file.lua` could leak
					-- a false partial match for `/file.lua`.
					start = nil
				elseif start > 1 and not BOUNDARY[str_byte(raw, start - 1)] then
					-- Tilde and environment markers must also start at a real boundary.
					start = nil
				end

				-- A marker glued to a word belongs to that word.
				if start and start > 1 and is_component(str_byte(raw, start - 1)) then start = nil end
			end

			-- Position 1 was already tried as a complete token.
			if start and (start == 1 or start > len) then start = nil end
		until start

		---@cast start integer
		value = clean(str_sub(raw, start))
		kind = classify(value)
		if kind then return start, kind, value end
	end
end

--- Expand supported environment variables; nil means at least one was unset.
---@param value string
---@return string|nil
local function expand_env(value)
	local missing = false

	---@param name string
	---@return string|nil
	local function lookup(name)
		local result = os_getenv(name)
		if result == nil or result == "" then
			missing = true
			return nil
		end
		return result
	end

	if str_find(value, "${", 1, true) then
		value = str_gsub(value, "%${([%a_][%w_]*)}", lookup)
	end

	if str_find(value, "$", 1, true) then
		value = str_gsub(value, "%$([%a_][%w_]*)", lookup)
	end

	if WINDOWS_PATHS and str_find(value, "%", 1, true) then
		value = str_gsub(value, "%%([%a_][%w_()]*)%%", lookup)
	end

	if missing or str_find(value, "$", 1, true) then return nil end
	if WINDOWS_PATHS and str_find(value, "%%[%a_][%w_()]*%%") then return nil end

	return value
end

--- Expand `~`, `~user` and environment variables without Vimscript.
---@param value string
---@param kind string
---@return string|nil
local function resolve(value, kind)
	if kind == "tilde" or kind == "tilde_user" then
		local home = uv.os_homedir()
		if not home or home == "" then return nil end

		if kind == "tilde" then
			value = home .. str_sub(value, 2)
		else
			local suffix_start = str_find(value, SEP_PATTERN, 2)
			if not suffix_start then return nil end

			local user = str_sub(value, 2, suffix_start - 1)
			if str_find(user, "^%.+$") then return nil end
			local passwd = uv.os_get_passwd and uv.os_get_passwd()

			if passwd and passwd.username == user then
				home = passwd.homedir or home
			else
				-- `/home/me` -> `/home/other`, `/Users/me` -> `/Users/other`.
				-- Avoid producing `//other` when the current home is directly under `/`.
				local parent = fs.dirname(home)
				local joiner = parent ~= "" and SEP[str_byte(parent, #parent)] and "" or "/"
				home = fs.normalize(parent .. joiner .. user, { expand_env = false })
				local stat = fs_stat(home)
				if not stat or stat.type ~= "directory" then return nil end
			end

			value = home .. str_sub(value, suffix_start)
		end
	end

	if str_find(value, "$", 1, true)
		or (WINDOWS_PATHS and str_find(value, "%", 1, true))
	then
		return expand_env(value)
	end

	return value
end

---@param value string
---@return boolean
local function is_absolute_path(value)
	local first, second = str_byte(value, 1, 2)
	if first == SLASH then return true end
	if WINDOWS_PATHS and first == BACKSLASH and second == BACKSLASH then return true end
	if WINDOWS_PATHS and str_find(value, "^%a:[/\\]") then return true end
	return false
end

--- Join a base directory and a relative path without `vim.fs.joinpath`, which
--- is not available until Neovim 0.12.
---@param base string
---@param path string
---@return string
local function join_path(base, path)
	local last = str_byte(base, #base)
	if last and SEP[last] then return base .. path end
	return base .. "/" .. path
end

--- Make a path absolute relative to an optional base, then normalize it.
--- `vim.fs.abspath` is intentionally called with one argument for Neovim 0.11.
---@param value string
---@param base_dir string|nil
---@return string
local function absolute_normalize(value, base_dir)
	local path = value
	if not is_absolute_path(path) and base_dir then
		path = join_path(base_dir, path)
	end

	return fs.normalize(fs.abspath(path), { expand_env = false })
end

---@param bufnr integer
---@return string
local function buffer_base_dir(bufnr)
	---@type string
	local fallback = absolute_normalize(uv.cwd() or ".", nil)

	if bufnr == 0 then
		bufnr = api.nvim_get_current_buf()
	end

	if api.nvim_buf_is_valid(bufnr) then
		local name = api.nvim_buf_get_name(bufnr)
		local buftype = api.nvim_get_option_value("buftype", { buf = bufnr })

		-- Treat special/URI-backed buffers (terminal, quickfix, fugitive, oil, ...)
		-- as unnamed even when they expose a non-empty display name.
		if buftype == "" and name ~= "" and not str_find(name, "^[%a][%w+.-]*://") then
			local absolute = absolute_normalize(name, fallback)
			local stat = fs_stat(absolute)

			if (stat and stat.type == "directory") or str_find(name, TRAILING_SEPS) then
				return absolute
			end

			return fs.dirname(absolute) or fallback
		end
	end

	return fallback
end

--- Convert a candidate to an absolute, lexically normalized filesystem path.
--- `get_base_dir` is lazy so absolute paths do not need buffer API calls.
---@param value string
---@param kind string
---@param get_base_dir fun(): string
---@return string|nil
local function normalize_path(value, kind, get_base_dir)
	local resolved = resolve(value, kind)
	if not resolved or resolved == "" then return nil end
	if str_find(resolved, "^[%a][%w+.-]*://") then return nil end

	local base_dir
	local first, second = str_byte(resolved, 1, 2)

	if WINDOWS_PATHS and first == SLASH and second ~= SLASH then
		-- A single-leading-slash Windows path is rooted on the current volume,
		-- not fully qualified. Inherit the drive or UNC share from the buffer.
		base_dir = get_base_dir()
		local volume = str_match(base_dir, "^(%a:)")
			or str_match(base_dir, "^[/\\][/\\]([^/\\]+)[/\\]([^/\\]+)")
		if volume and not str_find(volume, ":", 1, true) then
			local server, share = str_match(base_dir, "^[/\\][/\\]([^/\\]+)[/\\]([^/\\]+)")
			volume = server and "\\\\" .. server .. "\\" .. share or nil
		end
		if not volume then return nil end
		resolved = volume .. resolved
	elseif not is_absolute_path(resolved) then
		base_dir = get_base_dir()
	end

	return absolute_normalize(resolved, base_dir)
end

--- Find the closing `>` while respecting quoted attribute values.
---@param line string
---@param open integer 1-based byte position of `<`
---@return integer|nil close 1-based byte position of `>`
---@return boolean unterminated_quote whether an attribute value quote never closed
local function find_tag_end(line, open)
	---@type integer|nil
	local quote
	local pos = open + 1

	while true do
		local found = str_find(line, "[=\"'>]", pos)
		if not found then return nil, quote ~= nil end

		local byte = str_byte(line, found)
		if quote then
			if byte == quote then quote = nil end
			pos = found + 1
		elseif byte == GT then
			return found, false
		elseif byte == 61 then
			-- Only a quote at the start of an attribute value opens a quoted
			-- region. Apostrophes inside unquoted text (`data=it's`) do not.
			local value_start = found + 1
			while is_space(str_byte(line, value_start)) do
				value_start = value_start + 1
			end

			local next_byte = str_byte(line, value_start)
			if next_byte == DOUBLE_QUOTE or next_byte == SINGLE_QUOTE then
				quote = next_byte
				pos = value_start + 1
			else
				pos = found + 1
			end
		else
			pos = found + 1
		end
	end
end

--- Extract values from known path attributes in one complete start tag.
--- Returned ranges use original-line, 1-based inclusive byte positions.
---@param line string
---@param open integer 1-based byte position of `<`
---@param close integer 1-based byte position of `>`
---@return { start: integer, finish: integer }[]|nil
local function collect_path_attributes(line, open, close)
	local first = str_byte(line, open + 1)
	if first == SLASH or first == BANG or first == QUESTION then return nil end

	local pos = open + 1

	-- Skip the element name.
	while pos < close do
		local byte = str_byte(line, pos)
		if is_space(byte) or byte == SLASH or byte == GT then break end
		pos = pos + 1
	end

	---@type { start: integer, finish: integer }[]|nil
	local attributes
	local count = 0

	while pos < close do
		local byte = str_byte(line, pos)

		while pos < close and (is_space(byte) or byte == SLASH) do
			pos = pos + 1
			byte = str_byte(line, pos)
		end

		if pos >= close then break end

		local name_start = pos
		while pos < close do
			byte = str_byte(line, pos)
			if is_space(byte) or byte == 61 or byte == SLASH or byte == GT then break end
			pos = pos + 1
		end

		if pos == name_start then
			pos = pos + 1
		else
			local name = str_lower(str_sub(line, name_start, pos - 1))

			while pos < close and is_space(str_byte(line, pos)) do
				pos = pos + 1
			end

			if str_byte(line, pos) == 61 then
				pos = pos + 1

				while pos < close and is_space(str_byte(line, pos)) do
					pos = pos + 1
				end

				local quote = str_byte(line, pos)
				---@type integer|nil
				local value_start
				---@type integer|nil
				local value_end

				if quote == DOUBLE_QUOTE or quote == SINGLE_QUOTE then
					value_start = pos + 1
					pos = pos + 1

					while pos < close and str_byte(line, pos) ~= quote do
						pos = pos + 1
					end

					if pos >= close then break end
					value_end = pos - 1
					pos = pos + 1
				else
					value_start = pos
					while pos < close and not is_space(str_byte(line, pos)) do
						pos = pos + 1
					end
					value_end = pos - 1
				end

				if PATH_ATTRIBUTES[name] and value_start and value_end and value_start <= value_end then
					attributes = attributes or {}
					count = count + 1
					attributes[count] = { start = value_start, finish = value_end }
				end
			end
		end
	end

	return attributes
end

--- Mask markup without changing byte columns; retain extracted path attributes.
---@param line string
---@return string scan_line
---@return { start: integer, finish: integer }[]|nil attributes
local function mask_markup(line)
	---@type string[]|nil
	local parts
	local part_count = 0
	---@type { start: integer, finish: integer }[]|nil
	local attributes
	local attribute_count = 0
	local last, init = 1, 1

	while true do
		local open = str_find(line, TAG_OPEN_PATTERN, init)
		if not open then break end

		---@type integer|nil
		local close
		local marker = str_sub(line, open, open + 3)
		local is_comment = marker == "<!--"
		local is_cdata = str_sub(line, open, open + 8) == "<![CDATA["
		local mask_remainder = is_comment or is_cdata

		if is_comment then
			local finish = str_find(line, "-->", open + 4, true)
			if finish then close = finish + 2 end
		elseif is_cdata then
			local finish = str_find(line, "]]>", open + 9, true)
			if finish then close = finish + 2 end
		else
			local unterminated_quote
			close, unterminated_quote = find_tag_end(line, open)
			-- A `<` followed by `/` may also be shell input redirection, e.g.
			-- `cat </tmp/file`. Do not hide the rest of the line merely because
			-- such a token has no closing `>`. An unclosed quoted attribute is
			-- different: mask its remainder to avoid leaking a partial path.
			if not close and unterminated_quote then mask_remainder = true end
		end

		local complete = close ~= nil
		if not complete and mask_remainder then
			close = #line
		elseif not complete then
			init = open + 1
		end

		if complete then
			---@cast close integer
			if not is_comment and not is_cdata then
				local found = collect_path_attributes(line, open, close)
				if found then
					attributes = attributes or {}
					for index = 1, #found do
						attribute_count = attribute_count + 1
						attributes[attribute_count] = found[index]
					end
				end
			end
		end

		if complete or mask_remainder then
			---@cast close integer
			parts = parts or {}
			part_count = part_count + 1
			parts[part_count] = str_sub(line, last, open - 1)

			part_count = part_count + 1
			parts[part_count] = str_rep(" ", close - open + 1)

			last = close + 1
			init = close + 1
			if close >= #line then break end
		end
	end

	if not parts then return line, nil end

	part_count = part_count + 1
	parts[part_count] = str_sub(line, last)

	return tbl_concat(parts), attributes
end

--- Resource attributes provide stronger path context than ordinary prose.
--- Accept file-like names and single-component absolute paths syntactically;
--- require disk confirmation for ambiguous extensionless candidates.
---@param value string
---@return string|nil kind
---@return integer|nil prefix_len
---@return boolean|nil must_exist whether the normalized candidate must exist on disk
local function classify_attribute(value)
	if str_find(value, DATE_PATTERN) then return nil end

	local kind, prefix_len = classify(value)
	if kind then
		---@cast prefix_len integer
		-- A successful classification already applied the relevant policy:
		-- extensionless ambiguous absolute paths reached this point only after
		-- `fs_stat`, while roots and trailing directories are syntactic matches.
		-- Do not repeat a filesystem lookup here.
		return kind, prefix_len, false
	end

	-- A resource attribute supplies stronger path context than ordinary prose.
	-- Accept a single-component absolute path such as `/src` even when it does
	-- not exist on this machine yet. The general classifier intentionally keeps
	-- rejecting such ambiguous absolute paths outside HTML/XML attributes.
	-- Multi-component extensionless paths still require an on-disk match below.
	if str_byte(value, 1) == SLASH and str_byte(value, 2) ~= SLASH then
		local body = str_gsub(str_sub(value, 2), TRAILING_SEPS, "")
		if
			body ~= ""
			and not str_find(body, SEP_PATTERN)
			and str_find(body, "[%w\128-\255]")
			and not str_find(value, "[%*%?|%^{}]")
		then
			return "absolute", 1, false
		end
	end

	if is_non_path_reference(value) then return nil end
	if str_find(value, "[%*%?|%^{}]") or str_find(value, "^[#?]") then return nil end

	-- Preserve the hostname guard in attribute fallback too. Without it,
	-- `www.example.com/image.png` or `example.com/logo.png` could become a
	-- local path whenever a similarly named directory exists beside the buffer.
	local head = str_match(value, "^([^/\\]+)")
	if head then
		if is_mime_reference(value, head) then return nil end
		local tld = str_lower(str_match(head, "%.(%a+)$") or "")
		if str_find(str_lower(head), "^www%.") or HOST_TLDS[tld] then return nil end
	end

	-- Do not reinterpret unresolved root markers as ordinary relative names.
	local first = str_byte(value, 1)
	if first == TILDE or first == DOLLAR or first == PERCENT then return nil end

	-- `//host/path` is a protocol-relative URL, not a local path.
	if first == SLASH and str_byte(value, 2) == SLASH then return nil end

	if not str_find(value, SEP_PATTERN) and looks_like_file(value) then
		return "relative", 0, false
	end

	-- File-like relative paths remain credible even when they do not exist yet.
	-- This includes attribute values with spaces, which the plain-text pattern
	-- classifier intentionally does not accept as ordinary unquoted paths.
	if looks_like_file(str_match(value, LAST_COMPONENT)) then
		return "relative", 0, false
	end

	-- Extensionless relative paths are credible only when the target exists.
	-- This also handles `src="images/logo"` without accepting arbitrary prose.
	return "relative", 0, true
end

--- Classify a quoted path. Quoting permits spaces in directory components,
--- but does not relax the filename, host, MIME, date, or glob guards.
---@param value string
---@return string|nil kind
---@return integer|nil prefix_len
local function classify_quoted(value)
	local kind, prefix_len = classify(value)
	if kind then return kind, prefix_len end

	if
		#value < 3
		or is_non_path_reference(value)
		or str_find(value, DATE_PATTERN)
		or str_find(value, "[%*%?|%^{}]")
	then
		return nil
	end

	local first = str_byte(value, 1)
	if first == SLASH or first == BACKSLASH or first == TILDE or first == DOLLAR or first == PERCENT then
		return nil
	end

	local separator = str_find(value, SEP_PATTERN)
	if not separator or separator == 1 then return nil end

	local head = str_sub(value, 1, separator - 1)
	local lower_head = str_lower(head)
	local tld = str_lower(str_match(head, "%.(%a+)$") or "")

	if
		str_find(head, "^%.+$")
		or str_find(head, "^[^@]+@")
		or str_find(lower_head, "^www%.")
		or HOST_TLDS[tld]
		or is_mime_reference(value, head)
	then
		return nil
	end

	-- Quoted path components may contain ordinary spaces, but no shell/glob
	-- or URL punctuation. UTF-8 bytes are retained as ordinary filename bytes.
	local components, in_component = 0, false
	for index = 1, #value do
		local byte = str_byte(value, index)
		if SEP[byte] then
			if in_component then
				components = components + 1
				in_component = false
			end
		elseif byte == 32 or is_component(byte) then
			in_component = true
		else
			return nil
		end
	end
	if in_component then components = components + 1 end

	local trailing_separator = str_find(value, TRAILING_SEPS) ~= nil
	if trailing_separator then
		if components < 2 then return nil end
	elseif not looks_like_file(str_match(value, LAST_COMPONENT)) then
		return nil
	end

	return "relative", 0
end

--- Plain relative quoted paths need a file-like or directory tail. Explicitly
--- rooted candidates can additionally pass when their target exists on disk.
---@param value string
---@param kind string
---@param prefix_len integer
---@param url string
---@return boolean
local function accept_quoted(value, kind, prefix_len, url)
	local file_like = looks_like_file(str_match(value, LAST_COMPONENT))
	local trailing_separator = str_find(value, TRAILING_SEPS) ~= nil

	-- A plain relative quoted path needs a file-like tail (or a directory
	-- separator); explicit roots may also be accepted when the target exists.
	if kind == "relative" and prefix_len == 0 and not file_like and not trailing_separator then
		return false
	end

	return file_like or trailing_separator or fs_stat(url) ~= nil
end

---@type url-open.Parser
return {
	--- Conflicts are verified against the already-normalized absolute path.
	---@param _ url-open.ParserSpec
	---@param link url-open.Link
	---@param _bufnr integer
	---@return boolean
	verify_on_conflict = function(_, link, _bufnr)
		return fs_stat(link.url) ~= nil
	end,

	--- Scan a line and return paths as absolute, normalized filesystem paths.
	---@param _ url-open.ParserSpec
	---@param line string
	---@param bufnr integer
	---@param _row integer
	---@return url-open.Link[]|nil
	parse = function(_, line, bufnr, _row)
		if #line > MAX_LINE_LEN then return nil end

		local has_markup = str_find(line, "<", 1, true) ~= nil
		if not has_markup and not str_find(line, SEP_PATTERN) then return nil end

		local scan_line, attributes = mask_markup(line)
		if not attributes and not str_find(scan_line, SEP_PATTERN) then return nil end

		---@type url-open.Link[]|nil
		local links
		local count = 0
		---@type string|nil
		local base_dir

		---@return string
		local function get_base_dir()
			if not base_dir then
				base_dir = buffer_base_dir(bufnr)
			end
			---@cast base_dir string
			return base_dir
		end

		---@param col_start integer 0-based byte column
		---@param value string
		---@param url string
		local function push_link(col_start, value, url)
			links = links or {}
			count = count + 1
			links[count] = {
				col_start = col_start,
				col_end = col_start + #value,
				url = url,
			}
		end

		---@param col_start integer 0-based byte column
		---@param value string
		---@param kind string
		local function add_link(col_start, value, kind)
			local url = normalize_path(value, kind, get_base_dir)
			if url then push_link(col_start, value, url) end
		end

		------------------------------------------------------------------------
		-- HTML/XML resource attributes
		------------------------------------------------------------------------

		if attributes then
			for index = 1, #attributes do
				local attribute = attributes[index]
				local first, last = attribute.start, attribute.finish

				-- HTML URL-valued attributes ignore surrounding ASCII whitespace.
				while first <= last and is_space(str_byte(line, first)) do first = first + 1 end
				while last >= first and is_space(str_byte(line, last)) do last = last - 1 end

				if first <= last then
					local raw = str_sub(line, first, last)

					-- In URL-valued attributes, `?` and `#` begin the query or
					-- fragment, not part of the local filesystem path. Strip them before
					-- scheme detection so colons inside a query do not hide local files.
					local suffix = str_find(raw, "[?#]")
					if suffix then raw = str_sub(raw, 1, suffix - 1) end

					-- Check schemes before `clean()` cuts at a colon. Otherwise an
					-- external URL could degrade into a relative filename like `https`.
					if raw ~= "" and not is_non_path_reference(raw) then
						local value = clean(raw)
						if value ~= "" then
							local kind, _prefix_len, must_exist = classify_attribute(value)

							if kind then
								---@cast kind string
								---@cast must_exist boolean
								local url = normalize_path(value, kind, get_base_dir)
								if url and (not must_exist or fs_stat(url)) then
									push_link(first - 1, value, url)
								end
							end
						end
					end
				end
			end
		end

		------------------------------------------------------------------------
		-- Quoted paths with spaces in ordinary text
		------------------------------------------------------------------------

		local quote_init = 1

		while true do
			local open = str_find(scan_line, QUOTE_PATTERN, quote_init)
			if not open then break end

			quote_init = open + 1

			-- A quote glued to a word (`it's`) does not open a quoted path.
			if not (open > 1 and is_alnum(str_byte(scan_line, open - 1))) then
				local quote = str_sub(scan_line, open, open)
				---@type integer|nil
				local close = open

				repeat
					close = str_find(scan_line, quote, close + 1, true)
				until not close or quote ~= "'" or not is_alnum(str_byte(scan_line, close + 1))

				if close then
					quote_init = close + 1
					local inner = str_sub(scan_line, open + 1, close - 1)

					if str_find(inner, "%s") then
						local value = clean(inner)
						local kind, prefix_len = classify_quoted(value)

						if kind then
							---@cast kind string
							---@cast prefix_len integer
							local url = normalize_path(value, kind, get_base_dir)
							if url and accept_quoted(value, kind, prefix_len, url) then
								-- Opening quote is at byte `open`; first inner byte's
								-- zero-based column is therefore also `open`.
								push_link(open, value, url)
							end
						end

						-- A quoted phrase is atomic, even when it is not a path.
						-- Never let the token scanner return a partial substring.
						scan_line = str_sub(scan_line, 1, open - 1)
							.. str_rep(" ", close - open + 1)
							.. str_sub(scan_line, close + 1)
					end
				else
					-- An unterminated quoted phrase can otherwise leak a partial
					-- candidate such as `~/My` from `"~/My Documents`.
					if str_find(scan_line, SEP_PATTERN, open + 1) then
						local remaining = #scan_line - open + 1
						scan_line = str_sub(scan_line, 1, open - 1) .. str_rep(" ", remaining)
						quote_init = #scan_line + 1
					end
				end
			end
		end

		------------------------------------------------------------------------
		-- Ordinary whitespace-delimited tokens
		------------------------------------------------------------------------

		local init = 1
		local sep_at = 0

		while true do
			local start_pos, end_pos = str_find(scan_line, TOKEN_PATTERN, init)
			if not start_pos then break end

			---@cast end_pos integer
			init = end_pos + 1

			-- Tokens without a separator cannot be ordinary paths.
			if sep_at < start_pos then
				sep_at = str_find(scan_line, SEP_PATTERN, start_pos)
				if not sep_at then break end
			end

			if sep_at <= end_pos then
				local path_start, kind, value = find_path(str_sub(scan_line, start_pos, end_pos))

				if path_start then
					---@cast kind string
					---@cast value string
					local col = start_pos + path_start - 2
					add_link(col, value, kind)
				end
			end
		end

		-- Discovery order is sufficient here; collect_links() sorts all parser
		-- candidates globally by row and column before resolving overlaps.
		return links
	end,
}
