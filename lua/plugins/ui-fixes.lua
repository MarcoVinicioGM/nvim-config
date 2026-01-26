return {
  -- 1. Disable Noice's LSP handlers and notifications
  {
    "folke/noice.nvim",
    opts = {
      lsp = {
        hover = { enabled = false },
        signature = { enabled = false },
      },
      notify = { enabled = false },
    },
  },

  -- 2. Custom Large Centered Window Handlers for LSP
  {
    "neovim/nvim-lspconfig",
    init = function()
      local ui = require("utils.ui-helpers")

      -- === HOVER HANDLER (Shift+K) ===
      vim.lsp.handlers["textDocument/hover"] = function(_, result, ctx, config)
        if not (result and result.contents) then return end
        local markdown_lines = vim.lsp.util.convert_input_to_markdown_lines(result.contents)
        markdown_lines = vim.lsp.util.trim_empty_lines(markdown_lines)
        if vim.tbl_isempty(markdown_lines) then return end

        ui.create_floating_window(markdown_lines, {
          title = " LSP Documentation ",
          filetype = "markdown",
          bufhidden = "wipe",
        })
      end

      -- === SIGNATURE HELP HANDLER ===
      vim.lsp.handlers["textDocument/signatureHelp"] = function(_, result, ctx, config)
        if not (result and result.signatures and result.signatures[1]) then return end
        local lines = vim.lsp.util.convert_signature_help_to_markdown_lines(result)
        lines = vim.lsp.util.trim_empty_lines(lines)
        if vim.tbl_isempty(lines) then return end

        ui.create_floating_window(lines, {
          title = " Signature Help ",
          filetype = "markdown",
          bufhidden = "wipe",
        })
      end
    end,
  },
}
