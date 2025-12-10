-- lua/plugins/theme-overrides.lua
return {
  {
    "folke/tokyonight.nvim",
    opts = {
      on_highlights = function(hl, c)
        -- Make the Trouble (Error List) background much darker (almost black)
        -- This distinguishes it from the main code window
        hl.TroubleNormal = { bg = "#0f0f14" }
        hl.TroubleNormalNC = { bg = "#0f0f14" } -- Non-focused version
      end,
    },
  },
}
