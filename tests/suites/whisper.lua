-- tests/suites/whisper.lua
-- P07 whisper suite: verifies quiet, bounded save path, zero feedback/regex linting,
-- strict eligibility (no Git, clean, untracked, deletion, stale, generated, changed line
-- beside legacy warning), zero toast/focus/repeated publication/model request, suppression
-- (4th save, insert/replace/visual/cmdline/terminal, DAP, quiet), two buffers, cooldown
-- boundaries, all dismissal scopes (without writing into project roots), and gj/gk.

local M = {}

local function write_file(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "wb"))
  fd:write(content)
  fd:close()
end

local function make_buf(path, lines, ft)
  write_file(path, table.concat(lines, "\n") .. "\n")
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, path)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].filetype = ft or "cs"
  vim.bo[buf].buftype = ""
  return buf
end

local function reset_all(ctx, name)
  local policy = require("coach.policy")
  local ledger = require("coach.ledger")
  local ladder = require("coach.ladder")
  local ui = require("coach.ui")
  local coach = require("coach")

  coach._cancel_all_timers()
  policy.reset()
  ladder.reset_state_for_tests()
  ladder.set_clock(function()
    return ctx.clock.now()
  end)
  ui._reset_ui_state_for_tests()

  local root = vim.fs.joinpath(ctx.storage.dirs.root, "whisper_" .. name)
  vim.fn.mkdir(root, "p")
  local data_dir = vim.fs.joinpath(ctx.storage.dirs.data, "coach")
  vim.fn.mkdir(data_dir, "p")
  ledger.set_path(vim.fs.joinpath(data_dir, "events_" .. name .. ".jsonl"))
  policy.set_personal_roots({ root })
  return {
    root = root,
    data_dir = data_dir,
    policy = policy,
    ledger = ledger,
    ladder = ladder,
    ui = ui,
    coach = coach,
  }
end

local function with_spies(ctx, fn)
  local ai = require("config.ai")
  local orig_call_ai = ai.call_ai
  local orig_notify = vim.notify
  local orig_diag_set = vim.diagnostic.set
  local orig_diag_reset = vim.diagnostic.reset
  local orig_dap = package.loaded.dap

  local spies = {
    ai_calls = {},
    notifications = {},
    diag_sets = {},
    diag_resets = {},
    system_calls = {},
  }

  ai.call_ai = function(opts)
    table.insert(spies.ai_calls, opts)
    error("Save path must never invoke AI/model calls")
  end

  vim.notify = function(msg, level, opts)
    table.insert(spies.notifications, { msg = msg, level = level, opts = opts })
  end

  vim.diagnostic.set = function(ns, bufnr, diags, opts)
    table.insert(spies.diag_sets, { ns = ns, bufnr = bufnr, diags = vim.deepcopy(diags), opts = opts })
    return orig_diag_set(ns, bufnr, diags, opts)
  end

  vim.diagnostic.reset = function(ns, bufnr)
    table.insert(spies.diag_resets, { ns = ns, bufnr = bufnr })
    return orig_diag_reset(ns, bufnr)
  end

  local ok, err = pcall(fn, spies)

  ai.call_ai = orig_call_ai
  vim.notify = orig_notify
  vim.diagnostic.set = orig_diag_set
  vim.diagnostic.reset = orig_diag_reset
  package.loaded.dap = orig_dap
  ctx.http.reset()

  if not ok then
    error(err, 0)
  end
end

local function run_save_scan_sync(ctx, coach, buf, opts)
  local done = false
  local out_eps, out_reason
  coach.save_scan(buf, opts or {}, function(eps, reason)
    out_eps = eps
    out_reason = reason
    done = true
  end)
  ctx.wait_until(function()
    return done
  end, 500)
  assert(done, "save_scan callback did not complete")
  return out_eps, out_reason
end

M.tests = {
  {
    name = "no_feedback_autocmd_and_regex_linting_removed",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_all(ctx, "no_feedback_regex")
      local detectors = require("coach.detectors")

      env.coach.setup({ tutor_url = "http://127.0.0.1:19999" })

      -- 1. Zero DiagnosticChanged or TextChanged autocmds in CoachCore.
      local aus = vim.api.nvim_get_autocmds({ group = "CoachCore" })
      for _, au in ipairs(aus) do
        A.neq(au.event, "DiagnosticChanged", "DiagnosticChanged trigger must be removed (0.10.4 feedback loop)")
        A.neq(au.event, "TextChanged", "TextChanged scan trigger must not exist")
        A.neq(au.event, "TextChangedI", "TextChangedI scan trigger must not exist")
      end

      -- 2. Regex-as-analyzer linting removed completely.
      local code = table.concat({
        "using System.IO;",
        "class Export {",
        "  async void Bad() {",
        "    var w = new StreamWriter(\"out.txt\");",
        "    var x = Task.FromResult(1).Result;",
        "    try { } catch (Exception ex) { throw ex; }",
        "    try { } catch { }",
        "  }",
        "}",
      }, "\n")
      A.eq(detectors.scan_text(code), {}, "scan_text must not perform regex linting")

      local buf = make_buf(vim.fs.joinpath(env.root, "Regex.cs"), vim.split(code, "\n"))
      A.eq(detectors.scan_buffer(buf, { hunk_scoped = false }), {}, "manual scan without analyzer diags yields zero regex findings")
      A.eq(detectors.scan_buffer(buf, { hunk_scoped = true }), {}, "scoped scan with missing ranges fails closed")
      A.eq(detectors.scan_buffer(buf, { hunk_scoped = true, eligible_ranges = {} }), {}, "scoped scan with empty ranges fails closed")

      -- 3. Explicit hunk_scoped = false bug fixed in coach.scan_buffer.
      local roslyn_ns = vim.api.nvim_create_namespace("test_roslyn_explicit")
      vim.diagnostic.set(roslyn_ns, buf, {
        {
          lnum = 3,
          col = 4,
          end_lnum = 3,
          end_col = 20,
          severity = vim.diagnostic.severity.WARN,
          source = "roslyn",
          code = "CA2200", -- manual-only rule
          message = "Rethrow preserves stack",
        },
      })
      local orig_hunk_scoped = env.coach.config.hunk_scoped
      env.coach.config.hunk_scoped = true
      local eps_manual = env.coach.scan_buffer(buf, {
        hunk_scoped = false,
        project_root = env.root,
        now = ctx.clock.now(),
      })
      env.coach.config.hunk_scoped = orig_hunk_scoped
      A.eq(#eps_manual, 1, "explicit hunk_scoped=false must not be swallowed by Lua and/or")
      A.eq(eps_manual[1].rule_id, "CA2200", "manual scan can see non-automatic catalog code CA2200")

      -- 4. Automatic save allowlist rejects IDE0063 and non-automatic codes (CA2200, CA1849).
      vim.diagnostic.set(roslyn_ns, buf, {
        { lnum = 3, col = 0, severity = vim.diagnostic.severity.INFO, source = "roslyn", code = "IDE0063", message = "Use simple using" },
        { lnum = 3, col = 0, severity = vim.diagnostic.severity.WARN, source = "roslyn", code = "CA2200", message = "Rethrow" },
        { lnum = 3, col = 0, severity = vim.diagnostic.severity.WARN, source = "roslyn", code = "CA1849", message = "Sync over async" },
        { lnum = 3, col = 0, severity = vim.diagnostic.severity.WARN, source = "random_plugin", code = "CA2000", message = "Unattributed" },
      })
      local auto_findings = detectors.scan_eligible(buf, { { start_l = 3, end_l = 3 } }, {
        coach_ns = env.ui.ns,
        automatic = true,
      })
      A.eq(#auto_findings, 0, "IDE0063, CA2200, CA1849, and unattributed diagnostics must not surface automatically")

      -- CS0114 is allowed automatically and preserves original_code distinct from rule_id.
      vim.diagnostic.set(roslyn_ns, buf, {
        { lnum = 3, col = 2, severity = vim.diagnostic.severity.WARN, source = "roslyn", code = "CS0114", message = "Hides inherited member" },
      })
      local cs0114_findings = detectors.scan_eligible(buf, { { start_l = 3, end_l = 3 } }, {
        coach_ns = env.ui.ns,
        automatic = true,
      })
      A.eq(#cs0114_findings, 1, "CS0114 must be eligible on automatic save")
      A.eq(cs0114_findings[1].original_code, "CS0114", "original analyzer code preserved")
      A.eq(cs0114_findings[1].rule_id, "CS0108", "rule/concept ID mapped separately")

      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "eligibility_no_git_clean_untracked_deletion_stale_generated_and_changed_beside_legacy",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_all(ctx, "eligibility")
      local detectors = require("coach.detectors")
      local roslyn_ns = vim.api.nvim_create_namespace("test_roslyn_elig")

      local lines = {
        "using System.IO;",
        "class Report {",
        "  void Old() {",
        "    var oldWriter = new StreamWriter(\"a.txt\");", -- line 3 (0-indexed): legacy warning
        "    var adj = 1;", -- line 4: adjacent to changed line (zero padding check!)
        "    var newWriter = new StreamWriter(\"b.txt\");", -- line 5: changed eligible line
        "    var after = 2;", -- line 6: adjacent below changed line
        "  }",
        "}",
      }
      local buf = make_buf(vim.fs.joinpath(env.root, "Report.cs"), lines)
      local win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(win, buf)

      -- Legacy warning on line 3, adjacent warning on line 4, eligible warning on line 5, adjacent on line 6.
      vim.diagnostic.set(roslyn_ns, buf, {
        { lnum = 3, col = 4, severity = vim.diagnostic.severity.WARN, source = "roslyn", code = "CA2000", message = "Legacy" },
        { lnum = 4, col = 4, severity = vim.diagnostic.severity.WARN, source = "roslyn", code = "CA1001", message = "Adjacent above" },
        { lnum = 5, col = 4, severity = vim.diagnostic.severity.WARN, source = "roslyn", code = "CA2000", message = "Changed line" },
        { lnum = 6, col = 4, severity = vim.diagnostic.severity.WARN, source = "roslyn", code = "CS0108", message = "Adjacent below" },
      })

      with_spies(ctx, function(spies)
        -- Helper to verify literal pathspec argv on every git call.
        local function mock_git(stdout, code, stderr, on_call)
          ctx.http.mock_system(function(call, on_exit)
            table.insert(spies.system_calls, call)
            A.eq(call.cmd[1], "git", "must invoke git argv")
            A.truthy(vim.tbl_contains(call.cmd, "--unified=0"), "must pass --unified=0")
            A.truthy(vim.tbl_contains(call.cmd, "--no-ext-diff"), "must pass --no-ext-diff")
            A.truthy(vim.tbl_contains(call.cmd, "--no-textconv"), "must pass --no-textconv")
            A.truthy(vim.tbl_contains(call.cmd, ":(literal)Report.cs"), "must use literal pathspec")
            if on_call then
              on_call()
            end
            if on_exit then
              on_exit({ code = code or 0, stdout = stdout or "", stderr = stderr or "" })
            end
            return {}
          end)
        end

        -- 1. No Git
        mock_git("", 128, "fatal: not a git repository")
        local eps, reason = run_save_scan_sync(ctx, env.coach, buf, { root = env.root, now = ctx.clock.now() })
        A.eq(#eps, 0, "no Git must surface zero episodes")
        A.eq(reason, "no_git", "no Git reason reported")

        -- 2. Clean file
        mock_git("", 0, "")
        eps, reason = run_save_scan_sync(ctx, env.coach, buf, { root = env.root, now = ctx.clock.now() })
        A.eq(#eps, 0, "clean file must surface zero episodes")
        A.eq(reason, "clean_or_untracked", "clean reason reported")

        -- 3. Untracked file (git diff against index returns empty)
        mock_git("", 0, "")
        eps, reason = run_save_scan_sync(ctx, env.coach, buf, { root = env.root, now = ctx.clock.now() })
        A.eq(#eps, 0, "untracked file must surface zero episodes")

        -- 4. Deletion-only hunk (+5,0)
        mock_git("@@ -4,3 +5,0 @@\n-removed1\n-removed2\n-removed3\n", 0, "")
        eps, reason = run_save_scan_sync(ctx, env.coach, buf, { root = env.root, now = ctx.clock.now() })
        A.eq(#eps, 0, "deletion-only hunk must surface zero episodes")
        A.eq(reason, "deletion_only", "deletion_only reason reported")

        -- 5. Stale result (changedtick bumped during async git diff)
        mock_git("@@ -6,0 +6,1 @@\n+var newWriter = new StreamWriter(\"b.txt\");\n", 0, "", function()
          vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "using System.IO; // edited" })
        end)
        eps, reason = run_save_scan_sync(ctx, env.coach, buf, { root = env.root, now = ctx.clock.now() })
        A.eq(#eps, 0, "stale save result must surface zero episodes")
        A.eq(reason, "stale", "stale reason reported")

        -- 6. Generated files (suffix, /obj/, /bin/, AssemblyInfo, <auto-generated> header)
        A.truthy(detectors.is_generated_path("Models/Order.g.cs"), ".g.cs is generated")
        A.truthy(detectors.is_generated_path("Models/Order.Designer.cs"), ".Designer.cs is generated")
        A.truthy(detectors.is_generated_path("src/obj/Debug/Foo.cs"), "/obj/ is generated")
        A.truthy(detectors.is_generated_path("src/bin/Release/Foo.cs"), "/bin/ is generated")
        A.truthy(detectors.is_generated_path("Properties/AssemblyInfo.cs"), "AssemblyInfo.cs is generated")

        local gen_buf = make_buf(vim.fs.joinpath(env.root, "HeaderGen.cs"), {
          "// <auto-generated/>",
          "class Gen { }",
        })
        local git_calls_before = #spies.system_calls
        eps, reason = run_save_scan_sync(ctx, env.coach, gen_buf, { root = env.root, now = ctx.clock.now() })
        A.eq(#eps, 0, "generated buffer must surface zero episodes")
        A.eq(reason, "generated_file", "generated_file reason reported")
        A.eq(#spies.system_calls, git_calls_before, "generated buffer must be rejected BEFORE git diff")
        vim.api.nvim_buf_delete(gen_buf, { force = true })

        -- 7. One changed line (line 6, 1-indexed == lnum 5 0-indexed) beside legacy warning (lnum 3)
        --    and adjacent warnings (lnum 4 and lnum 6). ONLY lnum 5 can surface!
        mock_git("@@ -6,1 +6,1 @@\n-old\n+var newWriter = new StreamWriter(\"b.txt\");\n", 0, "")
        local prev_win = vim.api.nvim_get_current_win()
        local prev_buf = vim.api.nvim_get_current_buf()
        local http_before_save = #ctx.http.http_calls
        eps, reason = run_save_scan_sync(ctx, env.coach, buf, { root = env.root, now = ctx.clock.now() })
        A.eq(reason, nil, "eligible changed line should succeed")
        A.eq(#eps, 1, "exactly ONE eligible line must surface")
        A.eq(eps[1].lnum, 5, "ONLY the changed line (lnum 5) can surface, never legacy/adjacent lines")
        A.eq(eps[1].rule_id, "CA2000", "changed line CA2000 surfaced")

        -- Assert no toast, no focus change, no card open, no model request, no HTTP!
        A.eq(#spies.notifications, 0, "save must emit zero toasts")
        A.eq(vim.api.nvim_get_current_win(), prev_win, "save must not change window focus")
        A.eq(vim.api.nvim_get_current_buf(), prev_buf, "save must not change current buffer")
        A.eq(env.ui._is_card_open(), false, "save must not open card")
        A.eq(#spies.ai_calls, 0, "save must make zero AI/model calls")
        A.eq(#ctx.http.http_calls, http_before_save, "save must make zero HTTP calls")

        -- Assert repeated publication is suppressed (no duplicate set/reset).
        local sets_after_first = #spies.diag_sets
        local resets_after_first = #spies.diag_resets
        local changed = env.ui.publish_hints(buf, eps, { now = ctx.clock.now() })
        A.eq(changed, false, "re-publishing identical episodes must be a no-op")
        A.eq(#spies.diag_sets, sets_after_first, "no repeated vim.diagnostic.set")
        A.eq(#spies.diag_resets, resets_after_first, "no repeated vim.diagnostic.reset")
        A.eq(env.ui._get_badge_count(buf), 1, "native diagnostic line prefers badge only")
      end)

      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "neutral_l0_hint_no_leak_and_gj_gk_skip_hints",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_all(ctx, "neutral_and_gjgk")

      local buf = make_buf(vim.fs.joinpath(env.root, "Neutral.cs"), {
        "class A {}",
        "class B {}",
        "class C {}",
        "class D {}",
        "class E {}",
      })
      local ep = env.ladder.new_episode({
        rule_id = "CA2000",
        bufnr = buf,
        lnum = 1,
        has_native_diag = false,
        blind_spot_match = true,
      })

      with_spies(ctx, function(spies)
        local published = env.ui.publish_hints(buf, { ep }, { now = ctx.clock.now() })
        A.eq(published, true, "first publication returns true")
        A.eq(#spies.diag_sets, 1, "one vim.diagnostic.set call")
        local d = spies.diag_sets[1].diags[1]
        A.eq(d.severity, vim.diagnostic.severity.HINT, "coach diagnostic is HINT severity only")
        A.falsy(d.message:find("CA2000", 1, true), "L0 text must not leak rule code")
        A.falsy(d.message:find("★", 1, true), "L0 text must not leak blind-spot star")
        A.falsy(d.message:lower():find("dispose", 1, true), "L0 text must not leak topic/title")
        A.eq(d.code, "coach_hint", "L0 diagnostic code is neutral")

        -- Identical re-publish must not call set again.
        local published2 = env.ui.publish_hints(buf, { ep }, { now = ctx.clock.now() })
        A.eq(published2, false, "identical publish_hints is a no-op")
        A.eq(#spies.diag_sets, 1, "no repeated vim.diagnostic.set")
      end)

      -- Verify config/keymaps.lua configures gj/gk to stay on warnings and errors only.
      local km_src = table.concat(vim.fn.readfile(vim.fs.joinpath(ctx.root, "lua", "config", "keymaps.lua")), "\n")
      A.match(km_src, "goto_next%(%{%s*severity%s*=%s*{%s*min%s*=%s*vim%.diagnostic%.severity%.WARN%s*}%s*%}%)", "gj must filter to WARN+")
      A.match(km_src, "goto_prev%(%{%s*severity%s*=%s*{%s*min%s*=%s*vim%.diagnostic%.severity%.WARN%s*}%s*%}%)", "gk must filter to WARN+")

      -- Also verify Neovim 0.10.4 goto_next with min=WARN skips HINT and visits WARN/ERROR.
      local warn_ns = vim.api.nvim_create_namespace("test_warn_gj")
      vim.diagnostic.set(warn_ns, buf, {
        { lnum = 3, col = 0, severity = vim.diagnostic.severity.WARN, message = "Warning" },
      })
      local win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(win, buf)
      vim.api.nvim_win_set_cursor(win, { 1, 0 })
      local next_d = vim.diagnostic.get_next({ severity = { min = vim.diagnostic.severity.WARN } })
      A.truthy(next_d ~= nil, "next WARN diagnostic found")
      A.eq(next_d.lnum, 3, "min=WARN skips HINT on lnum 1 and lands on WARN on lnum 3")

      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "suppression_fourth_save_insert_dap_quiet_and_two_buffers",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_all(ctx, "suppression")
      local ladder = env.ladder
      local t0 = ctx.clock.now()

      local buf_a = make_buf(vim.fs.joinpath(env.root, "BufA.cs"), { "class BufA {}" })
      local buf_b = make_buf(vim.fs.joinpath(env.root, "BufB.cs"), { "class BufB {}" })

      -- 1. Fourth save in 30s suppresses BufA, NOT BufB.
      A.eq(ladder.record_save(buf_a, t0), 1, "save 1")
      A.eq(ladder.is_thrashing(buf_a, t0), false, "not thrashing on save 1")
      A.eq(ladder.record_save(buf_a, t0 + 5), 2, "save 2")
      A.eq(ladder.is_thrashing(buf_a, t0 + 5), false, "not thrashing on save 2")
      A.eq(ladder.record_save(buf_a, t0 + 10), 3, "save 3")
      A.eq(ladder.is_thrashing(buf_a, t0 + 10), false, "not thrashing on save 3")
      A.eq(ladder.record_save(buf_a, t0 + 15), 4, "save 4")
      local sup, reason = ladder.should_suppress_environment(buf_a, t0 + 15)
      A.eq(sup, true, "4th save in 30s suppresses BufA")
      A.eq(reason, "rapid_thrash", "reason is rapid_thrash")

      local sup_b = ladder.should_suppress_environment(buf_b, t0 + 15)
      A.eq(sup_b, false, "BufB must NOT be suppressed by BufA thrash")

      -- After 30s window passes, BufA is no longer thrashing (and nothing was replayed).
      A.eq(ladder.is_thrashing(buf_a, t0 + 46), false, "thrash clears after window without replay")

      -- 2. Editing modes: insert, replace, visual, visual-line, visual-block, cmdline, terminal.
      for _, mode in ipairs({ "i", "ic", "R", "v", "V", "\22", "c", "t" }) do
        local ms, mr = ladder.should_suppress_environment(buf_b, t0, { mode_override = mode })
        A.eq(ms, true, "mode " .. vim.inspect(mode) .. " must suppress")
        A.eq(mr, "active_editing_mode", "reason is active_editing_mode")
      end

      -- Terminal buftype suppresses even in normal mode (use real Neovim terminal buffer).
      local term_buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_open_term(term_buf, {})
      local ts, tr = ladder.should_suppress_environment(term_buf, t0, { mode_override = "n" })
      vim.api.nvim_buf_delete(term_buf, { force = true })
      A.eq(ts, true, "terminal buftype must suppress")
      A.eq(tr, "terminal_focus", "reason is terminal_focus")

      -- 3. DAP active suppresses.
      with_spies(ctx, function()
        package.loaded.dap = {
          session = function()
            return { id = 1 }
          end,
        }
        local ds, dr = ladder.should_suppress_environment(buf_b, t0, { mode_override = "n" })
        A.eq(ds, true, "active DAP session must suppress")
        A.eq(dr, "dap_active", "reason is dap_active")
      end)

      -- 4. Quiet clears ALL coach decorations across BOTH buffers and suppresses new displays,
      --    without disabling privacy checks.
      local ep_a = ladder.new_episode({ rule_id = "CA2000", bufnr = buf_a, lnum = 0, has_native_diag = false })
      local ep_b = ladder.new_episode({ rule_id = "CA1001", bufnr = buf_b, lnum = 0, has_native_diag = false })
      env.ui.publish_hints(buf_a, { ep_a }, { now = t0 })
      env.ui.publish_hints(buf_b, { ep_b }, { now = t0 })
      A.eq(env.ui._get_badge_count(buf_a), 1, "BufA badge visible before quiet")
      A.eq(env.ui._get_badge_count(buf_b), 1, "BufB badge visible before quiet")

      ladder.set_quiet("session", t0)
      local qs, qr = ladder.should_suppress_environment(buf_b, t0, { mode_override = "n" })
      A.eq(qs, true, "quiet mode suppresses")
      A.eq(qr, "quiet_mode", "reason is quiet_mode")
      env.ui.publish_hints(buf_a, { ep_a }, { now = t0 })
      A.eq(env.ui._get_badge_count(buf_a), 0, "quiet clears BufA decorations")
      A.eq(env.ui._get_badge_count(buf_b), 0, "quiet clears BufB decorations")

      -- Privacy check still enforced while quiet.
      local unknown_auth = env.policy.authorize_ai_request({ path = "/tmp/unknown_quiet_proj/Foo.cs" })
      A.eq(unknown_auth.allowed, false, "quiet mode never disables privacy checks")

      vim.api.nvim_buf_delete(buf_a, { force = true })
      vim.api.nvim_buf_delete(buf_b, { force = true })
    end,
  },

  {
    name = "cooldown_boundaries_two_buffers_and_ranking",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_all(ctx, "cooldowns")
      local ladder = env.ladder
      local t0 = ctx.clock.now()

      local buf_a = make_buf(vim.fs.joinpath(env.root, "FileA.cs"), { "class FileA {}" })
      local buf_b = make_buf(vim.fs.joinpath(env.root, "FileB.cs"), { "class FileB {}" })

      -- 1. Badge pulse cooldown: 1 per 5 min (300s).
      A.eq(ladder.can_pulse_badge(t0), true, "initial pulse allowed")
      A.eq(ladder.can_pulse_badge(t0 + 299), false, "pulse blocked at 299s")
      A.eq(ladder.can_pulse_badge(t0 + 300), true, "pulse allowed at exact 300s boundary")

      -- 2. Per-rule cooldown ACROSS files: 1 per 20 min (1200s).
      local active_a = ladder.process_findings(buf_a, {
        { rule_id = "CA2000", lnum = 1, col = 0, anchor = "a1", has_native_diag = true },
      }, { file_hash = "hashA", project_root = env.root, now = t0 })
      A.eq(#active_a, 1, "first CA2000 surfaced in FileA")

      local active_b_blocked = ladder.process_findings(buf_b, {
        { rule_id = "CA2000", lnum = 1, col = 0, anchor = "b1", has_native_diag = true },
      }, { file_hash = "hashB", project_root = env.root, now = t0 + 1199 })
      A.eq(#active_b_blocked, 0, "CA2000 blocked in FileB at 1199s (cross-file cooldown)")

      local active_b_ok = ladder.process_findings(buf_b, {
        { rule_id = "CA2000", lnum = 1, col = 0, anchor = "b1", has_native_diag = true },
      }, { file_hash = "hashB", project_root = env.root, now = t0 + 1200 })
      A.eq(#active_b_ok, 1, "CA2000 allowed in FileB at exact 1200s boundary")

      -- 3. Global rolling hour cap: 12 per hour across buffers.
      ladder.reset_state_for_tests()
      ladder.set_clock(function()
        return ctx.clock.now()
      end)
      for i = 1, 12 do
        local b = (i % 2 == 0) and buf_a or buf_b
        local eps = ladder.process_findings(b, {
          { rule_id = "RULE_" .. tostring(i), lnum = i, col = 0, anchor = "r" .. tostring(i) },
        }, { file_hash = "h" .. tostring(i), project_root = env.root, now = t0 + i })
        A.eq(ladder.hourly_nudge_count(t0 + i), i, "hourly count should increment to " .. tostring(i))
        A.truthy(#eps >= 1, "nudge " .. tostring(i) .. " surfaced")
      end

      -- 13th nudge blocked at 3599s after first nudge (t0 + 1 + 3599 = t0 + 3600).
      local _, _, _, new_blocked = ladder.process_findings(buf_a, {
        { rule_id = "RULE_13", lnum = 20, col = 0, anchor = "r13" },
      }, { file_hash = "h13", project_root = env.root, now = t0 + 3600 })
      A.eq(#new_blocked, 0, "13th nudge blocked while all 12 remain within rolling hour")

      -- At t0 + 3601, nudge #1 (t0 + 1) ages out -> 13th allowed!
      local _, _, _, new_ok = ladder.process_findings(buf_a, {
        { rule_id = "RULE_13", lnum = 20, col = 0, anchor = "r13" },
      }, { file_hash = "h13", project_root = env.root, now = t0 + 3601 })
      A.eq(#new_ok, 1, "13th nudge allowed once oldest ages out at 3600s")

      -- 4. Ranking: active topic -> known blind spot -> line, max 1 surfaced per save.
      ladder.reset_state_for_tests()
      ladder.set_clock(function()
        return ctx.clock.now()
      end)
      local ranked_eps, _, _, ranked_new = ladder.process_findings(buf_a, {
        { rule_id = "CA2000", lnum = 1, col = 0, anchor = "c1" }, -- blind spot, line 1
        { rule_id = "CS0108", lnum = 9, col = 0, anchor = "c2", topic_id = "dispatch-override" }, -- active topic, line 9
      }, {
        file_hash = "rankA",
        project_root = env.root,
        active_topic = "dispatch-override",
        now = t0,
      })
      A.eq(#ranked_eps, 1, "only 1 finding surfaced per save")
      A.eq(#ranked_new, 1, "1 newly surfaced")
      A.eq(ranked_new[1].rule_id, "CS0108", "active topic ranks ahead of earlier blind spot")

      vim.api.nvim_buf_delete(buf_a, { force = true })
      vim.api.nvim_buf_delete(buf_b, { force = true })
    end,
  },

  {
    name = "all_dismissal_scopes_store_locally_never_write_into_project",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_all(ctx, "dismissals")
      local ladder = env.ladder
      local t0 = ctx.clock.now()

      local proj = vim.fs.joinpath(env.root, "RepoProj")
      vim.fn.mkdir(proj, "p")
      local buf = make_buf(vim.fs.joinpath(proj, "Svc.cs"), { "class Svc {}" })

      -- 1. Occurrence scope (fp vs known separate terminal states).
      local ep_occ = ladder.new_episode({
        rule_id = "CA2000",
        bufnr = buf,
        file_hash = "fh_svc",
        project_root = proj,
        lnum = 2,
        col = 0,
        end_lnum = 2,
        end_col = 10,
        anchor = "occ1",
      })
      local ep_other = { rule_id = "CA2000", lnum = 8, col = 0, end_lnum = 8, end_col = 10, anchor = "occ2" }
      local term1 = ladder.dismiss(ep_occ, "occurrence", "fp", { now = t0 })
      A.eq(term1, "dismissed_fp", "fp reason produces dismissed_fp")
      A.eq(ladder.is_dismissed(ep_occ, "fh_svc", proj, t0), true, "dismissed occurrence suppressed")
      A.eq(ladder.is_dismissed(ep_other, "fh_svc", proj, t0), false, "different occurrence unaffected")

      -- 2. Repo scope: stored under stdpath('data')/coach/repo-ignores.json, NEVER writes into project!
      local ep_repo = ladder.new_episode({
        rule_id = "CA1001",
        bufnr = buf,
        file_hash = "fh_svc",
        project_root = proj,
        lnum = 4,
      })
      local term2 = ladder.dismiss(ep_repo, "repo", "known", { now = t0 })
      A.eq(term2, "dismissed_known", "known reason produces dismissed_known")
      A.eq(
        vim.fn.filereadable(vim.fs.joinpath(proj, ".coach-ignore.json")),
        0,
        "repo dismissal must NEVER write .coach-ignore.json into project root"
      )
      A.eq(
        vim.fn.filereadable(ladder.get_repo_ignores_path()),
        1,
        "repo dismissal must persist under stdpath('data')/coach/repo-ignores.json"
      )
      A.eq(ladder.is_dismissed({ rule_id = "CA1001", lnum = 99 }, "other_file", proj, t0), true, "repo ignore suppresses rule across files in repo")
      A.eq(ladder.is_dismissed({ rule_id = "CA1001", lnum = 99 }, "other_file", env.root, t0), false, "repo ignore does not leak to other repos")

      -- 3. Legacy <root>/.coach-ignore.json is still read READ-ONLY.
      local legacy_proj = vim.fs.joinpath(env.root, "LegacyProj")
      local legacy_file = vim.fs.joinpath(legacy_proj, ".coach-ignore.json")
      write_file(legacy_file, '{"rules":["CS0108"]}\n')
      A.eq(ladder.is_dismissed({ rule_id = "CS0108", lnum = 1 }, "fh_leg", legacy_proj, t0), true, "legacy .coach-ignore.json still respected read-only")

      -- 4. Global 30-day mute boundary.
      local ep_global = ladder.new_episode({
        rule_id = "CS0114",
        bufnr = buf,
        file_hash = "fh_svc",
        project_root = proj,
        lnum = 6,
      })
      ladder.dismiss(ep_global, "global_30d", "known", { now = t0 })
      A.eq(
        vim.fn.filereadable(ladder.get_muted_rules_path()),
        1,
        "global mute stored under stdpath('data')/coach/muted-rules.json"
      )
      local f_glob = { rule_id = "CS0114", lnum = 1 }
      A.eq(ladder.is_dismissed(f_glob, "any", "any_repo", t0 + (30 * 86400) - 1), true, "global mute active at 30d - 1s")
      A.eq(ladder.is_dismissed(f_glob, "any", "any_repo", t0 + (30 * 86400)), false, "global mute expires at exact 30d boundary")

      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "size_limits_and_separate_verification_and_manual_cursor",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_all(ctx, "limits_verify")
      local detectors = require("coach.detectors")

      -- 1. >5000 lines skipped.
      local big_lines = {}
      for i = 1, 5001 do
        big_lines[i] = "int x" .. tostring(i) .. ";"
      end
      local big_buf = make_buf(vim.fs.joinpath(env.root, "Big.cs"), big_lines)
      local ok_big, why_big = detectors.check_buffer_limits(big_buf)
      A.eq(ok_big, false, ">5000 line buffer skipped")
      A.eq(why_big, "file_too_large", "file_too_large reason")
      vim.api.nvim_buf_delete(big_buf, { force = true })

      -- 2. >2000 char single line skipped.
      local long_buf = make_buf(vim.fs.joinpath(env.root, "Long.cs"), { string.rep("a", 2001) })
      local ok_long, why_long = detectors.check_buffer_limits(long_buf)
      A.eq(ok_long, false, ">2000 char line skipped")
      A.eq(why_long, "line_too_long", "line_too_long reason")
      vim.api.nvim_buf_delete(long_buf, { force = true })

      -- 3. >100 changed lines skipped in diff.
      local buf = make_buf(vim.fs.joinpath(env.root, "Hundred.cs"), { "class Hundred {}" })
      ctx.http.mock_system(function(_call, on_exit)
        if on_exit then
          on_exit({ code = 0, stdout = "@@ -1,0 +1,101 @@\n", stderr = "" })
        end
        return {}
      end)
      local eps, reason = run_save_scan_sync(ctx, env.coach, buf, { root = env.root, now = ctx.clock.now() })
      A.eq(#eps, 0, ">100 changed lines must skip")
      A.eq(reason, "too_many_changed_lines", "too_many_changed_lines reason")

      -- 4. Surfacing is separated from verification (process_findings does not auto-close unless reconcile=true).
      local active = env.ladder.process_findings(buf, {
        { rule_id = "CA2000", lnum = 0, col = 0, anchor = "v1", analyzer_id = "roslyn" },
      }, { project_root = env.root, revision = 1, now = ctx.clock.now() })
      A.eq(#active, 1, "episode created")
      local ep = active[1]
      local still_open = env.ladder.process_findings(buf, {}, { project_root = env.root, revision = 2, now = ctx.clock.now() })
      A.eq(#still_open, 1, "surfacing path does not auto-clear episode")
      A.eq(ep.terminal_state, "open", "episode remains open until explicit verification")

      local closed = env.coach.verify_buffer(buf, {
        analyzer_fresh = true,
        analyzer_id = "roslyn",
        revision = 2,
        now = ctx.clock.now(),
      })
      A.eq(#closed, 1, "explicit verify_buffer closes episode")
      A.eq(ep.terminal_state, "cleared", "verify_buffer marks cleared only")

      -- 5. Manual inspection <leader>mc on a clean line must NOT jump to an unrelated distant episode.
      local clean_buf = make_buf(vim.fs.joinpath(env.root, "Clean.cs"), {
        "class Clean {",
        "  int a = 1;",
        "  int b = 2;",
        "  int c = 3;",
        "  int d = 4;",
        "}",
      })
      env.ladder.process_findings(clean_buf, {
        { rule_id = "CA2000", lnum = 4, col = 0, anchor = "far1" },
      }, { project_root = env.root, now = ctx.clock.now(), ignore_cooldown = true })
      local win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(win, clean_buf)
      vim.api.nvim_win_set_cursor(win, { 1, 0 }) -- clean line, far from lnum 4
      with_spies(ctx, function()
        env.coach.open_card_at_cursor()
        A.eq(env.ui._is_card_open(), false, "mc on clean line must not jump to unrelated distant episode")
      end)

      vim.api.nvim_buf_delete(buf, { force = true })
      vim.api.nvim_buf_delete(clean_buf, { force = true })
    end,
  },
}

return M
