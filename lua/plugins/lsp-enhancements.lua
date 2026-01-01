-- lsp-enhancements.lua
-- Enhanced LSP features for learning and code exploration
--
-- lsp_signature shows function signatures as you type parameters
-- This is NOT autocomplete - it's just showing you what parameters a function needs
-- Perfect for learning APIs without accepting suggestions

return {
  {
    "ray-x/lsp_signature.nvim",
    event = "VeryLazy",
    opts = {
      -- Keybinding to toggle signature on/off
      bind = true,

      -- Visual prefix for signature hints
      hint_prefix = "🔍 ",

      -- Floating window settings
      floating_window = true,
      floating_window_above_cur_line = true,

      -- Max height of signature window
      max_height = 12,
      max_width = 80,

      -- Transparency
      floating_window_off_x = 1,
      floating_window_off_y = 0,

      -- Show signature help in insert mode as you type
      toggle_key = "<M-x>", -- Alt+x to toggle signature help manually

      -- Highlight the current parameter
      hi_parameter = "LspSignatureActiveParameter",

      -- Extra triggers beyond '(' and ','
      extra_trigger_chars = {},

      -- Auto close signature help after how many characters
      close_timeout = 4000, -- 4 seconds

      -- Fix position of signature help
      fix_pos = false,

      -- Hint display style
      hint_enable = true, -- Show hints when you type
      hint_scheme = "String",

      -- Border style
      handler_opts = {
        border = "rounded",
      },
    },
    config = function(_, opts)
      require("lsp_signature").setup(opts)
    end,
  },
}
