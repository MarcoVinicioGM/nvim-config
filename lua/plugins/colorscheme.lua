return {
  -- Theme Plugins
  { "shaunsingh/nord.nvim" }, -- Nord
  { "rebelot/kanagawa.nvim" }, -- Kanagawa
  { "EdenEast/nightfox.nvim" }, -- Nightfox
  { "catppuccin/nvim", name = "catppuccin" }, -- Catppuccin
  { "mcchrish/zenbones.nvim" }, -- Zenbones

  -- Activate your chosen theme with exact config for visuals (example: Kanagawa)
  {
    "rebelot/kanagawa.nvim",
    lazy = false,
    priority = 1000,
    config = function()
      require("kanagawa").setup({
        compile = true,
        dimInactive = true,
        overrides = function(colors)
          local theme = colors.theme
          local palette = colors.palette
          return {
            IndentBlanklineChar = { fg = palette.waveBlue2 },
            MiniIndentscopeSymbol = { fg = palette.waveBlue2 },
            PmenuSel = { blend = 0 },
            NormalFloat = { bg = "none" },
            FloatBorder = { bg = "none" },
            FloatTitle = { bg = "none" },
            CursorLineNr = { bg = theme.ui.bg_p2 },
            Visual = { bg = palette.waveBlue2 },
            NormalDark = { fg = theme.ui.fg_dim, bg = theme.ui.bg_m3 },
            LazyNormal = { bg = theme.ui.bg_m3, fg = theme.ui.fg_dim },
            -- ADD YOUR VIBRANT COMMENT COLORS HERE
            Comment = { fg = "#39FF14", bold = true },
            ["@comment"] = { fg = "#39FF14", bold = true },
          }
        end,
        colors = {
          theme = {
            all = {
              ui = {
                bg_gutter = "none",
              },
            },
          },
        },
      })
      require("kanagawa").load("wave")

      -- REDUNDANT SAFETY OVERRIDE (in case theme resets it)
      vim.api.nvim_set_hl(0, "Comment", { fg = "#39FF14", bold = true })
      vim.api.nvim_set_hl(0, "@comment", { fg = "#39FF14", bold = true })
    end,
  },

  -- Optionally add LazyVim core config
  {
    "LazyVim/LazyVim",
    opts = {
      colorscheme = "kanagawa", -- matches your choice above; change as needed
    },
  },
}
