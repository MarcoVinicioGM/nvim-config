-- csharp-docs.lua (Refactored)
-- Logic: Cache -> AI (Official Docs + LSP Context)
-- Replaces old heavy extractor with pure Lua + AI

return {
  {
    name = "csharp-smart-docs",
    dir = vim.fn.stdpath("config") .. "/lua/plugins",
    ft = { "cs" },
    dependencies = { "nvim-lua/plenary.nvim" },
    config = function()
      local ai = require("config.ai")
      local ui = require("utils.ui-helpers")
      local lsp_ctx = require("utils.lsp-context")

      local config = {
        cache_dir = vim.fn.stdpath("cache") .. "/csharp-docs-cache",
        ai_model = "openai/gpt-oss-120b",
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
        if vim.fn.filereadable(path) == 0 then return nil end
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
        if ok then vim.fn.writefile({ json }, Cache.get_path(symbol .. ":" .. (context or ""))) end
      end

      -- ==================== FORMATTER ====================
      local function format_result(data)
        local lines = {}
        local add = function(l) table.insert(lines, l) end
        
        add("# 🤖 " .. (data.symbol or "Docs") .. " - AI Enhanced")
        add("")
        add("**Type:** `" .. (data.type or "Unknown") .. "`")
        if data.sourceUrl then add("✅ **Source:** [" .. data.sourceUrl .. "](" .. data.sourceUrl .. ")") end
        add("")
        add("---")
        add("")
        add("## 🎯 Quick Start")
        add(data.quickStart or "No summary available.")
        add("")

        if state.show_table and data.comparisonTable and #data.comparisonTable > 0 then
          add("## 🔍 Overload Comparison")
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
            add("")
            for _, ov in ipairs(group.overloads) do
              add("#### `" .. (ov.shortSignature or ov.signature) .. "`")
              add("```csharp\n" .. (ov.signature or "") .. "\n```")
              if ov.summary then add(ov.summary) end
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
      local function fetch_docs()
        local symbol = vim.fn.expand("<cword>")
        if not symbol or symbol == "" then return end

        state.request_id = state.request_id + 1
        local rid = state.request_id

        -- 1. Try Cache
        local cached = Cache.get(symbol)
        if cached then
          show_docs(cached)
          return
        end

        vim.notify("⚡ Generating Smart Docs for " .. symbol .. "...", vim.log.levels.INFO)

        -- 2. Get Context and Call AI
        lsp_ctx.get_implementation_context(function(impl_code, _)
          if rid ~= state.request_id then return end

          local prompt = string.format([[
TASK: Generate documentation for C# symbol: %s
CONTEXT: %s

Return ONLY valid JSON with this structure:
{
  "symbol": "Name",
  "type": "ContainingType",
  "sourceUrl": "URL",
  "quickStart": "Summary",
  "comparisonTable": [ { "signature": "Sig", "useCase": "When", "performance": "Rating" } ],
  "groups": [ { "category": "General", "overloads": [ { "signature": "full", "summary": "desc" } ] } ]
}
]], symbol, impl_code or "No additional context")

          ai.call_ai({
            model = config.ai_model,
            prompt = prompt,
            temperature = 0,
            operation = "C# Docs: " .. symbol,
            show_notification = false,
            callback = function(data, err, usage)
              if rid ~= state.request_id or err then return end
              local text = data.text:gsub("```json", ""):gsub("```", ""):gsub("^%s+", ""):gsub("%s+$", "")
              local ok, json = pcall(vim.fn.json_decode, text)
              if ok then
                Cache.set(symbol, nil, json)
                vim.schedule(function() show_docs(json) end)
              end
            end,
          })
        end)
      end

      vim.keymap.set("n", "<leader>ch", fetch_docs, { desc = "C# Smart Docs (AI)" })
    end,
  },
}
