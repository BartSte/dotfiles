vim.filetype.add({
    extension = {
        txt = "text",
    },
})

vim.api.nvim_create_autocmd("FileType", {
    group = vim.api.nvim_create_augroup("JsonIndentation", { clear = true }),
    pattern = { "json", "jsonc" },
    callback = function()
        vim.opt_local.expandtab = true
        vim.opt_local.tabstop = 2
        vim.opt_local.shiftwidth = 2
        vim.opt_local.softtabstop = 2
    end,
})

vim.g.mapleader = " "
vim.g.maplocalleader = ","
vim.opt.autoindent = true
vim.opt.cmdheight = 0
-- Set the global status line before Kanagawa generates its highlights.
vim.opt.laststatus = 3
vim.opt.winborder = "rounded"
vim.opt.winblend = 0
vim.opt.pumblend = 0
vim.opt.scrolloff = 5
vim.opt.sidescrolloff = 8
vim.opt.colorcolumn = ""
vim.opt.colorcolumn = "+1"
vim.opt.conceallevel = 2
vim.opt.concealcursor = ""
vim.opt.cursorline = true
vim.opt.diffopt:remove("linematch:40")
vim.opt.diffopt:append({
    "vertical",
    "iblank",
    "closeoff",
    "algorithm:histogram",
    "linematch:60",
})
vim.opt.expandtab = true
vim.opt.ignorecase = true
vim.opt.mouse = ""
vim.opt.number = true
vim.opt.relativenumber = true
vim.opt.pumheight = 10
vim.opt.pumwidth = 15
vim.opt.shiftwidth = 4
vim.opt.shortmess:append("flmnxoOAI")
vim.opt.showcmd = true
vim.opt.showmode = false
vim.opt.signcolumn = "auto:1"
vim.opt.smartcase = true
vim.opt.smarttab = true
vim.opt.softtabstop = 4
vim.opt.spell = false
vim.opt.spelllang = "en,nl"
vim.opt.swapfile = false
vim.opt.textwidth = 0
vim.opt.timeout = false
vim.opt.updatetime = 750
vim.opt.wildmenu = false
vim.opt.wrap = false
vim.opt.writebackup = false
local path = require("helpers.path")
vim.ui.open = require("helpers.platform").open

local dotfiles_nvim = path.join(path.home(), "dotfiles", "nvim")
if vim.fn.isdirectory(path.join(dotfiles_nvim, "queries")) == 1 then
    vim.opt.runtimepath:append(dotfiles_nvim)
end

vim.opt.foldmethod = "manual"
vim.opt.foldtext = "v:lua.FoldText()"
vim.opt.foldlevel = 99
vim.opt.foldlevelstart = 99

if vim.fn.has("termguicolors") then
    vim.opt.termguicolors = true
end

vim.cmd("set fillchars=fold:\\ ")
vim.cmd("let &t_SI = \"\\e[6 q\"")
vim.cmd("let &t_SR = \"\\e[4 q\"")
vim.cmd("let &t_EI = \"\\e[2 q\"")
