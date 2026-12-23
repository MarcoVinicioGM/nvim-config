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
        -- Readability: comments in the old palette are very dim. Brighten them
        -- toward GitHub-dark gray (good contrast on the night background).
        local comment_fg = "#8b949e"
        highlights.Comment = { fg = comment_fg, italic = false }
        highlights["@comment"] = { fg = comment_fg, italic = false }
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
