-- enhanced-csharp-docs-v2.lua
-- Hybrid Documentation System (v7 - Fixed)
-- Logic: Cache -> Local Reflection (Fast) -> Fallback to Gemini Grounding (Official Docs)

return {
  {
    name = "enhanced-csharp-docs",
    dir = vim.fn.stdpath("config") .. "/lua/plugins",
    ft = { "cs" },
    dependencies = { "nvim-lua/plenary.nvim" },
    config = function()
      local ai = require("config.ai")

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
        ai_model = "openai/gpt-oss-120b",
        max_output_tokens = 4096,
      }

      local state = {
        buf = nil,
        win = nil,
        last_result = nil,
        show_table = true,
        request_id = 0, -- Track active request to prevent stale updates
      }

      -- ============================================================
      -- CACHE HELPERS (File-based persistence)
      -- ============================================================
      local Cache = {}

      function Cache.get_path(key)
        -- Use SHA256 for collision-resistant hashing
        local hash = vim.fn.sha256(key):sub(1, 16)
        return config.cache_dir .. "/" .. hash .. ".json"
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
        vim.keymap.set("n", "q", close_window, { buffer = state.buf, silent = true, nowait = true, desc = "Close Documentation Window" })
        vim.keymap.set("n", "<Esc>", close_window, { buffer = state.buf, silent = true, nowait = true, desc = "Close Documentation Window" })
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
      -- 3. AI FALLBACK SYSTEM
      -- ============================================================
      local function fetch_ai_fallback(symbol, context_text, current_request_id)
        -- Check for stale request before starting
        if current_request_id ~= state.request_id then
          return
        end

        local cached = Cache.get(symbol, context_text)
        if cached then
          -- Check again before updating UI
          if current_request_id ~= state.request_id then
            return
          end
          vim.notify("📦 Loaded from cache", vim.log.levels.INFO)
          state.last_result = { data = cached, source = "AI" }
          local lines = format_result(cached, "AI")
          create_window(lines)
          return
        end

        vim.notify("⚡ Searching Official Microsoft Docs...", vim.log.levels.INFO)

        require("utils.lsp-context").get_implementation_context(function(impl_code, _)
          -- Check for stale request after async operation
          if current_request_id ~= state.request_id then
            return
          end

          local full_context = context_text
          if impl_code then
            full_context = full_context .. "\n\nSource Code of " .. symbol .. ":\n" .. impl_code
          end

          local prompt = string.format(
            [[
TASK: Generate comprehensive documentation for the C# symbol: %s

CONTEXT: %s

INSTRUCTIONS:
Based on your knowledge of the official Microsoft Learn documentation, generate a JSON object matching this structure EXACTLY.
Ensure "groups", "parameters", and "returns" are populated for the 3 most important overloads.
Return ONLY valid JSON, no markdown formatting, no additional text.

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
            full_context or ""
          )

          ai.call_ai({
            model = config.ai_model,
            prompt = prompt,
            temperature = 0.0,
            operation = "C# Docs: " .. symbol,
            show_notification = false,
            callback = function(data, error, usage)
              -- Check for stale request in callback
              if current_request_id ~= state.request_id then
                return
              end

              if error then
                vim.schedule(function()
                  vim.notify("AI Fallback failed: " .. error, vim.log.levels.ERROR)
                end)
                return
              end

              local raw_text = data.text or ""
              raw_text = raw_text:gsub("```json", ""):gsub("```", ""):gsub("^%s+", ""):gsub("%s+$", "")

              local json_ok, json_data = pcall(vim.fn.json_decode, raw_text)
              if not json_ok then
                vim.schedule(function()
                  vim.notify(
                    string.format("Failed to parse AI response.\nFirst 200 chars: %s", raw_text:sub(1, 200)),
                    vim.log.levels.ERROR
                  )
                end)
                return
              end

              if not json_data.symbol or not json_data.type then
                vim.schedule(function()
                  vim.notify("AI response missing required fields", vim.log.levels.ERROR)
                end)
                return
              end

              Cache.set(symbol, context_text, json_data)

              -- Final stale check before UI update
              if current_request_id ~= state.request_id then
                return
              end

              vim.schedule(function()
                if current_request_id ~= state.request_id then
                  return
                end

                if usage and usage.cost then
                  vim.notify(string.format("📚 C# Docs: %s | Cost: $%.6f", symbol, usage.cost), vim.log.levels.INFO)
                end

                state.last_result = { data = json_data, source = "AI" }
                local lines = format_result(json_data, "AI")
                create_window(lines)
              end)
            end,
          })
        end)
      end -- Properly closed fetch_ai_fallback

      -- ============================================================
      -- 4. MAIN ORCHESTRATOR
      -- ============================================================
      local function fetch_docs()
        local symbol = vim.fn.expand("<cword>")
        if not symbol or symbol == "" then
          vim.notify("No symbol selected", vim.log.levels.WARN)
          return
        end

        -- Increment request ID to invalidate any in-flight requests
        state.request_id = state.request_id + 1
        local current_request_id = state.request_id

        local bufnr = vim.api.nvim_get_current_buf()

        TypeResolver.resolve(bufnr, symbol, function(type_name)
          -- Check for stale request
          if current_request_id ~= state.request_id then
            return
          end

          if not type_name then
            TypeResolver.get_hover_text(bufnr, function(hover_text)
              if current_request_id ~= state.request_id then
                return
              end
              fetch_ai_fallback(symbol, hover_text, current_request_id)
            end)
            return
          end

          local proj_file = config.extractor_path .. "/EnhancedExtractor.csproj"
          if vim.fn.filereadable(proj_file) == 0 then
            fetch_ai_fallback(symbol, "Type: " .. type_name, current_request_id)
            return
          end

          vim.notify("Attempting local extraction...", vim.log.levels.INFO)

          local cmd = string.format(
            "cd %s && dotnet run -c Release --no-build -- %s %s 2>&1",
            vim.fn.shellescape(config.extractor_path),
            vim.fn.shellescape(type_name),
            vim.fn.shellescape(symbol)
          )

          local stdout_chunks = {}
          local stderr_chunks = {}
          local job_completed = false

          vim.fn.jobstart(cmd, {
            stdout_buffered = true,
            stderr_buffered = true,
            on_stdout = function(_, data)
              if data then
                for _, line in ipairs(data) do
                  if line ~= "" then
                    table.insert(stdout_chunks, line)
                  end
                end
              end
            end,
            on_stderr = function(_, data)
              if data then
                for _, line in ipairs(data) do
                  if line ~= "" then
                    table.insert(stderr_chunks, line)
                  end
                end
              end
            end,
            on_exit = function(_, exit_code)
              -- Prevent double-processing
              if job_completed then
                return
              end
              job_completed = true

              -- Check for stale request
              if current_request_id ~= state.request_id then
                return
              end

              vim.schedule(function()
                -- Final stale check in scheduled context
                if current_request_id ~= state.request_id then
                  return
                end

                local json_str = table.concat(stdout_chunks, "\n")

                -- Check exit code first
                if exit_code ~= 0 then
                  local err_msg = table.concat(stderr_chunks, "\n")
                  -- Only log actual errors, not warnings
                  if err_msg:match("error") or err_msg:match("Error") or err_msg:match("Exception") then
                    vim.notify(
                      string.format("Local extractor failed (exit %d), falling back to AI", exit_code),
                      vim.log.levels.DEBUG
                    )
                  end
                  fetch_ai_fallback(symbol, "Type: " .. type_name, current_request_id)
                  return
                end

                -- Validate we have actual JSON output
                if json_str:match("^%s*$") or json_str == "" then
                  fetch_ai_fallback(symbol, "Type: " .. type_name, current_request_id)
                  return
                end

                local ok, result = pcall(vim.fn.json_decode, json_str)
                if ok and result and result.symbol then
                  state.last_result = { data = result, source = "Local" }
                  local lines = format_result(result, "Local")
                  create_window(lines)
                else
                  -- JSON parse failed or missing required fields
                  fetch_ai_fallback(symbol, "Type: " .. type_name, current_request_id)
                end
              end)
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
