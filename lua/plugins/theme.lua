return {
  {
    "folke/tokyonight.nvim",
    lazy = false,
    priority = 1000,
    opts = {
      -- "night" is the highest-contrast tokyonight style: brighter foregrounds,
      -- clearer syntax separation than "moon"/"storm", still dark mode.
      style = "night",
      transparent = false,
      styles = {
        sidebars = "opaque",
        floats = "opaque",
      },
      on_highlights = function(highlights, colors)
        -- Readability nudges: crisper comments and brighter diff/float borders.
        highlights.Comment = { fg = colors.comment, italic = false }
        highlights.FloatBorder = { fg = colors.blue5, bg = colors.bg_dark }
      end,
    },
  },
  {
    "LazyVim/LazyVim",
    opts = {
      colorscheme = "tokyonight",
    },
  },
}
