return {
  -- 1. Easy Dotnet (Roslyn + LSP + Build)
  {
    "GustavEikaas/easy-dotnet.nvim",
    ft = { "cs", "csproj", "sln" },
    dependencies = {
      "nvim-lua/plenary.nvim",
      "nvim-telescope/telescope.nvim",
      "saghen/blink.cmp",
    },
    config = function()
      local dotnet = require("easy-dotnet")
      dotnet.setup({
        lsp = {
          enabled = true,
          roslynator_enabled = true,
          config = {
            capabilities = require("blink.cmp").get_lsp_capabilities(),
            handlers = {
              ["textDocument/publishDiagnostics"] = vim.lsp.with(
                vim.lsp.diagnostic.on_publish_diagnostics, {
                  filter = function(diagnostic)
                    return diagnostic.code ~= "IDE0001"
                  end,
                }
              ),
            },
            settings = {
              ["csharp|inlay_hints"] = {
                csharp_enable_inlay_hints_for_implicit_object_creation = true,
                csharp_enable_inlay_hints_for_implicit_variable_types = true,
                csharp_enable_inlay_hints_for_lambda_parameter_types = true,
                csharp_enable_inlay_hints_for_types = true,
              },
            },
          },
        },
        debugger = { auto_register_dap = true },
        test_runner = {
          viewmode = "float",
          enable_buffer_test_execution = true,
          noBuild = true,
          mappings = {
            run_test_from_buffer = { lhs = "<leader>ct", desc = "C# Run Test" },
            debug_test = { lhs = "<leader>cT", desc = "C# Debug Test" },
            go_to_file = { lhs = "g", desc = "Go to file" },
          },
        },
        picker = "telescope",
        terminal = function(path, action, args)
          local commands = {
            run = "dotnet run --project " .. path .. " " .. args,
            test = "dotnet test " .. path .. " " .. args,
            restore = "dotnet restore " .. path .. " " .. args,
            build = "dotnet build " .. path .. " " .. args,
          }
          local command = commands[action] .. "\r"
          vim.cmd("vsplit")
          vim.cmd("term " .. command)
        end,
      })

      -- Keymaps
      local k = vim.keymap.set
      
      -- Move buffer maps to <leader>v (View) to free up <leader>b for Debugging
      k("n", "<leader>vb", "<cmd>e #<cr>", { desc = "Switch to Other Buffer" })
      k("n", "<leader>vd", function() Snacks.bufdelete() end, { desc = "Delete Buffer" })
      k("n", "<leader>vo", function() Snacks.bufdelete.other() end, { desc = "Delete Other Buffers" })
      k("n", "<leader>vD", "<cmd>:bd<cr>", { desc = "Delete Buffer and Window" })

      k("n", "<leader>cp", function() require("easy-dotnet").run_project() end, { desc = ".NET Run Project" })
      k("n", "<leader>cb", function()
        vim.cmd("vsplit")
        vim.cmd("term dotnet build")
      end, { desc = ".NET Build (Visible)" })
      k("n", "<leader>cx", function() require("easy-dotnet").secrets() end, { desc = ".NET Secrets" })
    end,
  },

  -- 2. Debugging (DAP)
  {
    "mfussenegger/nvim-dap",
    dependencies = {
      "rcarriga/nvim-dap-ui",
      "nvim-neotest/nvim-nio",
    },
    config = function()
      local dap = require("dap")
      local dapui = require("dapui")
      dapui.setup()

      dap.listeners.before.attach.dapui_config = function() dapui.open() end
      dap.listeners.before.launch.dapui_config = function() dapui.open() end
      dap.listeners.before.event_terminated.dapui_config = function() dapui.close() end
      dap.listeners.before.event_exited.dapui_config = function() dapui.close() end

      dap.adapters.coreclr = {
        type = "executable",
        command = vim.fn.stdpath("data") .. "/mason/bin/netcoredbg",
        args = { "--interpreter=vscode" },
      }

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

      local k = vim.keymap.set
      k("n", "<leader>b", function() dap.toggle_breakpoint() end, { desc = "Debug: Toggle Breakpoint" })
      k("n", "<leader>dB", function() dap.set_breakpoint(vim.fn.input("Condition: ")) end, { desc = "Debug: Conditional Breakpoint" })
      k("n", "<leader>dc", function() dap.continue() end, { desc = "Debug: Continue" })
      k("n", "<leader>dn", function() dap.step_over() end, { desc = "Debug: Step Over" })
      k("n", "<leader>di", function() dap.step_into() end, { desc = "Debug: Step Into" })
      k("n", "<leader>do", function() dap.step_out() end, { desc = "Debug: Step Out" })
      k("n", "<leader>du", function() dapui.toggle() end, { desc = "Debug: Toggle UI" })
    end,
  },

  -- 3. Testing (Neotest)
  {
    "nvim-neotest/neotest",
    dependencies = {
      "Issafalcon/neotest-dotnet",
    },
    opts = {
      adapters = {
        ["neotest-dotnet"] = {
          discovery_root = "project",
          dap = { adapter_name = "netcoredbg" },
          -- Support NUnit and TUnit attributes
          custom_attributes = {
            xunit = { "Fact", "Theory" },
            nunit = { "Test", "TestCase", "TestCaseSource", "Values" },
            tunit = { "Test", "Arguments", "ClassDataSource", "MethodDataSource", "Matrix" },
            mstest = { "TestMethod", "DataTestMethod" },
          },
          -- Ensure it works with the new Microsoft.Testing.Platform (TUnit uses this)
          dotnet_test_args = { "--verbosity", "minimal" },
        },
      },
    },
    config = function(_, opts)
      local neotest = require("neotest")
      neotest.setup(opts)
      
      local k = vim.keymap.set
      k("n", "<leader>tr", function() neotest.run.run() end, { desc = "Run Nearest" })
      k("n", "<leader>td", function() neotest.run.run({ strategy = "dap" }) end, { desc = "Debug Nearest" })
      k("n", "<leader>tf", function() neotest.run.run(vim.fn.expand("%")) end, { desc = "Run Current File" })
      k("n", "<leader>ta", function() neotest.run.run(vim.fn.getcwd()) end, { desc = "Run All Tests" })
      k("n", "<leader>ts", function() neotest.summary.toggle() end, { desc = "Toggle Summary" })
      k("n", "<leader>to", function() neotest.output.open({ enter = true }) end, { desc = "Show Output" })
    end,
  },
}
