-- tests/suites/perf.lua
-- P19: Replace weekly alias (`mw`), cached aggregates for mw/health/lualine,
-- missing provider specific reasons, path portability, precognition default off,
-- and <5ms main-loop timing budgets (cold + warm p50/p95/max/counts/skips).
-- Strictly offline, synthetic temp dirs only, Neovim 0.10.4+ API floor.

local M = {}

local BUDGET_MS = 5.0

local function percentile(sorted, p)
  if #sorted == 0 then
    return 0
  end
  local idx = math.ceil((p / 100) * #sorted)
  if idx < 1 then
    idx = 1
  elseif idx > #sorted then
    idx = #sorted
  end
  return sorted[idx]
end

local function measure_cold_and_warm(clock, cold_fn, warm_fn, n)
  local t0 = clock.real_hrtime()
  cold_fn()
  local cold_ms = (clock.real_hrtime() - t0) / 1e6

  local samples = {}
  local max_ms = 0
  for i = 1, n do
    local s0 = clock.real_hrtime()
    warm_fn(i)
    local dt = (clock.real_hrtime() - s0) / 1e6
    table.insert(samples, dt)
    if dt > max_ms then
      max_ms = dt
    end
  end
  table.sort(samples)
  return {
    cold_ms = cold_ms,
    p50_ms = percentile(samples, 50),
    p95_ms = percentile(samples, 95),
    max_ms = max_ms,
    count = #samples,
  }
end

local function report_stat(label, stat, skips)
  if skips ~= nil then
    print(
      string.format(
        "  PERF  %-34s cold=%.3fms | warm p50=%.3fms p95=%.3fms max=%.3fms (n=%d, skips=%d)",
        label,
        stat.cold_ms,
        stat.p50_ms,
        stat.p95_ms,
        stat.max_ms,
        stat.count,
        skips
      )
    )
  else
    print(
      string.format(
        "  PERF  %-34s cold=%.3fms | warm p50=%.3fms p95=%.3fms max=%.3fms (n=%d)",
        label,
        stat.cold_ms,
        stat.p50_ms,
        stat.p95_ms,
        stat.max_ms,
        stat.count
      )
    )
  end
end

local function setup_isolated_env(ctx, tag)
  local dir = vim.fs.joinpath(ctx.storage.dirs.data, "p19-" .. tag)
  vim.fn.mkdir(dir, "p")
  local events_path = vim.fs.joinpath(dir, "events.jsonl")
  local repo = vim.fs.joinpath(ctx.storage.dirs.root, "p19-repo-" .. tag)
  vim.fn.mkdir(repo, "p")
  local marker = io.open(vim.fs.joinpath(repo, ".coach-study"), "w")
  if marker then
    marker:write("study\n")
    marker:close()
  end

  local ledger = require("coach.ledger")
  local ladder = require("coach.ladder")
  local ui = require("coach.ui")
  local coach = require("coach")
  local policy = require("coach.policy")

  ledger.set_path(events_path)
  ledger.invalidate_caches()
  ladder.set_quiet(false)
  ui._reset_ui_state_for_tests()
  policy.reset()
  if ui.close_window then
    pcall(ui.close_window, "test_reset")
  end

  return {
    dir = dir,
    events_path = events_path,
    repo = repo,
    ledger = ledger,
    ladder = ladder,
    ui = ui,
    coach = coach,
    policy = policy,
  }
end

local function with_silent_health(fn)
  local orig_health = vim.health
  local messages = {}
  vim.health = {
    start = function(m) table.insert(messages, "START:" .. tostring(m)) end,
    ok = function(m) table.insert(messages, "OK:" .. tostring(m)) end,
    info = function(m) table.insert(messages, "INFO:" .. tostring(m)) end,
    warn = function(m) table.insert(messages, "WARN:" .. tostring(m)) end,
    error = function(m) table.insert(messages, "ERROR:" .. tostring(m)) end,
  }
  local ok, err = pcall(fn, messages)
  vim.health = orig_health
  if not ok then
    error(err, 0)
  end
  return messages
end

local function write_event_lines(path, records)
  local f = assert(io.open(path, "w"))
  for _, rec in ipairs(records) do
    f:write(vim.json.encode(rec) .. "\n")
  end
  f:close()
end

local function iso_utc(epoch)
  return os.date("!%Y-%m-%dT%H:%M:%SZ", epoch)
end

M.tests = {
  {
    name = "weekly_replaces_alias_quiet_week_and_old_assisted_prediction",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_isolated_env(ctx, "weekly")
      local now = 1766361600 -- fixed UTC epoch

      -- 1. Quiet week (zero events) -> insufficient evidence, opens weekly surface (NOT ledger!)
      local rev_quiet = env.coach.weekly_review({ now = now })
      A.eq(env.ui._get_view_kind(), "weekly", "mw opens weekly surface, replacing ledger alias")
      A.eq(rev_quiet.status, "insufficient_evidence", "quiet week status is insufficient_evidence")
      A.eq(rev_quiet.quiet_week, true, "quiet_week flag true")
      A.eq(rev_quiet.unresolved_prediction, nil, "no unresolved prediction on quiet week")

      local quiet_text = table.concat(env.ui._get_card_lines(), "\n")
      A.match(quiet_text, "Insufficient Evidence", "quiet week renders Insufficient Evidence")
      -- Cut vanity metrics must never appear (STRATEGY-V4 §8)
      A.eq(quiet_text:lower():find("streak", 1, true), nil, "no streak metric in mw")
      A.eq(quiet_text:lower():find("token savings", 1, true), nil, "no token savings metric in mw")
      A.eq(quiet_text:lower():find("speed%-to%-fix"), nil, "no speed-to-fix metric in mw")
      env.ui.close_window("test_done")

      -- 2. One old assisted prediction (9 days old) + one young awaiting (2 days old)
      --    + one ambiguous topic + one confirmed bypass override + one legacy resolved_self
      --    + one rule with 2 FP in last 10 displays (demote to manual pending review)
      local nine_days_ago = now - (9 * 86400)
      local two_days_ago = now - (2 * 86400)
      local twenty_days_ago = now - (20 * 86400)

      local rows = {
        {
          schema_version = 1,
          event_id = "ev-old-1",
          ts = iso_utc(nine_days_ago),
          ts_epoch = nine_days_ago,
          project_hash = "abc123def456",
          mode = "study",
          event_type = "hint_shown",
          rule_id = "SHIPMENT_REF_COPY",
          level = 2,
          max_level_viewed = 2,
          outcome = "open",
          practice = {
            episode_id = "ep-old-assisted",
            seq = 1,
            topic_id = "ref-by-value",
            unit_id = "w01",
            origin = "manual",
            attempt = "before_help",
            assistance = "assisted",
            check = "none",
            execution = "not_run",
            result = "not_run",
          },
        },
        {
          schema_version = 1,
          event_id = "ev-young-1",
          ts = iso_utc(two_days_ago),
          ts_epoch = two_days_ago,
          project_hash = "abc123def456",
          mode = "study",
          event_type = "hint_shown",
          rule_id = "CA2000",
          level = 2,
          max_level_viewed = 2,
          outcome = "open",
          practice = {
            episode_id = "ep-young-assisted",
            seq = 1,
            topic_id = "resource-disposal",
            unit_id = "w04",
            origin = "manual",
            attempt = "before_help",
            assistance = "assisted",
            check = "test",
            execution = "passed",
            result = "not_run",
          },
        },
        {
          schema_version = 1,
          event_id = "ev-ambig-1",
          ts = iso_utc(nine_days_ago),
          ts_epoch = nine_days_ago,
          project_hash = "abc123def456",
          mode = "study",
          event_type = "hint_shown",
          rule_id = "UNKNOWN_X",
          level = 2,
          max_level_viewed = 2,
          outcome = "open",
          practice = {
            episode_id = "ep-ambiguous",
            seq = 1,
            topic_id = "general",
            origin = "manual",
            attempt = "none",
            assistance = "assisted",
          },
        },
        {
          schema_version = 1,
          event_id = "ev-ovr-1",
          ts = iso_utc(nine_days_ago),
          ts_epoch = nine_days_ago,
          project_hash = "abc123def456",
          mode = "work",
          event_type = "bypassed_ladder",
          rule_id = "CA1001",
          level = 5,
          max_level_viewed = 5,
          bypassed_ladder = true,
          outcome = "needed_answer",
          practice = {
            episode_id = "ep-override",
            seq = 1,
            topic_id = "resource-disposal",
            unit_id = "w04",
            origin = "manual",
            assistance = "assisted",
            bypass_confirmed = true,
          },
        },
        {
          schema_version = 1,
          event_id = "ev-legacy-rs",
          ts = iso_utc(two_days_ago),
          ts_epoch = two_days_ago,
          project_hash = "abc123def456",
          mode = "study",
          event_type = "resolved_self",
          rule_id = "CS0108",
          level = 1,
          max_level_viewed = 1,
          outcome = "resolved_self",
        },
      }
      -- Add 3 nudge displays + 2 FP dismissals for CS0114 (> 14 days old)
      for i = 1, 3 do
        table.insert(rows, {
          schema_version = 1,
          event_id = "ev-disp-" .. i,
          ts = iso_utc(twenty_days_ago + i * 60),
          ts_epoch = twenty_days_ago + i * 60,
          project_hash = "abc123def456",
          mode = "study",
          event_type = "nudge_shown",
          rule_id = "CS0114",
          level = 0,
          max_level_viewed = 0,
          outcome = "open",
        })
      end
      for i = 1, 2 do
        table.insert(rows, {
          schema_version = 1,
          event_id = "ev-fp-" .. i,
          ts = iso_utc(twenty_days_ago + (i + 1) * 60 + 10),
          ts_epoch = twenty_days_ago + (i + 1) * 60 + 10,
          project_hash = "abc123def456",
          mode = "study",
          event_type = "dismissed_fp",
          rule_id = "CS0114",
          level = 0,
          max_level_viewed = 0,
          outcome = "dismissed_fp",
        })
      end

      write_event_lines(env.events_path, rows)
      env.ledger.invalidate_caches()

      local rev = env.coach.weekly_review({ now = now })
      A.eq(rev.status, "action_available", "old assisted prediction produces action_available")
      A.eq(rev.quiet_week, false, "not a quiet week when delayed check is due")
      A.truthy(rev.unresolved_prediction ~= nil, "exactly one unresolved prediction surfaced")
      A.eq(rev.unresolved_prediction.episode_id, "ep-old-assisted", "picks the old assisted prediction")
      A.eq(rev.unresolved_prediction.topic_id, "ref-by-value", "preserves topic_id")
      A.eq(rev.unresolved_prediction.age_days, 9, "reports age in days accurately")
      A.eq(rev.awaiting_check_count, 1, "young assisted prediction counted in awaiting_check_count")
      A.eq(rev.excluded_ambiguous_count, 1, "ambiguous topic excluded and counted separately")
      A.eq(rev.override_count, 1, "confirmed bypass override excluded and counted separately")
      A.eq(rev.legacy_resolved_self_7d, 1, "legacy resolved_self kept separate")
      A.truthy(#rev.missing_evidence >= 1, "missing_evidence populated")
      A.match(rev.next_action, "ref%-by%-value", "next_action names the topic for a fresh Studio check")

      A.eq(#rev.demoted_rules, 1, "rule with 2/3 FP in last 10 displays flagged for manual demotion")
      A.eq(rev.demoted_rules[1].rule_id, "CS0114", "CS0114 flagged")
      A.eq(rev.demoted_rules[1].displays_total, 3, "raw denominator preserved")
      A.eq(rev.demoted_rules[1].fp_last_10, 2, "fp_last_10 == 2")

      local rendered = table.concat(env.ui._get_card_lines(), "\n")
      A.match(rendered, "One Unresolved Prediction", "renders single unresolved prediction heading")
      A.match(rendered, "Missing Evidence", "renders Missing Evidence section")
      A.match(rendered, "Next Action", "renders Next Action section")
      A.match(rendered, "demote to manual", "renders FP demotion flag pending review")

      -- 3. With a fresh Studio check >= 7 days later (on a different case), unresolved clears
      --    and Studio checks report passing/eligible (unsuccessful & assisted stay in denominator)
      local rev_checked = env.ledger.get_weekly_review({
        now = now,
        studio_checks = {
          { topic_id = "ref-by-value", ts_epoch = now - 3600, case_id = "studio-case-99", passed = true, assistance = "none" },
          { topic_id = "ref-by-value", ts_epoch = now - 1800, case_id = "studio-case-100", passed = true, assistance = "assisted" },
          { unit_id = "w03", ts_epoch = now - 900, case_id = "studio-case-101", passed = false, assistance = "none" },
          { topic_id = "ref-by-value", ts_epoch = now - 600, ambiguous = true },
        },
      })
      A.eq(rev_checked.status, "awaiting_check", "resolved old check drops back to awaiting_check")
      A.eq(rev_checked.report_scope, "unit", "missing topic_id on Studio check notes unit-level reporting")
      A.eq(rev_checked.excluded_ambiguous_count, 2, "editor + Studio ambiguous counts summed separately")
      local found_ref, found_w03
      for _, tr in ipairs(rev_checked.transfer_rows) do
        if tr.key == "ref-by-value" then
          found_ref = tr
        elseif tr.key == "w03" then
          found_w03 = tr
        end
      end
      A.truthy(found_ref ~= nil, "ref-by-value transfer row present")
      A.eq(found_ref.passing, 1, "only unassisted passing first check counts in numerator")
      A.eq(found_ref.eligible, 2, "assisted submission stays in denominator")
      A.truthy(found_w03 ~= nil and found_w03.scope == "unit", "w03 reported at unit scope")
      A.eq(found_w03.passing, 0, "failed check not counted as passing")
      A.eq(found_w03.eligible, 1, "failed check counted in denominator")
      env.ui.close_window("test_done")
    end,
  },

  {
    name = "cached_aggregates_for_mw_health_and_lualine",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_isolated_env(ctx, "cache")
      local reads_before = env.ledger._get_summary_disk_reads()

      -- First call reads disk once and populates summary_cache + weekly_cache.
      local s1 = env.ledger.get_summary(false)
      local w1 = env.ledger.get_weekly_review()
      local reads_after_cold = env.ledger._get_summary_disk_reads()
      A.eq(reads_after_cold, reads_before + 1, "cold aggregate reads disk exactly once")

      -- Repeated mw, ledger, and health calls MUST reuse cached aggregate (zero extra disk reads!).
      for _ = 1, 5 do
        local s2 = env.ledger.get_summary(false)
        local w2 = env.ledger.get_weekly_review()
        A.truthy(s2 == s1, "summary_cache identity reused")
        A.truthy(w2 == w1, "weekly_cache identity reused")
        env.ui.open_weekly_review()
        env.ui.open_ledger()
        with_silent_health(function()
          require("coach.health").check()
        end)
      end
      A.eq(env.ledger._get_summary_disk_reads(), reads_after_cold, "zero extra disk reads across mw/ledger/health")

      -- Writing a new record invalidates both summary_cache and weekly_cache.
      env.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "CA2000",
        level = 1,
        max_level_viewed = 1,
        project_root = env.repo,
      })
      local w3 = env.ledger.get_weekly_review()
      A.truthy(w3 ~= w1, "new record invalidates weekly_cache")
      A.eq(env.ledger._get_summary_disk_reads(), reads_after_cold + 1, "recomputes exactly once after write")

      -- Lualine badge caches formatted string across redraws.
      local buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_set_current_buf(buf)
      env.ui.publish_hints(buf, { { lnum = 0, col = 0, end_lnum = 0, end_col = 0 } })
      A.eq(env.ui.lualine_cond(), true, "lualine_cond true with badge")
      local b1 = env.ui.lualine_badge()
      local b2 = env.ui.lualine_badge()
      A.eq(b1, "💡1", "cached badge formatted accurately")
      A.eq(b2, b1, "repeated lualine_badge returns cached string")
      env.ui.clear_hints(buf)
      A.eq(env.ui.lualine_cond(), false, "lualine_cond false after clear_hints")
      A.eq(env.ui.lualine_badge(), "", "lualine_badge empty after clear_hints")
      env.ui.close_window("test_done")
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end,
  },

  {
    name = "missing_provider_specific_reasons_zero_probes",
    fn = function(ctx)
      local A = ctx.assert
      setup_isolated_env(ctx, "providers")
      local ai_cfg = require("config.ai")
      local policy = require("coach.policy")
      local health = require("coach.health")

      local saved_key = vim.env.OPENROUTER_API_KEY
      local saved_base = vim.env.AI_API_BASE
      local saved_plane = vim.env.COACH_PLANE_MODE
      local saved_nodl = vim.env.NVIM_NO_DOWNLOAD

      local function restore()
        vim.env.OPENROUTER_API_KEY = saved_key
        vim.env.AI_API_BASE = saved_base
        vim.env.COACH_PLANE_MODE = saved_plane
        vim.env.NVIM_NO_DOWNLOAD = saved_nodl
        policy.reset()
        ai_cfg.set_api_base(nil); ai_cfg.refresh_config()
      end

      local ok, err = pcall(function()
        ctx.http.reset()

        local empty_secrets = vim.fs.joinpath(ctx.storage.dirs.data, "p19-providers", "empty-secrets.env")

        -- Case 1: Missing OPENROUTER_API_KEY
        vim.env.OPENROUTER_API_KEY = nil
        vim.env.AI_API_BASE = nil
        vim.env.COACH_PLANE_MODE = nil
        vim.env.NVIM_NO_DOWNLOAD = nil
        policy.reset()
        policy.set_secrets_path(empty_secrets)
        ai_cfg.set_api_base(nil); ai_cfg.refresh_config()
        local msgs1 = with_silent_health(function()
          health.check()
        end)
        local t1 = table.concat(msgs1, "\n")
        A.match(t1, "missing_key", "missing API key reports missing_key")
        A.match(t1, "OPENROUTER_API_KEY is unset", "names OPENROUTER_API_KEY explicitly")
        A.match(t1, "Roslyn C# LSP client: Neovim", "reports specific Neovim < 0.11 Roslyn reason")
        A.eq(t1:find("CoachBudgetOverride", 1, true), nil, "stale :CoachBudgetOverride hint removed")

        -- Case 2: Plane mode blocks remote endpoint
        vim.env.COACH_PLANE_MODE = "1"
        policy.reset()
        policy.set_secrets_path(empty_secrets)
        ai_cfg.set_api_base(nil); ai_cfg.refresh_config()
        local msgs2 = with_silent_health(function()
          health.check()
        end)
        A.match(table.concat(msgs2, "\n"), "blocked_plane_mode", "plane mode reports blocked_plane_mode")

        -- Case 3: Untrusted custom non-loopback endpoint
        vim.env.COACH_PLANE_MODE = nil
        vim.env.AI_API_BASE = "https://untrusted.example.invalid/v1"
        policy.reset()
        policy.set_secrets_path(empty_secrets)
        ai_cfg.set_api_base(nil); ai_cfg.refresh_config()
        local msgs3 = with_silent_health(function()
          health.check()
        end)
        A.match(table.concat(msgs3, "\n"), "untrusted", "custom non-loopback reports untrusted reason")

        -- Zero HTTP or vim.system probes during any health check!
        A.eq(#ctx.http.http_calls, 0, "health.check makes ZERO HTTP calls")
        A.eq(#ctx.http.system_calls, 0, "health.check makes ZERO vim.system calls")
      end)

      restore()
      if not ok then
        error(err, 0)
      end
    end,
  },

  {
    name = "path_portability_precognition_off_and_010_api_floor",
    fn = function(ctx)
      local A = ctx.assert

      -- 1. Audit all 6 P19 files for shell concatenation, sync system, and >0.10.4 APIs
      local p19_files = {
        "lua/coach/init.lua",
        "lua/coach/ledger.lua",
        "lua/coach/health.lua",
        "lua/coach/ui.lua",
        "lua/config/keymaps.lua",
        "lua/plugins/ui-enhancements.lua",
      }
      for _, rel in ipairs(p19_files) do
        local full = vim.fs.joinpath(ctx.root, rel)
        local f = assert(io.open(full, "r"))
        local src = f:read("*a")
        f:close()
        A.eq(src:find("proc:wait%(", 1), nil, rel .. " must not call proc:wait()")
        A.eq(src:find("vim%.diagnostic%.jump", 1), nil, rel .. " must not use vim.diagnostic.jump (0.11+)")
        A.eq(src:find("vim%.lsp%.config", 1), nil, rel .. " must not use vim.lsp.config (0.11+)")
        A.eq(src:find("vim%.lsp%.enable", 1), nil, rel .. " must not use vim.lsp.enable (0.11+)")
        A.eq(src:find("cd %%s &&", 1), nil, rel .. " must not shell-concatenate cd &&")
        A.eq(src:find("vim%.fn%.jobstart", 1), nil, rel .. " must not use legacy jobstart shell string")
        A.eq(src:find("vim%.fn%.system%(", 1), nil, rel .. " must not use sync vim.fn.system")
      end

      -- 2. Verify precognition.nvim defaults to startVisible = false
      local ui_enh = dofile(vim.fs.joinpath(ctx.root, "lua", "plugins", "ui-enhancements.lua"))
      local found_precog = false
      for _, spec in ipairs(ui_enh) do
        if type(spec) == "table" and spec[1] == "tris203/precognition.nvim" then
          found_precog = true
          A.eq(spec.opts and spec.opts.startVisible, false, "precognition startVisible must be false by default")
        end
      end
      A.truthy(found_precog, "precognition spec found in plugins/ui-enhancements.lua")

      -- 3. Exercise GitCloneSparse command with spaced repo URL & spaced folder using argv spy
      local orig_system = vim.system
      local orig_input = vim.fn.input
      local orig_notify = vim.notify
      local orig_sched = vim.schedule_wrap
      local calls = {}
      local notices = {}

      local ok, err = pcall(function()
        vim.schedule_wrap = function(fn)
          return fn
        end
        vim.notify = function(msg)
          table.insert(notices, tostring(msg))
        end
        vim.system = function(argv, _opts, cb)
          table.insert(calls, argv)
          if cb then
            cb({ code = 0, stdout = "", stderr = "" })
          end
          return { wait = function() return { code = 0 } end }
        end

        dofile(vim.fs.joinpath(ctx.root, "lua", "config", "keymaps.lua"))

        local inputs = { "https://example.invalid/org/My Practice Repo.git", "src/My Folder" }
        local idx = 0
        vim.fn.input = function()
          idx = idx + 1
          return inputs[idx] or ""
        end

        vim.cmd("GitCloneSparse")
        A.eq(#calls, 3, "GitCloneSparse issues 3 async vim.system argv calls")
        A.eq(calls[1][1], "git", "step 1 uses git argv")
        A.eq(calls[1][2], "clone", "step 1 clones")
        A.eq(calls[1][5], "--", "step 1 guards URL with --")
        A.eq(calls[2][1], "git", "step 2 uses git argv")
        A.eq(calls[2][2], "-C", "step 2 uses git -C instead of cd &&")
        A.eq(calls[2][6], "--", "step 2 guards folder with --")
        A.eq(calls[2][7], "src/My Folder", "step 2 preserves space in folder name as single argv")
        A.eq(calls[3][2], "-C", "step 3 uses git -C")
        A.eq(calls[3][4], "checkout", "step 3 runs checkout")

        -- Reject traversal repo name
        calls = {}
        inputs = { "https://example.invalid/org/..", "src" }
        idx = 0
        vim.cmd("GitCloneSparse")
        A.eq(#calls, 0, "invalid repo name '..' rejected before spawning git")
      end)

      vim.system = orig_system
      vim.fn.input = orig_input
      vim.notify = orig_notify
      vim.schedule_wrap = orig_sched
      if not ok then
        error(err, 0)
      end
    end,
  },

  {
    name = "perf_save_scheduling_100_saves_and_rapid_burst",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_isolated_env(ctx, "saves")
      local cs_path = vim.fs.joinpath(env.repo, "Batch.cs")
      local f = assert(io.open(cs_path, "w"))
      f:write("class Batch { void Run() { int x = 1; } }\n")
      f:close()

      local buf = vim.api.nvim_create_buf(false, false)
      vim.bo[buf].buftype = ""
      vim.api.nvim_buf_set_name(buf, cs_path)
      vim.bo[buf].filetype = "cs"
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "class Batch {", "  void Run() { int x = 1; }", "}" })

      local skips = 0
      local now = 1766361600
      local stat = measure_cold_and_warm(ctx.clock, function()
        -- Cold save
        env.coach.save_scan(buf, { now = now, rel_path = "Batch.cs", mode_override = "n" }, function(_, reason)
          if reason then
            skips = skips + 1
          end
        end)
      end, function()
        -- Advance fake clock by 31s so we measure 100 unthrottled save decisions (not just burst hits)
        now = now + 31
        env.coach.save_scan(buf, { now = now, rel_path = "Batch.cs", mode_override = "n" }, function(_, reason)
          if reason then
            skips = skips + 1
          end
        end)
      end, 100)

      -- Rapid-save burst: 4th save in 30s suppresses the buffer
      local burst_now = now + 100
      env.ladder.record_save(buf, burst_now)
      env.ladder.record_save(buf, burst_now + 5)
      env.ladder.record_save(buf, burst_now + 10)
      env.ladder.record_save(buf, burst_now + 15)
      local sup, sup_reason = env.ladder.should_suppress_environment(buf, burst_now + 15, { mode_override = "n" })
      A.eq(sup, true, "4th save in 30s suppresses buffer")
      A.eq(sup_reason, "rapid_thrash", "suppression reason is rapid_thrash")

      report_stat("save_scan (100 fake-clock)", stat, skips)
      A.truthy(stat.cold_ms < BUDGET_MS, string.format("cold save_scan %.3fms >= %.1fms", stat.cold_ms, BUDGET_MS))
      A.truthy(stat.max_ms < BUDGET_MS, string.format("warm max save_scan %.3fms >= %.1fms", stat.max_ms, BUDGET_MS))
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end,
  },

  {
    name = "perf_filtering_large_generated_long_line_and_missing_parser",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_isolated_env(ctx, "filter")
      local detectors = require("coach.detectors")

      -- 1. Large generated file (> 5,000 lines)
      local gen_lines = { "// <auto-generated/>" }
      for i = 2, 5500 do
        gen_lines[i] = "public int Field" .. i .. " { get; set; }"
      end
      local gen_buf = vim.api.nvim_create_buf(false, false)
      vim.bo[gen_buf].buftype = ""
      vim.api.nvim_buf_set_name(gen_buf, vim.fs.joinpath(env.repo, "Generated.g.cs"))
      vim.bo[gen_buf].filetype = "cs"
      vim.api.nvim_buf_set_lines(gen_buf, 0, -1, false, gen_lines)

      local gen_skips = 0
      local gen_stat = measure_cold_and_warm(ctx.clock, function()
        env.coach.save_scan(gen_buf, { now = 1000, mode_override = "n" }, function(_, r)
          if r == "generated_file" then gen_skips = gen_skips + 1 end
        end)
      end, function()
        env.coach.save_scan(gen_buf, { now = 1000, mode_override = "n" }, function(_, r)
          if r == "generated_file" then gen_skips = gen_skips + 1 end
        end)
      end, 20)
      A.eq(gen_skips, 21, "all 21 large generated file saves skipped")
      report_stat("filter: large generated (5.5k)", gen_stat, gen_skips)
      A.truthy(gen_stat.cold_ms < BUDGET_MS, "large generated cold < 5ms")
      A.truthy(gen_stat.max_ms < BUDGET_MS, "large generated warm max < 5ms")

      -- 2. Oversized single line (> max_line_bytes)
      local long_buf = vim.api.nvim_create_buf(false, false)
      vim.bo[long_buf].buftype = ""
      vim.api.nvim_buf_set_name(long_buf, vim.fs.joinpath(env.repo, "Minified.cs"))
      vim.bo[long_buf].filetype = "cs"
      vim.api.nvim_buf_set_lines(long_buf, 0, -1, false, { "class M { string s = \"" .. string.rep("a", 8000) .. "\"; }" })

      local long_skips = 0
      local long_stat = measure_cold_and_warm(ctx.clock, function()
        env.coach.save_scan(long_buf, { now = 1000, mode_override = "n" }, function(_, r)
          if r then long_skips = long_skips + 1 end
        end)
      end, function()
        env.coach.save_scan(long_buf, { now = 1000, mode_override = "n" }, function(_, r)
          if r then long_skips = long_skips + 1 end
        end)
      end, 20)
      A.eq(long_skips, 21, "oversized single line skipped")
      report_stat("filter: long single line (8kB)", long_stat, long_skips)
      A.truthy(long_stat.cold_ms < BUDGET_MS, "long line cold < 5ms")
      A.truthy(long_stat.max_ms < BUDGET_MS, "long line warm max < 5ms")

      -- 3. Missing parser manual inspection path
      local plain_buf = vim.api.nvim_create_buf(false, false)
      vim.bo[plain_buf].buftype = ""
      vim.api.nvim_buf_set_name(plain_buf, vim.fs.joinpath(env.repo, "Plain.cs"))
      vim.bo[plain_buf].filetype = "cs"
      vim.api.nvim_buf_set_lines(plain_buf, 0, -1, false, { "class Plain { void F() {} }" })
      local miss_stat = measure_cold_and_warm(ctx.clock, function()
        detectors.inspect_manual(plain_buf, 0, { coach_ns = env.ui.ns })
      end, function()
        detectors.inspect_manual(plain_buf, 0, { coach_ns = env.ui.ns })
      end, 20)
      report_stat("manual inspect (no parser)", miss_stat)
      A.truthy(miss_stat.cold_ms < BUDGET_MS, "missing parser cold < 5ms")
      A.truthy(miss_stat.max_ms < BUDGET_MS, "missing parser warm max < 5ms")

      pcall(vim.api.nvim_buf_delete, gen_buf, { force = true })
      pcall(vim.api.nvim_buf_delete, long_buf, { force = true })
      pcall(vim.api.nvim_buf_delete, plain_buf, { force = true })
    end,
  },

  {
    name = "perf_card_mw_lualine_and_health_budgets",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_isolated_env(ctx, "ui")
      local buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(env.repo, "Order.cs"))
      vim.bo[buf].filetype = "cs"
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "class Order { int Count = 4; }" })
      vim.api.nvim_set_current_buf(buf)

      -- 1. Predictive card open/render
      local card_stat = measure_cold_and_warm(ctx.clock, function()
        env.coach.open_practice_exercise("shipment", { bufnr = buf, lnum = 0, project_root = env.repo })
      end, function()
        env.coach.open_practice_exercise("shipment", { bufnr = buf, lnum = 0, project_root = env.repo })
      end, 20)
      report_stat("card open/render (shipment)", card_stat)
      A.truthy(card_stat.cold_ms < BUDGET_MS, string.format("card cold %.3fms >= %.1fms", card_stat.cold_ms, BUDGET_MS))
      A.truthy(card_stat.max_ms < BUDGET_MS, string.format("card warm max %.3fms >= %.1fms", card_stat.max_ms, BUDGET_MS))

      -- 2. Lualine badge & cond (cached)
      env.ui.publish_hints(buf, { { lnum = 0, col = 0, end_lnum = 0, end_col = 0 } })
      local badge_stat = measure_cold_and_warm(ctx.clock, function()
        env.ui.lualine_cond()
        env.ui.lualine_badge()
      end, function()
        env.ui.lualine_cond()
        env.ui.lualine_badge()
      end, 50)
      report_stat("lualine cond+badge (cached)", badge_stat)
      A.truthy(badge_stat.cold_ms < BUDGET_MS, "lualine cold < 5ms")
      A.truthy(badge_stat.max_ms < BUDGET_MS, "lualine warm max < 5ms")

      -- 3. Weekly review (`mw`, cached aggregate)
      local mw_stat = measure_cold_and_warm(ctx.clock, function()
        env.ui.open_weekly_review()
      end, function()
        env.ui.open_weekly_review()
      end, 20)
      report_stat("mw open_weekly_review (cached)", mw_stat)
      A.truthy(mw_stat.cold_ms < BUDGET_MS, string.format("mw cold %.3fms >= %.1fms", mw_stat.cold_ms, BUDGET_MS))
      A.truthy(mw_stat.max_ms < BUDGET_MS, string.format("mw warm max %.3fms >= %.1fms", mw_stat.max_ms, BUDGET_MS))

      -- 4. coach.health.check() (cached aggregate, zero blocking probes)
      local health_mod = require("coach.health")
      local health_stat = measure_cold_and_warm(ctx.clock, function()
        with_silent_health(function()
          health_mod.check()
        end)
      end, function()
        with_silent_health(function()
          health_mod.check()
        end)
      end, 20)
      report_stat("health.check (cached)", health_stat)
      A.truthy(health_stat.cold_ms < BUDGET_MS, string.format("health cold %.3fms >= %.1fms", health_stat.cold_ms, BUDGET_MS))
      A.truthy(health_stat.max_ms < BUDGET_MS, string.format("health warm max %.3fms >= %.1fms", health_stat.max_ms, BUDGET_MS))

      env.ui.close_window("test_done")
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end,
  },

  {
    name = "perf_10mib_backlog_and_stale_response",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_isolated_env(ctx, "backlog")

      -- Generate a synthetic 10 MiB events.jsonl outside timed sections.
      local target_bytes = 10 * 1024 * 1024
      local sample = vim.json.encode({
        schema_version = 1,
        event_id = "blk-000001",
        ts = "2026-12-01T12:00:00Z",
        ts_epoch = 1764590400,
        project_hash = "000000000000",
        mode = "study",
        event_type = "nudge_shown",
        rule_id = "CA2000",
        level = 0,
        max_level_viewed = 0,
        outcome = "open",
      }) .. "\n"
      local repeats = math.ceil(target_bytes / #sample)
      local chunk = string.rep(sample, 128)
      local f = assert(io.open(env.events_path, "wb"))
      local written = 0
      while written < target_bytes do
        f:write(chunk)
        written = written + #chunk
      end
      f:close()
      A.truthy(env.ledger.file_size_bytes(env.events_path) >= target_bytes, "10 MiB synthetic ledger created")

      -- Bounded cold summary read (report separately; must truncate & stay bounded!)
      env.ledger.invalidate_caches()
      local cold_t0 = ctx.clock.real_hrtime()
      local cold_sum = env.ledger.get_summary(false)
      local cold_ms = (ctx.clock.real_hrtime() - cold_t0) / 1e6
      A.eq(cold_sum.truncated, true, "10 MiB ledger triggers bounded cold read truncation")
      A.truthy(cold_sum.skipped_bytes > 0, "skipped_bytes > 0 reported")

      -- Warm cached reads (mw + summary + weekly + lualine) MUST be well below 5ms!
      local warm_stat = measure_cold_and_warm(ctx.clock, function()
        env.ui.open_weekly_review()
      end, function()
        env.ledger.get_summary(false)
        env.ledger.get_weekly_review()
        env.ui.open_weekly_review()
      end, 20)
      warm_stat.cold_ms = cold_ms
      report_stat("10MiB backlog (bounded cold+warm)", warm_stat)
      A.truthy(warm_stat.max_ms < BUDGET_MS, string.format("10MiB warm max %.3fms >= %.1fms", warm_stat.max_ms, BUDGET_MS))

      -- Stale response callback after generation bump is skipped cleanly in <5ms
      local buf = vim.api.nvim_create_buf(false, false)
      vim.bo[buf].buftype = ""
      vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(env.repo, "Stale.cs"))
      vim.bo[buf].filetype = "cs"
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "class Stale {}" })
      env.ui.close_window("test_stale")
      local stale_skips = 0
      local orig_sys = vim.system
      vim.system = function(_argv, _opts, cb)
        -- Simulate stale async completion arriving after generation moved on
        if cb then
          cb({ code = 0, stdout = "", stderr = "" })
        end
        return { kill = function() end }
      end
      local stale_stat = measure_cold_and_warm(ctx.clock, function()
        env.coach.save_scan(buf, { generation = -1, now = 1000, mode_override = "n", rel_path = "Stale.cs" }, function(_, reason)
          if reason == "stale" then stale_skips = stale_skips + 1 end
        end)
      end, function()
        env.coach.save_scan(buf, { generation = -1, now = 1000, mode_override = "n", rel_path = "Stale.cs" }, function(_, reason)
          if reason == "stale" then stale_skips = stale_skips + 1 end
        end)
      end, 20)
      vim.system = orig_sys
      ctx.wait_until(function()
        return stale_skips == 21
      end, 1000)
      A.eq(stale_skips, 21, "all stale callbacks skipped")
      A.eq(env.ui._is_window_open(), false, "stale callback never reopens window")
      report_stat("stale save callback skip", stale_stat, stale_skips)
      A.truthy(stale_stat.max_ms < BUDGET_MS, "stale callback skip < 5ms")

      env.ui.close_window("test_done")
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end,
  },

  {
    name = "perf_rag_500_chunks_20_queries_and_v2_fallback",
    fn = function(ctx)
      local A = ctx.assert
      local mentor = require("mentor-rag")
      local orig_notify = vim.notify
      vim.notify = function() end

      local ok, err = pcall(function()
        mentor.reset_state_for_tests()
        local base = ctx.storage.path("p19-rag-perf")
        local books_dir = vim.fs.joinpath(base, "books")
        local index_path = vim.fs.joinpath(base, "mentor-rag-index.json")
        local manifest_path = vim.fs.joinpath(books_dir, "manifest.json")
        vim.fn.mkdir(books_dir, "p")

        -- Build a synthetic corpus yielding 500 chunks of ~3000 chars each.
        local topics = {
          "disposal", "async", "nullability", "linq", "span",
          "threading", "streams", "exceptions", "structs", "generics",
        }
        local sections = {}
        local book_parts = {}
        local filler_sentence = "C# memory management, deterministic resource ownership, runtime bounds checking, and compiler diagnostics guide safe maintainable software engineering across .NET libraries. "
        local filler_block = string.rep(filler_sentence, 17) -- ~2850 chars per chunk

        for i = 1, 500 do
          local topic = topics[((i - 1) % #topics) + 1]
          local sec_id = string.format("sec-%03d", i)
          local heading = string.format("Section %03d %s pattern", i, topic)
          table.insert(sections, {
            section_id = sec_id,
            heading = heading,
            unit_ids = { "w01" },
            topic_ids = { "general" },
            locked = false,
            spoiler_safe = true,
          })
          table.insert(
            book_parts,
            string.format(
              "# %s\n\nTopic %s keyword_%03d explains %s behavior in detail. %s\n",
              heading,
              topic,
              i,
              topic,
              filler_block
            )
          )
        end

        local manifest = {
          schema_version = 1,
          revision = "r-perf",
          resources = {
            ["corpus.md"] = {
              resource_id = "res-corpus",
              revision = "r-perf",
              unit_ids = { "w01" },
              sections = sections,
            },
          },
        }
        local function write_text(path, content)
          vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
          local f = assert(io.open(path, "wb"))
          f:write(content)
          f:close()
        end
        write_text(vim.fs.joinpath(books_dir, "corpus.md"), table.concat(book_parts, "\n"))
        write_text(manifest_path, vim.json.encode(manifest))

        mentor.set_textbook_dir(books_dir)
        mentor.set_index_path(index_path)
        mentor.set_manifest_path(manifest_path)

        -- Raise max_file_bytes for the synthetic single-file 500-chunk corpus (~1.5 MiB).
        local idx, idx_err = mentor.index_textbooks({ max_file_bytes = 4 * 1024 * 1024, max_chunks = 600 })
        A.truthy(idx ~= nil and idx_err == nil, "synthetic 500-chunk index built")
        A.eq(idx.schema_version, 3, "index uses schema_version 3")
        A.truthy(#idx.chunks >= 500, "at least 500 chunks indexed (got " .. tostring(#idx.chunks) .. ")")

        local scope = { unit_id = "w01", revision = "r-perf", stage = "build" }
        local queries = {}
        for q = 1, 20 do
          local target = ((q * 23) % 500) + 1
          local topic = topics[((target - 1) % #topics) + 1]
          table.insert(queries, string.format("%s keyword_%03d pattern", topic, target))
        end

        -- Warm reload from disk JSON so the benchmark tests the persisted v3 index.
        mentor.reset_state_for_tests()
        mentor.set_textbook_dir(books_dir)
        mentor.set_index_path(index_path)
        mentor.set_manifest_path(manifest_path)

        -- Cold query loads index from disk.
        local cold_t0 = ctx.clock.real_hrtime()
        local cold_res = mentor.retrieve_authorized(queries[1], scope, { top_k = 3 })
        local cold_ms = (ctx.clock.real_hrtime() - cold_t0) / 1e6
        A.truthy(cold_res.ok, "cold query returned match on 500-chunk v3 index")

        -- 20 warm queries on precomputed v3 vectors.
        local samples = {}
        for q = 1, 20 do
          local t0 = ctx.clock.real_hrtime()
          local r = mentor.retrieve_authorized(queries[q], scope, { top_k = 3 })
          local ms = (ctx.clock.real_hrtime() - t0) / 1e6
          A.truthy(r.ok, "query #" .. q .. " matched on 500-chunk index")
          table.insert(samples, ms)
        end
        table.sort(samples)
        local p50 = (samples[10] + samples[11]) / 2
        local p95 = samples[19]
        local max_ms = samples[20]
        report_stat("RAG 500x3k (20 queries, v3)", {
          cold_ms = cold_ms,
          p50_ms = p50,
          p95_ms = p95,
          max_ms = max_ms,
          count = 20,
        })
        A.truthy(p50 < 15.0, string.format("RAG 500-chunk median %.3fms must be < 15ms", p50))

        -- Verify v2 index without vectors still works via lazy rebuild path.
        local v2_idx = vim.deepcopy(idx)
        v2_idx.schema_version = 2
        for _, c in ipairs(v2_idx.chunks) do
          c.vec = nil
          c.norm = nil
        end
        local v2_r1 = mentor.retrieve_authorized(queries[2], scope, { index = v2_idx, top_k = 3 })
        A.truthy(v2_r1.ok, "v2 index without vectors succeeds via lazy rebuild")
        local v2_t0 = ctx.clock.real_hrtime()
        local v2_r2 = mentor.retrieve_authorized(queries[3], scope, { index = v2_idx, top_k = 3 })
        local v2_warm_ms = (ctx.clock.real_hrtime() - v2_t0) / 1e6
        A.truthy(v2_r2.ok, "v2 index second query succeeds using lazily cached vectors")
        A.truthy(v2_warm_ms < 15.0, string.format("v2 index warm query %.3fms must be < 15ms", v2_warm_ms))
      end)

      vim.notify = orig_notify
      mentor.reset_state_for_tests()
      if not ok then
        error(err, 0)
      end
    end,
  },
}

return M
