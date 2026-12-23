return {
  -- Modern floating input for all AI prompts (vim.ui.input replacement).
  -- Notifier/terminal/etc. stay on LazyVim's defaults.
  {
    "folke/snacks.nvim",
    opts = {
      input = { enabled = true },
    },
  },
}
