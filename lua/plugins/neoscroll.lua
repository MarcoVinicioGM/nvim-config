return {
  -- HOP (Motions)
  {
    "phaazon/hop.nvim",
    branch = "v2",
    keys = {
      { "s", "<cmd>HopChar2<cr>", desc = "Hop to 2 chars" },
      { "S", "<cmd>HopWord<cr>", desc = "Hop to word" },
    },
    config = function()
      require("hop").setup()
    end,
  },

  -- NEOSCROLL (Smooth Scrolling)
  {
    "karb94/neoscroll.nvim",
    event = "VeryLazy",
    config = function()
      require("neoscroll").setup({
        mappings = {}, -- We will define our own below
        hide_cursor = true,
        stop_eof = true,
      })
    end,
    keys = {
      -- Use Ctrl+u for UP (standard Vim mnemonic)
      {
        "<C-u>",
        function()
          require("neoscroll").scroll(-20, { move_cursor = true, duration = 150 })
        end,
        mode = { "n", "v", "x" },
        desc = "Smooth Scroll Up",
      },
      -- Use Ctrl+d for DOWN (standard Vim mnemonic)
      {
        "<C-d>",
        function()
          require("neoscroll").scroll(20, { move_cursor = true, duration = 150 })
        end,
        mode = { "n", "v", "x" },
        desc = "Smooth Scroll Down",
      },
    },
  },
}
