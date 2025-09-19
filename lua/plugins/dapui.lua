-- lua/plugins/dapui.lua
return {
  "rcarriga/nvim-dap-ui",
  dependencies = { "mfussenegger/nvim-dap" },
  -- opts table will be merged with the LazyVim default config
  opts = {
    layouts = {
      {
        elements = {
          { id = "scopes", size = 0.4 },
          { id = "breakpoints", size = 0.2 },
          { id = "stacks", size = 0.2 },
          { id = "watches", size = 0.2 },
        },
        size = 40,
        position = "left",
      },
      {
        elements = {
          { id = "repl", size = 0.5 },
          { id = "console", size = 0.5 },
        },
        size = 10,
        position = "bottom",
      },
    },
    controls = {
      enabled = true,
      icons = {
        pause = "⏸",
        play = "▶",
        step_into = "⏎",
        step_over = "➡",
        step_out = "⬆",
        step_back = "⬅",
        run_last = "↻",
        terminate = "⏹",
      },
    },
  },
  -- The config function runs after the plugin is loaded.
  -- It receives the merged opts table as the second argument.
  config = function(_, opts)
    -- It's important to call the setup function with the final opts table
    require("dapui").setup(opts)

    -- Your custom logic for auto-opening/closing the UI
    local dap = require("dap")
    dap.listeners.after.event_initialized["dapui_config"] = function()
      require("dapui").open()
    end
    dap.listeners.before.event_terminated["dapui_config"] = function()
      require("dapui").close()
    end
    dap.listeners.before.event_exited["dapui_config"] = function()
      require("dapui").close()
    end
  end,
}
