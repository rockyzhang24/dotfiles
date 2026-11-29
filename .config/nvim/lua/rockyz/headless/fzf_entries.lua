-- Get input lines from stdin. Decorate each line, e.g., prepend a devicon to the filename in each
-- line or add ANSI colors to text, then write processed lines to stdout.

local M = {}

vim.cmd.packadd('nvim-web-devicons')

local devicons = require('nvim-web-devicons')
local color = require('rockyz.utils.color')

---@type table<string, string> Maps highlight group names to ANSI escape codes
local ansi_code_by_highlight = {}

---@param text string
---@param highlight_group string
---@return string
local function colorize_with_ansi(text, highlight_group)
    if not ansi_code_by_highlight[highlight_group] then
        ansi_code_by_highlight[highlight_group] = color.hl2ansi(highlight_group)
    end
    return ansi_code_by_highlight[highlight_group] .. text .. '\x1b[m'
end

---@param filename string
---@return string
local function get_ansi_icon(filename)
    local extension = filename:match('^.+%.(.+)$')
    local icon, highlight_group = devicons.get_icon(filename, extension, { default = true })
    return colorize_with_ansi(icon, highlight_group)
end

-- Input from `git worktree list -- porcelain -z`:
--   worktree <path>\0HEAD <full_sha>\0branch refs/heads/<branch>\0\0
--   worktree <path>\0HEAD <full_sha>\0detached\0\0
-- Each fzf entry is one line with three TAB-separated fields:
--   <path>\t<full_sha>\t<path> <short_sha> [<branch>]
--   <path>\t<full_sha>\t<path> <short_sha> (detached HEAD)
-- fzf displays field 3. Actions use field 1, and the preview uses fields 1 and 2.
local function write_worktree_entries()
    for record in io.read('*a'):gmatch('(.-)%z%z') do
        local path = record:match('^worktree ([^%z]+)')
        local head = record:match('%zHEAD ([^%z]+)')
        local branch = record:match('%zbranch refs/heads/([^%z]+)')

        if path and head and not path:find('[\t\r\n]') then
            local label = branch and ('[' .. branch .. ']') or '(detached HEAD)'
            io.write(('%s\t%s\t%s  %.7s  %s\n'):format(path, head, path, head, label))
        end
    end
end

-- Input from `git status --porcelain -z`, where X is the index status and Y is the worktree status:
--   (1) Ordinary entry: XY <path>\0
--   (2) Rename or copy: XY <new_path>\0<old_path>\0
--
-- Output to fzf, one entry per line:
--   (1) [XY] <icon> <path>\t<path>
--   (2) [XY] <old_icon> <old_path> -> <new_icon> <new_path>\t<new_path>
--
-- Only staged renames (X = R) append `\t<old_path>` as the third field, so unstage and reset can
-- act on both paths.
local function write_git_status_entries()
    local next_field = io.read('*a'):gmatch('([^%z]*)%z')

    for record in next_field do
        local staged = record:sub(1, 1)
        local unstaged = record:sub(2, 2)
        local path = record:sub(4)
        local old_path

        -- A rename or copy has a second path after the first NUL
        if (staged .. unstaged):find('[RC]') then
            old_path = next_field()
            if not old_path then
                break
            end
        end

        -- TAB and newlines are reserved by the output format
        if path ~= '' and not path:find('[\t\r\n]') and not (old_path and old_path:find('[\t\r\n]')) then
            local display = get_ansi_icon(path) .. ' ' .. path
            if old_path then
                display = get_ansi_icon(old_path) .. ' ' .. old_path .. ' -> ' .. display
            end

            local staged_indicator = colorize_with_ansi(staged, 'GitStatusStaged')
            local unstaged_indicator = colorize_with_ansi(unstaged, 'GitStatusUnstaged')
            local entry = ('[%s%s]  %s\t%s'):format(staged_indicator, unstaged_indicator, display, path)

            if staged == 'R' and old_path then
                entry = entry .. '\t' .. old_path
            end

            io.write(entry .. '\n')
        end
    end
end

---@param source string Input source name used to select the line format
function M.write_entries(source)

    -- git worktree list --porcelain -z separates fields with \0 and ends each record with \0\0.
    if source == 'git_worktrees' then
        return write_worktree_entries()
    elseif source == 'git_status' then
        return write_git_status_entries()
    end

    local cwd = vim.uv.cwd()
    local has_dotfile_changes

    -- Other sources use newline-delimited records
    for line in io.lines() do
        local output_line
        if source == 'fd' then
            -- line is a filename
            -- output: <icon> <filename>\t<absolute_path>
            local ansi_icon = get_ansi_icon(line)
            output_line = ansi_icon .. ' ' .. line .. '\t' .. cwd .. '/' .. line
        elseif source == 'ls_gitfiles' then
            -- Entries come from ls-gitfiles (~/.config/bin/ls-gitfiles).
            --
            -- (1) Git status reports changes:
            -- Input:  <status_code> <display_name>\t<full_path>\t<relative_path>
            -- Output: <status_code> <icon> <display_name>\t<relative_path>\t<full_path>
            -- For a rename, <display_name> is "old_path -> new_path" and both path fields point to
            -- the destination. Unchanged rows are padded to align with status rows.
            --
            -- (2) Git status reports no changes:
            -- Input:  <relative_path>\t<full_path>\t<relative_path>
            -- Output: <icon> <relative_path>\t<relative_path>\t<full_path>
            --
            -- fzf displays field 1. Git commands use field 2, and opening a file uses field 3.
            local display, full_path, relative_path = unpack(vim.split(line, '\t', { plain = true }))
            -- The ESC (\x1b in hex) after '[' distinguishes a colored status from a bracketed filename.
            local status_code, display_name = display:match('^(%[\x1b[^%]]*%]) (.*)$')
            has_dotfile_changes = has_dotfile_changes or status_code ~= nil

            local label = get_ansi_icon(full_path) .. ' ' .. (display_name or relative_path)
            if has_dotfile_changes then
                label = (status_code or string.rep(' ', 4)) .. ' ' .. label
            end
            output_line = label .. '\t' .. relative_path .. '\t' .. full_path
        elseif source == 'git_lsfiles_fullname' then
            -- input line: <relative_path>\t<absolute_path>, where
            --   <relative_path> is the output of `git ls-files --full-name`
            --   <absolute_path> is <git_root>/<relative_path>
            -- Output: <icon> <relative_path>\t<relative_path>\t<absolute_path>
            local relative_path, absolute_path = unpack(vim.split(line, '\t'))
            local ansi_icon = get_ansi_icon(absolute_path)
            output_line = ansi_icon .. ' ' .. relative_path .. '\t' .. relative_path .. '\t' .. absolute_path
        else
            -- Preserve lines from unrecognized sources unchanged
            output_line = line
        end

        io.stdout:write(output_line .. '\n')
    end
end

return M
