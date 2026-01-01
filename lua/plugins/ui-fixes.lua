return {
  -- 1. Disable Noice's LSP handlers and notifications completely
  {
    "folke/noice.nvim",
    opts = {
      lsp = {
        hover = { enabled = false },
        signature = { enabled = false },
      },
      notify = {
        enabled = false,
      },
    },
  },

  -- 2. Custom Large Centered Window Handlers
  {
    "neovim/nvim-lspconfig",
    init = function()
      -- === SHARED WINDOW CREATION LOGIC ===
      local function create_large_floating_window(buf, title)
        local width = math.floor(vim.o.columns * 0.75)
        local height = math.floor(vim.o.lines * 0.75)
        local col = math.floor((vim.o.columns - width) / 2)
        local row = math.floor((vim.o.lines - height) / 2)

        local win = vim.api.nvim_open_win(buf, true, {
          relative = "editor",
          width = width,
          height = height,
          row = row,
          col = col,
          style = "minimal",
          border = "rounded",
          title = title,
          title_pos = "center",
        })

        -- Window options
        vim.wo[win].wrap = true
        vim.wo[win].linebreak = true
        vim.wo[win].conceallevel = 2
        vim.wo[win].cursorline = true

        -- Close keybindings
        local close_win = function()
          if vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_win_close(win, true)
          end
        end
        vim.keymap.set("n", "q", close_win, { buffer = buf, nowait = true, silent = true })
        vim.keymap.set("n", "<Esc>", close_win, { buffer = buf, nowait = true, silent = true })

        return win
      end

      -- === HOVER HANDLER (Shift+K) ===
      vim.lsp.handlers["textDocument/hover"] = function(_, result, ctx, config)
        config = config or {}
        config.border = "rounded"

        if not (result and result.contents) then
          return
        end

        local markdown_lines = vim.lsp.util.convert_input_to_markdown_lines(result.contents)
        markdown_lines = vim.lsp.util.trim_empty_lines(markdown_lines)

        if vim.tbl_isempty(markdown_lines) then
          return
        end

        -- Create buffer and populate
        local buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, markdown_lines)
        vim.bo[buf].filetype = "markdown"
        vim.bo[buf].bufhidden = "wipe"

        -- Create large centered window
        local win = create_large_floating_window(buf, " LSP Documentation ")

        -- Scroll to top
        pcall(vim.api.nvim_win_set_cursor, win, { 1, 0 })

        return buf, win
      end

      -- === SIGNATURE HELP HANDLER (<leader>ck) ===
      vim.lsp.handlers["textDocument/signatureHelp"] = function(_, result, ctx, config)
        config = config or {}
        config.border = "rounded"

        if not (result and result.signatures and result.signatures[1]) then
          return
        end

        -- Convert signature to markdown
        local lines = vim.lsp.util.convert_signature_help_to_markdown_lines(result)
        lines = vim.lsp.util.trim_empty_lines(lines)

        if vim.tbl_isempty(lines) then
          return
        end

        -- Create buffer and populate
        local buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        vim.bo[buf].filetype = "markdown"
        vim.bo[buf].bufhidden = "wipe"

        -- Create large centered window
        local win = create_large_floating_window(buf, " Signature Help (Overloads) ")

        -- Scroll to top
        pcall(vim.api.nvim_win_set_cursor, win, { 1, 0 })

        return buf, win
      end
    end,
  },
}
