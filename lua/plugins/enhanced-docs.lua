return {
  {
    "neovim/nvim-lspconfig",
    config = function()
      _G.show_enhanced_docs = function()
        local params = vim.lsp.util.make_position_params()
        local bufnr = vim.api.nvim_get_current_buf()

        -- Get all active clients for this buffer
        local clients = vim.lsp.get_clients({ bufnr = bufnr })
        if #clients == 0 then
          vim.notify("No LSP client attached", vim.log.levels.WARN)
          return
        end

        -- Use the first client (usually Roslyn for C#)
        local client = clients[1]

        -- Request signature help with proper client context
        client.request("textDocument/signatureHelp", params, function(err, result)
          if err then
            vim.notify("LSP Error: " .. tostring(err), vim.log.levels.ERROR)
            return
          end

          if not result or not result.signatures or #result.signatures == 0 then
            -- Fallback: show hover instead
            vim.notify("No signature help available, showing hover", vim.log.levels.INFO)
            vim.lsp.buf.hover()
            return
          end

          -- Build comprehensive markdown
          local lines = {}
          table.insert(lines, "# 📚 Method Documentation")
          table.insert(lines, "")
          table.insert(lines, string.format("**Total Overloads:** %d", #result.signatures))
          table.insert(lines, "")
          table.insert(lines, "---")
          table.insert(lines, "")

          for i, sig in ipairs(result.signatures) do
            table.insert(lines, string.format("## Overload %d of %d", i, #result.signatures))
            table.insert(lines, "")
            table.insert(lines, "```csharp")
            table.insert(lines, sig.label or "")
            table.insert(lines, "```")
            table.insert(lines, "")

            -- Add documentation
            if sig.documentation then
              local doc_text = type(sig.documentation) == "string" and sig.documentation
                or (sig.documentation.value or "")
              if doc_text ~= "" then
                table.insert(lines, doc_text)
                table.insert(lines, "")
              end
            end

            -- Add parameter details
            if sig.parameters and #sig.parameters > 0 then
              table.insert(lines, "**Parameters:**")
              table.insert(lines, "")
              for _, param in ipairs(sig.parameters) do
                local label = type(param.label) == "string" and param.label or (param.label[1] or "")
                local param_doc = ""
                if param.documentation then
                  param_doc = type(param.documentation) == "string" and param.documentation
                    or (param.documentation.value or "")
                end
                table.insert(lines, string.format("- **`%s`**: %s", label, param_doc))
              end
              table.insert(lines, "")
            end

            if i < #result.signatures then
              table.insert(lines, "---")
              table.insert(lines, "")
            end
          end

          -- Create Gemini-style window
          local buf = vim.api.nvim_create_buf(false, true)
          vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
          vim.bo[buf].filetype = "markdown"
          vim.bo[buf].bufhidden = "wipe"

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
            title = " 📚 All Overloads & Documentation ",
            title_pos = "center",
          })

          vim.wo[win].wrap = true
          vim.wo[win].linebreak = true
          vim.wo[win].conceallevel = 2
          vim.wo[win].cursorline = true

          local close_win = function()
            if vim.api.nvim_win_is_valid(win) then
              vim.api.nvim_win_close(win, true)
            end
          end

          vim.keymap.set("n", "q", close_win, { buffer = buf, nowait = true, silent = true })
          vim.keymap.set("n", "<Esc>", close_win, { buffer = buf, nowait = true, silent = true })

          -- Scroll to top
          vim.api.nvim_win_set_cursor(win, { 1, 0 })
        end, bufnr)
      end
    end,
  },
}
