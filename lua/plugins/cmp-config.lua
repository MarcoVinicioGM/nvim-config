return {
  "hrsh7th/nvim-cmp",
  -- This 'opts' function will merge with the default LazyVim config
  opts = function(_, opts)
    local cmp = require("cmp")

    -- These are the new, smarter keymappings
    opts.mapping = vim.tbl_extend("force", opts.mapping, {
      -- Use Tab and S-Tab to navigate the completion menu
      ["<Tab>"] = cmp.mapping.select_next_item({ behavior = cmp.SelectBehavior.Insert }),
      ["<S-Tab>"] = cmp.mapping.select_prev_item({ behavior = cmp.SelectBehavior.Insert }),

      -- Make <Enter> only confirm if you've manually selected an item
      ["<CR>"] = cmp.mapping.confirm({
        behavior = cmp.ConfirmBehavior.Insert,
        select = false, -- THIS IS THE KEY: only confirm if *manually* selected
      }),
    })
  end,
}
