return {
  -- 1. Oil (File Explorer)
  {
    "stevearc/oil.nvim",
    dependencies = { "nvim-mini/mini.icons" },
    opts = {
      default_file_explorer = true,
      keymaps = { ["-"] = "actions.parent" },
      view_options = { show_hidden = true },
    },
    keys = { { "<leader>-", "<CMD>Oil<CR>", desc = "Open Oil" } },
  },

  -- 2. Harpoon (Navigation) — grouped under <leader>h
  {
    "ThePrimeagen/harpoon",
    branch = "harpoon2",
    dependencies = { "nvim-lua/plenary.nvim" },
    config = function()
      local harpoon = require("harpoon")
      harpoon:setup()
      local toggle_quick_menu = function()
        harpoon.ui:toggle_quick_menu(harpoon:list())
      end

      vim.keymap.set("n", "<leader>hh", toggle_quick_menu, { desc = "Harpoon Menu" })
      vim.keymap.set("n", "<leader>ha", function()
        harpoon:list():add()
      end, { desc = "Harpoon Add File" })
      vim.keymap.set("n", "<leader>h1", function()
        harpoon:list():select(1)
      end, { desc = "Harpoon File 1" })
      vim.keymap.set("n", "<leader>h2", function()
        harpoon:list():select(2)
      end, { desc = "Harpoon File 2" })
      vim.keymap.set("n", "<leader>h3", function()
        harpoon:list():select(3)
      end, { desc = "Harpoon File 3" })
      vim.keymap.set("n", "<leader>h4", function()
        harpoon:list():select(4)
      end, { desc = "Harpoon File 4" })
    end,
  },

  -- 3. Precognition (Virtual Key Guides) — disabled by default (v4 §8)
  {
    "tris203/precognition.nvim",
    event = "VeryLazy",
    opts = {
      startVisible = false,
      showBlankVirtLine = true,
      hints = {
        Caret = { text = "^", prio = 2 },
        Dollar = { text = "$", prio = 1 },
      },
    },
  },

  -- 4. Tiny Inline Diagnostic (Virtual Text Diagnostics)
  {
    "rachartier/tiny-inline-diagnostic.nvim",
    event = "VeryLazy",
    priority = 1000,
    config = function()
      require("tiny-inline-diagnostic").setup({
        options = {
          multiline = true,
          show_source = true,
          virt_texts = { priority = 2048 },
          break_line = { enabled = true, after = 80 },
        },
      })
      vim.diagnostic.config({ virtual_text = false })
    end,
  },

  -- 5. LSP Signature (Parameter Hints)
  {
    "ray-x/lsp_signature.nvim",
    event = "VeryLazy",
    opts = {
      bind = true,
      hint_prefix = "🔍 ",
      floating_window = true,
      toggle_key = "<M-x>",
      hi_parameter = "LspSignatureActiveParameter",
      handler_opts = { border = "rounded" },
    },
    config = function(_, opts)
      require("lsp_signature").setup(opts)
    end,
  },
}
