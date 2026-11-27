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
            -- Note: Neovim 0.10 ignores `{ filter = ... }` passed to
            -- vim.lsp.diagnostic.on_publish_diagnostics. Suppress noisy Roslyn
            -- style diagnostics (e.g. IDE0001) via project `.editorconfig`:
            --   [*.cs]
            --   dotnet_diagnostic.IDE0001.severity = none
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
          args = args or ""
          local commands = {
            run = "dotnet run --project " .. path .. " " .. args,
            test = "dotnet test " .. path .. " " .. args,
            restore = "dotnet restore " .. path .. " " .. args,
            build = "dotnet build " .. path .. " " .. args,
          }
          local command = commands[action]
          if not command then
            vim.notify("easy-dotnet: unknown terminal action: " .. tostring(action), vim.log.levels.ERROR)
            return
          end
          vim.cmd("vsplit | enew")
          local chan = vim.fn.termopen(vim.o.shell)
          if chan and chan > 0 then
            vim.api.nvim_chan_send(chan, command .. "\n")
          end
        end,
      })

      -- C# keymaps (buffer maps <leader>v* live in lua/config/keymaps.lua so
      -- they work even before a .cs file is opened).
      local k = vim.keymap.set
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

      local function resolve_netcoredbg()
        local from_path = vim.fn.exepath("netcoredbg")
        if from_path ~= "" then
          return from_path
        end
        local mason_bin = vim.fs.joinpath(vim.fn.stdpath("data"), "mason", "bin")
        local candidates = vim.fn.has("win32") == 1
            and { "netcoredbg.exe", "netcoredbg.cmd", "netcoredbg" }
          or { "netcoredbg" }
        for _, name in ipairs(candidates) do
          local full = vim.fs.joinpath(mason_bin, name)
          if vim.fn.executable(full) == 1 then
            return full
          end
        end
        return vim.fs.joinpath(mason_bin, candidates[1])
      end

      dap.adapters.coreclr = {
        type = "executable",
        command = resolve_netcoredbg(),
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
          dap = { adapter_name = "coreclr" },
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
      local ok_tc, test_coach = pcall(require, "coach.test_coach")
      if ok_tc and type(test_coach.consumer) == "function" then
        opts.consumers = opts.consumers or {}
        opts.consumers.coach = test_coach.consumer
      end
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
