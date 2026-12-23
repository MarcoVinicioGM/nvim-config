-- tests/suites/entrypoints.lua
-- P06 entrypoints suite: closes every study escape across ai-tools, config/ai,
-- plugins/csharp-docs, mentor-rag, coach/init, and coach/ui.
-- Verifies:
--   * open_guard_card deleted and unchecked bypass flags inert
--   * all AI & mentor actions, docs expansion, follow-up, reopen, and direct L5
--     with and without findings (study returns only permitted content)
--   * requests bound to source origin & context BEFORE any async callback
--   * mid-stream mode flips cancel cleanly (zero leaked text, edit, or second request)
--   * switching roots & reopening cached work answers yields zero leak, edit, or second request
--   * work escape requires affirmative confirmation (cancel default) and logs bypassed_ladder ONCE

local M = {}

local function write_file(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "wb"))
  fd:write(content)
  fd:close()
end

local function close_all_floats()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) then
      local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
      if ok and type(cfg) == "table" and type(cfg.relative) == "string" and cfg.relative ~= "" then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
  end
end

local function make_buf(path, lines, ft)
  write_file(path, table.concat(lines, "\n") .. "\n")
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, path)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  if ft then
    vim.bo[buf].filetype = ft
  end
  return buf
end

local function setup_roots(ctx, tag)
  local policy = require("coach.policy")
  local ladder = require("coach.ladder")
  local ledger = require("coach.ledger")
  local ai_cfg = require("config.ai")
  local ai_tools = require("ai-tools")
  local mentor = require("mentor-rag")
  local coach_ui = require("coach.ui")

  close_all_floats()
  -- Drain any pending libuv/vim.schedule callbacks left by earlier suites before resetting spies.
  pcall(vim.uv.run, "nowait")
  pcall(vim.wait, 5, function() return false end, 1)
  package.loaded["coach.bridge"] = nil
  ctx.http.reset()
  policy.reset()
  ladder.reset_state_for_tests()
  ai_tools.reset_state_for_tests()
  mentor.reset_state_for_tests()
  coach_ui.close_card()

  local base = ctx.storage.path("p06_" .. tag)
  local work_a = vim.fs.joinpath(base, "work_a")
  local work_b = vim.fs.joinpath(base, "work_b")
  local study = vim.fs.joinpath(base, "study_lab")
  local data_dir = vim.fs.joinpath(base, "data")
  vim.fn.mkdir(work_a, "p")
  vim.fn.mkdir(work_b, "p")
  vim.fn.mkdir(study, "p")
  vim.fn.mkdir(data_dir, "p")
  write_file(vim.fs.joinpath(study, ".coach-study"), "study\n")

  policy.set_personal_roots({ work_a, work_b, study })
  ledger.set_path(vim.fs.joinpath(data_dir, "events.jsonl"))

  vim.env.OPENROUTER_API_KEY = "sk-or-p06-test-key"
  vim.env.AI_API_BASE = nil
  ai_cfg.set_api_base(nil)
  ai_cfg.refresh_config()

  return {
    base = base,
    work_a = work_a,
    work_b = work_b,
    study = study,
    data_dir = data_dir,
    events_path = vim.fs.joinpath(data_dir, "events.jsonl"),
  }
end

local function add_ca2000_episode(bufnr, root, mode)
  local ladder = require("coach.ladder")
  local eps = ladder.process_findings(bufnr, {
    {
      rule_id = "CA2000",
      lnum = 1,
      col = 4,
      end_lnum = 1,
      end_col = 42,
      message = "Dispose StreamWriter before losing scope",
      source = "roslyn",
      in_hunk = true,
    },
  }, {
    file_hash = "fh_" .. tostring(bufnr),
    project_root = root,
    mode = mode,
    ignore_cooldown = true,
  })
  return eps[1]
end

local function find_buf_keymap_cb(bufnr, lhs)
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "n")) do
    if m.lhs == lhs and type(m.callback) == "function" then
      return m.callback
    end
  end
  return nil
end

local function count_bypass_events(ledger)
  local events = ledger.read_events()
  local n = 0
  for _, ev in ipairs(events) do
    if ev.event_type == "bypassed_ladder" then
      n = n + 1
    end
  end
  return n
end

local function load_csharp_docs(ctx)
  local spec = dofile(vim.fs.joinpath(ctx.root, "lua", "plugins", "csharp-docs.lua"))
  spec[1].config()
  local docs = package.loaded["coach.csharp_docs_internal"]
  docs.clear_cache()
  docs.clear_cached_output("test_init")
  return docs
end

local function with_ui_stubs(fn)
  local orig_input = vim.ui.input
  local orig_select = vim.ui.select
  local orig_notify = vim.notify
  local orig_open = vim.ui.open
  local lsp_ctx = require("utils.lsp-context")
  local orig_impl = lsp_ctx.get_implementation_context

  local state = {
    notifications = {},
    selects = {},
    inputs = {},
    opens = {},
  }

  vim.notify = function(msg, level, opts)
    table.insert(state.notifications, { msg = tostring(msg or ""), level = level, opts = opts })
  end
  vim.ui.open = function(url)
    table.insert(state.opens, url)
  end
  lsp_ctx.get_implementation_context = function(cb)
    cb(nil, nil)
  end

  local ok, err = pcall(fn, state)

  vim.ui.input = orig_input
  vim.ui.select = orig_select
  vim.notify = orig_notify
  vim.ui.open = orig_open
  lsp_ctx.get_implementation_context = orig_impl
  close_all_floats()

  if not ok then
    error(err, 0)
  end
end

M.tests = {
  {
    name = "deleted_guard_card_and_unchecked_bypass_flags_inert",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_roots(ctx, "deleted_guard")
      local coach_ui = require("coach.ui")
      local coach = require("coach")
      local ai_tools = require("ai-tools")
      local keymaps = require("coach.keymaps")
      local ledger = require("coach.ledger")

      A.eq(coach_ui.open_guard_card, nil, "coach/ui.lua must delete open_guard_card")
      for _, row in ipairs(keymaps.float_actions) do
        A.falsy(tostring(row.surface or ""):find("Study Guard", 1, true), "keymaps must not advertise Study Guard")
      end

      local study_buf = make_buf(vim.fs.joinpath(env.study, "Lab.cs"), {
        "class Lab {",
        "    var sw = new StreamWriter(\"a.txt\");",
        "}",
      }, "cs")
      vim.api.nvim_set_current_buf(study_buf)
      vim.api.nvim_win_set_cursor(0, { 2, 4 })

      with_ui_stubs(function(ui_state)
        local select_called = false
        vim.ui.select = function(items, opts, cb)
          select_called = true
          cb(items[#items])
        end

        -- Without finding: unchecked bypass flags MUST be completely ignored in study mode!
        local ok1, err1 = ai_tools.ask("explain", { skip_socratic_guard = true, bypass = true, force = true, confirmed = true })
        A.falsy(ok1, "ai_tools.ask must refuse in study even with skip_socratic_guard")
        A.eq(err1, "denied_study_mode")

        local ok2, err2 = ai_tools.explain_here({ skip_socratic_guard = true, bypass = true, force = true })
        A.falsy(ok2, "ai_tools.explain_here must refuse in study even with skip_socratic_guard")
        A.eq(err2, "denied_study_mode")

        local ok3, err3 = coach.escape_hatch_explain({ confirmed = true, skip_socratic_guard = true, force = true })
        A.falsy(ok3, "escape_hatch_explain must refuse in study even with confirmed=true")
        A.eq(err3, "denied_study_mode")

        -- With active finding: STILL refused, redirected to standard card (never open_guard_card), zero bypasses!
        add_ca2000_episode(study_buf, env.study, "study")
        local ok4, err4 = ai_tools.ask("explain", { skip_socratic_guard = true })
        A.falsy(ok4)
        A.eq(err4, "denied_study_mode")
        A.truthy(coach_ui._is_card_open(), "with finding in study mode, AI explain redirects to standard Coach card")
        local card_text = table.concat(coach_ui._get_card_lines(), "\n")
        A.falsy(card_text:find("Continue to AI", 1, true), "standard card must NEVER offer Study Guard AI bypass")
        coach_ui.close_card()

        local ok5, err5 = coach.escape_hatch_explain({ confirmed = true, skip_socratic_guard = true })
        A.falsy(ok5)
        A.eq(err5, "denied_study_mode")

        A.falsy(select_called, "study mode must refuse before offering any bypass confirmation")
        A.eq(#ctx.http.http_calls, 0, "zero HTTP calls on study bypass attempts")
        A.eq(count_bypass_events(ledger), 0, "zero bypassed_ladder events in study mode")
        A.truthy(#ui_state.notifications >= 1, "study refusal notification recorded")
      end)

      vim.api.nvim_buf_delete(study_buf, { force = true })
    end,
  },

  {
    name = "all_ai_actions_study_with_and_without_findings",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_roots(ctx, "all_ai_study")
      local ai_tools = require("ai-tools")
      local coach_ui = require("coach.ui")
      local ledger = require("coach.ledger")

      local study_buf = make_buf(vim.fs.joinpath(env.study, "Shipment.cs"), {
        "class Shipment {",
        "    var sw = new StreamWriter(\"x.txt\");",
        "}",
      }, "cs")
      vim.api.nvim_set_current_buf(study_buf)
      vim.api.nvim_win_set_cursor(0, { 2, 4 })

      with_ui_stubs(function()
        vim.ui.input = function(_, cb)
          cb("Give me the full fixed C# code")
        end
        vim.ui.select = function(items, _, cb)
          cb(items[1])
        end

        local function run_all_ai(phase, expect_card_redirect)
          coach_ui.close_card()
          vim.api.nvim_set_current_buf(study_buf)
          vim.api.nvim_win_set_cursor(0, { 2, 4 })

          local checks = {
            { "explain_here", function() return ai_tools.explain_here() end },
            { "ask:explain", function() return ai_tools.ask("explain") end },
            { "ask:test", function() return ai_tools.ask("test") end },
            { "ask:refactor", function() return ai_tools.ask("refactor") end },
            { "ask:docstring", function() return ai_tools.ask("docstring") end },
            { "ask:ask_code", function() return ai_tools.ask("ask_code") end },
            { "ask:ask_general", function() return ai_tools.ask("ask_general") end },
            { "ask_smart", function() return ai_tools.ask_smart() end },
            { "generate_commit_message", function() return ai_tools.generate_commit_message() end },
            { "send_request", function() return ai_tools.send_request({ prompt = "Fix this", model = "flash" }) end },
          }

          for _, item in ipairs(checks) do
            coach_ui.close_card()
            vim.api.nvim_set_current_buf(study_buf)
            vim.api.nvim_win_set_cursor(0, { 2, 4 })
            local ok, err = item[2]()
            A.falsy(ok, phase .. " " .. item[1] .. " must be denied in study mode")
            A.eq(err, "denied_study_mode", phase .. " " .. item[1] .. " denial reason")
            if expect_card_redirect then
              A.truthy(coach_ui._is_card_open(), phase .. " " .. item[1] .. " should redirect to Coach card when finding exists")
              local txt = table.concat(coach_ui._get_card_lines(), "\n")
              A.match(txt, "Mode:%*%* `study`", phase .. " card must display study mode")
              A.match(txt, "Level:%*%* `L1`", phase .. " card must only show permitted L1 content")
            else
              A.falsy(coach_ui._is_card_open(), phase .. " " .. item[1] .. " without finding must not open card")
            end
          end

          local tog_ok = ai_tools.toggle_window()
          A.falsy(tog_ok, phase .. " toggle_window must refuse reopen when no permitted output exists")
          A.falsy(ai_tools._is_window_open(), phase .. " AI output window must stay closed")
          A.eq(#ctx.http.http_calls, 0, phase .. " zero HTTP calls across all AI actions")
          A.eq(#ctx.http.system_calls, 0, phase .. " zero git/system calls in study mode")
          A.eq(count_bypass_events(ledger), 0, phase .. " zero bypasses recorded")
        end

        -- 1. WITHOUT findings
        run_all_ai("without_finding", false)

        -- 2. WITH active finding at cursor
        add_ca2000_episode(study_buf, env.study, "study")
        run_all_ai("with_finding", true)
      end)

      vim.api.nvim_buf_delete(study_buf, { force = true })
    end,
  },

  {
    name = "all_mentor_actions_study_with_and_without_findings",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_roots(ctx, "all_mentor_study")
      local mentor = require("mentor-rag")
      local coach_ui = require("coach.ui")

      local SENTINEL = "SENTINEL_TEXTBOOK_SOLUTION_888"
      local idx_path = vim.fs.joinpath(vim.fn.stdpath("data"), "mentor-rag-index.json")
      write_file(idx_path, vim.json.encode({
        vocab = { streamwriter = 1, dispose = 2 },
        df = { streamwriter = 1, dispose = 1 },
        n = 1,
        chunks = { { text = "StreamWriter dispose " .. SENTINEL, source = "book1-ch12.md" } },
        vectors = { { 0.707, 0.707 } },
      }))

      local study_buf = make_buf(vim.fs.joinpath(env.study, "MentorLab.cs"), {
        "class MentorLab {",
        "    var sw = new StreamWriter(\"x.txt\");",
        "}",
      }, "cs")
      vim.api.nvim_set_current_buf(study_buf)
      vim.api.nvim_win_set_cursor(0, { 2, 4 })
      local ns = vim.api.nvim_create_namespace("P06MentorDiag")
      vim.diagnostic.set(ns, study_buf, {
        { lnum = 1, col = 4, message = "CA2000 dispose StreamWriter", severity = vim.diagnostic.severity.WARN },
      })

      with_ui_stubs(function()
        vim.ui.input = function(_, cb)
          cb("streamwriter dispose")
        end

        local function run_all_mentor(phase, expect_card)
          for _, item in ipairs({
            { "ask_question", function() return mentor.ask_question() end },
            { "review_buffer", function() return mentor.review_buffer() end },
            { "explain_diagnostics", function() return mentor.explain_diagnostics() end },
          }) do
            coach_ui.close_card()
            vim.api.nvim_set_current_buf(study_buf)
            vim.api.nvim_win_set_cursor(0, { 2, 4 })
            local ok, err = item[2]()
            A.falsy(ok, phase .. " mentor." .. item[1] .. " must refuse in study mode")
            A.eq(err, "denied_study_mode")
            if expect_card then
              A.truthy(coach_ui._is_card_open(), phase .. " mentor." .. item[1] .. " redirects to Coach card")
            end
          end

          local r_ok = mentor.show_retrieved()
          A.falsy(r_ok, phase .. " mentor.show_retrieved must not reveal chunks in study mode")
          local t_ok = mentor.toggle_window()
          A.falsy(t_ok, phase .. " mentor.toggle_window must not open empty/blocked window")

          -- index_info is local-only and makes zero HTTP calls
          mentor.index_info()

          local mentor_text = table.concat(mentor._get_buffer_lines(), "\n")
          A.falsy(mentor_text:find(SENTINEL, 1, true), phase .. " unrestricted textbook chunk must not leak")
          A.eq(#ctx.http.http_calls, 0, phase .. " mentor actions in study mode make 0 HTTP calls")
        end

        -- 1. WITHOUT findings
        run_all_mentor("without_finding", false)
        -- 2. WITH finding
        add_ca2000_episode(study_buf, env.study, "study")
        run_all_mentor("with_finding", true)
      end)

      vim.api.nvim_buf_delete(study_buf, { force = true })
    end,
  },

  {
    name = "docs_expansion_and_study_permitted_content_with_and_without_findings",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_roots(ctx, "docs_study_work")
      local docs = load_csharp_docs(ctx)
      local policy = require("coach.policy")
      local ladder = require("coach.ladder")

      local study_buf = make_buf(vim.fs.joinpath(env.study, "DocsLab.cs"), {
        "class DocsLab {",
        "    var sw = new StreamWriter(\"x.txt\");",
        "}",
      }, "cs")
      vim.api.nvim_set_current_buf(study_buf)
      vim.api.nvim_win_set_cursor(0, { 2, 18 }) -- on StreamWriter

      local orig_get_clients = vim.lsp.get_clients
      local orig_buf_req = vim.lsp.buf_request_all

      with_ui_stubs(function(ui_state)
        vim.lsp.get_clients = function()
          return { { id = 1, offset_encoding = "utf-16" } }
        end
        vim.lsp.buf_request_all = function(_, _, _, cb)
          cb({
            [1] = {
              result = {
                contents = { kind = "markdown", value = "```csharp\nclass System.IO.StreamWriter\n```" },
              },
            },
          })
        end

        -- Study mode WITHOUT finding: local hover + verified catalog URL allowed; AI expansion denied.
        docs.fetch_docs()
        local lines = table.concat(docs.get_buffer_lines(), "\n")
        A.match(lines, "StreamWriter", "local hover symbol shown in study mode")
        A.match(lines, "learn%.microsoft%.com/en%-us/dotnet/api/system%.io%.streamwriter", "verified official catalog URL shown")
        A.falsy(lines:find("Expand with AI", 1, true), "study docs card must not offer AI expansion")

        local study_origin = policy.capture_origin({ bufnr = study_buf })
        local ok_exp, err_exp = docs.fetch_ai_docs("StreamWriter", "System.IO.StreamWriter", nil, nil, study_origin)
        A.falsy(ok_exp, "docs AI expansion must be denied in study mode")
        A.eq(err_exp, "denied_study_mode")
        A.eq(#ctx.http.http_calls, 0, "study docs makes zero HTTP calls")

        -- Study mode WITH finding: opening verified catalog doc transitions episode to assisted via reducer!
        local ep = add_ca2000_episode(study_buf, env.study, "study")
        A.eq(ep.assistance, "unobserved", "episode starts unobserved before doc open")
        local verified_url = docs.resolve_learn_url("System.IO.StreamWriter", "StreamWriter")
        local opened, oerr = docs.open_verified_url(verified_url, study_origin)
        A.truthy(opened, "verified catalog doc allowed in study mode: " .. tostring(oerr))
        A.eq(#ui_state.opens, 1, "vim.ui.open called once with verified catalog URL")
        A.eq(ep.assistance, "assisted", "opening official docs records assisted via single reducer")
        A.eq(ep.max_level_viewed, 3, "opening official docs records L3 floor")

        local ok_exp2, err_exp2 = docs.fetch_ai_docs("StreamWriter", "System.IO.StreamWriter", verified_url, nil, study_origin)
        A.falsy(ok_exp2, "docs AI expansion still denied with finding in study mode")
        A.eq(err_exp2, "denied_study_mode")
        A.eq(#ctx.http.http_calls, 0, "still zero HTTP calls")
      end)

      vim.lsp.get_clients = orig_get_clients
      vim.lsp.buf_request_all = orig_buf_req
      vim.api.nvim_buf_delete(study_buf, { force = true })
    end,
  },

  {
    name = "direct_l5_and_work_escape_confirmation_and_single_log",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_roots(ctx, "work_escape")
      local coach = require("coach")
      local coach_ui = require("coach.ui")
      local ladder = require("coach.ladder")
      local ledger = require("coach.ledger")

      local work_buf = make_buf(vim.fs.joinpath(env.work_a, "Worker.cs"), {
        "class Worker {",
        "    var sw = new StreamWriter(\"a.txt\");",
        "}",
      }, "cs")
      vim.api.nvim_set_current_buf(work_buf)
      vim.api.nvim_win_set_cursor(0, { 2, 4 })

      ctx.http.mock_http(function(call)
        local reply = "```csharp\nusing var sw = new StreamWriter(\"a.txt\");\n```"
        if call.opts and call.opts.stream then
          call.opts.stream(nil, "data: " .. vim.json.encode({ choices = { { delta = { content = reply } } } }))
          call.opts.stream(nil, "data: [DONE]")
        end
        if call.opts and call.opts.callback then
          call.opts.callback({
            status = 200,
            body = vim.json.encode({ choices = { { message = { content = reply } } } }),
          })
        end
        return { status = 200 }
      end)

      with_ui_stubs(function()
        -- 1. WITHOUT finding: cancel confirmation -> 0 logs, 0 HTTP calls!
        local seen_items = nil
        vim.ui.select = function(items, _, cb)
          seen_items = items
          cb(items[1]) -- default first option is Cancel!
        end
        local ok_c = coach.escape_hatch_explain({ confirmed = true, skip_socratic_guard = true })
        A.truthy(ok_c, "work escape prompts for confirmation")
        A.truthy(seen_items and seen_items[1]:match("^No"), "cancel MUST be the default first choice")
        A.eq(#ctx.http.http_calls, 0, "cancelled work escape makes 0 HTTP calls")
        A.eq(count_bypass_events(ledger), 0, "cancelled work escape logs 0 bypass events")

        -- 2. WITHOUT finding: confirm -> 1 HTTP call, 1 bypassed_ladder log!
        vim.ui.select = function(items, _, cb)
          cb(items[2]) -- "Yes — confirm direct work escape (logged)"
        end
        coach.escape_hatch_explain()
        A.truthy(ctx.wait_until(function() return #ctx.http.http_calls == 1 end, 500), "confirmed work escape dispatches 1 AI call")
        A.truthy(ctx.wait_until(function() return count_bypass_events(ledger) == 1 end, 500), "confirmed work escape without finding logs bypassed_ladder ONCE")
        A.eq(count_bypass_events(ledger), 1, "confirmed work escape without finding logs bypassed_ladder ONCE")

        -- 3. Flip mode to study DURING confirmation dialog -> cancelled cleanly, 0 new HTTP, 0 new bypass!
        close_all_floats()
        vim.api.nvim_set_current_buf(work_buf)
        vim.api.nvim_win_set_cursor(0, { 2, 4 })
        vim.ui.select = function(items, _, cb)
          ladder.set_mode("study", { root = env.work_a })
          cb(items[2])
        end
        coach.escape_hatch_explain()
        ctx.wait_until(function() return false end, 25)
        A.eq(#ctx.http.http_calls, 1, "mode flip during confirmation must prevent AI dispatch")
        A.eq(count_bypass_events(ledger), 1, "mode flip during confirmation must not log bypass")

        -- Restore work mode for finding-based escape test
        ladder.set_mode("work", { root = env.work_a })

        -- 4. WITH active finding: confirm once -> logs bypassed_ladder ONCE; second escape on SAME episode does NOT double-log!
        local ep = add_ca2000_episode(work_buf, env.work_a, "work")
        vim.ui.select = function(items, _, cb)
          cb(items[2])
        end
        coach.escape_hatch_explain()
        A.truthy(ctx.wait_until(function() return #ctx.http.http_calls == 2 end, 500), "finding escape dispatches AI")
        A.truthy(ctx.wait_until(function() return count_bypass_events(ledger) == 2 end, 500), "bypass logged ONCE for active finding episode")
        A.eq(count_bypass_events(ledger), 2, "bypass logged ONCE for active finding episode")
        A.eq(ep.bypass_confirmed, true)
        A.eq(ep.assistance, "assisted")

        -- Second escape on the SAME episode must NOT double-log bypassed_ladder
        close_all_floats()
        vim.api.nvim_set_current_buf(work_buf)
        vim.api.nvim_win_set_cursor(0, { 2, 4 })
        coach.escape_hatch_explain()
        A.truthy(ctx.wait_until(function() return #ctx.http.http_calls == 3 end, 500), "second confirmed escape dispatches AI")
        ctx.wait_until(function() return false end, 25)
        A.eq(count_bypass_events(ledger), 2, "same episode must log bypassed_ladder ONCE (idempotent)")

        -- 5. Card direct L5 shortcut [f] on a fresh finding: cancel = 0 logs, confirm = 1 log!
        close_all_floats()
        vim.api.nvim_set_current_buf(work_buf)
        vim.api.nvim_win_set_cursor(0, { 2, 4 })
        local ep2 = ladder.new_episode({
          rule_id = "CA1001",
          bufnr = work_buf,
          project_root = env.work_a,
          canonical_root = env.work_a,
          mode = "work",
          lnum = 1,
          end_lnum = 1,
        })
        coach_ui.open_card(ep2)
        local card_buf = coach_ui._get_card_buf()
        local f_cb = find_buf_keymap_cb(card_buf, "f")
        A.truthy(f_cb ~= nil, "card must expose [f] logged work L5 shortcut")

        -- Cancel [f]
        vim.ui.select = function(items, _, cb)
          A.match(items[1], "^No", "card [f] confirmation must default to cancel")
          cb(items[1])
        end
        f_cb()
        ctx.wait_until(function() return false end, 25)
        A.eq(#ctx.http.http_calls, 3, "cancelling card [f] makes 0 AI calls")
        A.eq(count_bypass_events(ledger), 2, "cancelling card [f] logs 0 bypass events")

        -- Confirm [f]
        vim.ui.select = function(items, _, cb)
          cb(items[2])
        end
        f_cb()
        A.truthy(ctx.wait_until(function() return #ctx.http.http_calls == 4 end, 500), "confirmed card [f] fetches L5")
        A.truthy(ctx.wait_until(function() return count_bypass_events(ledger) == 3 end, 500), "confirmed card [f] logs bypassed_ladder ONCE")
        A.eq(count_bypass_events(ledger), 3, "confirmed card [f] logs bypassed_ladder ONCE")
      end)

      vim.api.nvim_buf_delete(work_buf, { force = true })
    end,
  },

  {
    name = "bind_origin_and_context_before_async_callbacks",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_roots(ctx, "bind_before_cb")
      local ai_tools = require("ai-tools")
      local mentor = require("mentor-rag")
      local ladder = require("coach.ladder")
      local docs = load_csharp_docs(ctx)
      local lsp_ctx = require("utils.lsp-context")

      local work_buf = make_buf(vim.fs.joinpath(env.work_a, "Service.cs"), {
        "class Service {",
        "    void Run() { var sw = new StreamWriter(\"a.txt\"); }",
        "}",
      }, "cs")
      local study_buf = make_buf(vim.fs.joinpath(env.study, "Practice.cs"), {
        "class Practice {",
        "    void Run() {}",
        "}",
      }, "cs")

      local orig_get_clients = vim.lsp.get_clients
      local orig_buf_req = vim.lsp.buf_request_all

      with_ui_stubs(function()
        -- 1. Deferred lsp_ctx callback: flip mode to study before callback fires -> ZERO HTTP!
        local pending_lsp_cb = nil
        lsp_ctx.get_implementation_context = function(cb)
          pending_lsp_cb = cb
        end
        vim.api.nvim_set_current_buf(work_buf)
        vim.api.nvim_win_set_cursor(0, { 2, 10 })
        local ok_ask = ai_tools.ask("explain")
        A.truthy(ok_ask and pending_lsp_cb ~= nil, "ask should schedule lsp_ctx lookup in work mode")
        ladder.set_mode("study", { root = env.work_a })
        pending_lsp_cb("class Linked {}", "Linked.cs")
        A.eq(#ctx.http.http_calls, 0, "mode flip before LSP callback must cancel AI request")

        -- Restore work mode
        ladder.set_mode("work", { root = env.work_a })

        -- 2. Deferred lsp_ctx callback on explain_here: switch buffer to study root before callback -> ZERO HTTP!
        pending_lsp_cb = nil
        vim.api.nvim_set_current_buf(work_buf)
        ai_tools.explain_here()
        A.truthy(pending_lsp_cb ~= nil, "explain_here scheduled lsp_ctx")
        vim.api.nvim_set_current_buf(study_buf)
        pending_lsp_cb(nil, nil)
        A.eq(#ctx.http.http_calls, 0, "root switch before LSP callback must cancel explain_here")

        -- 3. Deferred vim.ui.input on ask_code and mentor.ask_question: switch root before submit -> ZERO HTTP!
        local pending_input_cb = nil
        vim.ui.input = function(_, cb)
          pending_input_cb = cb
        end
        vim.api.nvim_set_current_buf(work_buf)
        ai_tools.ask("ask_code")
        A.truthy(pending_input_cb ~= nil)
        vim.api.nvim_set_current_buf(study_buf)
        pending_input_cb("Explain this method")
        A.eq(#ctx.http.http_calls, 0, "root switch before ask_code submit must cancel request")

        pending_input_cb = nil
        vim.api.nvim_set_current_buf(work_buf)
        mentor.ask_question()
        A.truthy(pending_input_cb ~= nil)
        vim.api.nvim_set_current_buf(study_buf)
        pending_input_cb("What about IDisposable?")
        A.eq(#ctx.http.http_calls, 0, "root switch before mentor input submit must cancel request")

        -- 4. Deferred git diff callback in generate_commit_message: mode flip before git finishes -> ZERO HTTP!
        local pending_git_cb = nil
        ctx.http.mock_system(function(_, on_exit)
          pending_git_cb = on_exit
          return { wait = function() return { code = 0, stdout = "+diff" } end }
        end)
        vim.api.nvim_set_current_buf(work_buf)
        ai_tools.generate_commit_message()
        A.truthy(pending_git_cb ~= nil, "git diff spawned in work mode")
        ladder.set_mode("study", { root = env.work_a })
        pending_git_cb({ code = 0, stdout = "diff --git a/Service.cs b/Service.cs\n+new line\n", stderr = "" })
        ctx.wait_until(function() return false end, 30)
        A.eq(#ctx.http.http_calls, 0, "mode flip before git callback must prevent AI commit message")

        ladder.set_mode("work", { root = env.work_a })

        -- 5. Deferred LSP hover in csharp-docs: switch root before hover arrives -> float must NOT open!
        local pending_hover_cb = nil
        vim.lsp.get_clients = function()
          return { { id = 1, offset_encoding = "utf-16" } }
        end
        vim.lsp.buf_request_all = function(_, _, _, cb)
          pending_hover_cb = cb
        end
        vim.api.nvim_set_current_buf(work_buf)
        vim.api.nvim_win_set_cursor(0, { 2, 30 })
        docs.fetch_docs()
        A.truthy(pending_hover_cb ~= nil)
        vim.api.nvim_set_current_buf(study_buf)
        pending_hover_cb({ [1] = { result = { contents = "System.IO.StreamWriter" } } })
        A.falsy(docs.is_window_open(), "root switch before hover callback must prevent docs window opening")
      end)

      vim.lsp.get_clients = orig_get_clients
      vim.lsp.buf_request_all = orig_buf_req
      vim.api.nvim_buf_delete(work_buf, { force = true })
      vim.api.nvim_buf_delete(study_buf, { force = true })
    end,
  },

  {
    name = "flip_modes_mid_stream_zero_leak_zero_edit_zero_second_request",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_roots(ctx, "mid_stream_flip")
      local ai = require("config.ai")
      local ai_tools = require("ai-tools")
      local coach_ui = require("coach.ui")
      local ladder = require("coach.ladder")
      local policy = require("coach.policy")
      local spinner = require("utils.ai-spinner")

      local work_buf = make_buf(vim.fs.joinpath(env.work_a, "StreamTarget.cs"), {
        "class StreamTarget {",
        "    var sw = new StreamWriter(\"a.txt\");",
        "}",
      }, "cs")
      vim.api.nvim_set_current_buf(work_buf)
      vim.api.nvim_win_set_cursor(0, { 2, 4 })

      with_ui_stubs(function()
        -- Part A: Direct config/ai.lua SSE mid-stream mode flip
        local sse_stream_cb, sse_done_cb = nil, nil
        ctx.http.mock_http(function(call)
          sse_stream_cb = call.opts.stream
          sse_done_cb = call.opts.callback
          return { shutdown = function() end }
        end)

        local deltas = {}
        local done_data, done_err = nil, nil
        local origin = policy.capture_origin({ bufnr = work_buf })
        ai.call_ai({
          origin = origin,
          model = "flash",
          prompt = "Explain StreamTarget",
          stream = true,
          on_delta = function(d)
            table.insert(deltas, d)
          end,
          callback = function(data, err)
            done_data, done_err = data, err
          end,
        })
        A.truthy(sse_stream_cb ~= nil and sse_done_cb ~= nil, "SSE callbacks captured")

        -- Deliver token 1 while still in work mode
        sse_stream_cb(nil, "data: " .. vim.json.encode({ choices = { { delta = { content = "PARTIAL_OK_" } } } }))
        A.truthy(ctx.wait_until(function() return #deltas == 1 end, 500), "first token delivered in work mode")
        A.eq(deltas[1], "PARTIAL_OK_")

        -- Flip mode to study MID-STREAM!
        ladder.set_mode("study", { root = env.work_a })

        -- Now transport tries to deliver token 2 + completion
        sse_stream_cb(nil, "data: " .. vim.json.encode({ choices = { { delta = { content = "LEAKED_MIDSTREAM_SECRET" } } } }))
        sse_done_cb({ status = 200 })
        ctx.wait_until(function() return done_err ~= nil end, 500)

        A.eq(#deltas, 1, "zero tokens delivered after mid-stream mode flip")
        A.eq(done_data, nil, "completion must NOT deliver text after mid-stream mode flip")
        A.match(done_err, "cancelled", "completion reports cancellation")
        A.eq(spinner.count(), 0, "spinner must be stopped cleanly once")

        -- Part B: ai-tools.lua mid-stream mode flip scrubs buffer & closes window
        ladder.set_mode("work", { root = env.work_a })
        sse_stream_cb, sse_done_cb = nil, nil
        ai_tools.ask("explain")
        A.truthy(ctx.wait_until(function() return sse_stream_cb ~= nil end, 500), "ai_tools started stream")

        sse_stream_cb(nil, "data: " .. vim.json.encode({ choices = { { delta = { content = "```csharp\nPARTIAL_WORK_" } } } }))
        A.truthy(ctx.wait_until(function()
          return table.concat(ai_tools._get_buffer_lines(), "\n"):find("PARTIAL_WORK_", 1, true) ~= nil
        end, 500), "partial work token rendered before flip")

        -- Flip mode to study MID-STREAM!
        ladder.set_mode("study", { root = env.work_a })

        sse_stream_cb(nil, "data: " .. vim.json.encode({ choices = { { delta = { content = "LEAKED_AITOOLS_CODE\n```" } } } }))
        sse_done_cb({ status = 200 })
        ctx.wait_until(function() return not ai_tools._is_window_open() end, 500)

        local ai_buf_text = table.concat(ai_tools._get_buffer_lines(), "\n")
        A.falsy(ai_tools._is_window_open(), "AI output window must be closed after mid-stream study flip")
        A.falsy(ai_buf_text:find("LEAKED_AITOOLS_CODE", 1, true), "zero leaked mid-stream tokens in AI buffer")
        A.falsy(ai_buf_text:find("PARTIAL_WORK_", 1, true), "partial work output must be scrubbed on study flip")

        -- Attempt reopen -> refused, zero second request!
        local http_before = #ctx.http.http_calls
        local reopen_ok = ai_tools.toggle_window()
        A.falsy(reopen_ok, "reopen after mid-stream study flip must be denied")
        A.eq(#ctx.http.http_calls, http_before, "zero second HTTP request on reopen")

        -- Part C: coach/ui.lua L5 streaming mid-stream mode flip
        ladder.set_mode("work", { root = env.work_a })
        sse_stream_cb, sse_done_cb = nil, nil
        vim.api.nvim_set_current_buf(work_buf)
        local ep = ladder.new_episode({
          rule_id = "CA2000",
          bufnr = work_buf,
          project_root = env.work_a,
          canonical_root = env.work_a,
          mode = "work",
          lnum = 1,
          end_lnum = 1,
        })
        coach_ui.open_card(ep)
        local card_buf = coach_ui._get_card_buf()
        local bang_cb = find_buf_keymap_cb(card_buf, "!")
        vim.ui.select = function(items, _, cb)
          cb(items[2]) -- confirm L5
        end
        bang_cb()
        A.truthy(ctx.wait_until(function() return sse_stream_cb ~= nil end, 500), "card L5 stream started")

        sse_stream_cb(nil, "data: " .. vim.json.encode({ choices = { { delta = { content = "PARTIAL_L5_" } } } }))
        ctx.wait_until(function()
          return table.concat(coach_ui._get_card_lines(), "\n"):find("PARTIAL_L5_", 1, true) ~= nil
        end, 500)

        -- Flip to study mid-stream!
        ladder.set_mode("study", { root = env.work_a })
        sse_stream_cb(nil, "data: " .. vim.json.encode({ choices = { { delta = { content = "LEAKED_L5_SOLUTION" } } } }))
        sse_done_cb({ status = 200 })
        ctx.wait_until(function() return false end, 30)

        -- Reopening card in study mode must NEVER display LEAKED_L5_SOLUTION or PARTIAL_L5_!
        coach_ui.open_card(ep)
        local reopened_txt = table.concat(coach_ui._get_card_lines(), "\n")
        A.falsy(reopened_txt:find("LEAKED_L5_SOLUTION", 1, true), "zero leaked L5 text after mid-stream flip")
        A.falsy(reopened_txt:find("PARTIAL_L5_", 1, true), "partial L5 text hidden in study mode")
        A.match(reopened_txt, "Mode:%*%* `study`", "reopened card reflects live study mode")
      end)

      vim.api.nvim_buf_delete(work_buf, { force = true })
    end,
  },

  {
    name = "switch_roots_and_reopen_cached_work_answer_followup_and_apply_blocked",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_roots(ctx, "root_switch_reopen")
      local ai_tools = require("ai-tools")
      local mentor = require("mentor-rag")
      local coach_ui = require("coach.ui")
      local ladder = require("coach.ladder")
      local policy = require("coach.policy")
      local apply = require("utils.ai-apply")
      local docs = load_csharp_docs(ctx)

      local WORK_SECRET = "WORK_SECRET_ANSWER_999"
      local work_orig_lines = {
        "class AppA {",
        "    void Run() { var sw = new StreamWriter(\"a.txt\"); }",
        "}",
      }
      local work_a_buf = make_buf(vim.fs.joinpath(env.work_a, "AppA.cs"), work_orig_lines, "cs")
      local work_b_buf = make_buf(vim.fs.joinpath(env.work_b, "AppB.cs"), {
        "class AppB { void Run() {} }",
      }, "cs")
      local study_buf = make_buf(vim.fs.joinpath(env.study, "LabS.cs"), {
        "class LabS { void Run() {} }",
      }, "cs")

      local idx_path = vim.fs.joinpath(vim.fn.stdpath("data"), "mentor-rag-index.json")
      write_file(idx_path, vim.json.encode({
        vocab = { streamwriter = 1, dispose = 2 },
        df = { streamwriter = 1, dispose = 1 },
        n = 1,
        chunks = { { text = "StreamWriter dispose guide " .. WORK_SECRET, source = "book1-ch12.md" } },
        vectors = { { 0.707, 0.707 } },
      }))

      local ai_reply_text = "Diagnosis:\n```csharp\nusing var sw = new StreamWriter(\"" .. WORK_SECRET .. "\");\n```"

      ctx.http.mock_http(function(call)
        local body_tbl = vim.json.decode(call.opts.body)
        local is_docs = tostring(body_tbl.messages and body_tbl.messages[1] and body_tbl.messages[1].content or ""):find("reference generator", 1, true)
        local content = is_docs
            and vim.json.encode({
              symbol = "StreamWriter",
              type = "System.IO.StreamWriter",
              quickStart = "Expanded work docs: " .. WORK_SECRET,
            })
          or ai_reply_text
        if call.opts and call.opts.stream then
          call.opts.stream(nil, "data: " .. vim.json.encode({ choices = { { delta = { content = content } } } }))
          call.opts.stream(nil, "data: [DONE]")
        end
        if call.opts and call.opts.callback then
          call.opts.callback({
            status = 200,
            body = vim.json.encode({ choices = { { message = { content = content } } } }),
          })
        end
        return { status = 200 }
      end)

      with_ui_stubs(function()
        -- 1. Generate cached work answers in work_a across ALL 4 surfaces!
        vim.api.nvim_set_current_buf(work_a_buf)
        vim.api.nvim_win_set_cursor(0, { 2, 10 })

        -- (a) ai-tools explain -> capture `a` (follow-up) and `r` (apply) callbacks from result float!
        ai_tools.ask("explain")
        A.truthy(ctx.wait_until(function()
          return table.concat(ai_tools._get_buffer_lines(), "\n"):find(WORK_SECRET, 1, true) ~= nil
        end, 500), "work_a ai_tools result rendered")

        local ai_float_buf = vim.api.nvim_get_current_buf()
        local followup_cb = find_buf_keymap_cb(ai_float_buf, "a")
        local apply_cb = find_buf_keymap_cb(ai_float_buf, "r")
        A.truthy(followup_cb ~= nil and apply_cb ~= nil, "follow-up [a] and apply [r] keymaps bound")

        -- Also open an ai-apply preview float while in work_a and capture its [a] apply callback
        local work_origin = policy.capture_origin({ bufnr = work_a_buf })
        local preview_ok = apply.preview({
          bufnr = work_a_buf,
          changedtick = vim.api.nvim_buf_get_changedtick(work_a_buf),
          kind = "replace",
          start = 2,
          stop = 2,
          original = { work_orig_lines[2] },
        }, { "    using var sw = new StreamWriter(\"" .. WORK_SECRET .. "\");" }, { origin = work_origin })
        A.truthy(preview_ok, "diff preview opened in work_a")
        local preview_buf = vim.api.nvim_get_current_buf()
        local preview_apply_cb = find_buf_keymap_cb(preview_buf, "a")
        A.truthy(preview_apply_cb ~= nil, "diff preview [a] keymap bound")
        close_all_floats()

        -- (b) mentor-rag ask_question in work_a
        vim.api.nvim_set_current_buf(work_a_buf)
        vim.ui.input = function(_, cb)
          cb("streamwriter dispose")
        end
        mentor.ask_question()
        A.truthy(ctx.wait_until(function()
          return table.concat(mentor._get_buffer_lines(), "\n"):find(WORK_SECRET, 1, true) ~= nil
        end, 500), "work_a mentor result rendered")
        close_all_floats()

        -- (c) csharp-docs AI expansion in work_a (populates SessionCache)
        vim.api.nvim_set_current_buf(work_a_buf)
        local docs_done = false
        docs.fetch_ai_docs("StreamWriter", "System.IO.StreamWriter", docs.resolve_learn_url("System.IO.StreamWriter", "StreamWriter"), nil, work_origin, function(res)
          if res then
            docs_done = true
          end
        end)
        A.truthy(ctx.wait_until(function() return docs_done end, 500), "work_a csharp-docs AI expansion cached")
        close_all_floats()

        -- (d) Coach card L5 cached work answer in work_a
        vim.api.nvim_set_current_buf(work_a_buf)
        local work_ep = ladder.new_episode({
          rule_id = "CA2000",
          bufnr = work_a_buf,
          project_root = env.work_a,
          canonical_root = env.work_a,
          mode = "work",
          lnum = 1,
          end_lnum = 1,
        })
        ladder.reduce(work_ep, { type = "open", mode = "work" })
        ladder.reduce(work_ep, {
          type = "cache_hit",
          level = 5,
          mode = "work",
          origin = work_origin,
          confirmed = true,
          text = ai_reply_text,
        })
        A.eq(work_ep.max_level_viewed, 5)
        A.eq(work_ep.assistance, "assisted")

        local http_before_switch = #ctx.http.http_calls

        -- 2. SWITCH TO DIFFERENT PERSONAL ROOT (work_b): reopen cached work answers MUST fail!
        vim.api.nvim_set_current_buf(work_b_buf)
        A.falsy(ai_tools.toggle_window(), "ai_tools reopen across roots (work_a -> work_b) must be blocked")
        A.falsy(table.concat(ai_tools._get_buffer_lines(), "\n"):find(WORK_SECRET, 1, true), "ai_tools buffer scrubbed on root switch")

        A.falsy(mentor.toggle_window(), "mentor reopen across roots must be blocked")
        A.falsy(mentor.show_retrieved(), "mentor show_retrieved across roots must be blocked")
        A.falsy(table.concat(mentor._get_buffer_lines(), "\n"):find(WORK_SECRET, 1, true), "mentor buffer scrubbed on root switch")

        -- Reopening work_a's cached L5 Coach card while in work_b must be blocked!
        local card_ok_b, card_err_b = coach_ui.open_card(work_ep)
        A.falsy(card_ok_b, "coach card with cached L5 work answer must not reopen in another root")
        A.eq(card_err_b, "origin_root_switched")
        A.falsy(table.concat(coach_ui._get_card_lines(), "\n"):find(WORK_SECRET, 1, true), "coach card zero leak across roots")

        -- Stale follow-up [a], stale result [r], and stale diff preview [a] after switching to work_b -> ZERO requests, ZERO edits!
        vim.ui.input = function(_, cb)
          cb("Follow-up after root switch")
        end
        followup_cb()
        apply_cb()
        preview_apply_cb()
        A.eq(#ctx.http.http_calls, http_before_switch, "zero second HTTP request on stale follow-up after root switch")
        A.eq(vim.api.nvim_buf_get_lines(work_a_buf, 0, -1, false), work_orig_lines, "zero edits to work_a_buf after root switch")

        -- 3. SWITCH TO STUDY ROOT (study_buf): reopen cached work answers & docs cache MUST yield ZERO work text!
        vim.api.nvim_set_current_buf(study_buf)
        A.falsy(ai_tools.toggle_window(), "ai_tools reopen in study root blocked")
        A.falsy(mentor.toggle_window(), "mentor reopen in study root blocked")
        A.falsy(mentor.show_retrieved(), "mentor show_retrieved in study root blocked")
        local study_docs_origin = policy.capture_origin({ bufnr = study_buf })
        docs.show_lsp_first_docs("StreamWriter", "System.IO.StreamWriter", "local hover", 99, study_docs_origin)
        A.falsy(table.concat(docs.get_buffer_lines(), "\n"):find(WORK_SECRET, 1, true), "csharp-docs must NEVER leak cached work AI expansion into study root")
        close_all_floats()
        local card_ok_s = coach_ui.open_card(work_ep)
        A.falsy(card_ok_s, "work_a cached L5 card cannot reopen in study root")
        A.eq(#ctx.http.http_calls, http_before_switch, "zero HTTP requests after switching to study root")

        -- 4. SWITCH BACK TO work_a AND FLIP work_a TO STUDY MODE:
        --    Reopening work_ep in study mode clamps to L3 (zero WORK_SECRET) AND preserves monotone assistance!
        close_all_floats()
        vim.api.nvim_set_current_buf(work_a_buf)
        ladder.set_mode("study", { root = env.work_a })
        local card_ok_flip = coach_ui.open_card(work_ep)
        A.truthy(card_ok_flip, "card reopens on same root in study mode with permitted study level only")
        local flipped_card_txt = table.concat(coach_ui._get_card_lines(), "\n")
        A.falsy(flipped_card_txt:find(WORK_SECRET, 1, true), "reopening cached L5 card after flipping to study MUST hide WORK_SECRET")
        A.match(flipped_card_txt, "Level:%*%* `L3`", "reopened card clamped to permitted L3")
        A.eq(work_ep.assistance, "assisted", "monotone assistance preserved on study reopen")
        A.eq(work_ep.max_level_viewed, 5, "monotone max_level_viewed preserved on study reopen")
        A.falsy(flipped_card_txt:find("%[r%] Diff apply", 1, false), "study card must not expose [r] diff apply")

        -- Stale apply & follow-up after flipping work_a to study -> ZERO edits, ZERO second request!
        followup_cb()
        apply_cb()
        preview_apply_cb()
        A.eq(#ctx.http.http_calls, http_before_switch, "zero second request after flipping work_a to study")
        A.eq(vim.api.nvim_buf_get_lines(work_a_buf, 0, -1, false), work_orig_lines, "zero edits after flipping work_a to study")
      end)

      vim.api.nvim_buf_delete(work_a_buf, { force = true })
      vim.api.nvim_buf_delete(work_b_buf, { force = true })
      vim.api.nvim_buf_delete(study_buf, { force = true })
    end,
  },
}

return M
