-- git-enhancements.lua
-- Enhanced git integration for exploring code evolution
--
-- Keymaps:
-- <leader>gL - Open current line/selection in browser on GitHub/GitLab/etc
-- <leader>gb - Git blame (already exists via gitsigns)
--
-- Perfect for exploring open source projects and seeing how code evolved

return {
  {
    "ruifm/gitlinker.nvim",
    dependencies = "nvim-lua/plenary.nvim",
    keys = {
      {
        "<leader>gL",
        function()
          require("gitlinker").get_buf_range_url("n", {
            action_callback = function(url)
              -- macOS: use 'open', Linux: use 'xdg-open', Windows: use 'start'
              vim.fn.system({ "open", url })
              vim.notify("Opened in browser: " .. url, vim.log.levels.INFO)
            end,
          })
        end,
        mode = "n",
        desc = "Git: Open Line in Browser",
      },
      {
        "<leader>gL",
        function()
          require("gitlinker").get_buf_range_url("v", {
            action_callback = function(url)
              vim.fn.system({ "open", url })
              vim.notify("Opened in browser: " .. url, vim.log.levels.INFO)
            end,
          })
        end,
        mode = "v",
        desc = "Git: Open Selection in Browser",
      },
      {
        "<leader>gY",
        function()
          require("gitlinker").get_buf_range_url("n", {
            action_callback = function(url)
              vim.fn.setreg("+", url)
              vim.notify("Copied to clipboard: " .. url, vim.log.levels.INFO)
            end,
          })
        end,
        mode = "n",
        desc = "Git: Copy Line URL",
      },
    },
    -- FIX: opts is now a function to prevent "module not found" errors during startup
    opts = function()
      return {
        -- Automatically detect remote (GitHub, GitLab, Bitbucket, etc.)
        callbacks = {
          ["github.com"] = require("gitlinker.hosts").get_github_type_url,
          ["gitlab.com"] = require("gitlinker.hosts").get_gitlab_type_url,
          ["bitbucket.org"] = require("gitlinker.hosts").get_bitbucket_type_url,
        },
        -- Map the remote to the correct URL
        mappings = nil,
      }
    end,
  },
}
