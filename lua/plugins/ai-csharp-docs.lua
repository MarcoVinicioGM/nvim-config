return {
  {
    name = "ai-csharp-docs",
    dir = vim.fn.stdpath("config") .. "/lua/plugins",
    ft = { "cs" },
    dependencies = { "nvim-lua/plenary.nvim" },
    config = function()
      -- ============================================================
      -- CONFIGURATION
      -- ============================================================
      local config = {
        window_width = 0.85,
        window_height = 0.85,
        -- We use 1.5 Pro because it is better at synthesizing search results than Flash
        model = "gemini-3-flash-preview",
      }

      local state = {
        buf = nil,
        win = nil,
      }

      -- ============================================================
      -- UI FORMATTING
      -- ============================================================
      local function format_result_to_markdown(data)
        local lines = {}
        local function add(...)
          for _, l in ipairs({ ... }) do
            table.insert(lines, l)
          end
        end
        local function add_blank()
          table.insert(lines, "")
        end

        add("# 📚 " .. (data.symbol or "Unknown") .. " - Official Docs")
        add_blank()
        add("**Type:** `" .. (data.type or "Unknown") .. "`")
        add("*" .. (data.typeDescription or "") .. "*")
        add_blank()

        -- Source Verification Badge
        if data.sourceUrl then
          add("✅ **Source:** [" .. data.sourceUrl .. "](" .. data.sourceUrl .. ")")
          add_blank()
        end

        add("---")
        add_blank()
        add("## 🎯 Quick Start")
        add_blank()
        add(data.quickStart or "No quick start available.")
        add_blank()

        if data.commonPatterns then
          add("---", "", "## 💡 Common Patterns", "")
          for _, p in ipairs(data.commonPatterns) do
            add("### " .. p.title)
            add(p.description)
            add("```csharp")
            add(p.example)
            add("```", "")
          end
        end

        if data.comparisonTable and #data.comparisonTable > 0 then
          add("---", "", "## 🔍 Overload Comparison", "")
          add("| Signature | Use Case | Perf |")
          add("|-----------|----------|------|")
          for _, row in ipairs(data.comparisonTable) do
            add(string.format("| `%s` | %s | %s |", row.signature, row.useCase, row.performance or "Avg"))
          end
          add_blank()
        end

        add("---", "", "**Keys:** `q` Close")
        return lines
      end

      -- ============================================================
      -- UI WINDOW MANAGEMENT
      -- ============================================================
      local function create_window(lines)
        if state.win and vim.api.nvim_win_is_valid(state.win) then
          vim.api.nvim_win_close(state.win, true)
        end

        state.buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
        vim.bo[state.buf].filetype = "markdown"
        vim.bo[state.buf].modifiable = false

        local width = math.floor(vim.o.columns * config.window_width)
        local height = math.floor(vim.o.lines * config.window_height)
        local col = math.floor((vim.o.columns - width) / 2)
        local row = math.floor((vim.o.lines - height) / 2)

        state.win = vim.api.nvim_open_win(state.buf, true, {
          relative = "editor",
          width = width,
          height = height,
          col = col,
          row = row,
          style = "minimal",
          border = "rounded",
          title = " Live Documentation (Microsoft Learn) ",
          title_pos = "center",
        })

        vim.wo[state.win].wrap = true
        vim.wo[state.win].conceallevel = 2

        local opts = { buffer = state.buf, silent = true, nowait = true }
        vim.keymap.set("n", "q", function()
          vim.api.nvim_win_close(state.win, true)
        end, opts)
        vim.keymap.set("n", "<Esc>", function()
          vim.api.nvim_win_close(state.win, true)
        end, opts)
      end

      -- ============================================================
      -- GEMINI API INTERACTION (WITH SEARCH GROUNDING)
      -- ============================================================
      local function fetch_ai_docs(signature)
        local api_key = os.getenv("API_KEY")
        if not api_key then
          vim.notify("Missing API_KEY environment variable", vim.log.levels.ERROR)
          return
        end

        vim.notify("🔍 Searching Microsoft Learn for: " .. signature .. "...", vim.log.levels.INFO)

        -- Strict prompt to enforce lookup
        local prompt = string.format(
          [[
          TASK: Search specifically for the OFFICIAL Microsoft Learn documentation for the C# symbol below.
          
          Symbol: %s
          
          INSTRUCTIONS:
          1. Use the Google Search Tool to find the official "learn.microsoft.com" page for this specific method/class.
          2. READ the content of that page.
          3. Generate a JSON object based strictly on that page's content.
          4. Include the URL you found in the "sourceUrl" field.
          
          JSON Structure:
          {
            "symbol": "MethodName",
            "type": "ContainingType",
            "sourceUrl": "https://learn.microsoft.com/...",
            "typeDescription": "Summary from docs",
            "quickStart": "One sentence summary of usage",
            "commonPatterns": [
              { "title": "Pattern Name", "description": "Desc", "example": "code" }
            ],
            "comparisonTable": [
              { "signature": "method(arg)", "useCase": "When to use", "performance": "High/Med/Low" }
            ]
          }
        ]],
          signature
        )

        local url = "https://generativelanguage.googleapis.com/v1beta/models/"
          .. config.model
          .. ":generateContent?key="
          .. api_key

        -- The Payload enabling Search
        local payload = {
          contents = { { parts = { { text = prompt } } } },
          tools = {
            { google_search_retrieval = {} }, -- This enables the "Grounding" capability
          },
        }

        require("plenary.curl").post(url, {
          body = vim.fn.json_encode(payload),
          headers = { ["Content-Type"] = "application/json" },
          callback = vim.schedule_wrap(function(response)
            if response.status ~= 200 then
              vim.notify("Gemini API Error: " .. response.status .. "\n" .. response.body, vim.log.levels.ERROR)
              return
            end

            local ok, data = pcall(vim.fn.json_decode, response.body)
            if not ok or not data.candidates then
              return
            end

            local raw_text = data.candidates[1].content.parts[1].text

            -- Clean markdown blocks
            raw_text = raw_text:gsub("```json", ""):gsub("```", ""):gsub("^%s+", ""):gsub("%s+$", "")

            local json_ok, json_data = pcall(vim.fn.json_decode, raw_text)
            if not json_ok then
              -- Fallback if AI replies with text instead of JSON
              vim.notify("Received non-JSON response from AI. Check the prompt.", vim.log.levels.WARN)
              return
            end

            local lines = format_result_to_markdown(json_data)
            create_window(lines)
          end),
        })
      end

      -- ============================================================
      -- MAIN LOGIC
      -- ============================================================
      local function get_docs()
        local bufnr = vim.api.nvim_get_current_buf()
        local clients = vim.lsp.get_clients({ bufnr = bufnr })
        if #clients == 0 then
          vim.notify("No LSP attached", vim.log.levels.WARN)
          return
        end

        local params = vim.lsp.util.make_position_params()

        vim.lsp.buf_request(bufnr, "textDocument/hover", params, function(err, result)
          if err or not result or not result.contents then
            vim.notify("No symbol info found via LSP", vim.log.levels.WARN)
            return
          end

          local hover_text = ""
          if type(result.contents) == "string" then
            hover_text = result.contents
          elseif result.contents.value then
            hover_text = result.contents.value
          elseif type(result.contents) == "table" then
            for _, item in ipairs(result.contents) do
              if type(item) == "string" then
                hover_text = hover_text .. item
              elseif item.value then
                hover_text = hover_text .. item.value
              end
            end
          end

          -- Clean up text
          hover_text = hover_text:gsub("```csharp", ""):gsub("```", ""):gsub("^%s+", ""):gsub("%s+$", "")

          if hover_text == "" then
            vim.notify("LSP returned empty hover text", vim.log.levels.WARN)
            return
          end

          fetch_ai_docs(hover_text)
        end)
      end

      vim.keymap.set("n", "<leader>cH", get_docs, { desc = "AI Official Docs (Search Grounded)" })
    end,
  },
}
