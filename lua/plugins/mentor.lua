return {
  {
    "mentor-rag",
    dir = vim.fn.stdpath("config") .. "/lua",
    name = "mentor-rag",
    dependencies = { "nvim-lua/plenary.nvim" },
    keys = {
      {
        "<leader>mI",
        function()
          require("mentor-rag").index_textbooks()
        end,
        desc = "Mentor: build Index",
      },
      {
        "<leader>mq",
        function()
          require("mentor-rag").ask_question()
        end,
        desc = "Mentor: ask Question",
      },
      {
        "<leader>mr",
        function()
          require("mentor-rag").review_buffer()
        end,
        mode = { "n", "v" },
        desc = "Mentor: Review buffer",
      },
      {
        "<leader>me",
        function()
          require("mentor-rag").explain_diagnostics()
        end,
        desc = "Mentor: Explain diagnostics",
      },
      {
        "<leader>mi",
        function()
          require("mentor-rag").index_info()
        end,
        desc = "Mentor: index info",
      },
      {
        "<leader>mo",
        function()
          require("mentor-rag").toggle_window()
        end,
        desc = "Mentor: reOpen window",
      },
      {
        "<leader>mR",
        function()
          require("mentor-rag").show_retrieved()
        end,
        desc = "Mentor: Retrieved chunks",
      },
    },
  },
}
