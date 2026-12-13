--[[

=====================================================================
=====================================================================
========                                    .-----.          ========
========         .----------------------.   | === |          ========
========         |.-""""""""""""""""""-.|   |-----|          ========
========         ||                    ||   | === |          ========
========         ||   ROCKY'S NEOVIM   ||   |-----|          ========
========         ||                    ||   | === |          ========
========         ||                    ||   |-----|          ========
========         ||:Tutor              ||   |:::::|          ========
========         |'-..................-'|   |____o|          ========
========         `"")----------------(""`   ___________      ========
========        /::::::::::|  |::::::::::\  \ no mouse \     ========
========       /:::========|  |==hjkl==:::\  \ required \    ========
========      '""""""""""""'  '""""""""""""'  '""""""""""'   ========
========                                                     ========
=====================================================================
=====================================================================

--]]

-- Use the new lua module loader
vim.loader.enable()

-- Global variables may be needed by other modules, so load them first.
require('rockyz.globals')

---@type string[]
local modules = {
    'settings',
    'keymaps',
    'color',
    'plugins',
    'autocmds',
    'commands',
    'abbreviations',
    'indentline',
    'indentscope',
    'tabline',
    'winbar',
    'statusline_local',
    'quickfix',
    'lsp',
    'fzf',
    'mru_win',
    'mru',
    'lf',
    -- 'leetcode',
    'yank',
    'terminal',
    'ctrl_s_shell',
    'outline',
    -- 'easymotion',
    'scrollbar',
    'call_hierarchy',
    'git',
}

for _, module in ipairs(modules) do
    require('rockyz.' .. module)
end

-- Fzf
vim.opt.runtimepath:append(vim.env.HOME .. '/gitrepos/fzf')

-- Enable the new experimental command-line features
require('vim._core.ui2').enable({})
