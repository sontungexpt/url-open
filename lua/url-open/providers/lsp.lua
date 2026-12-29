local api = vim.api
local tbl_move = table.move

---@type url-open.Provider
local M = {}

local AUGROUP = "url-open.providers.lsp"

---@type integer|nil
local augroup = nil

---@class url-open.providers.lsp.Cache
---@field links url-open.RowResolvedLink[]
---@field tick integer
---@field pending boolean
---@field queued boolean

---@type table<integer, url-open.providers.lsp.Cache>
local cache = {}

local lsp_pos = vim.pos and vim.pos.lsp
local get_line_byte_from_position = vim.lsp.util._get_line_byte_from_position

---Convert an LSP position character offset to a buffer byte column.
---@param bufnr integer
---@param pos lsp.Position
---@param encoding string
---@return integer
local function col(bufnr, pos, encoding)
    local char = pos.character or 0
    if char == 0 then return 0 end
    encoding = encoding or "utf-16"

    if lsp_pos then
        return lsp_pos(bufnr, pos, encoding).col
    end

    local line = api.nvim_buf_get_lines(bufnr, pos.line, pos.line + 1, false)[1] or ""
    if encoding == "utf-8" or encoding == "utf8" then return char end
    if get_line_byte_from_position then
        return get_line_byte_from_position(line, char, encoding)
    end
    return vim.str_byteindex(line, encoding, char, false)
end

---Convert LSP documentLink result to links.
---@param bufnr integer
---@param result lsp.DocumentLink[]|nil
---@param encoding string
---@return url-open.RowResolvedLink[]
local function make_links(bufnr, result, encoding)
    if type(result) ~= "table" then return {} end

    local links = {}
    local n = 0

    for _, item in ipairs(result) do
        local target = item.target
        local range = item.range
        if type(target) == "string" and target ~= "" and range and range.start and range["end"] then
            local row = range.start.line
            if row == range["end"].line then
                n = n + 1
                links[n] = {
                    row = row,
                    col_start = col(bufnr, range.start, encoding),
                    col_end = col(bufnr, range["end"], encoding),
                    target = target,
                    kind = "url",
                }
            end
        end
    end

    return links
end

---Request document links from attached LSP clients and update cache.
---@param bufnr integer
local function request(bufnr)
    if not api.nvim_buf_is_valid(bufnr) then return end

    local c = cache[bufnr]
    if c and c.pending then
        c.queued = true
        return
    end

    local clients = vim.lsp.get_clients({ bufnr = bufnr, method = "textDocument/documentLink" })
    if #clients == 0 then
        if cache[bufnr] then
            cache[bufnr] = nil
            require("url-open").invalidate(bufnr)
        end
        return
    end

    c = c or { links = {}, tick = -1, pending = false, queued = false }
    c.pending = true
    c.queued = false
    cache[bufnr] = c

    local params = { textDocument = vim.lsp.util.make_text_document_params(bufnr) }
    local remaining = #clients
    local merged = {}

    for _, client in ipairs(clients) do
        client:request("textDocument/documentLink", params, function(_, result)
            vim.schedule(function()
                if not api.nvim_buf_is_valid(bufnr) then
                    cache[bufnr] = nil
                    return
                end

                local links = make_links(bufnr, result, client.offset_encoding or "utf-16")
                local len = #links
                if len > 0 then
                    if tbl_move then
                        tbl_move(links, 1, len, #merged + 1, merged)
                    else
                        local base = #merged
                        for i = 1, len do
                            merged[base + i] = links[i]
                        end
                    end
                end

                remaining = remaining - 1
                if remaining == 0 then
                    local entry = cache[bufnr]
                    if not entry then return end

                    entry.links = merged
                    entry.tick = api.nvim_buf_get_changedtick(bufnr)
                    entry.pending = false
                    require("url-open").invalidate(bufnr)

                    if entry.queued then
                        entry.queued = false
                        request(bufnr)
                    end
                end
            end)
        end, bufnr)
    end
end

function M.attach(_)
    if augroup then return end

    augroup = api.nvim_create_augroup(AUGROUP, { clear = true })

    api.nvim_create_autocmd({ "LspAttach", "BufWipeout" }, {
        group = augroup,
        callback = function(args)
            if args.event == "BufWipeout" then
                cache[args.buf] = nil
            else
                request(args.buf)
            end
        end,
    })

    for _, bufnr in ipairs(api.nvim_list_bufs()) do
        if api.nvim_buf_is_loaded(bufnr)
            and #vim.lsp.get_clients({ bufnr = bufnr, method = "textDocument/documentLink" }) > 0
        then
            request(bufnr)
        end
    end
end

function M.detach(_)
    if augroup then
        pcall(api.nvim_del_augroup_by_id, augroup)
        augroup = nil
    end
    cache = {}
end

function M.provide(_, bufnr, first_row, last_row)
    local tick = api.nvim_buf_get_changedtick(bufnr)
    local c = cache[bufnr]

    if not c or c.tick ~= tick then
        request(bufnr)
        return nil
    end

    request(bufnr)

    local links = c.links
    local out, n = nil, 0
    for i = 1, #links do
        local link = links[i]
        if link.row >= first_row and link.row < last_row then
            n = n + 1
            out = out or {}
            out[n] = link
        end
    end

    return out
end

return M
