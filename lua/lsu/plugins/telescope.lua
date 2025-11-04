-- ~/.config/nvim/lua/lsu/plugins/telescope.lua
-- Telescope: Fuzzy finder for files, text, buffers, and more

return {
  {
    "nvim-telescope/telescope.nvim",
    
    -- UPDATED: Use master branch (actively maintained, Neovim 0.11+ compatible)
    branch = "master",
    
    dependencies = {
      "nvim-lua/plenary.nvim",
      
      {
        "nvim-telescope/telescope-fzf-native.nvim",
        build = "make",
        cond = function()
          return vim.fn.executable("make") == 1
        end,
      },
    },
    
    config = function()
      local telescope = require("telescope")
      local actions = require("telescope.actions")
      
      telescope.setup({
        defaults = {
          path_display = { "truncate" },
          
          mappings = {
            i = {
              ["<C-k>"] = actions.move_selection_previous,
              ["<C-j>"] = actions.move_selection_next,
              ["<C-q>"] = actions.send_selected_to_qflist + actions.open_qflist,
            },
          },
        },
      })
      
      pcall(telescope.load_extension, "fzf")
    end,
  },
}

