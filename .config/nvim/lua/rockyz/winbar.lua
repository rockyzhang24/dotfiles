-- The winbar's structure:
--
-- Winbar
-- ├── Header  <-- get_header()
-- └── Body
--     ├── Special filetype
--     │   ├── SpecialComponent  <-- get_special_component()
--     │   └── ExtraItems (for outline, callhierarchy, etc)
--     │
--     └── Normal filetype
--         ├── Path         <-- get_path()
--         ├── FileIcon     <-- get_icon()
--         ├── Name         <-- get_name()
--         └── Breadcrumbs  <-- vim.w.breadcrumbs

local M = {}

local icons = require('rockyz.icons')
local delimiter = icons.caret.right
local special_filetypes = require('rockyz.special_filetypes')

local has_devicons, devicons = pcall(require, 'nvim-web-devicons')

-- Cache the highlight groups of filetype icons
local icon_highlight_cache = {}

---Escape literal text embedded in the winbar format string
---@param text string
local function escape_winbar_text(text)
    return text:gsub('%%', '%%%%')
end

---Render the winbar header for the current window.
---@return string
local function get_header()
    local header_items = {}
    local window_number = string.format('[%s]', vim.api.nvim_win_get_number(0))
    table.insert(header_items, window_number)

    -- Show the maximization indicator
    if vim.w.maximized then
        table.insert(header_items, icons.misc.maximized .. ' ')
    end

    return string.format('%%#WinbarHeader#%s%%*', table.concat(header_items, ' '))
end

-- Check if the current window is special
local function is_special_window(filetype, winid)
    return special_filetypes[filetype] ~= nil or vim.fn.win_gettype(winid) == 'command'
end

---Render the special component
---@param icon string
---@param icon_hl string
---@param title string
---@param suffix_items string[]
---@return string
local function render_special_component(icon, icon_hl, title, suffix_items)
    local component = string.format(
        '%%#%s#%s %%#WinbarPath#%s%%*',
        icon_hl,
        icon,
        escape_winbar_text(title)
    )

    local suffix = table.concat(suffix_items, ' ' .. delimiter .. ' ')
    if suffix ~= '' then
        component = component .. ' ' .. delimiter .. ' ' .. suffix
    end

    return component
end

---Build the main component for a special buffer
---@param filetype string
---@param winid integer
---@return string
local function get_special_component(filetype, winid)
    local win_type = vim.fn.win_gettype(winid)

    if win_type == 'command' then
        filetype = 'cmdwin'
    end

    ---@type rockyz.SpecialFiletype
    local special = special_filetypes[filetype]
    local icon = special.icon
    local icon_hl = special.icon_hl or 'WinbarPath'

    local title
    local suffix_items = {}

    if filetype == 'floggraph' or filetype == 'fugitive' or filetype == 'oil' or filetype == 'term' then
        title = vim.fn.expand('%')
    elseif filetype == 'qf' then
        local is_loclist = win_type == 'loclist'
        title = is_loclist and 'Location List' or 'Quickfix List'
        local what = { title = 0, size = 0, idx = 0 }
        local list = is_loclist and vim.fn.getloclist(0, what) or vim.fn.getqflist(what)
        if list.title ~= '' then
            table.insert(
                suffix_items,
                string.format('%%#WinbarQuickfixTitle#%s%%*', escape_winbar_text(list.title))
            )
        end
        table.insert(suffix_items, string.format('[%s/%s]', list.idx, list.size))
    elseif win_type == 'command' then
        title = 'Command-line'
    else
        title = special.title
    end

    return render_special_component(icon, icon_hl, title, suffix_items)
end

-- Get the file path for the window with normal filetype
local function get_path()
    local full_path = vim.fn.expand('%')
    if full_path == '' then
        return ''
    end
    local icon = icons.misc.folder
    if vim.startswith(full_path, 'fugitive://') or vim.startswith(full_path, 'gitsigns://') then
        icon = icons.misc.source_control
    end
    local path = vim.fn.fnamemodify(full_path, ':~:h')
    return string.format('%%#WinbarPath#%s %s%%*', icon, escape_winbar_text(path))
end

---Get the icon of the current buffer's filetype
---@return string
local function get_icon()
    local filetype = vim.bo.filetype

    if has_devicons then
        local icon, icon_color = devicons.get_icon_color_by_filetype(filetype, { default = true })
        local icon_hl = 'WinbarFileIconFor' .. filetype

        if not icon_highlight_cache[icon_hl] and icon_color then
            local bg_color = vim.api.nvim_get_hl(0, { name = 'Winbar' }).bg
            vim.api.nvim_set_hl(0, icon_hl, { fg = icon_color, bg = bg_color })
            icon_highlight_cache[icon_hl] = true
        end

        return icon_color and string.format('%%#%s#%s%%*', icon_hl, icon) or icon
    end

    return icons.misc.file
end

-- Get the filename
local function get_name()
    local filename = vim.fn.expand('%:t')
    if filename == '' then
        filename = '[No Name]'
    end
    return escape_winbar_text(filename)
end

---Render the winbar content for a special buffer
---@param filetype string
---@param winid integer
---@return string
local function render_special(filetype, winid)
    local components = {
        get_special_component(filetype, winid)
    }

    local extra_items = {}

    if filetype == 'outline' then
        -- Show "follow cursor", "provider", "filter on/off" indicators in outline window
        local provider = string.format('[%s]', vim.t.outline_provider)
        table.insert(extra_items, provider)

        local filter_kinds_hl = vim.t.filter_on and 'WinbarComponentOn' or 'WinbarComponentInactive'
        local filter_kinds = string.format('[%%#%s#%s%%*]', filter_kinds_hl, icons.misc.filter)
        table.insert(extra_items, filter_kinds)

        local follow_cursor_hl = vim.t.is_outline_follow_cursor_enabled and 'WinbarComponentOn' or 'WinbarComponentInactive'
        local follow_cursor = string.format('[%%#%s#%s%%*]', follow_cursor_hl, icons.misc.pointer)
        table.insert(extra_items, follow_cursor)
    elseif filetype == 'callhierarchy' then
        -- Show "incoming/outgoing calls" indicator in call hierarchy window
        local call_mode = string.format(
            '[%%#WinbarComponentOn#%s %%*]',
            vim.t.call_hierarchy_mode == 'incoming' and icons.misc.call_incoming
            or icons.misc.call_outgoing
        )
        table.insert(extra_items, call_mode)
    end

    if next(extra_items) then
        table.insert(components, table.concat(extra_items, ' '))
    end

    return table.concat(components, ' ')
end

---Render the winbar content for a normal file buffer
---@return string
local function render_normal()
    local components = {}

    -- Path
    local path = get_path()
    if path ~= '' then
        table.insert(components, path)
        table.insert(components, delimiter)
    end

    -- File icon
    local icon = get_icon()
    table.insert(components, icon)

    -- Name
    local name = get_name()
    table.insert(components, string.format('%%#WinbarFilename#%s%%*', name))

    -- Breadcrumbs
    local breadcrumb_text = vim.w.breadcrumbs or ''
    if breadcrumb_text ~= '' then
        table.insert(components, delimiter)
        table.insert(components, breadcrumb_text)
    end

    return table.concat(components, ' ')
end

---Render the winbar for the current window.
---@return string
function M.render()
    local filetype = vim.bo.filetype
    local current_winid = vim.api.nvim_get_current_win()

    local header = get_header()

    -- 1. Special buffer: header + special component + extra_items
    if is_special_window(filetype, current_winid) then
        return header .. ' ' .. render_special(filetype, current_winid)
    end

    -- 2. Normal buffer: header + path + file_icon + name + breadcrumbs
    return header .. ' ' .. render_normal()
end

--------------------------------------------------------------------------------
-- Breadcrumbs
--------------------------------------------------------------------------------

-- Reference: https://github.com/juniorsundar/nvim/blob/main/lua/custom/micro.nvim/lua/micro/breadcrumbs.lua

---Return whether the cursor position is inside an LSP range.
---Convert LSP character offsets to byte columns before comparison.
---
---TODO: later it can be implemented using vim.pos and vim.range, but they have bugs right now
---(e.g., when pasting a large block of code at the end of the file, vim.pos.lsp will throw an
---"index out of range" error)
---@param range lsp.Range line and character inside are 0-indexed
---@param cursor_position [integer, integer] Cursor position from nvim_win_get_cursor(); row is
---1-indexed, column is 0-indexed
---@param cursor_line string
---@param offset_encoding string
---@return boolean
local function range_contains_cursor(range, cursor_position, cursor_line, offset_encoding)
    local cursor_row = cursor_position[1] - 1 -- convert to 0-indexed
    local cursor_column = cursor_position[2] -- 0-indexed

    if cursor_row < range.start.line or cursor_row > range['end'].line then
        return false
    end

    if
        cursor_row == range.start.line
        and cursor_column < vim.str_byteindex(cursor_line, offset_encoding, range.start.character, false)
    then
        return false
    end

    if
        cursor_row == range['end'].line
        and cursor_column >= vim.str_byteindex(cursor_line, offset_encoding, range['end'].character, false)
    then
        return false
    end

    return true
end

---Build the symbol path containing the current cursor position
---@param cursor_line string
---@param document_symbols lsp.DocumentSymbol[]|lsp.SymbolInformation[]|nil
---@param offset_encoding string
---@param cursor_position [integer, integer] Result of vim.api.nvim_win_get_cursor(0)
---@param symbol_path_components string[]
local function build_symbol_path(
    cursor_line,
    document_symbols,
    offset_encoding,
    cursor_position,
    symbol_path_components
)
    if document_symbols == nil then
        return
    end
    for _, document_symbol in ipairs(document_symbols) do
        -- Some LSPs, such as bash, still return the deprecated SymbolInformation[] from the
        -- document-symbol request. Its range is stored in document_symbol.location.range rather than
        -- document_symbol.range.
        local symbol_range = document_symbol.range or (document_symbol.location and document_symbol.location.range)

        if
            symbol_range
            and range_contains_cursor(symbol_range, cursor_position, cursor_line, offset_encoding)
        then
            local symbol_kind = vim.lsp.protocol.SymbolKind[document_symbol.kind] or 'Unknown'
            local symbol_icon = icons.symbol_kinds[symbol_kind]
            local highlighted_icon =
                string.format('%%#SymbolKind%s#%s%%*', symbol_kind, symbol_icon)
            table.insert(
                symbol_path_components,
                highlighted_icon .. ' ' .. escape_winbar_text(document_symbol.name)
            )
            build_symbol_path(
                cursor_line,
                document_symbol.children,
                offset_encoding,
                cursor_position,
                symbol_path_components
            )
            return
        end
    end
end

---Set breadcrumb text for a window
---@param winid integer
---@param breadcrumb_text string
local function set_breadcrumbs(winid, breadcrumb_text)
    vim.w[winid].breadcrumbs = breadcrumb_text
    -- vim.api.nvim__redraw({ win = winid, winbar = true })
end

---Update breadcrumbs using document symbols and the window's current cursor position
---@param winid integer
---@param bufnr integer
---@param results table<integer, lsp.DocumentSymbol[]|lsp.SymbolInformation[]>
local function update_breadcrumbs(winid, bufnr, results)
    local cursor_position = vim.api.nvim_win_get_cursor(winid)
    local cursor_row = cursor_position[1] - 1
    local cursor_line = vim.api.nvim_buf_get_lines(
        bufnr, cursor_row, cursor_row + 1, false
    )[1] or ''

    for client_id, symbols in pairs(results) do
        local client = vim.lsp.get_client_by_id(client_id)

        if client and client.offset_encoding then
            local symbol_path_components = {}

            build_symbol_path(
                cursor_line,
                symbols,
                client.offset_encoding,
                cursor_position,
                symbol_path_components
            )

            if next(symbol_path_components) then
                set_breadcrumbs(
                    winid,
                    table.concat(symbol_path_components, ' ' .. delimiter .. ' ')
                )
                return
            end
        end
    end

    set_breadcrumbs(winid, '')
end

---@class rockyz.WinbarSymbolCache
---@field changedtick integer
---@field client_ids table<integer, boolean>
---@field results? table<integer, lsp.DocumentSymbol[]|lsp.SymbolInformation[]>

---Document symbols are independent of the cursor position and can be reused across windows.
---
---Each buffer's cache entry has three possible states:
---  * No entry: a new LSP request is needed.
---  * Entry with nil results: a request is inflight. Skip duplicate requests.
---  * Entry with non-nil results: the request has completed. Reuse the results, even if no symbols
---    were returned.
---
---Cache entries are replaced when the buffer's changedtick or LSP client set changes.
---Table identity is used to prevent stale responses from updating a newer cache entry.
---Failed requests are not cached so that subsequent refreshes can retry them.
---@type table<integer, rockyz.WinbarSymbolCache>
local symbols_by_bufnr = {}

---Refresh breadcrumbs for the current window
local function refresh_breadcrumbs()
    local bufnr = vim.api.nvim_get_current_buf()
    local winid = vim.api.nvim_get_current_win()
    local method = 'textDocument/documentSymbol'
    local clients = vim.lsp.get_clients({
        method = method,
        bufnr = bufnr,
    })

    if #clients == 0 then
        symbols_by_bufnr[bufnr] = nil
        set_breadcrumbs(winid, '')
        return
    end

    local changedtick = vim.api.nvim_buf_get_changedtick(bufnr)

    local client_ids = {}
    for _, client in ipairs(clients) do
        client_ids[client.id] = true
    end

    local cached = symbols_by_bufnr[bufnr]

    if
        cached
        and cached.changedtick == changedtick
        and vim.deep_equal(cached.client_ids, client_ids)
    then
        -- A nil result means the request is still inflight.
        -- Reuse it instead of issuing another request.
        if cached.results then
            update_breadcrumbs(winid, bufnr, cached.results)
        end
        return
    end

    ---Publish the cache entry before sending requests so subsequent refreshes can detect the
    ---inflight request and avoid sending duplicates
    ---@type rockyz.WinbarSymbolCache
    local request = {
        changedtick = changedtick,
        client_ids = client_ids,
    }
    symbols_by_bufnr[bufnr] = request

    local results = {}
    local remaining = #clients
    local request_failed = false

    local function finish()
        remaining = remaining - 1

        -- Use table identity to reject stale responses if the cache entry has been replaced or invalidated
        if remaining ~= 0 or symbols_by_bufnr[bufnr] ~= request then
            return
        end

        if
            not vim.api.nvim_buf_is_valid(bufnr)
            or vim.api.nvim_buf_get_changedtick(bufnr) ~= changedtick
        then
            symbols_by_bufnr[bufnr] = nil
            return
        end

        -- Transition the inflight entry to a completed result cache on success.
        -- Invalidate it on failure so subsequent refreshes can retry.
        if request_failed then
            symbols_by_bufnr[bufnr] = nil
        else
            request.results = results
        end

        -- Document symbols are shared per buffer, but breadcrumbs are computed per window using its
        -- own current cursor position.
        for _, window in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_get_buf(window) == bufnr then
                update_breadcrumbs(window, bufnr, results)
            end
        end
    end

    local params = {
        textDocument = vim.lsp.util.make_text_document_params(bufnr)
    }

    for _, client in ipairs(clients) do
        local ok = client:request(method, params, function(err, result)
            if err then
                request_failed = true
            else
                results[client.id] = result or {}
            end
            finish()
        end, bufnr)

        -- A failed send produces no response callback, so finish it explicitly.
        if not ok then
            request_failed = true
            finish()
        end
    end
end

local breadcrumbs_augroup = vim.api.nvim_create_augroup('rockyz.winbar.breadcrumbs', { clear = true })
local winbar_augroup = vim.api.nvim_create_augroup('rockyz.winbar', { clear = true })

-- Invalidate document symbols when their source or provider changes.
vim.api.nvim_create_autocmd({
    'LspAttach',
    'LspDetach',
    'BufFilePost',
    'BufUnload',
    'BufWipeout',
}, {
    group = breadcrumbs_augroup,
    callback = function(event)
        symbols_by_bufnr[event.buf] = nil
    end,
})

vim.api.nvim_create_autocmd('ColorScheme', {
    group = winbar_augroup,
    callback = function()
        icon_highlight_cache = {}
    end,
})

-- Refresh the breadcrumbs of the current window
vim.api.nvim_create_autocmd({ 'CursorHold', 'CursorHoldI', 'BufWinEnter' }, {
    group = breadcrumbs_augroup,
    callback = refresh_breadcrumbs,
})

-- vim.o.winbar = "%{%v:lua.require('rockyz.winbar').render()%}"

-- WinEnter covers splits from floating windows because BufWinEnter is not triggered for an already
-- visible buffer
vim.api.nvim_create_autocmd({ 'BufWinEnter', 'WinEnter' }, {
    group = winbar_augroup,
    callback = function()
        local window_config = vim.api.nvim_win_get_config(0)
        if window_config.relative == '' then
            vim.wo.winbar = "%{%v:lua.require('rockyz.winbar').render()%}"
        end
    end,
})

return M
