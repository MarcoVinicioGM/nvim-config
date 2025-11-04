-- ~/.config/nvim/lua/lsu/plugins/treesitter.lua
-- Treesitter: Modern syntax highlighting using Abstract Syntax Trees

return {
  {
    -- Main treesitter plugin
    "nvim-treesitter/nvim-treesitter",
    
    -- build: Command to run after install/update
    -- TSUpdate installs/updates language parsers
    build = ":TSUpdate",
    
    -- event: When to load this plugin
    -- BufReadPost = after opening a file
    -- BufNewFile = when creating a new file
    -- This lazy-loads treesitter (only when editing files, not on startup)
    event = { "BufReadPost", "BufNewFile" },
    
    -- opts: Configuration options (shorthand for calling setup())
    opts = {
      -- ensure_installed: Languages to always have installed
      -- "c" is required by treesitter itself
      ensure_installed = {
        "c",
        "lua",
        "vim",
        "vimdoc",
        "query",
        -- Add your commonly used languages here
        "python",
        "javascript",
        "typescript",
        "html",
        "css",
        "json",
        "markdown",
        "markdown_inline",
        "bash",
      },
      
      -- auto_install: Automatically install missing parsers when opening files
      -- If you open a .go file, it installs the Go parser
      auto_install = true,
      
      -- highlight: Enable treesitter-based syntax highlighting
      highlight = {
        enable = true,
        
        -- additional_vim_regex_highlighting: Use both treesitter AND old regex
        -- false = only use treesitter (recommended for performance)
        -- Set to { "markdown" } if you have issues with markdown highlighting
        additional_vim_regex_highlighting = false,
      },
      
      -- indent: Enable treesitter-based indentation
      -- More accurate than the old indent logic
      indent = {
        enable = true,
      },
      
      -- incremental_selection: Select code blocks intelligently
      -- Start small, expand to function, expand to class, etc.
      incremental_selection = {
        enable = true,
        keymaps = {
          -- These keymaps work in visual mode
          init_selection = "<C-space>",    -- Start selection (Ctrl+Space)
          node_incremental = "<C-space>",  -- Expand selection
          scope_incremental = false,        -- Disabled (we don't need this)
          node_decremental = "<bs>",        -- Shrink selection (Backspace)
        },
      },
    },
    
    -- config: Run after the plugin loads
    config = function(_, opts)
      -- Load treesitter
      require("nvim-treesitter.configs").setup(opts)
      
      -- Optional: Set foldmethod to use treesitter
      -- This makes code folding smarter (fold by function/class)
      vim.opt.foldmethod = "expr"
      vim.opt.foldexpr = "nvim_treesitter#foldexpr()"
      vim.opt.foldenable = false  -- Start with folds open
    end,
  },
}

