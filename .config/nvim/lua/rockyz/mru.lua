local M = {}

local io_utils = require('rockyz.utils.io')
local debounce = require('rockyz.utils.debounce')

local mru_db = vim.fs.joinpath(vim.env.HOME, '.mru_file')
local db_stat = vim.uv.fs_stat(mru_db)
if not db_stat then
    local fd = assert(io.open(mru_db, 'w'))
    fd:close()
end

local max_entries = 1000
local flush_threshold = 10
local flush_delay_ms = 50
local tmp_dir = vim.uv.os_tmpdir()

---Capture file paths when they are visited so pending MRU entries survive buffer deletion
---@type string[]
local pending_files = {}

---@type string?
local last_stored_filename

local ignored_filetypes = {
    gitcommit = true,
}

local function build_mru_list(db_file)
    local mru_files = {}
    local seen_files = { [''] = true }

    local function should_add_file(filename)
        if seen_files[filename] then
            return false
        end

        seen_files[filename] = true
        local file_stat = vim.uv.fs_stat(filename)
        return file_stat ~= nil and file_stat.type ~= 'directory' and #mru_files < max_entries
    end

    while #pending_files > 0 do
        local filename = table.remove(pending_files)
        if should_add_file(filename) then
            table.insert(mru_files, filename)
        end
    end

    local fd = assert(io.open(db_file, 'r'))
    for filename in fd:lines() do
        if should_add_file(filename) then
            table.insert(mru_files, filename)
        end
    end
    fd:close()

    return mru_files
end

-- Write the MRU database synchronously to prevent subsequent updates from reading a truncated file
-- while an asynchronous write is still pending
local function update_mru_file()
    local mru_files = build_mru_list(mru_db)
    io_utils.write_file(mru_db, table.concat(mru_files, '\n'))
    return mru_files
end

-- Update the MRU database and return the MRU list
function M.list()
    return update_mru_file()
end

local debounced_flush

function M.flush(force)
    last_stored_filename = nil

    if #pending_files == 0 then
        return
    end

    if force then
        update_mru_file()
        return
    end

    if not debounced_flush then
        debounced_flush = debounce(function()
            if #pending_files > 0 then
                update_mru_file()
            end
        end, flush_delay_ms, false, true)
    end

    debounced_flush()
end

function M.store_buf(bufnr)
    bufnr = bufnr or tonumber(vim.fn.expand('<abuf>', true)) or vim.api.nvim_get_current_buf()

    if not vim.api.nvim_buf_is_valid(bufnr) then
        return
    end

    if vim.bo[bufnr].buftype ~= '' then
        return
    end

    local filename = vim.api.nvim_buf_get_name(bufnr)
    if filename == '' or (tmp_dir and vim.startswith(filename, tmp_dir)) then
        return
    end

    if ignored_filetypes[vim.bo[bufnr].filetype] then
        return
    end

    -- Skip buffers displayed in a diff window, such as those opened by `ngd`
    vim.api.nvim_buf_call(bufnr, function()
        local winid = vim.api.nvim_get_current_win()

        -- `diff` may be set after BufEnter, so defer the check
        vim.schedule(function()
            if not vim.api.nvim_win_is_valid(winid) or vim.wo[winid].diff then
                return
            end

            -- Deduplicate consecutive visits in the order of scheduled callbacks
            if last_stored_filename == filename then
                return
            end

            pending_files[#pending_files + 1] = filename
            last_stored_filename = filename

            if #pending_files >= flush_threshold then
                M.list()
            end
        end)
    end)
end

local mru_augroup = vim.api.nvim_create_augroup('rockyz.mru', { clear = true })

vim.api.nvim_create_autocmd({ 'BufEnter', 'FocusGained' }, {
    group = mru_augroup,
    callback = function(ev)
        M.store_buf(ev.buf)
    end,
})

vim.api.nvim_create_autocmd('VimLeavePre', {
    group = mru_augroup,
    callback = function()
        M.flush(true)
    end,
})

vim.api.nvim_create_autocmd({ 'VimSuspend', 'FocusLost' }, {
    group = mru_augroup,
    callback = function()
        M.flush()
    end,
})

return M
