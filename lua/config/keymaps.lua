-- Keymaps are automatically loaded on the VeryLazy event
-- Default keymaps that are always set: https://github.com/LazyVim/LazyVim/blob/main/lua/lazyvim/config/keymaps.lua
-- Add any additional keymaps here
--
-- -- lua/config/keymaps.lua

-- "g" + "j" = Go to Next Error
vim.keymap.set("n", "gj", function()
  vim.diagnostic.goto_next({ severity = nil }) -- Jumps to any error/warning
  vim.cmd("norm! zz") -- Centers the screen on the error
end, { desc = "Next Error/Warning" })

-- "g" + "k" = Go to Previous Error
vim.keymap.set("n", "gk", function()
  vim.diagnostic.goto_prev({ severity = nil })
  vim.cmd("norm! zz") -- Centers the screen
end, { desc = "Prev Error/Warning" })

-- Quit any window (like the error panel) easily with 'q'
vim.keymap.set("n", "<leader>q", ":q<cr>", { desc = "Close Window" })
