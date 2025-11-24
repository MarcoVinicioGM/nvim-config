return {
  "stevearc/conform.nvim",
  opts = {
    -- This sets the fallback formatting options
    default_format_opts = {
      timeout_ms = 3000,
      async = false,
      lsp_format = "fallback",
    },
    formatters = {
      -- Python: Force Ruff to 80
      ruff_format = {
        prepend_args = { "--line-length", "80" },
      },
      -- Python: Force Black to 80 (if you use black instead)
      black = {
        prepend_args = { "--line-length", "80" },
      },
      -- Javascript/Typescript: Force Prettier to 80
      prettier = {
        prepend_args = { "--print-width", "80" },
      },
    },
  },
}
