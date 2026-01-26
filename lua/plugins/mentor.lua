return {
  {
    "mentor-rag",
    dir = vim.fn.stdpath("config") .. "/lua",
    name = "mentor-rag",
    dependencies = { "nvim-lua/plenary.nvim" },
    keys = {
      { "<leader>mI", function() require("mentor-rag").index_textbooks() end, desc = "Mentor: Index" },
      { "<leader>mq", function() require("mentor-rag").ask_question() end, desc = "Mentor: Ask" },
    },
  },
}
