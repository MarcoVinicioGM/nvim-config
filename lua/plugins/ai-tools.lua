return {
  {
    "ai-tools",
    dir = vim.fn.stdpath("config") .. "/lua",
    name = "ai-tools",
    dependencies = { "nvim-lua/plenary.nvim" },
    keys = {
      { "<leader>A", function() require("ai-tools").ask("google/gemini-3-flash-preview", "explain") end, mode = { "n", "v" }, desc = "AI: Explain/Fix (Powerful)" },
      { "<leader>aq", function() require("ai-tools").ask("openai/gpt-oss-20b", "ask_code") end, mode = { "n", "v" }, desc = "AI: Ask Code (Flash)" },
      { "<leader>aQ", function() require("ai-tools").ask("google/gemini-3-flash-preview", "ask_code") end, mode = { "n", "v" }, desc = "AI: Ask Code (Powerful)" },
      { "<leader>ag", function() require("ai-tools").ask("google/gemini-3-flash-preview", "refactor") end, mode = { "n", "v" }, desc = "AI: Powerful Refactor" },
      { "<leader>at", function() require("ai-tools").ask("google/gemini-3-flash-preview", "test") end, mode = { "n", "v" }, desc = "AI: Unit Test" },
      { "<leader>ad", function() require("ai-tools").ask("openai/gpt-oss-20b", "docstring") end, mode = { "n", "v" }, desc = "AI: Docstring" },
      { "<leader>am", function() require("ai-tools").generate_commit_message() end, desc = "AI: Git Commit Msg" },
      { "<leader>ao", function() require("ai-tools").toggle_window() end, mode = { "n", "v" }, desc = "AI: Reopen Window" },
    },
  },
}
