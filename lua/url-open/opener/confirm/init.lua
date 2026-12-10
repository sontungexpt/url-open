--- Confirming opener: validate, confirm, then open with the system opener or in Neovim.
---
--- Parsers only recognise URLs and paths. Every input goes through M.plan,
--- so the safety decision remains centralized in this module.
--- Requires Neovim 0.11+.
---
--- POLICY
---   * Every target requires confirmation when confirmation is enabled.
---     (Set confirm.enabled = false to use the direct system opener.)
---   * Ordinary files, URLs, and directories use their default system handler.
---   * Files identified as executable or active content are kept in url-open
---     after confirmation. Binary and uninspectable file views are read-only.
---     Ordinary binary files use their default handler after confirmation.
---   * Unknown extensions are not rejected merely because they are unknown.
---   * Application bundles are never opened themselves; their parent directory
---     is shown in the system file manager instead.
---
--- HIGHLIGHTS
---   Opener UI groups use the shared lazy url-open.highlights manager.
---   Its single palette is activated only when a confirmation UI is displayed.
---   Override groups with nvim_set_hl(), for example:
---   vim.api.nvim_set_hl(0, "UrlOpenConfirmTitle", { fg = "#D8D2C7", bold = true })
---
--- TRUST BOUNDARY
---   This is a practical denylist, not a sandbox. Normal autocmds, plugins,
---   LSPs, and external handlers can still run their own code. Use OS-level
---   sandboxing for hostile files.
---
--- USAGE
---   require("url-open").setup({
---     confirm = { enabled = true, split = "right", default_yes = false },
---   })


local vim = vim
local uv = vim.uv
local api = vim.api
local fs = vim.fs
local bit = require("bit")
local band, bor = bit.band, bit.bor
local uri_to_fname = vim.uri_to_fname

local sysname = uv.os_uname().sysname:lower()
local IS_WINDOWS = not not (sysname:find('windows') or sysname:find('mingw'))
local ui = require("url-open.opener.confirm.ui")

local M = {}

---@type url-open.Config
local config = require("url-open.config").current

require("url-open.highlights").ensure("confirm")

-------------------------------------------------------------------------------
-- Policy data and small helpers
-------------------------------------------------------------------------------

---@param words string
---@return table<string, true>
local function set(words)
	local result = {}
	for word in words:gmatch("%S+") do
		result[word] = true
	end
	return result
end

--- Files that can directly execute, install, register, or invoke code.
---@type table<string, true>
local EXECUTABLE_EXTENSIONS = set([[
	exe com bat cmd scr pif msi msp mst msix msixbundle appx appxbundle appinstaller
	ps1 ps1xml psc1 psd1 psm1 vbs vbe js jse mjs cjs jsx ts tsx wsf wsh wsc
	hta cpl msc reg inf lnk url scf gadget application appref-ms library-ms
	searchconnector-ms settingcontent-ms diagcab diagpkg chm xll wll sys dll ocx
	drv job sct shb shs ws swf msh msh1 msh2 mshxml msh1xml msh2xml mof theme
	themepack website xbap msu bas vb ade adp mda mde mdb pyz pyzw rbw
	jar jnlp class war ear
	sh bash zsh fish csh ksh run appimage desktop directory deb rpm apk snap
	flatpakref flatpakrepo pl py pyw pyc pyo rb php lua tcl awk service timer socket
	app command tool terminal workflow action scpt scptd applescript osax pkg mpkg
	dmg kext prefpane saver plugin bundle xpc webloc inetloc fileloc mobileconfig
	ipa crx xpi vsix nupkg wasm node so dylib ko elf macho
]])

---@type table<string, true>
local ACTIVE_CONTENT_EXTENSIONS = set([[
	html htm xhtml shtml xht svg svgz xml xsl xslt mhtml mht
	docm dotm xlsm xltm xlam pptm potm ppam ppsm sldm
	doc dot xls xlt xla ppt pot pps xlsb xltb
	accdb accde accdr accdt vsd vsdm vss vssm vst vstm mpp mpt
	pdf epub ps eps slk iqy oqy rqy wbk
	odt ods odp odb odg odf ott ots otp otg otc otm
]])

---@type string[]
local EXECUTABLE_SIGNATURES = {
	"MZ", "\127ELF",
	"\254\237\250\206", "\254\237\250\207",
	"\206\250\237\254", "\207\250\237\254",
	"\202\254\186\190", "\190\186\254\202",
	"\202\254\186\191", "\191\186\254\202",
	"\000asm",
}

--- Exact serialized Windows Shell Link header and CLSID.
local SHELL_LINK_SIGNATURE = "\076\000\000\000\001\024\002\000\000\000\000\000\192\000\000\000\000\000\000\070"

---@type string[]
local ACTIVE_CONTENT_SIGNATURES = {
	"%PDF-", "%!PS", "\208\207\017\224\161\177\026\225",
	SHELL_LINK_SIGNATURE, "FWS", "CWS", "ZWS",
}

local ACTIVE_MARKUP_TAGS = set([[
	!doctype ?xml ?xml-stylesheet html head body svg script iframe object embed meta
	xsl:stylesheet xsl:transform applet frame frameset link base form
]])

local EXECUTE_PERMISSION_BITS = 0x49 -- 0o111
local MAX_INPUT_LENGTH = 8000
local TEXT_INSPECTION_BYTES = 1024 * 1024
local MAX_REVALIDATION_RETRIES = 3

---@type table<string, true>
local WINDOWS_PATHEXT = IS_WINDOWS
	and set((uv.os_getenv("PATHEXT") or ""):gsub("[.;]", " "):lower())
	or {}

local WINDOWS_RESERVED_NAMES = set("CON PRN AUX NUL CONIN$ CONOUT$")

---@param value any
---@return string
local function inspect_input(value)
	return "<" .. type(value) .. " input>"
end

---@param value any
---@return string
local function printable(value)
	local clean = tostring(value):gsub("%c", "?")
	if #clean > 300 then
		clean = clean:sub(1, 300) .. "..."
	end
	return clean
end

---@param line string
---@return string
local function visible(line)
	line = line:gsub("\r$", "")
	return (line:gsub("%c", function(char)
		if char == "\t" then
			return char
		end
		return ("\\x%02X"):format(char:byte())
	end))
end

---@param path string
---@return boolean
local function is_windows_special_path(path)
	if path:sub(1, 2) == "\\\\"
		or path:sub(1, 4) == "\\??\\"
		or path:sub(1, 8):lower() == "\\device\\"
		or path:match("^//[^/]+") ~= nil
	then
		return true
	end

	local drive = path:match("^/?%a:")
	if drive then
		local next_char = path:sub(#drive + 1, #drive + 1)
		if next_char ~= "/" and next_char ~= "\\" then
			return true -- drive-relative path
		end
		if path:find(":", #drive + 1, true) then
			return true -- alternate data stream
		end
	end

	for component in path:gmatch("[^/\\]+") do
		local stem = (component:match("^([^%.:]+)") or component):gsub("[%s%.]+$", ""):upper()
		if WINDOWS_RESERVED_NAMES[stem] or stem:match("^COM[1-9]$") or stem:match("^LPT[1-9]$") then
			return true
		end
	end
	return false
end

---@param path string
---@return string|nil
local function extension(path)
	local name = fs.basename(path) or path
	if IS_WINDOWS then
		name = name:gsub("[%s.]+$", "")
	end
	local ext = name:match("^.+%.([^.]+)$")
	return ext and ext:lower() or nil
end

---@param path string
---@return integer|nil fd
---@return string|nil err
local function open_readonly(path)
	if IS_WINDOWS then
		return uv.fs_open(path, "r", 0)
	end

	local constants = uv.constants or {}
	local flags = constants.O_RDONLY
	if type(flags) ~= "number" then
		return nil, "safe read-only file-open flag is unavailable"
	end

	local open_flags = flags
	if type(constants.O_NONBLOCK) == "number" then
		open_flags = bor(open_flags, constants.O_NONBLOCK)
	end
	if type(constants.O_NOFOLLOW) == "number" then
		open_flags = bor(open_flags, constants.O_NOFOLLOW)
	end
	return uv.fs_open(path, open_flags, 0)
end

---@param path string
---@param limit integer
---@return string|nil data
---@return uv.fs_stat.result|nil stat
---@return string|nil err
local function read_file(path, limit)
	local fd, open_err = open_readonly(path)
	if not fd then
		return nil, nil, open_err
	end

	local stat, stat_err = uv.fs_fstat(fd)
	if not stat then
		uv.fs_close(fd)
		return nil, nil, stat_err or "cannot inspect opened file"
	end
	if stat.type ~= "file" then
		uv.fs_close(fd)
		return nil, stat, "target changed and is no longer a regular file"
	end

	local data, read_err = uv.fs_read(fd, limit, 0)
	uv.fs_close(fd)
	if data == nil then
		return nil, stat, read_err or "cannot read file"
	end
	return data, stat
end

---@param stat uv.fs_stat.result
---@return url-open.confirm.FileSnapshot
local function file_snapshot(stat)
	local mtime, ctime = stat.mtime, stat.ctime
	return {
		dev = stat.dev,
		ino = stat.ino,
		size = stat.size,
		mode = stat.mode,
		mtime_sec = type(mtime) == "table" and mtime.sec or nil,
		mtime_nsec = type(mtime) == "table" and mtime.nsec or nil,
		ctime_sec = type(ctime) == "table" and ctime.sec or nil,
		ctime_nsec = type(ctime) == "table" and ctime.nsec or nil,
	}
end

---@param before url-open.confirm.FileSnapshot
---@param after url-open.confirm.FileSnapshot
---@return boolean
local function file_snapshot_changed(before, after)
	return before.dev ~= after.dev or before.ino ~= after.ino
		or before.size ~= after.size or before.mode ~= after.mode
		or before.mtime_sec ~= after.mtime_sec or before.mtime_nsec ~= after.mtime_nsec
		or before.ctime_sec ~= after.ctime_sec or before.ctime_nsec ~= after.ctime_nsec
end

--- Remove a leading byte-order mark. UTF-16 input is also flattened by
--- dropping NUL bytes so ASCII signatures remain detectable.
---@param data string
---@return string
local function ascii_head(data)
	if data:sub(1, 3) == "\239\187\191" then
		return data:sub(4)
	end
	if data:sub(1, 4) == "\255\254\000\000" or data:sub(1, 4) == "\000\000\254\255" then
		return (data:sub(5):gsub("\0", ""))
	end
	if data:sub(1, 2) == "\255\254" or data:sub(1, 2) == "\254\255" then
		return (data:sub(3):gsub("\0", ""))
	end
	return data
end

---@param data string
---@return boolean
local function has_executable_signature(data)
	local head = ascii_head(data)
	if head:sub(1, 8) == "#\000\000\000!\000\000\000"
		or head:sub(1, 8) == "\000\000\000#\000\000\000!"
		or head:sub(1, 4) == "#\000!\000"
		or head:sub(1, 4) == "\000#\000!"
	then
		head = head:gsub("\0", "")
	end

	-- Rust's inner attribute '#![' is not a shebang.
	if head:match("^#!%s*[%w_./~-]") then
		return true
	end
	for _, signature in ipairs(EXECUTABLE_SIGNATURES) do
		if data:sub(1, #signature) == signature then
			return true
		end
	end
	return false
end

--- Detect active markup even when the file has no extension or was renamed.
---@param data string
---@return boolean
local function has_active_markup(data)
	local sample = ascii_head(data:sub(1, 65536))
	if not sample:find("<", 1, true) then
		return false
	end

	for tag in sample:lower():gmatch("<([!?%a][%w:?!%-]*)[%s/>?]") do
		if ACTIVE_MARKUP_TAGS[tag] then
			return true
		end
	end
	return false
end

--- Binary signatures used to choose a handler and protect binary file views.
---@type string[]
local BINARY_SIGNATURES = {
	"\137PNG\r\n\026\n", "\255\216\255", "GIF87a", "GIF89a",
	"II\042\000", "MM\000\042", "PK\003\004", "PK\005\006", "PK\007\008",
	"\031\139", "BZh", "\2537zXZ\000", "\040\181\047\253",
	"\004\034\077\030", "7z\188\175\039\028", "Rar!\026\007",
	"OggS", "fLaC", "ID3", "MThd", "\255\251", "\255\250", "\255\243",
	"\255\242", "\255\241", "\255\249", "FWS", "CWS", "ZWS",
	SHELL_LINK_SIGNATURE, "\000\000\001\186", "\000\000\001\179",
	"%PDF-", "wOFF", "wOF2", "\208\207\017\224\161\177\026\225",
}

---@param data string
---@param offset integer 1-based byte offset
---@return integer|nil
local function uint32_le(data, offset)
	if #data < offset + 3 then
		return nil
	end
	local b1, b2, b3, b4 = data:byte(offset, offset + 3)
	return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

---@param data string
---@return boolean
local function is_bmp(data)
	if data:sub(1, 2) ~= "BM" or #data < 26 then
		return false
	end

	local file_size = uint32_le(data, 3)
	local pixel_offset = uint32_le(data, 11)
	local dib_size = uint32_le(data, 15)
	local valid_dib = dib_size == 12 or dib_size == 40 or dib_size == 52
		or dib_size == 56 or dib_size == 64 or dib_size == 108 or dib_size == 124
	if not valid_dib then
		return false
	end

	local header_end = 14 + dib_size
	return file_size ~= nil and pixel_offset ~= nil
		and file_size >= header_end and pixel_offset >= header_end and pixel_offset <= file_size
end

---@param data string
---@return boolean
local function is_riff(data)
	if data:sub(1, 4) ~= "RIFF" and data:sub(1, 4) ~= "RIFX" then
		return false
	end
	local form = data:sub(9, 12)
	return form == "WEBP" or form == "WAVE" or form == "AVI "
		or form == "AIFF" or form == "AIFC" or form == "RMID" or form == "ACON"
end

---@param data string
---@return boolean
local function is_binary(data)
	local bom4, bom2 = data:sub(1, 4), data:sub(1, 2)
	if bom4 == "\255\254\000\000" or bom4 == "\000\000\254\255"
		or bom2 == "\255\254" or bom2 == "\254\255"
	then
		return false
	end
	if is_bmp(data) or is_riff(data) then
		return true
	end

	-- PDF allows a short preamble before its identifying header.
	if data:sub(1, 1024):find("%PDF-", 1, true) then
		return true
	end
	for _, signature in ipairs(EXECUTABLE_SIGNATURES) do
		if data:sub(1, #signature) == signature then
			return true
		end
	end
	for _, signature in ipairs(BINARY_SIGNATURES) do
		if data:sub(1, #signature) == signature then
			return true
		end
	end
	if data:sub(5, 8) == "ftyp" or data:find("\0", 1, true) then
		return true
	end

	local _, controls = data:gsub("[\1-\8\11\14-\31\127]", "")
	return (#data < 256 and controls > 0) or controls > #data * 0.01
end

--- Decide whether a text file must stay in url-open instead of using its handler.
---@param path string
---@param stat uv.fs_stat.result
---@param head string
---@return string|nil reason
local function unsafe_reason(path, stat, head)
	local ext = extension(path)
	if has_executable_signature(head) then
		return "This file appears to be an executable or script."
	end
	local preamble = head:sub(1, 1024)
	for _, signature in ipairs(ACTIVE_CONTENT_SIGNATURES) do
		if head:sub(1, #signature) == signature then
			return "This file format may contain active content."
		end
	end

	if preamble:find("%PDF-", 1, true) then
		return "PDF files can contain active actions or embedded scripts."
	end
	if preamble:find("%!PS", 1, true) then
		return "PostScript files can contain executable instructions."
	end
	if preamble:find("<", 1, true) and has_active_markup(head) then
		return "This file appears to contain active web or XML content."
	end
	if not IS_WINDOWS and type(stat.mode) == "number"
		and band(stat.mode, EXECUTE_PERMISSION_BITS) ~= 0
	then
		-- Executable bit alone is noisy for plain source files (e.g. .rs with +x).
		-- Only warn when the content looks executable (script/binary/signature).
		if head:sub(1, 2) == "#!" or has_executable_signature(head) or is_binary(head) then
			return "This file is marked as executable."
		end
	end
	if ext then
		if EXECUTABLE_EXTENSIONS[ext] or WINDOWS_PATHEXT[ext] then
			return "Files with the ." .. ext .. " extension can run or install code."
		end
		if ACTIVE_CONTENT_EXTENSIONS[ext] then
			return "Files with the ." .. ext .. " extension may contain active content or macros."
		end
	end
end

---@param url string
---@return string description
---@return string|nil host
local function describe_url(url)
	local lines = {}
	local authority = url:match("^[%a][%w+%.%-]*://([^/?#]*)")
	local host

	if authority then
		local at = authority:find("@", 1, true)
		host = at and authority:sub(at + 1) or authority
		lines[#lines + 1] = "Host: " .. printable(host)

		if at then
			lines[#lines + 1] = "The address has extra text before the host. Check that it points to the site you expect."
		end
		if host:find("[\128-\255]") or host:lower():find("xn--", 1, true) then
			lines[#lines + 1] = "The host uses non-ASCII or punycode characters. Make sure it is the site you expect."
		end
	end

	lines[#lines + 1] = "Target: " .. printable(url)
	return table.concat(lines, "\n"), host
end

-------------------------------------------------------------------------------
-- URL parsing
-------------------------------------------------------------------------------

---@type table<string, true>
local LINK_SCHEMES = set("http https ftp ftps mailto tel sms")

---@type table<string, true>
local BLOCKED_SCHEMES = set([[
	javascript vbscript data blob about jar mhtml shell msdt ms-msdt
	search-ms ms-search ms-officecmd ms-appinstaller ms-cxh ms-cxh-full
]])

---@param value string
---@return boolean
local function valid_port(value)
	if value == "" or #value > 5 or not value:match("^%d+$") then
		return false
	end
	local port = tonumber(value)
	return port ~= nil and port >= 0 and port <= 65535
end

---@param address string
---@return boolean
local function valid_ipv4(address)
	if not address:match("^%d+%.%d+%.%d+%.%d+$") then
		return false
	end

	local count = 0
	for octet in address:gmatch("[^.]+") do
		count = count + 1
		local value = tonumber(octet)
		if not value or #octet > 3 or (#octet > 1 and octet:sub(1, 1) == "0") or value > 255 then
			return false
		end
	end
	return count == 4
end

---@param address string
---@return boolean
local function valid_ipv6(address)
	if address == "" or address:find("[^%x:%.]") or address:find(":::", 1, true) then
		return false
	end
	if address:sub(1, 1) == ":" and address:sub(1, 2) ~= "::" then
		return false
	end
	if address:sub(-1) == ":" and address:sub(-2) ~= "::" then
		return false
	end

	local compression = address:find("::", 1, true)
	if compression and address:find("::", compression + 2, true) then
		return false
	end

	local groups = 0
	local final_part = address:match("([^:]+)$")
	for part in address:gmatch("[^:]+") do
		if part:find(".", 1, true) then
			if part ~= final_part or address:sub(-1) == ":" or not valid_ipv4(part) then
				return false
			end
			groups = groups + 2
		elseif #part > 4 then
			return false
		else
			groups = groups + 1
		end
	end
	return (compression and groups < 8) or (not compression and groups == 8)
end

---@param host string
---@return boolean
local function ends_in_numeric_label(host)
	local final_label = host:match("([^.]+)$")
	return final_label ~= nil
		and (final_label:match("^%d+$") ~= nil or final_label:match("^0[xX]%x*$") ~= nil)
end

---@param value string
---@return boolean
local function valid_userinfo(value)
	if value == "" then
		return false
	end

	local index = 1
	while index <= #value do
		local byte = value:byte(index)
		if byte == 37 then
			local escape = value:sub(index + 1, index + 2)
			if #escape ~= 2 or not escape:match("^%x%x$") then
				return false
			end
			index = index + 3
		elseif (byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 90)
			or (byte >= 97 and byte <= 122)
			or byte == 45 or byte == 46 or byte == 95 or byte == 126
			or byte == 33 or byte == 36 or byte == 38 or byte == 39
			or byte == 40 or byte == 41 or byte == 42 or byte == 43
			or byte == 44 or byte == 59 or byte == 61 or byte == 58
		then
			index = index + 1
		else
			return false
		end
	end
	return true
end

---@param authority string
---@return boolean
local function valid_authority(authority)
	local at = authority:find("@", 1, true)
	if at and (at == 1 or at == #authority or authority:find("@", at + 1, true)
		or not valid_userinfo(authority:sub(1, at - 1)))
	then
		return false
	end

	local host = at and authority:sub(at + 1) or authority
	if host == "" or host:find("[%s%c/%?#\\]") then
		return false
	end
	if host:sub(1, 1) == "[" then
		local close = host:find("]", 2, true)
		if not close or not valid_ipv6(host:sub(2, close - 1)) then
			return false
		end
		local suffix = host:sub(close + 1)
		if suffix == "" then
			return true
		end
		local port = suffix:match("^:(%d+)$")
		return port ~= nil and valid_port(port)
	end
	if host:find("[%[%]]") then
		return false
	end

	local name, port = host:match("^(.-):(%d+)$")
	if host:find(":", 1, true) then
		if not name or name == "" or not port or name:find(":", 1, true) or not valid_port(port) then
			return false
		end
		host = name
	end
	if host == "" or host:find([=[[%s%c/%?#\\@%%<>`{}|^]]=])
		or host:find('"', 1, true) or host:find("'", 1, true) or host:find("%.%.")
	then
		return false
	end

	local without_root_dot = host:gsub("%.$", "")
	if without_root_dot == "" or #without_root_dot > 253 or without_root_dot:sub(1, 1) == "." then
		return false
	end
	if ends_in_numeric_label(without_root_dot) and not valid_ipv4(without_root_dot) then
		return false
	end
	for label in without_root_dot:gmatch("[^.]+") do
		if #label > 63 or label:match("^%-") or label:match("%-$")
			or label:find("[^%w%-\128-\255]")
		then
			return false
		end
	end
	return true
end

---@param url string
---@param reason string
---@param unsafe? boolean
---@return url-open.confirm.BlockedPlan
local function blocked_url_plan(url, reason, unsafe)
	return {
		action = "blocked",
		text = url,
		target = url,
		source_kind = "url",
		unsafe = unsafe,
		reason = reason,
	}
end

---@param url string
---@param scheme string
---@return url-open.confirm.Plan
local function plan_url(url, scheme)
	if BLOCKED_SCHEMES[scheme] then
		return blocked_url_plan(url, "This link can carry code or privileged actions.", true)
	end

	local authority = url:match("^[%a][%w+%.%-]*://([^/?#]*)")
	local requires_authority = scheme == "http" or scheme == "https" or scheme == "ftp" or scheme == "ftps"
	if (requires_authority and (not authority or not valid_authority(authority)))
		or (authority ~= nil and authority ~= "" and not valid_authority(authority))
	then
		return blocked_url_plan(url, "This link does not have a valid host.")
	end
	if authority and authority:find("\\", 1, true) then
		return blocked_url_plan(url, "This link contains an invalid character in its host.")
	end

	local description, host = describe_url(url)
	local is_standard_link = LINK_SCHEMES[scheme]
	local title = is_standard_link and "OPEN LINK" or "OPEN EXTERNAL APP"
	local question = is_standard_link
		and "Open this link with its default application?"
		or "This link may open an application on your computer."

	---@type url-open.confirm.SystemPlan
	local plan = {
		action = "os",
		target = url,
		source_kind = "url",
		prompt = {
			title = title,
			text = question .. "\n\n" .. description,
			host = host and printable(host) or nil,
			target = printable(url),
			default_yes = config.confirm.default_yes == true,
		},
	}
	plan.fallback = function()
		return blocked_url_plan(url, "No application is available for this link.")
	end
	return plan
end

--- Resolve a local file: URL. Remote hosts and malformed URLs are rejected.
---@param url string
---@return string|nil path
---@return string|nil reason
local function file_url_to_path(url)
	if url:find("%s") or url:find("\\", 1, true) then
		return nil, "This file link contains spaces or invalid characters."
	end

	local ok, uri = pcall(vim.uri.parse, url)
	if not ok or type(uri) ~= "table" or uri.scheme ~= "file" then
		return nil, "This file link is malformed."
	end

	local host = uri.host or ""
	if host ~= "" and host:lower() ~= "localhost" then
		return nil, "Links to files on other computers are not supported."
	end

	local path = uri.path or ""
	if path == "" or path:sub(1, 1) ~= "/" then
		return nil, "This file link does not point to an absolute path."
	end

	local percent = path:find("%", 1, true)
	while percent do
		local escape = path:sub(percent + 1, percent + 2)
		if #escape ~= 2 or not escape:match("^%x%x$") then
			return nil, "This file link contains invalid percent-encoding."
		end
		percent = path:find("%", percent + 3, true)
	end

	local filename = uri_to_fname(url)
	if filename:find("%c") then
		return nil, "This file link points to a path with unsupported characters."
	end
	if IS_WINDOWS and filename:match("^[\\/][\\/]" ) then
		return nil, "For safety, network and device paths are not opened."
	end
	return filename
end

-------------------------------------------------------------------------------
-- Planning: decide WHAT to do. This section never opens or launches anything.
-------------------------------------------------------------------------------

---@param text string
---@param reason string
---@return url-open.confirm.BlockedPlan
local function blocked_plan(text, reason)
	return { action = "blocked", text = text, reason = reason }
end

---@param opts { target: string, size?: integer, reason: string, unsafe?: boolean, binary?: boolean }
---@return url-open.confirm.BufferPlan
local function view_plan(opts)
	return {
		action = "view",
		target = opts.target,
		size = opts.size,
		reason = opts.reason,
		unsafe = opts.unsafe,
		binary = opts.binary,
	}
end

---@param plan url-open.confirm.Plan
---@param path string
---@param identity url-open.confirm.FileSnapshot
---@param fingerprint? string
---@return url-open.confirm.Plan
local function as_file_plan(plan, path, identity, fingerprint)
	plan.target = plan.target or path
	plan.source_kind = "file"
	plan.identity = identity
	plan.fingerprint = fingerprint
	return plan
end

---@class (local) url-open.confirm.os_plan.Opts
---@field target string
---@field title string
---@field question string
---@field fallback fun(): url-open.confirm.Plan
---@field source_kind "file"|"directory"
---@field identity? url-open.confirm.FileSnapshot
---@field fingerprint? string
---@field binary? boolean
---@field unsafe? boolean
---@field revalidate? fun(): url-open.confirm.Plan
---@field default_yes? boolean

---@param opts url-open.confirm.os_plan.Opts
---@return url-open.confirm.SystemPlan
local function os_plan(opts)
	local shown = printable(opts.target)
	local default_yes = opts.default_yes
	if default_yes == nil then
		default_yes = config.confirm.default_yes
	end
	---@type url-open.confirm.SystemPlan
	return {
		action = "os",
		target = opts.target,
		source_kind = opts.source_kind,
		fallback = opts.fallback,
		identity = opts.identity,
		fingerprint = opts.fingerprint,
		binary = opts.binary,
		unsafe = opts.unsafe,
		revalidate = opts.revalidate,
		prompt = {
			title = opts.title,
			text = opts.question .. "\n\nTarget: " .. shown,
			target = shown,
			default_yes = default_yes == true,
			warning = opts.unsafe,
		},
	}
end


---@type fun(path: string): url-open.confirm.Plan
local plan_path

---@type table<string, true>
local BUNDLE_DIRECTORY_EXTENSIONS = set([[
	app bundle framework plugin kext workflow action saver prefpane xpc appex wdgt pkg mpkg
]])

---@param dir string canonical directory path
---@param stat uv.fs_stat.result
---@return url-open.confirm.SystemPlan
local function plan_directory(dir, stat)
	local ext = extension(dir)
	local is_bundle = (ext and BUNDLE_DIRECTORY_EXTENSIONS[ext])
		or (IS_WINDOWS and dir:find("%.[%w%-]+%b{}$") ~= nil)
	local target = is_bundle and fs.dirname(dir) or dir
	return os_plan({
		target = target,
		title = "OPEN FOLDER",
		question = "Open this folder in the default file manager?",
		fallback = function()
			return blocked_plan(target, "Could not open this folder in the file manager.")
		end,
		source_kind = "directory",
		identity = file_snapshot(stat),
	})
end

---@param path string canonical path
---@param stat uv.fs_stat.result
---@return url-open.confirm.Plan
local function plan_file(path, stat)
	local head, opened_stat = read_file(path, TEXT_INSPECTION_BYTES)
	if not head or not opened_stat then
		return as_file_plan(
			view_plan({
				target = path,
				size = stat.size,
				reason = "url-open could not safely inspect this file. It may be executable or contain active content.",
				unsafe = true,
				binary = true,
			}),
			path,
			file_snapshot(stat)
		)
	end

	local fingerprint = vim.fn.sha256(head)
	local binary = is_binary(head)

	-- Detect replacement between path resolution and open/fstat.
	if stat.dev and stat.ino and opened_stat.dev and opened_stat.ino
		and (stat.dev ~= opened_stat.dev or stat.ino ~= opened_stat.ino)
	then
		return as_file_plan(
			view_plan({
				target = path,
				size = opened_stat.size,
				reason = "This file changed while it was being checked.",
				unsafe = true,
				binary = binary,
			}),
			path,
			file_snapshot(opened_stat),
			fingerprint
		)
	end

	stat = opened_stat
	local identity = file_snapshot(stat)
	local reason = unsafe_reason(path, stat, head)
	if reason then
		local plan = view_plan({
			target = path,
			size = stat.size,
			reason = reason,
			unsafe = true,
			binary = binary,
		})
		return as_file_plan(plan, path, identity, fingerprint)
	end

	return os_plan({
		target = path,
		title = "OPEN FILE",
		question = "Open this file with its default application?",
		fallback = function()
			local fallback
			if binary then
				local message = "No application is available to open this binary file."
				fallback = blocked_plan(message, message)
			else
				fallback = view_plan({
					target = path,
					size = stat.size,
					reason = "No application could open this file.",
					unsafe = false,
					binary = false,
				})
			end
			fallback = as_file_plan(fallback, path, identity, fingerprint)
			fallback.revalidate = function()
				local fresh = plan_path(path)
				if fresh.action == "os" and fresh.source_kind == "file" and fresh.fallback then
					return fresh.fallback()
				end
				return fresh
			end
			return fallback
		end,
		source_kind = "file",
		identity = identity,
		fingerprint = fingerprint,
		binary = binary,
	})
end

--- Describe a failed path lookup without treating every error as "missing".
---@param target string
---@param err any
---@return url-open.confirm.Plan
local function access_error_plan(target, err)
	local text = tostring(err or "")
	if text:find("ENOENT", 1, true) or text:find("ENOTDIR", 1, true)
		or text:find("no such file or directory", 1, true) or text:find("not a directory", 1, true)
	then
		return { action = "cancelled", target = target, reason = "This path does not exist." }
	end
	return blocked_plan(
		target,
		"url-open could not access this path. Check that it exists and that you have permission to read it."
	)
end

plan_path = function(path)
	if IS_WINDOWS and is_windows_special_path(path) then
		return blocked_plan(path, "For safety, network and device paths are not opened.")
	end

	local normalized = fs.normalize(path)
	local real, real_err = uv.fs_realpath(normalized)
	if not real then
		return access_error_plan(normalized, real_err)
	end
	if real:find("%c") then
		return blocked_plan(visible(real), "This path contains characters that cannot be safely displayed or opened.")
	end

	local stat, stat_err = uv.fs_stat(real)
	if not stat then
		return access_error_plan(real, stat_err)
	end

	local plan
	if stat.type == "directory" then
		plan = plan_directory(real, stat)
	elseif stat.type == "file" then
		plan = plan_file(real, stat)
	else
		return blocked_plan(
			real .. "\n\nType: " .. tostring(stat.type) .. "\nSize: " .. tostring(stat.size),
			"This is a special filesystem item, not a regular file, so its contents will not be opened."
		)
	end

	-- Revalidate safe and unsafe plans alike while the confirmation is open.
	plan.revalidate = function()
		return plan_path(path)
	end
	return plan
end

--- Decide what to do with a URL or path without performing the action.
---@param input any
---@return url-open.confirm.Plan
function M.plan(input)
	if type(input) ~= "string" then
		return blocked_plan(inspect_input(input), "Please provide a URL or file path.")
	end
	if input == "" then
		return blocked_plan("", "No URL or file path was provided.")
	end
	if #input > MAX_INPUT_LENGTH then
		return blocked_plan(input:sub(1, MAX_INPUT_LENGTH) .. "...", "This URL or file path is too long to display safely.")
	end
	if input:find("%c") then
		return blocked_plan(input, "This URL or file path contains unsupported control characters.")
	end
	if IS_WINDOWS and is_windows_special_path(input) then
		return blocked_plan(input, "For safety, network and device paths are not opened.")
	end

	-- Protocol-relative links are treated as HTTPS, then validated below.
	if input:sub(1, 2) == "//" then
		if not input:match("^//[^/%?#\\%s]") then
			return blocked_plan(input, "This link does not have a valid host.")
		end
		input = "https:" .. input
	end

	local scheme = input:match("^(%a[%w+%.%-]*):")
	-- POSIX permits ':' in filenames. Preserve an existing colon:name path.
	if scheme and not IS_WINDOWS then
		local candidate = scheme:lower()
		local known = candidate == "file" or LINK_SCHEMES[candidate] or BLOCKED_SCHEMES[candidate]
		if not known and uv.fs_stat(input) then
			return plan_path(input)
		end
	end
	-- C:\path and C:/path are Windows paths, not URL schemes.
	if IS_WINDOWS and scheme and #scheme == 1 then
		scheme = nil
	end
	if not scheme then
		return plan_path(input)
	end

	scheme = scheme:lower()
	if scheme == "file" then
		local path, reason = file_url_to_path(input)
		return path and plan_path(path) or blocked_plan(input, reason or "This file link is invalid.")
	end
	if input:find("%s") or input:find("\\", 1, true) then
		return blocked_plan(input, "This link contains spaces or invalid characters.")
	end
	return plan_url(input, scheme)
end

-------------------------------------------------------------------------------
-- Effects: display content or open an approved target
-------------------------------------------------------------------------------




--- Open an unsafe regular file in a new split using its normal named buffer.
--- Text remains editable; binary or uninspectable data is read-only.
---@param plan url-open.confirm.BufferPlan
---@return boolean ok
---@return string|nil err
local function open_file_buffer(plan)
	local data, stat = read_file(plan.target, TEXT_INSPECTION_BYTES)
	local expected_stat = stat
	local binary = plan.binary == true
	if data and stat then
		if (plan.identity and file_snapshot_changed(plan.identity, file_snapshot(stat)))
			or (plan.fingerprint and vim.fn.sha256(data) ~= plan.fingerprint)
		then
			return false, "This file changed after you confirmed. For safety, it was not opened."
		end
		binary = binary or is_binary(data)
	else
		-- Inspection failure is fail-closed: only show a still-regular file, read-only.
		expected_stat = uv.fs_stat(plan.target)
		if not expected_stat or expected_stat.type ~= "file" then
			return false, "This item is no longer a regular file, so it was not opened."
		end
		if plan.identity and file_snapshot_changed(plan.identity, file_snapshot(expected_stat)) then
			return false, "This file changed after you confirmed and could not be verified again. It was not opened."
		end
		binary = true
	end

	local buf = vim.fn.bufadd(plan.target)
	if buf == 0 or not api.nvim_buf_is_valid(buf) then
		return false, "url-open could not prepare this file to open."
	end
	if vim.bo[buf].buftype ~= "" then
		return false, "url-open cannot use this path because it is already associated with a special buffer."
	end
	vim.bo[buf].buflisted = true
	vim.bo[buf].modeline = false
	vim.bo[buf].binary = binary

	-- Use Neovim's normal file reader, then display the named buffer in a split.
	local old_modelines, old_exrc = vim.o.modelines, vim.o.exrc
	vim.o.modelines, vim.o.exrc = 0, false
	local ok, win = pcall(function()
		vim.fn.bufload(buf)
		if not api.nvim_buf_is_loaded(buf) then
			error("url-open could not load the file buffer")
		end

		local loaded_stat = uv.fs_stat(plan.target)
		if not loaded_stat or loaded_stat.type ~= "file" then
			error("file disappeared while url-open was loading it")
		end
		if expected_stat and file_snapshot_changed(file_snapshot(expected_stat), file_snapshot(loaded_stat)) then
			error("file changed while url-open was loading it")
		end
		return api.nvim_open_win(buf, true, { split = config.confirm.split or "right" })
	end)
	vim.o.modelines, vim.o.exrc = old_modelines, old_exrc
	if not ok or win == 0 then
		return false, "url-open could not open a new window for this file."
	end

	if binary then
		vim.bo[buf].modifiable = false
		vim.bo[buf].readonly = true
	end
	return true
end


--- Execute an approved plan. An OS-handler failure returns a separately
--- confirmable fallback plan instead of opening it silently.
---@param plan url-open.confirm.Plan
---@param cmd? string[]
---@param on_done fun(ok: boolean, err: string|nil, result_plan: url-open.confirm.Plan|nil)
local function execute(plan, cmd, on_done)
	if plan.action == "os" then
		---@cast plan url-open.confirm.SystemPlan
		require("url-open.opener.system").open(plan.target, { cmd = cmd }, function(ok, result)
			if ok then
				on_done(true, nil, plan)
			else
				on_done(false, result, plan.fallback and plan.fallback() or nil)
			end
		end)
		return
	end
	if plan.action == "view" then
		---@cast plan url-open.confirm.BufferPlan
		local ok, err = open_file_buffer(plan)
		on_done(ok, err, ok and plan or nil)
		return
	end

	on_done(false, plan.reason or plan.text or "This target cannot be opened.", nil)
end

-------------------------------------------------------------------------------
-- Confirmation and revalidation
-------------------------------------------------------------------------------

---@param plan url-open.confirm.Plan
---@param label string
---@param changed boolean
---@return url-open.confirm.Prompt
local function prompt_for_plan(plan, label, changed)
	local prefix = changed
		and "This target changed since you last reviewed it. Please check the updated details.\n\n"
		or ""

	if plan.action == "os" and plan.prompt then
		---@cast plan url-open.confirm.SystemPlan
		return {
			title = plan.prompt.title,
			host = plan.prompt.host,
			target = plan.prompt.target,
			warning = plan.prompt.warning,
			text = prefix .. plan.prompt.text,
			default_yes = plan.prompt.default_yes,
		}
	end

	if plan.action == "view" then
		---@cast plan url-open.confirm.BufferPlan
		local reason = plan.reason or "url-open could not verify this file."
		local unsafe_file = plan.unsafe == true and plan.source_kind == "file"
		local target = printable(plan.target or label)
		return {
			title = plan.unsafe and "SECURITY WARNING" or "OPEN IN NEOVIM",
			warning = plan.unsafe,
			unsafe_file = unsafe_file,
			text = prefix .. printable(reason)
				.. "\n\nTarget: " .. target
				.. "\n\nOpen this file in Neovim?",
			target = target,
			default_yes = config.confirm.default_yes == true,
		}
	end

	local reason = plan.reason or "url-open could not verify this target."
	local target = printable(plan.target or label)
	return {
		title = plan.unsafe and "BLOCKED TARGET" or "SHOW AS TEXT",
		warning = plan.unsafe == true,
		text = prefix .. printable(reason)
			.. "\n\nTarget: " .. target
			.. "\n\nShow this information with url-open?",
		target = target,
		default_yes = config.confirm.default_yes == true,
	}
end

---@param plan url-open.confirm.Plan
---@return url-open.confirm.Plan fresh
local function revalidate_plan(plan)
	if not plan.revalidate then
		return plan
	end
	local ok, fresh = pcall(plan.revalidate)
	if not ok or type(fresh) ~= "table" then
		return blocked_plan(plan.target or "", "url-open could not verify this target again.")
	end
	return fresh
end

---@param before url-open.confirm.Plan
---@param after url-open.confirm.Plan
---@return boolean
local function plan_changed(before, after)
	if before.action ~= after.action or before.source_kind ~= after.source_kind
		or before.target ~= after.target
	then
		return true
	end
	if before.fingerprint ~= after.fingerprint or before.unsafe ~= after.unsafe
		or before.binary ~= after.binary
	then
		return true
	end
	if (before.identity == nil) ~= (after.identity == nil) then
		return true
	end
	return before.identity ~= nil and after.identity ~= nil
		and file_snapshot_changed(before.identity, after.identity)
end

---@param plan url-open.confirm.BufferPlan
---@return url-open.confirm.SystemPlan
local function unsafe_system_plan(plan)
	local target = plan.target
	return os_plan({
		target = target,
		title = "OPEN WITH DEFAULT APPLICATION",
		question = printable(plan.reason or "This file may contain active content.")
			.. "\n\nOpen this file with the default application? (unsafe)",
		fallback = function()
			return plan
		end,
		source_kind = "file",
		identity = plan.identity,
		fingerprint = plan.fingerprint,
		binary = plan.binary,
		unsafe = true,
		default_yes = false,
		revalidate = function()
			local fresh = plan_path(target)
			if fresh.action == "cancelled" then
				return fresh
			end
			if fresh.action == "view" and fresh.source_kind == "file"
				and fresh.target == target and fresh.fingerprint == plan.fingerprint
				and fresh.identity and plan.identity
				and not file_snapshot_changed(plan.identity, fresh.identity)
			then
				return unsafe_system_plan(fresh)
			end
			return fresh
		end,
	})
end

-------------------------------------------------------------------------------
-- Public entry point
-------------------------------------------------------------------------------

--- Open links/files/folders. Every target is confirmed before any action.
---
--- on_done is called exactly once with:
---   "ok"        handed to the system handler / opened in Neovim
---   "cancelled" declined
---   "error"     could not be opened safely
---@param input any URL or path
---@param opts? url-open.opener.SystemOpts
---@param on_done? url-open.confirm.DoneCallback
---@return nil
function M.open(input, opts, on_done)
	if type(opts) == "function" then
		on_done = opts
		opts = nil
	end

	local completed = false

	---@param status url-open.confirm.Status
	---@param message string
	local function finish(status, message)
		if completed then
			return
		end
		completed = true
		if on_done then
			on_done(status, message)
		end
	end

	-- Confirmations are asynchronous; protect callbacks that resume later.
	---@param prompt url-open.confirm.Prompt
	---@param on_choice fun(choice: boolean|string)
	local function ask(prompt, on_choice)
		local ok, err = pcall(ui.confirm, prompt, function(choice)
			local continued, continue_err = pcall(on_choice, choice)
			if not continued then
				finish("error", "url-open could not complete this request: " .. printable(continue_err))
			end
		end, printable)
		if not ok then
			finish("error", "url-open could not show the confirmation window: " .. printable(err))
		end
	end

	local ok, plan = pcall(M.plan, input)
	if not ok then
		finish("error", "url-open could not safely check this target: " .. printable(plan))
		return
	end

	local label = printable(plan.target or (type(input) == "string" and input or inspect_input(input)))

	---@param p url-open.confirm.Plan
	---@param missing_reason string
	---@return string|nil
	local function blocked_reason(p, missing_reason)
		if p.action == "cancelled" then
			return missing_reason
		end
		if p.action == "blocked" then
			return p.reason or p.text or ("This target cannot be opened: " .. label)
		end
	end

	local err = blocked_reason(plan, "Could not find this path: " .. label)
	if err then
		finish("error", err)
		return
	end

	local run_approved

	local function confirm_plan(next_plan, retries, changed)
		ask(prompt_for_plan(next_plan, label, changed), function(choice)
			if choice == "os" then
				---@cast next_plan url-open.confirm.BufferPlan
				run_approved(unsafe_system_plan(next_plan), retries)
			elseif choice == true then
				run_approved(next_plan, retries)
			else
				finish("cancelled", "Opening cancelled: " .. label)
			end
		end)
	end

	---@param approved url-open.confirm.Plan
	---@param retries integer
	run_approved = function(approved, retries)
		local current = revalidate_plan(approved)
		local current_err = blocked_reason(current, "This path no longer exists: " .. label)
		if current_err then
			finish("error", current_err)
			return
		end

		if plan_changed(approved, current) then
			if retries >= MAX_REVALIDATION_RETRIES then
				finish("error", "This target kept changing while you were reviewing it, so nothing was opened: " .. label)
				return
			end
			confirm_plan(current, retries + 1, true)
			return
		end

		execute(current, opts and opts.cmd or config.cmd, function(opened, open_err, result_plan)
			if not opened and current.action == "view" and current.revalidate then
				-- Detect a change between the last validation and the final file read.
				local fresh = revalidate_plan(current)
				local fresh_err = blocked_reason(fresh, "This path no longer exists: " .. label)
				if fresh_err then
					finish("error", fresh_err)
					return
				end
				if plan_changed(current, fresh) then
					if retries >= MAX_REVALIDATION_RETRIES then
						finish("error", "This target kept changing while it was being opened, so no further action was taken: " .. label)
						return
					end
					confirm_plan(fresh, retries + 1, true)
					return
				end
			end

			if not opened and result_plan then
				if result_plan.action == "blocked" then
					finish("error", result_plan.reason or result_plan.text or ("Could not open " .. label .. "."))
					return
				end
				-- Falling back to Neovim is a separate action and needs approval.
				confirm_plan(result_plan, retries, false)
				return
			end

			if not opened then
				finish("error", "Could not open " .. label .. (open_err and (": " .. printable(open_err)) or "."))
				return
			end

			local actual = result_plan or current
			if actual.action == "os" then
				finish("ok", "Opened with the default application: " .. label)
			else
				finish("ok", "Opened in Neovim: " .. label)
			end
		end)
	end

	confirm_plan(plan, 0, false)
end

return M
