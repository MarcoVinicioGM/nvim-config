-- csharp-docs.lua (v2)
-- Cache -> LSP TypeResolver -> AI grounded via OpenRouter :online (real docs).
-- Ported from enhanced-csharp-docs-v2 (TypeResolver + rich formatter),
-- modernized: no local dotnet extractor, real sourceUrl via web search.

return {
  {
    name = "csharp-smart-docs",
    dir = vim.fn.stdpath("config") .. "/lua/plugins",
    ft = { "cs" },
    dependencies = { "nvim-lua/plenary.nvim" },
    config = function()
      local ai = require("config.ai")
      local ui = require("utils.ui-helpers")

      local config = {
        cache_dir = vim.fn.stdpath("cache") .. "/csharp-docs-cache",
        ai_model = "z-ai/glm-5.3-flash:online", -- web-grounded: real sourceUrl
        cache_ttl = 60 * 60 * 24 * 90, -- 90 days
      }

      local state = {
        last_result = nil,
        request_id = 0,
        show_table = true,
      }

      -- ==================== CACHE ====================
      local Cache = {}
      function Cache.get_path(key)
        return config.cache_dir .. "/" .. vim.fn.sha256(key):sub(1, 16) .. ".json"
      end

      function Cache.get(symbol, context)
        local path = Cache.get_path(symbol .. ":" .. (context or ""))
        if vim.fn.filereadable(path) == 0 then
          return nil
        end
        if os.time() - vim.fn.getftime(path) > config.cache_ttl then
          vim.fn.delete(path)
          return nil
        end
        local ok, data = pcall(vim.fn.json_decode, table.concat(vim.fn.readfile(path), "\n"))
        return ok and data or nil
      end

      function Cache.set(symbol, context, data)
        vim.fn.mkdir(config.cache_dir, "p")
        local ok, json = pcall(vim.fn.json_encode, data)
        if ok then
          vim.fn.writefile({ json }, Cache.get_path(symbol .. ":" .. (context or "")))
        end
      end

      -- ==================== TYPE RESOLVER (LSP hover based) ====================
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
        -- Common extension methods live on System.Linq.Enumerable
        local ext_map = {
          Where = "System.Linq.Enumerable",
          Select = "System.Linq.Enumerable",
          ToList = "System.Linq.Enumerable",
          Any = "System.Linq.Enumerable",
          FirstOrDefault = "System.Linq.Enumerable",
          SelectMany = "System.Linq.Enumerable",
          OrderBy = "System.Linq.Enumerable",
          GroupBy = "System.Linq.Enumerable",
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
          callback(text:match("([%w%.]+)%." .. symbol))
        end)
      end

      -- ==================== FORMATTER (rich, ported) ====================
      local function format_result(data)
        local lines = {}
        local add = function(l)
          table.insert(lines, l)
        end

        add("# " .. (data.symbol or "Docs") .. " — AI Enhanced (web-grounded)")
        add("")
        add("**Type:** `" .. (data.type or "Unknown") .. "`")
        if data.typeDescription then
          add("*" .. data.typeDescription .. "*")
        end
        if data.overloadCount then
          add("**Overloads:** " .. data.overloadCount)
        end
        if data.sourceUrl then
          add("Source: [" .. data.sourceUrl .. "](" .. data.sourceUrl .. ")")
        end
        add("")
        add("---")
        add("")
        add("## Quick Start")
        add(data.quickStart or "No summary available.")
        add("")
        if data.mostCommon then
          add("**Most Common:** `" .. data.mostCommon .. "`")
          add("")
        end

        if data.commonPatterns and #data.commonPatterns > 0 then
          add("## Common Patterns")
          add("")
          for _, p in ipairs(data.commonPatterns) do
            add("### " .. (p.title or "Pattern"))
            add(p.description or "")
            add("```csharp")
            add(p.example or "")
            add("```")
            add("")
          end
        end

        if state.show_table and data.comparisonTable and #data.comparisonTable > 0 then
          add("## Which Overload Should I Use?")
          add("")
          add("| Signature | Use Case | Perf |")
          add("|-----------|----------|------|")
          for _, row in ipairs(data.comparisonTable) do
            add(string.format("| `%s` | %s | %s |", row.signature or "", row.useCase or "", row.performance or ""))
          end
          add("")
        end

        if data.groups then
          for _, group in ipairs(data.groups) do
            add("### " .. group.category)
            if group.description and group.description ~= "" then
              add("*" .. group.description .. "*")
            end
            add("")
            for _, ov in ipairs(group.overloads) do
              add("#### `" .. (ov.shortSignature or ov.signature) .. "`")
              add("```csharp")
              add(ov.signature or "")
              add("```")
              if ov.summary then
                add(ov.summary)
              end
              if ov.parameters and #ov.parameters > 0 then
                add("")
                add("**Parameters:**")
                for _, param in ipairs(ov.parameters) do
                  local pl = string.format("- `%s` (%s)", param.name, param.type)
                  if param.description and param.description ~= "" then
                    pl = pl .. ": " .. param.description
                  end
                  add(pl)
                end
              end
              if ov.returns and ov.returns ~= "" then
                add("")
                add("**Returns:** " .. ov.returns)
              end
              add("")
            end
          end
        end

        add("---")
        add("**Keys:** `q` Close | `t` Toggle Table")
        return lines
      end

      local function show_docs(data)
        local lines = format_result(data)
        ui.create_floating_window(lines, {
          title = " C# Smart Docs ",
          footer = " q close | t toggle table ",
          filetype = "markdown",
          extra_keymaps = {
            {
              key = "t",
              action = function()
                state.show_table = not state.show_table
                show_docs(data)
              end,
              desc = "Toggle Comparison Table",
            },
          },
        })
      end

      -- ==================== FETCH ====================
      local function fetch_ai_docs(symbol, context_text, rid)
        if rid ~= state.request_id then
          return
        end

        local cached = Cache.get(symbol, context_text)
        if cached then
          vim.notify("Loaded from cache", vim.log.levels.INFO)
          state.last_result = cached
          show_docs(cached)
          return
        end

        vim.notify("Searching official docs for " .. symbol .. "…", vim.log.levels.INFO)

        local prompt = string.format(
          [[
TASK: Generate documentation for the C# symbol: %s
TYPE: %s
CONTEXT: %s

Use your knowledge of official Microsoft Learn documentation.
Return ONLY valid JSON (no markdown) with this structure:
{
  "symbol": "Name",
  "type": "ContainingType",
  "typeDescription": "Summary",
  "overloadCount": 3,
  "sourceUrl": "https://learn.microsoft.com/...",
  "quickStart": "One sentence summary",
  "mostCommon": "Signature of most common overload",
  "commonPatterns": [ { "title": "Name", "description": "Desc", "example": "code" } ],
  "comparisonTable": [ { "signature": "Sig", "useCase": "When", "performance": "High" } ],
  "groups": [ { "category": "General", "description": "", "overloads": [ { "shortSignature": "Method(int)", "signature": "full sig", "summary": "desc", "parameters": [ { "name": "i", "type": "int", "description": "desc" } ], "returns": "void" } ] } ]
}
]],
          symbol,
          context_text or "unknown",
          context_text or "No additional context"
        )

        ai.call_ai({
          model = config.ai_model,
          prompt = prompt,
          system = "You are a documentation generator. Output only raw JSON.",
          temperature = 0,
          stream = false,
          operation = "C# Docs: " .. symbol,
          show_notification = false,
          callback = function(data, err)
            if rid ~= state.request_id then
              return
            end
            if err then
              vim.schedule(function()
                vim.notify("AI docs failed: " .. err, vim.log.levels.ERROR)
              end)
              return
            end
            local text = data.text:gsub("```json", ""):gsub("```", ""):gsub("^%s+", ""):gsub("%s+$", "")
            local ok, json = pcall(vim.fn.json_decode, text)
            if not ok or not json or not json.symbol then
              vim.schedule(function()
                vim.notify("Failed to parse AI docs (first 200 chars): " .. text:sub(1, 200), vim.log.levels.ERROR)
              end)
              return
            end
            Cache.set(symbol, context_text, json)
            vim.schedule(function()
              show_docs(json)
            end)
          end,
        })
      end

      local function fetch_docs()
        local symbol = vim.fn.expand("<cword>")
        if not symbol or symbol == "" then
          return
        end

        state.request_id = state.request_id + 1
        local rid = state.request_id

        TypeResolver.resolve(vim.api.nvim_get_current_buf(), symbol, function(type_name)
          if rid ~= state.request_id then
            return
          end
          local context = type_name and ("Containing type: " .. type_name) or nil
          if not type_name then
            TypeResolver.get_hover_text(vim.api.nvim_get_current_buf(), function(hover)
              if rid ~= state.request_id then
                return
              end
              fetch_ai_docs(symbol, hover and ("Hover: " .. hover) or context, rid)
            end)
            return
          end
          fetch_ai_docs(symbol, context, rid)
        end)
      end

      vim.keymap.set("n", "<leader>ch", fetch_docs, { desc = "C# Smart Docs (AI, web-grounded)" })
      vim.api.nvim_create_user_command("CSharpDocsClearCache", function()
        if vim.fn.isdirectory(config.cache_dir) == 1 then
          vim.fn.delete(config.cache_dir, "rf")
          vim.notify("C# docs cache cleared", vim.log.levels.INFO)
        else
          vim.notify("Cache directory does not exist", vim.log.levels.INFO)
        end
      end, { desc = "Clear C# docs cache" })
    end,
  },
}
