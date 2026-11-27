-- plugins/coach.lua
-- Local LazyVim spec for the zero-cost C# Coach core (Phase 2).
-- Zero external dependencies; registers the lualine whisper badge (`💡N`).

return {
  {
    name = "coach",
    dir = vim.fs.joinpath(vim.fn.stdpath("config"), "lua", "coach"),
    event = "VeryLazy",
    config = function()
      require("coach").setup()
    end,
  },
  {
    "nvim-lualine/lualine.nvim",
    optional = true,
    event = "VeryLazy",
    opts = function(_, opts)
      opts.sections = opts.sections or {}
      opts.sections.lualine_x = opts.sections.lualine_x or {}
      table.insert(opts.sections.lualine_x, 1, {
        function()
          local ui = package.loaded["coach.ui"]
          return ui and ui.lualine_badge() or ""
        end,
        color = { fg = "#7aa2f7" },
        cond = function()
          local ui = package.loaded["coach.ui"]
          return ui ~= nil and ui.lualine_cond()
        end,
      })
      return opts
    end,
  },
}
