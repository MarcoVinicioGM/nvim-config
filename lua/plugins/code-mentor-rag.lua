-- FILE: ~/.config/nvim/lua/plugins/code-mentor-rag.lua
return {
  {
    "code-mentor-rag",
    dir = vim.fn.stdpath("config"), -- Important: tells Lazy where to find the module
    name = "code-mentor-rag",
    dependencies = { "nvim-lua/plenary.nvim" },
    lazy = true,
    keys = {
      {
        "<leader>mI",
        function()
          require("code-mentor-rag").index_textbooks()
        end,
        desc = "Mentor: Index Textbooks",
      },
      {
        "<leader>mr",
        function()
          require("code-mentor-rag").review_buffer()
        end,
        desc = "Mentor: Review Buffer",
      },
      {
        "<leader>mq",
        function()
          require("code-mentor-rag").ask_question()
        end,
        desc = "Mentor: Ask Question",
      },
      {
        "<leader>mi",
        function()
          require("code-mentor-rag").index_info()
        end,
        desc = "Mentor: Index Info",
      },
      {
        "<leader>mo",
        function()
          require("code-mentor-rag").toggle_window()
        end,
        desc = "Mentor: Open Last Window",
      },
    },
  },
}
