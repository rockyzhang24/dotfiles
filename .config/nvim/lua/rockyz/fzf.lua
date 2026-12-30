-- Features:
-- 1. All supported finders and default keymaps are listed in `config.keymaps`
-- 2. Supports insert-mode path completion via <C-x><C-f>
-- 3. Overrides vim.ui.select with a fuzzy finder interface
-- 4. Exposes `M.fzf()` as a public API
--
-- Structure:
--
-- run(finder, from_resume)
--  |
--  |---> finder(from_resume)
--           |
--           |---> build spec ---> fzf(spec, source, opts)
--                                  |
--                                  |---> (1). shell command
--                                  |
--                                  |---> (2). Lua source(session_id)
--                                                   |
--                                                   |---> emit(entries) ---> open_pipe() ---> write(entries)
--
-- Resume and query caching:
--
-- * run() caches the last launched finder. M.resume() re-runs it with from_resume = true.
-- * get_fzf_opts() enables --print-query and captures abort keys via --expect by default.
-- * fzf() extracts and caches the final query before dispatching the sink. Cancellation preserves
--   the query without invoking the finder-specific sink.
-- * For regular finders, get_fzf_opts() restores the cached query via --query on resume.
-- * Finders with specialized query state can override the default caching behavior through
--   LaunchOpts.save_query.
-- * Live grep caches both the RG and FZF queries and the active mode in memory. A session-local
--   swap file holds only the inactive query and its mode while fzf is running, and is discarded
--   after the session ends.
-- * Non-resumable finders (e.g., vim.ui.select and M.fzf()) disable query caching by passing false
--   as the third argument to get_fzf_opts().
--
-- How to add a new finder
--
-- =============================================================================
-- Step 1: Define the finder source
-- =============================================================================
--
-- A finder source can be:
--
-- 1. A Lua function that emits entries to the fifo
-- 2. A shell command whose stdout is consumed by fzf

-- -----------------------------------------------------------------------------
-- 1. Use a Lua function
-- -----------------------------------------------------------------------------
--
-- fzf passes a session id as the first argument when it invokes a Lua source.
-- Only asynchronous sources need to accept it. Their callbacks must check
-- is_active_session(session_id) before mutating entries or emitting results.
--
-- Build fzf entries.
-- local function demo_build_entries()
--     local entries = {}
--     -- Build entries here...
--     return entries
-- end
--
-- Emit entries to the fifo.
-- function M.demo_source()
--     -- Write entries to the fifo
--     local entries = demo_build_entries()
--     emit(entries)
-- end
--
-- function M.demo_delete(selection_file)
--     local f = assert(io.open(selection_file, 'r'))
--     local lines = vim.split(f:read('*a'), '\n', { trimempty = true, plain = true })
--     for _, line in ipairs(lines) do
--         -- Do something with each selected lines
--     end
-- end
--
-- local function demo_finder(from_resume)
--     local spec = {
--         ['sink*'] = function(lines)
--             -- The common fzf() wrapper extracts the query and normalizes the output.
--             --
--             -- If the finder explicitly specifies --expect:
--             --     lines[1]: the pressed key (empty string on ENTER if not listed in --expect)
--             --     lines[2..]: the selected entries.
--             --
--             -- Otherwise:
--             --     lines: the selected entries (plus any fields emitted by print() actions)
--             --
--             -- The final query is available as an optional second argument: sink(lines, query).
--             -- To use a default abort key as an action key, explicitly list it in --expect.
--         end,
--         options = get_fzf_opts(from_resume, {
--             --
--             -- fzf options go here ...
--             --
--             -- To execute a function with selected entries, use nvim's remote expr. Then we can
--             -- reload the resulting entries in fzf.
--             --
--             '--bind',
--             "alt-bs:execute-silent( \
--                 nvim --server $NVIM --remote-expr \"v:lua.require('rockyz.fzf').demo_delete('{+f}')\" \
--             )+reload( \
--                 cat " .. fifo_path .. " \
--             )+execute-silent( \
--                 nvim --server $NVIM --remote-expr \"v:lua.require('rockyz.fzf').demo_source()\" \
--             )",
--             --
--             -- Or if the fzf entries are just the result of a shell command
--             --
--             '--bind',
--             "alt-bs:execute-silent( \
--                 nvim --server $NVIM --remote-expr \"v:lua.require('rockyz.fzf').demo_delete('{+f}')\" \
--             )+reload( \
--                 a_shell_command_generate_fzf_entries \
--             )",
--         }),
--     }
--
--     fzf(spec, M.demo_source)
-- end
--
-- -----------------------------------------------------------------------------
-- 2. Use a shell command
-- -----------------------------------------------------------------------------
--
-- local function demo_finder(from_resume)
--     -- The shell command whose stdout will be fed to fzf
--     local shell_cmd = ''
--
--     local spec = {
--         ['sink*'] = function(lines)
--             -- Same as above
--         end,
--         options = get_fzf_opts(from_resume, {
--             -- fzf options go here ...
--         })
--     }
--
--     fzf(spec, shell_cmd)
-- end
--
-- =============================================================================
-- Step 2: Expose the finder
-- =============================================================================
--
-- function M.demo_finder()
--     -- Call run to support resume
--     run(demo_finder)
-- end
--
-- ['<Leader>ff'] = 'demo_finder'
--

local qf = require('rockyz.quickfix')
local color = require('rockyz.utils.color')
local io_utils = require('rockyz.utils.io')
local icons = require('rockyz.icons')
local notify = require('rockyz.utils.notify')
local api = require('rockyz.utils.api')
local has_devicons, devicons = pcall(require, 'nvim-web-devicons')
local mru = require('rockyz.mru')

local M = {}
local actions = {}

local config = {
    theme = {
        layout = {
            window = {
                width = 0.8,
                height = 0.85,
            },
        },
        border = 'rounded',
        preview_window = 'nohidden',
        label_pos = 'preview',
        -- Make the layout for vim.ui.select
        make_select_layout = function(n)
            return {
                window = {
                    width = 0.4,
                    height = math.floor(math.min(vim.o.lines * 0.8 - 10, n + 4) + 0.5),
                },
            }
        end,
    },

    keymaps = {
        finders = {
            ['<Leader>fr'] = 'resume',

            ['<Leader>ff'] = 'files',
            ['<Leader>fo'] = 'old_files',
            ['<Leader>f.'] = 'dotfiles',
            ['<Leader>fb'] = 'buffers',
            ['<C-_>'] = 'mru', -- i.e., <C-/>

            ['<Leader>f/'] = 'search_history',
            ['<Leader>f:'] = 'command_history',

            ['<Leader>fm'] = 'marks',
            ['<Leader>ft'] = 'tabs',
            ['<Leader>fa'] = 'arglist',
            ['<Leader>fh'] = 'helptags',
            ['<Leader>fc'] = 'commands',
            ['<Leader>f"'] = 'registers',

            ['<Leader>fz'] = 'zoxide',

            ['<Leader>fq'] = 'quickfix_list_items',
            ['<Leader>fl'] = 'location_list_items',
            ['<Leader>fQ'] = 'quickfix_list_history',
            ['<Leader>fL'] = 'location_list_history',

            ['<C-g>g'] = 'live_grep',
            ['<C-g>v'] = 'live_grep_nvim_config',
            ['<C-g>*'] = {
                mode = { 'n', 'x' },
                action = 'grep_current_word',
            },
            ['<C-g>b'] = 'live_grep_current_buffer',

            ['<Leader>ls'] = 'lsp_document_symbol',
            ['<Leader>lS'] = 'lsp_workspace_symbol',
            ['<Leader>ld'] = 'lsp_definition',
            ['<Leader>lr'] = 'lsp_references',
            ['<Leader>li'] = 'lsp_implementation',
            ['<Leader>lD'] = 'lsp_declaration',
            ['<Leader>lt'] = 'lsp_type_definition',

            ['<Leader>fd'] = 'document_diagnostics',
            ['<Leader>fD'] = 'workspace_diagnostics',

            ['<Leader>gf'] = 'git_files',
            ['<Leader>gs'] = 'git_status',
            ['<Leader>gb'] = 'git_branches',
            ['<Leader>gc'] = {
                mode = { 'n', 'x' },
                action = 'git_buffer_commits',
            },
            ['<Leader>gC'] = 'git_commits',
            ['<Leader>gh'] = 'git_stash',
            ['<Leader>gw'] = 'git_worktrees',
            ['<Leader>gt'] = 'git_tags',
            ['<Leader>gr'] = 'git_remotes',
            ['<Leader>gl'] = 'git_reflogs',
            ['<Leader>ge'] = 'git_each_ref',
            ['<Leader>gd'] = 'git_diff',

            ['<Leader>fg'] = 'buffer_tags',
            ['<Leader>fG'] = 'tags',
        },
        open_file = {
            ['enter'] = 'edit',
            ['ctrl-x'] = 'split',
            ['ctrl-v'] = 'vsplit',
            ['ctrl-t'] = 'tab split',
        },
    }
}

local open_file_keymaps = config.keymaps.open_file
local theme = config.theme
vim.g.fzf_layout = theme.layout

---@class rockyz.fzf.Context
---@field bufnr? integer
---@field winid? integer
---@field origin_bufnr? integer
---@field origin_winid? integer
---@field origin_tabpage? integer
---@field origin_git_root? string
---@field cwd? string
---@field latest_session_id integer
---@field session_active boolean

---Context captured when fzf is launched
---@type rockyz.fzf.Context
local fzf_ctx = {
    -- Buffer id and window id of fzf window
    bufnr = nil,
    winid = nil,
    -- Buffer, window and tabpage where fzf was launched from
    origin_bufnr = nil,
    origin_winid = nil,
    origin_tabpage = nil,
    origin_git_root = nil,
    -- Working directory at launch time
    cwd = nil,
    -- Session ids are used to discard stale async callbacks from previous finders
    latest_session_id = 0,
    session_active = false,
}

-- Use the general statusline
vim.api.nvim_create_autocmd('User', {
    group = vim.api.nvim_create_augroup('rockyz.fzf.statusline', { clear = true }),
    pattern = 'FzfStatusLine',
    callback = function()
        vim.wo.statusline = ''
    end,
})

local function set_keymaps()
    for key, finder in pairs(config.keymaps.finders) do
        if type(finder) == 'string' then
            vim.keymap.set('n', key, function()
                M[finder]()
            end)
        elseif type(finder) == 'table' then
            local mode = finder.mode
            local action = finder.action
            vim.keymap.set(mode, key, function()
                M[action]()
            end)
        end
    end
end

set_keymaps()

local grep_delimiter = '\31'
local rg_prefix = 'rg --column --line-number --no-heading --color=always --smart-case --with-filename'
    .. " --field-match-separator '" .. grep_delimiter .. "'"
-- Use bat to preview text file
local bat_prefix = 'bat --color=always --paging=never --style=numbers'
local fd_prefix = 'fd --hidden --follow --color=never --type f --type l '
-- A script to preview various types of files (text, image, etc)
local fzf_previewer = '~/.config/fzf/fzf-previewer.sh'

local delta_opts = vim.trim(vim.env.DELTA_OPTS or '')
local diff_pager = 'delta --width $FZF_PREVIEW_COLUMNS' .. (delta_opts ~= '' and ' ' .. delta_opts or '')

---Get the command to decorate input lines, e.g., prepend a devicon to the filename. This command
---gets input through a pipe.
---For example, fd --type f | format_entries_cmd('fd')
---@param source string Different types of input such as 'fd', 'git_status', etc
local function format_entries_cmd(source)
    return string.format(
        'nvim -n --headless -u NONE -i NONE --cmd "colorscheme "'
            .. vim.g.colorscheme
            .. " --cmd \"lua require('rockyz.headless.fzf_entries').write_entries('%s')\" +q",
        source
    )
end

---@type table<string, string> A map from highlight group to ANSI color code
local cached_ansi = {}

vim.api.nvim_create_autocmd('ColorScheme', {
    group = vim.api.nvim_create_augroup('rockyz.fzf.ansi', { clear = true }),
    callback = function()
        cached_ansi = {}
    end,
})

---Color a string by ANSI color code that is converted from a highlight group
---@param str string string to be colored
---@param hl string highlight group name
---@param from_type? string which color type in the highlight group will be used, 'fg', 'bg' or 'sp'
---@param to_type? string which ANSI color type will be output, 'fg' or 'bg'
local function ansi_string(str, hl, from_type, to_type)
    from_type = from_type or 'fg'
    to_type = to_type or 'fg'
    local cache_key = hl .. '\0' .. from_type .. '\0' .. to_type

    if not cached_ansi[cache_key] then
        cached_ansi[cache_key] = color.hl2ansi(hl, from_type, to_type)
    end

    return cached_ansi[cache_key] .. str .. '\x1b[m'
end

-- Get ANSI colored devicon for a filename
local function ansi_devicon(filename)
    if not has_devicons then
        return ''
    end
    local basename = filename:match('^.*/([^/]+)$') or filename
    local file_icon, file_icon_hl = devicons.get_icon(basename, nil, { default = true })
    return ansi_string(file_icon, file_icon_hl)
end

---Handler for vim.system's error
---@param stderr string obj.stderr
---@param stdout string obj.stdout
local function notify_system_error(stderr, stdout)
    notify.error({ stderr, stdout })
end

local function format_dir_prompt(path)
    local short = vim.fn.fnamemodify(path, ':~:.')
    short = vim.fn.pathshorten(short)
    return short == '' and '~/' or (short:match('/$') and short or short .. '/')
end

---@param value string
---@return string
local function shellescape(value)
    return vim.fn.shellescape(value)
end

---Set quickfix or location list and open its window without focus
---@param what table The "what" parameter for vim.fn.setqflist
---@param is_local boolean? Location list or not
---@param action string? The "action" parameter for vim.fn.setqflist
local function setqflist(what, is_local, action)
    action = action or ' '
    if is_local then
        vim.fn.setloclist(0, {}, action, what)
        vim.cmd('botright lopen')
    else
        vim.fn.setqflist({}, action, what)
        vim.cmd('botright copen')
    end
    vim.cmd('silent wincmd p')
end

local cached_query = '' -- Cache the last query for regular finders
local resume_abort_keys = { 'esc', 'ctrl-c', 'ctrl-g', 'ctrl-q' }
local resume_abort_expect = table.concat(resume_abort_keys, ',')

-- Cache the resume state of the last live grep finder
local live_grep_state = {
    mode = 'RG',
    rg_query = '',
    fzf_query = '',
}

-- Temporary storage for the inactive query while live grep is running
---@type string?
local live_grep_swapfile

local cached_finder -- Cache the last executed fzf finder

local qf_history_tempfile_paths = {}

local common_opts = {
    '--ansi',
    '--multi',
    '--border',
    theme.border,
    '--preview-window',
    theme.preview_window,
    '--border-label-pos',
    '-3',
}

---Get fzf options
---@param from_resume? boolean Whether the finder is called by fzf resume
---@param extra? string[] Extra options
---@param cache_query? boolean
---@return string[]
local function get_fzf_opts(from_resume, extra, cache_query)
    local fzf_opts = vim.deepcopy(common_opts)

    if cache_query ~= false then
        vim.list_extend(fzf_opts, {
            '--print-query',
            -- Use --expect to capture abort keys so that fzf still outputs the query when the user
            -- cancels the finder
            '--expect',
            resume_abort_expect,
        })
    end

    vim.list_extend(fzf_opts, extra or {})

    -- Append the cached query after extra options so that it takes precedence over any initial
    -- query supplied by the finder
    if from_resume and cache_query ~= false then
        vim.list_extend(fzf_opts, {
            '--query',
            cached_query,
        })
    end

    return fzf_opts
end

---@param label string|fun(): string
---@return string
local function make_label_bind(label)
    local cmd = ''
    if type(label) == 'string' then
        cmd = string.format('echo [ %s ]', label)
    elseif type(label) == 'function' then
        cmd = label()
    end
    return string.format('load,focus:transform-%s-label(%s)', theme.label_pos, cmd)
end

---Bash command to replace $HOME with tilde
---@param path string
local function tildefy_home_expr(path)
    return '$(echo ' .. path .. ' | sed "s|^$HOME|~|")'
end

---@class rockyz.fzf.ExpectKeysOpts
---@field extra? string[]
---@field include_defaults? boolean

---Build a comma-separated string for fzf --expect
---
---This helper merges default fzf expect keys with optional extra keys.
---
---Default keys (unless disabled):
---  - enter
---  - ctrl-x
---  - ctrl-v
---  - ctrl-t
---
---Example:
---
---opts = {
---    extra = { 'ctrl-m', 'ctrl-n' },
---    include_defaults = true,
---}
---
---expect_keys(opts) returns 'enter,ctrl-x,ctrl-v,ctrl-t,ctrl-m,ctrl-n'
---

local default_expect_keys = { 'enter', 'ctrl-x', 'ctrl-v', 'ctrl-t' }

---@param opts? rockyz.fzf.ExpectKeysOpts
---@return string
local function expect_keys(opts)
    opts = opts or {}
    local keys = {}

    if opts.include_defaults ~= false then
        vim.list_extend(keys, default_expect_keys)
    end

    vim.list_extend(keys, opts.extra or {})

    return table.concat(keys, ',')
end

---Start a new fzf session and return its ID
---@return integer
local function start_session()
    fzf_ctx.latest_session_id = fzf_ctx.latest_session_id + 1
    fzf_ctx.session_active = true
    return fzf_ctx.latest_session_id
end

---@param session_id integer
---@return boolean
local function is_active_session(session_id)
    return fzf_ctx.session_active and session_id == fzf_ctx.latest_session_id
end

local function clear_qf_history_tempfiles()
    for path in pairs(qf_history_tempfile_paths) do
        vim.uv.fs_unlink(path)
        qf_history_tempfile_paths[path] = nil
    end
end

---@param path string
local function clear_live_grep_swapfile(path)
    vim.uv.fs_unlink(path)

    if live_grep_swapfile == path then
        live_grep_swapfile = nil
    end
end

--
-- There are two ways to provide input to fzf: raw output from an external command like fd or git,
-- or feed entries by a Lua table.
--
-- * For the first case, we can simply set FZF_DEFAULT_COMMAND to the external command.
-- * For the second case, we can connect fzf to a fifo pipe waiting for the contents. With this
-- approach, fzf's UI will display immediately without blocking. Once the contents are processed, we
-- write them into the pipe, and they will be displayed in fzf.
--

local fifo_path = nil
local output_pipe = nil

---@return boolean
local function ensure_fifo()
    if fifo_path then
        return true
    end

    local path = vim.fn.tempname()
    local result = vim.system({ 'mkfifo', path }):wait()
    if result.code ~= 0 then
        notify.error('[FZF] Failed to create fifo: ' .. vim.trim(result.stderr))
        return false
    end

    fifo_path = path
    return true
end

local function close_pipe()
    if output_pipe then
        output_pipe:close()
        output_pipe = nil
    end
end

---@param session_id integer
---@param callback fun()
local function open_pipe(session_id, callback)
    if not is_active_session(session_id) then
        return
    end

    if not ensure_fifo() then
        return
    end

    if not fifo_path then
        return
    end

    vim.uv.fs_open(fifo_path, 'w', -1, vim.schedule_wrap(function(err, fd)
        if err then
            notify.error('[FZF] Failed to open fifo: ' .. err)
            return
        end

        if not is_active_session(session_id) then
            vim.uv.fs_close(fd)
            return
        end

        local pipe = vim.uv.new_pipe(false)
        if not pipe then
            notify.error('[FZF] Failed to create the output pipe!')
            return
        end

        pipe:open(fd)
        output_pipe = pipe

        callback()
    end))
end

---Write fzf entries to the pipe
---@param entries string[] Fzf entries
---@param is_multiline? boolean Whether each entry is a multiline item
local function write(entries, is_multiline)
    local pipe = output_pipe
    if not pipe then
        return
    end

    local data = table.concat(entries, is_multiline and '' or '\n')

    if not is_multiline and #entries > 0 then
        data = data .. '\n'
    end

    pipe:write(data, function()
        if output_pipe == pipe then
            close_pipe()
        else
            pipe:close()
        end
    end)
end

---@param entries string[] Fzf entries
---@param is_multiline? boolean Whether each entry is a multiline item
local function emit(entries, is_multiline)
    local session_id = fzf_ctx.latest_session_id
    open_pipe(session_id, function()
        write(entries, is_multiline)
    end)
end

vim.api.nvim_create_autocmd('VimLeavePre', {
    group = vim.api.nvim_create_augroup('rockyz.fzf.cleanup', { clear = true }),
    callback = function()
        close_pipe()

        if fifo_path then
            vim.uv.fs_unlink(fifo_path)
        end

        clear_qf_history_tempfiles()

        if live_grep_swapfile then
            clear_live_grep_swapfile(live_grep_swapfile)
        end
    end,
})

---@class rockyz.fzf.LaunchOpts
---@field allow_empty? boolean Whether to invoke the sink with an empty result
---@field save_query? fun(query: string) Override the default query caching behavior

---Launch fzf with entries from a shell command or an entry builder
---@param spec table The spec dictionary for fzf#run(). See: https://github.com/junegunn/fzf/blob/master/README-VIM.md
---@param source string|fun(number) Shell command or function
---@param opts? rockyz.fzf.LaunchOpts
local function fzf(spec, source, opts)
    opts = opts or {}

    local session_id = start_session()

    -- Don't update the origin state if the finder is launched from another finder (e.g., switching
    -- to tree files finder from git commits finder)
    if vim.bo.buftype ~= 'terminal' then
        fzf_ctx.origin_bufnr = vim.api.nvim_get_current_buf()
        fzf_ctx.origin_winid = vim.api.nvim_get_current_win()
        fzf_ctx.origin_tabpage = vim.api.nvim_get_current_tabpage()
        fzf_ctx.cwd = vim.uv.cwd()
    end

    local old_fzf_cmd = vim.env.FZF_DEFAULT_COMMAND

    if type(source) == 'string' then
        vim.env.FZF_DEFAULT_COMMAND = source
    elseif type(source) == 'function' then
        if not ensure_fifo() then
            return
        end
        vim.env.FZF_DEFAULT_COMMAND = 'cat ' .. fifo_path
        source(session_id)
    else
        notify.warn('[FZF] source must be a shell command or an entry builder function')
        vim.env.FZF_DEFAULT_COMMAND = old_fzf_cmd
        return
    end

    ---@type (fun(lines: string[], query?: string))?
    local sink = spec['sink*']

    if sink then
        local options = spec.options or {}
        local has_print_query = vim.tbl_contains(options, '--print-query')
        local cache_query = vim.tbl_contains(options, resume_abort_expect)

        -- Identify the finder-specific --expect keys to distinguish them from the keys added solely
        -- for capturing the query on cancellation
        local finder_expect
        if cache_query then
            for i, opt in ipairs(options) do
                if opt == '--expect' and options[i + 1] ~= resume_abort_expect then
                    finder_expect = vim.split(options[i + 1], ',', { plain = true })
                    break
                end
            end
        end

        spec['sink*'] = function(lines)
            -- With --print-query, fzf prepends the query to its output.
            local query = has_print_query and table.remove(lines, 1) or nil

            if cache_query and query ~= nil then

                -- Allow finders with specialized query state (e.g., Live Grep) to override the default query
                -- caching behavior
                if opts.save_query then
                    opts.save_query(query)
                elseif session_id == fzf_ctx.latest_session_id then
                    -- Only the latest session can update the default query cache
                    cached_query = query
                end

                local key = lines[1]

                -- Treat an abort key as cancellation only if the finder does not explicitly use it
                -- as an action key
                if vim.tbl_contains(resume_abort_keys, key)
                    and not vim.tbl_contains(finder_expect or {}, key) then
                    return
                end

                -- Remove the extra key field if the finder did not originally specify --expect,
                -- preserving its original sink input format.
                if not finder_expect then
                    table.remove(lines, 1)
                end
            end

            -- Check for empty results after removing the query
            if opts.allow_empty or #lines > 0 then
                sink(lines, query)
            end
        end
    end

    local on_exit = spec.exit

    spec.exit = function(code)
        if is_active_session(session_id) then
            fzf_ctx.session_active = false
        end

        if on_exit then
            on_exit(code)
        end
    end

    -- Avoid fzf.vim's temporary script handling, which converts embedded newlines into NUL bytes
    -- when 'title' is enabled.
    local old_title = vim.o.title
    vim.o.title = false
    vim.fn['fzf#run'](vim.fn['fzf#wrap'](spec))
    vim.o.title = old_title

    fzf_ctx.bufnr = vim.api.nvim_get_current_buf()
    fzf_ctx.winid = vim.api.nvim_get_current_win()

    vim.env.FZF_DEFAULT_COMMAND = old_fzf_cmd
end

---Cache the given finder for later fzf resume and run the finder (launch fzf UI, process entries
---and send the entries to fzf for display)
---@param finder function
---@param from_resume? boolean Whether it is called from fzf resume
local function run(finder, from_resume)
    if not ensure_fifo() then
        return
    end

    local prev_session_id = fzf_ctx.latest_session_id

    finder(from_resume)

    -- Only update the finder for resuming when it launched successfully
    if fzf_ctx.latest_session_id ~= prev_session_id then
        cached_finder = finder
    end
end

-- Resume
function M.resume()
    if not cached_finder then
        notify.warn('No resume finder available!')
        return
    end
    run(cached_finder, true)
end

---@param key string
---@param filepaths string[]
local function open_files(key, filepaths)
    local action = open_file_keymaps[key]
    if not action then
        return
    end

    for _, filepath in ipairs(filepaths) do
        local path = vim.fn.fnamemodify(filepath, ':p')

        if not vim.uv.fs_stat(path) then
            notify.warn('[FZF] File does not exist: ' .. path)
        elseif action ~= 'edit' or path ~= vim.fn.expand('%:p') then
            vim.cmd(action .. ' ' .. vim.fn.fnameescape(path))
        end
    end
end

---@param lines string[]
local function files_sink(lines)
    local key = lines[1]
    local filepaths = vim.list_slice(lines, 2)
    open_files(key, filepaths)
end

---Build a shell command to call a Lua function in the parent Neovim instance
---@param fn string
---@param arg? string Lua expression passed to the remote function
---@return string
local function remote_call_cmd(fn, arg)
    arg = arg or ''
    return string.format(
        "nvim --server $NVIM --remote-expr \"v:lua.require('rockyz.fzf').%s(%s)\"",
        fn,
        arg
    )
end

---@param selection_file string
---@return string[]
local function read_selection_file(selection_file)
    return vim.split(io_utils.read_file(selection_file), '\n', { trimempty = true })
end

--------------------------------------------------------------------------------
-- Files
--------------------------------------------------------------------------------

local function files(from_resume)
    -- Each entry: <icon> <filename>\t<absolute_path>
    local fd_cwd_cmd = fd_prefix .. ' | ' .. format_entries_cmd('fd')
    local fd_home_cmd = 'cd "$HOME"; ' .. fd_prefix .. ' | ' .. format_entries_cmd('fd')
    local prompt_cwd = format_dir_prompt(vim.uv.cwd())

    local spec = {
        ['sink*'] = files_sink,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '1',
            '--accept-nth',
            '{2}',
            '--prompt',
            prompt_cwd,
            '--expect',
            expect_keys(),
            '--preview',
            fzf_previewer .. ' {2}',
            '--header',
            ':: ALT-F (reveal in Finder), ALT-/ (toggle HOME/CWD)',
            '--bind',
            make_label_bind(tildefy_home_expr('{2}')),
            '--bind',
            'alt-/:transform:[[ ! $FZF_PROMPT == "~/" ]] && {' ..
                'echo "reload(' .. vim.fn.escape(fd_home_cmd, '"') .. ')+change-prompt(~/)";' ..
            '} || {' ..
                'echo "reload(' .. vim.fn.escape(fd_cwd_cmd, '"') .. ')+change-prompt(' .. prompt_cwd .. ')";' ..
            '}',
            '--bind',
            "alt-f:execute-silent( \
                open -R {2} \
            )",
        }),
    }

    fzf(spec, fd_cwd_cmd)
end

function M.files()
    run(files)
end

--------------------------------------------------------------------------------
-- Old files
--------------------------------------------------------------------------------

local function old_files_build_entries()
    local entries = {}
    for _, file in ipairs(vim.v.oldfiles) do
        if vim.fn.filereadable(file) == 1 then
            local icon = ansi_devicon(file)
            file = vim.fn.fnamemodify(file, ':~:.')
            local entry = string.format('%s %s\t%s', icon, file, file)
            table.insert(entries, entry)
        end
    end
    return entries
end

function M.old_files_source()
    local entries = old_files_build_entries()
    emit(entries)
end

local function old_files(from_resume)
    local spec = {
        ['sink*'] = files_sink,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '1',
            '--prompt',
            'Old Files> ',
            '--tiebreak',
            'index',
            '--expect',
            expect_keys(),
            '--header',
            ':: ALT-F (reveal in Finder)',
            '--preview',
            fzf_previewer .. ' {2}',
            '--bind',
            make_label_bind('{1}'),
            '--accept-nth',
            '2',
            '--bind',
            "alt-f:execute-silent( \
                open -R {2} \
            )",

        }),
    }

    fzf(spec, M.old_files_source)
end

function M.old_files()
    run(old_files)
end

--------------------------------------------------------------------------------
-- Dotfiles
--------------------------------------------------------------------------------

local function dotfiles(from_resume)
    local git_cmd = 'ls-gitfiles dot | ' .. format_entries_cmd('ls_gitfiles')

    local spec = {
        ['sink*'] = files_sink,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '1',
            '--prompt',
            '.dotfiles> ',
            '--expect',
            expect_keys(),
            '--header',
            ':: ALT-F (reveal in Finder)',
            '--preview',
            'line={}; \
            if [[ "${line:1:2}" =~ D ]]; then \
                if git --git-dir="$HOME/dotfiles" --work-tree="$HOME" show HEAD:{2} | file - | grep -q text; then \
                    git --git-dir="$HOME/dotfiles" --work-tree="$HOME" show HEAD:{2} | bat --color=always --style=numbers; \
                else \
                    echo "No preview for this deleted file"; \
                fi; \
            else \
                ' .. fzf_previewer .. ' {3}; \
            fi',
            '--accept-nth',
            '{3}',
            '--bind',
            make_label_bind('{1}'),
            '--bind',
            "alt-f:execute-silent( \
                open -R {3} \
            )",

        }),
    }

    fzf(spec, git_cmd)
end

function M.dotfiles()
    run(dotfiles)
end

--------------------------------------------------------------------------------
-- Buffers
--------------------------------------------------------------------------------

---@param selection_file string Path to a temporary file containing the selected fzf entries
---@param protected_bufnr? integer
function actions.delete_buffers(selection_file, protected_bufnr)
    local lines = read_selection_file(selection_file)

    for _, line in ipairs(lines) do
        local fields = vim.split(line, '\t', { plain = true })
        -- The 3rd field is the buffer id
        local bufnr = tonumber(fields[3])
        -- MRU history entries use 0 as the placeholder because they are not loaded buffers
        if bufnr and bufnr > 0 and bufnr ~= protected_bufnr then
            require('rockyz.utils.buf').bufdelete({ bufnr = bufnr, wipe = true })
        end
    end
end

---@param current_bufnr integer
---@param alternate_bufnr integer
local function buffers_build_entries(current_bufnr, alternate_bufnr)
    local max_bufnr = 0
    local bufinfo_list = {}

    for _, bufinfo in ipairs(vim.fn.getbufinfo({ buflisted = 1 })) do
        if vim.bo[bufinfo.bufnr].filetype ~= 'qf' then
            max_bufnr = math.max(max_bufnr, bufinfo.bufnr)
            table.insert(bufinfo_list, bufinfo)
        end
    end

    -- Always place the original current buffer first, even when multiple buffers have identical
    -- lastused values.
    table.sort(bufinfo_list, function(a, b)
        local a_is_current = a.bufnr == current_bufnr
        local b_is_current = b.bufnr == current_bufnr

        if a_is_current ~= b_is_current then
            return a_is_current
        end

        return a.lastused > b.lastused
    end)

    local hls = {
        bufnr = 'Number',
        lnum = 'FzfLnum',
        col = 'FzfCol',
    }

    local max_bufnr_width = #ansi_string('', hls.bufnr) + #tostring(max_bufnr) + 2

    local entries = {}

    for _, bufinfo in ipairs(bufinfo_list) do
        local bufnr = bufinfo.bufnr
        local fullname = bufinfo.name
        local icon = ansi_devicon(fullname)
        local dispname = #fullname == 0 and '[No Name]' or vim.fn.fnamemodify(fullname, ':~:.')
        local lnum = bufinfo.lnum
        local flags = {
            bufnr == current_bufnr and '%' or (bufnr == alternate_bufnr and '#' or ''),
            bufinfo.hidden == 1 and 'h' or 'a',
            vim.bo[bufnr].readonly and '=' or (vim.bo[bufnr].modifiable and '' or '-'),
            bufinfo.changed == 1 and '+' or '',
        }
        -- Entry: <fullname>\t<lnum>\t<bufnr>\t<[bufnr]> <flags> <icon> <bufname>:<lnum>
        -- {4..} will be presented.
        local entry = string.format(
            '%s\t%s\t%s\t%-' .. max_bufnr_width .. 's %3s %s %s:%s',
            #fullname == 0 and '[No Name]' or fullname,
            lnum,
            bufnr,
            '[' .. ansi_string(tostring(bufnr), hls.bufnr) .. ']',
            table.concat(flags, ''),
            icon,
            dispname,
            ansi_string(tostring(lnum), hls.lnum)
        )
        table.insert(entries, entry)
    end

    return entries
end

---@param current_bufnr integer
---@param alternate_bufnr integer
function M.buffers_source(current_bufnr, alternate_bufnr)
    local entries = buffers_build_entries(current_bufnr, alternate_bufnr)
    emit(entries)
end

local function buffers(from_resume)
    local current_bufnr = vim.api.nvim_get_current_buf()
    local alternate_bufnr = vim.fn.bufnr('#')
    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]
            -- ENTER with only a single selection: switch to the buffer
            -- CTRL-X/V/T supports multiple selections
            if key == 'enter' and #lines ~= 2 then
                return
            end
            local action = open_file_keymaps[key]
            action = action and action ~= 'edit' and action .. ' | buffer ' or 'buffer '
            for i = 2, #lines do
                local bufnr = lines[i]
                vim.cmd(action .. bufnr)
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--multi',
            '--delimiter',
            '\t',
            '--with-nth',
            '4..',
            '--accept-nth',
            '3',
            '--prompt',
            'Buffers> ',
            '--header',
            ':: ALT-BS (delete buffers)',
            '--expect',
            expect_keys(),
            '--preview',
            '[[ {1} == "[No Name]" ]] && echo "" || ' .. bat_prefix .. ' --highlight-line {2} -- {1}',
            '--preview-window',
            '+{2}-/2',
            '--bind',
            make_label_bind('{4..}'),
            '--bind',
            "alt-bs:execute-silent(" ..
                remote_call_cmd(
                    'actions.delete_buffers',
                    string.format("'{+f}', %d", current_bufnr)
                ) .. " \
            )+reload( \
                cat " .. fifo_path .. " \
            )+execute-silent(" ..
                remote_call_cmd(
                    'buffers_source',
                    string.format('%d, %d', current_bufnr, alternate_bufnr)
                ) .. " \
            )",
        }),
    }

    fzf(spec, function()
        M.buffers_source(current_bufnr, alternate_bufnr)
    end)
end

function M.buffers()
    run(buffers)
end

--------------------------------------------------------------------------------
-- Buffers and MRU
-- (Shout out to @kevinhwang91)
--------------------------------------------------------------------------------

---@param current_bufnr integer
---@param alternate_bufnr integer
---@return string[] entries
---@return string header_lines
local function mru_build_entries(current_bufnr, alternate_bufnr)
    local max_bufnr = 0
    local buffer_names = {}
    local bufinfo_list = vim.fn.getbufinfo({ buflisted = 1 })

    table.sort(bufinfo_list, function(a, b)
        return a.lastused > b.lastused
    end)

    for _, b in ipairs(bufinfo_list) do
        buffer_names[b.name] = true
        if b.bufnr > max_bufnr then
            max_bufnr = b.bufnr
        end
    end

    local max_bufnr_digits = #tostring(math.max(max_bufnr, 1))
    local mru_list = mru.list()
    local entries = {}
    local current_entry

    local buffer_entry_fmt = '%s\t%s\t%s\t%s[%s] %s'

    for _, b in ipairs(bufinfo_list) do
        local bufnr = b.bufnr
        local buftype = vim.bo[bufnr].buftype
        if buftype ~= 'help' and buftype ~= 'quickfix' and buftype ~= 'prompt' then
            local name = b.name
            local icon = ansi_devicon(name)
            local lnum = b.lnum
            local readonly = vim.bo[bufnr].readonly
            local modified = b.changed == 1
            local flag = ''
            if modified then
                flag = ansi_string('+ ', 'DiagnosticError')
            elseif readonly then
                flag = ansi_string('- ', 'DiagnosticWarn')
            end

            local display_name = name == '' and '[No Name]' or vim.fn.fnamemodify(name, ':~:.')
            if bufnr == current_bufnr then
                display_name = ansi_string(display_name, 'Directory')
            elseif bufnr == alternate_bufnr then
                display_name = ansi_string(display_name, 'Conditional')
            end

            display_name = flag .. icon .. ' ' .. display_name
            local bufnr_str = ansi_string(tostring(bufnr), 'Number')
            local digit = #tostring(bufnr)
            local padding = (' '):rep(max_bufnr_digits - digit)
            -- Entry: <fullname>\t<lnum>\t<bufnr>\t<[bufnr]> <flag> <icon> <bufname>
            -- {4..} will be presented
            local entry = buffer_entry_fmt:format(name, lnum, bufnr, padding, bufnr_str, display_name)

            if bufnr == current_bufnr then
                current_entry = entry
            else
                entries[#entries + 1] = entry
            end
        end
    end

    local mru_entry_fmt = '%s\t0\t0\t' .. (' '):rep(max_bufnr_digits + 2) .. ' %s'

    for _, f in ipairs(mru_list) do
        if not buffer_names[f] then
            local icon = ansi_devicon(f)
            local display_name = vim.fn.fnamemodify(f, ':~:.')
            -- Entry: <fullname>\t<0>\t<0>\t<icon> <bufname>
            -- {4..} will be presented
            local entry = mru_entry_fmt:format(f, icon .. ' ' .. display_name)
            table.insert(entries, entry)
        end
    end

    -- Pin the original current buffer to the header, since buffers visited within the same second
    -- can have identical lastused values.
    if current_entry then
        table.insert(entries, 1, current_entry)
    end

    return entries, current_entry and '1' or '0'
end

---@param current_bufnr integer
---@param alternate_bufnr integer
function M.mru_source(current_bufnr, alternate_bufnr)
    local entries = mru_build_entries(current_bufnr, alternate_bufnr)
    emit(entries)
end

local function bufs_and_mru(from_resume)
    local current_bufnr = vim.api.nvim_get_current_buf()
    local alternate_bufnr = vim.fn.bufnr('#')
    local entries, header_lines = mru_build_entries(current_bufnr, alternate_bufnr)
    local spec = {
        ['sink*'] = function(lines)
            -- ENTER/CTRL-X/CTRL-V/CTRL-T to switch to the buffer or edit the file
            local key = lines[1]
            local action = open_file_keymaps[key]
            for i = 2, #lines do
                -- Each line: <fullname>\t<lnum>\t<bufnr>\t<[bufnr]> <flag> <icon> <bufname>
                local fields = vim.split(lines[i], '\t', { plain = true })
                local filename = fields[1]
                local bufnr = tonumber(fields[3])
                local cmd

                if bufnr and bufnr > 0 and vim.api.nvim_buf_is_valid(bufnr) then
                    cmd = 'buffer ' .. bufnr
                elseif filename and filename ~= '' then
                    cmd = 'edit ' .. vim.fn.fnameescape(filename)
                end

                if cmd then
                    if key ~= 'enter' then
                        vim.cmd(action)
                    end
                    vim.cmd(cmd)
                end
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--multi',
            '--delimiter',
            '\t',
            '--header',
            ':: ALT-BS (delete buffers), ALT-F (reveal in Finder)',
            '--header-lines',
            header_lines,
            '--with-nth',
            '4..',
            '--prompt',
            'MRU> ',
            '--tiebreak',
            'index',
            '--expect',
            expect_keys(),
            '--preview',
            '[[ {1} == "[No Name]" ]] && echo "" || ' .. bat_prefix .. ' --highlight-line {2} -- {1}',
            '--preview-window',
            '+{2}-/2',
            '--bind',
            make_label_bind('{4..}'),
            '--bind',
            "alt-bs:execute-silent(" ..
                remote_call_cmd(
                    'actions.delete_buffers',
                    string.format("'{+f}', %d", current_bufnr)
                ) .. " \
            )+reload( \
                cat " .. fifo_path .. " \
            )+execute-silent(" ..
                remote_call_cmd(
                    'mru_source',
                    string.format('%d, %d', current_bufnr, alternate_bufnr)
                ) .. " \
            )",
            '--bind',
            "alt-f:execute-silent( \
                open -R {1} \
            )",

        }),
    }

    fzf(spec, function()
        emit(entries)
    end)
end

function M.mru()
    run(bufs_and_mru)
end

--------------------------------------------------------------------------------
-- Helper function to get history
--------------------------------------------------------------------------------

---@param history_type string
---@return string[]
local function history_build_entries(history_type)
    local entries = {}

    for i = -1, -vim.o.history, -1 do
        local entry = vim.fn.histget(history_type, i)
        if entry == '' then
            break
        end
        entries[#entries + 1] = entry
    end

    return entries
end

-- Search history
local function search_history(from_resume)
    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]
            -- ENTER to execute selected search
            -- CTRL-E to edit selected search in cmdline
            if key ~= 'enter' and key ~= 'ctrl-e' then
                return
            end

            local query = lines[2]
            if not query then
                return
            end

            vim.cmd('stopinsert')
            vim.api.nvim_feedkeys('/' .. query, 'n', true)

            if key == 'enter' then
                vim.api.nvim_feedkeys(
                    vim.api.nvim_replace_termcodes('<CR>', true, false, true),
                    'n',
                    false
                )
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--no-multi',
            '--prompt',
            'Search History> ',
            '--bind',
            'ctrl-/:ignore',
            '--preview-window',
            'hidden',
            '--header',
            ':: ENTER (run), CTRL-E (edit)',
            '--expect',
            'ctrl-e,enter',
        }),
    }

    local function search_history_source()
        local entries = history_build_entries('search')
        emit(entries)
    end

    fzf(spec, search_history_source)
end

function M.search_history()
    run(search_history)
end

--------------------------------------------------------------------------------
-- Command history
--------------------------------------------------------------------------------

local function command_history(from_resume)
    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]

            local cmd = lines[2]
            if not cmd then
                return
            end

            if key == 'enter' then
                -- ENTER to execute the command
                vim.cmd(cmd)
                vim.fn.histadd('cmd', cmd)
            elseif key == 'ctrl-e' then
                -- CTRL-E to edit the command in cmdline
                vim.cmd('stopinsert')
                vim.api.nvim_feedkeys(':' .. cmd, 'n', true)
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--no-multi',
            '--prompt',
            'Command History> ',
            '--bind',
            'ctrl-/:ignore',
            '--preview-window',
            'hidden',
            '--header',
            ':: ENTER (run), CTRL-E (edit)',
            '--expect',
            'ctrl-e,enter',
        }),
    }

    local function command_history_source()
        local entries = history_build_entries('cmd')
        emit(entries)
    end

    fzf(spec, command_history_source)
end

function M.command_history()
    run(command_history)
end

--------------------------------------------------------------------------------
-- Marks
--------------------------------------------------------------------------------

---@param selection_file string Path to a temporary file containing the selected fzf entries
function actions.delete_marks(selection_file)
    local winid = fzf_ctx.origin_winid
    local bufnr = fzf_ctx.origin_bufnr

    if
        not winid
        or not bufnr
        or not vim.api.nvim_win_is_valid(winid)
        or not vim.api.nvim_buf_is_valid(bufnr)
    then
        return
    end

    local lines = read_selection_file(selection_file)

    for _, line in ipairs(lines) do
        local fields = vim.split(line, '\t', { plain = true })
        local mark = fields[1]
        vim.api.nvim_win_call(winid, function()
            local ok, res = pcall(vim.api.nvim_buf_del_mark, bufnr, mark)
            if ok and res then
                return
            end
            vim.cmd.delmarks(mark)
        end)
    end
end

local function marks_build_entries()
    local winid = fzf_ctx.origin_winid
    local bufnr = fzf_ctx.origin_bufnr

    local entries = {}

    if
        not winid
        or not bufnr
        or not vim.api.nvim_win_is_valid(winid)
        or not vim.api.nvim_buf_is_valid(bufnr)
    then
        notify.warn('[FZF] Marks finder should be run in a valid buffer')
        return entries
    end

    local all_marks = vim.api.nvim_win_call(winid, function()
        return vim.api.nvim_buf_call(bufnr, function()
            return vim.list_extend(
                vim.fn.getmarklist(bufnr),
                vim.fn.getmarklist()
            )
        end)
    end)

    -- First entry as the header
    local header = string.format('%s\t%s\t%s\t%s  %s  %s  %s', 'mark', 'filepath', 'lnum', 'mark', 'lnum', 'col', 'file/text')
    table.insert(entries, header)

    local mark_width = #ansi_string('', 'FzfFilename') + 4
    local lnum_width = #ansi_string('', 'FzfLnum') + 4
    local col_width = #ansi_string('', 'FzfCol') + 3
    local entry_fmt = '%s\t%s\t%s\t%-' .. mark_width .. 's  %' .. lnum_width .. 's  %' .. col_width .. 's  %s'

    local bufname = vim.api.nvim_buf_get_name(bufnr)

    for _, m in ipairs(all_marks) do
        local mark = m.mark:sub(2)
        local lnum = tostring(m.pos[2])
        local col = tostring(m.pos[3])

        local filepath
        local text

        if m.pos[1] == bufnr then
            filepath = bufname
            text = vim.api.nvim_buf_get_lines(
                bufnr, m.pos[2] - 1, m.pos[2], false
            )[1] or ''
        else
            filepath = m.file or ''

            if filepath ~= '' then
                -- Use an absolute path for the external preview command
                filepath = vim.fn.fnamemodify(filepath, ':p')
            end

            text = vim.fn.fnamemodify(filepath, ':~:.')
        end

        if filepath == '' then
            filepath = '[No File]'
        end

        -- Entry: <mark>\t<filepath>\t<lnum>\t<colored_mark>  <colored_lnum>  <colored_col>  <text>
        -- {4..} will be presented.
        local entry = entry_fmt:format(
            mark,
            filepath,
            lnum,
            ansi_string(mark, 'FzfFilename'),
            ansi_string(lnum, 'FzfLnum'),
            ansi_string(col, 'FzfCol'),
            text
        )
        entries[#entries + 1] = entry
    end

    return entries
end

function M.marks_source()
    local entries = marks_build_entries()
    emit(entries)
end

local function marks(from_resume)
    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]
            -- ENTER/CTRL-X/CTRL-V/CTRL-T to open file
            local action = open_file_keymaps[key]
            for i = 2, #lines do
                if action ~= 'edit' then
                    vim.cmd(action)
                end
                local mark = lines[i]
                vim.cmd('stopinsert')
                vim.cmd('normal! `' .. mark)
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '4..',
            '--accept-nth',
            '1',
            '--header-lines',
            '1',
            '--prompt',
            'Marks> ',
            '--header',
            ':: ALT-BS (delete marks)',
            '--expect',
            expect_keys(),
            '--preview',
            ' [[ -f {2} ]] && ' .. bat_prefix .. ' --highlight-line {3} -- {2} || echo File does not exist, no preview!',
            '--preview-window',
            '+{3}-/2',
            '--bind',
            make_label_bind('{2}'),
            '--bind',
            "alt-bs:execute-silent(" ..
                remote_call_cmd('actions.delete_marks', "'{+f}'") .. " \
            )+reload( \
                cat " .. fifo_path .. " \
            )+execute-silent(" ..
                remote_call_cmd('marks_source') .. " \
            )",
        })
    }

    fzf(spec, M.marks_source)
end

function M.marks()
    run(marks)
end

--------------------------------------------------------------------------------
-- Tabpages
--------------------------------------------------------------------------------

---@param selection_file string Path to a temporary file containing the selected fzf entries
function actions.close_tabs(selection_file)
    local lines = read_selection_file(selection_file)

    for _, line in ipairs(lines) do
        local fields = vim.split(line, '\t', { plain = true })
        local tid = tonumber(fields[3])

        if not tid or not vim.api.nvim_tabpage_is_valid(tid) then
            goto continue
        end

        if tid ~= fzf_ctx.origin_tabpage then
            ---@diagnostic disable-next-line: param-type-mismatch
            local tabnr = vim.api.nvim_tabpage_get_number(tid)
            vim.cmd.tabclose(tabnr)
        else
            notify.info('[FZF] Current tabpage cannot be closed')
        end

        ::continue::
    end
end

local function tabs_build_entries()
    local win = fzf_ctx.origin_winid
    local entries = {}

    if not win or not vim.api.nvim_win_is_valid(win) then
        notify.warn('[FZF] Tabs finder should be run in a valid window')
        return entries
    end

    vim.api.nvim_win_call(win, function()
        local current_tabpage = vim.api.nvim_get_current_tabpage()
        for idx, tid in ipairs(vim.api.nvim_list_tabpages()) do
            local filenames = {}
            -- Store winids in each tab. They are used for closing the tab via ALT-BS.
            local winids = {}
            local current_winid = vim.api.nvim_tabpage_get_win(tid)
            local current_bufname
            local current_lnum
            for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(tid)) do
                -- Only consider the normal windows and ignore the floating windows
                if vim.api.nvim_win_get_config(winid).relative == '' then
                    table.insert(winids, winid)
                    local bufnr = vim.api.nvim_win_get_buf(winid)
                    local bufname = vim.api.nvim_buf_get_name(bufnr)
                    if bufname == '' then
                        bufname = '[No Name]'
                    end
                    local filename = vim.fn.fnamemodify(bufname, ':t')
                    -- Handle current window in each tab
                    if winid == current_winid then
                        current_bufname = bufname
                        current_lnum = vim.api.nvim_win_get_cursor(winid)[1]
                        -- Mark the current window in a tab by a distinct color
                        filename = ansi_string(filename, 'DiagnosticOk')
                    end
                    table.insert(filenames, filename)
                end
            end
            -- Entry: <current_bufname>\t<current_lnum>\t<tid>\t<winids>\t<idx>:<filenames>
            -- {5..} will be presented.
            local entry = current_bufname .. '\t' .. current_lnum .. '\t' .. tid .. '\t' .. table.concat(winids, ',') .. '\t'
            .. idx .. ': ' .. table.concat(filenames, ', ')
            -- Indicator for current tab
            if tid == current_tabpage then
                entry = entry .. ' ' .. icons.caret.left
            end
            table.insert(entries, entry)
        end
    end)

    return entries
end

function M.tabs_source()
    local entries = tabs_build_entries()
    emit(entries)
end

local function tabs(from_resume)
    local spec = {
        ['sink*'] = function(lines)
            -- ENTER with single selection: select tab
            if #lines > 1 then
                notify.warn('[FZF] Need to select a single tab to switch')
                return
            end
            local tid = tonumber(lines[1])
            ---@diagnostic disable-next-line: param-type-mismatch
            vim.api.nvim_set_current_tabpage(tid)
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '5',
            '--accept-nth',
            '3',
            '--prompt',
            'Tabs> ',
            '--header',
            ':: ALT-BS (close tabs)',
            '--preview',
            'file={1}; [[ -f $file ]] && ' .. bat_prefix .. ' --highlight-line {2} -- $file || echo "No preview support!"',
            '--bind',
            make_label_bind(tildefy_home_expr('{1}')),
            '--bind',
            "alt-bs:execute-silent(" ..
                remote_call_cmd('actions.close_tabs', "'{+f}'") .. " \
            )+reload( \
                cat " .. fifo_path .. " \
            )+execute-silent(" ..
                remote_call_cmd('tabs_source') .. " \
            )",
        }),
    }

    fzf(spec, M.tabs_source)
end

function M.tabs()
    run(tabs)
end

--------------------------------------------------------------------------------
-- Argument list
--------------------------------------------------------------------------------

---@param selection_file string Path to a temporary file containing the selected fzf entries
function actions.delete_args(selection_file)
    local lines = read_selection_file(selection_file)

    for _, line in ipairs(lines) do
        local fields = vim.split(line, '\t', { plain = true })
        local filename = fields[2]
        vim.cmd.argdelete(vim.fn.fnameescape(filename))
    end
end

local function args_build_entries()
    local argc = vim.fn.argc()
    local entries = {}
    for i = 0, argc - 1 do
        local f = vim.fn.argv(i)
        ---@diagnostic disable-next-line: param-type-mismatch
        local fs = vim.uv.fs_stat(f)
        if fs and fs.type == 'file' then
            local devicon = ansi_devicon(f)
            local arg_index = i + 1
            -- Entry: <idx>\t<filename>\t<icon> <filename>                    
            -- {3..} will be presented. <idx> is used to switch file; <filename> is used to
            -- delete the file from arglist
            local entry = string.format('%s\t%s\t%s %s', arg_index, f, devicon, f)
            table.insert(entries, entry)
        end
    end
    return entries
end

function M.args_source()
    local entries = args_build_entries()
    emit(entries)
end

local function arglist(from_resume)
    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]
            -- ENTER/CTRL-X/CTRL-V/CTRL-T
            local action = open_file_keymaps[key]
            for i = 2, #lines do
                if action ~= 'edit' then
                    vim.cmd(action)
                end
                local index = tonumber(lines[i])
                vim.cmd('hide argument ' .. index)
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '3..',
            '--accept-nth',
            '1',
            '--prompt',
            'Args> ',
            '--header',
            ':: ALT-BS (delete from arglist)',
            '--expect',
            expect_keys(),
            '--preview',
            bat_prefix .. ' -- {2}',
            '--bind',
            make_label_bind('{2}'),
            '--bind',
            "alt-bs:execute-silent(" ..
                remote_call_cmd('actions.delete_args', "'{+f}'") .. " \
            )+reload( \
                cat " .. fifo_path .. " \
            )+execute-silent(" ..
                remote_call_cmd('args_source') .. " \
            )",
        }),
    }

    local argc = vim.fn.argc()
    if argc == 0 then
        notify.warn('[FZF] Argument list is empty')
        return
    end

    fzf(spec, M.args_source)
end

function M.arglist()
    run(arglist)
end

--------------------------------------------------------------------------------
-- Helptags
--------------------------------------------------------------------------------

local function helptags(from_resume)
    local spec = {
        ['sink*'] = function(lines)
            if #lines > 2 then
                notify.warn('[FZF] Multiple selection is not supported here')
                return
            end

            local key = lines[1]

            local entry = lines[2]
            if not entry then
                return
            end

            local tag = string.match(entry, '^(.-)\t')

            if key == 'enter' or key == 'ctrl-x' then
                vim.cmd('help ' .. tag)
            elseif key == 'ctrl-v' then
                vim.cmd('vert help ' .. tag)
            elseif key == 'ctrl-t' then
                vim.cmd('tab help ' .. tag)
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '{4..}',
            '--nth',
            '1',
            '--no-multi',
            '--prompt',
            'Helptags> ',
            '--expect',
            expect_keys(),
            '--header',
            ':: CTRL-V (open in vertical split), CTRL-T (open in new tab)',
            -- Use a fast literal search for standard help tags to avoid spawning a Neovim process
            -- for every preview. Fall back to Neovim for complex Ex commands or when the literal
            -- search fails.
            '--preview',
            [=[
                tag={1}
                file={2}
                excmd={3}
                TARGET_LINE=

                if [[ "$excmd" == "/*${tag}*" ]]; then
                    match="$(rg --no-config --color=never --no-heading --no-filename \
                    --line-number --fixed-strings --max-count=1 -- "*$tag*" "$file")"
                    TARGET_LINE="${match%%:*}"
                fi

                if [[ -z "$TARGET_LINE" ]]; then
                    TARGET_LINE="$(nvim -R -i NONE -u NONE -e -m -s "$file" \
                        -c "set nomagic" -c "silent $excmd" \
                        -c 'let l=line(".") | new | put =l | print | qa!')"
                fi

                START_LINE="$(( TARGET_LINE - 5 ))"
                (( START_LINE <= 0 )) && START_LINE=1
                END_LINE="$(( START_LINE + FZF_PREVIEW_LINES - 1 ))"
            ]=] .. bat_prefix .. ' --style plain --language VimHelp --highlight-line "$TARGET_LINE" --line-range="$START_LINE:$END_LINE" -- "$file"',
            '--bind',
            make_label_bind('{4}'),
        }),
    }

    local function helptags_build_entries()
        local langs = vim.split(vim.o.helplang, ',', { plain = true, trimempty = true })

        -- Always fall back to English, following Neovim's :help behavior.
        if not vim.tbl_contains(langs, 'en') then
            table.insert(langs, 'en')
        end

        local langs_map = {}

        for _, lang in ipairs(langs) do
            langs_map[lang] = true
        end

        ---@type table<string, string[]> A map from language to tag files
        local tag_files = {}

        local function add_tag_file(lang, file)
            if langs_map[lang] then
                if tag_files[lang] then
                    table.insert(tag_files[lang], file)
                else
                    tag_files[lang] = { file }
                end
            end
        end

        local all_files = vim.fn.globpath(vim.o.runtimepath, 'doc/tags*', true, true)

        for _, fullpath in ipairs(all_files) do
            local file = vim.fn.fnamemodify(fullpath, ':t')
            if file == 'tags' then
                add_tag_file('en', fullpath)
            elseif file:match('^tags%-..$') then
                local lang = file:sub(-2)
                add_tag_file(lang, fullpath)
            end
        end

        local entries = {}
        local tags_map = {}

        for _, lang in ipairs(langs) do
            for _, file in ipairs(tag_files[lang] or {}) do
                local doc_dir = vim.fn.fnamemodify(file, ':h')

                for line in io_utils.read_file(file):gmatch('[^\n]+') do
                    if not line:match('^!_TAG_') then
                        -- Help tags file entry: <tag>\t<filename>\t<excmd>
                        local tag, filename, excmd = line:match('^([^\t]*)\t([^\t]*)\t([^\t]*)$')

                        if tag and not tags_map[tag] then
                            local file_fullpath = vim.fs.joinpath(doc_dir, filename)

                            -- Fzf entry: <tag>\t<file_fullpath>\t<cmd>\t<tag> <[filename]>
                            local entry = string.format(
                                '%s\t%s\t%s\t%s %s',
                                tag,
                                file_fullpath,
                                excmd,
                                ansi_string(tag, 'Label'),
                                ansi_string('[' .. filename .. ']', 'FzfDesc')
                            )

                            table.insert(entries, entry)
                            tags_map[tag] = true
                        end
                    end
                end
            end
        end

        return entries
    end

    local function helptags_source()
        local entries = helptags_build_entries()
        emit(entries)
    end

    fzf(spec, helptags_source)
end

function M.helptags()
    run(helptags)
end

--------------------------------------------------------------------------------
-- Commands
--------------------------------------------------------------------------------

local function commands(from_resume)
    local spec = {
        ['sink*'] = function(lines)
            local cmd = lines[1]:match('^(.-)\t')
            vim.cmd('stopinsert')
            vim.api.nvim_feedkeys(':' .. cmd, 'n', true)
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--no-multi',
            '--with-nth',
            '2',
            '--prompt',
            'Commands> ',
            '--preview',
            'echo {3..}',
            '--preview-window',
            'down,3',
            '--bind',
            make_label_bind('{1}'),
            '--bind',
            'ctrl-/:toggle-preview',
        }),
    }

    local function commands_build_entries()

        -- The structure of each entry is as follows (3 parts):
        -- <command>\t<colored_command>\t<description>
        --    |            |                  |____________ shown in preview
        --    |            |___ presented in fzf
        --    |___ used for sink

        -- 1. Process user defined commands
        local global_commands = vim.api.nvim_get_commands({})
        local buf_commands = vim.api.nvim_buf_get_commands(0, {})

        ---@param command_map table<string, table> Commands associated with their information
        ---@return string[] # A table having sorted command names
        local function get_sorted_command_names(command_map)
            local command_names = {}
            for command_name, command_info in pairs(command_map) do
                if type(command_info) == 'table' then
                    table.insert(command_names, command_name)
                end
            end
            table.sort(command_names)
            return command_names
        end

        local sorted_buffer_command_names = get_sorted_command_names(buf_commands)
        local sorted_global_command_names = get_sorted_command_names(global_commands)

        ---@param command_names string[]
        ---@param is_buffer_local? boolean
        ---@return string[]
        local function build_entries(command_names, is_buffer_local)
            local entries = {}
            if vim.tbl_isempty(command_names) then
                return entries
            end

            for _, cmd in ipairs(command_names) do
                local entry = cmd
                .. '\t'
                .. (is_buffer_local and ansi_string(cmd, 'Function') or ansi_string(cmd, 'Directory'))
                local info = is_buffer_local and buf_commands[cmd] or global_commands[cmd]
                local desc = {}
                if info.bang then
                    table.insert(desc, 'bang: true')
                end
                if info.nargs then
                    table.insert(desc, 'nargs: ' .. info.nargs)
                end
                if info.definition and info.definition ~= '' then
                    table.insert(desc, 'Definition: ' .. info.definition)
                end
                entry = entry .. '\t' .. table.concat(desc, '\\n')
                table.insert(entries, entry)
            end

            return entries
        end

        local fzf_entries = build_entries(sorted_global_command_names)
        vim.list_extend(fzf_entries, build_entries(sorted_buffer_command_names, true))

        -- 2. Process builtin commands
        local help = vim.fn.globpath(vim.o.runtimepath, 'doc/index.txt')
        if vim.uv.fs_stat(help) then
            local cmd, desc

            for line in io_utils.read_file(help):gmatch('[^\n]*\n') do
                -- Builtin command is in the line starting with `|:FOO`
                if line:match('^|:[^|]') then
                    if cmd then
                        table.insert(fzf_entries, cmd .. '\t' .. ansi_string(cmd, 'PreProc') .. '\tDescription: ' .. desc)
                    end
                    cmd, desc = line:match('^|:(%S+)|%s+%S+%s+(.*%S)')
                elseif cmd then
                    -- For desc that spans multiple lines
                    if line:match('^%s+%S') then
                        local desc_continue = line:match('^%s*(.*%S)')
                        desc = desc .. (desc_continue and ' ' .. desc_continue or '')
                    end
                    if line:match('^%s*$') then
                        break
                    end
                end
            end

            if cmd then
                table.insert(fzf_entries, cmd .. '\t' .. ansi_string(cmd, 'PreProc') .. '\tDescription: ' .. desc)
            end
        end

        return fzf_entries
    end

    local function commands_source()
        local entries = commands_build_entries()
        emit(entries)
    end

    fzf(spec, commands_source)
end

function M.commands()
    run(commands)
end

--------------------------------------------------------------------------------
-- Registers
--------------------------------------------------------------------------------

local function registers(from_resume)
    local spec = {
        ['sink*'] = function(lines)
            -- ENTER pastes the selected register at the cursor position
            local reg = lines[1]:match("%[(.-)%]")
            local ok, text = pcall(vim.fn.getreg, reg)
            if ok and #text > 0 then
                ---@diagnostic disable-next-line: param-type-mismatch
                vim.api.nvim_paste(text, false, -1)
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--read0',
            '--no-multi',
            '--prompt',
            'Registers> ',
            '--header',
            ':: ENTER (paste at cursor)',
            '--preview', -- show register content in preview
            "echo {} | sed '1s/^\\[[0-9A-Z\"-\\#\\=_/\\*\\+:\\.%]\\] //'",
            '--bind',
            make_label_bind('Register {1}'),
        }),
    }

    ---@return string[] # Fzf entries
    ---@return boolean # Is multiline or not
    local function registers_build_entries()
        local regs = { [["]], "-", "#", "=", "_", "/", "*", "+", ":", ".", "%" }
        -- Numbered registers
        for i = 0, 9 do
            table.insert(regs, tostring(i))
        end
        -- Named registers
        for i = 65, 90 do
            table.insert(regs, string.char(i))
        end

        local function escape_special(text)
            local gsub_map = {
                ['\3']  = '^C', -- <C-c>
                ['\27'] = '^[', -- <Esc>
                ['\18'] = '^R', -- <C-r>
            }
            for k, v in pairs(gsub_map) do
                text = text:gsub(k, ansi_string(v, 'PreProc')):gsub('\n$', '')
            end
            return text
        end

        -- Entry: <[register]> <text>
        local entries = {}
        for _, r in ipairs(regs) do
            local _, text = pcall(vim.fn.getreg, r)
            text = escape_special(text)
            if text and #text > 0 then
                table.insert(
                    entries,
                    string.format('[%s] %s\0', ansi_string(r, 'FzfLnum'), text)
                )
            end
        end

        return entries, true
    end

    local function registers_source()
        local entries = registers_build_entries()
        emit(entries, true)
    end

    fzf(spec, registers_source)
end

function M.registers()
    run(registers)
end

--------------------------------------------------------------------------------
-- Zoxide
--------------------------------------------------------------------------------

local function zoxide(from_resume)
    local preview_cmd
    if vim.fn.executable('eza') == 1 then
        preview_cmd = 'eza -la --color=always --icons -g --group-directories-first {2}'
    else
        preview_cmd = 'gls -hFNla --color=always --group-directories-first --hyperlink=auto {2}'
    end
    local spec = {
        ['sink*'] = function(lines)
            -- ENTER will cd to the selected directory
            local cwd = lines[1]:match('[^\t]+$')
            if vim.uv.fs_stat(cwd) then
                -- Change the global working directory to the selected directory
                vim.cmd('cd ' .. vim.fn.fnameescape(cwd))
                notify.info('[FZF] CWD is changed to ' .. cwd)
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--nth',
            '2',
            '--no-multi',
            '--delimiter',
            '\t',
            '--tiebreak',
            'end,index',
            '--prompt',
            'Zoxide> ',
            '--header',
            ':: ENTER (cd to the dir)\n' .. string.format('%8s\t%s', 'score', 'directory'),
            '--preview',
            preview_cmd,
            '--bind',
            make_label_bind('{2}'),
        }),
    }

    local function zoxide_source(session_id)
        vim.system({
            'zoxide', 'query', '--list', '--score',
        }, { text = true }, function(obj)
            vim.schedule(function()
                if not is_active_session(session_id) then
                    return
                end

                if obj.code ~= 0 then
                    notify_system_error(obj.stderr, obj.stdout)
                    emit({})
                    return
                end

                local entries = {}

                for line in (obj.stdout or ''):gmatch('[^\n]+') do
                    local score, dir = line:match('(%d+%.%d+)%s+(.-)$')

                    if score and dir then
                        -- Entry: <score>\t<directory>
                        entries[#entries + 1] = string.format('%8s\t%s', score, dir)
                    end
                end

                emit(entries)
            end)
        end)
    end

    fzf(spec, zoxide_source)
end

function M.zoxide()
    run(zoxide)
end

--------------------------------------------------------------------------------
-- Find entries in quickfix and location list
--------------------------------------------------------------------------------

local qf_type_hl = {
    E = 'DiagnosticError',
    W = 'DiagnosticWarn',
    I = 'DiagnosticInfo',
    H = 'DiagnosticHint',
}
local ansi_lnum_len = #ansi_string('', 'QuickfixLnum')
local ansi_col_len = #ansi_string('', 'QuickfixCol')
local qf_line_fmt = '%s |%' .. (tostring(5) + ansi_lnum_len) .. 's:%-' .. (tostring(3) + ansi_col_len) .. 's|%s %s'

---Construct the line shown in fzf quickfix finder. It has the same style as the line in quickfix.
---<filename> |<lnum>:<col>| <type> <text>
---@param item table
---@param files_by_bufnr table
local function build_qf_fzf_line(item, files_by_bufnr)
    item = qf.normalize_item(item, files_by_bufnr)
    local type = item.type
    local text = item.text
    local type_hl = qf_type_hl[type]

    if type_hl then
        type = ansi_string(type, type_hl)
        text = ansi_string(text, type_hl)
    end

    local fzf_line = qf_line_fmt:format(
        ansi_string(item.filename, 'QuickfixFilename'),
        ansi_string(tostring(item.lnum), 'QuickfixLnum'),
        ansi_string(tostring(item.col), 'QuickfixCol'),
        type == '' and '' or ' ' .. type,
        text
    )

    return fzf_line, item.bufname
end

---@param win_local boolean true for location list and false for quickfix
local function qf_items_fzf(win_local, from_resume)
    local what = { items = 0, title = 0 }
    local list
    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]
            if key == 'ctrl-q' or key == 'ctrl-l' or key == 'ctrl-r' then
                -- CTRL-Q: send to a new quickfix
                -- CTRL-L: send to a new location list
                -- CTRL-R: refine the current quickfix with selections
                local new_qf_items = {}
                for i = 2, #lines do
                    local idx = tonumber(string.match(lines[i], '^%d+'))
                    table.insert(new_qf_items, list.items[idx])
                end
                local new_what = { title = list.title, items = new_qf_items }
                if key == 'ctrl-q' then
                    setqflist(new_what)
                elseif key == 'ctrl-l' then
                    setqflist(new_what, true)
                else
                    if win_local then
                        setqflist(new_what, true, 'u')
                    else
                        setqflist(new_what, false, 'u')
                    end
                end
            elseif key == 'enter' and #lines == 2 then
                -- ENTER with a single selection: display the error
                local nr = string.match(lines[2], '^%d+')
                vim.cmd('hide ' .. nr .. (win_local and 'll' or 'cc'))
            else
                -- ENTER/CTRL-X/CTRL-V/CTRL-T with multiple selections
                local action = open_file_keymaps[key]

                for i = 2, #lines do
                    local idx = tonumber(string.match(lines[i], '^%d+'))
                    local item = list.items[idx]
                    local bufnr = item.bufnr

                    if bufnr <= 0 or not vim.api.nvim_buf_is_valid(bufnr) then
                        notify.warn('[FZF] Selected quickfix item has no file')
                        goto continue
                    end

                    if action ~= 'edit' then
                        vim.cmd(action)
                    end

                    vim.cmd('hide buffer ' .. bufnr)

                    local lnum = item.lnum or 0
                    if lnum > 0 then
                        local col = math.max((item.col or 1) - 1, 0)
                        vim.api.nvim_win_set_cursor(0, { lnum, col })
                        vim.cmd('normal! zvzz')
                    end

                    ::continue::
                end
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--prompt',
            (win_local and 'Location List' or 'Quickfix List') .. '> ',
            '--header',
            ':: ENTER (display the error), CTRL-R (refine the current ' .. (win_local and 'loclist' or 'quickfix') .. ')\n:: CTRL-Q (send to quickfix), CTRL-L (send to loclist)',
            '--with-nth',
            '7..',
            '--expect',
            expect_keys({
                extra = { 'ctrl-q', 'ctrl-l', 'ctrl-r' },
                include_defaults = true
            }),
            '--preview',
            bat_prefix .. ' --highlight-line {3} -- {2}',
            '--preview-window',
            '+{3}-/2,down,45%',
            '--bind',
            make_label_bind(tildefy_home_expr('{2}') .. ':{3}:{4}: \\[{5}\\] {6}'),
            '--bind',
            'ctrl-/:change-preview-window(right,60%|hidden|)',
        }),
    }

    local function qf_items_build_entries()
        local entries = {}
        local files_by_bufnr = {}
        list = win_local and vim.fn.getloclist(0, what) or vim.fn.getqflist(what)
        for _, item in ipairs(list.items) do
            local fzf_line, bufname = build_qf_fzf_line(item, files_by_bufnr)
            -- The formatted entries will be fed to fzf.
            -- Each entry is like "index bufname lnum path/to/the/file:134:20 [E] error"
            -- The first three parts are used for fzf itself and won't be presented in fzf window.
            -- * index: display the error by :[nr]cc!
            -- * bufname and lnum: fzf preview
            entries[#entries + 1] = table.concat({
                #entries + 1,
                bufname,
                item.lnum,
                item.col,
                item.type,
                item.text,
                fzf_line,
            }, '\t')
        end
        return entries
    end

    local function qf_items_source()
        local entries = qf_items_build_entries()
        emit(entries)
    end

    fzf(spec, qf_items_source)
end

local function quickfix_list_items(from_resume)
    qf_items_fzf(false, from_resume)
end

local function location_list_items(from_resume)
    qf_items_fzf(true, from_resume)
end

-- Items in quickfix list
function M.quickfix_list_items()
    run(quickfix_list_items)
end

-- Items in location list
function M.location_list_items()
    run(location_list_items)
end

--------------------------------------------------------------------------------
-- Quickfix list history and location list history
--------------------------------------------------------------------------------

-- Show list history in fzf with preview support
-- Dump the errors in each list into a separate temp file, and cat this file to preview the list.
---@param win_local boolean Whether it's a window-local location list or quickfix list
local function qf_history_fzf(win_local, from_resume)
    local hist_cmd = win_local and 'lhistory' or 'chistory'
    local open_cmd = win_local and 'lopen' or 'copen'
    local prompt = win_local and 'Location List History' or 'Quickfix List History'

    clear_qf_history_tempfiles()
    local tempfile_prefix = vim.fn.tempname()

    local spec = {
        ['sink*'] = function(lines)
            local list_nr = string.match(lines[1], '^(%d+)\t')
            vim.cmd('silent! ' .. list_nr .. hist_cmd)
            vim.cmd(open_cmd)
        end,
        placeholder = '',
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '3..',
            '--no-multi',
            '--prompt',
            prompt.. '> ',
            '--header',
            ':: ENTER (switch to selected list)',
            '--preview-window',
            'down,45%',
            -- To preview the list, we dump all errors in the list to a temporary file and cat this
            -- file.
            '--preview',
            'cat {2}',
            '--bind',
            make_label_bind('{3..}'),
            '--bind',
            'ctrl-/:change-preview-window(right,60%|hidden|)',
        }),
    }

    ---@param session_id integer
    ---@param callback fun(entries: string[])
    local function qf_history_build_entries(session_id, callback)
        local current_list_nr = win_local and vim.fn.getloclist(0, { nr = 0 }).nr or vim.fn.getqflist({ nr = 0 }).nr
        local entries = {}
        local preview_files = {}

        local files_by_bufnr = {}

        for i = 1, 10 do
            local what = { nr = i, id = 0, title = true, items = true, size = true }
            local list = win_local and vim.fn.getloclist(0, what) or vim.fn.getqflist(what)
            if list.id == 0 then
                break
            end

            -- Build the temporary file name: prefix-rockyz-id for quickfix; prefix-rockyz-id-winid
            -- for loclist
            local preview_filepath = tempfile_prefix .. '-rockyz-' .. list.id
            if win_local then
                preview_filepath = preview_filepath .. '-' .. vim.api.nvim_get_current_win()
            end
            qf_history_tempfile_paths[preview_filepath] = true

            -- Entry: <list_nr>\t<preview_filepath>\t<[list_nr]> <size> items    <title>
            -- {3..} will be presented.
            -- {1} <list_nr> is used to switch to the selected quickfix/location list.
            -- {2} <preview_filepath> is used by cat in the fzf preview.
            local entry = i .. '\t' .. preview_filepath .. '\t[' .. i .. '] ' .. list.size .. ' items    ' .. list.title
            if list.nr == current_list_nr then
                entry = entry .. ' ' .. icons.caret.left
            end
            table.insert(entries, entry)

            -- Write errors in the list into the temporary file for previewing
            local preview_lines = {}

            for _, item in ipairs(list.items) do
                if item == nil then
                    break
                end
                local str = build_qf_fzf_line(item, files_by_bufnr)
                preview_lines[#preview_lines + 1] = str
            end

            table.insert(preview_files, {
                filepath = preview_filepath,
                contents = table.concat(preview_lines, '\n'),
            })
        end

        local pending_writes = #preview_files
        if pending_writes == 0 then
            callback(entries)
            return
        end

        for _, preview_file in ipairs(preview_files) do
            io_utils.write_file_async(preview_file.filepath, preview_file.contents, function()
                if not is_active_session(session_id) then
                    vim.uv.fs_unlink(preview_file.filepath)
                    qf_history_tempfile_paths[preview_file.filepath] = nil
                end

                pending_writes = pending_writes - 1
                if pending_writes == 0 then
                    callback(entries)
                end
            end)
        end
    end

    local function qf_history_source(session_id)
        qf_history_build_entries(session_id, function(entries)
            if is_active_session(session_id) then
                emit(entries)
            end
        end)
    end

    fzf(spec, qf_history_source)
end

local function quickfix_list_history(from_resume)
    qf_history_fzf(false, from_resume)
end

local function location_list_history(from_resume)
    qf_history_fzf(true, from_resume)
end

-- List all the quickfix lists and switch to the selected one
function M.quickfix_list_history()
    run(quickfix_list_history)
end

-- List all the location lists for the current window and switch to the selected one
function M.location_list_history()
    run(location_list_history)
end

--------------------------------------------------------------------------------
-- Grep
--------------------------------------------------------------------------------

-- Live grep
-- It has two modes (ALT-M for switching between each other)
-- * RG mode (fzf will be just an interactive interface for RG)
-- * FZF mode (fzf will be the fuzzy finder for the current results of RG)

-- Each grep entry: <filename><delimiter><lnum><delimiter><col><delimiter><text>
-- Capture the first three fields and preserve the remaining text, which may contain the delimiter
local grep_entry_pattern = '^' .. ('([^' .. grep_delimiter .. ']*)' .. grep_delimiter):rep(3) .. '(.*)$'

local function parse_grep_entry(line)
    local filename, lnum, col, text = line:match(grep_entry_pattern)
    lnum, col = tonumber(lnum), tonumber(col)
    if not filename or filename == '' or not lnum or not col then
        return
    end
    return filename, lnum, col, text
end

---Send selections in grep to quickfix or location list
---@param lines string[] lines[1] is the key, lines[2] is the quickfix title and lines[3..] are selected entries
---@param is_loclist? boolean Whether to send entries to the location list
local function grep_send_to_qf(lines, is_loclist)
    local qf_items = {}

    for i = 3, #lines do
        local filename, lnum, col, text = parse_grep_entry(lines[i])
        if filename then
            -- We don't need to set the bufnr for the qf item, setqflist will get the bufnr based on
            -- the filename.
            table.insert(qf_items, {
                filename = filename,
                lnum = lnum,
                col = col,
                text = text,
            })
        end
    end

    table.sort(qf_items, function(a, b)
        if a.filename == b.filename then
            if a.lnum == b.lnum then
                return math.max(0, a.col) < math.max(0, b.col)
            else
                return math.max(0, a.lnum) < math.max(0, b.lnum)
            end
        else
            return a.filename < b.filename
        end
    end)

    local title = lines[2]
    local what = { nr = '$', title = title, items = qf_items }

    if is_loclist then
        setqflist(what, true)
    else
        setqflist(what, false)
    end
end

---sink* for live grep
---ENTER/CTRL-X/CTRL-V/CTRL-T to open files and set cursor position
---CTRL-Q/CTRL-L to send selections to quickfix or location list
---@param lines string[] lines[1] is the key. For CTRL-Q/CTRL-L, lines[2] is the quickfix title and
---lines[3..] are selected entries. For other keys, lines[2..] are selected entries
local function grep_sink(lines)
    local key = lines[1]
    if key == 'ctrl-q' then
        grep_send_to_qf(lines)
    elseif key == 'ctrl-l' then
        grep_send_to_qf(lines, true)
    else
        for i = 2, #lines do
            local filename, lnum, col = parse_grep_entry(lines[i])
            if filename then
                local cmd = open_file_keymaps[key] or 'edit'
                vim.cmd(cmd .. ' ' .. vim.fn.fnameescape(filename))
                vim.api.nvim_win_set_cursor(0, { lnum, col - 1 })
            end
        end
    end
end

---Reconstruct the resume state from the active and inactive queries
---@param swapfile string
---@param query string The final query of the active mode
local function save_live_grep_state(swapfile, query)
    if live_grep_swapfile ~= swapfile then
        return
    end

    local inactive_query, inactive_mode =
        io_utils.read_file(swapfile):match('^(.-)\n(%u+)\n$')

    clear_live_grep_swapfile(swapfile)

    if not inactive_query or (inactive_mode ~= 'RG' and inactive_mode ~= 'FZF') then
        notify.warn('[FZF] Invalid Live Grep swap file')
        return
    end

    -- The active mode is the opposite of the mode stored in the swap file
    if inactive_mode == 'RG' then
        live_grep_state.rg_query = inactive_query
        live_grep_state.fzf_query = query
        live_grep_state.mode = 'FZF'
    else
        live_grep_state.rg_query = query
        live_grep_state.fzf_query = inactive_query
        live_grep_state.mode = 'RG'
    end
end

---Generate the quickfix title after both queries have been cached
---@param prompt string
---@return fun(lines: string[])
local function make_live_grep_sink(prompt)
    return function(lines)
        if lines[1] == 'ctrl-q' or lines[1] == 'ctrl-l' then
            local rg_query = live_grep_state.rg_query
            local fzf_query = live_grep_state.fzf_query

            local title = prompt
                .. ': Rg Query ' .. (rg_query == '' and '[empty]' or rg_query)
                .. ' | Fzf Query ' .. (fzf_query == '' and '[empty]' or fzf_query)

            table.insert(lines, 2, title)
        end

        grep_sink(lines)
    end
end

---Launch a live grep finder with RG and FZF search modes
---@param rg string The rg command
---@param path string File or directory for rg to search
---@param prompt string Fzf prompt string
---@param from_resume? boolean Whether the finder is called from fzf resume
---@param extra_opts? string[] Extra fzf options
local function launch_live_grep(rg, path, prompt, from_resume, extra_opts)
    extra_opts = extra_opts or {}
    local escaped_path = path == '' and '' or shellescape(path)

    if not from_resume then
        live_grep_state = {
            mode = 'RG',
            rg_query = '',
            fzf_query = '',
        }
    end

    local mode = live_grep_state.mode
    local is_fzf_mode = mode == 'FZF'
    local rg_query = live_grep_state.rg_query
    local initial_query = is_fzf_mode and live_grep_state.fzf_query or rg_query

    -- The swap file contains two lines: the inactive query and its mode
    -- The active query is held by fzf itself
    local inactive_query = is_fzf_mode and rg_query or live_grep_state.fzf_query
    local inactive_mode = is_fzf_mode and 'RG' or 'FZF'

    if live_grep_swapfile then
        clear_live_grep_swapfile(live_grep_swapfile)
    end

    local swapfile = vim.fn.tempname()
    live_grep_swapfile = swapfile
    io_utils.write_file(swapfile, inactive_query .. '\n' .. inactive_mode .. '\n')

    local escaped_swapfile = shellescape(swapfile)

    -- Swap the active query with the inactive query stored in the swap file.
    -- The old active query and its mode become the new inactive state.
    local function make_swap_query_action(old_mode)
        return 'transform-query(IFS= read -r query < ' .. escaped_swapfile
            .. '; printf "%s\\n%s\\n" "$FZF_QUERY" ' .. old_mode .. ' > ' .. escaped_swapfile
            .. '; printf "%s\\n" "$query")'
    end

    local to_fzf_actions = 'unbind(change)+change-prompt(' .. prompt .. ' [FZF]> )+enable-search+'
        .. make_swap_query_action('RG')

    local to_rg_actions = 'change-prompt(' .. prompt .. ' [RG]> )+disable-search+'
        .. make_swap_query_action('FZF')
        .. '+reload(' .. rg .. ' \\{q} ' .. escaped_path .. ' || true)+rebind(change)'

    local toggle_bind = 'alt-m:transform:if [[ $FZF_PROMPT == *" [FZF]> " ]]; then printf "%s\\n" '
        .. shellescape(to_rg_actions) .. '; else printf "%s\\n" ' .. shellescape(to_fzf_actions) .. '; fi'

    local opts = get_fzf_opts(false, {
        '--prompt',
        string.format('%s [%s]> ', prompt, mode),
        '--query',
        initial_query,
        '--bind',
        'change:reload:' .. rg .. ' {q} ' .. escaped_path .. ' || true',
        -- Save the active query before switching modes and restore the previously saved query of
        -- the target mode
        '--bind',
        toggle_bind,
        '--bind',
        make_label_bind(tildefy_home_expr('{1}') .. ':{2}:{3}'),
        '--delimiter',
        grep_delimiter,
        '--with-nth',
        '{1}:{2}:{3}:{4..}',
        '--header',
        ':: ALT-M (toggle FZF mode and RG mode), CTRL-Q (send to quickfix), CTRL-L (send to loclist)',
        '--expect',
        expect_keys({
            extra = { 'ctrl-q', 'ctrl-l' },
        }),
        '--bind',
        'ctrl-/:change-preview-window(right,60%|hidden|)',
        '--preview-window',
        '+{2}-/2,down,45%',
        '--preview',
        bat_prefix .. ' --highlight-line {2} -- {1}',
    })

    if is_fzf_mode then
        vim.list_extend(opts, {
            '--bind',
            'start:unbind(change)',
        })
    else
        table.insert(opts, '--disabled')
    end

    local spec = {
        ['sink*'] = make_live_grep_sink(prompt),
        options = vim.list_extend(opts, extra_opts),
        exit = function(code)
            -- On abnormal termination, fzf skips the sink.
            -- Discard the swap file since no final query is available.
            if code >= 2 then
                clear_live_grep_swapfile(swapfile)
            end
        end,
    }

    -- Generate the initial RG results directly from the cached RG query
    local source = rg .. ' ' .. shellescape(rg_query) .. ' ' .. escaped_path .. ' || true'

    fzf(spec, source, {
        save_query = function(query)
            save_live_grep_state(swapfile, query)
        end,
    })
end

-- Live grep
local function live_grep(from_resume)
    local rg_cmd = rg_prefix .. ' --'
    launch_live_grep(rg_cmd, '', 'Live Grep', from_resume)
end

function M.live_grep()
    run(live_grep)
end

-- Live grep in Neovim config
local function live_grep_nvim_config(from_resume)
    local rg_cmd = rg_prefix .. ' --glob=!minpac --'
    local path = vim.env.HOME .. '/.config/nvim'
    launch_live_grep(rg_cmd, path, 'Nvim Config [LGrep]', from_resume)
end

function M.live_grep_nvim_config()
    run(live_grep_nvim_config)
end

-- Live grep for current buffer
local function live_grep_current_buffer(from_resume)
    local rg_cmd = rg_prefix .. ' --'
    local filename = vim.api.nvim_buf_get_name(0)

    if #filename == 0 or not vim.uv.fs_stat(filename) then
        notify.warn('[FZF] Current buffer should be valid')
        return
    end

    launch_live_grep(rg_cmd, filename, 'Buffer [LGrep]', from_resume, {
        '--with-nth',
        '{2}:{3}:{4..}',
        '--header',
        ':: Current Buf: ' .. vim.fn.expand('%:~:.'),
    })
end

function M.live_grep_current_buffer()
    run(live_grep_current_buffer)
end

-- Search the working directory for the current word or visual selection

local cached_grep_word_rg_query = '' -- cache rg query for fzf resume

local function grep_current_word(from_resume)
    local mode = vim.fn.mode()
    local rg_query

    if from_resume then
        rg_query = cached_grep_word_rg_query
    elseif mode == 'v' or mode == 'V' or mode == '\22' then
        local saved_reg = vim.fn.getreginfo('v')
        local saved_unnamed = vim.fn.getreginfo('"')
        vim.cmd([[noautocmd sil norm "vy]])
        rg_query = table.concat(vim.fn.getreg('v', 1, true), '\n')
        vim.fn.setreg('v', saved_reg)
        vim.fn.setreg('"', saved_unnamed)
    else
        rg_query = vim.fn.expand('<cword>')
    end

    cached_grep_word_rg_query = rg_query

    local spec = {
        ['sink*'] = function(lines, fzf_query)
            local key = lines[1]
            if key == 'ctrl-q' or key == 'ctrl-l' then
                local title = 'Word Grep: [Word/Selection] '
                .. (rg_query == '' and '[empty]' or rg_query)
                .. ', [Fzf Query] ' .. fzf_query
                table.insert(lines, 2, title)
            end
            grep_sink(lines)
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            grep_delimiter,
            '--with-nth',
            '{1}:{2}:{3}:{4..}',
            '--prompt',
            'Word [Grep]> ',
            '--preview-window',
            '+{2}-/2,down,45%',
            '--preview',
            bat_prefix .. ' --highlight-line {2} -- {1}',
            '--header',
            ':: Word/Selection: ' .. ansi_string(rg_query, 'FzfRgQuery'),
            '--expect',
            expect_keys({
                extra = { 'ctrl-q', 'ctrl-l' },
            }),
            '--bind',
            make_label_bind('{1}:{2}:{3}'),
            '--bind',
            'ctrl-/:change-preview-window(right,60%|hidden|)',
        }),
    }

    local escaped_query = vim.fn.escape(rg_query, '.*+?()[]{}\\|^$')
    local rg_cmd = rg_prefix .. ' -- ' .. vim.fn['fzf#shellescape'](escaped_query) .. ' || true'

    fzf(spec, rg_cmd)
end

function M.grep_current_word()
    run(grep_current_word)
end

--------------------------------------------------------------------------------
-- LSP
--------------------------------------------------------------------------------

-- Each fzf entry consists of 6 parts: index, offset_encoding, filename, lnum, col, fzf_line.
--
-- Only fzf_line will be presented in fzf. index is used to fetch the corresponding qf items from
-- the selected fzf entries. offset_encoding is used for jumping to the location. filename, lnum and
-- col are used for fzf preview and border label.
--
-- The `index` represents the position of the current entry among all entries. The order of all fzf
-- entries is consistent with the order of all quickfix items. When selecting certain entries in fzf
-- and wanting to send them to quickfix, their corresponding quickfix items can be retrieved using
-- their indices.

--------------------------------------------------------------------------------
-- LSP document symbols and workspace symbols
--------------------------------------------------------------------------------

-- Convert symbols to fzf entries and quickfix items
-- Reference: the source code of vim.lsp.util.symbols_to_items
-- (https://github.com/neovim/neovim/blob/master/runtime/lua/vim/lsp/util.lua)
local function symbols_to_entries_and_items(symbols, ctx, guide_prev, all_entries, all_items)
    if not symbols or symbols == vim.NIL then
        return
    end

    local client = vim.lsp.get_client_by_id(ctx.client_id)
    if not client then
        return
    end

    -- Tree guide symbols
    local guide_vert = icons.tree.vertical
    local guide_mid = icons.tree.middle
    local guide_last = icons.tree.last

    local client_name = client.name
    local colored_client_name = ansi_string(client_name, 'FzfDesc')
    local offset_encoding = client.offset_encoding
    local bufnr = ctx.bufnr

    ---Cache file information by URI to avoid repeated URI conversions, buffer lookups, and filename
    ---formatting when multiple symbols share the same file.
    ---The cache is shared by both passes: collecting rows and constructing entries.
    ---@type table<string, { bufnr: integer, filename: string, display: string }>
    local files_by_uri = {}

    local function resolve_symbol_position(symbol)
        if symbol.location then
            if symbol.location.range then
                local uri = symbol.location.uri
                local info = files_by_uri[uri]

                if not info then
                    local filename = vim.uri.to_fname(uri)
                    local devicon = ansi_devicon(filename)

                    info = {
                        bufnr = vim.uri.to_buf(uri),
                        filename = filename,
                        display = (devicon == '' and '' or devicon .. ' ')
                            .. ansi_string(vim.fn.fnamemodify(filename, ':~:.'), 'FzfFilename'),
                    }

                    files_by_uri[uri] = info
                end

                return info.bufnr, symbol.location.range
            end
        elseif symbol.selectionRange then
            return bufnr, symbol.selectionRange
        end
    end

    -- Collect the required line numbers for each buffer
    local rows_by_bufnr = {}

    local function collect_rows(_symbols)
        for _, symbol in ipairs(_symbols) do
            local position_bufnr, range = resolve_symbol_position(symbol)

            if range then
                local rows = rows_by_bufnr[position_bufnr] or {}
                rows_by_bufnr[position_bufnr] = rows

                if range.start.character > 0 then
                    rows[range.start.line] = true
                end

                if range['end'].character > 0 then
                    rows[range['end'].line] = true
                end
            end

            if symbol.children then
                collect_rows(symbol.children)
            end
        end
    end

    collect_rows(symbols)

    -- Read the required lines from each buffer only once
    local lines_by_bufnr = {}

    for position_bufnr, rows in pairs(rows_by_bufnr) do
        if next(rows) then
            lines_by_bufnr[position_bufnr] = api.get_lines(position_bufnr, vim.tbl_keys(rows))
        end
    end

    -- For document symbols, this function will be called recursively if the symbol has children
    local function append_entries_and_items(_symbols, _guide_prev)
        for i, symbol in ipairs(_symbols) do

            local position_bufnr, range = resolve_symbol_position(symbol)

            if range then
                local info = symbol.location and files_by_uri[symbol.location.uri]
                local filename = info and info.filename or vim.api.nvim_buf_get_name(bufnr)

                local kind = vim.lsp.protocol.SymbolKind[symbol.kind] or 'Unknown'
                local icon = icons.symbol_kinds[kind]
                local colored_icon_kind = ansi_string(icon .. ' ' .. kind, 'SymbolKind' .. kind)

                local row = range['start'].line
                local end_row = range['end'].line

                local lnum = row + 1
                local end_lnum = end_row + 1

                local col = range['start'].character
                if col > 0 then
                    local line = lines_by_bufnr[position_bufnr][row]
                    col = vim.str_byteindex(line, offset_encoding, col, false)
                end
                col = col + 1

                local end_col = range['end'].character
                if end_col > 0 then
                    local end_line = lines_by_bufnr[position_bufnr][end_row]
                    end_col = vim.str_byteindex(end_line, offset_encoding, end_col, false)
                end
                end_col = end_col + 1

                local fzf_line

                if symbol.location then
                    -- Workspace symbols
                    local part1 = '[' .. colored_icon_kind .. '] ' .. symbol.name .. ' ' .. colored_client_name
                    local part1_no_color = '[' .. icon .. ' ' .. kind .. '] ' .. symbol.name .. client_name
                    fzf_line = string.format(
                        '%s %s%s:%s:%s',
                        part1,
                        string.rep(' ', 70 - #part1_no_color), -- add spaces for alignment
                        info.display,
                        ansi_string(tostring(lnum), 'FzfLnum'),
                        ansi_string(tostring(col), 'FzfCol')
                    )
                else
                    -- Document symbols
                    local guide = ''
                    if _guide_prev ~= '' then
                        guide = _guide_prev .. (i == #_symbols and guide_last or guide_mid)
                    end
                    fzf_line = guide .. '[' .. colored_icon_kind .. '] ' .. symbol.name .. ' ' .. colored_client_name
                end

                local qf_text = '[' .. icon .. ' ' .. kind .. '] ' .. symbol.name .. ' (' .. client_name .. ')'

                all_entries[#all_entries + 1] = table.concat({
                    #all_entries + 1,
                    offset_encoding,
                    filename,
                    lnum,
                    col,
                    fzf_line,
                }, '\t')

                all_items[#all_items + 1] = {
                    filename = filename,
                    lnum = lnum,
                    end_lnum = end_lnum,
                    col = col,
                    end_col = end_col,
                    text = qf_text,
                    user_data = symbol.location,
                }
            end

            -- Recursive traverse child symbols if there are any (only available for document
            -- symbols)
            if symbol.children then
                append_entries_and_items(symbol.children, _guide_prev .. (i == #_symbols and '  ' or guide_vert))
            end
        end
    end

    append_entries_and_items(symbols, guide_prev)
end

---Send request document symbols or workspace symbols and then execute fzf
---@param method string
---@param params table
---@param title string The title for quickfix list and fzf prompt
---@param symbol_query string|nil The query for requesting workspace symbols. It will be nil for
---document symbol request
---@param from_resume boolean? Whether it is called from fzf resume or not
local function lsp_symbols(method, params, title, symbol_query, from_resume)
    local bufnr = vim.api.nvim_get_current_buf()
    local request_changedtick = vim.api.nvim_buf_get_changedtick(bufnr)

    local clients = vim.lsp.get_clients({ method = method, bufnr = bufnr })
    if not next(clients) then
        notify.warn(string.format('[FZF] No active clients supporting %s method', method))
        return
    end

    local all_entries = {} -- fzf entries
    local all_items = {} -- quickfix items

    local fzf_header = ':: CTRL-Q (send to quickfix), CTRL-L (send to loclist)'
    local fzf_preview_window = '+{4}-/2'
    if symbol_query then
        fzf_header = ':: Query: ' .. (symbol_query == '' and '[empty]' or ansi_string(symbol_query, 'FzfRgQuery')) .. '\n' .. fzf_header
        fzf_preview_window = fzf_preview_window .. ',down,45%'
    end

    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]
            if key == 'ctrl-q' or key == 'ctrl-l' then
                -- CTRL-Q: send to quickfix; CTRL-L: send to location list
                local loclist = key == 'ctrl-l'
                local qf_items = {}
                for i = 2, #lines do
                    local idx = tonumber(lines[i]:match('^(%d+)\t'))
                    table.insert(qf_items, all_items[idx])
                end
                local what = { title = title, items = qf_items }
                if loclist then
                    setqflist(what, true)
                else
                    setqflist(what)
                end
            else
                -- ENTER/CTRL-X/CTRL-V/CTRL-T with multiple selections
                local action = open_file_keymaps[key]
                for i = 2, #lines do
                    if action ~= 'edit' then
                        vim.cmd(action)
                    end
                    local idx = tonumber(lines[i]:match('^(%d+)\t'))
                    local item = all_items[idx]
                    local offset_encoding = lines[i]:match('^%d+\t([^\t]+)\t')
                    if symbol_query then
                        -- For workspace symbol
                        vim.lsp.util.show_document(item.user_data, offset_encoding)
                    else
                        -- For document symbol
                        vim.cmd("normal! m'") -- save position to jumplist
                        vim.api.nvim_win_set_cursor(0, { item.lnum, item.col - 1 })
                        vim.cmd('normal! zvzz')
                    end
                end
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '6..',
            '--prompt',
            title .. '> ',
            '--header',
            fzf_header,
            '--expect',
            expect_keys({
                extra = { 'ctrl-q', 'ctrl-l' },
                include_defaults = true,
            }),
            '--preview',
            bat_prefix .. ' --highlight-line {4} -- {3}',
            '--preview-window',
            fzf_preview_window,
            '--bind',
            make_label_bind(tildefy_home_expr('{3}:{4}:{5}')),
            '--bind',
            'ctrl-/:change-preview-window(right,60%|hidden|)',
        }),
    }

    local function lsp_symbols_source(session_id)
        local remaining = #clients
        local discarded_stale_response = false

        local function finish()
            remaining = remaining - 1
            if remaining == 0 then
                if next(all_entries) == nil and not discarded_stale_response then
                    notify.warn('[FZF LSP] No Available Results!')
                end
                emit(all_entries)
            end
        end

        for _, client in ipairs(clients) do
            local sent = client:request(method, params, function(_, result, ctx)
                if not is_active_session(session_id) then
                    return
                end

                -- Document symbols are tied to the requested buffer contents. Workspace symbols are
                -- queried from the server's workspace index, so a change in the current buffer
                -- alone does not invalidate them.
                if
                    symbol_query == nil
                    and (
                        not vim.api.nvim_buf_is_valid(bufnr)
                        or vim.api.nvim_buf_get_changedtick(bufnr) ~= request_changedtick
                    )
                then
                    discarded_stale_response = true
                    finish()
                    return
                end

                symbols_to_entries_and_items(result, ctx, '', all_entries, all_items)
                finish()
            end, bufnr)

            if not sent and is_active_session(session_id) then
                finish()
            end
        end
    end

    fzf(spec, lsp_symbols_source)
end

-- LSP document symbols
function M.lsp_document_symbol()
    run(function(from_resume)
        local params = { textDocument = vim.lsp.util.make_text_document_params() }
        lsp_symbols('textDocument/documentSymbol', params, 'LSP Document Symbols', nil, from_resume)
    end)
end

-- LSP workspace symbols
function M.lsp_workspace_symbol()
    local symbol_query = vim.fn.input('Query: ')

    run(function(from_resume)
        local params = { query = symbol_query }
        lsp_symbols('workspace/symbol', params, 'LSP Workspace Symbols', symbol_query, from_resume)
    end)
end

--------------------------------------------------------------------------------
-- LSP definitions, references, implementations, declarations, type definitions
--------------------------------------------------------------------------------

-- Convert lsp.Location[] to fzf entries and quickfix items
local function locations_to_entries_and_items(locations, ctx, all_entries, all_items)
    if not locations or locations == vim.NIL then
        return
    end

    -- Some LSP methods, e.g. textDocument/definition, can return a single Location, but
    -- locations_to_items() expects a list.
    if locations.uri then
        locations = { locations }
    end

    local client = vim.lsp.get_client_by_id(ctx.client_id)
    if not client then
        return
    end

    local items = vim.lsp.util.locations_to_items(locations, client.offset_encoding)
    vim.list_extend(all_items, items)

    ---Cache formatted filenames to avoid repeated devicon lookups and path formatting when multiple
    ---locations refer to the same file.
    ---@type table<string, string>
    local display_by_filename = {}

    -- Construct fzf entries
    for _, item in ipairs(items) do
        local filename = item.filename
        ---@cast filename string
        local lnum = item.lnum
        local col = item.col

        local display = display_by_filename[filename]

        if not display then
            local icon = ansi_devicon(filename)
            display = (icon == '' and '' or icon .. ' ')
                .. ansi_string(vim.fn.fnamemodify(filename, ':~:.'), 'FzfFilename')
            display_by_filename[filename] = display
        end

        local fzf_line = display
            .. ':' .. ansi_string(tostring(lnum), 'FzfLnum')
            .. ':' .. ansi_string(tostring(col), 'FzfCol')
            .. ': ' .. item.text

        local entry = table.concat({
            #all_entries + 1,
            client.offset_encoding,
            filename,
            lnum,
            col,
            fzf_line,
        }, '\t')
        table.insert(all_entries, entry)
    end
end

---@param method string
---@param title string
---@param from_resume? boolean Whether it is called from fzf resume or not
local function lsp_locations(method, title, from_resume)
    local bufnr = vim.api.nvim_get_current_buf()
    local request_changedtick = vim.api.nvim_buf_get_changedtick(bufnr)

    local clients = vim.lsp.get_clients({ method = method, bufnr = bufnr })
    if not next(clients) then
        notify.warn(string.format('[FZF] No active clients supporting %s method', method))
        return
    end

    local winid = vim.api.nvim_get_current_win()

    local all_entries = {}
    local all_items = {}

    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]
            if key == 'ctrl-q' or key == 'ctrl-l' then
                -- CTRL-Q: send to quickfix; CTRL-L: send to location list
                local loclist = key == 'ctrl-l'
                local qf_items = {}
                for i = 2, #lines do
                    local idx = tonumber(lines[i]:match('^%S+'))
                    table.insert(qf_items, all_items[idx])
                end
                local what = { title = title, items = qf_items }
                if loclist then
                    setqflist(what, true)
                else
                    setqflist(what)
                end
            else
                -- ENTER/CTRL-X/CTRL-V/CTRL-T with multiple selections
                local action = open_file_keymaps[key]
                for i = 2, #lines do
                    if action ~= 'edit' then
                        vim.cmd(action)
                    end
                    local idx = tonumber(lines[i]:match('^%S+'))
                    local item = all_items[idx]
                    local offset_encoding = lines[i]:match('^%S+%s(%S+)')
                    vim.lsp.util.show_document(item.user_data, offset_encoding)
                end
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '6..',
            '--prompt',
            title .. '> ',
            '--header',
            ':: CTRL-Q (send to quickfix), CTRL-L (send to loclist)',
            '--expect',
            expect_keys({
                extra = { 'ctrl-q', 'ctrl-l' },
                include_defaults = true,
            }),
            '--preview',
            bat_prefix .. ' --highlight-line {4} -- {3}',
            '--preview-window',
            '+{4}-/2,down,45%',
            '--bind',
            make_label_bind(tildefy_home_expr('{3}:{4}:{5}')),
            '--bind',
            'ctrl-/:change-preview-window(right,60%|hidden|)',
        }),
    }

    local function lsp_locations_source(session_id)
        local remaining = #clients
        local discarded_stale_response = false

        local function finish()
            remaining = remaining - 1
            if remaining == 0 then
                if next(all_entries) == nil and not discarded_stale_response then
                    notify.warn('[FZF LSP] No Available Results!')
                end
                emit(all_entries)
            end
        end

        for _, client in ipairs(clients) do
            local params = vim.lsp.util.make_position_params(winid, client.offset_encoding)
            if method == 'textDocument/references' then
                ---@diagnostic disable-next-line: inject-field
                params.context = { includeDeclaration = true }
            end

            local sent = client:request(method, params, function(_, result, ctx)
                if not is_active_session(session_id) then
                    return
                end

                -- Locations are resolved from the position in the requested buffer, so discard
                -- stale responses.
                if
                    not vim.api.nvim_buf_is_valid(bufnr)
                    or vim.api.nvim_buf_get_changedtick(bufnr) ~= request_changedtick
                then
                    discarded_stale_response = true
                    finish()
                    return
                end

                locations_to_entries_and_items(result or {}, ctx, all_entries, all_items)
                finish()
            end, bufnr)

            if not sent and is_active_session(session_id) then
                finish()
            end
        end
    end

    fzf(spec, lsp_locations_source)
end

-- LSP definitions
function M.lsp_definition()
    run(function(from_resume)
        lsp_locations('textDocument/definition', 'LSP Definitions', from_resume)
    end)
end
-- LSP references
function M.lsp_references()
    run(function(from_resume)
        lsp_locations('textDocument/references', 'LSP References', from_resume)
    end)
end
-- LSP implementations
function M.lsp_implementation()
    run(function(from_resume)
        lsp_locations('textDocument/implementation', 'LSP Implementations', from_resume)
    end)
end
-- LSP declarations
function M.lsp_declaration()
    run(function(from_resume)
        lsp_locations('textDocument/declaration', 'LSP Declarations', from_resume)
    end)
end
-- LSP type definitions
function M.lsp_type_definition()
    run(function(from_resume)
        lsp_locations('textDocument/typeDefinition', 'LSP Type Definitions', from_resume)
    end)
end

--------------------------------------------------------------------------------
-- Diagnostics
--------------------------------------------------------------------------------

local function diagnostics(from_resume, opts)
    opts = opts or {}
    local current_bufnr = vim.api.nvim_get_current_buf()
    local diags = vim.diagnostic.get(not opts.all and current_bufnr or nil)
    if vim.tbl_isempty(diags) then
        notify.warn('[FZF] No diagnostics')
        return
    end

    local title = string.format('Diagnostics (%s)', opts.all and 'workspace' or 'document')
    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]
            if key == 'ctrl-q' or key == 'ctrl-l' then
                -- CTRL-Q: send to quickfix; CTRL-L: send to location list
                local loclist = key == 'ctrl-l'
                local selected_diags = {}
                for i = 2, #lines do
                    local idx = tonumber(lines[i])
                    if idx then
                        table.insert(selected_diags, diags[idx])
                    end
                end
                local items = vim.diagnostic.toqflist(selected_diags)
                local what = { title = title, items = items }
                if loclist then
                    setqflist(what, true)
                else
                    setqflist(what)
                end
            else
                -- ENTER/CTRL-X/CTRL-V/CTRL-T
                local action = open_file_keymaps[key]
                for i = 2, #lines do
                    local idx = tonumber(lines[i])
                    if idx then
                        if action ~= 'edit' then
                            vim.cmd(action)
                        end
                        local diag = diags[idx]
                        local bufnr = diag.bufnr
                        vim.cmd('hide buffer ' .. bufnr)
                        vim.api.nvim_win_set_cursor(0, { diag.lnum + 1, diag.col })
                        vim.cmd('normal! zvzz')
                    end
                end
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--read0',
            '--highlight-line',
            '--with-nth',
            '5..',
            '--accept-nth',
            '1',
            '--prompt',
            title .. '> ',
            '--header',
            ':: CTRL-Q (send to quickfix), CTRL-L (send to loclist)',
            '--expect',
            expect_keys({
                extra = { 'ctrl-q', 'ctrl-l' },
                include_defaults = true,
            }),
            '--preview',
            bat_prefix .. ' --highlight-line {3} -- {2}',
            '--preview-window',
            '+{3}-/2',
            '--bind',
            make_label_bind(tildefy_home_expr('{2}:{3}:{4}')),
        }),
    }

    local function diagnostics_build_entries()
        local diag_icons = {
            ansi_string('E', 'DiagnosticError'),
            ansi_string('W', 'DiagnosticWarn'),
            ansi_string('I', 'DiagnosticInfo'),
            ansi_string('H', 'DiagnosticHint'),
        }

        local entries = {}

        ---Cache file information by buffer number to avoid repeated buffer name lookups, devicon
        ---lookups, and filename formatting.
        ---@type table<integer, { filename: string, display: string }>
        local files_by_bufnr = {}

        for _, diag in ipairs(diags) do
            local bufnr = diag.bufnr
            ---@cast bufnr integer

            local info = files_by_bufnr[bufnr]

            if not info then
                local filename = vim.api.nvim_buf_get_name(bufnr)
                info = {
                    filename = filename,
                    display = ansi_devicon(filename) .. ' '
                        .. ansi_string(vim.fn.fnamemodify(filename, ':~:.'), 'QuickfixFilename'),
                }
                files_by_bufnr[bufnr] = info
            end

            local diag_icon = diag_icons[diag.severity]

            local lnum = diag.lnum + 1
            local col = diag.col + 1
            -- Entry: <index>\t<filename>\t<lnum>\t<col>\t<fzf_line>
            -- Only fzf_line will be presented in fzf. The first part, <index>, is used to retrieve the
            -- corresponding original diagnostic item from the selected entry in fzf.
            local fzf_line = string.format(
                -- Use `\0` and fzf's `--read0` to support multi-line items
                -- Ref: https://junegunn.github.io/fzf/tips/processing-multi-line-items/
                '%s %s:%s:%s:\n%s%s\0',
                diag_icon,
                info.display,
                ansi_string(tostring(lnum), 'QuickfixLnumCol'),
                ansi_string(tostring(col), 'QuickfixLnumCol'),
                string.rep(' ', 2) .. (diag.source and '[' .. diag.source .. '] ' or ''),
                string.gsub(diag.message, '\n', '\n' .. string.rep(' ', 2))
            )
            table.insert(entries, table.concat({
                #entries + 1,
                info.filename,
                lnum,
                col,
                fzf_line
            }, '\t'))
        end

        return entries
    end

    local function diagnostics_source()
        local entries = diagnostics_build_entries()
        emit(entries, true)
    end

    fzf(spec, diagnostics_source)
end

-- Diagnostics (document)
function M.document_diagnostics()
    run(function(from_resume)
        diagnostics(from_resume)
    end)
end
-- Diagnostics (workspace)
function M.workspace_diagnostics()
    run(function(from_resume)
        diagnostics(from_resume, { all = true })
    end)
end

--------------------------------------------------------------------------------
-- Git
--------------------------------------------------------------------------------

---@param dir? string
---@return string|nil
local function get_git_root(dir)
    local buftype = vim.bo.buftype

    if not dir then
        local path
        if buftype == '' then
            path = vim.fn.expand('%:p:h')
        elseif buftype == 'terminal' and fzf_ctx.origin_bufnr then
            -- If this finder is launched from another finder (finder switch), use the directory of
            -- the original buffer.
            local origin_bufname = vim.api.nvim_buf_get_name(fzf_ctx.origin_bufnr)
            path = vim.fs.dirname(origin_bufname)
        else
            notify.error('Not a git repository')
            return nil
        end
        -- Extract everything before ".git"
        dir = path:match('^(.-)[/\\]%.git[/\\]')
            or path:match('^(.-)[/\\]%.git$')
            or path
        -- Remove "fugitive://" from the beginning
        dir = dir:gsub('^fugitive://', '')
    end

    local cmd = { 'git', '-C', dir, 'rev-parse', '--show-toplevel' }
    local obj = vim.system(cmd):wait()

    if obj.code ~= 0 then
        notify_system_error(obj.stderr, obj.stdout)
        return nil
    end

    local root_dir = obj.stdout:gsub('\n$', '')
    return root_dir
end

--------------------------------------------------------------------------------
-- Git files
--------------------------------------------------------------------------------

local function git_files(from_resume)
    local git_root = get_git_root()
    if not git_root then
        return
    end

    fzf_ctx.origin_git_root = git_root
    local escaped_git_root = shellescape(git_root)

    local arg = (vim.env.GIT_DIR == vim.env.HOME .. '/dotfiles') and 'dot' or ''
    local git_cmd = 'ls-gitfiles ' .. arg .. ' | ' .. format_entries_cmd('ls_gitfiles')

    local spec = {
        dir = git_root,
        ['sink*'] = files_sink,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '1',
            '--prompt',
            'Git Files> ',
            '--expect',
            expect_keys(),
            '--preview',
            'line={}; \
            if [[ "${line:1:2}" =~ D ]]; then \
                if git -C ' .. escaped_git_root .. ' show HEAD:{2} | file - | grep -q text; then \
                    git -C ' .. escaped_git_root .. ' show HEAD:{2} | bat --color=always --style=numbers; \
                else \
                    echo "No preview for this deleted file"; \
                fi; \
            else \
                ' .. fzf_previewer .. ' {3}; \
            fi \
            ',
            '--accept-nth',
            '{3}',
            '--header',
            ':: ALT-F (reveal in Finder), ALT-O (open in browser)\nGit Root: ' .. vim.fn.fnamemodify(git_root, ':~'),
            '--bind',
            make_label_bind('{1}'),
            '--bind',
            "alt-f:execute-silent( \
                open -R {3} \
            )",
            '--bind',
            'alt-o:execute-silent(\
                open-giturl file {2} \
            )',
        }),
    }

    fzf(spec, git_cmd)
end

function M.git_files()
    run(git_files)
end

--------------------------------------------------------------------------------
-- Git status
--------------------------------------------------------------------------------

local function git_status(from_resume)
    local root_dir = get_git_root()
    if root_dir == nil then
        return
    end

    fzf_ctx.origin_git_root = root_dir
    local escaped_root_dir = shellescape(root_dir)

    -- Fzf entry is [<staged><unstaged>] <git status text>\t<filename>[\t<old_path>] with \t as delimiter.
    -- {1} is displayed in fzf and it could be one of
    -- 1. [ M] file1
    -- 2. [MM] file2
    -- 3. [R ] oldfile -> newfile
    -- 4. [??] newfile

    local git_status_cmd = 'git -C ' .. escaped_root_dir .. ' -c colors.status=false --no-optional-locks status --porcelain=v1 -z'

    if vim.env.GIT_DIR == vim.env.HOME .. '/dotfiles' then
        git_status_cmd = git_status_cmd .. ' -uall ' .. shellescape(vim.env.XDG_CONFIG_HOME)
    end

    git_status_cmd = git_status_cmd .. ' | ' .. format_entries_cmd('git_status')

    local spec = {
        ['sink*'] = function(lines)
            local filepaths = {}

            for i = 2, #lines do
                filepaths[#filepaths + 1] = root_dir .. '/' .. lines[i]
            end

            open_files(lines[1], filepaths)
        end,

        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '1',
            '--accept-nth',
            '2',
            '--expect',
            expect_keys(),
            '--prompt',
            'Git Status> ',
            '--header',
            ':: ENTER (open), CTRL-H (unstage), CTRL-L (stage), CTRL-ALT-R (reset)',
            '--preview',
            -- Untracked files or directories, staged changes, and unstaged changes.
            'root=' .. escaped_root_dir .. '; \
            entry={1}; file={s2}; old_path={s3}; \
            if [[ $entry == "[??]"* ]]; then \
                if [[ -d "$root/$file" ]]; then \
                    tree -C -- "$root/$file"; \
                else \
                    git -C "$root" diff --no-index -- /dev/null "$file" | ' .. diff_pager .. '; \
                fi; \
            else \
                { \
                    if [[ ${entry:1:1} != " " ]]; then \
                        printf "Staged changes\\n"; \
                        git --literal-pathspecs -C "$root" diff --staged --color=always -- "$file" ${old_path:+"$old_path"}; \
                        printf "\\n"; \
                    fi; \
                    if [[ ${entry:2:1} != " " ]]; then \
                        printf "Unstaged changes\\n"; \
                        git --literal-pathspecs -C "$root" diff --color=always -- "$file"; \
                    fi; \
                } | ' .. diff_pager .. '; \
            fi',
            '--bind',
            make_label_bind('{1}'),
            '--bind',
            "ctrl-l:execute-silent( \
                git --literal-pathspecs -C " .. escaped_root_dir .. " add -- {+s2} > /dev/null \
            )+reload(" ..
                git_status_cmd .. " \
            )",
            '--bind',
            -- Collect all selected paths and unstage them in a single Git invocation.
            -- Include both paths of staged renames.
            "ctrl-h:execute-silent( \
                paths=(); \
                while IFS=$'\\t' read -r _ file old_path; do \
                    [[ -n \"$file\" ]] || continue; \
                    paths+=(\"$file\" ${old_path:+\"$old_path\"}); \
                done < {+f}; \
                if (( ${#paths[@]} > 0 )); then \
                    git --literal-pathspecs -C " .. escaped_root_dir .. " reset -- \"${paths[@]}\" > /dev/null; \
                fi \
            )+reload(" ..
                git_status_cmd .. " \
            )",
            '--bind',
            "ctrl-alt-r:execute-silent( \
                cat {+f} | \
                while IFS=$'\\t' read -r left file old_path; do \
                    if [[ -n \"$old_path\" ]]; then \
                        git --literal-pathspecs -C " .. escaped_root_dir .. " restore --staged --worktree -- \"$old_path\" \"$file\"; \
                    else \
                        case \"$left\" in \
                            \"[??]\"*) git --literal-pathspecs -C " .. escaped_root_dir .. " clean -f -- \"$file\" ;; \
                            *)         git --literal-pathspecs -C " .. escaped_root_dir .. " restore --source=HEAD --staged --worktree -- \"$file\" ;; \
                        esac; \
                    fi; \
                done \
            )+reload(" ..
                git_status_cmd .. " \
            )",
        }),
    }

    fzf(spec, git_status_cmd)
end

function M.git_status()
    run(git_status)
end

---Copy a list of items (e.g., list of commit hashes) into the register.
---Items are joined into a single string using the given separator.
---@param items string[]
---@param sep? string
local function copy_items(items, sep)
    sep = sep or ' '
    local text = table.concat(items, sep)

    local clipboard = vim.split(vim.o.clipboard, ',', { plain = true, trimempty = true })

    local reg = vim.tbl_contains(clipboard, 'unnamedplus') and [[+]]
        or vim.tbl_contains(clipboard, 'unnamed') and [[*]]
        or [["]]

    vim.fn.setreg(reg, text)
    vim.fn.setreg([[0]], text)

    notify.info(string.format('Copied %d item(s) to register %s', #items, reg))
end

--------------------------------------------------------------------------------
-- Git commits
--------------------------------------------------------------------------------

---Build the command for fzf preview
---@param root_dir string Git root directory
---@param range table? { start_line, end_line } as the range of VISUAL selection
local function git_commits_preview_cmd(root_dir, range)
    local bufname = vim.api.nvim_buf_get_name(0)
    local escaped_bufname = shellescape(bufname)
    local escaped_root_dir = shellescape(root_dir)

    local preview_cmd

    if range then
        preview_cmd = string.format('git -C %s log -L %d,%d:%s', escaped_root_dir, range[1], range[2], escaped_bufname)
        preview_cmd = preview_cmd .. " | awk '/commit {2}/ {flag=1;print;next} /^[^ ]*commit/{flag=0} flag' "
    else
        -- Use an orderfile for "git show -O" to display the current file's commits first
        local cache_dir = vim.fn.stdpath('cache')
        vim.fn.mkdir(cache_dir, 'p')
        local orderfile = vim.fs.joinpath(cache_dir, 'fzf-commit-order')
        local file = assert(io.open(orderfile, 'w'))
        file:write(bufname:sub(#root_dir + 2))
        file:close()

        local escaped_orderfile = shellescape(orderfile)

        -- The second field contains the commit hash.
        preview_cmd = 'git -C ' .. escaped_root_dir
            .. ' show --diff-merges=first-parent --color=always --format=format: -O'
            .. escaped_orderfile .. ' {2} --'
    end

    return preview_cmd .. ' | ' .. diff_pager
end

---@param root_dir string
---@param ref string Git revision to check out
---@param label string Human-readable description of revision
local function checkout_detached(root_dir, ref, label)
    vim.ui.input({
        prompt = 'Checkout ' .. label .. '? (y/N)',
    }, function(input)
        if not input or input:lower() ~= 'y' then
            return
        end

        vim.system({
            'git', '-C', root_dir, 'switch', '--detach', '--', ref,
        }, { text = true }, function(obj)
            vim.schedule(function()
                if obj.code ~= 0 then
                    notify_system_error(obj.stderr, obj.stdout)
                    return
                end

                vim.cmd('checktime')
                notify.info('Successfully checked out ' .. label)
            end)
        end)
    end)
end

---@param hash string
local function checkout_commit(hash)
    local root_dir = fzf_ctx.origin_git_root or get_git_root()

    if root_dir == nil then
        return
    end

    local hash_obj = vim.system({ 'git', '-C', root_dir, 'rev-parse', '--short', 'HEAD' }):wait()

    if hash_obj.code ~= 0 then
        notify.error({ hash_obj.stderr, hash_obj.stdout })
        return
    end

    local current_commit_hash = vim.trim(hash_obj.stdout)

    if hash == current_commit_hash then
        return
    end

    checkout_detached(root_dir, hash, 'commit ' .. hash)
end

---@param lines string[]
local function git_commits_sink(lines)
    local key = lines[1]

    if key == 'ctrl-y' then
        -- CTRL-Y to copy the commit hashes
        copy_items(vim.list_slice(lines, 2))
    elseif key == 'alt-d' then
        -- ALT-D to diff against the commits (for buffer commits only)
        for i = 2, #lines do
            local hash = lines[i]
            if hash and hash ~= '' then
                vim.cmd('tab sb')
                vim.cmd('Gdiffsplit ' .. hash)
            end
        end
    elseif key == '' then
        -- ENTER to checkout the commit
        if #lines > 2 then
            notify.warn('To checkout a commit, select only one and do not choose multiple.')
            return
        end

        local hash = lines[2]
        if not hash then
            return
        end

        checkout_commit(hash)
    end
end

---List files changed in the selected commits.
---@param from_resume? boolean
---@param commits string[]
---@param root_dir string
---@param on_back fun()
local function tree_files(from_resume, commits, root_dir, on_back)
    fzf_ctx.origin_git_root = root_dir

    local commits_str = table.concat(commits, ' ')
    local escaped_git_root = shellescape(root_dir)

    -- Format of each entry: <icon> <relative_path>\t<relative_path>\t<absolute_path>

    local diff_tree_cmd = 'git -C ' .. escaped_git_root
        .. ' -c core.quotePath=false diff-tree --root --diff-merges=first-parent'
        .. ' --no-commit-id --name-only -r'

    local cmd = #commits == 1
        and diff_tree_cmd .. ' ' .. commits_str
        or 'git -C ' .. escaped_git_root .. ' rev-parse ' .. commits_str
            .. ' | ' .. diff_tree_cmd .. ' --stdin'

    cmd = cmd .. ' | sort -u | ' .. format_entries_cmd('git_tree_files')

    local spec = {
        dir = root_dir,

        ['sink*'] = function(lines)
            if lines[1] == 'alt-b' then
                vim.schedule(on_back)
            else
                files_sink(lines)
            end
        end,

        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '1',
            '--accept-nth',
            '3',
            '--prompt',
            'Files in ' .. commits_str .. '> ',
            '--header',
            ':: ALT-O (open in browser), ALT-B (back to the previous finder)',
            '--expect',
            expect_keys({
                extra = { 'alt-b' },
            }),
            '--preview',
            'git --literal-pathspecs -C ' .. escaped_git_root
                .. ' -c core.quotePath=false show --diff-merges=first-parent'
                .. ' --no-ext-diff --color=always --format="format:commit %h %s" '
                .. commits_str .. ' -- {2} | ' .. diff_pager
                .. ' --commit-style=raw --commit-decoration-style=box',
            '--bind',
            make_label_bind('{1}'),
            '--bind',
            'alt-o:execute-silent( \
                open-giturl file {2} \
            )',
        }),
    }

    fzf(spec, cmd)
end

local function git_commits(from_resume, branch, state, on_back)
    state = state or {}

    local root_dir = state.root_dir or get_git_root()

    if root_dir == nil then
        return
    end

    fzf_ctx.origin_git_root = root_dir
    local escaped_root_dir = shellescape(root_dir)

    -- Format of each entry: `* 2026-06-14 ff2cb51 feat(xxx): xxxxxxx (Rocky Zhang)\tff2cb51`
    -- We append `\t` and the hash string to the output of `git log`
    local git_commits_cmd = 'git -C ' .. escaped_root_dir .. ' log --date=short --format="%C(green)%C(bold)%cd %C(auto)%h%d %s (%an)%C(reset)%x09%h" --graph --color=always'

    local prompt = 'Git Commits'

    if branch then
        git_commits_cmd = git_commits_cmd .. ' ' .. shellescape(branch)
        prompt = prompt .. ' in ' .. branch .. ' branch'
    end

    local extra_keys = { 'ctrl-y', 'alt-f' }

    if on_back then
        extra_keys[#extra_keys + 1] = 'alt-b'
    end

    local spec = {
        ['sink*'] = function(lines, query)
            if lines[1] == 'alt-b' and on_back then
                vim.schedule(on_back)
                return
            end

            if lines[1] ~= 'alt-f' then
                git_commits_sink(lines)
                return
            end

            local commits = {}

            for i = 2, #lines do
                -- Graph-only lines do not contain a commit hash
                if lines[i]:match('^%x+$') then
                    commits[#commits + 1] = lines[i]
                end
            end

            if #commits == 0 then
                return
            end

            -- Capture the current finder state for backward navigation
            local previous_state = {
                root_dir = root_dir,
                query = query,
            }

            -- Preserve the original on_back callback when returning from Tree Files so that we can
            -- continue navigating back to the caller of Git Commits.
            local function return_to_commit()
                run(function(resume)
                    git_commits(resume, branch, previous_state, on_back)
                end)
            end

            -- Launch the next finder after the current session has closed
            vim.schedule(function()
                run(function(resume)
                    tree_files(resume, commits, root_dir, return_to_commit)
                end)
            end)
        end,

        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '1',
            '--accept-nth',
            '2',
            '--prompt',
            prompt .. '> ',
            '--query',
            state.query or '',
            '--header',
            ':: ENTER (checkout commit), CTRL-Y (yank commits), ALT-O (open in browser)\n' ..
            ':: ALT-F (list files)' .. (on_back and ', ALT-B (back to the previous finder)' or ''),
            '--expect',
            expect_keys({
                extra = extra_keys,
                include_defaults = false,
            }),
            '--preview-window',
            'down,60%',
            '--preview',
            git_commits_preview_cmd(root_dir),
            '--bind',
            make_label_bind('Preview'),
            '--bind',
            'ctrl-/:change-preview-window(right,80%|hidden|)+refresh-preview',
            '--bind',
            'alt-o:execute-silent( \
                open-giturl commit {} \
            )',
        }),
    }

    fzf(spec, git_commits_cmd)
end

function M.git_commits()
    run(git_commits)
end

--------------------------------------------------------------------------------
-- Git commit (buffer)
--------------------------------------------------------------------------------

local function git_buffer_commits(from_resume)
    local root_dir = get_git_root()
    if root_dir == nil then
        return
    end

    fzf_ctx.origin_git_root = root_dir
    local escaped_root_dir = shellescape(root_dir)

    local bufname = vim.api.nvim_buf_get_name(0)
    if #bufname == 0 then
        notify.info('Git commits (buffer) is not available for unnamed buffers.')
        return
    end

    local escaped_bufname = shellescape(bufname)

    local obj = vim.system({ 'git', '-C', root_dir, 'ls-files', '--error-unmatch', bufname }):wait()
    if obj.code ~= 0 then
        notify.error({ obj.stderr, obj.stdout })
        return
    end

    -- Format of each entry: `* 2026-06-14 ff2cb51 feat(xxx): xxxxxxx (Rocky Zhang)\tff2cb51`
    -- We append `\t` and the hash string to the output of `git log`
    local git_cmd = 'git -C ' .. escaped_root_dir .. ' log --date=short --format="%C(green)%C(bold)%cd %C(auto)%h%d %s (%an)%C(reset)%x09%h" --color=always'

    local preview_cmd

    local mode = vim.api.nvim_get_mode().mode
    if mode == 'v' or mode == 'V' or mode == '\22' then
        local start_line = vim.fn.getpos('.')[2]
        local end_line = vim.fn.getpos('v')[2]
        if end_line < start_line then
            start_line, end_line = end_line, start_line
        end
        local range = string.format('-L %d,%d:%s --no-patch', start_line, end_line, escaped_bufname)
        git_cmd = git_cmd .. ' ' .. range
        preview_cmd = git_commits_preview_cmd(root_dir, { start_line, end_line })
    else
        git_cmd = git_cmd .. ' --follow ' .. escaped_bufname
        preview_cmd = git_commits_preview_cmd(root_dir)
    end

    local spec = {
        ['sink*'] = git_commits_sink,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '1',
            '--accept-nth',
            '2',
            '--prompt',
            'Git Commits (buffer)> ',
            '--header',
            ':: ENTER (checkout commit), CTRL-Y (yank commits), ALT-D (diff against commits)\n' ..
            ':: ALT-O (open in browser)',
            '--expect',
            expect_keys({
                extra = { 'alt-d', 'ctrl-y' },
                include_defaults = false,
            }),
            '--preview-window',
            'down,60%',
            '--preview',
            preview_cmd,
            '--bind',
            make_label_bind('Preview'),
            '--bind',
            'ctrl-/:change-preview-window(right,80%|hidden|)+refresh-preview',
            '--bind',
            'alt-o:execute-silent( \
                open-giturl commit {} \
            )',
        }),
    }

    fzf(spec, git_cmd)
end

function M.git_buffer_commits()
    run(git_buffer_commits)
end

--------------------------------------------------------------------------------
-- Git branches
--------------------------------------------------------------------------------

local function git_branches(from_resume, state)
    state = state or {}

    local root_dir = state.root_dir or get_git_root()

    if root_dir == nil then
        return
    end

    fzf_ctx.origin_git_root = root_dir
    local escaped_root_dir = shellescape(root_dir)

    local git_branch_cmd = 'git -C '
        .. escaped_root_dir
        .. " branch --sort=-committerdate --sort='refname:rstrip=-2' --sort=-HEAD -vv --color=always --format=$'%(HEAD) %(color:yellow)%(refname:short) %(color:green)(%(committerdate:relative))\t%(color:blue)%(subject)%(color:reset)'"

    --
    -- Extract the branch name for fzf preview and border label
    --
    --   entry                            |  extracted branch
    --------------------------------------+-----------------
    --   branch                           |    branch
    --   remotes/origin/branch            |    remotes/origin/branch
    -- * (HEAD detached at origin/branch) |    origin/branch
    --
    local extract_branch_cmd = ' \
    [[ {1} == "*" ]] && branch={2} || branch={1}; \
    [[ $branch == "(HEAD" ]] && entry={} && branch=${entry#*\\(HEAD detached at } && branch=${branch%%\\)*}; \
    echo $branch \
    '
    local spec = {
        ['sink*'] = function(lines, query)
            local key = lines[1]

            if key == '' then
                -- ENTER to checkout the branch
                if #lines > 2 then
                    notify.warn('[FZF] Multi-select not supported for checkout')
                    return
                end

                local entry = lines[2]
                if not entry then
                    return
                end

                if entry:sub(1, 1) == '*' then
                    notify.info('[FZF] This branch is already the active one')
                    return
                end

                local branch = entry:match('^%s*(%S+)')
                if not branch then
                    return
                end

                local ref_result = vim.system({
                    'git', '-C', root_dir, 'rev-parse',
                    '--symbolic-full-name', '--verify', '--end-of-options', branch
                }, { text = true }):wait()

                local ref = vim.trim(ref_result.stdout or '')
                local local_branch = ref:match('^refs/heads/(.+)$')
                local cmd = { 'git', '-C', root_dir, 'switch' }

                if local_branch then
                    vim.list_extend(cmd, { '--', local_branch })
                elseif vim.startswith(ref, 'refs/remotes/') then
                    vim.list_extend(cmd, { '--track', '--', ref })
                else
                    notify.warn('[FZF] Unable to resolve branch: ' .. branch)
                    return
                end

                notify.info('Switching to ' .. branch .. ' branch...')
                vim.system(cmd, { text = true }, function(obj)
                    if obj.code ~= 0 then
                        notify.error({ obj.stderr, obj.stdout })
                        return
                    end
                    vim.schedule(function()
                        vim.cmd('checktime')
                        notify.info('Switched to ' .. branch .. ' branch.')
                    end)
                end)
            elseif key == 'ctrl-y' then
                -- CTRL-Y to copy branch names
                local branches = {}
                for i = 2, #lines do
                    local branch = string.match(lines[i], '^%s*%*?%s*(.-)%s*%(')
                    branches[#branches + 1] = branch
                end
                copy_items(branches)
            elseif key == 'alt-c-local' or key == 'alt-c-all' then
                -- ALT-C to list commits in the selected branch
                if #lines ~= 2 then
                    notify.warn('[FZF] Select exactly one branch to list commits')
                    return
                end

                local branch = lines[2]:match('^%s*%*?%s*(%S+)')
                if not branch then
                    return
                end

                -- Use HEAD as the revision when browsing commits in detached HEAD state
                if branch == '(HEAD' then
                    branch = 'HEAD'
                end

                -- Preserve the query and branch browsing mode for backward navigation
                local previous_state = {
                    root_dir = root_dir,
                    query = query,
                    all = key == 'alt-c-all',
                }

                vim.schedule(function()
                    run(function(resume)
                        git_commits(resume, branch, { root_dir = root_dir }, function()
                            run(function(back_resume)
                                git_branches(back_resume, previous_state)
                            end)
                        end)
                    end)
                end)
            end
        end,

        options = get_fzf_opts(from_resume, {
            '--prompt',
            state.all and 'Git Branches [ALL]> ' or 'Git Branches> ',
            '--query',
            state.query or '',
            '--header',
            ':: ENTER (checkout), ALT-BS (delete branches), ALT-O (open in browser)\n' ..
            ':: ALT-C (list commits), ALT-A (toggle local/all branches), CTRL-Y (copy branch name)',
            '--preview-window',
            'down,60%',
            '--preview',
            "git -C " .. escaped_root_dir .. " log --oneline --graph --date=short --color=always --pretty='format:%C(auto)%cd %h%d %s' $(" .. extract_branch_cmd .. ")",
            '--bind',
            'enter:print()+accept,ctrl-y:print(ctrl-y)+accept',
            -- Encode the current branch browsing mode in the action identifier so it can be
            -- restored when navigating back from Git Commits
            '--bind',
            'alt-c:transform:case "$FZF_PROMPT" in \
                *"[ALL]"*) echo "print(alt-c-all)+accept" ;; \
                *) echo "print(alt-c-local)+accept" ;; \
            esac',
            '--bind',
            'ctrl-/:change-preview-window(right,60%|hidden|)+refresh-preview',
            '--bind',
            make_label_bind('Branch: $(' .. extract_branch_cmd .. ')'),
            '--bind',
            "alt-bs:execute-silent( \
                awk '$1 != \"*\" {print $1 }' {+f} | \
                xargs -r git -C " .. escaped_root_dir .. " branch --delete \
            )+reload( \
                if [[ \"$FZF_PROMPT\" == *\"[ALL]\"* ]]; then \
                    " .. git_branch_cmd .. " --all; \
                else \
                    " .. git_branch_cmd .. "; \
                fi \
            )",
            '--bind',
            'alt-o:execute-silent( \
                open-giturl branch {} \
            )',
            '--bind',
            'alt-a:transform:case "$FZF_PROMPT" in \
                *"[ALL]"*) echo "change-prompt(Git Branches> )+reload:' .. git_branch_cmd .. '" ;; \
                *) echo "change-prompt(Git Branches [ALL]> )+reload:' .. git_branch_cmd .. ' --all" ;; \
            esac',
        }),
    }

    fzf(spec, state.all and git_branch_cmd .. ' --all' or git_branch_cmd)
end

function M.git_branches()
    run(git_branches)
end

--------------------------------------------------------------------------------
-- Git stash
--------------------------------------------------------------------------------

---@param session_id? integer
function M.git_stash_source(session_id)
    session_id = session_id or fzf_ctx.latest_session_id

    local root_dir = fzf_ctx.origin_git_root or get_git_root()
    if root_dir == nil then
        return
    end

    local entries = {}
    vim.system({ 'git', '-C', root_dir, '--no-pager', 'stash', 'list' }, { text = true }, function(obj)
        if not is_active_session(session_id) then
            return
        end

        if obj.code ~= 0 then
            notify.error({ obj.stderr, obj.stdout })
            emit({})
            return
        end

        local output = obj.stdout or ''

        vim.schedule(function()
            if not is_active_session(session_id) then
                return
            end

            for line in output:gmatch('[^\n]+') do
                local stash, revision, rest = line:match('^(%S+)({%d+})(:.*)')
                if stash then
                    stash = ansi_string(stash, 'FzfFilename')
                    revision = ansi_string(revision, 'Number')
                    local entry = stash .. revision .. rest
                    table.insert(entries, entry)
                end
            end

            emit(entries)
        end)
    end)
end

---@param selection_file string Path to a temporary file containing the selected fzf entries
function actions.drop_stashes(selection_file)
    local root_dir = fzf_ctx.origin_git_root or get_git_root()
    if root_dir == nil then
        return
    end

    local stashes = {}

    local lines = read_selection_file(selection_file)

    for _, line in ipairs(lines) do
        local stash = line:match('^(%S+):')
        if stash then
            table.insert(stashes, stash)
        end
    end
    -- Stash indices are renumbered after each deletion, so stashes must be dropped in descending
    -- order to avoid deleting the wrong entries.
    table.sort(stashes, function(a, b)
        local a_idx = tonumber(a:match('%d+'))
        local b_idx = tonumber(b:match('%d+'))
        return a_idx > b_idx
    end)
    for _, stash in ipairs(stashes) do
        local obj = vim.system({ 'git', '-C', root_dir, 'stash', 'drop', stash }):wait()
        if obj.code ~= 0 then
            notify_system_error(obj.stderr, obj.stdout)
        end
    end
end

local function git_stash(from_resume)
    local root_dir = get_git_root()
    if root_dir == nil then
        return
    end

    fzf_ctx.origin_git_root = root_dir
    local escaped_root_dir = shellescape(root_dir)

    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]
            if key == 'enter' and #lines == 2 then
                -- ENTER to apply the stash
                vim.ui.input({
                    prompt = lines[2] .. '\nApply this stash? (y/N)',
                }, function(input)
                    if input and input:lower() == 'y' then
                        -- Extract the stash name , e.g., stash@{1}
                        local name = lines[2]:match('^(%S+):')
                        vim.system({ 'git', '-C', root_dir, 'stash', 'apply', name }, { text = true }, function(obj)
                            vim.schedule(function()
                                vim.cmd('checktime')
                            end)

                            if obj.code ~= 0 then
                                notify.error({ obj.stderr, obj.stdout })
                                return
                            end

                            local output = obj.stdout or ''
                            notify.info(output)
                        end)
                    end
                end)
            elseif key == 'alt-enter' and #lines == 2 then
                -- ALT-ENTER to pop the stash
                vim.ui.input({
                    prompt = lines[2] .. '\nPop this stash? (y/N)',
                }, function(input)
                    if input and input:lower() == 'y' then
                        local name = lines[2]:match('^(%S+):')
                        vim.system({ 'git', '-C', root_dir, 'stash', 'pop', name }, { text = true }, function(obj)
                            vim.schedule(function()
                                vim.cmd('checktime')
                            end)

                            if obj.code ~= 0 then
                                notify.error({ obj.stderr, obj.stdout })
                                return
                            end

                            local output = obj.stdout or ''
                            notify.info(output)
                        end)
                    end
                end)
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            ':',
            '--prompt',
            'Git Stash> ',
            '--header',
            ':: ENTER (apply), ALT-ENTER (pop), ALT-BS (drop)',
            '--expect',
            expect_keys({
                extra = { 'alt-enter', 'enter' },
                include_defaults = false,
            }),
            '--preview',
            'git -C ' .. escaped_root_dir .. ' --no-pager stash show --patch --color {1} | ' .. diff_pager,
            '--preview-window',
            'down,60%',
            '--bind',
            make_label_bind('{1}'),
            '--bind',
            'ctrl-/:change-preview-window(right,60%|hidden|)',
            '--bind',
            "alt-bs:execute-silent(" ..
                remote_call_cmd('actions.drop_stashes', "'{+f}'") .. " \
            )+reload( \
                cat " .. fifo_path .. " \
            )+execute-silent(" ..
                remote_call_cmd('git_stash_source') .. " \
            )",
        }),
    }

    fzf(spec, M.git_stash_source)
end

function M.git_stash()
    run(git_stash)
end

--------------------------------------------------------------------------------
-- Git worktrees
--------------------------------------------------------------------------------

local function git_worktrees(from_resume)
    local root_dir = get_git_root()
    if root_dir == nil then
        return
    end

    fzf_ctx.origin_git_root = root_dir
    local escaped_root_dir = shellescape(root_dir)

    local git_cmd = 'git -C ' .. escaped_root_dir .. ' worktree list --porcelain -z | '
        .. format_entries_cmd('git_worktrees')

    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]

            if #lines ~= 2 then
                return
            end

            local path = lines[2]

            if key == '' then
                -- ENTER to cd to the path
                if path == vim.uv.cwd() then
                    notify.warn('[FZF] CWD already set to ' .. path)
                    return
                end
                path = vim.fn.fnamemodify(path, ':p')
                if vim.uv.fs_stat(path) then
                    -- Change the global working directory to the selected worktree
                    vim.cmd('cd ' .. vim.fn.fnameescape(path))
                    notify.info('[FZF] CWD set to ' .. path)
                else
                    notify.warn('[FZF] Unable to set cwd to ' .. path .. ', directory is not accessible.')
                end
            elseif key == 'ctrl-y' then
                -- CTRL-Y to copy the path
                copy_items({ path })
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '3',
            '--accept-nth',
            '1',
            '--prompt',
            'Git Worktrees> ',
            '--header',
            ':: ENTER (cd to path), ALT-BS (remove worktrees), CTRL-Y (copy path)\n' ..
            ':: CWD: ' .. vim.uv.cwd(),
            '--expect',
            expect_keys({
                extra = { 'ctrl-y' },
                include_defaults = false,
            }),
            '--preview',
            "git -c color.status=always -C {s1} status --short --branch; \
            echo; \
            git -C {s1} log --oneline --graph --date=short --color=always --pretty='format:%C(auto)%cd %h%d %s' {2} -- \
            ",
            '--preview-window',
            'down,60%',
            '--bind',
            make_label_bind('{3}'),
            '--bind',
            'ctrl-/:change-preview-window(right,60%|hidden|)',
            '--bind',
            "alt-bs:execute-silent( \
                for worktree in {+s1}; do \
                    git -C " .. escaped_root_dir .. " worktree remove -- \"$worktree\"; \
                done \
            )+reload(" .. git_cmd .. ")",
        })
    }

    fzf(spec, git_cmd)
end

function M.git_worktrees()
    run(git_worktrees)
end

--------------------------------------------------------------------------------
-- Git tags
--------------------------------------------------------------------------------

local function git_tags(from_resume)
    local root_dir = get_git_root()
    if root_dir == nil then
        return
    end

    fzf_ctx.origin_git_root = root_dir
    local escaped_root_dir = shellescape(root_dir)

    local cmd = 'git -C ' .. escaped_root_dir .. ' tag --sort -version:refname'

    local spec = {
        ['sink*'] = function(lines)
            -- ENTER to checkout the tag
            local tag = lines[1]
            checkout_detached(root_dir, 'refs/tags/' .. tag, 'tag ' .. tag)
        end,
        options = get_fzf_opts(from_resume, {
            '--no-multi',
            '--prompt',
            'Git Tags> ',
            '--header',
            ':: ALT-O (open in browser), ALT-R (toggle raw)',
            '--preview',
            'git -C ' .. escaped_root_dir .. ' show --color=always refs/tags/{} -- | ' .. diff_pager,
            '--bind',
            make_label_bind('{}'),
            '--bind',
            'alt-o:execute-silent( \
                open-giturl tag {} \
            )',
        })
    }

    fzf(spec, cmd)
end

function M.git_tags()
    run(git_tags)
end

--------------------------------------------------------------------------------
-- Git remotes
--------------------------------------------------------------------------------

local function git_remotes(from_resume)
    local root_dir = get_git_root()
    if root_dir == nil then
        return
    end

    fzf_ctx.origin_git_root = root_dir
    local escaped_root_dir = shellescape(root_dir)

    local cmd = 'git -C ' .. escaped_root_dir .. ' remote -v | awk \'{print $1"\t"$2}\' | uniq'

    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]
            if key == 'ctrl-y' and #lines == 2 then
                -- CTRL-Y to copy remote name
                local fields = vim.split(lines[2], '\t', { plain = true })
                local remote_name = fields[1]
                copy_items({ remote_name })
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--tac',
            '--no-multi',
            '--prompt',
            'Git Remotes> ',
            '--header',
            ':: ALT-O (open in browser), CTRL-Y (copy remote name)',
            '--expect',
            expect_keys({
                extra = { 'ctrl-y' },
                include_defaults = false,
            }),
            '--preview',
            'remote={1}; '
                .. 'output=$(git -C ' .. escaped_root_dir
                .. " log --max-count=100 --graph --date=short --color=always --pretty='format:%C(auto)%cd %h%d %s'"
                .. ' --remotes="$remote" --); '
                .. 'if [[ -n "$output" ]]; then printf "%s\\n" "$output"; '
                .. 'else git -C ' .. escaped_root_dir .. ' remote show -n "$remote"; fi',
            '--preview-window',
            'right,70%',
            '--bind',
            make_label_bind('{1} {2}'),
            '--bind',
            'ctrl-/:change-preview-window(down,45%|hidden|)',
            '--bind',
            'alt-o:execute-silent( \
                open-giturl remote {1} \
            )',
        })
    }

    fzf(spec, cmd)
end

function M.git_remotes()
    run(git_remotes)
end

--------------------------------------------------------------------------------
-- Git reflogs
--------------------------------------------------------------------------------

local function git_reflogs(from_resume)
    local root_dir = get_git_root()
    if root_dir == nil then
        return
    end

    fzf_ctx.origin_git_root = root_dir
    local escaped_root_dir = shellescape(root_dir)

    local cmd = 'git -C ' .. escaped_root_dir .. ' reflog --color=always --format="%C(blue)%gD %C(yellow)%h%C(auto)%d %gs"'

    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]
            if key == 'ctrl-y' then
                -- CTRL-Y to copy reflog selectors
                local selectors = {}
                for i = 2, #lines do
                    local selector = string.match(lines[i], '^%S+')
                    selectors[#selectors + 1] = selector
                end
                copy_items(selectors)
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--prompt',
            'Git Reflogs> ',
            '--header',
            ':: CTRL-Y (copy reflog selector)',
            '--expect',
            expect_keys({
                extra = { 'ctrl-y' },
                include_defaults = false,
            }),
            '--preview',
            'git -C ' .. escaped_root_dir .. ' show --color=always {1} | ' .. diff_pager,
        })
    }

    fzf(spec, cmd)
end

function M.git_reflogs()
    run(git_reflogs)
end

--------------------------------------------------------------------------------
-- Git each refs
--------------------------------------------------------------------------------

---@param from_resume? boolean
---@param state? { root_dir: string, query: string, all: boolean }
local function git_each_ref(from_resume, state)
    state = state or {}

    local root_dir = state.root_dir or get_git_root()

    if root_dir == nil then
        return
    end

    fzf_ctx.origin_git_root = root_dir
    local escaped_root_dir = shellescape(root_dir)

    local ref_format = [[--format=$'%(if:equals=refs/remotes)%(refname:rstrip=-2)%(then)%(color:magenta)remote-branch%(else)%(if:equals=refs/heads)%(refname:rstrip=-2)%(then)%(color:brightgreen)branch%(else)%(if:equals=refs/tags)%(refname:rstrip=-2)%(then)%(color:brightcyan)tag%(else)%(if:equals=refs/stash)%(refname:rstrip=-2)%(then)%(color:brightred)stash%(else)%(color:white)%(refname:rstrip=-2)%(end)%(end)%(end)%(end)\t%(color:yellow)%(refname:short) %(color:green)(%(creatordate:relative))\t%(color:blue)%(subject)%(color:reset)' ]]

    local cmd_opts = table.concat({
        "--sort=-creatordate",
        "--sort=-HEAD",
        "--color=always",
        ref_format,
    }, " ")

    local local_refs_cmd = "git -C " .. escaped_root_dir .. " for-each-ref --exclude='refs/remotes' " .. cmd_opts .. " | column -ts$'\\t'"
    local all_refs_cmd = "git -C " .. escaped_root_dir .. " for-each-ref " .. cmd_opts .. " | column -ts$'\\t'"

    local spec = {
        ['sink*'] = function(lines, query)
            local key = lines[1]
            if key == 'ctrl-y' then
                -- CTRL-Y to copy refs
                copy_items(vim.list_slice(lines, 2))
            elseif key == 'ctrl-alt-y' then
                -- CTRL-ALT-Y to copy refs without remote prefix
                local refs = {}
                for i = 2, #lines do
                    local ref = string.gsub(lines[i], '^[^/]*/', '')
                    refs[#refs + 1] = ref
                end
                copy_items(refs)
            elseif key == 'alt-d-local' or key == 'alt-d-all' then
                -- ALT-D: compare HEAD against the selected ref's merge base
                if #lines ~= 2 then
                    notify.warn('[FZF] Select exactly one ref to compare against HEAD')
                    return
                end

                local ref = lines[2]

                -- Capture the current finder state before switching to Git Diff.
                -- The on_back callback closes over this state so we can restore it without relying
                -- on global state or temporary files.
                local previous_state = {
                    root_dir = root_dir,
                    query = query,
                    all = key == 'alt-d-all',
                }

                -- Defer the switch until the current fzf session has finished closing
                vim.schedule(function()
                    M.git_diff(ref .. '...HEAD', function()
                        run(function(resume)
                            git_each_ref(resume, previous_state)
                        end)
                    end)
                end)
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--tiebreak',
            'begin',
            '--no-hscroll',
            '--accept-nth',
            '2', -- print only refs
            '--prompt',
            state.all and 'Git Each Ref [ALL]> ' or 'Git Each Ref> ',
            '--query',
            state.query or '',
            '--header',
            ':: ALT-A (toggle local/all), ALT-E (examine in tabpage), ALT-O (open in browser)\n' ..
            ':: CTRL-Y (copy refs), CTRL-ALT-Y (copy refs without remote prefix), ALT-D (diff ref...HEAD)',
            '--bind',
            'enter:print()+accept,ctrl-y:print(ctrl-y)+accept,ctrl-alt-y:print(ctrl-alt-y)+accept',
            -- Encode the current ref browsing mode in the action identifier so it can be restored
            -- when navigating back from Git Diff.
            -- Output:
            --   <query>
            --   <alt-d-local or alt-d-all>
            --   <selected ref>
            '--bind',
            'alt-d:transform:case "$FZF_PROMPT" in \
                *"[ALL]"*) echo "print(alt-d-all)+accept" ;; \
                *) echo "print(alt-d-local)+accept" ;; \
            esac',
            '--preview-window',
            'down,40%',
            '--preview',
            "git -C " .. escaped_root_dir .. " log --oneline --graph --date=short --color=always --pretty='format:%C(auto)%cd %h%d %s' {2} --",
            '--bind',
            'ctrl-/:change-preview-window(down,70%|right,60%|hidden|)',
            '--bind',
            'alt-a:transform:case "$FZF_PROMPT" in \
                *"[ALL]"*) echo "change-prompt(Git Each Ref> )+reload:' .. local_refs_cmd .. '" ;; \
                *) echo "change-prompt(Git Each Ref [ALL]> )+reload:' .. all_refs_cmd .. '" ;; \
            esac',
            '--bind',
            "alt-e:execute-silent(" ..
                remote_call_cmd('actions.show_ref', '{2}') .. " \
            )",
            '--bind',
            "alt-o:execute-silent( \
                open-giturl {1} {2} \
            )",
        })
    }

    fzf(spec, state.all and all_refs_cmd or local_refs_cmd)
end

function M.git_each_ref()
    run(git_each_ref)
end

---Open the output of `git show <ref>` in a new tabpage
---@param ref string Git reference (branch, tag, commit, stash, etc)
function actions.show_ref(ref)
    local root_dir = fzf_ctx.origin_git_root or get_git_root()
    if root_dir == nil then
        return
    end

    vim.system({ 'git', '-C', root_dir, 'show', ref }, { text = true }, function(obj)
        if obj.code ~= 0 then
            notify.error({ obj.stderr, obj.stdout })
            return
        end

        vim.schedule(function()
            vim.cmd('tabnew')

            local current_bufnr = vim.api.nvim_get_current_buf()
            vim.bo[current_bufnr].buftype = 'nofile'
            vim.bo[current_bufnr].bufhidden = 'wipe'
            vim.bo[current_bufnr].modifiable = true
            vim.bo[current_bufnr].filetype = 'git' -- or 'diff'

            local lines = vim.split(obj.stdout, '\n', { trimempty = true, plain = true })

            vim.api.nvim_buf_set_lines(current_bufnr, 0, -1, false, lines)
            vim.bo[current_bufnr].modifiable = false
            vim.api.nvim_buf_set_name(current_bufnr, 'git show with ref: ' .. ref)
        end)
    end)
end

--------------------------------------------------------------------------------
-- Git diff
--------------------------------------------------------------------------------

---Browse files changed between Git revisions.
---When launched from another finder, an optional callback enables backward navigation without
---coupling this finder to its caller.
---@param from_resume? boolean
---@param range string
---@param on_back? fun() Callback to return to the previous finder
local function git_diff(from_resume, range, on_back)
    local root_dir = get_git_root()
    if not root_dir then
        return
    end

    fzf_ctx.origin_git_root = root_dir

    local escaped_root_dir = shellescape(root_dir)
    local escaped_range = shellescape(range)

    local spec = {
        ['sink*'] = function(lines)
            if lines[1] == 'alt-b' and on_back then
                vim.schedule(on_back)
            else
                files_sink(lines)
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            '\t',
            '--with-nth',
            '1',
            '--accept-nth',
            '3',
            '--prompt',
            'Git Diff [' .. range .. ']> ',
            '--expect',
            expect_keys({
                extra = on_back and { 'alt-b' } or {},
            }),
            '--preview',
            'git --literal-pathspecs -C ' .. escaped_root_dir
                .. ' diff --no-ext-diff --no-renames --color=always --end-of-options '
                .. escaped_range .. ' -- {2} | ' .. diff_pager,
            '--bind',
            make_label_bind('{1}'),
        }),
    }

    if on_back then
        vim.list_extend(spec.options, {
            '--header',
            ':: ALT-B (back to the previous finder)',
        })
    end

    local function git_diff_source(session_id)
        vim.system({
            'git', '-C', root_dir,
            'diff', '--no-ext-diff', '--no-renames', '--no-color',
            '--name-only', '-z', '--end-of-options', range, '--',
        }, {}, function(obj)
            vim.schedule(function()
                if not is_active_session(session_id) then
                    return
                end

                if obj.code ~= 0 then
                    notify_system_error(obj.stderr, obj.stdout)
                    emit({})
                    return
                end

                local entries = {}

                for path in (obj.stdout or ''):gmatch('[^%z]+') do
                    if not path:find('[\t\r\n]') then
                        -- Entry: <icon> <relative_path>\t<relative_path>\t<absolute_path>
                        entries[#entries + 1] = ansi_devicon(path) .. ' '
                            .. path .. '\t' .. path .. '\t' .. root_dir .. '/' .. path
                    end
                end

                emit(entries)
            end)
        end)
    end

    fzf(spec, git_diff_source)
end

---@param range? string e.g., HEAD~3..HEAD, origin/master...HEAD
---@param on_back? fun()
function M.git_diff(range, on_back)
    if not range or range == '' then
        vim.ui.input({ prompt = 'Git diff range: ' }, function(input)
            if input and input ~= '' then
                M.git_diff(input, on_back)
            end
        end)
        return
    end

    run(function(from_resume)
        git_diff(from_resume, range, on_back)
    end)
end

--------------------------------------------------------------------------------
-- Tags
--------------------------------------------------------------------------------

-- In each line of a tag file, the tagname may contain whitespaces and \t is the delimiter to
-- separate fields. So we need a special string (different from whitespace and \t) as fzf's
-- delimiter.
local tag_delimiter = '@@@@'

local function tags(from_resume)
    local tagfiles = vim.fn.tagfiles()
    if vim.tbl_isempty(tagfiles) then
        notify.warn('[FZF] Tags file does not exist. Create one with ctags -R')
        return
    end

    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]
            local action = open_file_keymaps[key] or 'silent keepjumps keepalt hide edit'
            local items = {}

            local magic, wrapscan, autochdir = vim.o.magic, vim.o.wrapscan, vim.o.autochdir
            vim.o.magic, vim.o.wrapscan, vim.o.autochdir = false, true, false

            local ok, err = xpcall(function()
                for i = 2, #lines do
                    local filename, excmd = lines[i]:match('^(.+)' .. tag_delimiter .. '(.*)' .. tag_delimiter .. '.*' .. tag_delimiter)
                    if filename ~= vim.fn.expand('%:p') then
                        vim.cmd(action .. ' ' .. vim.fn.fnameescape(filename))
                    elseif key == 'ctrl-x' or key == 'ctrl-v' or key == 'ctrl-t' then
                        vim.cmd(action)
                    end
                    if key == 'ctrl-q' or key == 'ctrl-l' then
                        vim.cmd('silent keepjumps keepalt ' .. excmd)
                        table.insert(items, {
                            filename = vim.fn.expand('%'),
                            lnum = vim.fn.line('.'),
                            text = vim.fn.getline('.'),
                        })
                    else
                        vim.cmd('silent ' .. excmd)
                    end
                end
            end, debug.traceback)

            vim.o.magic, vim.o.wrapscan, vim.o.autochdir = magic, wrapscan, autochdir

            if not ok then
                error(err)
            end

            if #items > 0 then
                local what = { title = 'Tags', items = items }
                if key == 'ctrl-q' then
                    setqflist(what)
                elseif key == 'ctrl-l' then
                    setqflist(what, true)
                end
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            tag_delimiter,
            '--with-nth',
            '4..',
            '--prompt',
            'Tags> ',
            '--expect',
            expect_keys({
                extra = { 'ctrl-q', 'ctrl-l' },
                include_defaults = true,
            }),
            '--header',
            ':: CTRL-Q (send to quickfix), CTRL-L (send to loclist)',
            '--preview',
            'center="$([[ {2} =~ ^[0-9]+$ ]] && echo {2} || nvim -n --headless -u NONE -i NONE -c "set nomagic" -c {2} -c "echo line(\'.\')" -c "q" {1} 2>&1)"; \
            start_line="$(( center - FZF_PREVIEW_LINES / 2))"; \
            (( start_line <= 0 )) && start_line=1; \
            end_line="$(( start_line + FZF_PREVIEW_LINES - 1 ))";'
            .. bat_prefix .. ' --line-range="$start_line:$end_line" --highlight-line="$center" -- {1}',
            '--bind',
            make_label_bind('{3} \\| ' .. tildefy_home_expr('{1}')), -- show "tagname | filename" on the preview label
        }),
    }

    local function tags_build_entries()
        local entries = {}

        for _, tagfile in ipairs(tagfiles) do
            tagfile = vim.fn.fnamemodify(tagfile, ':p')
            local tag_dir = vim.fn.fnamemodify(tagfile, ':h')
            local file_cache = {}

            for line in io_utils.read_file(tagfile):gmatch('[^\n]*\n') do
                if not line:match('^!_TAG_') then
                    local tagname, filename, excmd = line:match('([^\t]+)\t([^\t]+)\t(.*);"')

                    local info = file_cache[filename]
                    if not info then
                        info = {
                            path = filename:match('^/') and filename or (tag_dir .. '/' .. filename),
                            display = ansi_devicon(filename) .. ' '
                                .. ansi_string(vim.fn.fnamemodify(filename, ':~:.'), 'FzfFilename'),
                        }
                        file_cache[filename] = info
                    end

                    local fzf_line = string.format(
                        '%-30s %s%s',
                        tagname,
                        info.display,
                        excmd == '' and '' or (tonumber(excmd) == nil and ': ' .. ansi_string(excmd, 'FzfTagsPattern') or ': ' .. ansi_string(excmd, 'Number'))
                    )

                    entries[#entries + 1] = table.concat({
                        info.path,
                        excmd == '' and -1 or excmd,
                        tagname,
                        fzf_line,
                    }, tag_delimiter)
                end
            end
        end

        return entries
    end

    local function tags_source()
        local entries = tags_build_entries()
        emit(entries)
    end

    fzf(spec, tags_source)
end

function M.tags()
    run(tags)
end

--------------------------------------------------------------------------------
-- Buffer tags
--------------------------------------------------------------------------------

local function buffer_tags(from_resume)
    local bufnr = vim.api.nvim_get_current_buf()
    local filename = vim.api.nvim_buf_get_name(bufnr)

    if #filename == 0 then
        notify.warn('[FZF] Buffer tags is not available for unnamed buffer.')
        return
    end

    if vim.fn.filereadable(filename) == 0 then
        notify.warn('[FZF] Save the file first')
        return
    end

    if vim.bo[bufnr].modified then
        notify.warn('[FZF] Save the file first')
        return
    end

    local escaped_filename = shellescape(filename)

    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]
            local items = {}
            for i = 2, #lines do
                local lnum = lines[i]:match('^.*' .. tag_delimiter .. '(%d+)' .. tag_delimiter)
                lnum = tonumber(lnum)
                if key == 'ctrl-q' or key == 'ctrl-l' then
                    -- CTRL-Q, CTRL-L: send to quickfix or location list
                    table.insert(items, {
                        filename = filename,
                        lnum = lnum,
                        ---@diagnostic disable-next-line: param-type-mismatch
                        text = vim.api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, false)[1],
                    })
                else
                    -- ENTER/CTRL-X/CTRL-V/CTRL-T
                    local action = open_file_keymaps[key]
                    if action ~= 'edit' then
                        vim.cmd(action)
                    end
                    vim.cmd("normal! m'") -- save position to jumplist
                    vim.api.nvim_win_set_cursor(0, { lnum, 0 })
                    vim.cmd('normal! zvzz')
                end
            end

            if #items > 0 then
                local what = { title = 'Buffer Tags', items = items }
                if key == 'ctrl-q' then
                    setqflist(what)
                elseif key == 'ctrl-l' then
                    setqflist(what, true)
                end
            end
        end,
        options = get_fzf_opts(from_resume, {
            '--delimiter',
            tag_delimiter,
            '--with-nth',
            '3..',
            '--prompt',
            'Buffer Tags> ',
            '--expect',
            expect_keys({
                extra = { 'ctrl-q', 'ctrl-l' },
                include_defaults = true,
            }),
            '--header',
            ':: CTRL-Q (send to quickfix), CTRL-L (send to loclist)',
            '--preview',
            bat_prefix .. ' --highlight-line {2} -- ' .. escaped_filename,
            '--preview-window',
            '+{2}-/2',
            '--bind',
            make_label_bind(tildefy_home_expr(escaped_filename .. ':{2} \\({1}\\)')),
        }),
    }

    local function buffer_tags_source(session_id)
        local entries = {}
        vim.system({ 'ctags', '-f', '-', '--fields=+n', filename }, { text = true }, function(obj)
            if not is_active_session(session_id) then
                return
            end

            if obj.code ~= 0 then
                notify.error({ obj.stderr, obj.stdout })
                emit({})
                return
            end

            local output = obj.stdout or ''

            vim.schedule(function()
                if not is_active_session(session_id) then
                    return
                end

                for line in output:gmatch('[^\n]+') do
                    local tagname, excmd, lnum = line:match('([^\t]+)\t[^\t]+\t(.*);"\t.*line:(%d+)')
                    local fzf_line = string.format(
                        '%-30s%s',
                        tagname,
                        excmd == '' and '' or (tonumber(excmd) == nil and ' ' .. ansi_string(excmd, 'FzfTagsPattern') or ' ' .. ansi_string(excmd, 'Number'))
                    )
                    entries[#entries + 1] = table.concat({
                        tagname,
                        lnum,
                        fzf_line
                    }, tag_delimiter)
                end

                emit(entries)
            end)
        end)
    end

    fzf(spec, buffer_tags_source)
end

function M.buffer_tags()
    run(buffer_tags)
end

--------------------------------------------------------------------------------
-- INSERT mode completion
--------------------------------------------------------------------------------

-- Complete path (include files and dirs)
local function complete_path(from_resume)
    local prompt = format_dir_prompt(vim.uv.cwd())

    local winid = vim.api.nvim_get_current_win()
    local bufnr = vim.api.nvim_win_get_buf(winid)

    local spec = {
        ['sink*'] = function(lines)
            if not vim.api.nvim_win_is_valid(winid) or not vim.api.nvim_buf_is_valid(bufnr) then
                return
            end

            -- ENTER to insert the selected path at cursor
            local row, col = unpack(vim.api.nvim_win_get_cursor(winid))
            local line = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1]
            local after = #line > col and line:sub(col + 1) or ''
            local newline = line:sub(1, col) .. lines[1] .. after
            local newcol = col + #lines[1]

            vim.api.nvim_buf_set_lines(bufnr, row - 1, row, false, { newline })
            vim.api.nvim_win_set_cursor(winid, { row, newcol })
            vim.api.nvim_feedkeys('a', 'n', true)
        end,
        options = get_fzf_opts(from_resume, {
            '--no-multi',
            '--prompt',
            prompt,
            '--preview-window',
            'hidden',
            '--header',
            ':: ALT-/ (toggle absolute/relative)\n' ..
            ':: CWD: ' .. vim.uv.cwd(),
            '--bind',
            'ctrl-/:ignore',
            '--bind',
            'alt-/:transform:[[ ! $FZF_PROMPT =~ Absolute ]] && echo "reload(fd --absolute-path)+change-prompt(Absolute Paths> )" || echo "reload(fd)+change-prompt(' .. prompt .. ')"',
        }),
    }
    fzf(spec, 'fd ')
end

vim.keymap.set('i', '<C-x><C-f>', function()
    run(complete_path)
end)

--
-- vim.ui.select
--

---@generic T
---@param items T[]
---@param opts? table
---@param on_choice fun(item: T?, idx: integer?)
local function select(items, opts, on_choice)
    assert(type(on_choice) == 'function', 'on_choice must be a function')
    opts = opts or {}

    local title = opts.prompt or 'Select'
    title = title:gsub('^%s*', ''):gsub('[%s:]*$', '')

    local spec = {
        ['sink*'] = function(lines)
            local choice = lines[1] and tonumber(lines[1]:match('^%s*(%d+)%.')) or nil
            on_choice(choice and items[choice] or nil, choice)
        end,
        options = get_fzf_opts(nil, {
            '--no-multi',
            '--prompt',
            title .. '> ',
            '--preview-window',
            'hidden',
            '--bind',
            'ctrl-/:ignore',
        }, false),
        exit = function(code)
            -- fzf.vim skips sink* for exit codes >= 2, so report cancellation here
            if code >= 2 then
                on_choice(nil, nil)
            end
        end,
    }

    local function ui_select_build_entries()
        local num_hl = 'Number'
        local num_width = #tostring(math.max(#items, 1)) -- number of digits #items has
        local num_ansi_width = #ansi_string('', num_hl)
        local format_item = opts.format_item or tostring
        local kind = opts.kind
        local entries = {}

        for i, item in ipairs(items) do
            local formatted_item = format_item(item):gsub('[\r\n]+', ' ')
            if kind == 'codeaction' then
                local client = vim.lsp.get_client_by_id(item.ctx.client_id)
                if client then
                    formatted_item = formatted_item .. ' ' .. ansi_string('[' .. client.name .. ']', 'FzfDesc')
                end
            end
            entries[#entries + 1] = string.format(
                '%' .. num_width + num_ansi_width .. 's. %s',
                ansi_string(tostring(i), num_hl),
                formatted_item
            )
        end

        return entries
    end

    local function ui_select_source()
        local entries = ui_select_build_entries()
        emit(entries)
    end

    local prev_layout = vim.g.fzf_layout
    vim.g.fzf_layout = theme.make_select_layout(#items)

    fzf(spec, ui_select_source, { allow_empty = true })

    vim.g.fzf_layout = prev_layout
end

vim.ui.select = select

--------------------------------------------------------------------------------
-- APIs
--------------------------------------------------------------------------------

---Convert text to an ANSI escape sequence using a highlight group
---@param str string
---@param highlight string
---@return string
function M.ansi(str, highlight)
    return ansi_string(str, highlight)
end

---Run a custom fzf finder with static entries
---@param entries string[]
---@param action_map table<string, fun(selections: string[])> A map from a fzf key to its action
---@param opts? string[] fzf options
function M.fzf(entries, action_map, opts)
    opts = opts or {}
    local keys = {}
    for key, _ in pairs(action_map) do
        table.insert(keys, key)
    end
    local spec = {
        ['sink*'] = function(lines)
            local key = lines[1]
            local selections = {}
            for i = 2, #lines do
                selections[#selections + 1] = lines[i]
            end

            local action = action_map[key]
            if action then
                action(selections)
            end
        end,
        options = get_fzf_opts(false, vim.list_extend({
            '--expect',
            expect_keys({
                extra = keys,
                include_defaults = false,
            }),
        }, opts), false),
    }

    local function source()
        emit(entries)
    end

    fzf(spec, source)
end

M.actions = actions

return M
