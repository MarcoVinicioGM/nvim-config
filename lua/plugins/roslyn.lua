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
          run_test_from_buffer = { lhs = "<leader>r", desc = "Run test" },
          debug_test = { lhs = "<leader>d", desc = "Debug test" },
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

    -- 1. DELETE LAZYVIM BUFFER MAPS
    pcall(vim.keymap.del, "n", "<leader>bb")
    pcall(vim.keymap.del, "n", "<leader>bd")
    pcall(vim.keymap.del, "n", "<leader>bD")
    pcall(vim.keymap.del, "n", "<leader>b")

    -- 2. DEBUGGING
    k("n", "<leader>b", function()
      require("dap").toggle_breakpoint()
    end, { desc = "Toggle Breakpoint" })

    -- 3. C# ACTIONS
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

    -- 4. DOCUMENTATION (Uses functions from dotnet-docs.lua)
    -- Primary: View full Microsoft docs
    k("n", "<leader>ck", function()
      if _G.fetch_dotnet_docs then
        _G.fetch_dotnet_docs()
      else
        vim.notify("Loading docs plugin...", vim.log.levels.WARN)
      end
    end, { desc = "View .NET Docs" })

    -- AI-powered: Fetch docs + explain with Gemini
    k("n", "<leader>cK", function()
      if _G.fetch_and_explain_docs then
        _G.fetch_and_explain_docs()
      else
        vim.notify("Loading docs plugin...", vim.log.levels.WARN)
      end
    end, { desc = "AI Explain Function" })
  end,
}
