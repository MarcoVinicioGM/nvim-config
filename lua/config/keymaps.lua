-- Keymaps are automatically loaded on the VeryLazy event
-- Default keymaps that are always set: https://github.com/LazyVim/LazyVim/blob/main/lua/lazyvim/config/keymaps.lua
-- Add any additional keymaps here

-- Line Diagnostics (moved from LazyVim's <leader>cd to avoid conflict)
vim.keymap.set("n", "<leader>ld", vim.diagnostic.open_float, { desc = "Line Diagnostics" })

-- "g" + "j" = Go to Next Error/Warning (skip HINT/INFO such as Coach hints)
vim.keymap.set("n", "gj", function()
  vim.diagnostic.goto_next({ severity = { min = vim.diagnostic.severity.WARN } })
  vim.cmd("norm! zz") -- Centers the screen on the error
end, { desc = "Next Error/Warning" })

-- "g" + "k" = Go to Previous Error/Warning (skip HINT/INFO such as Coach hints)
vim.keymap.set("n", "gk", function()
  vim.diagnostic.goto_prev({ severity = { min = vim.diagnostic.severity.WARN } })
  vim.cmd("norm! zz") -- Centers the screen
end, { desc = "Prev Error/Warning" })

-- Close Buffer/Window
vim.keymap.set("n", "<leader>q", function()
  if package.loaded.snacks then
    require("snacks").bufdelete()
  else
    vim.cmd("bdelete")
  end
end, { desc = "Close Buffer" })
vim.keymap.set("n", "<leader>w", "<C-w>q", { desc = "Close Window (Split)" })

-- View/Buffer maps (always available, moved out of C# ft-lazy block)
vim.keymap.set("n", "<leader>vb", "<cmd>e #<cr>", { desc = "Switch to Other Buffer" })
vim.keymap.set("n", "<leader>vd", function()
  if package.loaded.snacks then
    require("snacks").bufdelete()
  else
    vim.cmd("bdelete")
  end
end, { desc = "Delete Buffer" })
vim.keymap.set("n", "<leader>vo", function()
  if package.loaded.snacks then
    require("snacks").bufdelete.other()
  end
end, { desc = "Delete Other Buffers" })
vim.keymap.set("n", "<leader>vD", "<cmd>:bd<cr>", { desc = "Delete Buffer and Window" })

-- Custom Command: Sparse Checkout (Clone Specific Folders)
vim.api.nvim_create_user_command("GitCloneSparse", function()
  local url = vim.fn.input("Repo URL: ")
  if url == "" then
    return
  end

  -- Extract repo name
  local name = url:match("([^/]+)%.git$") or url:match("([^/]+)$")

  vim.notify("Initializing sparse clone for " .. name .. "...", vim.log.levels.INFO)

  -- 1. Clone metadata only
  vim.fn.system({ "git", "clone", "--filter=blob:none", "--no-checkout", url, name })

  -- 2. Ask user which folder to checkout
  local folder = vim.fn.input("Folder to checkout (e.g. src/): ")
  if folder == "" then
    folder = "."
  end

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

vim.keymap.set("n", "<leader>gs", "<cmd>GitCloneSparse<cr>", { desc = "Git Sparse Clone" })

-- ==================== GIT KEYMAPS ====================
-- Remap to lowercase for convenience
pcall(vim.keymap.del, "n", "<leader>gB")
pcall(vim.keymap.del, "n", "<leader>gY")

vim.keymap.set("n", "<leader>go", function()
  require("lazyvim.util").lazygit.browse()
end, { desc = "Git Browse (Open)" })

vim.keymap.set("n", "<leader>gy", function()
  require("lazyvim.util").lazygit.browse({ open = false })
end, { desc = "Git Browse (Copy URL)" })

-- Force a "Project Health Check"
vim.keymap.set("n", "<leader>XP", function()
  require("trouble").toggle({ mode = "workspace_diagnostics" })
end, { desc = "Project Health Check" })
