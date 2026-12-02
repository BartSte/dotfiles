local checkout = vim.fn.expand("~/code/personal/lua/nvim-project-marks")

return {
    'BartSte/nvim-project-marks',
    dir = vim.fn.isdirectory(checkout) == 1 and checkout or nil,
    event = "VeryLazy",
    config = function()
        require('config.projectmarks')
    end,
}
