-- ~/.config/nvim/lua/lsu/autocmds.lua
-- Autocommands

local augroup = vim.api.nvim_create_augroup
local autocmd = vim.api.nvim_create_autocmd

-- Highlight on yank
augroup("YankHighlight", { clear = true })
autocmd("TextYankPost", {
  group = "YankHighlight",
  callback = function()
    vim.highlight.on_yank({ higroup = "Search", timeout = 200 })
  end,
})

-- Auto-resize windows
augroup("ResizeWindows", { clear = true })
autocmd("VimResized", {
  group = "ResizeWindows",
  callback = function()
    vim.cmd("wincmd =")
  end,
})

-- Return to last position
augroup("LastPosition", { clear = true })
autocmd("BufReadPost", {
  group = "LastPosition",
  callback = function()
    if vim.fn.line("'\"") > 0 and vim.fn.line("'\"") <= vim.fn.line("$") then
      vim.cmd("normal! g`\"")
    end
  end,
})

-- Relative number toggle - SHOW relative in focused window
augroup("RelativeNumber", { clear = true })
-- Use separate autocmd for each event (not a comma-separated string)
autocmd({ "BufEnter", "FocusGained", "InsertLeave" }, {
  group = "RelativeNumber",
  callback = function()
    vim.opt.relativenumber = true
  end,
})
-- Hide relative in unfocused window
autocmd({ "BufLeave", "FocusLost", "InsertEnter" }, {
  group = "RelativeNumber",
  callback = function()
    vim.opt.relativenumber = false
  end,
})

