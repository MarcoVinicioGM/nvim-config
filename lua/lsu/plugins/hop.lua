-- plugins/hop.lua
return {
  "phaazon/hop.nvim",
  branch = "v2",
  keys = {
    { "s", "<cmd>HopChar2<cr>", desc = "Hop to 2 chars" },
    { "S", "<cmd>HopWord<cr>", desc = "Hop to word" },
  },
  config = function()
    require("hop").setup()
  end,
}
