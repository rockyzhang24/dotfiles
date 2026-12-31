-- Display indent guides using Neovim's builtin 'listchars'.
--
-- This module updates the 'tab' and 'leadmultispace' listchars according to the current indentation
-- style:
--
-- - Space indentation:
--   Use 'leadmultispace' as the indent guide, and use 'tab' only as a marker for literal tab
--   characters.
--
-- - Tab indentation:
--   Use 'tab' as the indent guide, and use 'leadmultispace' only as a marker for leading spaces.

local has_icons, icons = pcall(require, 'rockyz.icons')
local indentline_char = has_icons and icons.lines.double_dash_vertical or '╎'

local tab_marker = '› '
local space_marker = '␣'

---@param bufnr integer
---@return table<string, string>
local function build_indent_listchars(bufnr)
    local bo = vim.bo[bufnr]

    if bo.expandtab then
        local width = bo.shiftwidth

        -- 'shiftwidth=0' means to use 'tabstop'
        if width == 0 then
            width = bo.tabstop
        end

        return {
            tab = tab_marker,
            leadmultispace = indentline_char .. string.rep(' ', width - 1),
        }
    end

    return {
        tab = indentline_char .. ' ',
        leadmultispace = space_marker,
    }
end

---@param winid integer
local function update_listchars(winid)
    local bufnr = vim.api.nvim_win_get_buf(winid)

    if vim.bo[bufnr].buftype == 'terminal' then
        return
    end

    local guides = build_indent_listchars(bufnr)

    vim.api.nvim_win_call(winid, function()
        local listchars = vim.opt_local.listchars:get() --[[@as table<string, string>]]

        -- Avoid setting the option again if the guides are unchanged
        if listchars.tab == guides.tab and listchars.leadmultispace == guides.leadmultispace then
            return
        end

        listchars.tab = guides.tab
        listchars.leadmultispace = guides.leadmultispace
        vim.opt_local.listchars = listchars
    end)
end

---Indentation options are buffer-local, whereas 'listchars' is window-local.
---Update every window displaying the affected buffer.
---@param bufnr integer
local function update_buffer_listchars(bufnr)
    for _, winid in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_buf(winid) == bufnr then
            update_listchars(winid)
        end
    end
end

local indentline_augroup = vim.api.nvim_create_augroup('rockyz.indentline', { clear = true })

vim.api.nvim_create_autocmd('VimEnter', {
    group = indentline_augroup,
    callback = function()
        for _, winid in ipairs(vim.api.nvim_list_wins()) do
            update_listchars(winid)
        end
    end,
})

vim.api.nvim_create_autocmd('BufWinEnter', {
    group = indentline_augroup,
    callback = function(ev)
        update_buffer_listchars(ev.buf)
    end,
})

vim.api.nvim_create_autocmd('OptionSet', {
    group = indentline_augroup,
    pattern = { 'shiftwidth', 'expandtab', 'tabstop' },
    callback = function()
        update_buffer_listchars(vim.api.nvim_get_current_buf())
    end,
})
