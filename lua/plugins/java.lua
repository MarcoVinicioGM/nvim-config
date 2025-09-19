return {
  -- Configure java-specific settings
  {
    "mfussenegger/nvim-jdtls",
    ft = "java",
    dependencies = {
      "nvim-lua/plenary.nvim",
      "mfussenegger/nvim-dap",
    },
    config = function()
      local jdtls = require("jdtls")
      local root_markers = { "gradlew", "mvnw", ".git" }
      local root_dir = require("jdtls.setup").find_root(root_markers)

      local config = {
        cmd = { "jdtls" }, -- Make sure jdtls is on your PATH
        root_dir = root_dir,
        -- Other jdtls settings
      }
      jdtls.start_or_attach(config)
    end,
  },
}
