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
        ai_model = nil, -- auto tier via config.ai.pick_tier (personal work root only)
        max_session_cache = 32,
      }

      local state = {
        last_result = nil,
        last_origin = nil,
        request_id = 0,
        show_table = true,
        session_cache = {},
        session_cache_order = {},
        active_handle = nil,
      }

      local buf_mgr = ui.create_buffer_manager("CSharpDocs")
      local win_mgr = ui.create_window_manager(buf_mgr)
      local using_coach_window = false

      local function clear_local_buf()
        if buf_mgr.buf_id and vim.api.nvim_buf_is_valid(buf_mgr.buf_id) then
          vim.bo[buf_mgr.buf_id].modifiable = true
          vim.api.nvim_buf_set_lines(buf_mgr.buf_id, 0, -1, false, {})
          vim.bo[buf_mgr.buf_id].modifiable = false
        end
      end

      local function scrub_output(reason)
        state.request_id = state.request_id + 1
        if state.active_handle and type(state.active_handle.cancel) == "function" then
          local h = state.active_handle
          state.active_handle = nil
          pcall(h.cancel, reason or "scrubbed")
        end
        state.last_result = nil
        state.last_origin = nil
        win_mgr.close()
        clear_local_buf()
        if using_coach_window then
          local coach_ui = package.loaded["coach.ui"]
          if coach_ui and type(coach_ui._get_view_kind) == "function" and coach_ui._get_view_kind() == "docs" then
            if type(coach_ui.clear_surface_lines) == "function" then
              coach_ui.clear_surface_lines()
            end
            if type(coach_ui.close_window) == "function" then
              coach_ui.close_window(reason or "scrubbed")
            end
          end
          using_coach_window = false
        end
      end

      local function verify_live_ai_display(origin)
        local float_buf = buf_mgr.buf_id
        local coach_ui = package.loaded["coach.ui"]
        if using_coach_window and coach_ui and type(coach_ui._get_card_buf) == "function" then
          float_buf = coach_ui._get_card_buf()
        end
        return policy.authorize_reopen(origin, {
          check_current_root = true,
          float_buf = float_buf,
        })
      end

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

      local function open_verified_url(url, origin, opts)
        opts = opts or {}
        local auth = policy.authorize_open_url(url, { origin = origin })
        if not auth.allowed then
          vim.notify(
            "C# Docs: cannot open URL (" .. tostring(auth.reason) .. ")",
            vim.log.levels.INFO,
            { title = "C# Docs" }
          )
          return false, auth.reason
        end
        -- Record docs disclosure through the shared reducer if an episode is provided or at cursor.
        local ep = opts.episode
        local ok_lad, ladder = pcall(require, "coach.ladder")
        if not ep and ok_lad and ladder.find_episode_at and type(origin) == "table" and type(origin.bufnr) == "number" and vim.api.nvim_buf_is_valid(origin.bufnr) then
          local lnum = 0
          if vim.api.nvim_get_current_buf() == origin.bufnr then
            lnum = vim.api.nvim_win_get_cursor(0)[1] - 1
          end
          ep = ladder.find_episode_at(origin.bufnr, lnum, 1)
        end
        if ep and ok_lad and type(ladder.reduce) == "function" then
          local r = ladder.reduce(ep, { type = "disclose_docs", origin = origin })
          if r and r.denied then
            return false, r.reason or "denied_by_ladder"
          end
        end
        vim.ui.open(auth.url)
        return true, nil
      end

      -- Route explicit L3 episode source/doc disclosures through the shared ladder and policy.
      local function open_episode_source(ep, source_info, opts)
        opts = opts or {}
        if type(ep) ~= "table" then
          return false, "no_episode"
        end
        local origin = opts.origin
        local doc_url = (type(source_info) == "table" and source_info.doc_url) or nil
        if not doc_url then
          local ok_r, rules = pcall(require, "coach.rules")
          if ok_r and rules and type(rules.get) == "function" then
            local rule = rules.get(ep.rule_id)
            doc_url = rule and rule.doc_url or nil
          end
        end
        local has_attempt = ep.first_attempt ~= nil or (ep.attempt_count or ep.attempts or 0) > 0 or ep.skipped == true or ep.attempt_state == "skipped"
        if opts.require_attempt ~= false and not has_attempt then
          return false, "requires_attempt_or_skip"
        end
        local ok_lad, ladder = pcall(require, "coach.ladder")
        if ok_lad and type(ladder.reduce) == "function" then
          local r = ladder.reduce(ep, {
            type = (type(source_info) == "table" and source_info.text) and "disclose_passage" or "disclose_docs",
            origin = origin,
            mode = (origin and origin.mode) or ep.mode,
          })
          if r and r.denied then
            return false, r.reason or "denied_by_ladder"
          end
        end
        if doc_url and not policy.is_plane_mode() then
          local auth = policy.authorize_open_url(doc_url, { origin = origin })
          if not auth.allowed then
            return false, auth.reason
          end
          if opts.open_browser == true then
            vim.ui.open(auth.url)
          end
        end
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

      -- ==================== SINGLE REUSABLE WINDOW RENDERER (no duplicate float) ====================
      local function render_window(lines, title, footer, extra_keymaps)
        local ok_ui, coach_ui = pcall(require, "coach.ui")
        if ok_ui and type(coach_ui.show_view) == "function" then
          local km = vim.deepcopy(extra_keymaps or {})
          local has_q = false
          for _, item in ipairs(km) do
            if item.key == "q" then
              has_q = true
              break
            end
          end
          if not has_q then
            table.insert(km, {
              key = "q",
              desc = "Close Coach window and restore focus",
              action = function()
                using_coach_window = false
                coach_ui.close_window("user_closed")
              end,
            })
          end
          using_coach_window = true
          coach_ui.show_view({
            surface = "docs",
            title = title or " C# Docs ",
            footer = footer or " [q] close ",
            filetype = "markdown",
            lines = lines,
            extra_keymaps = km,
            on_close = function(reason)
              using_coach_window = false
              coach_ui.close_window(reason or "user_closed")
            end,
          })
          return
        end
        using_coach_window = false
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
        local live = verify_live_ai_display(origin)
        if not live.allowed then
          scrub_output(live.reason)
          vim.notify(
            "C# Docs AI display blocked by policy (" .. policy.format_denial_reason(live.reason) .. ")",
            vim.log.levels.WARN,
            { title = "C# Docs" }
          )
          return false, live.reason
        end
        -- Suppress model-provided sourceUrl completely; only verified static catalog URL is permitted.
        local safe_url = (verified_url and policy.authorize_open_url(verified_url, { origin = origin }).allowed)
            and verified_url
          or nil
        state.last_origin = origin
        local lines = format_result(data, safe_url)
        render_window(lines, " C# Smart Docs (Expanded) ", " d open doc | t toggle table | q close ", {
          {
            key = "t",
            action = function()
              local live_t = verify_live_ai_display(origin)
              if not live_t.allowed then
                scrub_output(live_t.reason)
                return
              end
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
        return true, nil
      end

      -- ==================== POLICY-GATED OPT-IN AI EXPANSION ====================
      local function fetch_ai_docs(symbol, context_text, learn_url, rid, origin, on_done)
        if rid ~= nil and rid ~= state.request_id then
          if on_done then
            on_done(nil, "stale_request")
          end
          return false, "stale_request"
        end

        local bound_origin = origin or policy.capture_origin({ bufnr = vim.api.nvim_get_current_buf() })
        local auth = policy.authorize_entrypoint({
          origin = bound_origin,
          action = "docs_expand",
          model = config.ai_model,
          endpoint_path = "/chat/completions",
        })
        if not auth.allowed then
          vim.notify(
            "C# Docs AI expansion blocked by policy (" .. policy.format_denial_reason(auth.reason) .. ")",
            vim.log.levels.WARN,
            { title = "C# Docs" }
          )
          if on_done then
            on_done(nil, auth.reason)
          end
          return false, auth.reason
        end

        local live_pre = verify_live_ai_display(auth.origin)
        if not live_pre.allowed then
          scrub_output(live_pre.reason)
          if on_done then
            on_done(nil, live_pre.reason)
          end
          return false, live_pre.reason
        end

        local cached = SessionCache.get(auth.origin, symbol)
        if cached then
          state.last_result = cached
          local shown, serr = show_ai_docs(cached, learn_url, auth.origin)
          if not shown then
            if on_done then
              on_done(nil, serr)
            end
            return false, serr
          end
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

        if state.active_handle and type(state.active_handle.cancel) == "function" then
          local prev = state.active_handle
          state.active_handle = nil
          pcall(prev.cancel, "superseded")
        end

        state.active_handle = ai.call_ai({
          origin = auth.origin,
          model = config.ai_model,
          prompt = prompt,
          system = "You are a concise .NET reference generator. Output only raw JSON.",
          temperature = 0,
          stream = false,
          operation = "C# Docs Expand: " .. symbol,
          show_notification = false,
          callback = function(data, err)
            state.active_handle = nil
            if rid ~= nil and rid ~= state.request_id then
              if on_done then
                on_done(nil, "stale_request")
              end
              return
            end
            local live_post = verify_live_ai_display(auth.origin)
            if not live_post.allowed then
              scrub_output(live_post.reason)
              if on_done then
                on_done(nil, live_post.reason)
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
        if
          cached
          and policy.authorize_entrypoint({ origin = origin, action = "docs_expand", model = config.ai_model }).allowed
          and verify_live_ai_display(origin).allowed
        then
          state.last_result = cached
          show_ai_docs(cached, learn_url, origin)
          return
        end

        local can_expand = (not policy.is_plane_mode())
          and origin
          and origin.root_class == "personal"
          and origin.mode == "work"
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
        local key_line = can_expand
            and "**Keys:** `d` Open verified catalog doc | `e` Expand with AI (personal work only) | `q` Close"
          or "**Keys:** `d` Open verified catalog doc | `q` Close"
        local footer = can_expand and " d open doc | e AI expand | q close " or " d open doc | q close "
        vim.list_extend(lines, {
          "",
          "---",
          key_line,
        })

        render_window(lines, " C# Docs (LSP-first, $0) ", footer, {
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
          local cur_origin = policy.capture_origin({ bufnr = vim.api.nvim_get_current_buf() })
          if origin.canonical_root and cur_origin.canonical_root ~= origin.canonical_root then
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
        open_episode_source = open_episode_source,
        fetch_ai_docs = fetch_ai_docs,
        fetch_docs = fetch_docs,
        show_lsp_first_docs = show_lsp_first_docs,
        clear_cache = SessionCache.clear,
        clear_cached_output = scrub_output,
        get_buffer_lines = function()
          if using_coach_window then
            local coach_ui = package.loaded["coach.ui"]
            if coach_ui and type(coach_ui._get_view_kind) == "function" and coach_ui._get_view_kind() == "docs" then
              return coach_ui._get_card_lines()
            end
          end
          if not (buf_mgr.buf_id and vim.api.nvim_buf_is_valid(buf_mgr.buf_id)) then
            return {}
          end
          return vim.api.nvim_buf_get_lines(buf_mgr.buf_id, 0, -1, false)
        end,
        is_window_open = function()
          if using_coach_window then
            local coach_ui = package.loaded["coach.ui"]
            if coach_ui and type(coach_ui.is_window_open) == "function" then
              return coach_ui.is_window_open("docs")
            end
          end
          return win_mgr.get() ~= nil
        end,
        get_legacy_cache_dir = function()
          return config.legacy_cache_dir
        end,
      }
    end,
  },
}
