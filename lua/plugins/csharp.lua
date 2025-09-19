return {
  {
    "iabdelkareem/csharp.nvim",
    ft = "cs",
    dependencies = {
      "mason-org/mason.nvim",
      "mfussenegger/nvim-dap",
    },
    config = function()
      require("csharp").setup()
    end,
  },
}
