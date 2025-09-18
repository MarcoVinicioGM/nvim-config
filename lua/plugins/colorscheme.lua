return {
  -- Remove or comment out any existing colorscheme plugins
  -- Add the Nord theme
  {
    "shaunsingh/nord.nvim",
    lazy = false, -- Load during startup
    priority = 1000, -- High priority to load before other plugins
    config = function()
      -- Optional: Configure nord theme if needed
      -- require("nord").setup({
      --   -- your custom configuration options
      -- })
      -- Set colorscheme
      vim.cmd([[colorscheme nord]])
    end,
  },
  -- Disable the default LazyVim colorscheme
  {
    "LazyVim/LazyVim",
    opts = {
      colorscheme = "nord",
    },
  },
}
