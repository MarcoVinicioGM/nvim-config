-- lua/plugins/neotest-enhanced.lua
return {
  "nvim-neotest/neotest",
  dependencies = {
    "nvim-neotest/neotest-dotnet",
    -- Add neotest-java if you are using it
    -- "nvim-neotest/neotest-java",
  },
  opts = {
    -- Automatically open the summary window when tests start
    running = {
      enabled = true,
      open = "botright 15",
    },
    -- Customize icons
    icons = {
      passed = "✅",
      failed = "❌",
      running = "🏃",
      skipped = "↪️",
      unknown = "❓",
      non_collapsible = "─",
      collapsible = "▶",
      collapsed = "▶",
      expanded = "▼",
      child_prefix = "│ ",
    },
    -- Configure adapters
    adapters = {
      ["neotest-dotnet"] = {
        -- Add any specific dotnet test adapter args here
      },
      -- ["neotest-java"] = {
      --   -- Add any specific java test adapter args here
      -- }
    },
  },
}
