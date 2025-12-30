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

-- Compile C# Project (dotnet build)
vim.keymap.set("n", "<leader>cb", function()
  local cmd = "dotnet build"
  vim.notify("Building...", vim.log.levels.INFO)

  -- Run asynchronously
  vim.fn.jobstart(cmd, {
    on_exit = function(_, code)
      if code == 0 then
        vim.notify("Build Success!", vim.log.levels.INFO)
      else
        vim.notify("Build Failed! Check terminal.", vim.log.levels.ERROR)
      end
    end,
    -- Hook up stdout/stderr if you want to see output in a split,
    -- but usually the notify is enough for a quick check.
  })
end, { desc = "Build .NET Project" })
