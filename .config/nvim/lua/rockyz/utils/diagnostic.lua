local M = {}

---Cache diagnostic counts per buffer so frequently rendered UI components can share the results
---without repeatedly traversing diagnostics.
---@type table<integer, table<integer, integer>>
local counts_by_bufnr = {}

vim.api.nvim_create_autocmd({ 'DiagnosticChanged', 'BufWipeout' }, {
    group = vim.api.nvim_create_augroup('rockyz.utils.diagnostic', { clear = true }),
    callback = function(event)
        counts_by_bufnr[event.buf] = nil
    end,
})

---Return cached diagnostic counts. Treat the returned table as read-only.
---@param bufnr integer
---@return table<integer, integer>
function M.count(bufnr)
    bufnr = bufnr == 0 and vim.api.nvim_get_current_buf() or bufnr

    local counts = counts_by_bufnr[bufnr]
    if not counts then
        counts = vim.diagnostic.count(bufnr)
        counts_by_bufnr[bufnr] = counts
    end

    return counts
end

return M
