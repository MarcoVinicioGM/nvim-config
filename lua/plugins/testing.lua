-- testing.lua
-- Enhanced test support with C# adapter for neotest
--
-- Keymaps (from LazyVim):
-- <leader>rt - Run nearest test
-- <leader>rf - Run current file tests
-- <leader>ra - Run all tests
-- <leader>rs - Toggle test summary

return {
  {
    "nvim-neotest/neotest",
    optional = true,
    dependencies = {
      "Issafalcon/neotest-dotnet", -- C# test support
    },
    opts = {
      adapters = {
        ["neotest-dotnet"] = {
          -- Discovery mode: Use test attributes to find tests (supports xUnit, NUnit, MSTest)
          discovery_root = "solution",
        },
      },
    },
  },
}
