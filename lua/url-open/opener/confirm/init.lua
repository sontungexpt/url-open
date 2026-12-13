--- Confirming opener (redesign): validate, confirm, then open.
---
--- Public API:
---   - M.plan(input): classify a URL/path into a safe action plan (no side effects)
---   - M.open(input, opts?, on_done?): confirm, revalidate, then execute
---
--- Safety model:
---   - Uses vim.uri.parse() for URI structure/userinfo/host/port parsing.
---   - Applies stricter local policy on top (blocked schemes, host rules, file/path checks).
---   - Revalidates file identity/fingerprint before opening to reduce TOCTOU risk.
---   - Requires confirmation UI for user-approved actions.

local vim = vim
local type = type
local uv, fs = vim.uv, vim.fs
local bit = require("bit")
local band, bor = bit.band, bit.bor
local uri_to_fname = vim.uri.to_fname or vim.uri_to_fname

local config = require("url-open.config").current

local M = {}

local is_windows = (function()
    local s = uv.os_uname().sysname:lower()
    return not not (s:find("windows") or s:find("mingw"))
end)()

local MAX_INPUT_LENGTH = 8000
local TEXT_INSPECTION_BYTES = 1024 * 1024
local MAX_REVALIDATION_RETRIES = 3
local EXECUTE_PERMISSION_BITS = 0x49 -- 0o111
local DEEP_SCAN_BYTES = 8 * 1024 * 1024
local DANGEROUS_EMBEDDED_MARKERS = { "vbaProject.bin", "vbaProjectSignature.bin", "word/vbaProject.bin", "xl/vbaProject.bin", "ppt/vbaProject.bin" }

local function set(words)
    local t = {}
    for w in vim.gsplit(words, "%s+", { trimempty = true }) do t[w] = true end
    return t
end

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

local ACTIVE_CONTENT_EXTENSIONS = set([[
	html htm xhtml shtml xht svg svgz xml xsl xslt mhtml mht
	docm dotm xlsm xltm xlam pptm potm ppam ppsm sldm
	doc dot xls xlt xla ppt pot pps xlsb xltb
	accdb accde accdr accdt vsd vsdm vss vssm vst vstm mpp mpt
	pdf epub ps eps slk iqy oqy rqy wbk
	odt ods odp odb odg odf ott ots otp otg otc otm
]])

local BUNDLE_DIRECTORY_EXTENSIONS = set([[
	app bundle framework plugin kext workflow action saver prefpane xpc appex wdgt pkg mpkg
]])

local LINK_SCHEMES = set("http https ftp ftps mailto tel sms")
local BLOCKED_SCHEMES = set([[
	javascript vbscript data blob about jar mhtml shell msdt ms-msdt
	search-ms ms-search ms-officecmd ms-appinstaller ms-cxh ms-cxh-full
]])

-- Magic-byte signatures used for content classification.
local SHELL_LINK_SIGNATURE = "\076\000\000\000\001\024\002\000\000\000\000\000\192\000\000\000\000\000\000\070"
local EXECUTABLE_SIGNATURES = {
    "MZ", "\127ELF",
    "\254\237\250\206", "\254\237\250\207",
    "\206\250\237\254", "\207\250\237\254",
    "\202\254\186\190", "\190\186\254\202",
    "\202\254\186\191", "\191\186\254\202",
    "\000asm",
}
local ACTIVE_CONTENT_SIGNATURES = {
    "\208\207\017\224\161\177\026\225", -- OLE2/CFB (legacy Office, MSI, etc.)
    SHELL_LINK_SIGNATURE, "FWS", "CWS", "ZWS",
}
local BINARY_SIGNATURES = {
    "\137PNG\r\n\026\n", "\255\216\255", "GIF87a", "GIF89a",
    "II\042\000", "MM\000\042", "PK\003\004", "PK\005\006", "PK\007\008",
    "\031\139", "BZh", "\2537zXZ\000", "\040\181\047\253",
    "\004\034\077\030", "7z\188\175\039\028", "Rar!\026\007",
    "OggS", "fLaC", "ID3", "MThd", "\255\251", "\255\250", "\255\243",
    "\255\242", "\255\241", "\255\249", "FWS", "CWS", "ZWS",
    SHELL_LINK_SIGNATURE, "\000\000\001\186", "\000\000\001\179",
    "wOFF", "wOF2", "\208\207\017\224\161\177\026\225",
}
local ACTIVE_MARKUP_TAGS = set([[
	!doctype !entity !element !attlist ?xml ?xml-stylesheet html head body svg script iframe object embed meta
	xsl:stylesheet xsl:transform applet frame frameset link base form
]])

local WINDOWS_PATHEXT = is_windows and set((uv.os_getenv("PATHEXT") or ""):gsub("[.;]", " "):lower()) or {}
local WINDOWS_RESERVED_NAMES = set("CON PRN AUX NUL CONIN$ CONOUT$")

--- Sanitize untrusted text for UI/messages (prevents control/escape injection).
---@param value any Value to stringify and sanitize.
---@return string safe Printable text with control chars replaced.
local function printable(value)
    return (tostring(value):gsub("%c", "?"))
end

--- Render control chars visibly for diagnostics (keeps tabs, escapes others).
---@param line string Raw line text.
---@return string safe Line safe for display.
local function visible(line)
    line = line:gsub("\r$", "")
    return (line:gsub("%c", function(c)
        return c == "\t" and c or ("\\x%02X"):format(c:byte())
    end))
end

-- Reject UNC/device/ADS/reserved Windows paths that should never be auto-opened.
---@param path string Candidate filesystem path.
---@return boolean blocked True when path is a Windows special/device/UNC/ADS/reserved name.
local function is_windows_special_path(path)
    if path:sub(1, 2) == "\\\\" or path:sub(1, 4) == "\\??\\" or path:sub(1, 8):lower() == "\\device\\" or path:find("^//[^/]+") then
        return true
    end
    local drive = path:match("^/?%a:")
    if drive then
        local next_char = path:sub(#drive + 1, #drive + 1)
        if next_char ~= "/" and next_char ~= "\\" then return true end
        if path:find(":", #drive + 1, true) then return true end
    end
    for component in path:gmatch("[^/\\]+") do
        local stem = (component:match("^([^%.:]+)") or component):gsub("[%s%.]+$", ""):upper()
        if WINDOWS_RESERVED_NAMES[stem] or stem:find("^COM[1-9]$") or stem:find("^LPT[1-9]$") then
            return true
        end
    end
    return false
end

--- Return normalized lowercase file extension (Windows trailing dot/space trimmed).
---@param path string File path or name.
---@return string|nil ext Lowercase extension, or nil when absent.
local function extension(path)
    local name = fs.basename(path) or path
    if is_windows then name = name:gsub("[%s.]+$", "") end
    local ext = name:match("^.+%.([^.]+)$")
    return ext and ext:lower() or nil
end

-- Open a file for inspection only (no symlink follow / no FIFO block on Unix when available).
---@param path string Absolute/normalized file path.
---@return integer|nil fd Read-only file descriptor.
---@return string|nil err Error message when open fails.
local function open_readonly(path)
    if is_windows then return uv.fs_open(path, "r", 0) end
    local c = uv.constants or {}
    if type(c.O_RDONLY) ~= "number" then return nil, "safe read-only file-open flag is unavailable" end
    local flags = c.O_RDONLY
    if type(c.O_NONBLOCK) == "number" then flags = bor(flags, c.O_NONBLOCK) end
    if type(c.O_NOFOLLOW) == "number" then flags = bor(flags, c.O_NOFOLLOW) end
    return uv.fs_open(path, flags, 0)
end

--- Read up to `limit` bytes from a regular file descriptor.
---@param path string File path to inspect.
---@param limit integer Maximum bytes to read.
---@return string|nil data File prefix/content.
---@return uv.fs_stat.result|nil stat fstat result for the opened file.
---@return string|nil err Error message when inspection fails.
local function read_file(path, limit)
    local fd, err = open_readonly(path)
    if not fd then return nil, nil, err end
    ---@cast fd integer
    local stat = uv.fs_fstat(fd)
    if not stat then
        uv.fs_close(fd)
        return nil, nil, "cannot inspect opened file"
    end
    if stat.type ~= "file" then
        uv.fs_close(fd)
        return nil, stat, "target changed and is no longer a regular file"
    end
    local data = uv.fs_read(fd, limit, 0)
    uv.fs_close(fd)
    if data == nil then return nil, stat, "cannot read file" end
    ---@cast data string
    return data, stat
end

-- Capture identity/mtime metadata for TOCTOU revalidation.
---@param stat uv.fs_stat.result|table Stat-like table.
---@return url-open.confirm.FileSnapshot snapshot Stable identity snapshot.
local function file_snapshot(stat)
    local mtime, ctime = stat.mtime or {}, stat.ctime or {}
    return {
        dev = stat.dev, ino = stat.ino, size = stat.size, mode = stat.mode,
        mtime_sec = mtime.sec, mtime_nsec = mtime.nsec,
        ctime_sec = ctime.sec, ctime_nsec = ctime.nsec,
    }
end

--- Check whether two snapshots refer to different file state/content identity.
---@param a url-open.confirm.FileSnapshot Previous snapshot.
---@param b url-open.confirm.FileSnapshot Current snapshot.
---@return boolean changed True when any identity-relevant field changed.
local function file_snapshot_changed(a, b)
    return a.dev ~= b.dev or a.ino ~= b.ino or a.size ~= b.size or a.mode ~= b.mode
        or a.mtime_sec ~= b.mtime_sec or a.mtime_nsec ~= b.mtime_nsec
        or a.ctime_sec ~= b.ctime_sec or a.ctime_nsec ~= b.ctime_nsec
end

--- Normalize common BOM/UTF-16 heads to an ASCII-ish prefix for signature checks.
---@param data string Raw bytes.
---@return string head Normalized text/bytes prefix.
local function ascii_head(data)
    if data:sub(1, 3) == "\239\187\191" then return data:sub(4) end
    if data:sub(1, 4) == "\255\254\000\000" or data:sub(1, 4) == "\000\000\254\255" then return (data:sub(5):gsub("\0", "")) end
    if data:sub(1, 2) == "\255\254" or data:sub(1, 2) == "\254\255" then return (data:sub(3):gsub("\0", "")) end
    return data
end

-- Detect executable/script signatures (shebangs incl. NUL-padded UTF-16 forms, binaries).
---@param data string Raw file bytes.
---@return boolean executable True when content looks executable.
local function has_executable_signature(data)
    local head = ascii_head(data)
    if head:sub(1, 8) == "#\000\000\000!\000\000\000" or head:sub(1, 8) == "\000\000\000#\000\000\000!"
        or head:sub(1, 4) == "#\000!\000" or head:sub(1, 4) == "\000#\000!" then
        head = head:gsub("\0", "")
    end
    if head:find("^#!%s*[%w_./~-]") then return true end
    for _, sig in ipairs(EXECUTABLE_SIGNATURES) do
        if data:sub(1, #sig) == sig then return true end
    end
    return false
end

--- Check text for active markup tags.
---@param text string Text/buffer to scan.
---@return boolean active
local function has_active_markup_text(text)
    if not text:find("<", 1, true) then return false end
    for tag in text:gmatch("<([!?%a][%w:?!%-]*)[%s/>?]") do
        if ACTIVE_MARKUP_TAGS[tag:lower()] then return true end
    end
    return false
end

--- Check bytes for dangerous embedded macro markers (zip/OOXML containers).
---@param data string Raw bytes.
---@return boolean found
local function has_dangerous_embedded_marker(data)
    for _, marker in ipairs(DANGEROUS_EMBEDDED_MARKERS) do
        if data:find(marker, 1, true) then return true end
    end
    return false
end

-- Detect active HTML/XML/SVG markup tags that can execute or trigger actions.
---@param data string Raw file bytes (already capped by caller).
---@return boolean active True when active markup is found.
local function has_active_markup(data)
    return has_active_markup_text(ascii_head(data))
end

--- Stream-scan a file for active markup / embedded macro markers beyond the initial prefix.
---@param path string File path.
---@param head string Already-read prefix.
---@param size? number Known file size.
---@return boolean active
local function has_deep_active_content(path, head, size)
    local total = type(size) == "number" and size or #head
    if #head >= total or #head >= DEEP_SCAN_BYTES then return false end

    local fd = open_readonly(path)
    if not fd then return false end
    ---@cast fd integer
    local offset, tail, limit = #head, head:sub(-512), math.min(total, DEEP_SCAN_BYTES)
    while offset < limit do
        local chunk = uv.fs_read(fd, math.min(65536, limit - offset), offset)
        if not chunk or chunk == "" then break end
        local window = tail .. chunk
        if has_dangerous_embedded_marker(window) or has_active_markup_text(ascii_head(window)) then
            uv.fs_close(fd)
            return true
        end
        offset = offset + #chunk
        tail = window:sub(-512)
    end
    uv.fs_close(fd)
    return false
end

--- Read a little-endian uint32.
---@param data string Raw bytes.
---@param offset integer 1-based byte offset.
---@return integer|nil value Decoded integer, or nil when out of bounds.
local function uint32_le(data, offset)
    local b1, b2, b3, b4 = data:byte(offset, offset + 3)
    if not b4 then return nil end
    return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

--- Validate BMP header structure.
---@param data string Raw file bytes.
---@return boolean valid True when bytes look like a BMP.
local function is_bmp(data)
    if data:sub(1, 2) ~= "BM" or #data < 26 then return false end
    local file_size = uint32_le(data, 3)
    local pixel_offset = uint32_le(data, 11)
    local dib_size = uint32_le(data, 15)
    local valid_dib = dib_size == 12 or dib_size == 40 or dib_size == 52 or dib_size == 56 or dib_size == 64 or
        dib_size == 108 or dib_size == 124
    if not valid_dib then return false end
    local header_end = 14 + dib_size
    return file_size ~= nil and pixel_offset ~= nil and file_size >= header_end and pixel_offset >= header_end and
        pixel_offset <= file_size
end

--- Validate RIFF/RIFF-based container header.
---@param data string Raw file bytes.
---@return boolean valid True when bytes look like a known RIFF form.
local function is_riff(data)
    if data:sub(1, 4) ~= "RIFF" and data:sub(1, 4) ~= "RIFX" then return false end
    local form = data:sub(9, 12)
    return form == "WEBP" or form == "WAVE" or form == "AVI " or form == "AIFF" or form == "AIFC" or form == "RMID" or
        form == "ACON"
end

-- Heuristic binary detection (keeps UTF-16 BOM text as non-binary).
---@param data string Raw file bytes.
---@return boolean binary True when content should be treated as binary.
local function is_binary(data)
    local bom4, bom2 = data:sub(1, 4), data:sub(1, 2)
    if bom4 == "\255\254\000\000" or bom4 == "\000\000\254\255" or bom2 == "\255\254" or bom2 == "\254\255" then
        return false
    end
    if is_bmp(data) or is_riff(data) then return true end
    if data:sub(1, 1024):find("%PDF-", 1, true) then return true end -- PDF header may be offset
    for _, sig in ipairs(EXECUTABLE_SIGNATURES) do
        if data:sub(1, #sig) == sig then return true end
    end
    for _, sig in ipairs(BINARY_SIGNATURES) do
        if data:sub(1, #sig) == sig then return true end
    end
    if data:sub(5, 8) == "ftyp" or data:find("\0", 1, true) then return true end
    local _, controls = data:gsub("[\1-\8\11\14-\31\127]", "")
    return (#data < 256 and controls > 0) or controls > #data * 0.01
end

-- Classify risky file content/extension; ordered from strongest signal to fallback.
---@param path string Local file path.
---@param stat uv.fs_stat.result|table File stat for mode/metadata checks.
---@param head string Inspected file prefix bytes.
---@return string|nil reason User-facing risk reason, or nil when no risk found.
local function unsafe_reason(path, stat, head)
    local ext = extension(path)
    if has_executable_signature(head) then return "This file appears to be an executable or script." end
    local preamble = head:sub(1, 1024)
    for _, sig in ipairs(ACTIVE_CONTENT_SIGNATURES) do
        if preamble:sub(1, #sig) == sig then return "This file format may contain active content." end
    end
    if preamble:find("%PDF-", 1, true) then return "PDF files can contain active actions or embedded scripts." end
    if preamble:find("%!PS", 1, true) then return "PostScript files can contain executable instructions." end
    if has_dangerous_embedded_marker(head) then
        return "This file appears to contain embedded macro content."
    end
    if has_active_markup(head) then
        return "This file appears to contain active web or XML content."
    end
    -- Deep scan (bounded) for active markup/macros missed by prefix inspection.
    if type(stat.size) == "number" and stat.size > #head and #head < DEEP_SCAN_BYTES then
        local likely_markup = head:find("<", 1, true) or ext == "html" or ext == "htm" or ext == "svg" or ext == "xml"
            or ext == "xhtml" or ext == "shtml" or ext == "xht" or ext == "svgz" or ext == "xsl" or ext == "xslt"
            or ext == "mhtml" or ext == "mht"
        local likely_container = preamble:sub(1, 4) == "PK\003\004" or preamble:sub(1, 4) == "PK\005\006" or preamble:sub(1, 4) == "PK\007\008"
        if (likely_markup or likely_container or not is_binary(head)) and has_deep_active_content(path, head, stat.size) then
            return "This file appears to contain active web, XML, or embedded macro content."
        end
    end
    if not is_windows and type(stat.mode) == "number" and band(stat.mode, EXECUTE_PERMISSION_BITS) ~= 0 and is_binary(head) then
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

--- Build a blocked plan.
---@param text string Display/context text.
---@param reason string User-facing block reason.
---@param extra? table<string, any> Extra plan fields (target/source_kind/etc).
---@return url-open.confirm.BlockedPlan plan
local function blocked_plan(text, reason, extra)
    local plan = { action = "blocked", text = text, reason = reason }
    if extra then for k, v in pairs(extra) do plan[k] = v end end
    return plan
end

--- Validate IPv4 literal (strict decimal octets, no leading-zero tricks).
---@param addr string Host string.
---@return boolean valid
local function valid_ipv4(addr)
    if not addr:find("^%d+%.%d+%.%d+%.%d+$") then return false end
    for octet in addr:gmatch("[^.]+") do
        local n = tonumber(octet)
        if not n or #octet > 3 or (#octet > 1 and octet:sub(1, 1) == "0") or n > 255 then return false end
    end
    return true
end

--- Validate IPv6 literal (including embedded IPv4 tail).
---@param addr string Host string (without brackets).
---@return boolean valid
local function valid_ipv6(addr)
    if addr == "" or addr:find("[^%x:%.]") or addr:find(":::", 1, true) then return false end
    if addr:sub(1, 1) == ":" and addr:sub(1, 2) ~= "::" then return false end
    if addr:sub(-1) == ":" and addr:sub(-2) ~= "::" then return false end
    local compression = addr:find("::", 1, true)
    if compression and addr:find("::", compression + 2, true) then return false end
    local groups, final_part = 0, addr:match("([^:]+)$")
    for part in addr:gmatch("[^:]+") do
        if part:find(".", 1, true) then
            if part ~= final_part or addr:sub(-1) == ":" or not valid_ipv4(part) then return false end
            groups = groups + 2
        elseif #part > 4 then
            return false
        else
            groups = groups + 1
        end
    end
    return (compression and groups < 8) or (not compression and groups == 8)
end

--- Validate a parsed URI host (stricter than vim.uri.parse's authority char checks).
---@param host string|nil
---@return boolean
local function valid_host(host)
    if not host or host == "" or host:find("[%s%c/%?#\\@]") then return false end
    if host:find(":", 1, true) then return valid_ipv6(host) end -- decoded IPv6 (no brackets)
    if host:find([=[[%z\1-\31%%<>\"'`{}|^\\]]=]) or host:find("%.%.") then return false end
    local no_dot = host:gsub("%.$", "")
    if no_dot == "" or #no_dot > 253 or no_dot:sub(1, 1) == "." then return false end
    local final = no_dot:match("([^.]+)$")
    -- Reject numeric/hex-looking final labels unless the whole host is a valid IPv4.
    if final and (final:find("^%d+$") or final:find("^0[xX]%x*$")) and not valid_ipv4(no_dot) then return false end
    for label in no_dot:gmatch("[^.]+") do
        if #label > 63 or label:find("^%-") or label:find("%-$") or label:find("[^%a%d%-\128-\255]") then return false end
    end
    return true
end

--- Build a plan for a non-file URI scheme.
---@param url string
---@param scheme string
---@return url-open.confirm.Plan
local function plan_url(url, scheme)
    if BLOCKED_SCHEMES[scheme] then
        return blocked_plan(url, "This link can carry code or privileged actions.",
            { target = url, source_kind = "url", unsafe = true })
    end

    local parsed = vim.uri.parse(url)
    if not parsed then return blocked_plan(url, "This link is malformed.", { target = url, source_kind = "url" }) end
    ---@cast parsed {scheme?:string, host?:string, port?:string, user?:string, password?:string, path?:string}

    local host = parsed.host
    local needs_host = scheme == "http" or scheme == "https" or scheme == "ftp" or scheme == "ftps"
    if (needs_host or (host and host ~= "")) and not valid_host(host) then
        return blocked_plan(url, "This link does not have a valid host.", { target = url, source_kind = "url" })
    end

    local host_display
    if host and host ~= "" then
        host_display = host:find(":", 1, true) and ("[" .. host .. "]") or host
        if parsed.port then host_display = host_display .. ":" .. parsed.port end
    end

    local lines = {}
    if host_display then
        lines[#lines + 1] = "Host: " .. printable(host_display)
        if parsed.user or parsed.password then
            lines[#lines + 1] =
            "The address has extra text before the host. Check that it points to the site you expect."
        end
        if host and (host:find("[\128-\255]") or host:lower():find("xn--", 1, true)) then
            lines[#lines + 1] = "The host uses non-ASCII or punycode characters. Make sure it is the site you expect."
        end
    end
    lines[#lines + 1] = "Target: " .. printable(url)

    local is_link = LINK_SCHEMES[scheme]
    return {
        action = "os",
        target = url,
        source_kind = "url",
        prompt = {
            title = is_link and "OPEN LINK" or "OPEN EXTERNAL APP",
            text = (is_link and "Open this link with its default application?" or "This link may open an application on your computer.")
                .. "\n\n" .. table.concat(lines, "\n"),
            host = host_display and printable(host_display) or nil,
            target = printable(url),
        },
        fallback = function()
            return blocked_plan(url, "No application is available for this link.", { target = url, source_kind = "url" })
        end,
    }
end

--- Resolve a local file:// URL to a filesystem path (rejects remote/malformed inputs).
---@param url string
---@return string|nil path
---@return string|nil reason
local function file_url_to_path(url)
    if url:find("%s") or url:find("\\", 1, true) then
        return nil, "This file link contains spaces or invalid characters."
    end
    local uri = vim.uri.parse(url)
    if type(uri) ~= "table" or uri.scheme ~= "file" then
        return nil, "This file link is malformed."
    end
    ---@cast uri {scheme:string, host?:string, path?:string, user?:string, password?:string}
    local host = uri.host or ""
    if host ~= "" and host:lower() ~= "localhost" then
        return nil, "Links to files on other computers are not supported."
    end
    if uri.user or uri.password then
        return nil, "This file link contains unsupported user information."
    end
    local path = uri.path or ""
    if path == "" or path:sub(1, 1) ~= "/" then
        return nil, "This file link does not point to an absolute path."
    end
    -- Reject malformed/unsafe percent-escapes before handing off to uri_to_fname.
    for pos in path:gmatch("()%%") do
        local esc = path:sub(pos + 1, pos + 2)
        if #esc ~= 2 or not esc:find("^%x%x$") then
            return nil, "This file link contains invalid percent-encoding."
        end
        local byte = tonumber(esc, 16)
        if byte == 0 or byte == 0x2F or byte == 0x5C then
            return nil, "This file link contains an unsafe encoded path character."
        end
    end
    local ok, filename = pcall(uri_to_fname, uri)
    if not ok or type(filename) ~= "string" then
        return nil, "This file link is malformed."
    end
    if filename:find("%c") then
        return nil, "This file link points to a path with unsupported characters."
    end
    if is_windows and filename:find("^[\\/][\\/]") then
        return nil, "For safety, network and device paths are not opened."
    end
    return filename
end

local plan_path

--- Build an OS-open plan with a confirmation prompt.
---@param opts {target:string,title:string,question:string,source_kind:"url"|"file"|"directory",fallback?:(fun():url-open.confirm.Plan),identity?:url-open.confirm.FileSnapshot,fingerprint?:string,binary?:boolean,unsafe?:boolean,revalidate?:(fun():url-open.confirm.Plan)}
---@return url-open.confirm.SystemPlan plan
local function os_plan(opts)
    local shown = printable(opts.target)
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
            warning = opts.unsafe,
        },
    }
end

--- Attach file plan metadata.
---@generic T: url-open.confirm.Plan
---@param plan T Plan to mutate.
---@param path string Resolved file path.
---@param identity? url-open.confirm.FileSnapshot File identity snapshot.
---@param fingerprint? string Content fingerprint.
---@return T plan The same plan object.
local function as_file_plan(plan, path, identity, fingerprint)
    plan.target = plan.target or path
    plan.source_kind = "file"
    plan.identity = identity
    plan.fingerprint = fingerprint
    return plan
end

--- Build a plan for opening a directory/bundle in the file manager.
---@param dir string Resolved directory path.
---@param stat uv.fs_stat.result|table Directory stat.
---@return url-open.confirm.SystemPlan plan
local function plan_directory(dir, stat)
    local ext = extension(dir)
    local is_bundle = (ext and BUNDLE_DIRECTORY_EXTENSIONS[ext]) or (is_windows and dir:find("%.[%w%-]+%b{}$") ~= nil)
    local target = is_bundle and fs.dirname(dir) or dir
    return os_plan({
        target = target,
        title = "OPEN FOLDER",
        question = "Open this folder in the default file manager?",
        source_kind = "directory",
        identity = file_snapshot(stat),
        fallback = function()
            return blocked_plan(target, "Could not open this folder in the file manager.", { target = target })
        end,
    })
end

--- Build a Neovim-view plan.
---@param opts {target:string,size?:number,reason?:string,unsafe?:boolean,binary?:boolean}
---@return url-open.confirm.BufferPlan plan
local function view_plan(opts)
    return { action = "view", target = opts.target, size = opts.size, reason = opts.reason, unsafe = opts.unsafe, binary = opts.binary }
end

--- Inspect a regular file and classify it as safe view, binary OS open, or risky view.
---@param path string Resolved file path.
---@param stat uv.fs_stat.result|table Initial stat result.
---@return url-open.confirm.Plan plan
local function plan_file(path, stat)
    local head, opened_stat = read_file(path, TEXT_INSPECTION_BYTES)
    if not head or not opened_stat then
        return as_file_plan(view_plan({
            target = path, size = stat.size, unsafe = true, binary = true,
            reason = "url-open could not safely inspect this file. It may be executable or contain active content.",
        }), path, file_snapshot(stat))
    end

    ---@cast head string
    ---@cast opened_stat uv.fs_stat.result

    local fingerprint = vim.fn.sha256(head)
    local binary = is_binary(head)
    if stat.dev and stat.ino and opened_stat.dev and opened_stat.ino and (stat.dev ~= opened_stat.dev or stat.ino ~= opened_stat.ino) then
        return as_file_plan(view_plan({
            target = path, size = opened_stat.size, unsafe = true, binary = binary,
            reason = "This file changed while it was being checked.",
        }), path, file_snapshot(opened_stat), fingerprint)
    end

    local identity = file_snapshot(opened_stat)
    local reason = unsafe_reason(path, opened_stat, head)
    if reason then
        return as_file_plan(view_plan({ target = path, size = opened_stat.size, reason = reason, unsafe = true, binary = binary }), path, identity, fingerprint)
    end
    if binary then
        return os_plan({
            target = path, title = "OPEN FILE", question = "Open this binary file with its default application?",
            source_kind = "file", identity = identity, fingerprint = fingerprint, binary = true,
            fallback = function()
                local msg = "No application is available to open this binary file."
                local fb = as_file_plan(blocked_plan(msg, msg), path, identity, fingerprint)
                fb.revalidate = function() return plan_path(path) end
                return fb
            end,
        })
    end
    return as_file_plan(view_plan({ target = path, size = opened_stat.size, reason = "Text file detected.", unsafe = false, binary = false }), path, identity, fingerprint)
end

--- Map filesystem access errors to a blocked plan.
---@param target string Target path.
---@param err any Original error/message.
---@return url-open.confirm.BlockedPlan plan
local function access_error_plan(target, err)
    local text = tostring(err or "")
    local missing = (text:find("ENOENT", 1, true) or text:find("ENOTDIR", 1, true)
        or text:find("no such file or directory", 1, true) or text:find("not a directory", 1, true)) ~= nil
    local reason = missing and ("This path does not exist: " .. printable(target))
        or "url-open could not access this path. Check that it exists and that you have permission to read it."
    return blocked_plan(target, reason, { target = target, missing = missing or nil })
end

---@param path string
---@return url-open.confirm.Plan
plan_path = function(path)
    if is_windows and is_windows_special_path(path) then
        return blocked_plan(path, "For safety, network and device paths are not opened.", { target = path })
    end
    local normalized = fs.normalize(path)
    local real, real_err = uv.fs_realpath(normalized)
    if not real then return access_error_plan(normalized, real_err) end
    ---@cast real string
    if real:find("%c") then
        return blocked_plan(visible(real), "This path contains characters that cannot be safely displayed or opened.",
            { target = real })
    end
    if is_windows and is_windows_special_path(real) then
        return blocked_plan(visible(real), "For safety, network and device paths are not opened.", { target = real })
    end
    local stat, stat_err = uv.fs_stat(real)
    if not stat then return access_error_plan(real, stat_err) end
    ---@cast stat uv.fs_stat.result

    local plan
    if stat.type == "directory" then
        plan = plan_directory(real, stat)
    elseif stat.type == "file" then
        plan = plan_file(real, stat)
    else
        return blocked_plan(real .. "\n\nType: " .. tostring(stat.type) .. "\nSize: " .. tostring(stat.size),
            "This is a special filesystem item, not a regular file, so its contents will not be opened.",
            { target = real })
    end
    -- Re-resolve from the original input so revalidation catches target swaps.
    plan.revalidate = function() return plan_path(path) end
    return plan
end

--- Classify input as an OS-open, Neovim-view, or blocked plan (no side effects).
---@param input any
---@param opts? { kind?: "url"|"path" }
---@return url-open.confirm.Plan
function M.plan(input, opts)
    if type(input) ~= "string" then
        return blocked_plan("<" .. type(input) .. " input>", "Please provide a URL or file path.")
    end
    ---@cast input string
    if input == "" then return blocked_plan("", "No URL or file path was provided.") end
    if #input > MAX_INPUT_LENGTH then
        return blocked_plan(input:sub(1, MAX_INPUT_LENGTH) .. "...",
            "This URL or file path is too long to display safely.")
    end
    if input:find("%c") then
        return blocked_plan(input, "This URL or file path contains unsupported control characters.")
    end

    local kind = opts and opts.kind
    if kind == "path" then
        if is_windows and is_windows_special_path(input) then
            return blocked_plan(input, "For safety, network and device paths are not opened.")
        end
        return plan_path(input)
    end

    if is_windows and is_windows_special_path(input) then
        return blocked_plan(input, "For safety, network and device paths are not opened.")
    end

    if input:sub(1, 2) == "//" then
        if not input:find("^//[^/%?#\\%s]") then
            return blocked_plan(input, "This link does not have a valid host.")
        end
        input = "https:" .. input
    end

    local scheme = input:match("^(%a[%w+%.%-]*):")
    if scheme and not is_windows then
        local candidate = scheme:lower()
        local known = candidate == "file" or LINK_SCHEMES[candidate] or BLOCKED_SCHEMES[candidate]
        if kind ~= "url" and not known and uv.fs_stat(input) then return plan_path(input) end
    end
    if is_windows and scheme and #scheme == 1 then scheme = nil end
    if not scheme then
        if kind == "url" then
            return blocked_plan(input, "This URL is missing a scheme.", { target = input, source_kind = "url" })
        end
        return plan_path(input)
    end

    scheme = scheme:lower()
    if scheme == "file" then
        local path, reason = file_url_to_path(input)
        return path and plan_path(path) or blocked_plan(input, reason or "This file link is invalid.")
    end
    if kind == "url" or kind == nil then
        if input:find("%s") or input:find("\\", 1, true) then
            return blocked_plan(input, "This link contains spaces or invalid characters.")
        end
        return plan_url(input, scheme)
    end

    return plan_path(input)
end

--- Build confirmation prompt text for a plan.
---@param plan url-open.confirm.Plan Plan to display.
---@param label string Fallback display label.
---@param changed boolean Whether target changed since last review.
---@param default_yes boolean Whether Enter should default to Yes.
---@return url-open.confirm.Prompt prompt
local function prompt_for_plan(plan, label, changed, default_yes)
    local prefix = changed and "This target changed since you last reviewed it. Please check the updated details.\n\n" or
        ""
    if plan.action == "os" and plan.prompt then
        local p = plan.prompt
        return { title = p.title, host = p.host, target = p.target, warning = p.warning, text = prefix .. p.text, default_yes = default_yes }
    end

    local target = printable(plan.target or label)
    if plan.action == "view" then
        return {
            title = plan.unsafe and "SECURITY WARNING" or "OPEN IN NEOVIM",
            warning = plan.unsafe,
            allow_os_open = plan.source_kind == "file",
            text = prefix .. printable(plan.reason or "url-open could not verify this file.")
                .. "\n\nTarget: " .. target .. "\n\nOpen this file in Neovim?",
            target = target,
            default_yes = default_yes,
        }
    end

    return {
        title = plan.unsafe and "BLOCKED TARGET" or "SHOW AS TEXT",
        warning = plan.unsafe == true,
        text = prefix .. printable(plan.reason or plan.text or "url-open could not verify this target.")
            .. "\n\nTarget: " .. target .. "\n\nShow this information with url-open?",
        target = target,
        default_yes = default_yes,
    }
end

-- Recompute a plan; fail closed if revalidation throws/returns invalid data.
---@param plan url-open.confirm.Plan Previously approved plan.
---@return url-open.confirm.Plan fresh Fresh plan (or blocked on error).
local function revalidate_plan(plan)
    if not plan.revalidate then return plan end
    local ok, fresh = pcall(plan.revalidate)
    if ok and type(fresh) == "table" then return fresh end
    return blocked_plan(plan.target or "", "url-open could not verify this target again.")
end

-- Detect meaningful plan changes that require fresh confirmation.
---@param before url-open.confirm.Plan Approved plan.
---@param after url-open.confirm.Plan Revalidated plan.
---@return boolean changed
local function plan_changed(before, after)
    if before.action ~= after.action or before.source_kind ~= after.source_kind or before.target ~= after.target then return true end
    if before.fingerprint ~= after.fingerprint or before.unsafe ~= after.unsafe or before.binary ~= after.binary then return true end
    local a, b = before.identity, after.identity
    if (a == nil) ~= (b == nil) then return true end
    return a ~= nil and b ~= nil and file_snapshot_changed(a, b)
end

--- Convert a risky/blocked plan into a Neovim warning view plan.
---@param plan url-open.confirm.Plan Source plan.
---@param target string Target path to view.
---@param preserve_meta? boolean Preserve identity/fingerprint/binary/revalidate from source.
---@return url-open.confirm.BufferPlan plan
local function warning_view_plan(plan, target, preserve_meta)
    local view = as_file_plan(view_plan({
        target = target,
        reason = plan.reason or plan.text or "This target may be unsafe.",
        unsafe = true,
        binary = preserve_meta and plan.binary or false,
    }), target, preserve_meta and plan.identity or nil, preserve_meta and plan.fingerprint or nil)
    if preserve_meta then view.revalidate = plan.revalidate end
    return view
end

--- Convert a blocked plan into an interactive warning plan.
---@param plan url-open.confirm.Plan Blocked/risky plan.
---@param input any Original user input.
---@param label string Display fallback.
---@return url-open.confirm.Plan plan Warning plan (OS prompt for URLs, view for paths).
local function warning_plan(plan, input, label)
    local target = plan.target or (type(input) == "string" and input or label)
    local is_url = plan.source_kind == "url" or (type(target) == "string" and target:find("^%a[%w+%.%-]*:") ~= nil)
    if is_url then
        return os_plan({
            target = target,
            title = "WARNING",
            question = printable(plan.reason or plan.text or "This target may be unsafe.") ..
                "\n\nOpen this target anyway?",
            source_kind = "url",
            unsafe = true,
        })
    end
    return warning_view_plan(plan, target)
end

--- Pick the plan to execute when confirmation is bypassed.
--- Returns the plan to open, or `nil` plus a reason when there is no safe way
--- to open the target.
---@param plan url-open.confirm.Plan
---@return url-open.confirm.Plan|nil
---@return string|nil
local function auto_plan(plan)
    if plan.action == "blocked" then
        return nil, printable(plan.reason or plan.text or "This target cannot be opened safely.")
    end
    -- Safe targets use their planned handler; risky files stay in Neovim.
    if plan.unsafe ~= true or plan.action == "view" then return plan end
    if plan.action == "os" and plan.source_kind == "file" then return warning_view_plan(plan, plan.target, true) end
    return nil, printable(plan.reason or "This target cannot be opened safely.")
end

--- Build an explicit "open anyway in default app" plan for a risky file.
---@param plan url-open.confirm.Plan Risky file plan.
---@return url-open.confirm.SystemPlan plan
local function unsafe_system_plan(plan)
    local target = plan.target or ""
    ---@cast target string
    return os_plan({
        target = target,
        title = "OPEN WITH DEFAULT APPLICATION",
        question = printable(plan.reason or "This file may contain active content.") ..
            "\n\nOpen this file with the default application? (unsafe)",
        source_kind = "file",
        identity = plan.identity,
        fingerprint = plan.fingerprint,
        binary = plan.binary,
        unsafe = true,
        fallback = function() return plan end,
        revalidate = function()
            local fresh = plan_path(target)
            if fresh.action == "view" and fresh.source_kind == "file" and fresh.target == target
                and fresh.fingerprint == plan.fingerprint and fresh.identity and plan.identity
                and not file_snapshot_changed(plan.identity, fresh.identity) then
                return unsafe_system_plan(fresh)
            end
            return fresh
        end,
    })
end

--- Execute an already-approved plan.
---@param plan url-open.confirm.Plan
---@param opts? url-open.opener.SystemOpts
---@param on_done fun(ok: boolean, err: string|nil, result_plan: url-open.confirm.Plan|nil)
local function execute(plan, opts, on_done)
    local target = plan.target
    if not target then
        on_done(false, "Missing target.", nil)
        return
    end
    ---@cast target string

    if plan.action == "os" then
        require("url-open.opener.system").open(target, {
            cmd = opts and opts.cmd,
            raw_cmd = opts and opts.raw_cmd,
            kind = plan.source_kind == "url" and "url" or "path",
        }, function(ok, result)
            if ok then on_done(true, nil, plan) else on_done(false, result, plan.fallback and plan.fallback() or nil) end
        end)
        return
    end

    if plan.action == "view" then
        -- Re-read and verify before opening to reduce TOCTOU risk.
        local data, stat = read_file(target, TEXT_INSPECTION_BYTES)
        local binary = plan.binary == true
        if data and stat then
            ---@cast data string
            ---@cast stat uv.fs_stat.result
            if (plan.identity and file_snapshot_changed(plan.identity, file_snapshot(stat)))
                or (plan.fingerprint and vim.fn.sha256(data) ~= plan.fingerprint) then
                on_done(false, "This file changed after you confirmed. For safety, it was not opened.", nil)
                return
            end
            binary = binary or is_binary(data)
        else
            local current = uv.fs_stat(target)
            if not current or current.type ~= "file" then
                on_done(false, "This item is no longer a regular file, so it was not opened.", nil)
                return
            end
            if plan.identity and file_snapshot_changed(plan.identity, file_snapshot(current)) then
                on_done(false,
                    "This file changed after you confirmed and could not be verified again. It was not opened.", nil)
                return
            end
            binary = true -- unreadable => treat as binary/readonly
        end

        require("url-open.opener.system").open(target, {
            kind = "path",
            buffer = { split = config.confirm.split or "right", readonly = binary, binary = binary },
        }, function(ok, msg)
            on_done(ok, ok and nil or msg, ok and plan or nil)
        end)
        return
    end

    on_done(false, plan.reason or plan.text or "This target cannot be opened.", nil)
end

--- Validate + confirm + revalidate + execute a target.
---@overload fun(input: any, on_done: url-open.confirm.DoneCallback): nil
---@param input any Raw target input.
---@param opts? url-open.opener.SystemOpts Open options.
---@param on_done? url-open.confirm.DoneCallback Completion callback.
---@return nil
function M.open(input, opts, on_done)
    if type(opts) == "function" then on_done, opts = opts, nil end
    ---@cast opts url-open.opener.SystemOpts|nil
    ---@cast on_done url-open.confirm.DoneCallback|nil

    local done = false
    local function finish(status, message)
        if done then return end
        done = true
        if on_done then on_done(status, message) end
    end

    local function ask(prompt, on_choice)
        local ui = require("url-open.opener.confirm.ui")
        local ok, err = ui.open(prompt, function(choice)
            local ok2, err2 = pcall(on_choice, choice)
            if not ok2 then finish("error", "url-open could not complete this request: " .. printable(err2)) end
        end)
        if not ok then
            finish("error", "url-open could not show the confirmation window: " .. printable(err))
        end
    end

    local ok, plan = pcall(M.plan, input, opts)
    if not ok then
        finish("error", "url-open could not safely check this target: " .. printable(plan))
        return
    end
    ---@cast plan url-open.confirm.Plan

    local confirm = config.confirm or {}
    local mode = confirm.mode
    local safe_only = mode == "safe_only"
    local trust_safe = mode == "trust_safe"
    local default_yes = confirm.default_yes == true
    -- default "ask" (or any unknown value) falls back to interactive confirmation
    local label = printable(plan.target or (type(input) == "string" and input or ("<" .. type(input) .. " input>")))
    if plan.action == "blocked" and plan.missing then
        finish("error", plan.reason or ("This path does not exist: " .. label))
        return
    end
    if plan.action == "blocked" and not safe_only then
        -- Never hard-block in interactive mode: warn and let the user decide.
        plan = warning_plan(plan, input, label)
    end

    local function unblock_as_view(p, fallback_target)
        if p.action ~= "blocked" or p.missing then return p end
        return warning_view_plan(p, p.target or fallback_target)
    end

    local run_approved
    local function confirm_plan(next_plan, retries, changed)
        if next_plan.action == "blocked" and next_plan.missing then
            finish("error", next_plan.reason or ("This path does not exist: " .. label))
            return
        end
        local bypass = safe_only or (trust_safe and next_plan.action ~= "blocked" and next_plan.unsafe ~= true)
        if bypass then
            local safe_plan, reason = auto_plan(next_plan)
            if not safe_plan then
                finish("error", reason)
                return
            end
            run_approved(safe_plan, retries)
            return
        end
        ask(prompt_for_plan(next_plan, label, changed, default_yes), function(choice)
            if choice == "os" then
                run_approved(unsafe_system_plan(next_plan), retries)
            elseif choice == true then
                run_approved(next_plan, retries)
            else
                finish("cancelled", "Opening cancelled: " .. label)
            end
        end)
    end

    run_approved = function(approved, retries)
        local current = unblock_as_view(revalidate_plan(approved), approved.target or label)
        if current.action == "blocked" and current.missing then
            finish("error", current.reason or ("This path does not exist: " .. label))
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

        local open_opts = { cmd = opts and opts.cmd or config.cmd, raw_cmd = opts and opts.raw_cmd }
        execute(current, open_opts, function(opened, open_err, result_plan)
            if not opened and current.action == "view" and current.revalidate then
                local fresh = unblock_as_view(revalidate_plan(current), current.target or label)
                if fresh.action == "blocked" and fresh.missing then
                    finish("error", fresh.reason or ("This path does not exist: " .. label))
                    return
                end
                if plan_changed(current, fresh) then
                    if retries >= MAX_REVALIDATION_RETRIES then
                        finish("error",
                            "This target kept changing while it was being opened, so no further action was taken: " ..
                            label)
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
                confirm_plan(result_plan, retries, false)
                return
            end

            if not opened then
                finish("error", "Could not open " .. label .. (open_err and (": " .. printable(open_err)) or "."))
                return
            end

            local actual = result_plan or current
            finish("ok",
                (actual.action == "os" and "Opened with the default application: " or "Opened in Neovim: ") .. label)
        end)
    end

    confirm_plan(plan, 0, false)
end

return M
