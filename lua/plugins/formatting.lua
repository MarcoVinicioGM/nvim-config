return {
  "stevearc/conform.nvim",
  opts = {
    -- 1. Map Filetypes to Formatters
    -- This section tells Neovim: "When I save a .cs file, run csharpier"
    formatters_by_ft = {
      cs = { "csharpier" },

      -- Python (Defaults to ruff per your config, fallbacks to black if you swap them)
      python = { "ruff_format" },

      -- Web / JS / Config
      javascript = { "prettier" },
      typescript = { "prettier" },
      javascriptreact = { "prettier" },
      typescriptreact = { "prettier" },
      json = { "prettier" },
      html = { "prettier" },
      css = { "prettier" },

      -- Lua (Good to have for your config files)
      lua = { "stylua" },
    },

    -- 2. General Options
    default_format_opts = {
      timeout_ms = 3000,
      async = false,
      lsp_format = "fallback", -- Uses LSP formatting if the formatter fails or isn't found
    },

    -- 3. Custom Arguments for specific tools
    formatters = {
      -- Python: Force Ruff to 80 chars
      ruff_format = {
        prepend_args = { "--line-length", "80" },
      },
      -- Python: Force Black to 80 chars
      black = {
        prepend_args = { "--line-length", "80" },
      },
      -- JS/TS: Force Prettier to 80 chars
      prettier = {
        prepend_args = { "--print-width", "80" },
      },
    },
  },
}
