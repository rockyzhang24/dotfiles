-- Display scrollbar in each window.
-- The scrollbar gutter is implemented using a floating window, and the thumb is drawn with extmarks.

-- NOTE:
-- To make scrollbar rendering as accurate as possible, we should use screen lines, not buffer
-- lines, because scrolling is done in units of screen lines, not buffer lines. When wrap is
-- enabled, a single buffer line may correspond to multiple screen lines; similarly, folds affect
-- screen lines rather than buffer lines; virtual text may also insert additional screen lines.
--
-- However, the API for obtaining screen-line counts, vim.api.nvim_win_text_height, has poor
-- performance because each call requires iterating over every line in the range. Therefore, to
-- maximize performance, we compromise by using buffer lines instead.

-- How do we calculate the scrollbar's size and position?
--
-- First, let's calculate two necessary metrics: viewport_height and buf_content_height.
-- (1) viewport_height = win_height - winbar_height. Viewport height is the number of lines that
-- display the actual content in the current window.
-- (2) buf_line_count is the total number of lines in the entire buffer.
--
-- We use the following proportional relationship to calculate the thumb size:
-- thumb_size / viewport_height = viewport_height / buf_line_count
-- ==> thumb_size = (viewport_height / buf_line_count) * viewport_height
--
-- Next, let's calculate the scrollbar's position (i.e., the line number in the viewport where the
-- top of the scrollbar is located). We need three more metrics: max_thumb_move, max_scroll, and
-- top_buffer_line.
-- (1) max_thumb_move = viewport_height - thumb_size. It is the maximum number of lines the thumb
-- can move.
-- (2) max_scroll = buf_line_count - viewport_height. It is the maximum number of lines the whole
-- buffer can scroll.
-- (3) top_buffer_line is the first buffer line in the current viewport.
--
-- We have the following proportional relationship:
-- position / max_thumb_move = top_buffer_line / max_scroll. Therefore,
-- position = (max_thumb_move / max_scroll) * top_buffer_line
--
-- We need to simplify it. Let's set V = viewport_height, B = buf_line_count, S = thumb_size. So
-- thumb_size = V^2 / B, max_thumb_move = V - V^2 / B, max_scroll = B - V. So
-- position = (V - V^2 / B) / (B - V) * top_buffer_line
--          = V / B * top_buffer_line
-- That is,
-- position = (viewport_height / buf_line_count) * top_buffer_line
--
-- How do we calculate the position of a diagnostic?
--
-- First, we should get the screen line of a given diagnostic. Then, just like calculating the
-- scrollbar's position, we use the following proportional relationship:
-- position / max_thumb_move = diagnostic_lnum / max_scroll. Therefore,
-- position = (max_thumb_move / max_scroll) * diagnostic_lnum
--
-- Similarly, the simplified result is
-- position = (viewport_height / buf_line_count) * diagnostic_lnum
--
-- How do we calculate the position of a Git diff or search result?
--
-- Similarly, position = (viewport_height / buf_line_count) * lnum

local icons = require('rockyz.icons')
local gitsigns = require('gitsigns')

local M = {}

local config = {
    min_size = 3,
    right_offset = 0,
    winblend = 20,
    thumb_hl = 'ScrollbarSlider',
    exclude_filetypes = { -- e.g., outline = true
        term = true,
        TerminalPanel = true, -- the side panel of my own terminal module (./terminal.lua)
    },
    diagnostic = {
        symbol = icons.block.right_middle_half,
        hl = {
            'ScrollbarDiagnosticError',
            'ScrollbarDiagnosticWarn',
            'ScrollbarDiagnosticInfo',
            'ScrollbarDiagnosticHint',
        },
    },
    gitdiff = {
        symbol = icons.block.left_one_quarter,
        hl = {
            add = 'ScrollbarDiffAdded',
            change = 'ScrollbarDiffChanged',
            delete = 'ScrollbarDiffDeleted',
        },
    },
    search = {
        symbol = icons.block.right_middle_half,
        hl = 'ScrollbarSearch',
    },
}

---Scrollbar state associated with a specific window
---@class rockyz.scrollbar.State
---@field winid? integer Scrollbar floating-window ID
---@field bufnr? integer Scrollbar buffer ID
---@field last_viewport_height? integer Cached viewport height
---@field last_scrollbar_column? integer Cached scrollbar column
---@field is_enabled? boolean Whether the scrollbar is enabled for this window
---@field search_key? string Key of the last rendered search state

---Keep scrollbar state in Lua to avoid repeated conversions between Lua tables and window-local
---variables. Entries are removed when their owning windows are closed.
---@type table<integer, rockyz.scrollbar.State>
local states_by_winid = {}

local thumb_ns = vim.api.nvim_create_namespace('rockyz.scrollbar.thumb')
local diagnostic_ns = vim.api.nvim_create_namespace('rockyz.scrollbar.diagnostic')
local gitdiff_ns = vim.api.nvim_create_namespace('rockyz.scrollbar.gitdiff')
local search_ns = vim.api.nvim_create_namespace('rockyz.scrollbar.search')

local SCROLLBAR_WIDTH = 3

---Resolve the current window shorthand to an actual window id
---@param winid? integer
---@return integer
local function resolve_winid(winid)
    if not winid or winid == 0 then
        return vim.api.nvim_get_current_win()
    end
    return winid
end

---Return whether the scrollbar should render for a window
---@param winid integer
---@return boolean
local function should_render(winid)
    local state = states_by_winid[winid]
    if state and not state.is_enabled then
        return false
    end
    local win_config = vim.api.nvim_win_get_config(winid)
    if win_config.relative ~= '' then
        return false
    end

    -- Do not create scrollbar windows in background tabpages.
    if vim.api.nvim_win_get_tabpage(winid) ~= vim.api.nvim_get_current_tabpage() then
        return false
    end

    local target_bufnr = vim.api.nvim_win_get_buf(winid)

    if
        vim.bo[target_bufnr].buftype == ''
        and vim.api.nvim_buf_get_name(target_bufnr) == ''
        and not vim.bo[target_bufnr].modified
    then
        return false
    end

    if config.exclude_filetypes[vim.bo[target_bufnr].filetype] then
        return false
    end
    return true
end

---Return the number of screen lines available for buffer content
---@param winid integer
---@return integer
local function get_viewport_height(winid)
    local viewport_height = vim.api.nvim_win_get_height(winid)
    if vim.wo[winid].winbar ~= '' then
        viewport_height = viewport_height - 1
    end
    return viewport_height
end

---Clamp a thumb size to the configured bounds
---@param thumb_size integer
---@param winid integer
---@return integer
local function clamp_thumb_size(thumb_size, winid)
    local viewport_height = get_viewport_height(winid)
    local max_size = math.min(config.max_size or viewport_height, viewport_height)
    local min_size = math.min(config.min_size, max_size)

    return math.max(min_size, math.min(max_size, thumb_size))
end

---Fill a scrollbar buffer with blank lines for extmark rendering
---@param bufnr integer
---@param line_count integer
local function ensure_valid_buffer(bufnr, line_count)
    local lines = {}
    for _ = 1, line_count do
        lines[#lines + 1] = string.rep(' ', SCROLLBAR_WIDTH)
    end
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
end

---Create and initialize a scrollbar buffer
---@param line_count integer
---@return integer bufnr
local function create_scrollbar_buffer(line_count)
    local bufnr = vim.api.nvim_create_buf(false, true)
    vim.bo[bufnr].filetype = 'scrollbar'
    ensure_valid_buffer(bufnr, line_count)
    return bufnr
end

---Clear a namespace from a window's scrollbar buffer.
---@param winid? integer
---@param ns integer
local function clear_extmarks(winid, ns)
    winid = resolve_winid(winid)
    local state = states_by_winid[winid]
    if not state or not state.bufnr or not vim.api.nvim_buf_is_valid(state.bufnr) then
        return
    end
    vim.api.nvim_buf_clear_namespace(state.bufnr, ns, 0, -1)
end

---Ensure the scrollbar floating window exists and is up-to-date.
---
---This function creates the scrollbar buffer and floating window if they do not exist, or updates
---the window geometry (height and col) when the viewport changes.
---
---After this function returns true, the scrollbar window is guaranteed to be valid and correctly
---positioned. Other components (e.g., thumb, diagnostics, git, search matches, etc) can then be
---rendered their content into the scrollbar buffer via extmarks.
---@param winid? integer Target window ID
---@return boolean # If the essential floating window and the buffer are ready to use
local function ensure_scrollbar(winid)
    winid = resolve_winid(winid)
    local win_config = vim.api.nvim_win_get_config(winid)
    -- Ignore floating windows
    if win_config.relative ~= '' then
        return false
    end

    ---@type rockyz.scrollbar.State
    local state = states_by_winid[winid] or {}

    local viewport_height = get_viewport_height(winid)
    if viewport_height < 1 then
        return false
    end

    if not state.bufnr or not vim.api.nvim_buf_is_valid(state.bufnr) then
        state.bufnr = create_scrollbar_buffer(viewport_height)
    end

    local width = vim.api.nvim_win_get_width(winid)
    local col = width - SCROLLBAR_WIDTH - config.right_offset

    local win_opts = {
        style = 'minimal',
        relative = 'win',
        win = winid,
        width = SCROLLBAR_WIDTH,
        height = viewport_height,
        row = 0,
        col = col,
        focusable = false,
        zindex = 20,
        border = 'none',
    }

    if not state.winid or not vim.api.nvim_win_is_valid(state.winid) then
        state.winid = vim.api.nvim_open_win(state.bufnr, false, win_opts)
        vim.wo[state.winid].winblend = config.winblend
    else
        if vim.api.nvim_buf_line_count(state.bufnr) < viewport_height then
            ensure_valid_buffer(state.bufnr, viewport_height)
        end
        if viewport_height ~= state.last_viewport_height or col ~= state.last_scrollbar_column then
            vim.api.nvim_win_set_config(state.winid, win_opts)
        end
    end

    state.last_viewport_height = viewport_height
    state.last_scrollbar_column = col
    state.is_enabled = true
    states_by_winid[winid] = state

    return true
end

---Render the scrollbar thumb for a window
---@param winid? integer
function M.render_thumb(winid)
    winid = resolve_winid(winid)
    local state = states_by_winid[winid]

    local target_bufnr = vim.api.nvim_win_get_buf(winid)
    local buffer_line_count = vim.api.nvim_buf_line_count(target_bufnr)
    local viewport_height = get_viewport_height(winid)

    -- Calculate the scrollbar's thumb size
    local thumb_size = math.ceil(viewport_height * viewport_height / buffer_line_count)
    thumb_size = clamp_thumb_size(thumb_size, winid)

    -- Calculate the scrollbar's position
    local top_buffer_line = vim.fn.line('w0', winid) - 1 -- 0-indexed

    local thumb_position -- 0-indexed
    if viewport_height >= buffer_line_count then
        thumb_position = 0
    else
        thumb_position = math.floor(top_buffer_line * viewport_height / buffer_line_count)
        -- It shouldn't be less than zero (viewport_height maybe less than thumb_size)
        thumb_position = math.max(math.min(thumb_position, viewport_height - thumb_size), 0)
    end

    clear_extmarks(winid, thumb_ns)

    vim.api.nvim_buf_set_extmark(state.bufnr, thumb_ns, thumb_position, 0, {
        end_row = thumb_position + thumb_size,
        virt_text = { { string.rep(' ', SCROLLBAR_WIDTH), config.thumb_hl } },
        virt_text_pos = 'overlay',
        hl_group = config.thumb_hl,
        priority = 10,
    })
end

---Render diagnostic markers for a window
---@param winid? integer
function M.render_diagnostics(winid)
    winid = resolve_winid(winid)

    local target_bufnr = vim.api.nvim_win_get_buf(winid)
    local diagnostics = vim.diagnostic.get(target_bufnr)

    local viewport_height = get_viewport_height(winid)
    local buffer_line_count = vim.api.nvim_buf_line_count(target_bufnr)

    ---On each row only display the diagnostic with the lowest severity
    ---@type table<integer, integer> Maps each scrollbar row to its most severe diagnostic
    local severity_by_row = {}
    for _, diagnostic in ipairs(diagnostics) do
        local diagnostic_row -- 0-indexed
        if viewport_height >= buffer_line_count then
            diagnostic_row = diagnostic.lnum
        else
            diagnostic_row = math.floor(diagnostic.lnum * viewport_height / buffer_line_count)
            -- Sometimes when a diagnostic is on the last line, diagnostic.lnum is
            -- buffer_line_count. It should be buffer_line_count - 1, but I don’t know why. As
            -- a result, diagnostic_row ends up being equal to viewport_height instead of viewport_height
            -- - 1.
            diagnostic_row = math.min(diagnostic_row, viewport_height - 1)
        end

        if not severity_by_row[diagnostic_row] or diagnostic.severity < severity_by_row[diagnostic_row] then
            severity_by_row[diagnostic_row] = diagnostic.severity
        end
    end

    -- Abort rendering only when diagnostics were produced for an older buffer state.
    -- An absent changedtick means there is no stale state to reject.
    local diagnostic_changedtick = vim.b[target_bufnr].scrollbar_diagnostic_changedtick
    if
        diagnostic_changedtick
        and diagnostic_changedtick ~= vim.api.nvim_buf_get_changedtick(target_bufnr)
    then
        return
    end

    clear_extmarks(winid, diagnostic_ns)

    local state = states_by_winid[winid]
    local scrollbar_buffer_line_count = vim.api.nvim_buf_line_count(state.bufnr)
    for row, severity in pairs(severity_by_row) do
        -- Ensure extmarks never exceed the scrollbar buffer when the buffer shrinks during setting
        -- them.
        if row >= 0 and row < scrollbar_buffer_line_count then
            vim.api.nvim_buf_set_extmark(state.bufnr, diagnostic_ns, row, 2, {
                virt_text = { { config.diagnostic.symbol, config.diagnostic.hl[severity] } },
                virt_text_pos = 'overlay',
                hl_mode = 'combine',
                priority = 20,
            })
        end
    end
end

local git_diff_priority = { add = 1, change = 2, delete = 3 }

---Render Git diff markers for a window
---@param winid? integer
function M.render_git(winid)
    winid = resolve_winid(winid)
    local target_bufnr = vim.api.nvim_win_get_buf(winid)
    local git_hunks = gitsigns.get_hunks(target_bufnr)

    ---@type table<integer, string> Maps each scrollbar line to its highest-priority Git change type
    local change_type_by_line = {}

    local viewport_height = get_viewport_height(winid)
    local buffer_line_count = vim.api.nvim_buf_line_count(target_bufnr)

    ---@param start_line integer 1-indexed buffer line number
    ---@param end_line integer 1-indexed buffer line number
    ---@param change_type 'add'|'change'|'delete'
    local function record_git_mark(start_line, end_line, change_type)
        local first, last = start_line, end_line

        if viewport_height < buffer_line_count then
            first = math.ceil(start_line * viewport_height / buffer_line_count)
            last = math.ceil(end_line * viewport_height / buffer_line_count)
        end

        for line = first, last do
            if
                not change_type_by_line[line]
                or git_diff_priority[change_type_by_line[line]] < git_diff_priority[change_type]
            then
                change_type_by_line[line] = change_type
            end
        end
    end

    for _, hunk in ipairs(git_hunks or {}) do
        if hunk.type == 'add' or hunk.type == 'change' then
            if hunk.added.count > 0 then
                record_git_mark(
                    hunk.added.start,
                    hunk.added.start + hunk.added.count - 1,
                    hunk.type
                )
            end
        elseif hunk.type == 'delete' then
            local line_number = math.max(hunk.removed.start - 1, 1)
            record_git_mark(line_number, line_number, hunk.type)
        end
    end

    -- Abort rendering only when Git diffs were produced for an older buffer state.
    -- An absent changedtick means there is no stale state to reject.
    local git_changedtick = vim.b[target_bufnr].scrollbar_git_changedtick
    if git_changedtick and git_changedtick ~= vim.api.nvim_buf_get_changedtick(target_bufnr) then
        return
    end

    clear_extmarks(winid, gitdiff_ns)

    local state = states_by_winid[winid]
    local scrollbar_buffer_line_count = vim.api.nvim_buf_line_count(state.bufnr)
    for line, change_type in pairs(change_type_by_line) do
        local row = line - 1
        -- Ensure extmarks never exceed the scrollbar buffer when the buffer shrinks during setting
        -- them.
        if row >= 0 and row < scrollbar_buffer_line_count then
            vim.api.nvim_buf_set_extmark(state.bufnr, gitdiff_ns, row, 0, {
                virt_text = { { config.gitdiff.symbol, config.gitdiff.hl[change_type] } },
                virt_text_pos = 'overlay',
                hl_mode = 'combine',
                priority = 20,
            })
        end
    end
end

---Identify the search state whose markers are rendered in a window
---@param winid integer
---@param pattern string
---@return string
local function get_search_key(winid, pattern)
    local bufnr = vim.api.nvim_win_get_buf(winid)

    return table.concat({
        bufnr,
        vim.api.nvim_buf_get_changedtick(bufnr),
        tostring(vim.o.ignorecase),
        tostring(vim.o.smartcase),
        tostring(vim.o.magic),
        vim.bo[bufnr].iskeyword,
        pattern,
    }, '\n')
end

local function clear_search_markers(winid)
    clear_extmarks(winid, search_ns)

    local state = states_by_winid[winid]
    if state then
        state.search_key = nil
    end
end

---Render search-result markers for a window.
---@param winid? integer
function M.render_search(winid)
    winid = resolve_winid(winid)
    local target_bufnr = vim.api.nvim_win_get_buf(winid)
    local search_pattern = vim.fn.getreg('/')

    if search_pattern == '' or vim.v.hlsearch == 0 then
        clear_search_markers(winid)
        return
    end

    local viewport_height = get_viewport_height(winid)
    local buffer_line_count = vim.api.nvim_buf_line_count(target_bufnr)

    ---@type table<integer, boolean> Matching zero-indexed scrollbar rows
    local matching_rows = {}

    vim.api.nvim_win_call(winid, function()
        local saved_cursor_position = vim.fn.getpos('.')
        vim.fn.cursor(1, 1)

        -- Include a match at the first character of the buffer
        local line_number = vim.fn.search(search_pattern, 'cW')

        while line_number ~= 0 do
            local scrollbar_line_number = viewport_height >= buffer_line_count
                and line_number
                or math.ceil(line_number * viewport_height / buffer_line_count)

            matching_rows[scrollbar_line_number - 1] = true

            line_number = vim.fn.search(search_pattern, 'W')
        end

        vim.fn.setpos('.', saved_cursor_position)
    end)

    clear_extmarks(winid, search_ns)

    local state = states_by_winid[winid]
    local scrollbar_buffer_line_count = vim.api.nvim_buf_line_count(state.bufnr)

    for row in pairs(matching_rows) do
        if row >= 0 and row < scrollbar_buffer_line_count then
            vim.api.nvim_buf_set_extmark(state.bufnr, search_ns, row, 1, {
                virt_text = { { config.search.symbol, config.search.hl } },
                virt_text_pos = 'overlay',
                hl_mode = 'combine',
                priority = 20,
            })
        end
    end

    state.search_key = get_search_key(winid, search_pattern)
end

---Clear search markers from all windows
function M.clear_search()
    for _, winid in ipairs(vim.api.nvim_list_wins()) do
        clear_search_markers(winid)
    end
end

---@alias rockyz.scrollbar.Component 'thumb'|'diagnostic'|'git'|'search'

---Per-window sets of components that require scrollbar updates
---@type table<integer, table<rockyz.scrollbar.Component, boolean>>
local dirty = {}

---@param winid integer
---@param ... rockyz.scrollbar.Component
local function mark_dirty(winid, ...)
    local components = dirty[winid]
    if not components then
        components = {}
        dirty[winid] = components
    end

    for i = 1, select('#', ...) do
        local component = select(i, ...)
        components[component] = true
    end
end

local function mark_all_components_dirty(winid)
    mark_dirty(winid, 'thumb', 'diagnostic', 'git', 'search')
end

-- Mapping from scrollbar components to their render functions
local renders = {
    thumb = M.render_thumb,
    diagnostic = M.render_diagnostics,
    git = M.render_git,
    search = M.render_search,
}

local timer
local debounce_delay_ms = 30

local function ensure_timer()
    if timer and not timer:is_closing() then
        return
    end
    timer = vim.uv.new_timer()
end

-- Debounce rendering across rapid events
local function schedule_flush()
    ensure_timer()
    timer:stop()
    timer:start(debounce_delay_ms, 0, vim.schedule_wrap(function()
        if not next(dirty) then
            return
        end

        M.flush()
    end))
end

---Mark components dirty in windows displaying the given buffer in the current tabpage
---@param bufnr integer
---@param ... rockyz.scrollbar.Component
local function mark_buffer_dirty(bufnr, ...)
    local marked = false

    for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if
            vim.api.nvim_win_get_buf(winid) == bufnr
            and vim.api.nvim_win_get_config(winid).relative == ''
        then
            mark_dirty(winid, ...)
            marked = true
        end
    end

    if marked then
        schedule_flush()
    end
end

---Render all dirty scrollbar components
function M.flush()
    local dirty_windows = dirty
    dirty = {}

    for winid, components in pairs(dirty_windows) do
        -- Prepare the scrollbar once before rendering all its dirty components
        if vim.api.nvim_win_is_valid(winid) and should_render(winid) and ensure_scrollbar(winid) then
            for component in pairs(components) do
                renders[component](winid)
            end
        end
    end
end

---Disable the scrollbar for a window
---@param winid? integer
function M.disable(winid)
    winid = resolve_winid(winid)
    if not vim.api.nvim_win_is_valid(winid) then
        return
    end

    local state = states_by_winid[winid]
    if not state or not state.is_enabled then
        return
    end

    if state.winid and vim.api.nvim_win_is_valid(state.winid) then
        vim.api.nvim_win_close(state.winid, true)
    end

    if state.bufnr and vim.api.nvim_buf_is_valid(state.bufnr) then
        vim.api.nvim_buf_delete(state.bufnr, { force = true })
    end

    state.is_enabled = false
    state.winid = nil
    state.bufnr = nil
end

---Enable the scrollbar for a window
---@param winid? integer
function M.enable(winid)
    winid = resolve_winid(winid)
    if not vim.api.nvim_win_is_valid(winid) then
        return
    end

    local state = states_by_winid[winid]
    if state == nil or state.is_enabled then
        return
    end

    state.is_enabled = true

    mark_all_components_dirty(winid)

    schedule_flush()
end

local scrollbar_augroup = vim.api.nvim_create_augroup('rockyz.scrollbar', { clear = true })

vim.api.nvim_create_autocmd('WinClosed', {
    group = scrollbar_augroup,
    callback = function(event)
        local winid = tonumber(event.match)
        if not winid then
            return
        end

        local state = states_by_winid[winid]

        states_by_winid[winid] = nil
        dirty[winid] = nil

        if state and state.bufnr and vim.api.nvim_buf_is_valid(state.bufnr) then
            vim.api.nvim_buf_delete(state.bufnr, { force = true })
        end
    end,
})

vim.api.nvim_create_autocmd({ 'WinResized', 'BufWinEnter', 'TabEnter' }, {
    group = scrollbar_augroup,
    callback = function()
        for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
            if vim.api.nvim_win_get_config(winid).relative == '' then
                mark_all_components_dirty(winid)
            end
        end
        schedule_flush()
    end,
})

vim.api.nvim_create_autocmd({ 'WinScrolled' }, {
    group = scrollbar_augroup,
    callback = function()
        -- WinScrolled may report multiple windows, while event.match identifies only the first one.
        for id in pairs(vim.v.event) do
            local winid = tonumber(id)
            if winid then
                mark_dirty(winid, 'thumb')
            end
        end
        schedule_flush()
    end,
})

vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI' }, {
    group = scrollbar_augroup,
    callback = function(event)
        mark_buffer_dirty(event.buf, 'thumb', 'search')
    end,
})

vim.api.nvim_create_autocmd({ 'DiagnosticChanged' }, {
    group = scrollbar_augroup,
    callback = function(event)
        local target_bufnr = event.buf
        -- Record the buffer changedtick at the moment diagnostics are updated.
        -- Used to ensure we only render diagnostics for the same buffer state.
        vim.b[target_bufnr].scrollbar_diagnostic_changedtick = vim.api.nvim_buf_get_changedtick(target_bufnr)
        mark_buffer_dirty(target_bufnr, 'diagnostic')
    end,
})

-- After opening a buffer in a window, clear diagnostic markers. DiagnosticChanged does not trigger
-- when the buffer has no diagnostics.
vim.api.nvim_create_autocmd({ 'BufWinEnter' }, {
    group = scrollbar_augroup,
    callback = function()
        clear_extmarks(0, diagnostic_ns)
    end,
})

vim.api.nvim_create_autocmd({ 'User' }, {
    group = scrollbar_augroup,
    pattern = 'GitSignsUpdate',
    callback = function(event)
        local target_bufnr = event.data and event.data.buffer
        if not target_bufnr then
            return
        end
        -- Record the changedtick when Git diffs are updated
        -- Use it to render diffs only for the same buffer state
        vim.b[target_bufnr].scrollbar_git_changedtick = vim.api.nvim_buf_get_changedtick(target_bufnr)
        mark_buffer_dirty(target_bufnr, 'git')
    end,
})

---@param pattern? string
local function mark_search_dirty(pattern)
    -- Bypass the search cache for patterns that may depend on the cursor or selection
    local force_refresh_bufnr = pattern and pattern:find([[\%]], 1, true)
        and vim.api.nvim_get_current_buf()

    for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_config(winid).relative == '' then
            local state = states_by_winid[winid]
            if
                not pattern
                or force_refresh_bufnr == vim.api.nvim_win_get_buf(winid)
                or not state
                or state.search_key ~= get_search_key(winid, pattern)
            then
                mark_dirty(winid, 'search')
            end
        end
    end

    schedule_flush()
end

vim.api.nvim_create_autocmd({ 'CmdlineLeave' }, {
    group = scrollbar_augroup,
    callback = function()
        local command_type = vim.fn.getcmdtype()

        if command_type == ':' then
            local ok, parsed_cmd = pcall(vim.api.nvim_parse_cmd, vim.fn.getcmdline(), {})
            if not ok then
                return
            end

            if parsed_cmd.cmd == 'nohlsearch' then
                if vim.v.char == '\r' then
                    M.clear_search()
                end
            elseif parsed_cmd.cmd == 'let' and parsed_cmd.args[1] == 'v:searchforward' then
                -- vim-asterisk completes its search setup before :let v:searchforward
                -- Remove this `elseif` branch when we stop using vim-asterisk in the future
                mark_search_dirty()
            end

            return
        end

        if command_type ~= '/' and command_type ~= '?' then
            return
        end

        mark_search_dirty()
    end,
})

-- Handle search activation and changes caused by normal-mode search commands
vim.api.nvim_create_autocmd({ 'CursorMoved' }, {
    group = scrollbar_augroup,
    callback = function()
        local pattern = vim.fn.getreg('/')

        if vim.v.hlsearch == 0 or pattern == '' then
            return
        end

        local winid = vim.api.nvim_get_current_win()
        local state = states_by_winid[winid]

        if
            not state
            or state.search_key ~= get_search_key(winid, pattern)
            or pattern:find([[\%]], 1, true)
        then
            mark_search_dirty(pattern)
        end
    end,
})

return M
