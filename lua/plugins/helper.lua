return {
  {
    "keybind-helper",
    dir = vim.fn.stdpath("config") .. "/lua",
    name = "keybind-helper",
    dependencies = { "nvim-telescope/telescope.nvim" },
    keys = {
      {
        "<leader>fk",
        function()
          require("utils.keybind-helper").open()
        end,
        desc = "Find keybind (helper)",
      },
    },
  },
}
