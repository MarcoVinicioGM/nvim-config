-- enhanced-csharp-docs-v2.lua
-- Hybrid Documentation System (v6 - With File-Based Caching)
-- Logic: Cache -> Local Reflection (Fast) -> Fallback to Gemini Grounding (Official Docs)

return {
  {
    name = "enhanced-csharp-docs",
    dir = vim.fn.stdpath("config") .. "/lua/plugins",
    ft = { "cs" },
    dependencies = { "nvim-lua/plenary.nvim" },
    config = function()
      -- ============================================================
      -- CONFIGURATION
      -- ============================================================
      local config = {
        extractor_path = vim.fn.stdpath("data") .. "/csharp-docs",
        cache_dir = vim.fn.stdpath("cache") .. "/csharp-docs-cache",
        cache_enabled = true,
        cache_ttl = 60 * 60 * 24 * 90, -- 90 days in seconds
        window_width = 0.85,
        window_height = 0.85,
        ai_model = "gemini-3-flash-preview",
        max_output_tokens = 4096,
      }

      local state = {
        buf = nil,
        win = nil,
        last_result = nil,
        show_table = true,
      }

      -- ============================================================
      -- CACHE HELPERS (File-based persistence)
      -- ============================================================
      local Cache = {}

      function Cache.get_path(key)
        -- Create safe filename from key using simple hash
        local hash = 0
        local bit = require("bit")
        for i = 1, #key do
          hash = bit.band(bit.lshift(hash, 5) - hash + key:byte(i), 0xFFFFFFFF)
        end
        return config.cache_dir .. "/" .. string.format("%08x", hash) .. ".json"
      end

      function Cache.ensure_dir()
        vim.fn.mkdir(config.cache_dir, "p")
      end

      function Cache.get(symbol, context)
        if not config.cache_enabled then
          return nil
        end

        local key = (symbol or "") .. ":" .. (context or "")
        local path = Cache.get_path(key)

        if vim.fn.filereadable(path) == 0 then
          return nil
        end

        -- Check TTL based on file modification time
        local mtime = vim.fn.getftime(path)
        if os.time() - mtime > config.cache_ttl then
          vim.fn.delete(path)
          return nil
        end

        local content = vim.fn.readfile(path)
        if not content or #content == 0 then
          return nil
        end

        local ok, data = pcall(vim.fn.json_decode, table.concat(content, "\n"))
        if ok and data then
          return data
        end
        return nil
      end

      function Cache.set(symbol, context, data)
        if not config.cache_enabled then
          return
        end

        Cache.ensure_dir()
        local key = (symbol or "") .. ":" .. (context or "")
        local path = Cache.get_path(key)

        local ok, json = pcall(vim.fn.json_encode, data)
        if ok then
          vim.fn.writefile({ json }, path)
        end
      end

      function Cache.clear()
        if vim.fn.isdirectory(config.cache_dir) == 1 then
          vim.fn.delete(config.cache_dir, "rf")
          vim.notify("C# docs cache cleared", vim.log.levels.INFO)
        else
          vim.notify("Cache directory does not exist", vim.log.levels.INFO)
        end
      end

      -- ============================================================
      -- 1. TYPE RESOLVER (Simplified)
      -- ============================================================
      local TypeResolver = {}

      function TypeResolver.get_hover_text(bufnr, callback)
        local params = vim.lsp.util.make_position_params()
        vim.lsp.buf_request(bufnr, "textDocument/hover", params, function(err, result)
          if err or not result or not result.contents then
            callback(nil)
            return
          end

          local text = ""
          if type(result.contents) == "string" then
            text = result.contents
          elseif result.contents.value then
            text = result.contents.value
          elseif type(result.contents) == "table" then
            for _, item in ipairs(result.contents) do
              if type(item) == "string" then
                text = text .. item
              elseif item.value then
                text = text .. item.value
              end
            end
          end
          text = text:gsub("```csharp", ""):gsub("```", ""):gsub("^%s+", ""):gsub("%s+$", "")
          callback(text)
        end)
      end

      function TypeResolver.resolve(bufnr, symbol, callback)
        local ext_map = {
          ["Where"] = "System.Linq.Enumerable",
          ["Select"] = "System.Linq.Enumerable",
          ["ToList"] = "System.Linq.Enumerable",
          ["Any"] = "System.Linq.Enumerable",
          ["FirstOrDefault"] = "System.Linq.Enumerable",
        }
        if ext_map[symbol] then
          callback(ext_map[symbol])
          return
        end

        TypeResolver.get_hover_text(bufnr, function(text)
          if not text then
            callback(nil)
            return
          end
          local type_name = text:match("([%w%.]+)%." .. symbol)
          if type_name then
            callback(type_name)
          else
            callback(nil)
          end
        end)
      end

      -- ============================================================
      -- 2. UI & FORMATTING (Rich Version)
      -- ============================================================
      local function close_window()
        if state.win and vim.api.nvim_win_is_valid(state.win) then
          vim.api.nvim_win_close(state.win, true)
          state.win = nil
        end
      end

      local function format_result(data, source_type)
        local lines = {}
        local function add(...)
          for _, l in ipairs({ ... }) do
            table.insert(lines, l)
          end
        end
        local function add_blank()
          table.insert(lines, "")
        end

        local icon = source_type == "AI" and "🤖" or "📚"
        add(
          "# "
            .. icon
            .. " "
            .. (data.symbol or "Docs")
            .. " - "
            .. (source_type == "AI" and "Official Web Docs" or "Local Reflection")
        )
        add_blank()
        add("**Type:** `" .. (data.type or "Unknown") .. "`")
        if data.typeDescription then
          add("*" .. data.typeDescription .. "*")
        end
        add("**Overloads:** " .. (data.overloadCount or "?"))

        if data.sourceUrl then
          add("✅ **Source:** [" .. data.sourceUrl .. "](" .. data.sourceUrl .. ")")
        end

        add_blank()
        add("---")
        add_blank()

        add("## 🎯 Quick Start")
        add_blank()
        add(data.quickStart or "No quick start available.")
        add_blank()
        if data.mostCommon then
          add("**Most Common:** `" .. data.mostCommon .. "`")
          add_blank()
        end

        if data.commonPatterns and #data.commonPatterns > 0 then
          add("---", "", "## 💡 Common Patterns", "")
          for _, p in ipairs(data.commonPatterns) do
            add("### " .. (p.title or "Pattern"))
            add(p.description or "")
            add("```csharp")
            add(p.example or "")
            add("```", "")
          end
        end

        if state.show_table and data.comparisonTable and #data.comparisonTable > 0 then
          add("---", "", "## 🔍 Which Overload Should I Use?", "")
          add("| Signature | Use Case | Perf | Complexity |")
          add("|-----------|----------|------|------------|")
          for _, row in ipairs(data.comparisonTable) do
            add(
              string.format(
                "| `%s` | %s | %s | %s |",
                row.signature or "",
                row.useCase or "",
                row.performance or "",
                row.complexity or ""
              )
            )
          end
          add_blank()
          add("*Press `t` to toggle this table*")
          add_blank()
        end

        if data.groups and #data.groups > 0 then
          add("---", "", "## 📋 All Overloads by Category", "")
          for _, group in ipairs(data.groups) do
            add("### " .. group.category)
            if group.description and group.description ~= "" then
              add("*" .. group.description .. "*")
            end
            add_blank()
            for i, overload in ipairs(group.overloads) do
              add("#### " .. i .. ". `" .. (overload.shortSignature or "Signature") .. "`")
              add_blank()
              if overload.tags and #overload.tags > 0 then
                add("*Tags: " .. table.concat(overload.tags, ", ") .. "*")
              end
              add("```csharp", overload.signature or "", "```")

              if overload.useCase and overload.useCase ~= "" then
                add("**Use Case:** " .. overload.useCase)
              end
              if overload.performanceRating then
                add("**Performance:** " .. string.rep("⭐", overload.performanceRating))
              end
              if overload.summary and overload.summary ~= "" then
                add_blank()
                add(overload.summary)
              end

              if overload.parameters and #overload.parameters > 0 then
                add_blank()
                add("**Parameters:**")
                for _, param in ipairs(overload.parameters) do
                  local pl = string.format("- `%s` (%s)", param.name, param.type)
                  if param.description and param.description ~= "" then
                    pl = pl .. ": " .. param.description
                  end
                  if param.isOptional then
                    pl = pl .. " *(optional" .. (param.defaultValue and (": " .. param.defaultValue) or "") .. ")*"
                  end
                  add(pl)
                end
              end

              if overload.returns and overload.returns ~= "" then
                add_blank()
                add("**Returns:** " .. overload.returns)
              end

              add_blank()
              add("---")
              add_blank()
            end
          end
        elseif data.overloads then
          for i, overload in ipairs(data.overloads) do
            add("### Overload " .. i)
            add("```csharp", overload.signature or "", "```")
            add_blank()
          end
        end

        add("---", "", "**Keys:** `q` Close | `t` Table")
        return lines
      end

      -- Helper to flatten lines with embedded newlines
      local function flatten_lines(lines)
        local flat = {}
        for _, line in ipairs(lines) do
          for sub in (line .. "\n"):gmatch("(.-)\n") do
            table.insert(flat, sub)
          end
        end
        return flat
      end

      local function create_window(lines)
        close_window()
        state.buf = vim.api.nvim_create_buf(false, true)

        -- Flatten any embedded newlines in the lines table
        local flat_lines = flatten_lines(lines)

        vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, flat_lines)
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
          title = " C# Documentation ",
          title_pos = "center",
        })

        vim.wo[state.win].wrap = true
        vim.wo[state.win].conceallevel = 2
        vim.wo[state.win].cursorline = true

        local opts = { buffer = state.buf, silent = true, nowait = true }
        vim.keymap.set("n", "q", close_window, opts)
        vim.keymap.set("n", "<Esc>", close_window, opts)
        vim.keymap.set("n", "t", function()
          state.show_table = not state.show_table
          if state.last_result then
            local new_lines = format_result(state.last_result.data, state.last_result.source)
            local flat = flatten_lines(new_lines)
            vim.bo[state.buf].modifiable = true
            vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, flat)
            vim.bo[state.buf].modifiable = false
          end
        end, opts)
      end

      -- ============================================================
      -- 3. AI FALLBACK SYSTEM (Gemini + Grounding)
      -- ============================================================
      local function fetch_ai_fallback(symbol, context_text)
        -- Check cache first
        local cached = Cache.get(symbol, context_text)
        if cached then
          vim.notify("📦 Loaded from cache", vim.log.levels.INFO)
          state.last_result = { data = cached, source = "AI" }
          local lines = format_result(cached, "AI")
          create_window(lines)
          return
        end

        local api_key = os.getenv("API_KEY")
        if not api_key then
          vim.notify("API_KEY missing. Cannot perform AI fallback.", vim.log.levels.ERROR)
          return
        end

        vim.notify("⚡ Searching Official Microsoft Docs...", vim.log.levels.INFO)

        local prompt = string.format(
          [[
          TASK: Search for the OFFICIAL Microsoft Learn documentation for: %s
          
          CONTEXT: %s
          
          INSTRUCTIONS:
          1. Use Google Search to find the official "learn.microsoft.com" page.
          2. READ the content.
          3. Generate a JSON object matching this structure EXACTLY. Ensure "groups", "parameters", and "returns" are populated for the 3 most important overloads.
          
          JSON Structure:
          {
            "symbol": "MethodName",
            "type": "ContainingType",
            "sourceUrl": "https://learn.microsoft.com/...",
            "overloadCount": 3,
            "typeDescription": "Summary",
            "quickStart": "One sentence summary",
            "mostCommon": "Signature of most common",
            "commonPatterns": [ { "title": "Name", "description": "Desc", "example": "code" } ],
            "comparisonTable": [ { "signature": "ShortSig", "useCase": "When", "performance": "High", "complexity": "Low" } ],
            "groups": [
              {
                "category": "Main Overloads",
                "description": "Primary usage",
                "overloads": [
                  {
                    "shortSignature": "Method(int)", 
                    "signature": "public void Method(int i)", 
                    "summary": "Summary",
                    "useCase": "Usage",
                    "performanceRating": 3,
                    "tags": ["tag"],
                    "parameters": [ { "name": "i", "type": "int", "description": "Desc", "isOptional": false } ],
                    "returns": "void"
                  }
                ]
              }
            ]
          }
        ]],
          symbol,
          context_text or ""
        )

        local url = "https://generativelanguage.googleapis.com/v1beta/models/"
          .. config.ai_model
          .. ":generateContent?key="
          .. api_key

        require("plenary.curl").post(url, {
          body = vim.fn.json_encode({
            contents = { { parts = { { text = prompt } } } },
            tools = { { google_search = vim.empty_dict() } },
            generationConfig = { maxOutputTokens = config.max_output_tokens },
          }),
          headers = { ["Content-Type"] = "application/json" },
          callback = vim.schedule_wrap(function(response)
            if response.status ~= 200 then
              vim.notify(
                "AI Fallback failed: " .. response.status .. "\n" .. (response.body or ""),
                vim.log.levels.ERROR
              )
              return
            end

            local ok, data = pcall(vim.fn.json_decode, response.body)
            if not ok or not data.candidates then
              vim.notify("Failed to decode API response.", vim.log.levels.ERROR)
              return
            end

            -- [CHANGED] Show token usage notification
            if data.usageMetadata and data.usageMetadata.totalTokenCount then
              local tokens = data.usageMetadata.totalTokenCount
              vim.notify(
                string.format("Tokens Used: %d", tokens),
                vim.log.levels.INFO,
                { title = "AI Stats", timeout = 3000 }
              )
            end

            local raw_text = data.candidates[1].content.parts[1].text
            raw_text = raw_text:gsub("```json", ""):gsub("```", ""):gsub("^%s+", ""):gsub("%s+$", "")

            local json_ok, json_data = pcall(vim.fn.json_decode, raw_text)
            if not json_ok then
              vim.notify("Failed to parse AI response.", vim.log.levels.ERROR)
              return
            end

            -- Save to cache
            Cache.set(symbol, context_text, json_data)

            state.last_result = { data = json_data, source = "AI" }
            local lines = format_result(json_data, "AI")
            create_window(lines)
          end),
        })
      end

      -- ============================================================
      -- 4. MAIN ORCHESTRATOR
      -- ============================================================
      local function fetch_docs()
        local symbol = vim.fn.expand("<cword>")
        if not symbol or symbol == "" then
          vim.notify("No symbol selected", vim.log.levels.WARN)
          return
        end

        local bufnr = vim.api.nvim_get_current_buf()

        TypeResolver.resolve(bufnr, symbol, function(type_name)
          if not type_name then
            TypeResolver.get_hover_text(bufnr, function(hover_text)
              fetch_ai_fallback(symbol, hover_text)
            end)
            return
          end

          local proj_file = config.extractor_path .. "/EnhancedExtractor.csproj"
          if vim.fn.filereadable(proj_file) == 0 then
            fetch_ai_fallback(symbol, "Type: " .. type_name)
            return
          end

          vim.notify("Attempting local extraction...", vim.log.levels.INFO)

          local cmd = string.format(
            "cd %s && dotnet run -c Release --no-build -- %s %s 2>&1",
            vim.fn.shellescape(config.extractor_path),
            vim.fn.shellescape(type_name),
            vim.fn.shellescape(symbol)
          )

          vim.fn.jobstart(cmd, {
            stdout_buffered = true,
            stderr_buffered = true,
            on_stdout = function(_, data)
              if not data or #data == 0 then
                return
              end
              local json_str = table.concat(data, "\n")
              if json_str:match("^%s*$") then
                return
              end

              local ok, result = pcall(vim.fn.json_decode, json_str)
              if ok then
                state.last_result = { data = result, source = "Local" }
                local lines = format_result(result, "Local")
                vim.schedule(function()
                  create_window(lines)
                end)
              else
                vim.schedule(function()
                  fetch_ai_fallback(symbol, "Type: " .. type_name)
                end)
              end
            end,
            on_stderr = function(_, data)
              local err = table.concat(data, "\n")
              if err and #err > 0 and err:match("%S") then
                vim.schedule(function()
                  fetch_ai_fallback(symbol, "Type: " .. type_name)
                end)
              end
            end,
          })
        end)
      end

      -- ============================================================
      -- 5. KEYMAPS AND COMMANDS
      -- ============================================================
      vim.keymap.set("n", "<leader>ch", fetch_docs, { desc = "C# Smart Docs (Hybrid)" })
      vim.api.nvim_create_user_command("CSharpDocsClearCache", Cache.clear, { desc = "Clear C# docs cache" })
    end,
  },
}
