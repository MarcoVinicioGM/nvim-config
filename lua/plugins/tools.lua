return {
  -- 1. Kulala (HTTP Client)
  {
    "mistweaverco/kulala.nvim",
    keys = {
      { "<leader>Rr", function() require("kulala").run() end, desc = "HTTP: Run Request" },
      { "<leader>Rt", function() require("kulala").toggle_view() end, desc = "HTTP: Toggle View" },
    },
    config = true,
  },

  -- 2. Vim-Dadbod (Database)
  {
    "tpope/vim-dadbod",
    dependencies = {
      "kristijanhusak/vim-dadbod-ui",
      { "kristijanhusak/vim-dadbod-completion", ft = { "sql", "mysql", "plsql" } },
    },
    keys = {
      { "<leader>Dt", "<cmd>DBUIToggle<cr>", desc = "Database UI Toggle" },
      { "<leader>Da", "<cmd>DBUIAddConnection<cr>", desc = "Database Add Connection" },
      { "<leader>Dq", "<cmd>DBUIFindBuffer<cr>", desc = "Database Find Buffer" },
    },
  },

  -- 3. Gitlinker (Link to GitHub)
  {
    "ruifm/gitlinker.nvim",
    dependencies = "nvim-lua/plenary.nvim",
    keys = {
      {
        "<leader>gL",
        function()
          require("gitlinker").get_buf_range_url("n", {
            action_callback = function(url)
              vim.fn.system({ "open", url })
              vim.notify("Opened in browser: " .. url)
            end,
          })
        end,
        desc = "Git: Open in Browser",
      },
      {
        "<leader>gY",
        function()
          require("gitlinker").get_buf_range_url("n", {
            action_callback = function(url)
              vim.fn.setreg("+", url)
              vim.notify("Copied to clipboard")
            end,
          })
        end,
        desc = "Git: Copy URL",
      },
    },
    opts = function()
      return {
        callbacks = {
          ["github.com"] = require("gitlinker.hosts").get_github_type_url,
          ["gitlab.com"] = require("gitlinker.hosts").get_gitlab_type_url,
        },
      }
    end,
  },

  -- 4. Overseer (Task Runner)
  {
    "stevearc/overseer.nvim",
    opts = { strategy = "terminal" },
    keys = {
      { "<leader>or", "<CMD>OverseerRun<CR>", desc = "Overseer Run" },
      { "<leader>ot", "<CMD>OverseerToggle<CR>", desc = "Overseer Toggle" },
    },
    config = function(_, opts)
      require("overseer").setup(opts)
      pcall(require("telescope").load_extension, "overseer")
    end,
  },
}
