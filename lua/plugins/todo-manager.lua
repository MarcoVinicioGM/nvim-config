return {
  {
    "viniciusteixeiradias/todo.nvim",
    dependencies = { "nvim-telescope/telescope.nvim" },
    config = function()
      require("todo").setup({
        todo_file = ".todos.md",
        fallback_file = "~/TODO.md",
        patterns = {
          TODO = { fg = "ff9900" },
          FIXME = { fg = "ff5555" },
          NOTE = { fg = "00ff00" },
          HACK = { fg = "ffaa00" },
          BUG = { fg = "ff0000" },
          XXX = { fg = "ff00ff" },
        },
        auto_toggle_checkbox = true,
        timestamp_format = "%Y-%m-%d",
      })
    end,
    keys = {
      -- Grouped under <leader>o (Tasks) with Overseer — <leader>t is Tests.
      { "<leader>oa", "<cmd>TodoCapture<cr>", desc = "TODO: Quick Capture" },
      { "<leader>os", "<cmd>TodoSearch<cr>", desc = "TODO: Search Codebase" },
      { "<leader>oo", "<cmd>TodoOpen<cr>", desc = "TODO: Open TODO.md" },
    },
  },
}
