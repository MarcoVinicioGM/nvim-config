-- csharp-docs.lua (v3)
-- Docs-first architecture (Decision 8):
--   1. Roslyn LSP hover XML summary (vim.lsp.buf_request_all, $0, <10ms)
--      + deterministic official Microsoft Learn API URL.
--   2. 90-day local cache for any previously expanded AI cards.
--   3. Paid OpenRouter model ("flash") ONLY on explicit opt-in press (`e`).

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
        cache_dir = vim.fs.joinpath(vim.fn.stdpath("cache"), "csharp-docs-cache"),
        ai_model = "flash", -- explicit opt-in expansion only
        cache_ttl = 60 * 60 * 24 * 90, -- 90 days
      }

      local state = {
        last_result = nil,
        request_id = 0,
        show_table = true,
      }

      local buf_mgr = ui.create_buffer_manager("CSharpDocs")
      local win_mgr = ui.create_window_manager(buf_mgr)

      -- ==================== CACHE ====================
      local Cache = {}
      function Cache.get_path(key)
        return vim.fs.joinpath(config.cache_dir, vim.fn.sha256(key):sub(1, 16) .. ".json")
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

      -- ==================== DETERMINISTIC DOC URL ====================
      local function sanitize_api_segment(name)
        if not name or name == "" then
          return nil
        end
        -- Convert generic type syntax like List<T> or Dictionary<TKey, TValue> -> list-1 / dictionary-2
        local s = name:gsub("<([^>]+)>", function(inner)
          local _, commas = inner:gsub(",", "")
          return "-" .. tostring(commas + 1)
        end)
        s = s:gsub("[^%w%.%-]", ""):lower()
        s = s:gsub("^%.+", ""):gsub("%.+$", "")
        return s ~= "" and s or nil
      end

      local function build_learn_url(type_name, symbol)
        local full = nil
        if type_name and type_name ~= "" then
          if type_name:sub(-#symbol) == symbol then
            full = type_name
          else
            full = type_name .. "." .. symbol
          end
        elseif symbol and symbol:find("%.") then
          full = symbol
        end
        local slug = sanitize_api_segment(full)
        if slug and (slug:match("^system%.") or slug:match("^microsoft%.")) then
          return "https://learn.microsoft.com/en-us/dotnet/api/" .. slug
        end
        local query = vim.uri_encode(full or symbol or "")
        return "https://learn.microsoft.com/en-us/search/?terms=" .. query .. "&scope=.NET"
      end

      -- ==================== TYPE RESOLVER (single buf_request_all) ====================
      local TypeResolver = {}

      local function extract_hover_contents(contents)
        local text = ""
        if type(contents) == "string" then
          text = contents
        elseif type(contents) == "table" and contents.value then
          text = contents.value
        elseif type(contents) == "table" then
          for _, item in ipairs(contents) do
            if type(item) == "string" then
              text = text .. "\n" .. item
            elseif type(item) == "table" and item.value then
              text = text .. "\n" .. item.value
            end
          end
        end
        return text:gsub("^%s+", ""):gsub("%s+$", "")
      end

      function TypeResolver.get_hover_text(bufnr, callback)
        local clients = vim.lsp.get_clients({ bufnr = bufnr, method = "textDocument/hover" })
        if not clients or #clients == 0 then
          callback(nil)
          return
        end
        local params = vim.lsp.util.make_position_params(0, clients[1].offset_encoding or "utf-16")
        vim.lsp.buf_request_all(bufnr, "textDocument/hover", params, function(results)
          for _, res in pairs(results or {}) do
            if res and not res.err and res.result and res.result.contents then
              local text = extract_hover_contents(res.result.contents)
              if text ~= "" then
                callback(text)
                return
              end
            end
          end
          callback(nil)
        end)
      end

      -- Single hover fetch: returns (type_name, hover_text) via callback.
      function TypeResolver.resolve(bufnr, symbol, callback)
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
        TypeResolver.get_hover_text(bufnr, function(hover_text)
          if ext_map[symbol] then
            callback(ext_map[symbol], hover_text)
            return
          end
          if not hover_text then
            callback(nil, nil)
            return
          end
          local stripped = hover_text:gsub("```csharp", ""):gsub("```", "")
          local fqn = stripped:match("([%w%.]+)%." .. vim.pesc(symbol))
            or stripped:match("([%w%.]+%." .. vim.pesc(symbol) .. ")")
          callback(fqn, hover_text)
        end)
      end

      -- ==================== WINDOW RENDERER (single non-stacking float) ====================
      local function render_window(lines, title, footer, extra_keymaps)
        local buf = buf_mgr.get()
        vim.bo[buf].modifiable = true
        buf_mgr.set_lines(lines)
        buf_mgr.set_filetype("markdown")
        vim.bo[buf].modifiable = false
        win_mgr.show({
          title = title or " C# Docs ",
          footer = footer or " q close ",
          extra_keymaps = extra_keymaps,
        })
      end

      -- ==================== AI RESULT FORMATTER ====================
      local function format_result(data)
        local lines = {}
        local add = function(l)
          table.insert(lines, l)
        end

        add("# " .. (data.symbol or "Docs") .. " — Expanded Reference")
        add("")
        add("**Type:** `" .. (data.type or "Unknown") .. "`")
        if data.typeDescription then
          add("*" .. data.typeDescription .. "*")
        end
        if data.overloadCount then
          add("**Overloads:** " .. data.overloadCount)
        end
        if data.sourceUrl then
          add("**Official Doc:** [" .. data.sourceUrl .. "](" .. data.sourceUrl .. ")")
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
        add("**Keys:** `d` Open official doc | `t` Toggle Table | `q` Close")
        return lines
      end

      local function show_ai_docs(data)
        local lines = format_result(data)
        render_window(lines, " C# Smart Docs (Expanded) ", " d open doc | t toggle table | q close ", {
          {
            key = "t",
            action = function()
              state.show_table = not state.show_table
              show_ai_docs(data)
            end,
            desc = "Toggle Comparison Table",
          },
          {
            key = "d",
            action = function()
              if data.sourceUrl and data.sourceUrl ~= "" then
                vim.ui.open(data.sourceUrl)
              end
            end,
            desc = "Open Official Doc",
          },
        })
      end

      -- ==================== OPT-IN PAID AI EXPANSION ====================
      local function fetch_ai_docs(symbol, context_text, learn_url, rid)
        if rid ~= state.request_id then
          return
        end

        local cached = Cache.get(symbol, context_text)
        if cached then
          state.last_result = cached
          show_ai_docs(cached)
          return
        end

        vim.notify("Expanding C# docs for " .. symbol .. " via OpenRouter…", vim.log.levels.INFO)

        local prompt = string.format(
          [[
TASK: Generate concise reference documentation for the C# symbol: %s
TYPE/CONTEXT: %s
OFFICIAL URL: %s

Return ONLY valid JSON (no markdown fences) with this structure:
{
  "symbol": "Name",
  "type": "ContainingType",
  "typeDescription": "Summary",
  "overloadCount": 1,
  "sourceUrl": "%s",
  "quickStart": "One sentence summary",
  "mostCommon": "Signature of most common overload",
  "commonPatterns": [ { "title": "Name", "description": "Desc", "example": "code" } ],
  "comparisonTable": [ { "signature": "Sig", "useCase": "When", "performance": "High" } ],
  "groups": [ { "category": "General", "description": "", "overloads": [ { "shortSignature": "Method(int)", "signature": "full sig", "summary": "desc", "parameters": [ { "name": "i", "type": "int", "description": "desc" } ], "returns": "void" } ] } ]
}
]],
          symbol,
          context_text or "unknown",
          learn_url or "",
          learn_url or ""
        )

        ai.call_ai({
          model = config.ai_model,
          prompt = prompt,
          system = "You are a concise .NET reference generator. Output only raw JSON.",
          temperature = 0,
          stream = false,
          operation = "C# Docs Expand: " .. symbol,
          show_notification = false,
          callback = function(data, err)
            if rid ~= state.request_id then
              return
            end
            if err then
              vim.notify("AI docs expansion failed: " .. err, vim.log.levels.ERROR)
              return
            end
            local text = data.text:gsub("```json", ""):gsub("```", ""):gsub("^%s+", ""):gsub("%s+$", "")
            local ok, json = pcall(vim.fn.json_decode, text)
            if not ok or not json or not json.symbol then
              vim.notify("Failed to parse AI docs (first 200 chars): " .. text:sub(1, 200), vim.log.levels.ERROR)
              return
            end
            if not json.sourceUrl or json.sourceUrl == "" then
              json.sourceUrl = learn_url
            end
            Cache.set(symbol, context_text, json)
            state.last_result = json
            show_ai_docs(json)
          end,
        })
      end

      -- ==================== LSP-FIRST CARD ($0, <10ms) ====================
      local function show_lsp_first_docs(symbol, type_name, hover_text, rid)
        local learn_url = build_learn_url(type_name, symbol)
        local context_text = type_name and ("Containing type: " .. type_name)
          or (hover_text and ("Hover: " .. hover_text) or nil)

        -- If user already paid to expand this symbol before, serve cached expansion immediately.
        local cached = Cache.get(symbol, context_text)
        if cached then
          state.last_result = cached
          show_ai_docs(cached)
          return
        end

        local lines = {
          "# " .. symbol .. " — Official Docs (LSP + Microsoft Learn)",
          "",
          "**Type:** `" .. (type_name or "Unresolved (no Roslyn hover)") .. "`",
          "**Official Doc:** [" .. learn_url .. "](" .. learn_url .. ")",
          "",
          "---",
          "",
          "## Roslyn LSP Hover / XML Summary",
          "",
        }
        if hover_text and hover_text ~= "" then
          for _, l in ipairs(vim.split(hover_text, "\n")) do
            table.insert(lines, l)
          end
        else
          table.insert(lines, "_No LSP hover available (attach Roslyn LSP or press `d` to open Microsoft Learn)._")
        end
        vim.list_extend(lines, {
          "",
          "---",
          "**Keys:** `d` Open Microsoft Learn | `e` Expand with AI (paid opt-in) | `q` Close",
        })

        render_window(lines, " C# Docs (LSP-first, $0) ", " d open doc | e AI expand | q close ", {
          {
            key = "d",
            action = function()
              vim.ui.open(learn_url)
            end,
            desc = "Open Microsoft Learn",
          },
          {
            key = "e",
            action = function()
              fetch_ai_docs(symbol, context_text, learn_url, rid)
            end,
            desc = "Expand with AI (opt-in)",
          },
        })
      end

      local function fetch_docs()
        local symbol = vim.fn.expand("<cword>")
        if not symbol or symbol == "" then
          return
        end

        state.request_id = state.request_id + 1
        local rid = state.request_id

        TypeResolver.resolve(vim.api.nvim_get_current_buf(), symbol, function(type_name, hover_text)
          if rid ~= state.request_id then
            return
          end
          show_lsp_first_docs(symbol, type_name, hover_text, rid)
        end)
      end

      vim.keymap.set("n", "<leader>ch", fetch_docs, { desc = "C# Docs (LSP + Microsoft Learn)" })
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
