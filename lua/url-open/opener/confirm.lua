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
---   vim.api.nvim_set_hl(0, "UrlOpenFloatTitle", { fg = "#D8D2C7", bold = true })
---
--- TRUST BOUNDARY
---   This is a practical denylist, not a sandbox. Normal autocmds, plugins,
---   LSPs, and external handlers can still run their own code. Use OS-level
---   sandboxing for hostile files.
---
--- USAGE
---   require("url-open").setup({ opener = { split = "right", default_yes = false } })
---   require("opener").open("https://neovim.io")

local vim = vim
local uv = vim.uv or vim.loop
local api = vim.api
local fs = vim.fs
local bit = require("bit")
local band, bor = bit.band, bit.bor
local uri_to_fname = vim.uri_to_fname

local sysname = uv.os_uname().sysname:lower()
local IS_WINDOWS = not not (sysname:find('windows') or sysname:find('mingw'))


---@alias url-open.confirm.Status "ok"|"text"|"cancelled"|"error"
---@alias url-open.confirm.DoneCallback fun(status: url-open.confirm.Status, message: string)

---@class url-open.confirm.FileIdentity
---@field dev? number
---@field ino? number
---@field size? number
---@field mode? integer
---@field mtime_sec? number
---@field mtime_nsec? number
---@field ctime_sec? number
---@field ctime_nsec? number

---@class url-open.confirm.PlanPrompt
---@field text string
---@field host? string
---@field target? string
---@field title? string
---@field warning? boolean
---@field unsafe_file? boolean
---@field default_yes boolean

---@class url-open.confirm.PlanBase
---@field target? string
---@field size? number
---@field reason? string
---@field source_kind? "url"|"file"|"directory"
---@field identity? url-open.confirm.FileIdentity
---@field fingerprint? string
---@field unsafe? boolean
---@field binary? boolean
---@field prompt? url-open.confirm.PlanPrompt
---@field revalidate? fun(): url-open.confirm.Plan

---@class url-open.confirm.CancelledPlan: url-open.confirm.PlanBase
---@field action "cancelled"

---@class url-open.confirm.TextPlan: url-open.confirm.PlanBase
---@field action "text"
---@field text string

---@class url-open.confirm.ViewPlan: url-open.confirm.PlanBase
---@field action "view"
---@field target string
---@field size? number

---@class url-open.confirm.OSPlan: url-open.confirm.PlanBase
---@field action "os"
---@field target string
---@field source_kind "url"|"file"|"directory"
---@field prompt url-open.confirm.PlanPrompt
---@field fallback? fun(): url-open.confirm.Plan

---@alias url-open.confirm.Plan url-open.confirm.OSPlan|url-open.confirm.ViewPlan|url-open.confirm.TextPlan|url-open.confirm.CancelledPlan

local M = {}

local Config = require("url-open.config")
local config = Config.current

require("url-open.highlights").ensure("opener")

local function confirm_opts()
	return config.confirm
end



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
local MAX_DIRECTORY_ENTRIES = 500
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
	local flags, nonblock, nofollow = constants.O_RDONLY, constants.O_NONBLOCK, constants.O_NOFOLLOW
	if type(flags) ~= "number" or type(nonblock) ~= "number" or type(nofollow) ~= "number" then
		return nil, "safe nonblocking no-follow file-open flags are unavailable"
	end
	return uv.fs_open(path, bor(flags, nonblock, nofollow), 0)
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
---@return url-open.confirm.FileIdentity
local function file_identity(stat)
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

---@param before url-open.confirm.FileIdentity
---@param after url-open.confirm.FileIdentity
---@return boolean
local function file_identity_changed(before, after)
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
	if has_active_markup(head) then
		return "This file appears to contain active web or XML content."
	end
	if not IS_WINDOWS and type(stat.mode) == "number"
		and band(stat.mode, EXECUTE_PERMISSION_BITS) ~= 0
	then
		return "This file is marked as executable."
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
---@return url-open.confirm.TextPlan
local function url_text_plan(url, reason, unsafe)
	return {
		action = "text",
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
		return url_text_plan(url, "This link can carry code or privileged actions.", true)
	end

	local authority = url:match("^[%a][%w+%.%-]*://([^/?#]*)")
	local requires_authority = scheme == "http" or scheme == "https" or scheme == "ftp" or scheme == "ftps"
	if (requires_authority and (not authority or not valid_authority(authority)))
		or (authority ~= nil and authority ~= "" and not valid_authority(authority))
	then
		return url_text_plan(url, "This link does not have a valid host.")
	end
	if authority and authority:find("\\", 1, true) then
		return url_text_plan(url, "This link contains an invalid character in its host.")
	end

	local description, host = describe_url(url)
	local is_standard_link = LINK_SCHEMES[scheme]
	local title = is_standard_link and "OPEN LINK" or "OPEN EXTERNAL APP"
	local question = is_standard_link
		and "Open this link with its default application?"
		or "This link may open an application on your computer."

	---@type url-open.confirm.OSPlan
	local plan = {
		action = "os",
		target = url,
		source_kind = "url",
		prompt = {
			title = title,
			text = question .. "\n\n" .. description,
			host = host and printable(host) or nil,
			target = printable(url),
			default_yes = confirm_opts().default_yes,
		},
	}
	plan.fallback = function()
		return url_text_plan(url, "No application is available for this link.")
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

	local rest = url:sub(6)
	local host, path
	if rest:sub(1, 2) == "//" then
		host, path = rest:match("^//([^/]*)(.*)$")
		if host == nil then
			return nil, "This file link is malformed."
		end
		if IS_WINDOWS and host:match("^%a:$") then
			host, path = "", "/" .. host .. path
		end
	else
		host, path = "", rest
	end
	if host ~= "" and host:lower() ~= "localhost" then
		return nil, "Links to files on other computers are not supported."
	end

	path = path:gsub("[?#].*$", "")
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

	local filename = uri_to_fname("file://" .. path)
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
---@return url-open.confirm.TextPlan
local function text_plan(text, reason)
	return { action = "text", text = text, reason = reason }
end

---@param target string
---@param size integer|nil
---@param reason string
---@param unsafe? boolean
---@param binary? boolean
---@return url-open.confirm.ViewPlan
local function view_plan(target, size, reason, unsafe, binary)
	return {
		action = "view",
		target = target,
		size = size,
		reason = reason,
		unsafe = unsafe,
		binary = binary,
	}
end

---@param plan url-open.confirm.Plan
---@param path string
---@param identity url-open.confirm.FileIdentity
---@param fingerprint? string
---@return url-open.confirm.Plan
local function as_file_plan(plan, path, identity, fingerprint)
	plan.target = plan.target or path
	plan.source_kind = "file"
	plan.identity = identity
	plan.fingerprint = fingerprint
	return plan
end

---@param target string
---@param title string
---@param question string
---@param fallback fun(): url-open.confirm.Plan
---@param source_kind "file"|"directory"
---@param identity url-open.confirm.FileIdentity
---@param fingerprint? string
---@param binary? boolean
---@return url-open.confirm.OSPlan
local function os_plan(target, title, question, fallback, source_kind, identity, fingerprint, binary)
	local shown = printable(target)
	return {
		action = "os",
		target = target,
		source_kind = source_kind,
		fallback = fallback,
		identity = identity,
		fingerprint = fingerprint,
		binary = binary,
		prompt = {
			title = title,
			text = question .. "\n\nTarget: " .. shown,
			target = shown,
			default_yes = confirm_opts().default_yes,
		},
	}
end

--- List a directory as bounded text, with filenames escaped to one line each.
---@param dir string
---@return string
local function list_directory(dir)
	local folders, files = {}, {}
	local lines = { visible(dir) .. "/", "" }
	local count, truncated = 0, false

	local ok = pcall(function()
		for name, kind, err in fs.dir(dir, { err = true }) do
			if err then
				error(err)
			end
			count = count + 1
			if count > MAX_DIRECTORY_ENTRIES then
				truncated = true
				break
			end
			name = visible(name)
			if kind == "directory" then
				folders[#folders + 1] = name .. "/"
			else
				files[#files + 1] = name
			end
		end
	end)
	if not ok then
		lines[#lines + 1] = "Could not read this folder's contents. Check that you have permission to access it."
		return table.concat(lines, "\n")
	end

	table.sort(folders)
	table.sort(files)
	vim.list_extend(lines, folders)
	vim.list_extend(lines, files)
	if truncated then
		lines[#lines + 1] = ""
		lines[#lines + 1] = "More entries were omitted to keep this list manageable."
	elseif #folders == 0 and #files == 0 then
		lines[#lines + 1] = "This folder is empty."
	end
	return table.concat(lines, "\n")
end

---@type fun(path: string): url-open.confirm.Plan
local plan_path

---@type table<string, true>
local BUNDLE_DIRECTORY_EXTENSIONS = set([[
	app bundle framework plugin kext workflow action saver prefpane xpc appex wdgt pkg mpkg
]])

---@param dir string canonical directory path
---@param stat uv.fs_stat.result
---@return url-open.confirm.OSPlan
local function plan_directory(dir, stat)
	local ext = extension(dir)
	local is_bundle = (ext and BUNDLE_DIRECTORY_EXTENSIONS[ext])
		or (IS_WINDOWS and dir:find("%.[%w%-]+%b{}$") ~= nil)
	local target = is_bundle and fs.dirname(dir) or dir
	return os_plan(
		target,
		"OPEN FOLDER",
		"Open this folder in the default file manager?",
		function()
			return text_plan(list_directory(dir), "url-open will show this folder as a list.")
		end,
		"directory",
		file_identity(stat)
	)
end

---@param path string canonical path
---@param stat uv.fs_stat.result
---@return url-open.confirm.Plan
local function plan_file(path, stat)
	local head, opened_stat = read_file(path, TEXT_INSPECTION_BYTES)
	if not head or not opened_stat then
		return as_file_plan(
			view_plan(
				path,
				stat.size,
				"url-open could not safely inspect this file. It may be executable or contain active content.",
				true,
				true
			),
			path,
			file_identity(stat)
		)
	end

	local fingerprint = vim.fn.sha256(head)
	local binary = is_binary(head)

	-- Detect replacement between path resolution and open/fstat.
	if stat.dev and stat.ino and opened_stat.dev and opened_stat.ino
		and (stat.dev ~= opened_stat.dev or stat.ino ~= opened_stat.ino)
	then
		return as_file_plan(
			view_plan(
				path,
				opened_stat.size,
				"This file changed while it was being checked.",
				true,
				binary
			),
			path,
			file_identity(opened_stat),
			fingerprint
		)
	end

	stat = opened_stat
	local identity = file_identity(stat)
	local reason = unsafe_reason(path, stat, head)
	if reason then
		local plan = view_plan(path, stat.size, reason, true, binary)
		return as_file_plan(plan, path, identity, fingerprint)
	end

	return os_plan(
		path,
		"OPEN FILE",
		"Open this file with its default application?",
		function()
			local fallback
			if binary then
				local message = "No application is available to open this binary file."
				fallback = text_plan(message, message)
			else
				fallback = view_plan(
					path,
					stat.size,
					"No application could open this file.",
					false,
					false
				)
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
		"file",
		identity,
		fingerprint,
		binary
	)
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
	return text_plan(
		target,
		"url-open could not access this path. Check that it exists and that you have permission to read it."
	)
end

plan_path = function(path)
	if IS_WINDOWS and is_windows_special_path(path) then
		return text_plan(path, "For safety, network and device paths are not opened.")
	end

	local normalized = fs.normalize(path)
	local real, real_err = uv.fs_realpath(normalized)
	if not real then
		local _, stat_err = uv.fs_stat(normalized)
		return access_error_plan(normalized, stat_err or real_err)
	end
	if real:find("%c") then
		return text_plan(visible(real), "This path contains characters that cannot be safely displayed or opened.")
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
		return text_plan(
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
		return text_plan(inspect_input(input), "Please provide a URL or file path.")
	end
	if input == "" then
		return text_plan("", "No URL or file path was provided.")
	end
	if #input > MAX_INPUT_LENGTH then
		return text_plan(input:sub(1, MAX_INPUT_LENGTH) .. "...", "This URL or file path is too long to display safely.")
	end
	if input:find("%c") then
		return text_plan(input, "This URL or file path contains unsupported control characters.")
	end
	if IS_WINDOWS and is_windows_special_path(input) then
		return text_plan(input, "For safety, network and device paths are not opened.")
	end

	-- Protocol-relative links are treated as HTTPS, then validated below.
	if input:sub(1, 2) == "//" then
		if not input:match("^//[^/%?#\\%s]") then
			return text_plan(input, "This link does not have a valid host.")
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
		return path and plan_path(path) or text_plan(input, reason or "This file link is invalid.")
	end
	if input:find("%s") or input:find("\\", 1, true) then
		return text_plan(input, "This link contains spaces or invalid characters.")
	end
	return plan_url(input, scheme)
end

-------------------------------------------------------------------------------
-- Effects: display content or open an approved target
-------------------------------------------------------------------------------

local NAMESPACE = api.nvim_create_namespace("opener")
local UNSAFE_APP_WARNING = "Warning: The default application may run scripts or perform actions from this file."

-- User-facing action keys. These are the single source of truth for the
-- confirmation keymaps, footer labels, and inline instructions so the prompt
-- always shows the exact, case-sensitive key that is bound.
local KEY_YES = "y"
local KEY_NO = "n"
local KEY_DEFAULT_APP = "O"


--- Create a read-only scratch buffer for URLs and non-file information.
---@param spec { lines: string[], banner?: string, warning?: boolean }
---@return boolean ok
---@return string|nil err
local function show_scratch_buffer(spec)
	local buf = api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].modeline = false
	vim.bo[buf].undolevels = -1
	api.nvim_buf_set_lines(buf, 0, -1, false, #spec.lines > 0 and spec.lines or { "" })
	if spec.banner then
		api.nvim_buf_set_extmark(buf, NAMESPACE, 0, 0, {
			virt_lines = {
				{ { "[ opener ] ", "UrlOpenFloatBanner" }, { printable(spec.banner), spec.warning and "UrlOpenFloatWarning" or "UrlOpenFloatBanner" } },
			},
			virt_lines_above = true,
		})
	end
	vim.bo[buf].modifiable = false
	vim.bo[buf].readonly = true

	local ok, win = pcall(api.nvim_open_win, buf, true, { split = confirm_opts().split or "right" })
	if not ok or win == 0 then
		if api.nvim_buf_is_valid(buf) then
			api.nvim_buf_delete(buf, { force = true })
		end
		return false, "url-open could not open a new window to show this content."
	end
	return true
end

--- Open an unsafe regular file in a new split using its normal named buffer.
--- Text remains editable; binary or uninspectable data is read-only.
---@param plan url-open.confirm.ViewPlan
---@return boolean ok
---@return string|nil err
local function show_file_buffer(plan)
	local data, stat = read_file(plan.target, TEXT_INSPECTION_BYTES)
	local expected_stat = stat
	local binary = plan.binary == true
	if data and stat then
		if (plan.identity and file_identity_changed(plan.identity, file_identity(stat)))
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
		if plan.identity and file_identity_changed(plan.identity, file_identity(expected_stat)) then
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
		if expected_stat and file_identity_changed(file_identity(expected_stat), file_identity(loaded_stat)) then
			error("file changed while url-open was loading it")
		end
		return api.nvim_open_win(buf, true, { split = confirm_opts().split or "right" })
	end)
	vim.o.modelines, vim.o.exrc = old_modelines, old_exrc
	if not ok or win == 0 then
		return false, "url-open could not open a new window for this file."
	end

	vim.bo[buf].modeline = false
	if binary then
		vim.bo[buf].modifiable = false
		vim.bo[buf].readonly = true
	end
	return true
end


--- Execute an approved plan. An OS-handler failure returns a separately
--- confirmable fallback plan instead of opening it silently.
---@param plan url-open.confirm.Plan
---@param on_done fun(ok: boolean, err: string|nil, result_plan: url-open.confirm.Plan|nil)
local function execute(plan, on_done)
	if plan.action == "os" then
		local cmd = opts and opts.cmd or config.cmd
		require("url-open.confirm.system").open(plan.target, { cmd = cmd }, function(ok, result)
			if ok then
				on_done(true, nil, plan)
			else
				on_done(false, result, plan.fallback and plan.fallback() or nil)
			end
		end)
		return
	end
	if plan.action == "view" then
		local ok, err = show_file_buffer(plan)
		on_done(ok, err, ok and plan or nil)
		return
	end

	local lines = vim.split(plan.text or "", "\n", { plain = true })
	for i = 1, #lines do
		lines[i] = visible(lines[i])
	end
	local shown, err = show_scratch_buffer({ lines = lines, banner = plan.reason, warning = plan.unsafe })
	on_done(shown, err, shown and plan or nil)
end

-------------------------------------------------------------------------------
-- Confirmation UI
-------------------------------------------------------------------------------

---@param prompt url-open.confirm.PlanPrompt
---@param on_choice fun(choice: boolean|string)
---@return nil
local function confirm(prompt, on_choice)
	-- =========================================================================
	-- Layout
	-- =========================================================================

	local body = vim.split(prompt.text, "\n", { plain = true })
	local max_width = math.max(1, math.min(76, vim.o.columns - 4))
	local widths = {}
	local longest = 0

	for index, line in ipairs(body) do
		local line_width = vim.fn.strdisplaywidth(line)
		widths[index] = line_width
		longest = math.max(longest, line_width)
	end

	local width = math.min(max_width, math.max(math.min(54, max_width), longest + 6))
	local text_width = math.max(1, width - 4)

	local lines = { "" }
	local wrapped = 0

	for index, line in ipairs(body) do
		local display_width = widths[index] + 2
		wrapped = wrapped + math.max(1, math.ceil(display_width / text_width))
		lines[#lines + 1] = "  " .. line
	end

	lines[#lines + 1] = ""

	local height_limit = math.max(1, math.min(20, vim.o.lines - vim.o.cmdheight - 6))
	local height = math.min(height_limit, wrapped + 2)
	local row = math.max(0, math.floor((vim.o.lines - vim.o.cmdheight - height - 2) / 2))
	local col = math.max(0, math.floor((vim.o.columns - width - 2) / 2))

	local default_yes = prompt.default_yes
	local warning = prompt.warning == true

	local title = prompt.title or "CONFIRM ACTION"
	local title_hl = warning and "UrlOpenFloatTitleWarning" or "UrlOpenFloatTitle"
	local border_hl = warning and "UrlOpenFloatBorderWarning" or "UrlOpenFloatBorder"

	-- =========================================================================
	-- Buffer
	-- =========================================================================

	local buf = api.nvim_create_buf(false, true)

	vim.bo[buf].filetype = "url-open"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false

	api.nvim_buf_set_lines(buf, 0, -1, false, lines)

	local function mark(line, first, last, group)
		if first < last then
			api.nvim_buf_set_extmark(buf, NAMESPACE, line, first, {
				end_col = last,
				hl_group = group,
				priority = 120,
			})
		end
	end

	for index, line in ipairs(body) do
		local rendered = lines[index + 1]
		if line:sub(1, 9) == "Warning: " then
			mark(index, 2, #rendered, "UrlOpenFloatWarning")
		end
		local value
		if line:sub(1, 6) == "Host: " then
			value = prompt.host
		elseif line:sub(1, 8) == "Target: " then
			value = prompt.target
		end
		if value then
			local first, last = rendered:find(value, 1, true)
			if first then
				mark(index, first - 1, last, "UrlOpenFloatLink")
			end
		end
	end

	vim.bo[buf].modifiable = false
	vim.bo[buf].readonly = true

	-- =========================================================================
	-- Footer
	-- =========================================================================

	local footer = {}

	local function add_action(key, label, is_default)
		if #footer > 0 then
			footer[#footer + 1] = { "  ", "UrlOpenFloatFooter" }
		end

		local display_key = is_default and ("[" .. key .. "]") or key
		footer[#footer + 1] = {
			display_key .. " " .. label,
			"UrlOpenFloatFooter",
		}
	end

	add_action(KEY_YES, "Yes", default_yes)
	add_action(KEY_NO, "No", not default_yes)
	if prompt.unsafe_file then
		add_action(KEY_DEFAULT_APP, "Default app", false)
	end

	-- =========================================================================
	-- Window
	-- =========================================================================

	local opened, win = pcall(api.nvim_open_win, buf, true, {
		relative = "editor",
		row = row,
		col = col,
		width = width,
		height = height,
		style = "minimal",
		border = "rounded",
		focusable = true,
		zindex = 60,
		title = {
			{ title, title_hl },
		},
		title_pos = "center",
		footer = footer,
		footer_pos = "center",
	})

	if not opened or win == 0 then
		if api.nvim_buf_is_valid(buf) then
			api.nvim_buf_delete(buf, { force = true })
		end

		error(
			opened and "url-open could not create the confirmation window" or tostring(win),
			0
		)
	end

	vim.wo[win].wrap = true
	vim.wo[win].linebreak = true
	vim.wo[win].breakindent = true
	vim.wo[win].number = false
	vim.wo[win].relativenumber = false
	vim.wo[win].signcolumn = "no"
	vim.wo[win].foldcolumn = "0"
	vim.wo[win].cursorline = false
	vim.wo[win].spell = false
	vim.wo[win].list = false
	vim.wo[win].foldenable = false
	vim.wo[win].scrolloff = 1

	vim.wo[win].winhighlight = table.concat({
		"Normal:NormalFloat",
		"FloatBorder:" .. border_hl,
		"FloatTitle:" .. title_hl,
		"FloatFooter:UrlOpenFloatFooter",
	}, ",")

	-- =========================================================================
	-- Choice handling
	-- =========================================================================

	local active = true

	local function choose(choice)
		if not active then
			return
		end

		active = false

		if api.nvim_win_is_valid(win) then
			api.nvim_win_close(win, true)
		end

		if api.nvim_buf_is_valid(buf) then
			api.nvim_buf_delete(buf, { force = true })
		end

		on_choice(choice)
	end

	-- Closing the window without choosing always means rejection.
	api.nvim_create_autocmd("WinClosed", {
		pattern = tostring(win),
		once = true,
		callback = function()
			if active then
				active = false
				on_choice(false)
			end
		end,
	})

	-- =========================================================================
	-- Keymaps
	-- =========================================================================

	local opts = {
		buffer = buf,
		nowait = true,
		silent = true,
	}

	local yes = function()
		choose(true)
	end

	local no = function()
		choose(false)
	end

	vim.keymap.set("n", KEY_YES, yes, opts)
	vim.keymap.set("n", KEY_NO, no, opts)
	vim.keymap.set("n", "q", no, opts)
	vim.keymap.set("n", "<Esc>", no, opts)
	vim.keymap.set("n", "<C-c>", no, opts)
	if prompt.unsafe_file then
		vim.keymap.set("n", KEY_DEFAULT_APP, function() choose("os") end, opts)
	end
	vim.keymap.set("n", "<CR>", function() choose(default_yes) end, opts)
end

-------------------------------------------------------------------------------
-- Confirmation and revalidation
-------------------------------------------------------------------------------

---@param plan url-open.confirm.Plan
---@param label string
---@param changed boolean
---@return url-open.confirm.PlanPrompt
local function prompt_for_plan(plan, label, changed)
	local prefix = changed
		and "This target changed since you last reviewed it. Please check the updated details.\n\n"
		or ""

	if plan.action == "os" and plan.prompt then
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
		local reason = plan.reason or "url-open could not verify this file."
		local unsafe_file = plan.unsafe == true and plan.source_kind == "file"
		local target = printable(plan.target or label)
		return {
			title = plan.unsafe and "SECURITY WARNING" or "OPEN IN NEOVIM",
			warning = plan.unsafe,
			unsafe_file = unsafe_file,
			text = prefix .. printable(reason)
				.. "\n\nTarget: " .. target
				.. (unsafe_file
					and "\n\nOpen in Neovim? Press "
						.. KEY_DEFAULT_APP
						.. " to use the default application.\n\n"
						.. UNSAFE_APP_WARNING
					or "\n\nOpen this file in Neovim?"),
			target = target,
			default_yes = confirm_opts().default_yes,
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
		default_yes = confirm_opts().default_yes,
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
		return text_plan(plan.target or "", "url-open could not verify this target again.")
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
		and file_identity_changed(before.identity, after.identity)
end

---@param plan url-open.confirm.ViewPlan
---@return url-open.confirm.OSPlan
local function unsafe_system_plan(plan)
	local target = plan.target
	local system_plan = os_plan(
		target,
		"OPEN WITH DEFAULT APPLICATION",
		printable(plan.reason or "This file may contain active content.")
			.. "\n\n" .. UNSAFE_APP_WARNING
			.. "\n\nOpen this file with the default application?",
		function()
			return plan
		end,
		"file",
		plan.identity,
		plan.fingerprint,
		plan.binary
	)
	system_plan.revalidate = function()
		local fresh = plan_path(target)
		if fresh.action == "cancelled" then
			return fresh
		end
		if fresh.action == "view" and fresh.source_kind == "file"
			and fresh.target == target and fresh.fingerprint == plan.fingerprint
			and fresh.identity and plan.identity
			and not file_identity_changed(plan.identity, fresh.identity)
		then
			return unsafe_system_plan(fresh)
		end
		return fresh
	end
	system_plan.unsafe = true
	system_plan.prompt.warning = true
	system_plan.prompt.default_yes = false
	return system_plan
end

-------------------------------------------------------------------------------
-- Public entry point
-------------------------------------------------------------------------------

--- Open links/files/folders. Every target is confirmed before any action.
---
--- on_done is called exactly once with:
---   "ok"        handed to the system handler
---   "text"      shown in Neovim
---   "cancelled" declined
---   "error"     no safe display/open operation could be completed
---@param input any URL or path
---@param opts? url-open.Opener.SystemOpts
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
	---@param prompt url-open.confirm.PlanPrompt
	---@param callback fun(choice: boolean|string)
	local function ask(prompt, callback)
		local ok, err = pcall(confirm, prompt, function(choice)
			local continued, continue_err = pcall(callback, choice)
			if not continued then
				finish("error", "url-open could not complete this request: " .. printable(continue_err))
			end
		end)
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
	if plan.action == "cancelled" then
		finish("error", "Could not find this path: " .. label)
		return
	end

	local run_approved

	local function continue_choice(choice_plan, choice, retries)
		if choice == "os" then
			---@cast choice_plan url-open.confirm.ViewPlan
			run_approved(unsafe_system_plan(choice_plan), retries)
		elseif choice == true then
			run_approved(choice_plan, retries)
		else
			finish("cancelled", "Opening cancelled: " .. label)
		end
	end

	---@param approved url-open.confirm.Plan
	---@param retries integer
	run_approved = function(approved, retries)
		local current = revalidate_plan(approved)
		if current.action == "cancelled" then
			finish("error", "This path no longer exists: " .. label)
			return
		end

		if plan_changed(approved, current) then
			if retries >= MAX_REVALIDATION_RETRIES then
				finish("error", "This target kept changing while you were reviewing it, so nothing was opened: " .. label)
				return
			end
			ask(prompt_for_plan(current, label, true), function(choice)
				continue_choice(current, choice, retries + 1)
			end)
			return
		end

		execute(current, function(opened, open_err, result_plan)
			if not opened and current.action == "view" and current.revalidate then
				-- Detect a change between the last validation and the final file read.
				local fresh = revalidate_plan(current)
				if fresh.action == "cancelled" then
					finish("error", "This path no longer exists: " .. label)
					return
				end
				if plan_changed(current, fresh) then
					if retries >= MAX_REVALIDATION_RETRIES then
						finish("error", "This target kept changing while it was being opened, so no further action was taken: " .. label)
						return
					end
					ask(prompt_for_plan(fresh, label, true), function(choice)
						continue_choice(fresh, choice, retries + 1)
					end)
					return
				end
			end

			if not opened and result_plan then
				-- Falling back to Neovim is a separate action and needs approval.
				ask(prompt_for_plan(result_plan, label, false), function(choice)
					continue_choice(result_plan, choice, retries)
				end)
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
				local suffix = actual.reason and (" (" .. actual.reason .. ")") or ""
				finish("text", "Shown by url-open: " .. label .. suffix)
			end
		end)
	end

	ask(prompt_for_plan(plan, label, false), function(choice)
		continue_choice(plan, choice, 0)
	end)
end

return M
