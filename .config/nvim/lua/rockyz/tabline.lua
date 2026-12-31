-- Render the tabline with per-tab metadata and a centered viewport.
--
-- The structure of each tab:
-- Indicator Tab_number. Icon Title Modification_indicator
--                        ^     ^
--                        |_____|
--                           |_____ build_title_section()

local M = {}

local icons = require('rockyz.icons')
local special_filetypes = require('rockyz.special_filetypes')
local diagnostic_utils = require('rockyz.utils.diagnostic')

local has_devicons, devicons = pcall(require, 'nvim-web-devicons')

---@type table<string, boolean>
local icon_highlight_cache = {}

local icon_highlight_augroup = vim.api.nvim_create_augroup('rockyz.tabline.icon_highlight', { clear = true })

vim.api.nvim_create_autocmd('ColorScheme', {
    group = icon_highlight_augroup,
    callback = function()
        icon_highlight_cache = {}
    end,
})

---@class TablineSection
---@field formatted string Text with tabline format sequences (e.g., highlight group %#...#, mouse
---click targets %iT, etc)
---@field visible string Plain visible text used for width calculation. Format sequences are removed.

---@param winid integer
---@param bufnr integer
---@param filetype string
---@return rockyz.SpecialFiletype|nil
local function find_special_filetype(winid, bufnr, filetype)
    local win_type = vim.fn.win_gettype(winid)
    local bufname = vim.api.nvim_buf_get_name(bufnr)

    if win_type == 'loclist' then
        return special_filetypes.loclist
    end

    if win_type == 'command' then
        return special_filetypes.cmdwin
    end

    if bufname == '' then
        return special_filetypes.noname
    end

    return special_filetypes[filetype]
end

---Create a centered viewport around the current tab
---@param current integer Current tabpage index
---@param total integer Total number of tabpages
---@param get_width fun(index: integer): integer
---@param available_width integer Maximum width for the tab area
---@return integer left The tabpage number of the leftmost tab of the viewport
---@return integer right The tabpage number of the rightmost tab of the viewport
local function compute_viewport(current, total, get_width, available_width)
    local left_indicator_width = vim.api.nvim_strwidth(icons.misc.left_double_chevron .. '  ')
    local right_indicator_width = vim.api.nvim_strwidth(icons.misc.right_double_chevron)

    local left, right = current, current

    -- Reserve space for overflow indicators while tabs are hidden on either side
    local used_width = get_width(current)
        + (left > 1 and left_indicator_width or 0)
        + (right < total and right_indicator_width or 0)

    while true do
        local expanded = false

        -- Reclaim the left indicator's width when reaching the first tab
        if left > 1 then
            local extra_width = get_width(left - 1) - (left == 2 and left_indicator_width or 0)
            if used_width + extra_width <= available_width then
                left = left - 1
                used_width = used_width + extra_width
                expanded = true
            end
        end

        -- Reclaim the right indicator's width when reaching the last tab
        if right < total then
            local extra_width = get_width(right + 1) - (right == total - 1 and right_indicator_width or 0)
            if used_width + extra_width <= available_width then
                right = right + 1
                used_width = used_width + extra_width
                expanded = true
            end
        end

        if not expanded then
            break
        end
    end

    return left, right
end

---@param text string
---@return integer
local function display_width(text)
    return vim.api.nvim_strwidth(text)
end

---Return the highlight for the highest diagnostic severity in the tabpage
---@param tabpage integer
---@param is_current boolean
---@return string?
local function get_diagnostic_highlight(tabpage, is_current)
    local has_warn = false
    local severity = vim.diagnostic.severity

    for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(tabpage)) do
        local bufnr = vim.api.nvim_win_get_buf(winid)
        local counts = diagnostic_utils.count(bufnr)

        if (counts[severity.ERROR] or 0) > 0 then
            return is_current and 'TabErrorActive' or 'TabError'
        end

        if (counts[severity.WARN] or 0) > 0 then
            has_warn = true
        end
    end

    if has_warn then
        return is_current and 'TabWarnActive' or 'TabWarn'
    end
end

---@param index integer
---@param is_current boolean
---@param tab_highlight string
---@return TablineSection
local function build_indicator(index, is_current, tab_highlight)
    local indicator_highlight = is_current and 'TabIndicatorActive' or 'TabIndicatorInactive'
    return {
        formatted = string.format(
            '%%%sT%%#%s#%s%%#%s#',
            index,
            indicator_highlight,
            icons.block.left_one_quarter,
            tab_highlight
        ),
        visible = icons.block.left_one_quarter,
    }
end

---@param index integer
---@return TablineSection
local function build_number(index)
    local text = index .. '.'
    return {
        formatted = text,
        visible = text,
    }
end

---Ensure the highlight group for a devicon exists.
---The foreground color is taken from nvim-web-devicons. The background and text attributes are
---inherited from the title highlight group.
---@param icon_highlight string
---@param base_highlight string
---@param icon_color string
local function ensure_icon_highlight(icon_highlight, base_highlight, icon_color)
    if icon_highlight_cache[icon_highlight] then
        return
    end
    local base_highlight_definition = vim.api.nvim_get_hl(0, {
        name = base_highlight,
        link = false,
    })
    base_highlight_definition.fg = icon_color
    vim.api.nvim_set_hl( 0, icon_highlight, base_highlight_definition)
    icon_highlight_cache[icon_highlight] = true
end

---Build the icon/title section for a tab
---@param winid integer Window id
---@param is_current boolean Whether the tabpage is the current one
---@param title_highlight string Highlight group used for the title
---@return TablineSection
local function build_title_section(winid, is_current, title_highlight)
    local bufnr = vim.api.nvim_win_get_buf(winid)
    local bufname = vim.api.nvim_buf_get_name(bufnr)
    local filetype = vim.bo[bufnr].filetype

    -- For special filetypes, e.g., fzf or term
    local special = find_special_filetype(winid, bufnr, filetype)
    if special then
        local icon = special.icon
        local icon_highlight = is_current and 'TabDefaultIconActive' or 'TabDefaultIcon'
        local title = special.title
        local formatted_title = title:gsub('%%', '%%%%')
        return {
            formatted = string.format(
                '%%#%s#%s%%#%s# [%s]',
                icon_highlight,
                icon,
                title_highlight,
                formatted_title
            ),
            visible = string.format('%s [%s]', icon, title),
        }
    end

    -- For normal filetype
    local title = vim.fn.fnamemodify(bufname, ':t')
    if filetype == 'git' then
        title = 'Git'
    end
    if vim.wo[winid].diff then
        title = title .. '[diff]'
    end
    local formatted_title = title:gsub('%%', '%%%%')
    if has_devicons then
        local icon, icon_color = devicons.get_icon_color_by_filetype(filetype, { default = true })
        local icon_highlight = string.format('TabIcon%s-%s', is_current and 'Active' or '', filetype)

        ensure_icon_highlight(icon_highlight, title_highlight, icon_color)

        return {
            formatted = string.format(
                '%%#%s#%s%%#%s# %s',
                icon_highlight,
                icon,
                title_highlight,
                formatted_title
            ),
            visible = icon .. ' ' .. title,
        }
    end

    return {
        formatted = string.format('%%#%s#%s %s', title_highlight, icons.misc.file, formatted_title),
        visible = icons.misc.file .. ' ' .. title,
    }
end

---@param parts string[]
---@param visible_parts string[]
---@param section TablineSection
local function append_section(parts, visible_parts, section)
    if section.formatted == '' and section.visible == '' then
        return
    end
    table.insert(parts, section.formatted)
    table.insert(visible_parts, section.visible)
end

---@param index integer
---@param tabpage integer
---@param current_tabpage integer
---@return TablineSection
local function build_tab(index, tabpage, current_tabpage)
    local winid = vim.api.nvim_tabpage_get_win(tabpage)
    local bufnr = vim.api.nvim_win_get_buf(winid)
    local is_current = tabpage == current_tabpage
    local tab_highlight = is_current and 'TabLineSel' or 'TabLine'

    -- Formatted sections contain tabline format sequences
    local parts = {}
    -- Visible sections (i.e., plain text) are used for width calculation
    local visible_parts = {}

    -- Indicator is the vertical bar on the leftmost of each tab
    -- %iT label at the beginning of each tab is used for mouse click
    local indicator = build_indicator(index, is_current, tab_highlight)
    append_section(parts, visible_parts, indicator)

    -- Tab number
    local number = build_number(index)
    append_section(parts, visible_parts, number)

    -- Icon and title
    local title_highlight = get_diagnostic_highlight(tabpage, is_current) or tab_highlight
    local title = build_title_section(winid, is_current, title_highlight)
    append_section(parts, visible_parts, title)

    -- Modification indicator
    if vim.bo[bufnr].modified then
        append_section(parts, visible_parts, {
            formatted = string.format('%%#%s#[+]%%#%s#', title_highlight, tab_highlight),
            visible = '[+]',
        })
    end

    return {
        formatted = string.format(
            '%%#%s#%s ',
            tab_highlight,
            table.concat(parts, ' ')
        ),
        visible = table.concat(visible_parts, ' ') .. ' ',
    }
end

---@return string
function M.render()
    local tabpages = vim.api.nvim_list_tabpages()
    local current_tabpage = vim.api.nvim_get_current_tabpage()

    local total = #tabpages
    local current_tab_index = vim.api.nvim_tabpage_get_number(current_tabpage)

    ---@type table<integer, TablineSection>
    local tabs = {}

    ---@type table<integer, integer>
    local widths = {}

    ---Build tabs lazily as the viewport expands, and cache their widths for this render
    ---@param index integer
    ---@return integer
    local function get_width(index)
        if not widths[index] then
            local tab = build_tab(index, tabpages[index], current_tabpage)
            tabs[index] = tab
            widths[index] = display_width(tab.visible)
        end
        return widths[index]
    end

    local count = string.format('[%s/%s]', current_tab_index, total)
    local count_width = display_width(count)

    local available_width = vim.o.columns - count_width

    local left, right = compute_viewport(current_tab_index, total, get_width, available_width)
    local has_left = left > 1
    local has_right = right < total

    -- Assemble the final tabline string:
    -- [optional 󰄽] [tab1] [tab2] ... [tabn] [optional 󰄾]          [right-aligned count]
    local tabline = {}
    if has_left then
        table.insert(tabline, "%#TabLineFill#" .. icons.misc.left_double_chevron .. '  ')
    end
    for i = left, right do
        table.insert(tabline, tabs[i].formatted)
    end
    if has_right then
        table.insert(tabline, "%#TabLineFill#" .. icons.misc.right_double_chevron)
    end

    table.insert(tabline, "%#TabLineFill#%=" .. count)
    table.insert(tabline, "%#TabLineFill#%T")
    return table.concat(tabline)
end

vim.o.showtabline = 2
vim.o.tabline = "%{%v:lua.require('rockyz.tabline').render()%}"

return M
