return {
  {
    "ai-tools",
    dir = vim.fn.stdpath("config") .. "/lua",
    name = "ai-tools",
    dependencies = { "nvim-lua/plenary.nvim" },
    keys = {
      {
        "<leader>ax",
        function()
          require("ai-tools").explain_here()
        end,
        mode = { "n", "v" },
        desc = "AI: What is this? (instant)",
      },
      {
        "<leader>aa",
        function()
          require("ai-tools").ask_smart()
        end,
        mode = { "n", "v" },
        desc = "AI: Smart Ask (routes intent)",
      },
      {
        "<leader>A",
        function()
          require("ai-tools").ask("flash", "explain")
        end,
        mode = { "n", "v" },
        desc = "AI: Explain/Fix",
      },
      {
        "<leader>aq",
        function()
          require("ai-tools").ask("flash", "ask_code")
        end,
        mode = { "n", "v" },
        desc = "AI: Ask Code",
      },
      {
        "<leader>aQ",
        function()
          require("ai-tools").ask("flash", "ask_general")
        end,
        mode = { "n", "v" },
        desc = "AI: Ask (General)",
      },
      {
        "<leader>ag",
        function()
          require("ai-tools").ask("flash", "refactor")
        end,
        mode = { "n", "v" },
        desc = "AI: Refactor (diff apply)",
      },
      {
        "<leader>at",
        function()
          require("ai-tools").ask("flash", "test")
        end,
        mode = { "n", "v" },
        desc = "AI: Unit Test",
      },
      {
        "<leader>ad",
        function()
          require("ai-tools").ask("micro", "docstring")
        end,
        mode = { "n", "v" },
        desc = "AI: Docstring (insert)",
      },
      {
        "<leader>am",
        function()
          require("ai-tools").generate_commit_message()
        end,
        desc = "AI: Git Commit Msg",
      },
      {
        "<leader>ao",
        function()
          require("ai-tools").toggle_window()
        end,
        mode = { "n", "v" },
        desc = "AI: Reopen Window",
      },
      {
        "<leader>aS",
        function()
          require("config.ai").show_stats()
        end,
        desc = "AI: Stats",
      },
      {
        "<leader>aL",
        function()
          require("config.ai").view_log()
        end,
        desc = "AI: Usage Log",
      },
    },
  },
}
