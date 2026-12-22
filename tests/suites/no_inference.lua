-- tests/suites/no_inference.lua
-- P03 no_inference suite: verifies background inference (Laya / utils.system1) is retired
-- across save, answer, capture, staged review, manual intent picker, mentor-rag, and health.

local M = {}

local function write_file(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "wb"))
  fd:write(content)
  fd:close()
end

local function make_personal_root(ctx, name)
  local root = vim.fs.joinpath(ctx.storage.dirs.root, "no_inference_" .. name)
  vim.fn.mkdir(root, "p")
  return root
end

local function with_spies(ctx, fn)
  local ai = require("config.ai")
  local orig_call_ai = ai.call_ai
  local orig_new_timer = vim.uv.new_timer
  local orig_input = vim.ui.input
  local orig_select = vim.ui.select
  local orig_notify = vim.notify

  local spies = {
    ai_calls = {},
    system_calls = {},
    timer_starts = {},
    notifications = {},
  }

  ai.call_ai = function(opts)
    table.insert(spies.ai_calls, opts)
    if opts and opts.callback then
      opts.callback({ text = "stub response" }, nil)
    end
  end

  ctx.http.mock_system(function(call, on_exit)
    table.insert(spies.system_calls, call)
    if on_exit then
      on_exit({ code = 1, stdout = "", stderr = "mocked" })
    end
    return {
      wait = function()
        return { code = 1, stdout = "", stderr = "mocked" }
      end,
    }
  end)

  vim.uv.new_timer = function()
    local t = orig_new_timer()
    local orig_start = t.start
    return setmetatable({
      start = function(_, timeout, repeat_ms, cb)
        table.insert(spies.timer_starts, { timeout = timeout, repeat_ms = repeat_ms })
        return orig_start(t, timeout, repeat_ms, cb)
      end,
      stop = function()
        return t:stop()
      end,
      close = function()
        return t:close()
      end,
      is_closing = function()
        return t:is_closing()
      end,
    }, { __index = t })
  end

  vim.notify = function(msg, level, opts)
    table.insert(spies.notifications, { msg = msg, level = level, opts = opts })
  end

  local ok, err = pcall(fn, spies)

  ai.call_ai = orig_call_ai
  vim.uv.new_timer = orig_new_timer
  vim.ui.input = orig_input
  vim.ui.select = orig_select
  vim.notify = orig_notify
  ctx.http.reset()

  if not ok then
    error(err, 0)
  end
end

local function assert_no_inference_calls(A, spies, context)
  A.eq(package.loaded["utils.system1"], nil, context .. ": utils.system1 must not be loaded")
  A.eq(#spies.ai_calls, 0, context .. ": must make zero AI calls")
  for _, sc in ipairs(spies.system_calls) do
    local raw = tostring(sc.raw or "")
    A.falsy(raw:find("8720", 1, true), context .. ": must not hit Laya port 8720: " .. raw)
    A.falsy(raw:find("8787", 1, true), context .. ": must not hit Laya MLX port 8787: " .. raw)
    A.falsy(raw:find("/decide", 1, true), context .. ": must not call /decide: " .. raw)
    A.falsy(raw:find("/predict", 1, true), context .. ": must not call /predict: " .. raw)
    A.falsy(raw:lower():find("laya", 1, true), context .. ": must not reference laya in system call: " .. raw)
  end
end

M.tests = {
  {
    name = "retired_modules_and_files_absent",
    fn = function(ctx)
      local A = ctx.assert
      A.eq(
        vim.fn.filereadable(vim.fs.joinpath(ctx.root, "lua", "utils", "system1.lua")),
        0,
        "lua/utils/system1.lua must be deleted"
      )
      A.eq(
        vim.fn.filereadable(vim.fs.joinpath(ctx.root, "sidecar", "laya_server.py")),
        0,
        "sidecar/laya_server.py must be deleted"
      )
      local ok_s1 = pcall(require, "utils.system1")
      A.falsy(ok_s1, "require('utils.system1') must fail")

      local policy = require("coach.policy")
      A.eq(policy.authorize_classifier_request, nil, "policy.authorize_classifier_request must be removed")
      A.eq(policy.classify_classifier_destination, nil, "policy.classify_classifier_destination must be removed")

      local coach = require("coach")
      A.eq(coach.config.laya_url, nil, "coach.config.laya_url must be removed")
      A.eq(coach.config.tier2_debounce_ms, nil, "coach.config.tier2_debounce_ms must be removed")
      A.eq(coach.config.tier2_noise_gate, nil, "coach.config.tier2_noise_gate must be removed")

      local ladder = require("coach.ladder")
      A.eq(ladder.triage_finding_laya, nil, "ladder.triage_finding_laya must be removed")
      A.eq(ladder.suppress_episode, nil, "ladder.suppress_episode must be removed")
    end,
  },

  {
    name = "zero_inference_on_save",
    fn = function(ctx)
      local A = ctx.assert
      local policy = require("coach.policy")
      local ledger = require("coach.ledger")
      local coach = require("coach")
      local ladder = require("coach.ladder")

      policy.reset()
      local root = make_personal_root(ctx, "save")
      policy.set_personal_roots({ root })
      local data_dir = ctx.storage.path("no_inf_save_data")
      ledger.set_path(vim.fs.joinpath(data_dir, "events.jsonl"))

      local file = vim.fs.joinpath(root, "Export.cs")
      local code = table.concat({
        "using System.IO;",
        "class Export {",
        "  void Run() {",
        "    var writer = new StreamWriter(\"out.txt\");",
        "    writer.WriteLine(\"hi\");",
        "  }",
        "}",
      }, "\n")
      write_file(file, code)

      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, file)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(code, "\n"))
      vim.bo[buf].filetype = "cs"

      -- Keep coach setup safe in test runner (set debounce short via config copy).
      local orig_debounce = coach.config.debounce_ms
      coach.config.debounce_ms = 20

      with_spies(ctx, function(spies)
        coach.setup({ tutor_url = "http://127.0.0.1:19999" })
        ladder.set_mode("work")

        -- Direct scan_buffer (must not schedule any Laya/tier2 debounce timer >= 800ms)
        local episodes = coach.scan_buffer(buf, { hunk_scoped = false })
        A.truthy(type(episodes) == "table", "scan_buffer returns episode table")
        for _, ts in ipairs(spies.timer_starts) do
          A.falsy(ts.timeout >= 800, "scan_buffer must not schedule a tier2 Laya timer (got " .. tostring(ts.timeout) .. "ms)")
        end

        local before_save = #spies.timer_starts
        -- Simulated save (BufWritePost) — only the 20ms scan debounce timer should fire, never a tier2 timer
        vim.api.nvim_exec_autocmds("BufWritePost", { buffer = buf })
        ctx.wait_until(function()
          return #spies.timer_starts > before_save
        end, 200)
        -- Wait briefly to verify no delayed tier2 timer is scheduled
        ctx.wait_until(function()
          return false
        end, 120)

        for _, ts in ipairs(spies.timer_starts) do
          A.falsy(ts.timeout >= 800, "BufWritePost must not schedule a tier2 Laya timer (got " .. tostring(ts.timeout) .. "ms)")
        end
        A.eq(#ctx.http.http_calls, 0, "save must trigger zero HTTP calls")
        assert_no_inference_calls(A, spies, "save")
      end)

      coach.config.debounce_ms = orig_debounce
      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "zero_inference_on_answer",
    fn = function(ctx)
      local A = ctx.assert
      local policy = require("coach.policy")
      local ledger = require("coach.ledger")
      local ladder = require("coach.ladder")
      local ui = require("coach.ui")

      policy.reset()
      local root = make_personal_root(ctx, "answer")
      policy.set_personal_roots({ root })
      local data_dir = ctx.storage.path("no_inf_answer_data")
      ledger.set_path(vim.fs.joinpath(data_dir, "events.jsonl"))

      local ep = {
        id = "ep-no-inf-1",
        rule_id = "CA2000",
        habit_category = "disposal",
        level = 1,
        max_level_viewed = 1,
        mode = "study",
        project_root = root,
        lnum = 3,
      }

      with_spies(ctx, function(spies)
        local graded = nil
        ladder.grade_explanation(ep, "because Dispose releases the unmanaged file handle", function(res)
          graded = res
        end)
        A.truthy(graded ~= nil, "grade_explanation must invoke callback synchronously")
        A.eq(graded.source, "offline", "grade_explanation must stay offline")
        A.eq(graded.verdict, nil, "grade_explanation must not classify answers")
        A.truthy(type(graded.rubric) == "string" and graded.rubric ~= "", "rubric must be returned")
        assert_no_inference_calls(A, spies, "grade_explanation")

        -- Also test the card [a] keymap path end-to-end
        local select_prompt = nil
        vim.ui.input = function(_, cb)
          cb("using ensures Dispose runs even on throw")
        end
        vim.ui.select = function(items, opts, cb)
          select_prompt = opts and opts.prompt or ""
          cb(items[1])
        end

        ui.open_card(ep)
        local card_buf = vim.api.nvim_get_current_buf()
        local maps = vim.api.nvim_buf_get_keymap(card_buf, "n")
        local a_map = nil
        for _, m in ipairs(maps) do
          if m.lhs == "a" then
            a_map = m
            break
          end
        end
        A.truthy(a_map and type(a_map.callback) == "function", "card must bind [a] answer keymap")
        a_map.callback()

        A.match(select_prompt, "Canonical mechanism:", "card [a] must go straight to rubric self-grade")
        A.eq(ep.self_explained, true, "self-grade yes must mark episode self_explained")
        A.eq(#ctx.http.http_calls, 0, "answer must trigger zero HTTP calls")
        A.eq(#spies.timer_starts, 0, "answer must start zero timers")
        assert_no_inference_calls(A, spies, "card [a] answer")

        pcall(vim.cmd, "close")
      end)
    end,
  },

  {
    name = "zero_inference_on_capture",
    fn = function(ctx)
      local A = ctx.assert
      local policy = require("coach.policy")
      local capture = require("coach.capture")

      policy.reset()
      local root = make_personal_root(ctx, "capture")
      policy.set_personal_roots({ root })
      local data_dir = ctx.storage.path("no_inf_capture_data")
      capture.set_inbox_path(vim.fs.joinpath(data_dir, "concept_inbox.jsonl"))

      local file = vim.fs.joinpath(root, "Svc.cs")
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, file)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "IDisposable d;" })
      vim.bo[buf].filetype = "cs"

      with_spies(ctx, function(spies)
        local entry, err = capture.capture_symbol("IDisposable", { bufnr = buf, silent = true })
        A.eq(err, nil, "capture_symbol should succeed on personal root")
        A.truthy(entry ~= nil, "capture entry returned")
        A.eq(#ctx.http.http_calls, 0, "capture must trigger zero HTTP calls")
        A.eq(#spies.timer_starts, 0, "capture must start zero timers")
        assert_no_inference_calls(A, spies, "capture")
      end)

      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "zero_inference_on_staged_review",
    fn = function(ctx)
      local A = ctx.assert
      local policy = require("coach.policy")
      local ledger = require("coach.ledger")
      local diff_coach = require("coach.diff_coach")

      policy.reset()
      local root = make_personal_root(ctx, "staged")
      policy.set_personal_roots({ root })
      local data_dir = ctx.storage.path("no_inf_staged_data")
      ledger.set_path(vim.fs.joinpath(data_dir, "events.jsonl"))
      diff_coach.set_pending_queue_path(vim.fs.joinpath(data_dir, "pending_diff_reviews.jsonl"))

      local small_diff = table.concat({
        "diff --git a/Order.cs b/Order.cs",
        "index 1111111..2222222 100644",
        "--- a/Order.cs",
        "+++ b/Order.cs",
        "@@ -1,1 +1,6 @@",
        " class Order {",
        "+  int a = 1;",
        "+  int b = 2;",
        "+  int c = 3;",
        "+  int d = 4;",
        "+  int e = a + b + c + d;",
        " }",
      }, "\n")

      local large_lines = {
        "diff --git a/Batch.cs b/Batch.cs",
        "index 1111111..3333333 100644",
        "--- a/Batch.cs",
        "+++ b/Batch.cs",
        "@@ -1,1 +1,15 @@",
        " class Batch {",
      }
      for i = 1, 14 do
        table.insert(large_lines, string.format("+  int v%d = %d;", i, i))
      end
      table.insert(large_lines, " }")
      local large_diff = table.concat(large_lines, "\n")

      with_spies(ctx, function(spies)
        local hunks_small = diff_coach.parse_unified_diff(small_diff)
        local _, amb_small = diff_coach.scan_hunks(hunks_small)
        A.eq(#amb_small, 1, "small non-trivial hunk classified as ambiguous")

        local kept_small = nil
        diff_coach.triage_hunks(amb_small, function(res)
          kept_small = res
        end)
        A.truthy(kept_small ~= nil, "triage_hunks must call callback synchronously")
        A.eq(#kept_small, 0, "small heuristic hunk should be skipped")
        A.eq(amb_small[1].triage.source, "heuristic", "triage source must be heuristic")
        A.eq(amb_small[1].triage.decision, "skip", "small hunk decision must be skip")

        local hunks_large = diff_coach.parse_unified_diff(large_diff)
        local _, amb_large = diff_coach.scan_hunks(hunks_large)
        local kept_large = nil
        diff_coach.triage_hunks(amb_large, function(res)
          kept_large = res
        end)
        A.eq(#kept_large, 1, "large heuristic hunk should be kept for review")
        A.eq(amb_large[1].triage.source, "heuristic", "large hunk triage source must be heuristic")
        A.eq(amb_large[1].triage.decision, "review", "large hunk decision must be review")

        -- End-to-end review_staged with mocked git commands ONLY
        local git_cmds = {}
        ctx.http.mock_system(function(call, on_exit)
          table.insert(spies.system_calls, call)
          table.insert(git_cmds, call.cmd[1])
          if call.raw:find("rev%-parse") then
            on_exit({ code = 0, stdout = root .. "\n", stderr = "" })
          else
            on_exit({ code = 0, stdout = large_diff, stderr = "" })
          end
          return { wait = function() return { code = 0 } end }
        end)

        local done = false
        local reviewed = nil
        diff_coach.review_staged({
          cwd = root,
          on_done = function(h, err)
            A.eq(err, nil, "review_staged should succeed")
            reviewed = h
            done = true
          end,
        })
        A.truthy(ctx.wait_until(function() return done end, 500), "review_staged callback completed")
        A.eq(#reviewed, 1, "review_staged should return 1 heuristic hunk")
        for _, bin in ipairs(git_cmds) do
          A.eq(bin, "git", "review_staged must only spawn git, not inference tools")
        end
        A.eq(#ctx.http.http_calls, 0, "staged review must trigger zero HTTP calls")
        A.eq(#spies.timer_starts, 0, "staged review must start zero timers")
        assert_no_inference_calls(A, spies, "staged review")

        pcall(vim.cmd, "close")
      end)
    end,
  },

  {
    name = "manual_intent_picker_preserves_typed_prompt",
    fn = function(ctx)
      local A = ctx.assert
      local ai_tools = require("ai-tools")
      local orig_ask = ai_tools.ask
      local orig_send = ai_tools.send_request

      local captured_ask = nil
      local captured_send = nil
      local captured_choices = nil

      ai_tools.ask = function(intent, opts)
        captured_ask = { intent = intent, opts = opts }
      end
      ai_tools.send_request = function(opts)
        captured_send = opts
      end

      with_spies(ctx, function(spies)
        vim.ui.input = function(_, cb)
          cb("make this method thread-safe")
        end
        vim.ui.select = function(items, opts, cb)
          captured_choices = { items = items, prompt = opts and opts.prompt }
          cb("refactor")
        end

        ai_tools.ask_smart()
        A.eq(
          captured_choices and captured_choices.items,
          { "explain", "test", "refactor", "docstring", "question" },
          "manual intent picker must present all five intents"
        )
        A.eq(captured_ask and captured_ask.intent, "refactor", "chosen intent forwarded")
        A.eq(
          captured_ask and captured_ask.opts and captured_ask.opts.user_prompt,
          "make this method thread-safe",
          "typed prompt must be preserved for code intents"
        )

        -- Question intent routes to send_request with typed prompt intact
        vim.ui.select = function(_, _, cb)
          cb("question")
        end
        ai_tools.ask_smart()
        A.eq(
          captured_send and captured_send.prompt,
          "make this method thread-safe",
          "typed prompt must be preserved for question intent"
        )
        A.eq(#ctx.http.http_calls, 0, "intent picker must trigger zero HTTP calls")
        assert_no_inference_calls(A, spies, "manual intent picker")
      end)

      ai_tools.ask = orig_ask
      ai_tools.send_request = orig_send
    end,
  },

  {
    name = "mentor_rag_tfidf_only_no_rerank_or_triage",
    fn = function(ctx)
      local A = ctx.assert
      local policy = require("coach.policy")
      policy.reset()
      local root = make_personal_root(ctx, "mentor")
      policy.set_personal_roots({ root })
      local orig_key = vim.env.OPENROUTER_API_KEY
      vim.env.OPENROUTER_API_KEY = "sk-or-noinf-mentor"

      -- Write a minimal synthetic TF-IDF index into isolated stdpath("data").
      local idx_path = vim.fs.joinpath(vim.fn.stdpath("data"), "mentor-rag-index.json")
      local synthetic_index = {
        vocab = { disposable = 1, stream = 2, cleanup = 3, mutex = 4 },
        df = { disposable = 1, stream = 1, cleanup = 1, mutex = 1 },
        n = 2,
        chunks = {
          { text = "disposable stream cleanup releases file handles", source = "guide-dispose.md" },
          { text = "mutex synchronization protects shared state", source = "guide-sync.md" },
        },
        vectors = {
          { 0.577, 0.577, 0.577, 0 },
          { 0, 0, 0, 1 },
        },
      }
      write_file(idx_path, vim.json.encode(synthetic_index))

      -- Reload mentor-rag so it picks up the synthetic index cleanly.
      package.loaded["mentor-rag"] = nil
      local mentor = require("mentor-rag")

      local file = vim.fs.joinpath(root, "MentorTarget.txt")
      write_file(file, "class MentorTarget { void Run() {} }\n")
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, file)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "class MentorTarget { void Run() {} }" })
      vim.api.nvim_set_current_buf(buf)
      local ns = vim.api.nvim_create_namespace("NoInfMentorTest")
      vim.diagnostic.set(ns, buf, {
        { lnum = 0, col = 0, message = "CS0108 hides inherited member", severity = vim.diagnostic.severity.WARN },
        { lnum = 4, col = 0, message = "CA2000 dispose object before losing scope", severity = vim.diagnostic.severity.WARN },
      })

      with_spies(ctx, function(spies)
        vim.ui.input = function(_, cb)
          cb("disposable stream cleanup")
        end
        mentor.ask_question()
        A.eq(#spies.ai_calls, 1, "mentor ask_question sends single LLM request")
        A.match(spies.ai_calls[1].prompt, "guide%-dispose%.md", "TF-IDF chunk retrieved without Laya rerank")
        A.eq(package.loaded["utils.system1"], nil, "mentor ask_question must not load utils.system1")

        pcall(vim.cmd, "close")
        vim.api.nvim_set_current_buf(buf)
        mentor.explain_diagnostics()
        A.eq(#spies.ai_calls, 2, "mentor explain_diagnostics sends single LLM request")
        A.match(spies.ai_calls[2].prompt, "CA2000", "diagnostics forwarded intact")
        A.eq(package.loaded["utils.system1"], nil, "mentor explain_diagnostics must not load utils.system1")
        A.eq(#spies.system_calls, 0, "mentor must make zero system calls")
        A.eq(#ctx.http.http_calls, 0, "mentor must make zero HTTP calls")
        A.eq(#spies.timer_starts, 0, "mentor must start zero timers")
      end)

      vim.env.OPENROUTER_API_KEY = orig_key
      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "health_check_no_laya_probe",
    fn = function(ctx)
      local A = ctx.assert
      local orig_health = vim.health
      local orig_plane = vim.env.COACH_PLANE_MODE
      local orig_no_dl = vim.env.NVIM_NO_DOWNLOAD
      vim.env.COACH_PLANE_MODE = nil
      vim.env.NVIM_NO_DOWNLOAD = nil

      local messages = {}
      vim.health = {
        start = function(m) table.insert(messages, "START:" .. tostring(m)) end,
        ok = function(m) table.insert(messages, "OK:" .. tostring(m)) end,
        info = function(m) table.insert(messages, "INFO:" .. tostring(m)) end,
        warn = function(m) table.insert(messages, "WARN:" .. tostring(m)) end,
        error = function(m) table.insert(messages, "ERROR:" .. tostring(m)) end,
      }

      with_spies(ctx, function(spies)
        local coach_health = require("coach.health")
        coach_health.check()
        assert_no_inference_calls(A, spies, "health.check")

        local joined = table.concat(messages, "\n")
        A.match(joined, "retired %(P03%)", "health output should note Laya is retired")
      end)

      vim.health = orig_health
      vim.env.COACH_PLANE_MODE = orig_plane
      vim.env.NVIM_NO_DOWNLOAD = orig_no_dl
    end,
  },
}

return M
