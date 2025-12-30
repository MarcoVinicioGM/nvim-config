return {
  {
    "folke/tokyonight.nvim",
    lazy = false,
    priority = 1000,
    opts = {
      style = "moon", -- The perfect dark blue
      transparent = false, -- Keep false for max legibility, true for "cool" factor
      terminal_colors = true,
      styles = {
        sidebars = "transparent", -- Optional: makes file tree blend in
        floats = "transparent",
      },
    },
  },
  {
    "LazyVim/LazyVim",
    opts = {
      colorscheme = "tokyonight",
    },
  },
}
