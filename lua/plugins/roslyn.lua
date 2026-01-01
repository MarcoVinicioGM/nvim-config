return {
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

      -- 2. FIX BUILD WINDOW
      -- This defines exactly how the window opens when you run a command
      terminal = function(path, action, args)
        local commands = {
          run = "dotnet run --project " .. path .. " " .. args,
          test = "dotnet test " .. path .. " " .. args,
          restore = "dotnet restore " .. path .. " " .. args,
          build = "dotnet build " .. path .. " " .. args,
        }

        -- Force a vertical split (vsplit) so you SEE the output
        local command = commands[action] .. "\r"
        vim.cmd("vsplit")
        vim.cmd("term " .. command)
      end,
    })

    -- === KEYMAPS ===
    local k = vim.keymap.set

    -- 1. DELETE LAZYVIM BUFFER MAPS (moved to <leader>v)
    pcall(vim.keymap.del, "n", "<leader>bb")
    pcall(vim.keymap.del, "n", "<leader>bd")
    pcall(vim.keymap.del, "n", "<leader>bD")
    pcall(vim.keymap.del, "n", "<leader>bo")
    pcall(vim.keymap.del, "n", "<leader>b")

    -- 2. RECREATE BUFFER MAPS UNDER <leader>v (View)
    k("n", "<leader>vb", "<cmd>e #<cr>", { desc = "Switch to Other Buffer" })
    k("n", "<leader>vd", function()
      Snacks.bufdelete()
    end, { desc = "Delete Buffer" })
    k("n", "<leader>vo", function()
      Snacks.bufdelete.other()
    end, { desc = "Delete Other Buffers" })
    k("n", "<leader>vD", "<cmd>:bd<cr>", { desc = "Delete Buffer and Window" })

    -- 3. DEBUGGING (prioritized for <leader>b)
    k("n", "<leader>b", function()
      require("dap").toggle_breakpoint()
    end, { desc = "Toggle Breakpoint" })

    -- 4. C# ACTIONS
    k("n", "<leader>cp", function()
      require("easy-dotnet").run_project()
    end, { desc = ".NET Run Project" })

    k("n", "<leader>cb", function()
      vim.cmd("vsplit")
      vim.cmd("term dotnet build")
    end, { desc = ".NET Build (Visible)" })

    k("n", "<leader>cx", function()
      require("easy-dotnet").secrets()
    end, { desc = ".NET Secrets" })

    -- 4. COMPREHENSIVE DOCUMENTATION
    -- Primary: .NET Reflection (100% accurate, full XML docs)
    k("n", "<leader>ck", function()
      require("reflection-docs").get_overloads()
    end, { desc = "C# All Overloads (Reflection - 100% Accurate)" })

    -- NOTE: <leader>co is defined in comprehensive-overloads.lua
    -- NOTE: <leader>ch is defined in enhanced-csharp-docs.lua
  end,
}
