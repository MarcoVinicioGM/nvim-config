return {
  "Danielhp95/tmpclone-nvim",
  dependencies = {
    "nvim-lua/plenary.nvim",
    "nvim-telescope/telescope.nvim",
  },
  config = function()
    require("tmpclone").setup({
      -- Optional: Custom path for clones
      -- datadir = vim.fn.stdpath('data') .. '/tmpclone-data'
    })
  end,
  -- Optional keymaps
  keys = {
    { "<leader>tc", "<cmd>TmpcloneClone<cr>", desc = "Tmp Clone Repo" },
    { "<leader>to", "<cmd>TmpcloneOpen<cr>", desc = "Tmp Open Repo" },
    { "<leader>tr", "<cmd>TmpcloneRemove<cr>", desc = "Tmp Remove Repo" },
  },
}
