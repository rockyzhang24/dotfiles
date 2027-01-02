local notify = require('rockyz.utils.notify')

-- Dotfiles setup

-- Preserve the previous Git environment while operating on the dotfiles repository, and restore it
-- when leaving the dotfiles directory.
local saved_git_env

local function update_dotfiles_git_env()
    local cwd = vim.fn.getcwd()
    local home = vim.env.HOME
    local config_home = vim.env.XDG_CONFIG_HOME

    local use_dotfiles = home and config_home and (
        cwd == home
        or (
            vim.fs.relpath(config_home, cwd) ~= nil
            and vim.fs.relpath(
                vim.fs.joinpath(config_home, 'nvim', 'pack'), cwd
            ) == nil
        )
    )

    if use_dotfiles then
        if not saved_git_env then
            saved_git_env = {
                git_dir = vim.env.GIT_DIR,
                git_work_tree = vim.env.GIT_WORK_TREE,
            }
        end

        vim.env.GIT_DIR = vim.fs.joinpath(home, 'dotfiles')
        vim.env.GIT_WORK_TREE = home
    elseif saved_git_env then
        vim.env.GIT_DIR = saved_git_env.git_dir
        vim.env.GIT_WORK_TREE = saved_git_env.git_work_tree
        saved_git_env = nil
    end
end

vim.api.nvim_create_autocmd({ 'VimEnter', 'DirChanged' }, {
    group = vim.api.nvim_create_augroup('rockyz.dotfiles', { clear = true }),
    callback = update_dotfiles_git_env,
})

-- Karabiner-Elements maps CTRL-[ to ESC system wide except in Neovim

local karabiner_cli = '/Applications/Karabiner-Elements.app/Contents/Helpers/karabiner_cli'

local function set_karabiner_in_nvim(enabled)
    local value = enabled and '{"in_nvim":1}' or '{"in_nvim":0}'
    vim.system({ karabiner_cli, '--set-variables', value })
end

vim.api.nvim_create_autocmd('FocusGained', {
    group = vim.api.nvim_create_augroup('rockyz.karabiner', { clear = true }),
    callback = function()
        set_karabiner_in_nvim(true)
    end,
})

vim.api.nvim_create_autocmd({ 'FocusLost', 'VimLeave' }, {
    group = 'rockyz.karabiner',
    callback = function(ev)
        if ev.event ~= 'VimLeave' or not vim.env.NVIM then
            -- If it occurs in VimLeave, ensure it's not the terminal nested nvim
            set_karabiner_in_nvim(false)
        end
    end,
})

-- Overwrite default settings in runtime/ftplugin
vim.api.nvim_create_autocmd('FileType', {
    group = vim.api.nvim_create_augroup('rockyz.overwrite_defaults', {}),
    pattern = '*',
    callback = function()
        vim.opt.formatoptions:append('n1l')
        -- vim.opt.formatoptions:remove('ro')
    end,
})

-- Treesitter highlight
vim.api.nvim_create_autocmd('FileType', {
    group = vim.api.nvim_create_augroup('rockyz.treesitter.highlight', { clear = true }),
    callback = function(ev)
        local bufnr = ev.buf
        local filetype = ev.match
        local lang = vim.treesitter.language.get_lang(filetype)
        if not lang or not vim.treesitter.language.add(lang) then
            return
        end
        vim.treesitter.start(bufnr, lang)
    end,
})

-- Jump to the position where you last quit (:h last-position-jump)
vim.api.nvim_create_autocmd('BufRead', {
    group = vim.api.nvim_create_augroup('rockyz.restore_last_pos', {}),
    callback = function()
        vim.api.nvim_create_autocmd('FileType', {
            buffer = 0,
            once = true,
            callback = function()
                local last_pos_line = vim.fn.line('\'"')
                local last_line = vim.fn.line('$')
                local filetype = vim.bo.filetype
                if
                    last_pos_line >= 1
                    and last_pos_line <= last_line
                    and not filetype:find('commit')
                    and not vim.tbl_contains({ 'xxd', 'gitrebase' }, filetype)
                    and not vim.o.diff
                then
                    vim.cmd([[normal! g`"]])
                end
            end,
        })
    end,
})

-- Auto-create dir when saving a file, in case some intermediate directory does not exist
vim.api.nvim_create_autocmd('BufWritePre', {
    pattern = '*',
    group = vim.api.nvim_create_augroup('rockyz.auto_create_dir', {}),
    callback = function(ctx)
        -- Prevent oil.nvim from creating an extra oil:/ dir when we create a file/dir
        if vim.bo[ctx.buf].filetype == 'oil' then
            return
        end
        local target_dir = vim.fn.fnamemodify(ctx.file, ':p:h')
        if vim.fn.isdirectory(target_dir) == 0 then
            vim.fn.mkdir(target_dir, 'p')
        end
    end,
})

-- Highlight the selections on yank and put
vim.api.nvim_create_autocmd({ 'TextYankPost', 'TextPutPost' }, {
    group = vim.api.nvim_create_augroup('rockyz.highlight_yank', {}),
    callback = function()
        vim.hl.hl_op({ timeout = 300, priority = 65535 })

        -- Yank-ring
        if vim.v.event.operator == 'y' then
            for i = 9, 1, -1 do -- Shift all numbered registers
                local reginfo = vim.fn.getreginfo(tostring(i - 1))
                -- Preserve the register type without redirecting the unnamed register.
                reginfo.isunnamed = nil
                vim.fn.setreg(tostring(i), reginfo)
            end
        end
    end,
})

-- Reload buffer if it is modified outside neovim
vim.api.nvim_create_autocmd({
    'FocusGained',
    'BufEnter',
    'CursorHold',
}, {
    group = vim.api.nvim_create_augroup('rockyz.buffer_reload', {}),
    callback = function()
        if vim.fn.getcmdwintype() == '' then
            vim.cmd('checktime')
        end
    end,
})

-- Automatically toggle relative number
-- Ref: https://github.com/MariaSolOs/dotfiles

local relative_number_excluded_filetypes = {
    'qf',
}

local relative_number_augroup = vim.api.nvim_create_augroup('rockyz.toggle_relative_number', {})

-- Toggle relative number on
vim.api.nvim_create_autocmd({ 'BufEnter', 'FocusGained', 'InsertLeave', 'CmdlineLeave', 'WinEnter' }, {
    group = relative_number_augroup,
    callback = function()
        if vim.tbl_contains(relative_number_excluded_filetypes, vim.bo.filetype) then
            return
        end
        if vim.wo.nu and not vim.startswith(vim.api.nvim_get_mode().mode, 'i') then
            vim.wo.relativenumber = true
        end
    end,
})

-- Toggle relative number off
vim.api.nvim_create_autocmd({ 'BufLeave', 'FocusLost', 'InsertEnter', 'CmdlineEnter', 'WinLeave' }, {
    group = relative_number_augroup,
    callback = function(ev)
        if vim.tbl_contains(relative_number_excluded_filetypes, vim.bo.filetype) then
            return
        end
        if vim.wo.nu then
            vim.wo.relativenumber = false
        end
        -- Redraw here to avoid having to first write something for the line numbers to update.
        if ev.event == 'CmdlineEnter' then
            if not vim.tbl_contains({ '@', '-' }, vim.v.event.cmdtype) then
                vim.cmd.redraw()
            end
        end
    end,
})

-- Command-line window
vim.api.nvim_create_autocmd('CmdwinEnter', {
    group = vim.api.nvim_create_augroup('rockyz.cmdwin', {}),
    callback = function(ev)
        -- Execute command and stay in the command-line window
        vim.keymap.set({ 'n', 'i' }, '<S-CR>', '<CR>q:', { buffer = ev.buf })
        vim.keymap.set('n', 'q', ':q<CR>', { buffer = ev.buf, nowait = true, silent = true })
    end,
})

-- Disable WezTerm shell integration if Vim is launched in tmux in WezTerm
-- Ref: https://github.com/wez/wezterm/issues/5986
vim.api.nvim_create_autocmd('VimEnter', {
    group = vim.api.nvim_create_augroup('rockyz.wezterm.shell_integration_disable', {}),
    callback = function()
        if vim.env.WEZTERM_PANE and (vim.env.TERM or ''):match('tmux') then
            vim.env.WEZTERM_SHELL_SKIP_ALL = 1
        end
    end,
})

-- Show colorcolumn in INSERT mode
-- vim.api.nvim_create_augroup('rockyz.colorcol', {})
-- vim.api.nvim_create_autocmd('InsertEnter', {
--     group = 'rockyz.colorcol',
--     callback = function()
--         vim.o.colorcolumn = '80,120'
--     end,
-- })
-- vim.api.nvim_create_autocmd('InsertLeave', {
--     group = 'rockyz.colorcol',
--     callback = function()
--         vim.o.colorcolumn = ''
--     end,
-- })

-- Set CursorLineNC in inactive windows
local cursorline_nc_augroup = vim.api.nvim_create_augroup('rockyz.cursorlinenc', {})

vim.api.nvim_create_autocmd({ 'VimEnter', 'WinEnter', 'TabEnter', 'BufEnter' }, {
    group = cursorline_nc_augroup,
    callback = function()
        vim.opt_local.winhighlight:remove('CursorLine')
    end,
})
vim.api.nvim_create_autocmd('WinLeave', {
    group = cursorline_nc_augroup,
    callback = function()
        vim.opt_local.winhighlight:append({ CursorLine = 'CursorLineNC' })
    end,
})

-- In big files, only use Vim syntax highlighting
-- LSP semantic highlighting and Treesitter highlighting are disabled
vim.api.nvim_create_autocmd('FileType', {
    group = vim.api.nvim_create_augroup('rockyz.big_file', { clear = true }),
    pattern = 'bigfile',
    callback = function(ev)
        local path = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(ev.buf), ':p:~:.')
        notify.warn(
            ('Big file detected: %s.\nSome Neovim features such as Treesitter highlighting have been disabled.'):format(path)
        )
        vim.schedule(function()
            vim.bo[ev.buf].syntax = vim.filetype.match({ buf = ev.buf }) or ''
        end)
    end,
})

-- Templates
-- Source: https://zignar.net/2024/11/20/template-files-for-nvim/
-- Examples: https://codeberg.org/mfussenegger/dotfiles/src/branch/master/vim/dot-config/nvim/templates
--
-- For example, we run :edit foo.lua to edit a new file. It tries to find the first existing
-- template file in the following order and reads it into the buffer.
-- foo.lua.tpl      --> template exact matching the file name
-- lua.tpl          --> template matching the file extension
-- foo.lua.stpl     --> template with snippets matching the file name
-- lua.stpl         --> template with snippets matching the file extension
vim.api.nvim_create_autocmd('BufNewFile', {
    group = vim.api.nvim_create_augroup('rockyz.templates', { clear = true }),
    desc = 'Load template file',
    callback = function(ev)
        if not vim.bo[ev.buf].modifiable then
            return
        end

        local template_dir = vim.fs.joinpath(vim.fn.stdpath('config'), 'templates')
        local filename = vim.fn.fnamemodify(ev.file, ':t')
        local extension = vim.fn.fnamemodify(ev.file, ':e')
        local candidates = { filename, extension }

        for _, candidate in ipairs(candidates) do
            local tmpl = vim.fs.joinpath(template_dir, candidate .. '.tpl')
            if vim.uv.fs_stat(tmpl) then
                vim.cmd('0r ' .. vim.fn.fnameescape(tmpl))
                return
            end
        end

        for _, candidate in ipairs(candidates) do
            local tmpl = vim.fs.joinpath(template_dir, candidate .. '.stpl')
            local f = io.open(tmpl, 'r')
            if f then
                local content = f:read('*a')
                f:close()
                vim.snippet.expand(content)
                return
            end
        end
    end,
})

-- CmdAtom

local cmdatom_augroup = vim.api.nvim_create_augroup('rockyz.cmdatom', { clear = true })

vim.api.nvim_create_autocmd('CmdAtom', {
    desc = 'Remembers the most-recent user action',
    group = cmdatom_augroup,
    callback = function(event)
        local atom = event.data
        local is_redo_or_undo = atom.changed
            and (atom.undoseq or 0) <= (vim.b[event.buf].maxseq or 0)
        vim.b[event.buf].maxseq = vim.fn.undotree(event.buf).seq_last
        if atom.keys == '' then
            -- Unreplayable Visual op
        elseif atom.changed and not is_redo_or_undo and atom.lhs ~= '.' then
            vim.g.last_edit = atom
        elseif not atom.changed
            and not is_redo_or_undo
            and not atom.lhs:match('^[,hjkl]$')
            and not (atom.keys and atom.keys:match('^[,hjkl]$'))
            and vim.trim(atom.keys or '') ~= ':'
            and ( atom.type ~= 'excmd' or vim.trim(atom.keys) ~= ':' .. vim.trim(vim.fn.histget(':', -1))) -- Use @: instead.
            and atom.type ~= 'insert'
        then
            vim.g.last_atom = atom
        end
    end,
})

---@param atom? vim.event.cmdatom.data
local function replay(atom)
    if not atom then
        vim.print('no `atom`')
        return
    end
    local keys = atom.keys or atom.lhs
    vim.schedule(function()
        vim.api.nvim_feedkeys(keys, atom.keys and 'n' or 'm', false)
    end)
end

vim.keymap.set('n', ',', function()
    replay(vim.g.last_atom)
end)

vim.keymap.set('n', '.', function()
    -- Multicursors: degrade to builtin "." (cascades).
    local mc = vim.api.nvim_create_namespace('nvim.multicursor')
    if #vim.api.nvim_buf_get_extmarks(0, mc, 0, -1, { limit = 1 }) > 0 then
        vim.api.nvim_feedkeys('.', 'n', false)
        return
    end
    replay(vim.g.last_edit)
end)

-- Track the last 20 atoms
local atom_ring = {} ---@type vim.event.cmdatom.data[]
vim.api.nvim_create_autocmd('CmdAtom', {
    desc = 'Remembers the 20 most-recent user actions',
    group = cmdatom_augroup,
    callback = function(event)
        if event.data.lhs ~= ' m'
            and not event.data.lhs:match('^[,.u]$')
            and vim.fn.getcmdwintype() == ''
        then
            atom_ring[#atom_ring + 1] = event.data
            if #atom_ring > 20 then
                table.remove(atom_ring, 1)
            end
        end
    end,
})

-- [count]<Leader>m shows cmdwin where the user can edit the last [count] atoms as a macro by
-- setting vim.g.atom_macro, and save it by <Enter>.
-- <Leader>m (no count) replay it.
vim.keymap.set('n', '<Leader>m', function()
    local count = vim.v.count
    -- CmdAtom is deferred; schedule it so pending events land in the ring first.
    vim.schedule(function()
        count = math.min(count, #atom_ring)
        if count == 0 then -- Replay the saved macro
            for _, step in ipairs(vim.g.atom_macro or {}) do
                vim.api.nvim_feedkeys(vim.keycode(step.keys or step.lhs), step.keys and 'n' or 'm', false)
            end
            return
        end
        local parts = {}
        for i = #atom_ring - count + 1, #atom_ring do
            local a = atom_ring[i]
            local keys = a.keys or ('%s%s'):format(a.count or '', a.lhs)
            local field = a.keys and 'keys' or 'lhs'
            parts[#parts + 1] = ('{%s=%q},'):format(field, vim.fn.keytrans(keys))
        end
        local cmd = ('lua vim.g.atom_macro = { %s }'):format(table.concat(parts, ' '))
        -- Draft it on the cmdline; CTRL-O opens cmdwin to edit it.
        vim.api.nvim_feedkeys((':%s%s'):format(cmd, vim.keycode('<C-o>')), 'n', false)
    end)
end)
