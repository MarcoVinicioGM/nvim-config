-- csharp-docs.lua (v4 P02 policy-gated)
-- Docs-first architecture with strict privacy gating:
--   1. Roslyn LSP hover XML summary (local project info only, $0, <10ms)
--      + verified static catalog official Microsoft Learn URL ONLY.
--   2. NEVER constructs symbol-bearing search URLs, guessed API slugs, or opens model sourceUrl.
--   3. Bounded in-memory session cache keyed by (canonical_root, policy_version, symbol) — zero
--      raw hover/symbol canaries written to disk.
--   4. Optional AI expansion gated by coach/policy.lua BEFORE any request (origin captured before
--      async LSP hover and re-verified before dispatch and display).

return {
  {
    name = "csharp-smart-docs",
    dir = vim.fn.stdpath("config") .. "/lua/plugins",
    ft = { "cs" },
    dependencies = { "nvim-lua/plenary.nvim" },
    config = function()
      local ai = require("config.ai")
      local ui = require("utils.ui-helpers")
      local policy = require("coach.policy")

      local config = {
        legacy_cache_dir = vim.fs.joinpath(vim.fn.stdpath("cache"), "csharp-docs-cache"),
        ai_model = "flash", -- explicit opt-in expansion only (personal work root only)
        max_session_cache = 32,
      }

      local state = {
        last_result = nil,
        request_id = 0,
        show_table = true,
        session_cache = {},
        session_cache_order = {},
      }

      local buf_mgr = ui.create_buffer_manager("CSharpDocs")
      local win_mgr = ui.create_window_manager(buf_mgr)

      -- ==================== BOUNDED SESSION CACHE (IN-MEMORY ONLY, ZERO DISK CANARIES) ====================
      local SessionCache = {}

      local function cache_key(origin, symbol)
        if type(origin) ~= "table" or not origin.canonical_root then
          return nil
        end
        return table.concat({
          tostring(origin.canonical_root),
          tostring(origin.policy_version),
          tostring(symbol or ""),
        }, "|")
      end

      function SessionCache.get(origin, symbol)
        local key = cache_key(origin, symbol)
        if not key then
          return nil
        end
        return state.session_cache[key]
      end

      function SessionCache.set(origin, symbol, data)
        local key = cache_key(origin, symbol)
        if not key then
          return
        end
        if state.session_cache[key] == nil then
          table.insert(state.session_cache_order, key)
          while #state.session_cache_order > config.max_session_cache do
            local oldest = table.remove(state.session_cache_order, 1)
            state.session_cache[oldest] = nil
          end
        end
        state.session_cache[key] = data
      end

      function SessionCache.clear()
        state.session_cache = {}
        state.session_cache_order = {}
      end

      -- ==================== VERIFIED STATIC CATALOG DOC URL ONLY ====================
      local function resolve_learn_url(type_name, symbol)
        return policy.resolve_doc_url(type_name, symbol)
      end

      local function open_verified_url(url, origin)
        local auth = policy.authorize_open_url(url, { origin = origin })
        if not auth.allowed then
          vim.notify(
            "C# Docs: cannot open URL (" .. tostring(auth.reason) .. ")",
            vim.log.levels.INFO,
            { title = "C# Docs" }
          )
          return false, auth.reason
        end
        vim.ui.open(auth.url)
        return true, nil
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
      local function format_result(data, verified_url)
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
        if verified_url then
          add("**Official Doc:** [" .. verified_url .. "](" .. verified_url .. ")")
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

      local function show_ai_docs(data, verified_url, origin)
        -- Suppress model-provided sourceUrl completely; only verified static catalog URL is permitted.
        local safe_url = (verified_url and policy.authorize_open_url(verified_url, { origin = origin }).allowed)
            and verified_url
          or nil
        local lines = format_result(data, safe_url)
        render_window(lines, " C# Smart Docs (Expanded) ", " d open doc | t toggle table | q close ", {
          {
            key = "t",
            action = function()
              state.show_table = not state.show_table
              show_ai_docs(data, safe_url, origin)
            end,
            desc = "Toggle Comparison Table",
          },
          {
            key = "d",
            action = function()
              open_verified_url(safe_url, origin)
            end,
            desc = "Open Official Doc",
          },
        })
      end

      -- ==================== POLICY-GATED OPT-IN AI EXPANSION ====================
      local function fetch_ai_docs(symbol, context_text, learn_url, rid, origin, on_done)
        if rid ~= nil and rid ~= state.request_id then
          if on_done then
            on_done(nil, "stale_request")
          end
          return false, "stale_request"
        end

        local auth = policy.authorize_ai_request({
          origin = origin,
          endpoint_path = "/chat/completions",
        })
        if not auth.allowed then
          vim.notify(
            "C# Docs AI expansion blocked by policy (" .. tostring(auth.reason) .. ")",
            vim.log.levels.WARN,
            { title = "C# Docs" }
          )
          if on_done then
            on_done(nil, auth.reason)
          end
          return false, auth.reason
        end

        local cached = SessionCache.get(auth.origin, symbol)
        if cached then
          state.last_result = cached
          show_ai_docs(cached, learn_url, auth.origin)
          if on_done then
            on_done(cached, nil)
          end
          return true, nil
        end

        vim.notify("Expanding C# docs for " .. symbol .. "…", vim.log.levels.INFO)

        local prompt = string.format(
          [[
TASK: Generate concise reference documentation for the C# symbol: %s
TYPE/CONTEXT: %s

Return ONLY valid JSON (no markdown fences) with this structure:
{
  "symbol": "Name",
  "type": "ContainingType",
  "typeDescription": "Summary",
  "overloadCount": 1,
  "quickStart": "One sentence summary",
  "mostCommon": "Signature of most common overload",
  "commonPatterns": [ { "title": "Name", "description": "Desc", "example": "code" } ],
  "comparisonTable": [ { "signature": "Sig", "useCase": "When", "performance": "High" } ],
  "groups": [ { "category": "General", "description": "", "overloads": [ { "shortSignature": "Method(int)", "signature": "full sig", "summary": "desc", "parameters": [ { "name": "i", "type": "int", "description": "desc" } ], "returns": "void" } ] } ]
}
]],
          symbol,
          context_text or "unknown"
        )

        ai.call_ai({
          origin = auth.origin,
          model = config.ai_model,
          prompt = prompt,
          system = "You are a concise .NET reference generator. Output only raw JSON.",
          temperature = 0,
          stream = false,
          operation = "C# Docs Expand: " .. symbol,
          show_notification = false,
          callback = function(data, err)
            if rid ~= nil and rid ~= state.request_id then
              if on_done then
                on_done(nil, "stale_request")
              end
              return
            end
            local ok_orig, drift_err = policy.verify_origin(auth.origin)
            if not ok_orig then
              if on_done then
                on_done(nil, drift_err or "origin_drift")
              end
              return
            end
            if err then
              vim.notify("AI docs expansion failed: " .. err, vim.log.levels.ERROR)
              if on_done then
                on_done(nil, err)
              end
              return
            end
            local text = data.text:gsub("```json", ""):gsub("```", ""):gsub("^%s+", ""):gsub("%s+$", "")
            local ok, json = pcall(vim.fn.json_decode, text)
            if not ok or not json or not json.symbol then
              vim.notify("Failed to parse AI docs response.", vim.log.levels.ERROR)
              if on_done then
                on_done(nil, "parse_error")
              end
              return
            end
            -- Suppress any model-provided sourceUrl completely.
            json.sourceUrl = learn_url
            SessionCache.set(auth.origin, symbol, json)
            state.last_result = json
            show_ai_docs(json, learn_url, auth.origin)
            if on_done then
              on_done(json, nil)
            end
          end,
        })
        return true, nil
      end

      -- ==================== LSP-FIRST CARD ($0, <10ms) ====================
      local function show_lsp_first_docs(symbol, type_name, hover_text, rid, origin)
        local learn_url = resolve_learn_url(type_name, symbol)
        local context_text = type_name and ("Containing type: " .. type_name)
          or (hover_text and ("Hover: " .. hover_text) or nil)

        local cached = SessionCache.get(origin, symbol)
        if cached and policy.authorize_ai_request({ origin = origin }).allowed then
          state.last_result = cached
          show_ai_docs(cached, learn_url, origin)
          return
        end

        local lines = {
          "# " .. symbol .. " — Official Docs (Local Hover + Verified Catalog)",
          "",
          "**Type:** `" .. (type_name or "Unresolved (no Roslyn hover)") .. "`",
        }
        if learn_url then
          table.insert(lines, "**Official Doc:** [" .. learn_url .. "](" .. learn_url .. ")")
        else
          table.insert(lines, "**Official Doc:** _No verified catalog URL for this symbol (remote search disabled)._")
        end
        vim.list_extend(lines, {
          "",
          "---",
          "",
          "## Roslyn LSP Hover / XML Summary",
          "",
        })
        if hover_text and hover_text ~= "" then
          for _, l in ipairs(vim.split(hover_text, "\n")) do
            table.insert(lines, l)
          end
        else
          table.insert(lines, "_No LSP hover available (attach Roslyn LSP for local hover info)._")
        end
        vim.list_extend(lines, {
          "",
          "---",
          "**Keys:** `d` Open verified catalog doc | `e` Expand with AI (personal work only) | `q` Close",
        })

        render_window(lines, " C# Docs (LSP-first, $0) ", " d open doc | e AI expand | q close ", {
          {
            key = "d",
            action = function()
              open_verified_url(learn_url, origin)
            end,
            desc = "Open Official Catalog Doc",
          },
          {
            key = "e",
            action = function()
              fetch_ai_docs(symbol, context_text, learn_url, rid, origin)
            end,
            desc = "Expand with AI (opt-in)",
          },
        })
      end

      local function fetch_docs()
        local bufnr = vim.api.nvim_get_current_buf()
        local symbol = vim.fn.expand("<cword>")
        if not symbol or symbol == "" then
          return
        end

        -- Capture origin BEFORE async LSP lookup.
        local origin = policy.capture_origin({ bufnr = bufnr })

        state.request_id = state.request_id + 1
        local rid = state.request_id

        TypeResolver.resolve(bufnr, symbol, function(type_name, hover_text)
          if rid ~= state.request_id then
            return
          end
          local ok_orig = policy.verify_origin(origin)
          if not ok_orig then
            return
          end
          show_lsp_first_docs(symbol, type_name, hover_text, rid, origin)
        end)
      end

      vim.keymap.set("n", "<leader>ch", fetch_docs, { desc = "C# Docs (LSP + Verified Catalog)" })
      vim.api.nvim_create_user_command("CSharpDocsClearCache", function()
        SessionCache.clear()
        if vim.fn.isdirectory(config.legacy_cache_dir) == 1 then
          vim.fn.delete(config.legacy_cache_dir, "rf")
        end
        vim.notify("C# docs cache cleared", vim.log.levels.INFO)
      end, { desc = "Clear C# docs cache" })

      -- Expose pure testable controller helpers without adding unknown keys to the lazy spec.
      package.loaded["coach.csharp_docs_internal"] = {
        resolve_learn_url = resolve_learn_url,
        open_verified_url = open_verified_url,
        fetch_ai_docs = fetch_ai_docs,
        fetch_docs = fetch_docs,
        clear_cache = SessionCache.clear,
        get_legacy_cache_dir = function()
          return config.legacy_cache_dir
        end,
      }
    end,
  },
}
