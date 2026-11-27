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

      -- Note: textDocument/signatureHelp is handled exclusively by
      -- ray-x/lsp_signature.nvim in lua/plugins/ui-enhancements.lua.
    end,
  },
}
