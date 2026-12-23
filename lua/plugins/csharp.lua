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
      local runner = require("coach.dotnet_runner")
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
        -- Keep `dap.adapters.coreclr` single-sourced from our nvim-dap config below
        -- so missing netcoredbg never registers a broken adapter.
        debugger = { auto_register_dap = false },
        test_runner = {
          viewmode = "float",
          enable_buffer_test_execution = true,
          -- Never treat stale noBuild output as a check of current edits.
          noBuild = false,
          mappings = {
            run_test_from_buffer = { lhs = "<leader>ct", desc = "C# Run Test" },
            debug_test = { lhs = "<leader>cT", desc = "C# Debug Test" },
            go_to_file = { lhs = "g", desc = "Go to file" },
          },
        },
        picker = "telescope",
        -- Argv-based termopen (no shell string concatenation; safe with spaced paths).
        terminal = function(path, action, args)
          local argv, err = runner.build_dotnet_action_argv(action, path, args)
          if not argv then
            vim.notify("easy-dotnet: " .. tostring(err), vim.log.levels.ERROR)
            return
          end
          vim.cmd("vsplit | enew")
          vim.fn.termopen(argv)
        end,
      })

      -- C# keymaps (buffer maps <leader>v* live in lua/config/keymaps.lua so
      -- they work even before a .cs file is opened).
      local k = vim.keymap.set
      k("n", "<leader>cp", function() require("easy-dotnet").run_project() end, { desc = ".NET Run Project" })
      k("n", "<leader>cb", function()
        local dotnet_exe = runner.resolve_dotnet()
        if not dotnet_exe then
          vim.notify("dotnet CLI not found on PATH or standard user install locations.", vim.log.levels.WARN)
          return
        end
        vim.cmd("vsplit | enew")
        vim.fn.termopen({ dotnet_exe, "build" })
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
      local runner = require("coach.dotnet_runner")
      dapui.setup()

      dap.listeners.before.attach.dapui_config = function() dapui.open() end
      dap.listeners.before.launch.dapui_config = function() dapui.open() end
      dap.listeners.before.event_terminated.dapui_config = function() dapui.close() end
      dap.listeners.before.event_exited.dapui_config = function() dapui.close() end

      -- Register `coreclr` ONLY when a real `netcoredbg` executable is found.
      -- Missing debugger leaves tests (<leader>tr / CLI fallback) fully usable.
      local coreclr_adapter = runner.build_coreclr_adapter()
      if coreclr_adapter then
        dap.adapters[runner.DAP_ADAPTER_NAME] = coreclr_adapter
      end

      dap.configurations.cs = runner.build_dap_cs_configurations()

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

  -- 3. Testing (Neotest) — extends LazyVim's test.core extra via opts only.
  -- Does NOT override `config`, preserving LazyVim's adapter conversion (keyed map -> list)
  -- and existing consumers (e.g. trouble, overseer, neotest-python).
  {
    "nvim-neotest/neotest",
    dependencies = {
      "Issafalcon/neotest-dotnet",
    },
    opts = function(_, opts)
      return require("coach.dotnet_runner").extend_neotest_opts(opts)
    end,
    keys = {
      {
        "<leader>tr",
        function()
          require("coach.dotnet_runner").run_nearest()
        end,
        desc = "Run Nearest",
      },
      {
        "<leader>td",
        function()
          require("coach.dotnet_runner").debug_nearest()
        end,
        desc = "Debug Nearest",
      },
      {
        "<leader>tf",
        function()
          local ui = package.loaded["coach.ui"]
          if ui and ui.close_card then pcall(ui.close_card) end
          require("neotest").run.run(vim.fn.expand("%"))
        end,
        desc = "Run Current File",
      },
      {
        "<leader>ta",
        function()
          local ui = package.loaded["coach.ui"]
          if ui and ui.close_card then pcall(ui.close_card) end
          require("neotest").run.run(vim.fn.getcwd())
        end,
        desc = "Run All Tests",
      },
      {
        "<leader>ts",
        function()
          require("neotest").summary.toggle()
        end,
        desc = "Toggle Summary",
      },
      {
        "<leader>to",
        function()
          require("neotest").output.open({ enter = true })
        end,
        desc = "Show Output",
      },
    },
  },
}
