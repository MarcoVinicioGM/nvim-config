return {
  {
    "ai-tools",
    dir = vim.fn.stdpath("config") .. "/lua",
    name = "ai-tools",
    dependencies = { "nvim-lua/plenary.nvim" },
    keys = {
      {
        "<leader>aw",
        function()
          require("ai-tools").explain_here()
        end,
        mode = { "n", "v" },
        desc = "AI: What is this? (instant)",
      },
      {
        "<leader>ae",
        function()
          require("ai-tools").ask("flash", "explain")
        end,
        mode = { "n", "v" },
        desc = "AI: Explain/Fix",
      },
      {
        "<leader>aa",
        function()
          require("ai-tools").ask_smart()
        end,
        mode = { "n", "v" },
        desc = "AI: Ask (routes intent)",
      },
      {
        "<leader>aq",
        function()
          require("ai-tools").ask("flash", "ask_code")
        end,
        mode = { "n", "v" },
        desc = "AI: Ask about Code",
      },
      {
        "<leader>ar",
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
        desc = "AI: Commit Message",
      },
      {
        "<leader>ao",
        function()
          require("ai-tools").toggle_window()
        end,
        mode = { "n", "v" },
        desc = "AI: reOpen Window",
      },
      {
        "<leader>as",
        function()
          require("config.ai").show_stats()
        end,
        desc = "AI: Stats",
      },
      {
        "<leader>al",
        function()
          require("config.ai").view_log()
        end,
        desc = "AI: usage Log",
      },
    },
  },
}
