return {
  -- Statusline "waiting for AI" indicator. utils/ai-spinner.lua animates
  -- vim.g.ai_spinner while any AI request is in flight (set by config/ai.lua).
  {
    "nvim-lualine/lualine.nvim",
    event = "VeryLazy",
    opts = function(_, opts)
      table.insert(opts.sections.lualine_x, 1, {
        function()
          if vim.g.ai_pending then
            return ("AI %s"):format(vim.g.ai_spinner or "⠋")
          end
          return ""
        end,
        color = { fg = "#e0af68" },
        cond = function()
          return vim.g.ai_pending == true
        end,
      })
      return opts
    end,
  },
}
