-- Options are automatically loaded before lazy.nvim startup
-- Default options that are always set: https://github.com/LazyVim/LazyVim/blob/main/lua/lazyvim/config/options.lua
-- Add any additional options here
--
-- vim.opt.cursorline = true
vim.opt.cursorcolumn = true
vim.opt.termguicolors = true
vim.opt.listchars:append("eol:↴")

-- Options are automatically loaded before lazy.nvim startup
-- Default options that are always set: https://github.com/LazyVim/LazyVim/blob/main/lua/lazyvim/config/options.lua
-- Add any additional options here
--
vim.opt.cursorcolumn = true
vim.opt.termguicolors = true
vim.opt.listchars:append("eol:↴")

-- Force comment highlighting to be visible
vim.api.nvim_create_autocmd("ColorScheme", {
  pattern = "*",
  callback = function()
    vim.api.nvim_set_hl(0, "Comment", { fg = "#FFFF00", bold = true, italic = false })
    vim.api.nvim_set_hl(0, "@comment", { fg = "#FFFF00", bold = true, italic = false })
  end,
})
