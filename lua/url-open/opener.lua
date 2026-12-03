--- Safe opener: decides whether and how a URL may be opened.
---
--- Parsers only recognise URLs. Every URL goes through `M.open` before
--- anything is launched, so the safety rules live in one place.
---
--- Requires Neovim 0.10+ (`vim.ui.open`, `vim.uv`).
---
--- WHAT IS OPENED, AND HOW
---
---   http, https, ftp, mailto, tel
---       Handed to the OS default handler through `vim.ui.open`.
---
---   //host/path (protocol-relative)
---       Opened as https://host/path.
---
---   file:///path, file:/path, file://localhost/path, FILE:///PATH
---   file:///C:/dir/x, file://C:/dir/x (Windows drive letters)
---       Percent-encoding is decoded and ?query / #fragment are dropped.
---       Opened in Neovim (read-only `:view`), never executed. Only
---       these are handed to the OS, and only for a regular file:
---         * extension in OS_OPEN_EXTENSIONS (media, pdf), and
---         * no executable bit (where executable permissions are available).
---       Directories open in the editor (netrw or your file explorer).
---
--- WHAT IS REFUSED
---   * any scheme not listed above (javascript, data, vbscript, ssh,
---     git, sftp, ...) and URLs without a scheme
---   * whitespace or control characters, URLs longer than MAX_URL_LENGTH
---   * file URLs with a remote host, UNC or device paths
---   * files that are not regular files or directories (FIFO, socket,
---     device), because opening them can hang Neovim

local str_sub = string.sub
local str_find = string.find
local str_match = string.match
local str_gsub = string.gsub
local str_lower = string.lower

local uv = vim.uv
local bit_band = require("bit").band

local sysname = str_lower(uv.os_uname().sysname)
local IS_WINDOWS = str_find(sysname, "windows", 1, true) ~= nil
	or str_find(sysname, "mingw", 1, true) ~= nil

local M = {}

--- Maximum accepted URL length.
local MAX_URL_LENGTH = 8000

--- Schemes handed to the OS opener. Everything else is refused.
local OS_OPEN_SCHEMES = {
	http = true,
	https = true,
	ftp = true,
	mailto = true,
	tel = true,
}

--- Extensions of local files that may be handed to the OS opener.
---
--- Anything else (scripts, .desktop, .exe, .app, .html, .svg, no extension...)
--- is shown in Neovim instead.
---
--- On Windows, executable bits are not reliable, so this allowlist is the
--- main protection against accidentally launching executable file types.
local OS_OPEN_EXTENSIONS = {
	pdf = true,

	png = true,
	jpg = true,
	jpeg = true,
	gif = true,
	webp = true,
	bmp = true,

	mp3 = true,
	wav = true,
	flac = true,
	ogg = true,

	mp4 = true,
	mkv = true,
	webm = true,
	mov = true,
}

local EXEC_BITS = tonumber("111", 8)

--- Resolve a `file:` URL to a local path.
---
--- @param url string URL whose scheme is `file` (any case)
--- @return string|nil path
--- @return string|nil reason set when path is nil
local function file_url_to_path(url)
	local rest = str_sub(url, 6)
	local host, path

	if str_sub(rest, 1, 2) == "//" then
		host, path = str_match(rest, "^//([^/]*)(.*)$")

		-- `file://C:/x` is commonly used for Windows drive paths.
		if IS_WINDOWS and str_match(host, "^%a:$") then
			path = "/" .. host .. path
			host = ""
		end
	else
		-- RFC 8089 also allows `file:/path`.
		host, path = "", rest
	end

	-- A remote host is a network share (UNC on Windows).
	if host ~= "" and str_lower(host) ~= "localhost" then
		return nil, "file URL with a remote host"
	end

	-- Query and fragment are not part of the local filename.
	path = str_gsub(path, "[?#].*$", "")

	if str_sub(path, 1, 1) ~= "/" then
		return nil, "file URL has no path"
	end

	-- Decode percent-encoding and convert Windows drive paths.
	local ok, fname = pcall(vim.uri_to_fname, "file://" .. path)
	if not ok then
		return nil, "invalid file URL path"
	end

	-- Check after decoding: `%0A` and `%00` become control characters.
	if str_find(fname, "%c") then
		return nil, "file path contains control characters"
	end

	-- Reject UNC and device paths (`//server/x`, `\\.\x`, `\\?\x`).
	if str_find(fname, "^[/\\][/\\]") then
		return nil, "file URL points to a network or device path"
	end

	return fname
end

--- Decide how a URL may be opened.
---
--- Returns `"os", url` to hand to the OS, `"file", path` for a local path,
--- or `nil, reason` when the URL must not be opened.
---
--- @param url string
--- @return "os"|"file"|nil kind
--- @return string value URL, path or refusal reason
function M.classify(url)
	if type(url) ~= "string" then
		return nil, "URL must be a string"
	end

	if #url > MAX_URL_LENGTH then
		return nil, "URL is too long"
	end

	-- Whitespace or control characters could smuggle extra arguments.
	if str_find(url, "[%c%s]") then
		return nil, "URL contains whitespace or control characters"
	end

	-- Protocol-relative URL: needs a host, opened over HTTPS.
	if str_sub(url, 1, 2) == "//" then
		if not str_find(url, "^//[^/?#]") then
			return nil, "URL has no host"
		end

		url = "https:" .. url
	end

	-- A scheme is mandatory. A Windows path like `C:\x` is rejected
	-- because its parsed scheme (`c`) is not in the allowlist.
	local scheme = str_match(url, "^([%a][%w+.%-]*):")
	if not scheme then
		return nil, "URL has no scheme"
	end

	scheme = str_lower(scheme)

	if scheme == "file" then
		local path, reason = file_url_to_path(url)
		if not path then
			return nil, reason
		end

		return "file", path
	end

	if not OS_OPEN_SCHEMES[scheme] then
		return nil, "scheme '" .. scheme .. "' is not allowed"
	end

	return "os", url
end

--- Hand a target to the OS default handler.
---
--- `vim.ui.open()` handles platform-specific launching.
--- No custom Windows, macOS or Linux command is needed here.
---
--- @param target string
--- @return boolean ok
--- @return string message
local function open_with_os(target)
	local ok, process, err = pcall(vim.ui.open, target)

	if not ok then
		return false, "Failed to open " .. target .. ": " .. tostring(process)
	end

	if not process or err then
		return false, "Failed to open " .. target
			.. (err and (": " .. tostring(err)) or "")
	end

	return true, "Opening " .. target
end

--- Open a local path: a safe media file goes to the OS, the rest to the editor.
---
--- Symlinks are resolved before checking the file type, extension and
--- executable permissions.
---
--- @param path string
--- @return boolean ok
--- @return string message
local function open_local_path(path)
	local real = uv.fs_realpath(path)
	if not real then
		return false, "File not found: " .. path
	end

	local stat = uv.fs_stat(real)
	if not stat then
		return false, "Cannot access file: " .. real
	end

	local kind = stat.type
	if kind ~= "file" and kind ~= "directory" then
		return false, "Refused to open " .. (kind or "unknown") .. " file: " .. real
	end

	local ext = str_match(real, "%.([^./\\]+)$")
	local os_safe = kind == "file"
		and ext ~= nil
		and OS_OPEN_EXTENSIONS[str_lower(ext)] == true

	-- Unix-like systems expose executable permission bits.
	-- Windows relies on the extension allowlist instead.
	if os_safe and not IS_WINDOWS then
		os_safe = type(stat.mode) == "number"
			and bit_band(stat.mode, EXEC_BITS) == 0
	end

	if os_safe then
		return open_with_os(real)
	end

	-- `:view` is read-only; `fnameescape` protects spaces, %, # and |.
	local ok, err = pcall(vim.cmd, "view " .. vim.fn.fnameescape(real))
	if not ok then
		return false, tostring(err)
	end

	return true, "Viewing " .. real
end

--- Open a URL if it passes the safety rules.
---
--- @param url string
--- @return "ok"|"refused"|"error" status
--- @return string message
function M.open(url)
	local kind, value = M.classify(url)

	if not kind then
		local label = type(url) == "string"
			and str_gsub(url, "%c", "?")
			or "<non-string>"

		return "refused", "Refused to open " .. label .. ": " .. value
	end

	local ok, message
	if kind == "file" then
		ok, message = open_local_path(value)
	else
		ok, message = open_with_os(value)
	end

	return ok and "ok" or "error", message
end

return M
