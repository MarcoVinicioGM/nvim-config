-- Keymaps are automatically loaded on the VeryLazy event
-- Default keymaps that are always set: https://github.com/LazyVim/LazyVim/blob/main/lua/lazyvim/config/keymaps.lua
-- Add any additional keymaps here
--
-- -- lua/config/keymaps.lua

-- Line Diagnostics (moved from LazyVim's <leader>cd to avoid conflict) -- REMOVED
-- vim.keymap.set("n", "<leader>ld", vim.diagnostic.open_float, { desc = "Line Diagnostics" })

-- <leader>lj and <leader>lk REMOVED

-- Quit any window (like the error panel) easily with 'q'
vim.keymap.set("n", "<leader>q", function() Snacks.bufdelete() end, { desc = "Close Buffer" })
vim.keymap.set("n", "<leader>w", "<C-w>q", { desc = "Close Window (Split)" })
-- -- Paste this into lua/config/keymaps.lua

-- Custom Command: Sparse Checkout (Clone Specific Folders)
vim.api.nvim_create_user_command("GitCloneSparse", function()
  local url = vim.fn.input("Repo URL: ")
  if url == "" then
    return
  end

  -- Extract repo name
  local name = url:match("([^/]+)%.git$") or url:match("([^/]+)$")

  vim.notify("Initializing sparse clone for " .. name .. "...", vim.log.levels.INFO)

  -- 1. Clone metadata only (blocking, but fast because of --no-checkout)
  vim.fn.system({ "git", "clone", "--filter=blob:none", "--no-checkout", url, name })

  -- 2. Ask user which folder to checkout
  local folder = vim.fn.input("Folder to checkout (e.g. src/): ")
  if folder == "" then
    folder = "."
  end -- Default to root if empty

  -- 3. Configure sparse-checkout and checkout (Async)
  vim.fn.jobstart(string.format("cd %s && git sparse-checkout set %s && git checkout", name, folder), {
    on_exit = function(_, code)
      if code == 0 then
        vim.notify("Sparse clone ready in ./" .. name, vim.log.levels.INFO)
      else
        vim.notify("Sparse checkout failed. Check folder path.", vim.log.levels.ERROR)
      end
    end,
  })
end, {})

-- Keybinding for the command (Optional)
vim.keymap.set("n", "<leader>gs", "<cmd>GitCloneSparse<cr>", { desc = "Git Sparse Clone" })

-- NOTE: .NET Build moved to roslyn.lua (<leader>cb) for vsplit terminal output

-- ==================== GIT KEYMAPS ====================
-- Fix unnecessary uppercase in git browse commands
-- LazyVim uses gB for browse (open) and gY for browse (copy)
-- Remap to lowercase since uppercase is unnecessary shift

-- Delete LazyVim's uppercase versions if they exist
pcall(vim.keymap.del, "n", "<leader>gB")
pcall(vim.keymap.del, "n", "<leader>gY")

-- Remap to lowercase
vim.keymap.set("n", "<leader>go", function()
  local LazyVimUtil = require("lazyvim.util")
  LazyVimUtil.lazygit.browse()
end, { desc = "Git Browse (Open)" })

-- Force a "Project Health Check" -- REMOVED
-- vim.keymap.set("n", "<leader>XP", function()
--   require("trouble").toggle({ mode = "workspace_diagnostics" })
-- end, { desc = "Project Health Check" })

-- ============================================================================
-- DIAGNOSTIC NAVIGATION (Critical Errors Only)
-- ============================================================================

-- Jump to NEXT "Red" Error (Severity 1)
vim.keymap.set("n", "]e", function()
  vim.diagnostic.goto_next({ severity = vim.diagnostic.severity.ERROR })
  vim.cmd("norm! zz") -- Center screen
end, { desc = "Next Critical Error" })

-- Jump to PREV "Red" Error (Severity 1)
vim.keymap.set("n", "[e", function()
  vim.diagnostic.goto_prev({ severity = vim.diagnostic.severity.ERROR })
  vim.cmd("norm! zz") -- Center screen
end, { desc = "Prev Critical Error" })

vim.keymap.set("n", "<leader>gy", function()
  local LazyVimUtil = require("lazyvim.util")
  LazyVimUtil.lazygit.browse({ open = false })
end, { desc = "Git Browse (Copy URL)" })

-- Remove <leader>K (Keywordprg) - Native 'K' is sufficient
pcall(vim.keymap.del, "n", "<leader>K")

-- Explorer Mappings (Cleaned up)
vim.keymap.set("n", "<leader>e", function() Snacks.explorer() end, { desc = "Explorer (Root)" })
vim.keymap.set("n", "<leader>E", function() Snacks.explorer({ cwd = true }) end, { desc = "Explorer (CWD)" })

-- Remove old fe/fE mappings if they exist
pcall(vim.keymap.del, "n", "<leader>fe")
pcall(vim.keymap.del, "n", "<leader>fE")

