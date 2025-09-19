-- In lua/plugins/mason.lua
return {
  "williamboman/mason.nvim",
  opts = {
    ensure_installed = {
      -- java
      "jdtls",
      "java-debug-adapter",
      "java-test",

      -- c#
      "omnisharp",
      "netcoredbg",

      -- python (from your lazyvim.json)
      "pyright",
      "debugpy",

      -- other tools
      "stylua",
      "shellcheck",
    },
  },
}
