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
        desc = "Mentor: Index",
      },
      {
        "<leader>mq",
        function()
          require("mentor-rag").ask_question()
        end,
        desc = "Mentor: Ask",
      },
      {
        "<leader>mr",
        function()
          require("mentor-rag").review_buffer()
        end,
        mode = { "n", "v" },
        desc = "Mentor: Review Buffer",
      },
      {
        "<leader>me",
        function()
          require("mentor-rag").explain_diagnostics()
        end,
        desc = "Mentor: Explain Diagnostics",
      },
      {
        "<leader>mi",
        function()
          require("mentor-rag").index_info()
        end,
        desc = "Mentor: Index Info",
      },
      {
        "<leader>mo",
        function()
          require("mentor-rag").toggle_window()
        end,
        desc = "Mentor: Reopen Window",
      },
      {
        "<leader>mR",
        function()
          require("mentor-rag").show_retrieved()
        end,
        desc = "Mentor: Show Retrieved Chunks",
      },
    },
  },
}
