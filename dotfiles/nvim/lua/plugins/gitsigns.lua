local function jump_change(keys, direction)
    return function()
        local count = vim.v.count1
        if vim.wo.diff then
            vim.cmd.normal({ args = { count .. keys }, bang = true })
            return
        end
        require("gitsigns").nav_hunk(direction, { count = count, target = "all" })
    end
end

return {
    "lewis6991/gitsigns.nvim",
    version = "*",
    event = { "BufReadPre", "BufNewFile" },
    cmd = "Gitsigns",
    keys = {
        { "[c", jump_change("[c", "prev"), desc = "Previous Git change" },
        { "]c", jump_change("]c", "next"), desc = "Next Git change" },
        {
            "<leader>gs",
            function()
                local enabled = require("gitsigns").toggle_signs()
                vim.notify(enabled and "Git signs on" or "Git signs off")
            end,
            desc = "Toggle Git signs",
        },
        { "<leader>gb", ":Gitsigns change_base global=true ", desc = "Set the Git signs base globally" },
    },
    opts = {
        signcolumn = false,
    },
}
