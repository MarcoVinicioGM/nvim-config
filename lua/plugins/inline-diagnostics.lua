-- inline-diagnostics.lua
-- Shows LSP diagnostics inline in your code (like a linter over your shoulder)
--
-- This makes Roslynator hints, lint errors, and LSP warnings appear
-- directly in your code as virtual text, making them impossible to miss
--
-- Perfect for learning because you see errors as you type, not just in a sidebar

return {
  {
    "rachartier/tiny-inline-diagnostic.nvim",
    event = "VeryLazy",
    priority = 1000, -- Load before LSP to override default diagnostic display
    config = function()
      require("tiny-inline-diagnostic").setup({
        options = {
          -- Show multiline diagnostics (helpful for detailed Roslynator hints)
          multiline = true,

          -- Show the source of the diagnostic (e.g., "Roslynator", "csharp")
          show_source = true,

          -- Visual indicators for inline diagnostics
          virt_texts = {
            priority = 2048, -- High priority to appear above other virtual text
          },

          -- Break long messages into multiple lines
          break_line = {
            enabled = true,
            after = 80, -- Break after 80 characters
          },

          -- Severity level options
          severity = {
            vim.diagnostic.severity.ERROR,
            vim.diagnostic.severity.WARN,
            vim.diagnostic.severity.INFO,
            vim.diagnostic.severity.HINT,
          },
        },
      })

      -- Disable the default virtual text (we're replacing it)
      vim.diagnostic.config({ virtual_text = false })
    end,
  },
}
