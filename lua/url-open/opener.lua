--- Safe opener: use native handlers broadly, while keeping executable content out of them.
---
--- Parsers only recognise URLs and paths. Every input goes through `M.plan`,
--- so safety decisions remain centralized in this module.
---
--- Requires Neovim 0.11+. Uses Lua / vim.api / vim.uv / vim.fs APIs.
---
--- BALANCED SAFETY POLICY
---   * Ordinary links and file formats are supported broadly rather than being
---     restricted to a short passive-media extension allowlist.
---   * Clear executables, scripts, installers, active documents, and files with
---     executable signatures/permissions are kept in Neovim as text or hex.
---   * Any other inspected BINARY regular file may use its normal system
---     handler. This includes formats unknown to this module; unknown
---     extensions alone are not treated as dangerous. Readable text is opened
---     in Neovim instead, regardless of extension.
---   * Human-readable text files are opened as normal Neovim buffers,
---     preserving LSP, Treesitter, filetype detection, and editor integrations.
---   * Standard URL schemes are supported. Unknown/custom schemes always require
---     confirmation; `default_answer` controls the preselected choice. Active/code-
---     bearing schemes are always displayed as text.
---   * Directories may be opened in the system file manager. Application
---     bundles are never opened themselves; only their parent is shown.
---
--- TEXT VIEW
---   Every result displayed inside Neovim opens in a NEW split (or a new tab
---   if the current layout cannot create a split); the caller's current window
---   and buffer are never replaced. Human-readable files use ordinary `:edit`
---   in that new view, preserving the normal
---   BufRead/FileType/BufEnter lifecycle, LSP, Treesitter, syntax, and other
---   editor integrations. Modelines are disabled during the read and remain
---   disabled in the resulting file buffer. The file's contents are not
---   sourced or evaluated by `:edit` itself. The split defaults to the right;
---   `split` can select left/right/above/below.
---   Binary data is rendered as a bounded hex dump in an isolated scratch
---   buffer, also in a new split or fallback tab.
---
--- TRUST BOUNDARY
---   Normal file autocmds and integrations are intentionally allowed to run.
---   A third-party autocmd, plugin, or language server may itself launch tools
---   or execute project build logic. This module cannot sandbox such trusted
---   editor infrastructure while also keeping all normal integrations active.
---
--- IMPORTANT LIMIT
---   This is a practical denylist, not a sandbox or a proof that every unknown
---   data format is harmless. External handlers may have parser vulnerabilities
---   or format-specific active features. Keep `opener.confirm = true` when
---   opening untrusted downloads, and use OS sandboxing for hostile files.
---
--- USAGE
---   require("url-open").setup({
---     opener = { split = "right", confirm = true, default_answer = "no" },
---   })
---   require("opener").open("https://neovim.io")

local uv = vim.uv
local bit = require("bit")
local Config = require("url-open.config")
local logger = require("url-open.logger")
local band, bor = bit.band, bit.bor

local IS_WINDOWS = uv.os_uname().sysname == "Windows_NT"

---@type fun(uri: string): string
local uri_to_fname = vim.uri_to_fname

---@alias opener.Status "ok"|"text"|"cancelled"|"error"
---@alias opener.DoneCallback fun(status: opener.Status, message: string)

---@class opener.FileIdentity
---@field dev? number
---@field ino? number
---@field size? number
---@field mode? integer
---@field mtime_sec? number
---@field mtime_nsec? number
---@field ctime_sec? number
---@field ctime_nsec? number

---@class opener.PlanPrompt
---@field text string
---@field default_answer url-open.Config.Opener.DefaultAnswer

---@class opener.PlanBase
---@field target? string
---@field size? number
---@field reason? string
---@field source_kind? "url"|"file"|"directory"

---@class opener.TextPlan: opener.PlanBase
---@field action "text"
---@field text string

---@class opener.ViewPlan: opener.PlanBase
---@field action "view"
---@field target string
---@field size? number

---@class opener.OSPlan: opener.PlanBase
---@field action "os"
---@field target string
---@field source_kind "url"|"file"|"directory"
---@field prompt? opener.PlanPrompt
---@field fallback? fun(): opener.Plan
---@field revalidate? fun(): opener.Plan
---@field identity? opener.FileIdentity

---@alias opener.Plan opener.OSPlan|opener.ViewPlan|opener.TextPlan

local M = {}

---@type url-open.Config
local config = Config.current

---------------------------------------------------------------------------
-- Policy data
---------------------------------------------------------------------------

--- Files that can directly execute, install, register, or invoke code.
---@type table<string, true>
local EXECUTABLE_EXTENSIONS = {
	-- Windows programs, installers, scripts, shortcuts, and shell objects.
	exe = true, com = true, bat = true, cmd = true, scr = true, pif = true,
	msi = true, msp = true, mst = true, msix = true, msixbundle = true,
	appx = true, appxbundle = true, appinstaller = true,
	ps1 = true, ps1xml = true, psc1 = true, psd1 = true, psm1 = true,
	vbs = true, vbe = true, js = true, jse = true, mjs = true, cjs = true,
	jsx = true, ts = true, tsx = true, wsf = true, wsh = true, wsc = true,
	hta = true, cpl = true, msc = true, reg = true, inf = true, lnk = true,
	url = true, scf = true, gadget = true, application = true,
	["appref-ms"] = true, ["library-ms"] = true,
	["searchconnector-ms"] = true, ["settingcontent-ms"] = true,
	diagcab = true, diagpkg = true, chm = true, xll = true, wll = true,
	sys = true, dll = true, ocx = true, drv = true, job = true, sct = true,
	shb = true, shs = true, ws = true, swf = true,
	msh = true, msh1 = true, msh2 = true, mshxml = true, msh1xml = true,
	msh2xml = true, mof = true, theme = true, themepack = true,
	website = true, xbap = true, msu = true, bas = true, vb = true,
	ade = true, adp = true, mda = true, mde = true, mdb = true,
	pyz = true, pyzw = true, rbw = true,
	-- Java and JVM launchers.
	jar = true, jnlp = true, class = true, war = true, ear = true,
	-- Unix scripts, packages, launchers, and service definitions.
	sh = true, bash = true, zsh = true, fish = true, csh = true, ksh = true,
	run = true, appimage = true, desktop = true, directory = true,
	deb = true, rpm = true, apk = true, snap = true, flatpakref = true,
	flatpakrepo = true, pl = true, py = true, pyw = true, pyc = true,
	pyo = true, rb = true, php = true, lua = true, tcl = true, awk = true,
	service = true, timer = true, socket = true,
	-- macOS bundles, scripts, installers, and launchers.
	app = true, command = true, tool = true, terminal = true,
	workflow = true, action = true, scpt = true, scptd = true,
	applescript = true, osax = true, pkg = true, mpkg = true, dmg = true,
	kext = true, prefpane = true, saver = true, plugin = true, bundle = true,
	xpc = true, webloc = true, inetloc = true, fileloc = true,
	mobileconfig = true,
	-- Other executable packages and browser extensions.
	ipa = true, crx = true, xpi = true, vsix = true, nupkg = true,
	wasm = true, node = true, so = true, dylib = true, ko = true,
	elf = true, macho = true,
}

--- Documents and formats that may contain active content, macros, embedded
--- objects, script actions, external queries, or other active behavior.
---@type table<string, true>
local ACTIVE_CONTENT_EXTENSIONS = {
	-- Web and XML-family content.
	html = true, htm = true, xhtml = true, shtml = true, xht = true,
	svg = true, svgz = true, xml = true, xsl = true, xslt = true,
	mhtml = true, mht = true,
	-- Office macro formats and legacy Office formats that can contain macros.
	docm = true, dotm = true, xlsm = true, xltm = true, xlam = true,
	pptm = true, potm = true, ppam = true, ppsm = true, sldm = true,
	doc = true, dot = true, xls = true, xlt = true, xla = true,
	ppt = true, pot = true, pps = true,
	-- Binary Excel workbooks/templates and Access databases can contain VBA.
	xlsb = true, xltb = true,
	accdb = true, accde = true, accdr = true, accdt = true,
	-- Visio and Project formats can carry VBA macros.
	vsd = true, vsdm = true, vss = true, vssm = true,
	vst = true, vstm = true, mpp = true, mpt = true,
	-- Documents with script/actions or embedded active content.
	pdf = true, epub = true, ps = true, eps = true,
	-- Office external-query formats.
	slk = true, iqy = true, oqy = true, rqy = true, wbk = true,
	-- OpenDocument packages can embed Basic/JavaScript macros and scripts.
	odt = true, ods = true, odp = true, odb = true, odg = true, odf = true,
	ott = true, ots = true, otp = true, otg = true, otc = true, otm = true,
}

--- Native executable signatures. Checked before extension policy.
---@type string[]
local EXECUTABLE_SIGNATURES = {
	"#!",              -- Unix script
	"MZ",              -- DOS / Windows PE executable
	"\127ELF",         -- ELF
	"\254\237\250\206", -- Mach-O 32-bit, big endian
	"\254\237\250\207", -- Mach-O 64-bit, big endian
	"\206\250\237\254", -- Mach-O 32-bit, little endian
	"\207\250\237\254", -- Mach-O 64-bit, little endian
	"\202\254\186\190", -- Java class / Mach-O universal binary (32-bit)
	"\190\186\254\202", -- Mach-O universal binary, byte-swapped
	"\202\254\186\191", -- Mach-O universal binary (64-bit)
	"\191\186\254\202", -- Mach-O universal binary (64-bit, byte-swapped)
	"\000asm",        -- WebAssembly module
}

--- Exact serialized Windows Shell Link header and CLSID.
---@type string
local SHELL_LINK_SIGNATURE = "\076\000\000\000\001\024\002\000\000\000\000\000\192\000\000\000\000\000\000\070"

--- Binary formats that can carry active content even when renamed or extensionless.
---@type string[]
local ACTIVE_CONTENT_SIGNATURES = {
	"%PDF-", -- PDF actions and embedded JavaScript
	"%!PS", -- PostScript is a programmable page-description language
	"\208\207\017\224\161\177\026\225", -- OLE compound documents/installers
	SHELL_LINK_SIGNATURE,
	"FWS", -- Uncompressed Flash/SWF
	"CWS", -- Zlib-compressed Flash/SWF
	"ZWS", -- LZMA-compressed Flash/SWF
}

---@type integer
local EXECUTE_PERMISSION_BITS = 0x49 -- 0o111
---@type integer
local MAX_INPUT_LENGTH = 8000
---@type integer
local TEXT_INSPECTION_BYTES = 1024 * 1024
---@type integer
local BINARY_VIEW_BYTES = 64 * 1024
---@type integer
local MAX_DIRECTORY_ENTRIES = 500

--- Windows treats every PATHEXT entry as runnable.
---@type table<string, true>
local WINDOWS_PATHEXT = {}
if IS_WINDOWS then
	for ext in (uv.os_getenv("PATHEXT") or ""):gmatch("%.([^;]+)") do
		WINDOWS_PATHEXT[ext:lower()] = true
	end
end

---------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------

---@param value any
---@return string
local function inspect_input(value)
	return "<" .. type(value) .. " input>"
end

--- Make text safe to show in a prompt or message.
---@param value any
---@return string
local function printable(value)
	local clean = tostring(value):gsub("%c", "?")
	if #clean > 300 then
		clean = clean:sub(1, 300) .. "..."
	end
	return clean
end

--- Convert control bytes to visible escapes. Tabs remain readable.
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

--- Normalize a path without expanding environment variables or named users.
---@param path string
---@return string|nil normalized
---@return string|nil err
local function normalize_path(path)
	if path == "~" or path:sub(1, 2) == "~/" or (IS_WINDOWS and path:sub(1, 2) == "~\\") then
		local home = uv.os_homedir()
		if not home or home == "" then
			return nil, "home directory is unavailable"
		end
		if path == "~" then
			path = home
		else
			path = vim.fs.joinpath(home, path:sub(3))
		end
	elseif path:match("^~[^/\\]+") then
		return nil, "named-user home expansion is not supported"
	end

	-- `expand_env=false` is supported by Neovim 0.11+ and remains accepted by
	-- newer versions for compatibility. Leading `~` was handled explicitly
	-- above, so normalize must not expand another tilde.
	return vim.fs.normalize(path, { expand_env = false })
end

--- True for Windows UNC/device paths, reserved device aliases, and unsafe drive paths.
--- Forward-slash `//host` is rejected on Windows because it is ambiguous with UNC.
---@param path string
---@return boolean
local function is_windows_special_path(path)
	if path:sub(1, 2) == "\\\\"
		or path:sub(1, 4) == "\\??\\"
		or path:sub(1, 8):lower() == "\\device\\"
		or path:match("^//[^/]+") ~= nil
	then
		-- Forward-slash UNC/device paths are ambiguous with protocol-relative
		-- URLs on Windows. Prefer not touching a possible network share.
		return true
	end

	-- File-URI decoders may return Windows drive paths either as `C:/...`
	-- or `/C:/...`; support both forms when checking drive semantics.
	local drive = path:match("^/?%a:")
	if drive then
		local drive_colon = #drive
		local next_char = path:sub(drive_colon + 1, drive_colon + 1)

		-- Drive-relative paths (`C:foo`) resolve against per-drive working state.
		if next_char ~= "/" and next_char ~= "\\" then
			return true
		end

		-- A second colon after the drive designator introduces a Win32 alternate
		-- data stream (for example `C:/file.txt:payload`).
		if path:find(":", drive_colon + 1, true) then
			return true
		end
	end

	-- Win32 device aliases can refer to devices even when followed by an
	-- extension or trailing spaces/dots (for example `NUL.txt`). Check every
	-- component, not just the basename, before calling any filesystem reader.
	for component in path:gmatch("[^/\\]+") do
		-- A colon may introduce an alternate data stream after a reserved
		-- device alias (for example `NUL:stream`), so stop at dot or colon.
		local stem = component:match("^([^%.:]+)") or component
		stem = stem:gsub("[%s%.]+$", ""):upper()
		if stem == "CON" or stem == "PRN" or stem == "AUX" or stem == "NUL"
			or stem == "CONIN$" or stem == "CONOUT$"
			or stem:match("^COM[1-9]$") or stem:match("^LPT[1-9]$")
		then
			return true
		end
	end

	return false
end

--- Lowercase extension of a path, or nil. Dotfiles such as `.bashrc` have none.
---@param path string
---@return string|nil
local function extension(path)
	local name = path:match("[^/\\]*$") or path

	-- Windows ignores trailing dots and spaces when resolving file names.
	if IS_WINDOWS then
		name = name:gsub("[%s.]+$", "")
	end

	local ext = name:match("^.+%.([^.]+)$")
	return ext and ext:lower() or nil
end

--- Open a regular file without blocking on a FIFO substituted after stat.
--- On POSIX, O_NONBLOCK and O_NOFOLLOW are required; the descriptor is checked
--- with fstat. If the platform cannot provide these flags, inspection fails closed.
---@param path string
---@return integer|nil fd
---@return string|nil err
local function open_readonly(path)
	if IS_WINDOWS then
		return uv.fs_open(path, "r", 0)
	end

	local constants = uv.constants or {}
	local flags = constants.O_RDONLY
	local nonblock = constants.O_NONBLOCK
	local nofollow = constants.O_NOFOLLOW

	if type(flags) ~= "number" or type(nonblock) ~= "number" then
		return nil, "safe nonblocking file-open flags are unavailable"
	end
	if type(nofollow) ~= "number" then
		return nil, "safe no-follow file-open flag is unavailable"
	end

	flags = bor(flags, nonblock, nofollow)
	return uv.fs_open(path, flags, 0)
end

--- Read at most `limit` bytes from an already-validated regular file.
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

--- Capture stable file identity plus change metadata for post-confirmation checks.
---@param stat uv.fs_stat.result
---@return opener.FileIdentity
local function file_identity(stat)
	local mtime = stat.mtime
	local ctime = stat.ctime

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

--- Return true when a file's identity or observable contents changed.
---@param before opener.FileIdentity
---@param after opener.FileIdentity
---@return boolean
local function file_identity_changed(before, after)
	-- Keep these comparisons explicit for LuaLS. nil/nil means that a field is
	-- unavailable on this platform; a one-sided nil is treated as a change.
	return before.dev ~= after.dev
		or before.ino ~= after.ino
		or before.size ~= after.size
		or before.mode ~= after.mode
		or before.mtime_sec ~= after.mtime_sec
		or before.mtime_nsec ~= after.mtime_nsec
		or before.ctime_sec ~= after.ctime_sec
		or before.ctime_nsec ~= after.ctime_nsec
end

---@param data string
---@return boolean
local function has_executable_signature(data)
	local head = data

	-- Detect a shebang even when the text was saved with a Unicode BOM.
	if head:sub(1, 3) == "\239\187\191" then
		head = head:sub(4) -- UTF-8 BOM
	elseif head:sub(1, 6) == "\255\254#\000!\000" -- UTF-16LE BOM + #!
		or head:sub(1, 6) == "\254\255\000#\000!" -- UTF-16BE BOM + #!
		or head:sub(1, 12) == "\255\254\000\000#\000\000\000!\000\000\000" -- UTF-32LE BOM + #!
		or head:sub(1, 12) == "\000\000\254\255\000\000\000#\000\000\000!" -- UTF-32BE BOM + #!
		or head:sub(1, 4) == "#\000!\000" -- UTF-16LE without BOM
		or head:sub(1, 4) == "\000#\000!" -- UTF-16BE without BOM
		or head:sub(1, 8) == "#\000\000\000!\000\000\000" -- UTF-32LE without BOM
		or head:sub(1, 8) == "\000\000\000#\000\000\000!" -- UTF-32BE without BOM
	then
		return true
	end

	for _, signature in ipairs(EXECUTABLE_SIGNATURES) do
		if head:sub(1, #signature) == signature then
			return true
		end
	end

	return false
end

--- Common binary signatures used only to choose text versus hex presentation.
--- This is deliberately not an allowlist for external handlers.
---@type string[]
local BINARY_SIGNATURES = {
	"\137PNG\r\n\026\n",
	"\255\216\255", -- JPEG
	"GIF87a",
	"GIF89a",
	"II\042\000", -- little-endian TIFF
	"MM\000\042", -- big-endian TIFF
	"PK\003\004", -- ZIP and ZIP-based documents
	"PK\005\006",
	"PK\007\008",
	"\031\139", -- gzip
	"BZh", -- bzip2
	"\2537zXZ\000", -- xz
	"\040\181\047\253", -- Zstandard
	"\004\034\077\030", -- LZ4 legacy frame
	"7z\188\175\039\028",
	"Rar!\026\007",
	"OggS",
	"fLaC",
	"ID3",
	"MThd", -- MIDI
	"\255\251", -- MPEG audio frame (common Layer III)
	"\255\250", -- MPEG audio frame (common Layer III)
	"\255\243", -- MPEG audio frame
	"\255\242", -- MPEG audio frame
	"\255\241", -- AAC ADTS frame
	"\255\249", -- AAC ADTS frame
	"FWS", -- Flash/SWF
	"CWS",
	"ZWS",
	SHELL_LINK_SIGNATURE, -- Windows Shell Link
	"\000\000\001\186", -- MPEG program stream
	"\000\000\001\179", -- MPEG video sequence
	"%PDF-",
	"wOFF",
	"wOF2",
}

--- Read one little-endian 32-bit integer from a byte string.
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

--- Validate enough of a BMP header to avoid treating plain "BM..." text as binary.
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

--- RIFF is a container signature shared by several unrelated formats; check its form type.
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

--- A conservative heuristic for data that should be rendered as hex.
---@param data string
---@return boolean
local function is_binary(data)
	-- Neovim can read BOM-marked UTF-16/UTF-32 text using its normal
	-- fileencoding detection. Do not mistake embedded zero bytes for binary data.
	local bom4 = data:sub(1, 4)
	local bom2 = data:sub(1, 2)
	if bom4 == "\255\254\000\000" or bom4 == "\000\000\254\255"
		or bom2 == "\255\254" or bom2 == "\254\255"
	then
		return false
	end

	if is_bmp(data) or is_riff(data) then
		return true
	end

	for _, signature in ipairs(BINARY_SIGNATURES) do
		if data:sub(1, #signature) == signature then
			return true
		end
	end

	-- ISO base-media files (MP4, MOV, M4A, etc.) carry `ftyp` at byte 5.
	if data:sub(5, 8) == "ftyp" then
		return true
	end

	if data:find("\0", 1, true) then
		return true
	end

	local controls = 0
	for i = 1, #data do
		local byte = data:byte(i)
		if (byte < 32 and byte ~= 9 and byte ~= 10 and byte ~= 12 and byte ~= 13)
			or byte == 127
		then
			controls = controls + 1
		end
	end

	-- A single non-text control byte is enough in a short sample. For larger
	-- text samples, tolerate isolated controls but classify dense controls as binary.
	return #data < 256 and controls > 0 or controls > #data * 0.01
end

--- Why a local file must stay in Neovim instead of using its system handler.
--- This is intentionally a denylist: unfamiliar extensions are not rejected
--- merely because this module has no explicit entry for them.
---@param path string
---@param stat uv.fs_stat.result
---@param head string
---@return string|nil reason
local function unsafe_reason(path, stat, head)
	local ext = extension(path)

	if has_executable_signature(head) then
		return "file content starts with an executable or script signature"
	end

	for _, signature in ipairs(ACTIVE_CONTENT_SIGNATURES) do
		if head:sub(1, #signature) == signature then
			return "file content starts with a format that can contain active content"
		end
	end

	-- PDF and PostScript may begin with a short preamble/comment before their
	-- identifying marker. Keep them out of external document interpreters.
	local preamble = head:sub(1, 1024)
	if preamble:find("%PDF-", 1, true) then
		return "file contains a PDF header and may contain active actions"
	end
	if preamble:find("%!PS", 1, true) then
		return "file contains PostScript code and is not sent to an external interpreter"
	end

	if not IS_WINDOWS and type(stat.mode) == "number"
		and band(stat.mode, EXECUTE_PERMISSION_BITS) ~= 0
	then
		return "file has an execute permission bit"
	end

	if ext then
		if EXECUTABLE_EXTENSIONS[ext] or WINDOWS_PATHEXT[ext] then
			return "." .. ext .. " files can execute, install, or launch code"
		end

		if ACTIVE_CONTENT_EXTENSIONS[ext] then
			return "." .. ext .. " files may contain active content, scripts, or macros"
		end

	end

	-- No extension allowlist: an unfamiliar format is not automatically unsafe.
	-- Regular-file validation, signature checks, and execute-bit checks above
	-- still apply before the OS handler is considered.
end

--- Show where an HTTP(S) link really points, including user-info and IDN warnings.
---@param url string
---@return string
local function describe_url(url)
	local lines = { printable(url) }
	local authority = url:match("^[%a][%w+%.%-]*://([^/?#]*)")

	if authority then
		local host = authority
		if host:find("@", 1, true) then
			table.insert(lines, "! contains user info before '@'")
			host = host:match("@([^@]*)$") or host
		end

		table.insert(lines, "Host: " .. printable(host))
		if host:find("[\128-\255]") or host:lower():find("xn--", 1, true) then
			table.insert(lines, "! host has non-ASCII or punycode characters")
		end
	end

	return table.concat(lines, "\n")
end

---------------------------------------------------------------------------
-- URL parsing
---------------------------------------------------------------------------

--- Conventional links whose handlers perform a user-facing action.
---@type table<string, true>
local LINK_SCHEMES = {
	http = true,
	https = true,
	ftp = true,
	ftps = true,
	mailto = true,
	tel = true,
	sms = true,
}

--- Schemes that can directly carry code, script, or privileged OS actions.
--- They are never handed to an external handler, even after confirmation.
---@type table<string, true>
local BLOCKED_SCHEMES = {
	javascript = true,
	vbscript = true,
	data = true,
	blob = true,
	about = true,
	jar = true,
	mhtml = true,
	shell = true,
	msdt = true,
	["ms-msdt"] = true,
	["search-ms"] = true,
	["ms-search"] = true,
	["ms-officecmd"] = true,
	["ms-appinstaller"] = true,
	["ms-cxh"] = true,
	["ms-cxh-full"] = true,
}

---@param value string decimal port text
---@return boolean
local function valid_port(value)
	-- A port in a URL must be decimal and within the TCP/UDP port range.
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
		-- Reject leading zeroes: some URL consumers interpret IPv4 components
		-- with legacy octal rules, which can make the displayed host misleading.
		if not value or #octet > 3 or (#octet > 1 and octet:sub(1, 1) == "0")
			or value > 255
		then
			return false
		end
	end
	return count == 4
end

---@param address string IPv6 literal without square brackets or zone identifier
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
			-- An embedded IPv4 address occupies the final two IPv6 groups.
			-- A trailing compression marker means it is not actually final.
			if part ~= final_part or address:sub(-1) == ":" or not valid_ipv4(part) then
				return false
			end
			groups = groups + 2
		else
			if #part > 4 then
				return false
			end
			groups = groups + 1
		end
	end

	-- `::` must compress at least one 16-bit group.
	return compression and groups < 8 or not compression and groups == 8
end

--- Return true when a hostname's final label is numeric in a form that
--- browser URL parsers may interpret as an IPv4 address.
---@param host string hostname without a trailing root dot
---@return boolean
local function ends_in_numeric_label(host)
	local final_label = host:match("([^.]+)$")
	if not final_label then
		return false
	end
	return final_label:match("^%d+$") ~= nil
		or final_label:match("^0[xX]%x*$") ~= nil
end

--- Validate RFC 3986 user-info without accepting raw delimiters or malformed escapes.
---@param value string
---@return boolean
local function valid_userinfo(value)
	if value == "" then
		return false
	end

	local index = 1
	while index <= #value do
		local byte = value:byte(index)
		if byte == 37 then -- `%` must introduce exactly two hexadecimal digits.
			local escape = value:sub(index + 1, index + 2)
			if #escape ~= 2 or not escape:match("^%x%x$") then
				return false
			end
			index = index + 3
		elseif (byte >= 48 and byte <= 57) -- 0-9
			or (byte >= 65 and byte <= 90) -- A-Z
			or (byte >= 97 and byte <= 122) -- a-z
			or byte == 45 or byte == 46 or byte == 95 or byte == 126 -- - . _ ~
			or byte == 33 or byte == 36 or byte == 38 or byte == 39 -- ! $ & '
			or byte == 40 or byte == 41 or byte == 42 or byte == 43 -- ( ) * +
			or byte == 44 or byte == 59 or byte == 61 or byte == 58 -- , ; = :
		then
			index = index + 1
		else
			return false
		end
	end

	return true
end

---@param authority string URL authority, including optional user-info
---@return boolean
local function valid_authority(authority)
	local at = authority:find("@", 1, true)
	if at and (at == 1 or at == #authority
		or authority:find("@", at + 1, true)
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
		-- A hostname can contain at most one unbracketed colon, which
		-- separates the port. IPv6 literals must use square brackets.
		if not name or name == "" or not port or name:find(":", 1, true) or not valid_port(port) then
			return false
		end
		host = name
	end

	-- Keep broad hostname support (including IDNs and single-label intranet
	-- names), but reject malformed empty labels and URL delimiter characters.
	if host == "" or host:find([=[[%s%c/%?#\@%%<>`{}|^]]=])
		or host:find('"', 1, true) or host:find("'", 1, true)
		or host:find("%.%.")
	then
		return false
	end
	local without_root_dot = host:gsub("%.$", "")
	if without_root_dot == "" or #without_root_dot > 253 then
		return false
	end
	if without_root_dot:sub(1, 1) == "." then
		return false
	end

	-- Browsers may parse non-canonical numeric hosts as IPv4 (for example,
	-- 127.1, 0177.0.0.1, or 0x7f000001). Only canonical dotted-decimal IPv4
	-- is accepted whenever the final label is numeric.
	if ends_in_numeric_label(without_root_dot) and not valid_ipv4(without_root_dot) then
		return false
	end

	for label in without_root_dot:gmatch("[^.]+") do
		-- DNS labels accept ASCII letters/digits/hyphens and UTF-8 bytes for
		-- internationalized names. Reject underscores and URI delimiters.
		if #label > 63 or label:match("^%-") or label:match("%-$")
			or label:find("[^%w%-\128-\255]")
		then
			return false
		end
	end
	return true
end

---@param url string
---@param scheme string
---@return opener.Plan
local function plan_url(url, scheme)
	if BLOCKED_SCHEMES[scheme] then
		return {
			action = "text",
			text = url,
			reason = "scheme '" .. printable(scheme) .. "' can carry code or privileged actions and is never launched",
		}
	end

	local authority = url:match("^[%a][%w+%.%-]*://([^/?#]*)")
	local requires_authority = scheme == "http" or scheme == "https" or scheme == "ftp" or scheme == "ftps"
	if (requires_authority and (not authority or not valid_authority(authority)))
		or (authority ~= nil and authority ~= "" and not valid_authority(authority))
	then
		return {
			action = "text",
			text = url,
			reason = "URL has no valid host or authority",
		}
	end

	if authority and authority:find("\\", 1, true) then
		return {
			action = "text",
			text = url,
			reason = "URL contains a backslash in its authority",
		}
	end

	---@type opener.OSPlan
	local plan = {
		action = "os",
		target = url,
		source_kind = "url",
		fallback = function()
			return {
				action = "text",
				text = url,
				reason = "no handler is available for this link",
			}
		end,
	}

	if LINK_SCHEMES[scheme] then
		if config.opener.confirm then
			plan.prompt = {
				text = "Open link with its default application?\n\n" .. describe_url(url),
				default_answer = config.opener.default_answer,
			}
		end
	else
		-- Preserve custom-protocol support, but never dispatch one implicitly.
		plan.prompt = {
			text = "Open custom '" .. printable(scheme) .. ":' link? This may launch an application.\n\n"
				.. describe_url(url),
			-- Custom protocols always require confirmation, even when ordinary
			-- confirmation is disabled. Respect the user's selected default.
			default_answer = config.opener.default_answer,
		}
	end

	return plan
end

-- file: URLs
---------------------------------------------------------------------------

--- Resolve a local `file:` URL. Remote hosts and malformed URLs are rejected.
---@param url string
---@return string|nil path
---@return string|nil reason
local function file_url_to_path(url)
	-- URI paths must percent-encode spaces and must not use platform separators.
	if url:find("%s") or url:find("\\", 1, true) then
		return nil, "file URL contains whitespace or a backslash"
	end

	local rest = url:sub(6)
	local host, path

	if rest:sub(1, 2) == "//" then
		host, path = rest:match("^//([^/]*)(.*)$")
		if host == nil then
			return nil, "malformed file URL"
		end

		-- Common Windows form: file://C:/path
		if IS_WINDOWS and host:match("^%a:$") then
			host, path = "", "/" .. host .. path
		end
	else
		-- RFC 8089 also permits file:/absolute/path.
		host, path = "", rest
	end

	if host ~= "" and host:lower() ~= "localhost" then
		return nil, "file URL with a remote host is not accessed"
	end

	path = path:gsub("[?#].*$", "")
	if path == "" or path:sub(1, 1) ~= "/" then
		return nil, "file URL has no absolute path"
	end

	-- Reject malformed %-escapes explicitly; URI decoders may leave them
	-- untouched instead of raising an error.
	local percent = path:find("%", 1, true)
	while percent do
		local escape = path:sub(percent + 1, percent + 2)
		if #escape ~= 2 or not escape:match("^%x%x$") then
			return nil, "invalid percent-encoding in file URL"
		end
		percent = path:find("%", percent + 3, true)
	end

	local decode_ok, filename = pcall(uri_to_fname, "file://" .. path)
	if not decode_ok or type(filename) ~= "string" then
		return nil, "invalid percent-encoding in file URL"
	end

	if filename:find("%c") then
		return nil, "decoded file path contains control characters"
	end

	if IS_WINDOWS and filename:match("^[\\/][\\/]") then
		return nil, "network or device path is not accessed"
	end

	return filename
end

---------------------------------------------------------------------------
-- Planning: decide WHAT to do. Nothing here opens or launches anything.
---------------------------------------------------------------------------

---@param text string
---@param reason string
---@return opener.TextPlan
local function text_plan(text, reason)
	return { action = "text", text = text, reason = reason }
end

---@param target string
---@param size integer|nil
---@param reason string
---@return opener.ViewPlan
local function view_plan(target, size, reason)
	return { action = "view", target = target, size = size, reason = reason }
end

---@param target string
---@param ask boolean
---@param question string
---@param fallback fun(): opener.Plan
---@param source_kind "file"|"directory"
---@param revalidate fun(): opener.Plan
---@return opener.OSPlan
local function os_plan(target, ask, question, fallback, source_kind, revalidate)
	---@type opener.OSPlan
	local plan = {
		action = "os",
		target = target,
		source_kind = source_kind,
		revalidate = revalidate,
		fallback = fallback,
		prompt = ask and {
			text = question .. "\n\n" .. printable(target),
			default_answer = config.opener.default_answer,
		} or nil,
	}
	return plan
end

--- List a directory as bounded text, with filenames escaped to one line each.
---@param dir string
---@return string
local function list_directory(dir)
	local folders, files = {}, {}
	local lines = { visible(dir) .. "/", "" }
	local scan, scan_err = uv.fs_scandir(dir)

	if not scan then
		table.insert(lines, "[directory listing failed: " .. printable(scan_err or "unknown error") .. "]")
		return table.concat(lines, "\n")
	end

	local count = 0
	local truncated = false
	while true do
		local name, kind, next_err = uv.fs_scandir_next(scan)
		if not name then
			-- luv returns `nil` alone at EOF, or `nil, err, err_name` when
			-- iteration fails. `kind` is the error message in that case.
			if kind or next_err then
				table.insert(lines, "[directory scan stopped: " .. printable(kind or next_err) .. "]")
			end
			break
		end

		count = count + 1
		if count > MAX_DIRECTORY_ENTRIES then
			truncated = true
			break
		end

		-- Some filesystems/libuv backends do not supply dirent type. Use lstat
		-- (not stat) so a symlink to a directory remains a symlink entry.
		if kind == nil then
			local entry_stat = uv.fs_lstat(vim.fs.joinpath(dir, name))
			kind = entry_stat and entry_stat.type or "unknown"
		end

		name = visible(name)
		if kind == "directory" then
			folders[#folders + 1] = name .. "/"
		else
			files[#files + 1] = name
		end
	end

	table.sort(folders)
	table.sort(files)
	vim.list_extend(lines, folders)
	vim.list_extend(lines, files)

	if truncated then
		table.insert(lines, "")
		table.insert(lines, "[listing truncated at " .. MAX_DIRECTORY_ENTRIES .. " entries]")
	elseif #folders == 0 and #files == 0 then
		table.insert(lines, "[empty directory]")
	end

	return table.concat(lines, "\n")
end

---@type fun(path: string): opener.Plan
local plan_path -- forward declaration: directory/file revalidation calls this below

---@type table<string, true>
local BUNDLE_DIRECTORY_EXTENSIONS = {
	app = true, bundle = true, framework = true, plugin = true, kext = true,
	workflow = true, action = true, saver = true, prefpane = true,
	xpc = true, appex = true, wdgt = true, pkg = true, mpkg = true,
}

---@param dir string canonical directory path
---@param stat uv.fs_stat.result
---@return opener.OSPlan
local function plan_directory(dir, stat)
	local ext = extension(dir)
	local launchable_bundle = (ext and BUNDLE_DIRECTORY_EXTENSIONS[ext])
		or (IS_WINDOWS and dir:find("%.[%w%-]+%b{}$", 1) ~= nil)

	-- Never send an application bundle itself to the OS. The parent folder is
	-- opened instead, so the bundle is browsed rather than launched.
	local target = launchable_bundle and vim.fs.dirname(dir) or dir

	local plan = os_plan(
		target,
		config.opener.confirm,
		"Open folder in the system file manager?",
		function()
			return text_plan(list_directory(dir), "folder shown as a text listing")
		end,
		"directory",
		function()
			return plan_path(dir)
		end
	)
	plan.identity = file_identity(stat)
	return plan
end

---@param path string canonical path
---@param stat uv.fs_stat.result
---@return opener.Plan
local function plan_file(path, stat)
	-- Inspect the file through a descriptor and verify it is still a regular
	-- file. This fails closed if the path changed after fs_stat/realpath.
	local head, opened_stat, read_err = read_file(path, TEXT_INSPECTION_BYTES)
	if not head or not opened_stat then
		return view_plan(
			path,
			nil,
			"file could not be inspected safely" .. (read_err and (": " .. printable(read_err)) or "")
		)
	end

	-- Detect a replacement between fs_stat() and open()/fstat(). If the
	-- filesystem exposes stable device/inode IDs, require them to match.
	if stat.dev and stat.ino and opened_stat.dev and opened_stat.ino
		and (stat.dev ~= opened_stat.dev or stat.ino ~= opened_stat.ino)
	then
		return view_plan(path, opened_stat.size, "file changed during inspection; shown in Neovim instead")
	end

	stat = opened_stat
	local reason = unsafe_reason(path, stat, head)
	if reason then
		return view_plan(path, stat.size, "not sent to the OS: " .. reason)
	end

	-- Text and source files should benefit from Neovim's full editing ecosystem
	-- regardless of extension. Binary/data formats continue to their native
	-- system handlers unless the denylist above identifies active/executable data.
	if not is_binary(head) then
		return view_plan(path, stat.size, "text content opened in a normal Neovim buffer")
	end

	local plan = os_plan(
		path,
		config.opener.confirm,
		"Open file with its default application?",
		function()
			return {
				action = "view",
				target = path,
				size = stat.size,
				reason = "no external handler is available; showing file bytes instead",
			}
		end,
		"file",
		function()
			return plan_path(path)
		end
	)
	plan.identity = file_identity(stat)
	return plan
end

---@param path string
---@return opener.Plan
plan_path = function(path)
	if IS_WINDOWS and is_windows_special_path(path) then
		-- UNC shares, Win32 device namespaces, and NT object-manager paths can
		-- access remote/device resources and are never opened or read.
		return text_plan(path, "network or device path is not accessed")
	end

	local normalized, normalize_err = normalize_path(path)
	if not normalized then
		return text_plan(path, normalize_err or "path could not be normalized safely")
	end

	local real = uv.fs_realpath(normalized)
	if not real then
		return text_plan(normalized, "file or directory does not exist")
	end

	if real:find("%c") then
		return text_plan(visible(real), "resolved path contains control characters; it is not opened")
	end

	local stat = uv.fs_stat(real)
	if not stat then
		return text_plan(real, "cannot inspect this path")
	end

	if stat.type == "directory" then
		local plan = plan_directory(real, stat)
		plan.revalidate = function()
			return plan_path(path)
		end
		return plan
	end

	if stat.type == "file" then
		local plan = plan_file(real, stat)
		if plan.action == "os" then
			plan.revalidate = function()
				return plan_path(path)
			end
		end
		return plan
	end

	-- Never read FIFOs, sockets, block/character devices, or other special files.
	return text_plan(
		real .. "\n\ntype: " .. tostring(stat.type) .. "\nsize: " .. tostring(stat.size),
		"not a regular file (" .. tostring(stat.type) .. "); contents are not read"
	)
end

--- Decide what to do with a URL or path without performing the action.
--- Every input returns a plan; unsafe inputs become visible text plans.
---@param input any
---@return opener.Plan
function M.plan(input)
	if type(input) ~= "string" then
		return text_plan(inspect_input(input), "input is not a string")
	end

	if input == "" then
		return text_plan("", "input is empty")
	end

	if #input > MAX_INPUT_LENGTH then
		return text_plan(input:sub(1, MAX_INPUT_LENGTH) .. "...", "input is too long; display truncated")
	end

	if input:find("%c") then
		return text_plan(input, "input contains control characters")
	end

	-- Windows UNC/device paths must be checked before any filesystem access or
	-- `//host` URL handling. On Windows, ambiguous forward-slash UNC input is
	-- deliberately not treated as a web URL.
	if IS_WINDOWS and is_windows_special_path(input) then
		return text_plan(input, "network or device path is not accessed")
	end

	-- Protocol-relative links are treated as HTTPS, but still validated below.
	if input:sub(1, 2) == "//" then
		if not input:match("^//[^/%?#\\%s]") then
			return text_plan(input, "web URL has no valid host")
		end
		input = "https:" .. input
	end

	local scheme = input:match("^(%a[%w+%.%-]*):")

	-- POSIX permits ':' in filenames. Preserve a real existing path such as
	-- `colon:name.txt` instead of interpreting it as a custom URL scheme.
	-- Known schemes and hierarchical URLs retain URL precedence.
	if scheme and not IS_WINDOWS then
		local candidate = scheme:lower()
		local is_known_scheme = candidate == "file"
			or LINK_SCHEMES[candidate]
			or BLOCKED_SCHEMES[candidate]
		if not is_known_scheme and uv.fs_stat(input) then
			return plan_path(input)
		end
	end

	-- `C:\\path` and `C:/path` are Windows paths, not URL schemes.
	if IS_WINDOWS and scheme and #scheme == 1 then
		scheme = nil
	end

	if not scheme then
		return plan_path(input)
	end

	scheme = scheme:lower()

	if scheme == "file" then
		local path, reason = file_url_to_path(input)
		if not path then
			return text_plan(input, reason or "invalid file URL")
		end
		return plan_path(path)
	end

	-- URL whitespace/backslashes can be interpreted differently by handlers.
	if input:find("%s") or input:find("\\", 1, true) then
		return text_plan(input, "URL contains whitespace or a backslash")
	end

	-- Route every non-file scheme through one policy function. Known active
	-- schemes are always text; standard links work normally; other schemes keep
	-- compatibility but require an explicit confirmation that defaults to No.
	return plan_url(input, scheme)
end

---------------------------------------------------------------------------
-- Effects
---------------------------------------------------------------------------

--- This is the only OS-launch boundary. Callers are limited to validated links,
--- non-denied regular files, and directories after planning/revalidation.
---@param target string
---@return boolean ok
---@return string|nil err
local function open_with_os(target)
	local ok, process, err = pcall(vim.ui.open, target)
	if not ok then
		return false, tostring(process)
	end
	if not process then
		return false, err or "no system handler available"
	end
	return true
end

---@type integer
local NAMESPACE = vim.api.nvim_create_namespace("opener")

--- Open a buffer in a new split without replacing the caller's window buffer.
--- If the current layout cannot fit a split, fall back to a new tab.
---@param buf integer
---@return integer win
local function show_buffer(buf)
	local api = vim.api
	local direction = config.opener.split or "right"
	local original_win = api.nvim_get_current_win()
	local original_buf = api.nvim_win_get_buf(original_win)

	---@return nil
	local function restore_original_view()
		if not api.nvim_win_is_valid(original_win) or not api.nvim_buf_is_valid(original_buf) then
			error("the original window or buffer was closed while opening the result")
		end
		if api.nvim_win_get_buf(original_win) ~= original_buf then
			api.nvim_win_set_buf(original_win, original_buf)
		end
	end

	---@param win integer
	---@return nil
	local function focus_result(win)
		if not api.nvim_win_is_valid(win) then
			error("Neovim closed the new opener window during an autocmd")
		end
		if api.nvim_win_get_buf(win) ~= buf then
			api.nvim_win_set_buf(win, buf)
		end
		restore_original_view()
		if api.nvim_get_current_win() ~= win then
			api.nvim_set_current_win(win)
		end
		if not api.nvim_win_is_valid(win) or api.nvim_win_get_buf(win) ~= buf then
			error("Neovim did not keep the result buffer in its new window")
		end
	end

	---@param win integer|nil
	---@return nil
	local function discard_window(win)
		if win and win ~= original_win and api.nvim_win_is_valid(win) then
			-- Closing a newly-created view is cleanup; an autocmd may already have
			-- closed it, so failure here must not mask the original error.
			pcall(api.nvim_win_close, win, true)
		end
		restore_original_view()
		if api.nvim_get_current_win() ~= original_win then
			pcall(api.nvim_set_current_win, original_win)
		end
	end

	---@return table<integer, true>
	local function snapshot_windows()
		local result = {}
		for _, tab in ipairs(api.nvim_list_tabpages()) do
			for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
				result[win] = true
			end
		end
		return result
	end

	local windows_before = snapshot_windows()
	local split_ok, split_result = pcall(api.nvim_open_win, buf, true, { split = direction })
	local split_err

	if split_ok and type(split_result) == "number" and split_result ~= 0
		and api.nvim_win_is_valid(split_result)
	then
		local focus_ok, focus_err = pcall(focus_result, split_result)
		if focus_ok then
			return split_result
		end
		discard_window(split_result)
		split_err = tostring(focus_err)
	else
		split_err = split_ok
			and "Neovim did not create a valid split window"
			or tostring(split_result)

		-- If nvim_open_win failed after an autocmd created the window, remove only
		-- newly-created windows that still display this opener's temporary buffer.
		if not split_ok then
			for win in pairs(snapshot_windows()) do
				if not windows_before[win] and win ~= original_win
					and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf
				then
					pcall(api.nvim_win_close, win, true)
				end
			end
		end
	end
	local tabs_before = {}
	for _, tab in ipairs(api.nvim_list_tabpages()) do
		tabs_before[tab] = true
	end

	local tab_ok, tab_err = pcall(vim.cmd, "tabnew")
	if not tab_ok then
		-- `:tabnew` can run user autocmds. Remove any tab created before one of
		-- those autocmds failed, then restore the caller's original view.
		for _, tab in ipairs(api.nvim_list_tabpages()) do
			if not tabs_before[tab] then
				for _, win in ipairs(api.nvim_tabpage_list_wins(tab)) do
					pcall(api.nvim_win_close, win, true)
				end
			end
		end
		discard_window(nil)
		error("could not open a new split (" .. split_err .. ") or tab (" .. tostring(tab_err) .. ")")
	end

	-- Do not assume `:tabnew` left focus in the new tab: TabNew/TabEnter autocmds
	-- are allowed to change focus. Locate the tab created by this operation.
	local target_win
	for _, tab in ipairs(api.nvim_list_tabpages()) do
		if not tabs_before[tab] then
			target_win = api.nvim_tabpage_get_win(tab)
			break
		end
	end

	if not target_win or not api.nvim_win_is_valid(target_win) or target_win == original_win then
		discard_window(nil)
		error("tab fallback did not create a separate valid window")
	end

	-- Capture the placeholder belonging to this exact new tab before replacing it.
	local placeholder = api.nvim_win_get_buf(target_win)
	local set_ok, set_err = pcall(api.nvim_win_set_buf, target_win, buf)
	if not set_ok then
		discard_window(target_win)
		error(set_err, 0)
	end

	local focus_ok, focus_err = pcall(focus_result, target_win)
	if not focus_ok then
		discard_window(target_win)
		error(focus_err, 0)
	end

	-- `:tabnew` creates a temporary empty buffer. This cleanup is best-effort;
	-- failure must not undo the successfully displayed result.
	if placeholder ~= buf and placeholder ~= original_buf and api.nvim_buf_is_valid(placeholder)
		and api.nvim_buf_get_name(placeholder) == ""
		and vim.bo[placeholder].buftype == ""
		and not vim.bo[placeholder].modified
	then
		pcall(api.nvim_buf_delete, placeholder, { force = true })
	end

	return target_win
end

--- Create a filename-less, read-only scratch buffer for URLs, metadata and hex.
--- Each invocation gets its own buffer and its own split/tab.
---@param spec { lines: string[], banner?: string }
---@return boolean ok
local function show_scratch(spec)
	local api = vim.api
	local buf = api.nvim_create_buf(false, true)

	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].buflisted = false
	vim.bo[buf].swapfile = false
	vim.bo[buf].undofile = false
	vim.bo[buf].modeline = false
	vim.bo[buf].modifiable = true
	vim.bo[buf].readonly = false
	vim.bo[buf].filetype = ""
	vim.bo[buf].syntax = ""
	vim.bo[buf].spell = false
	vim.bo[buf].foldmethod = "manual"
	vim.bo[buf].foldenable = false
	vim.bo[buf].formatoptions = ""
	vim.bo[buf].undolevels = -1

	api.nvim_buf_set_lines(buf, 0, -1, false, #spec.lines > 0 and spec.lines or { "" })
	api.nvim_buf_clear_namespace(buf, NAMESPACE, 0, -1)

	if spec.banner then
		api.nvim_buf_set_extmark(buf, NAMESPACE, 0, 0, {
			virt_lines = { { { "[opener] " .. printable(spec.banner), "WarningMsg" } } },
			virt_lines_above = true,
		})
	end

	vim.bo[buf].modified = false
	vim.bo[buf].modifiable = false
	vim.bo[buf].readonly = true

	local ok, win_or_err = pcall(show_buffer, buf)
	if not ok then
		if api.nvim_buf_is_valid(buf) then
			pcall(api.nvim_buf_delete, buf, { force = true })
		end
		error(win_or_err, 0)
	end

	return true
end

---@param plan opener.TextPlan
---@return boolean ok
---@return string|nil err
local function show_text(plan)
	local lines = {}
	for i, line in ipairs(vim.split(plan.text or "", "\n", { plain = true })) do
		lines[i] = visible(line)
	end
	return show_scratch({ lines = lines, banner = plan.reason })
end

--- Classic `offset  hex bytes  |ascii|` dump.
---@param data string
---@return string[]
local function hexdump(data)
	local lines = {}
	for offset = 1, #data, 16 do
		local chunk = data:sub(offset, offset + 15)
		local hex = chunk:gsub(".", function(char)
			return ("%02x "):format(char:byte())
		end)
		local ascii = chunk:gsub("[^\32-\126]", ".")
		table.insert(lines, ("%08x  %-48s |%s|"):format(offset - 1, hex, ascii))
	end
	return lines
end

--- Find an existing buffer by its exact absolute filename.
---@param path string
---@return integer|nil bufnr
local function find_named_buffer(path)
	local api = vim.api
	for _, bufnr in ipairs(api.nvim_list_bufs()) do
		if api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].buftype == "" then
			local name = api.nvim_buf_get_name(bufnr)
			if name == path then
				return bufnr
			end

			-- A loaded buffer may have been opened through a relative path or
			-- symlink. Reuse its in-memory contents, but do not reload an unloaded
			-- symlink alias: its target may have changed since it was first named.
			if api.nvim_buf_is_loaded(bufnr) and name ~= ""
				and not name:find("://", 1, true) and uv.fs_realpath(name) == path
			then
				return bufnr
			end
		end
	end
end

---@param bufnr integer
---@param path string canonical path
---@return boolean
local function buffer_matches_path(bufnr, path)
	local name = vim.api.nvim_buf_get_name(bufnr)
	return name == path
		or (name ~= "" and not name:find("://", 1, true) and uv.fs_realpath(name) == path)
end

--- Open a local text file through Neovim's ordinary file-reading pipeline.
---
--- This deliberately does NOT use `:noautocmd`: normal BufRead/FileType/BufEnter
--- events are needed by LSP, Treesitter, syntax, and user plugins. The file's
--- contents are not sourced or evaluated by `:edit`. Modelines are disabled
--- before reading and remain disabled for the resulting buffer.
---@param path string canonical absolute path
---@param expected_data string bounded sample originally inspected
---@param expected_stat uv.fs_stat.result stat from the same descriptor read
---@return boolean ok
---@return string|nil err
local function open_normal_file(path, expected_data, expected_stat)
	-- Re-read the same bounded sample immediately before invoking Neovim's normal
	-- reader. This narrows the planning/read race, but cannot make Neovim's later
	-- file read atomic with this descriptor check.
	local current_data, verified_stat, verify_err = read_file(path, TEXT_INSPECTION_BYTES)
	if not current_data or not verified_stat then
		return false, verify_err or "file is no longer a readable regular file"
	end
	if current_data ~= expected_data
		or file_identity_changed(file_identity(expected_stat), file_identity(verified_stat))
	then
		return false, "file changed during inspection; refusing to load a different version"
	end

	local api = vim.api
	local original_win = api.nvim_get_current_win()
	local original_buf = api.nvim_win_get_buf(original_win)
	local old_modelines = vim.o.modelines
	local old_exrc = vim.o.exrc
	local existing_buf = find_named_buffer(path)
	local existing_modeline = existing_buf and vim.bo[existing_buf].modeline
	local target_win
	---@type integer|nil
	local target_buf = existing_buf
	local opened_buf

	local ok, err = pcall(function()
		-- Prevent modelines and local exrc files from being processed during the
		-- ordinary file-read lifecycle. The target buffer keeps modeline=false.
		vim.o.modelines = 0
		vim.o.exrc = false

		-- Create a separate view first; never run buffer allocation or :edit in
		-- the caller's window. show_buffer also repairs source-window changes made
		-- by window/tab creation autocmds.
		target_win = show_buffer(original_buf)

		if not api.nvim_win_is_valid(target_win) then
			error("the new opener window was closed before loading the file")
		end
		if api.nvim_get_current_win() ~= target_win then
			api.nvim_set_current_win(target_win)
		end

		if not target_buf then
			-- `bufadd()` accepts a literal path and does not run file-reading
			-- autocommands. The documented `nvim_buf_call(..., vim.cmd.edit)`
			-- sequence below performs the normal read without Ex filename expansion.
			target_buf = vim.fn.bufadd(path)
			if type(target_buf) ~= "number" or target_buf <= 0
				or not api.nvim_buf_is_valid(target_buf)
			then
				error("Neovim could not allocate a buffer for the requested file")
			end
		end

		---@cast target_buf integer
		if vim.bo[target_buf].buftype ~= "" then
			error("the requested path is already associated with a non-file buffer")
		end
		vim.bo[target_buf].buflisted = true
		vim.bo[target_buf].modeline = false

		-- BufAdd autocmds are allowed to run, but they must not silently replace
		-- the source window or steal the destination window before the read.
		if not api.nvim_win_is_valid(original_win) or not api.nvim_buf_is_valid(original_buf) then
			error("the original window or buffer was closed by a BufAdd autocmd")
		end
		if api.nvim_win_get_buf(original_win) ~= original_buf then
			api.nvim_win_set_buf(original_win, original_buf)
		end
		if not api.nvim_win_is_valid(target_win) then
			error("the new opener window was closed by a BufAdd autocmd")
		end
		if api.nvim_get_current_win() ~= target_win then
			api.nvim_set_current_win(target_win)
		end

		-- An unloaded buffer must go through Neovim's regular reader so BufRead,
		-- FileType, LSP and Treesitter integrations attach normally. Existing
		-- loaded buffers are reused as-is to preserve their unsaved contents.
		if not api.nvim_buf_is_loaded(target_buf) then
			api.nvim_buf_call(target_buf, function()
				vim.cmd("keepalt edit")
			end)
		end

		if not api.nvim_win_is_valid(target_win) then
			error("the new opener window was closed while loading the file")
		end
		if not api.nvim_buf_is_loaded(target_buf) then
			error("Neovim did not load the requested file buffer")
		end

		-- Attach the loaded buffer to the new view only after its normal read has
		-- completed. This keeps BufRead processing out of the caller's window.
		api.nvim_win_set_buf(target_win, target_buf)
		opened_buf = api.nvim_win_get_buf(target_win)
		if not buffer_matches_path(opened_buf, path) then
			error("Neovim did not open the requested file in the new window")
		end

		vim.bo[opened_buf].modeline = false

		-- User autocmds may change focus or the source window's buffer. Restore
		-- the source and leave focus on the new result window.
		if not api.nvim_win_is_valid(original_win) or not api.nvim_buf_is_valid(original_buf) then
			error("the original window or buffer was closed while loading the file")
		end
		if api.nvim_win_get_buf(original_win) ~= original_buf then
			api.nvim_win_set_buf(original_win, original_buf)
		end
		if api.nvim_get_current_win() ~= target_win then
			api.nvim_set_current_win(target_win)
		end
	end)

	-- Always restore temporary global settings, including when split creation,
	-- :edit, or an autocmd fails. The opened target buffer keeps modeline=false.
	vim.o.modelines = old_modelines
	vim.o.exrc = old_exrc

	if existing_buf and existing_buf ~= opened_buf and api.nvim_buf_is_valid(existing_buf) then
		vim.bo[existing_buf].modeline = existing_modeline
	end

	if not ok then
		-- A BufRead/FileType autocmd may fail after the target buffer has already
		-- loaded. Restore the source buffer in the temporary view and close only
		-- that view; keep any partially loaded target buffer alive.
		if target_win and api.nvim_win_is_valid(target_win) and target_win ~= original_win then
			if api.nvim_buf_is_valid(original_buf) then
				pcall(api.nvim_win_set_buf, target_win, original_buf)
			end
			pcall(api.nvim_win_close, target_win, true)
		end

		if api.nvim_win_is_valid(original_win) and api.nvim_win_is_valid(original_buf) then
			if api.nvim_win_get_buf(original_win) ~= original_buf then
				pcall(api.nvim_win_set_buf, original_win, original_buf)
			end
			if api.nvim_get_current_win() ~= original_win then
				pcall(api.nvim_set_current_win, original_win)
			end
		end
		return false, tostring(err)
	end

	return true
end

--- Show an unsafe/unknown local file without launching it.
--- Human-readable content uses a real normal buffer so Neovim integrations work.
--- Binary content uses a bounded hex scratch buffer instead.
---@param plan opener.ViewPlan
---@return boolean ok
---@return string|nil err
local function show_file_text(plan)
	local data, stat, read_err = read_file(plan.target, TEXT_INSPECTION_BYTES)
	if not data or not stat then
		return show_scratch({
			lines = {
				plan.target,
				"",
				"Unable to read file safely: " .. printable(read_err or "unknown read error"),
			},
			banner = plan.reason,
		})
	end

	if is_binary(data) then
		local shown = data:sub(1, BINARY_VIEW_BYTES)
		local notes = {
			plan.reason or "file was not launched",
			"binary content; hex dump of first " .. #shown .. " bytes",
		}
		local size = (stat and stat.size) or plan.size
		if size and size > #shown then
			table.insert(notes, "hex view is truncated")
		end

		return show_scratch({
			lines = hexdump(shown),
			banner = table.concat(notes, " | "),
		})
	end

	local opened, open_err = open_normal_file(plan.target, data, stat)
	if opened then
		return true
	end

	local lines = {}
	for index, line in ipairs(vim.split(data, "\n", { plain = true })) do
		lines[index] = visible(line)
	end
	return show_scratch({
		lines = lines,
		banner = (plan.reason or "file was not launched")
			.. " | normal buffer could not be opened safely: " .. printable(open_err),
	})
end

---@param prompt { text: string, default_answer: url-open.Config.Opener.DefaultAnswer }
---@return boolean accepted
local function confirm(prompt)
	-- Built-in confirmation uses the command area; no picker or float is created.
	-- Escape/Ctrl-C returns zero, which is always treated as a rejection.
	local default = prompt.default_answer == "yes" and 1 or 2
	return vim.fn.confirm(prompt.text, "&Yes\n&No", default, "Question") == 1
end

---@param plan opener.Plan
---@return boolean ok
---@return string|nil err
---@return opener.Plan|nil result_plan
local function execute(plan)
	if plan.action == "os" then
		local ok, err = open_with_os(plan.target)
		if ok then
			return true, nil, plan
		end

		if plan.fallback then
			local fallback = plan.fallback()
			local shown, show_err, result_plan = execute(fallback)
			if shown then
				return true, nil, result_plan or fallback
			end
			return false, show_err or err
		end

		return false, err
	end

	if plan.action == "view" then
		local ok, err = show_file_text(plan)
		return ok, err, plan
	end

	local ok, err = show_text(plan)
	return ok, err, plan
end

---------------------------------------------------------------------------
-- Public entry point
---------------------------------------------------------------------------

--- Re-check local filesystem targets immediately before handing them to the OS.
--- This narrows (but cannot entirely eliminate) path-replacement races.
---@param plan opener.Plan
---@return opener.Plan
local function revalidate_plan(plan)
	if plan.action ~= "os" or not plan.revalidate then
		return plan
	end

	local fresh = plan.revalidate()

	-- Revalidation may discover that a formerly OS-openable target is now
	-- unsafe, text, missing, or otherwise not eligible for an external handler.
	-- Use that new plan directly instead of trying to compare it as an OS plan.
	if fresh.action ~= "os" then
		return fresh
	end

	-- Never reuse approval when a file changes into a directory (or vice versa).
	if plan.source_kind and fresh.source_kind and plan.source_kind ~= fresh.source_kind then
		if fresh.source_kind == "directory" and fresh.target then
			return text_plan(
				list_directory(fresh.target),
				"target type changed after confirmation; shown as a directory listing"
			)
		elseif fresh.source_kind == "file" and fresh.target then
			return view_plan(
				fresh.target,
				fresh.size,
				"target changed from a directory to a file after confirmation; shown in Neovim instead"
			)
		end
		return text_plan(
			fresh.target or plan.target or "",
			"target type changed after confirmation; it was not sent to the OS"
		)
	end

	-- A file or directory may have been replaced while a confirmation dialog was
	-- open. Compare filesystem identity where the platform exposes it.
	if plan.identity and fresh.action == "os" and fresh.identity
		and file_identity_changed(plan.identity, fresh.identity)
	then
		if fresh.source_kind == "directory" and fresh.target then
			return text_plan(
				list_directory(fresh.target),
				"directory was replaced after confirmation; shown as a listing instead"
			)
		end
		return view_plan(
			fresh.target or plan.target,
			fresh.size,
			"file was replaced after confirmation; shown in Neovim instead"
		)
	end

	-- Do not redirect approval through a replaced symlink or changed canonical path.
	if plan.target ~= fresh.target then
		if fresh.source_kind == "directory" and fresh.target then
			return text_plan(
				list_directory(fresh.target),
				"resolved directory changed after confirmation; shown as a listing instead"
			)
		end
		if fresh.source_kind == "file" and fresh.target then
			return view_plan(
				fresh.target,
				fresh.size,
				"resolved file path changed after confirmation; shown in Neovim instead"
			)
		end
		return text_plan(fresh.target or plan.target or "", "target changed after confirmation; it was not sent to the OS")
	end

	return fresh
end

--- Open links/files/folders. Clearly executable or active files are displayed in Neovim;
--- ordinary and unfamiliar non-executable data formats can use their native handlers.
---
--- `on_done` is called exactly once with:
---   "ok"        handed to the system handler
---   "text"      shown in a Neovim buffer (normal file buffer for readable files)
---   "cancelled" declined at the confirmation prompt
---   "error"     no safe display/open operation could be completed
---
---@param input any URL or path
---@param on_done? opener.DoneCallback
---@return nil
function M.open(input, on_done)
	local plan = M.plan(input)
	local label = printable(plan.target or (type(input) == "string" and input or inspect_input(input)))
	local completed = false
	local started = false

	---@param status opener.Status
	---@param message string
	local function finish(status, message)
		if completed then
			return
		end
		completed = true

		if on_done then
			on_done(status, message)
		elseif status == "error" then
			logger.error(message)
		elseif status == "text" then
			logger.info(message)
		end
	end

	---@return nil
	local function run()
		if started or completed then
			return
		end
		started = true

		local current = revalidate_plan(plan)
		local ok, err, result_plan = execute(current)
		if not ok then
			finish("error", "Failed to open " .. label .. (err and (": " .. printable(err)) or ""))
			return
		end

		local actual = result_plan or current
		if actual.action == "os" then
			finish("ok", "Opened with system handler: " .. label)
		else
			local suffix = actual.reason and (" (" .. actual.reason .. ")") or ""
			finish("text", "Opened in Neovim: " .. label .. suffix)
		end
	end

	-- Only OS plans can carry confirmation prompts. Narrow the plan union
	-- before accessing the OS-only field so LuaLS can verify this branch.
	if plan.action ~= "os" or not plan.prompt then
		return run()
	end

	-- `vim.fn.confirm()` is a synchronous built-in UI function. Let unexpected
	-- errors surface instead of disguising them as ordinary opener failures.
	if confirm(plan.prompt) then
		run()
	else
		finish("cancelled", "Cancelled: " .. label)
	end
end

return M
