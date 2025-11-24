return {
  "kawre/leetcode.nvim",
  build = ":TSUpdate html",
  dependencies = {
    "nvim-telescope/telescope.nvim",
    "nvim-lua/plenary.nvim",
    "MunifTanjim/nui.nvim",
    "nvim-treesitter/nvim-treesitter",
    "rcarriga/nvim-notify",
    "nvim-tree/nvim-web-devicons",
  },

  -- --- THE FIX IS HERE ---
  -- This line registers the command so Neovim knows it exists even before the plugin loads
  cmd = "Leet",

  -- This logic keeps the standalone mode working too
  lazy = "leetcode.nvim" ~= vim.fn.argv()[1],

  opts = {
    arg = "leetcode.nvim",
    lang = "csharp", -- Your preferred language

    cn = { enabled = false },

    storage = {
      home = vim.fn.stdpath("data") .. "/leetcode",
      cache = vim.fn.stdpath("cache") .. "/leetcode",
    },
  },
}
