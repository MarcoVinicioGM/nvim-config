return {
  {
    "nvim-lua/plenary.nvim",
    lazy = true,
  },
  {
    "neovim/nvim-lspconfig",
    config = function()
      -- === 1. FETCH MICROSOFT DOCS ===
      _G.fetch_dotnet_docs = function()
        local word = vim.fn.expand("<cWORD>") -- Get word under cursor
        word = word:gsub("[%(%)%;,]", "") -- Clean up punctuation

        vim.notify("Fetching docs for: " .. word, vim.log.levels.INFO)

        -- Build URL for Microsoft docs
        local base_url = "https://learn.microsoft.com/en-us/dotnet/api/"
        local search_url = base_url .. "system.console." .. word:lower()

        -- Fetch using curl
        require("plenary.curl").get(search_url, {
          callback = vim.schedule_wrap(function(response)
            if response.status ~= 200 then
              -- Try alternative URL patterns
              local alt_url = base_url .. word:lower()
              require("plenary.curl").get(alt_url, {
                callback = vim.schedule_wrap(function(alt_response)
                  if alt_response.status ~= 200 then
                    vim.notify(
                      "Could not fetch docs. Try searching manually at learn.microsoft.com",
                      vim.log.levels.WARN
                    )
                    -- Open browser as fallback
                    local browser_url = "https://learn.microsoft.com/en-us/search/?terms=" .. word
                    vim.fn.system(string.format("open '%s'", browser_url))
                    return
                  end
                  local content = _G.parse_ms_docs(alt_response.body, word)
                  _G.show_docs_window(content, word)
                end),
              })
              return
            end

            local content = _G.parse_ms_docs(response.body, word)
            _G.show_docs_window(content, word)
          end),
        })
      end

      -- === 2. PARSE MICROSOFT DOCS HTML ===
      _G.parse_ms_docs = function(html, term)
        local lines = {}

        -- Extract the main content
        local content = html:match("<main[^>]*>(.-)</main>") or html

        -- Remove script and style tags
        content = content:gsub("<script[^>]*>.-</script>", "")
        content = content:gsub("<style[^>]*>.-</style>", "")

        -- Convert HTML to markdown
        content = content:gsub("<h1[^>]*>(.-)</h1>", "# %1\n\n")
        content = content:gsub("<h2[^>]*>(.-)</h2>", "\n## %1\n\n")
        content = content:gsub("<h3[^>]*>(.-)</h3>", "\n### %1\n\n")
        content = content:gsub("<h4[^>]*>(.-)</h4>", "\n#### %1\n\n")
        content = content:gsub("<p[^>]*>(.-)</p>", "%1\n\n")
        content = content:gsub("<code[^>]*>(.-)</code>", "`%1`")
        content = content:gsub("<pre[^>]*>(.-)</pre>", "\n```\n%1\n```\n\n")
        content = content:gsub("<li[^>]*>(.-)</li>", "- %1\n")
        content = content:gsub("<strong>(.-)</strong>", "**%1**")
        content = content:gsub("<em>(.-)</em>", "*%1*")

        -- Remove remaining HTML tags
        content = content:gsub("<[^>]+>", "")

        -- Decode HTML entities
        content = content:gsub("&lt;", "<")
        content = content:gsub("&gt;", ">")
        content = content:gsub("&amp;", "&")
        content = content:gsub("&quot;", '"')
        content = content:gsub("&#39;", "'")
        content = content:gsub("&nbsp;", " ")

        -- Add header
        table.insert(lines, "# 📖 Microsoft Documentation")
        table.insert(lines, "")
        table.insert(lines, "**Function:** " .. term)
        table.insert(lines, "")
        table.insert(lines, "---")
        table.insert(lines, "")

        -- Split into lines
        for line in content:gmatch("[^\r\n]+") do
          local trimmed = line:match("^%s*(.-)%s*$")
          if trimmed ~= "" then
            table.insert(lines, trimmed)
          end
        end

        if #lines <= 6 then
          lines = {
            "# ⚠️ Documentation Not Found",
            "",
            "Could not parse Microsoft docs for: **" .. term .. "**",
            "",
            "**Suggestions:**",
            "- Check the function name spelling",
            "- Try searching manually: https://learn.microsoft.com",
            "- Use `gd` to go to definition and read source",
            "",
            "Press 'q' to close, or press 'B' to open browser search",
          }
        else
          table.insert(lines, "")
          table.insert(lines, "---")
          table.insert(lines, "")
          table.insert(lines, "*Press 'A' to explain this with Gemini AI*")
          table.insert(lines, "*Press 'B' to open in browser*")
        end

        return lines
      end

      -- === 3. DISPLAY DOCS WINDOW ===
      _G.show_docs_window = function(lines, title)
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
          title = " 📖 .NET Docs: " .. title .. " ",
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

        -- Close with q or Esc
        vim.keymap.set("n", "q", close_win, { buffer = buf, nowait = true, silent = true })
        vim.keymap.set("n", "<Esc>", close_win, { buffer = buf, nowait = true, silent = true })

        -- Press 'A' to send to Gemini
        vim.keymap.set("n", "A", function()
          local all_text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
          _G.explain_docs_with_gemini(all_text, title)
          close_win()
        end, { buffer = buf, nowait = true, silent = true, desc = "Explain with AI" })

        -- Press 'B' to open in browser
        vim.keymap.set("n", "B", function()
          local url = "https://learn.microsoft.com/en-us/search/?terms=" .. title
          vim.fn.system(string.format("open '%s'", url))
          vim.notify("Opened browser search for: " .. title, vim.log.levels.INFO)
        end, { buffer = buf, nowait = true, silent = true, desc = "Open in Browser" })

        vim.api.nvim_win_set_cursor(win, { 1, 0 })
      end

      -- === 4. SEND DOCS TO GEMINI ===
      _G.explain_docs_with_gemini = function(docs_content, function_name)
        local prompt = string.format(
          "I'm reading Microsoft's .NET documentation for `%s`. Explain this like a senior engineer:\n\n"
            .. "1. **Core Purpose** (2 sentences)\n"
            .. "2. **Common Patterns** (3 real-world examples)\n"
            .. "3. **Gotchas & Edge Cases** (what breaks or surprises people)\n"
            .. "4. **Best Practices**\n\n"
            .. "Documentation:\n%s",
          function_name,
          docs_content:sub(1, 4000) -- Limit to avoid token limits
        )

        _G.send_request("gemini-3-flash-preview", prompt, "AI Docs: " .. function_name)
      end

      -- === 5. FETCH AND EXPLAIN (ONE COMMAND) ===
      _G.fetch_and_explain_docs = function()
        local word = vim.fn.expand("<cWORD>")
        word = word:gsub("[%(%)%;,]", "")

        vim.notify("Fetching docs + AI explanation for: " .. word, vim.log.levels.INFO)

        local search_url = "https://learn.microsoft.com/en-us/dotnet/api/system.console." .. word:lower()

        require("plenary.curl").get(search_url, {
          callback = vim.schedule_wrap(function(response)
            if response.status ~= 200 then
              vim.notify("Could not fetch docs for AI analysis", vim.log.levels.WARN)
              return
            end

            local content_lines = _G.parse_ms_docs(response.body, word)
            local content_text = table.concat(content_lines, "\n")
            _G.explain_docs_with_gemini(content_text, word)
          end),
        })
      end
    end,
  },
}
