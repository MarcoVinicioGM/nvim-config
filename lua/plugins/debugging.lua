-- lua/plugins/debugging.lua
return {
  {
    "mfussenegger/nvim-dap",
    dependencies = {
      "rcarriga/nvim-dap-ui",
      "nvim-neotest/nvim-nio", -- Required for dap-ui
      -- REMOVED: "williamboman/mason.nvim", (LazyVim handles this automatically)
    },
    config = function()
      local dap = require("dap")
      local dapui = require("dapui")

      -- 1. Setup UI
      dapui.setup()

      -- Open UI automatically
      dap.listeners.before.attach.dapui_config = function()
        dapui.open()
      end
      dap.listeners.before.launch.dapui_config = function()
        dapui.open()
      end
      dap.listeners.before.event_terminated.dapui_config = function()
        dapui.close()
      end
      dap.listeners.before.event_exited.dapui_config = function()
        dapui.close()
      end

      -- 2. Define the C# Adapter
      dap.adapters.coreclr = {
        type = "executable",
        command = vim.fn.stdpath("data") .. "/mason/bin/netcoredbg",
        args = { "--interpreter=vscode" },
      }

      -- 3. Configuration Logic
      dap.configurations.cs = {
        {
          type = "coreclr",
          name = "launch - netcoredbg",
          request = "launch",
          program = function()
            local cwd = vim.fn.getcwd()
            local d = vim.fn.fnamemodify(cwd, ":t")
            local possible_dll = vim.fn.glob(cwd .. "/bin/Debug/net*/" .. d .. ".dll", false, true)

            if #possible_dll > 0 then
              return possible_dll[1]
            else
              return vim.fn.input("Path to dll: ", vim.fn.getcwd() .. "/bin/Debug/", "file")
            end
          end,
        },
      }

      -- 4. Keymaps
      -- Primary debug controls
      vim.keymap.set("n", "<leader>b", function()
        dap.toggle_breakpoint()
      end, { desc = "Debug: Toggle Breakpoint" })
      vim.keymap.set("n", "<leader>dB", function()
        dap.set_breakpoint(vim.fn.input("Breakpoint condition: "))
      end, { desc = "Debug: Conditional Breakpoint" })

      -- Debug flow controls (replaces F-keys for better ergonomics)
      vim.keymap.set("n", "<leader>dc", function()
        dap.continue()
      end, { desc = "Debug: Continue/Start" })
      vim.keymap.set("n", "<leader>dn", function()
        dap.step_over()
      end, { desc = "Debug: Step Over (Next)" })
      vim.keymap.set("n", "<leader>di", function()
        dap.step_into()
      end, { desc = "Debug: Step Into" })
      vim.keymap.set("n", "<leader>do", function()
        dap.step_out()
      end, { desc = "Debug: Step Out" })

      -- Debug UI
      vim.keymap.set("n", "<leader>du", function()
        dapui.toggle()
      end, { desc = "Debug: Toggle UI" })
    end,
  },
}
