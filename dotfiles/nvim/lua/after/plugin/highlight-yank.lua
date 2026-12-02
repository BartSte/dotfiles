local flash = require("helpers.selection_flash")

vim.api.nvim_create_autocmd("TextYankPost", {
    group = vim.api.nvim_create_augroup("HighlightYank", { clear = true }),
    callback = function(args)
        local event = vim.v.event
        if event.operator ~= "y" or event.regtype == "" or vim.fn.reg_executing() ~= "" then return end

        local region = vim.fn.getregionpos(vim.fn.getpos("'["), vim.fn.getpos("']"), {
            type = event.regtype,
            exclusive = false,
            eol = true,
        })
        flash.show(args.buf, region, event.regtype, "yank")
    end,
})
