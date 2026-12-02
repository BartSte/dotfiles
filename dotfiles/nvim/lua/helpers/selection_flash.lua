local M = {}

local namespace = vim.api.nvim_create_namespace("SelectionFlash")
local timer, active_buffer
local styles = {
    yank = { group = "HighlightedyankRegion", fallback = "IncSearch", timeout = 200 },
    codex = { group = "CodexSentRegion", fallback = "Search", timeout = 300 },
}

local function clear()
    if active_buffer and vim.api.nvim_buf_is_loaded(active_buffer) then
        vim.api.nvim_buf_clear_namespace(active_buffer, namespace, 0, -1)
    end
    active_buffer = nil
end

function M.show(buffer, region, selection_type, action)
    if #region == 0 or not vim.api.nvim_buf_is_loaded(buffer) then return end
    if timer and not timer:is_closing() then timer:close() end
    clear()
    active_buffer = buffer

    local style = styles[action]
    local group = vim.fn.hlexists(style.group) == 1 and style.group or style.fallback
    local function mark(first, last, linewise)
        vim.api.nvim_buf_set_extmark(buffer, namespace, first[2] - 1, linewise and 0 or first[3] - 1, {
            end_row = linewise and last[2] or last[2] - 1,
            end_col = linewise and 0 or last[3],
            hl_group = group,
            hl_eol = linewise,
            priority = vim.hl.priorities.user,
            strict = false,
        })
    end

    if selection_type == "V" or selection_type == "v" then
        mark(region[1][1], region[#region][2], selection_type == "V")
    else
        for _, segment in ipairs(region) do
            mark(segment[1], segment[2], false)
        end
    end
    timer = vim.defer_fn(clear, style.timeout)
end

return M
