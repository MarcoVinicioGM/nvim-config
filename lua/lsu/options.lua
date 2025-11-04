-- ~/.config/nvim/lua/lsu/options.lua
-- Core Neovim settings

vim.g.mapleader = " "
vim.g.maplocalleader = " "

vim.opt.number = true
vim.opt.relativenumber = true

vim.opt.tabstop = 2
vim.opt.shiftwidth = 2
vim.opt.expandtab = true
vim.opt.autoindent = true

vim.opt.ignorecase = true
vim.opt.smartcase = true
vim.opt.hlsearch = false
vim.opt.incsearch = true

vim.opt.termguicolors = true
vim.opt.signcolumn = "yes"
vim.opt.scrolloff = 8
vim.opt.sidescrolloff = 8
vim.opt.showmode = false

vim.opt.splitright = true
vim.opt.splitbelow = true

vim.opt.mouse = "a"
vim.opt.clipboard = "unnamedplus"

vim.opt.undofile = true
vim.opt.undodir = vim.fn.stdpath("data") .. "/undo"

vim.opt.lazyredraw = true
vim.opt.updatetime = 200

vim.opt.wildmenu = true
vim.opt.pumheight = 20
vim.opt.wildignore:append("*/node_modules/*,*/.git/*,*/dist/*,*.o,*.so")

vim.opt.foldmethod = "indent"
vim.opt.foldenable = false

vim.opt.completeopt = { "menu", "menuone", "noselect" }
