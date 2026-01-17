return {
  {
    "gbprod/yanky.nvim",
    keys = {
      { "<leader>p", false }, -- Disable default
      { "<leader>sy", "<cmd>YankyRingHistory<cr>", desc = "Search Yank History" },
    },
  },
  {
    "folke/snacks.nvim",
    keys = {
      { "<leader>n", false }, -- Disable default
      { "<leader>sn", function() Snacks.notifier.show_history() end, desc = "Notification History" },
    },
  },
}
