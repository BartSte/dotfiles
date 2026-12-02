return {
    "dlyongemallo/diffview-plus.nvim",
    version = "*",
    cmd = {
        "DiffviewOpen",
        "DiffviewClose",
        "DiffviewFocusFiles",
        "DiffviewRefresh",
        "DiffviewToggleFiles",
    },
    keys = {
        {
            "<leader>gy",
            ":DiffviewOpen ",
            desc = "Review Git changes",
        },
    },
    opts = function()
        local actions = require("diffview.actions")

        local function navigation()
            return {
                {
                    "n",
                    "]q",
                    actions.select_next_entry,
                    { desc = "Open the next changed file" },
                },
                {
                    "n",
                    "[q",
                    actions.select_prev_entry,
                    { desc = "Open the previous changed file" },
                },
                {
                    "n",
                    "]Q",
                    actions.select_last_entry,
                    { desc = "Open the last changed file" },
                },
                {
                    "n",
                    "[Q",
                    actions.select_first_entry,
                    { desc = "Open the first changed file" },
                },
            }
        end

        return {
            enhanced_diff_hl = true,
            view = {
                default = {
                    layout = "diff2_horizontal",
                    focus_diff = true,
                },
            },
            hooks = {
                diff_buf_win_enter = function(_, winid, context)
                    if not context.layout_name:match("^diff2_") then
                        return
                    end

                    vim.api.nvim_win_call(winid, function()
                        if context.symbol == "a" then
                            vim.opt_local.winhighlight:append({
                                DiffChange = "DiffviewDiffAddAsDelete",
                                DiffText = "DiffviewRemovedText",
                                DiffTextAdd = "DiffviewRemovedText",
                            })
                        else
                            vim.opt_local.winhighlight:append({
                                DiffChange = "DiffviewDiffAdd",
                                DiffText = "DiffTextAdd",
                            })
                        end
                    end)
                end,
            },
            file_panel = {
                listing_style = "list",
                win_config = {
                    position = "bottom",
                    height = 10,
                },
            },
            keymaps = {
                view = navigation(),
                file_panel = navigation(),
            },
        }
    end,
}
