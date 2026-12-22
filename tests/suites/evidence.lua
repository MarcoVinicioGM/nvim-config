-- tests/suites/evidence.lua
-- P05 evidence suite: verifies centralized attempt and assistance state across
-- coach/policy.lua, coach/ladder.lua, and coach/ledger.lua:
--   * Opaque episode & event IDs + strict nested practice validation
--   * Replay: L1, L2, L1, close, reopen, cache hit, stale analyzer, pass, duplicate callbacks
--   * Monotone assistance (L2 remains assisted); zero traces produce independent credit
--   * Immutable first attempts, explicit skips, and observed checks (docs / passing test)
--   * Denied or cancelled responses record no unseen answer; confirmed bypass w/ transport failure
--   * Two nearby findings (adjacent lines & same-line different columns) stay strictly distinct
--   * Separate terminal states & preserved historical legacy reads + out-of-order episode folding

local M = {}

local function write_lines(path, lines)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "wb"))
  for _, line in ipairs(lines) do
    f:write(line .. "\n")
  end
  f:close()
end

local function reset_p05(ctx, tag)
  local policy = require("coach.policy")
  local ladder = require("coach.ladder")
  local ledger = require("coach.ledger")

  ctx.clock.reset(1766349000)
  ctx.http.reset()
  policy.reset()
  ladder.reset_state_for_tests()

  local base = ctx.storage.path("p05_" .. tag)
  local personal_root = vim.fs.joinpath(base, "personal_app")
  local study_root = vim.fs.joinpath(personal_root, "study_lab")
  local data_dir = vim.fs.joinpath(base, "data")
  local cache_dir = vim.fs.joinpath(base, "cache")

  vim.fn.mkdir(personal_root, "p")
  vim.fn.mkdir(study_root, "p")
  vim.fn.mkdir(data_dir, "p")
  vim.fn.mkdir(cache_dir, "p")
  write_lines(vim.fs.joinpath(study_root, ".coach-study"), { "study" })

  policy.set_personal_roots({ personal_root })
  ledger.set_path(vim.fs.joinpath(data_dir, "events.jsonl"))
  ladder.set_cache_dir(cache_dir)
  ladder.set_clock(function()
    return ctx.clock.now()
  end)

  return {
    base = base,
    personal_root = personal_root,
    study_root = study_root,
    data_dir = data_dir,
    cache_dir = cache_dir,
    events_path = vim.fs.joinpath(data_dir, "events.jsonl"),
  }
end

local function flush_events(ctx, path, expected_count)
  local ok = ctx.wait_until(function()
    if vim.fn.filereadable(path) ~= 1 then
      return false
    end
    return #vim.fn.readfile(path) >= expected_count
  end, 500)
  return ok
end

local function assert_no_resolved_self_in_events(A, events, label)
  for idx, ev in ipairs(events) do
    A.neq(ev.event_type, "resolved_self", label .. ": event #" .. idx .. " must never emit resolved_self")
    A.neq(ev.outcome, "resolved_self", label .. ": event #" .. idx .. " outcome must never be resolved_self")
  end
end

M.tests = {
  {
    name = "opaque_episode_and_event_ids_and_practice_privacy",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_p05(ctx, "opaque_ids")
      local policy = require("coach.policy")
      local ladder = require("coach.ladder")
      local ledger = require("coach.ledger")

      local secret_path = vim.fs.joinpath(env.personal_root, "SuperSecretShipmentService.cs")
      local ep1 = ladder.new_episode({
        rule_id = "CA2000",
        project_root = env.personal_root,
        symbol = "SecretTokenSymbol",
        lnum = 42,
        mode = "study",
      })
      local ep2 = ladder.new_episode({
        rule_id = "CA2000",
        project_root = env.personal_root,
        lnum = 42,
        col = 12,
        mode = "study",
      })

      A.truthy(type(ep1.episode_id) == "string" and ep1.episode_id == ep1.id, "episode_id must match id")
      A.neq(ep1.episode_id, ep2.episode_id, "two episodes must get distinct opaque IDs")
      A.match(ep1.episode_id, "^[0-9a-f]+%-[0-9a-f]+%-%d+$", "episode_id must be opaque <install>-<session>-<seq>")
      A.falsy(ep1.episode_id:find("CA2000", 1, true), "episode_id must not contain rule_id")
      A.falsy(ep1.episode_id:find("Secret", 1, true), "episode_id must not contain symbol or filename")
      A.falsy(ep1.episode_id:find("1766349000", 1, true), "episode_id must not leak timestamp")
      A.falsy(ep1.episode_id:find(secret_path, 1, true), "episode_id must not contain path")

      local rec = ledger.build_record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "CA2000",
        level = 1,
        max_level_viewed = 1,
        outcome = "open",
        project_root = env.personal_root,
        practice = ladder.practice_snapshot(ep1),
      })
      A.match(rec.event_id, "^[0-9a-f]+%-[0-9a-f]+%-e%d+$", "event_id must be opaque <install>-<session>-e<seq>")
      local ok_val, val_err = policy.validate_event_record(rec)
      A.truthy(ok_val, "valid practice event must pass validate_event_record: " .. tostring(val_err))

      -- Strict validation must reject nested canaries inside `practice`.
      local bad_nested = vim.deepcopy(rec)
      bad_nested.practice.note = "CANARY_SECRET_PREDICTION"
      local ok_bad1, err_bad1 = policy.validate_event_record(bad_nested)
      A.falsy(ok_bad1, "extra nested key in practice must be rejected")
      A.match(err_bad1, "forbidden_practice_field:note", "rejection must pinpoint forbidden practice field")

      local bad_topic = vim.deepcopy(rec)
      bad_topic.practice.topic_id = "CANARY_CUSTOM_TOPIC"
      local ok_bad2, err_bad2 = policy.validate_event_record(bad_topic)
      A.falsy(ok_bad2, "non-allowlisted topic_id in practice must be rejected")
      A.match(err_bad2, "invalid_practice_topic_id", "rejection must pinpoint invalid topic_id")

      -- Sanitizer must strip canaries and never emit new `resolved_self`.
      local sanitized = ledger.build_record({
        mode = "study",
        event_type = "resolved_self",
        outcome = "resolved_self",
        rule_id = "CA2000",
        level = 1,
        max_level_viewed = 1,
        project_root = env.personal_root,
        practice = {
          episode_id = ep1.episode_id,
          seq = 1,
          topic_id = "CANARY_TOPIC",
          origin = "manual",
          attempt = "before_help",
          assistance = "unobserved",
          note = "CANARY_NOTE",
          prediction_text = "CANARY_PREDICTION",
        },
      })
      A.neq(sanitized.event_type, "resolved_self", "new records must never emit resolved_self event_type")
      A.neq(sanitized.outcome, "resolved_self", "new records must never emit resolved_self outcome")
      A.eq(sanitized.practice.note, nil, "canary note in practice must be stripped")
      A.eq(sanitized.practice.prediction_text, nil, "prediction text in practice must be stripped")
      A.eq(sanitized.practice.topic_id, "general", "non-catalog topic_id must coerce to general")
    end,
  },

  {
    name = "replay_l1_l2_l1_close_reopen_monotone_assistance",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_p05(ctx, "replay_monotone")
      local ladder = require("coach.ladder")
      local ledger = require("coach.ledger")
      local policy = require("coach.policy")

      -- Clean-line manual episode (uncued L1 stays unobserved, still zero independent credit)
      local clean_ep = ladder.new_episode({
        rule_id = "CA2000",
        origin = "manual",
        cued = false,
        mode = "study",
        project_root = env.study_root,
        lnum = 5,
      })
      ladder.reduce(clean_ep, { type = "open" })
      A.eq(clean_ep.view_level, 1, "clean open sets view_level = 1")
      A.eq(clean_ep.assistance, "unobserved", "clean-line uncued L1 stays unobserved")
      A.eq(clean_ep.independent_credit, false, "clean-line L1 never yields independent credit")

      -- Cued diagnostic episode: replay L1 -> L2 -> L1 -> redraw -> close -> reopen -> move_lines
      local ep = ladder.new_episode({
        rule_id = "CA2000",
        origin = "save",
        source = "roslyn",
        cued = true,
        analyzer_id = "roslyn",
        revision = 1,
        mode = "study",
        project_root = env.study_root,
        lnum = 10,
      })

      -- Step 1: Open at L1 (cued diagnostic -> conservative Studio `hint`)
      local r1 = ladder.reduce(ep, { type = "open" })
      A.eq(r1.status, "allowed", "L1 open allowed")
      A.eq(#r1.events, 1, "first L1 disclosure logs once")
      A.eq(ep.view_level, 1, "view_level = 1")
      A.eq(ep.max_level_viewed, 1, "max_level_viewed = 1")
      A.eq(ep.assistance, "hint", "cued L1 maps conservatively to hint")
      A.eq(ep.independent_credit, false, "cued L1 never yields independent credit")

      -- Redraw at L1 must NOT log a second reveal
      local r_redraw = ladder.reduce(ep, { type = "view", level = 1 })
      A.eq(#r_redraw.events, 0, "redraw at already-disclosed L1 must not log a reveal")

      -- Step 2: Escalate to L2 -> immediately `assisted`
      local r2 = ladder.reduce(ep, { type = "reveal", level = 2 })
      A.eq(r2.status, "allowed", "L2 reveal allowed")
      A.eq(#r2.events, 1, "first L2 disclosure logs once")
      A.eq(ep.view_level, 2, "view_level = 2")
      A.eq(ep.max_level_viewed, 2, "max_level_viewed = 2")
      A.eq(ep.assistance, "assisted", "L2 marks assisted immediately")

      -- Step 3: Navigate back to L1 -> view_level drops to 1, max_level_viewed & assistance remain assisted!
      local r3 = ladder.reduce(ep, { type = "view", level = 1 })
      A.eq(r3.status, "allowed", "stepping back to L1 allowed")
      A.eq(#r3.events, 0, "returning to already-disclosed L1 emits zero reveal events")
      A.eq(ep.view_level, 1, "view_level tracks current view (1)")
      A.eq(ep.max_level_viewed, 2, "max_level_viewed stays 2")
      A.eq(ep.assistance, "assisted", "L2 remains assisted after stepping back to L1")

      -- Step 4: Close card -> assistance & max_level_viewed preserved, terminal_state stays open
      local r4 = ladder.reduce(ep, { type = "close" })
      A.eq(r4.status, "allowed", "close allowed")
      A.eq(#r4.events, 0, "close emits zero reveal events")
      A.eq(ep.is_open, false, "card is closed")
      A.eq(ep.terminal_state, "open", "closing card does not terminate episode")
      A.eq(ep.max_level_viewed, 2, "close cannot lower max_level_viewed")
      A.eq(ep.assistance, "assisted", "L2 remains assisted after close")

      -- Step 5: Reopen card & move lines -> assistance still assisted, zero duplicate disclosure events
      local r5 = ladder.reduce(ep, { type = "reopen" })
      A.eq(r5.status, "allowed", "reopen allowed")
      A.eq(#r5.events, 0, "reopen emits zero duplicate reveal events")
      A.eq(ep.is_open, true, "card reopened")
      A.eq(ep.max_level_viewed, 2, "reopen cannot lower max_level_viewed")
      A.eq(ep.assistance, "assisted", "L2 remains assisted after reopen")

      ladder.reduce(ep, { type = "move_lines", lnum = 18, end_lnum = 18, revision = 2 })
      A.eq(ep.lnum, 18, "lines updated")
      A.eq(ep.assistance, "assisted", "moving lines cannot lower assistance")
      A.eq(policy.independent_credit_allowed(), false, "policy never allows independent credit in Neovim")

      -- Verify persisted events in ledger
      A.truthy(flush_events(ctx, env.events_path, 3), "events should flush to temp ledger")
      local persisted = ledger.read_events()
      assert_no_resolved_self_in_events(A, persisted, "replay_monotone")
      local folded = ledger.fold_episodes(persisted)
      local fep = folded.episodes[ep.episode_id]
      A.truthy(fep ~= nil, "folded episode present")
      A.eq(fep.assistance, "assisted", "folded episode retains assisted floor")
      A.eq(fep.max_level_viewed, 2, "folded episode retains max_level_viewed = 2")
      A.eq(fep.independent_credit, false, "folded episode never grants independent credit")
    end,
  },

  {
    name = "immutable_first_attempt_and_explicit_skip",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_p05(ctx, "attempts_skips")
      local ladder = require("coach.ladder")
      local ledger = require("coach.ledger")

      -- 1. First attempt committed before help -> contradicted -> retry matched -> first attempt stays contradicted!
      local ep = ladder.new_episode({
        rule_id = "CA2000",
        origin = "manual",
        cued = false,
        mode = "study",
        project_root = env.study_root,
        lnum = 10,
      })
      ladder.reduce(ep, { type = "open" })
      ladder.reduce(ep, {
        type = "attempt",
        has_prediction = true,
        has_mechanism = true,
        verdict = "contradicted",
        -- Ensure raw text is ignored/never persisted even if passed
        prediction_text = "CANARY_RAW_PREDICTION_TEXT",
      })

      A.eq(ep.attempt_state, "before_help", "first attempt before L2+ recorded as before_help")
      A.truthy(ep.first_attempt ~= nil, "first_attempt exists")
      A.eq(ep.first_attempt.before_help, true, "first_attempt.before_help = true")
      A.eq(ep.first_attempt.has_prediction, true, "first_attempt.has_prediction = true")
      A.eq(ep.first_attempt.has_mechanism, true, "first_attempt.has_mechanism = true")
      A.eq(ep.first_attempt.verdict, "contradicted", "first_attempt.verdict = contradicted")
      A.eq(ep.prediction_result, "contradicted", "prediction_result = contradicted")

      -- Retry after L2 clue succeeds -> latest_attempt updates, first_attempt stays IMMUTABLE!
      ladder.reduce(ep, { type = "reveal", level = 2 })
      ladder.reduce(ep, {
        type = "attempt",
        has_prediction = true,
        has_mechanism = true,
        verdict = "matched",
        passed = true,
      })

      A.eq(ep.attempt_count, 2, "attempt_count incremented to 2")
      A.eq(ep.latest_attempt.verdict, "matched", "latest_attempt tracks retry match")
      A.eq(ep.first_attempt.verdict, "contradicted", "first_attempt verdict MUST remain contradicted after retry")
      A.eq(ep.first_attempt.before_help, true, "first_attempt.before_help MUST remain immutable")
      A.eq(ep.prediction_result, "contradicted", "primary episode prediction_result remains failed first prediction")
      A.eq(ep.assistance, "assisted", "L2 assistance remains assisted")
      A.eq(ep.independent_credit, false, "retry never yields independent credit")

      -- Explicit skip after a committed attempt cannot erase first_attempt
      local skip_after = ladder.reduce(ep, { type = "skip" })
      A.eq(skip_after.changed, false, "skip after attempt is a no-op")
      A.eq(ep.attempt_state, "before_help", "skip cannot overwrite committed first attempt")
      A.eq(ep.first_attempt.verdict, "contradicted", "first_attempt untouched by later skip")

      -- 2. Explicit skip on a fresh episode unlocks L4 attempt gate without fabricating an attempt
      local ep_skip = ladder.new_episode({
        rule_id = "CA2000",
        origin = "manual",
        cued = false,
        mode = "work",
        project_root = env.personal_root,
        lnum = 20,
      })
      ladder.reduce(ep_skip, { type = "open" })

      local denied_l4 = ladder.reduce(ep_skip, {
        type = "reveal",
        level = 4,
        enforce_attempt_gate = true,
      })
      A.eq(denied_l4.denied, true, "L4 without attempt or skip must be denied")
      A.eq(denied_l4.status, "requires_attempt_or_skip", "denial status must be requires_attempt_or_skip")
      A.eq(ep_skip.max_level_viewed, 1, "denied L4 must not raise max_level_viewed")

      local sk = ladder.reduce(ep_skip, { type = "skip", reason = "learner_skipped" })
      A.eq(sk.changed, true, "explicit skip recorded")
      A.eq(ep_skip.skipped, true, "ep_skip.skipped = true")
      A.eq(ep_skip.attempt_state, "skipped", "ep_skip.attempt_state = skipped")
      A.eq(ep_skip.first_attempt, nil, "explicit skip must not fabricate first_attempt")
      A.eq(ep_skip.attempt_count, 0, "explicit skip keeps attempt_count = 0")

      local allowed_l4 = ladder.reduce(ep_skip, {
        type = "reveal",
        level = 4,
        enforce_attempt_gate = true,
      })
      A.eq(allowed_l4.denied, false, "L4 allowed after explicit skip")
      A.eq(ep_skip.max_level_viewed, 4, "L4 disclosed after skip")
      A.eq(ep_skip.assistance, "assisted", "L4 marks assisted")

      -- Verify raw prediction canary never hit disk
      A.truthy(flush_events(ctx, env.events_path, 4), "events should flush")
      local raw_disk = table.concat(vim.fn.readfile(env.events_path), "\n")
      A.falsy(raw_disk:find("CANARY_RAW_PREDICTION_TEXT", 1, true), "raw prediction text must never be written to ledger")
    end,
  },

  {
    name = "observed_checks_docs_and_pass_never_grant_independent_credit",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_p05(ctx, "checks_no_credit")
      local ladder = require("coach.ladder")
      local ledger = require("coach.ledger")

      -- 1. Documentation check alone leaves execution unrun AND transitions to assisted (L3)
      local ep_docs = ladder.new_episode({
        rule_id = "CA2000",
        origin = "manual",
        cued = false,
        mode = "study",
        project_root = env.study_root,
        lnum = 12,
      })
      ladder.reduce(ep_docs, { type = "open" })
      ladder.reduce(ep_docs, {
        type = "observe_check",
        check = "docs",
        execution = "passed", -- MUST be ignored for docs!
      })
      A.eq(ep_docs.execution_state, "not_run", "docs check alone MUST leave execution unrun")
      A.eq(ep_docs.assistance, "assisted", "opening/checking docs transitions to assisted (L3)")
      A.eq(ep_docs.max_level_viewed, 3, "docs check raises max_level_viewed to at least 3")
      A.eq(ep_docs.independent_credit, false, "docs check never yields independent credit")

      -- 2. Passing test records execution = passed, NEVER marks prediction matched or grants credit!
      local ep_pass = ladder.new_episode({
        rule_id = "CA2000",
        origin = "manual",
        cued = false,
        analyzer_id = "roslyn",
        revision = 1,
        mode = "study",
        project_root = env.study_root,
        lnum = 15,
      })
      ladder.reduce(ep_pass, { type = "open" })
      ladder.reduce(ep_pass, { type = "attempt", has_prediction = true, has_mechanism = true })
      A.eq(ep_pass.first_attempt.verdict, "not_run", "verdict starts not_run before check")

      ladder.reduce(ep_pass, {
        type = "observe_check",
        check = "test",
        execution = "passed",
      })
      A.eq(ep_pass.last_check, "test", "observed check kind = test")
      A.eq(ep_pass.execution_state, "passed", "test pass updates execution_state = passed")
      A.eq(ep_pass.prediction_result, "not_run", "passing test MUST NOT automatically mark prediction matched")
      A.eq(ep_pass.first_attempt.verdict, "not_run", "passing test MUST NOT mark first_attempt matched")
      A.eq(ep_pass.independent_credit, false, "passing test MUST NOT grant independent credit")

      -- Even after explicit self-recorded match + debugger check + fresh analyzer clear, NO independent credit!
      ladder.reduce(ep_pass, {
        type = "observe_check",
        check = "debugger",
        execution = "passed",
        verdict = "matched",
      })
      A.eq(ep_pass.first_attempt.verdict, "matched", "explicit verdict locks first_attempt")
      A.eq(ep_pass.independent_credit, false, "even matched prediction in Neovim grants zero independent credit")

      local term = ladder.reduce(ep_pass, {
        type = "terminate",
        terminal_state = "cleared",
        reason = "analyzer_confirmed_clear",
      })
      A.eq(term.terminal_state, "cleared", "terminal state is cleared")
      A.eq(term.outcome, "open", "unassisted clear emits v1 outcome=open, NEVER resolved_self")
      A.eq(ep_pass.independent_credit, false, "cleared episode has independent_credit = false")

      -- 3. Sweep across every assistance trace: ZERO traces produce independent credit or resolved_self
      local traces = {
        { name = "l1_cued_clear", cued = true, level = 1, mode = "study", expected_assistance = "hint", expected_outcome = "open" },
        { name = "l2_assisted_clear", cued = false, level = 2, mode = "study", expected_assistance = "assisted", expected_outcome = "resolved_guided" },
        { name = "l3_assisted_clear", cued = false, level = 3, mode = "study", expected_assistance = "assisted", expected_outcome = "resolved_guided" },
        { name = "l4_work_clear", cued = false, level = 4, mode = "work", expected_assistance = "assisted", expected_outcome = "resolved_guided" },
        { name = "l5_work_clear", cued = false, level = 5, mode = "work", confirmed = true, expected_assistance = "assisted", expected_outcome = "needed_answer" },
      }
      for _, tr in ipairs(traces) do
        local e = ladder.new_episode({
          rule_id = "CA2000",
          origin = "manual",
          cued = tr.cued,
          mode = tr.mode,
          project_root = (tr.mode == "study") and env.study_root or env.personal_root,
        })
        ladder.reduce(e, { type = "open" })
        if tr.level >= 2 then
          ladder.reduce(e, { type = "reveal", level = tr.level, confirmed = tr.confirmed })
        end
        local tr_term = ladder.reduce(e, { type = "terminate", terminal_state = "cleared" })
        A.eq(e.assistance, tr.expected_assistance, tr.name .. ": expected assistance")
        A.eq(tr_term.outcome, tr.expected_outcome, tr.name .. ": expected v1 outcome")
        A.eq(e.independent_credit, false, tr.name .. ": no trace produces independent credit")
        assert_no_resolved_self_in_events(A, tr_term.events, tr.name)
      end

      A.truthy(flush_events(ctx, env.events_path, 10), "trace events flush")
      local all = ledger.read_events()
      assert_no_resolved_self_in_events(A, all, "all_traces")
      local folded = ledger.fold_episodes(all)
      for eid, fep in pairs(folded.episodes) do
        A.eq(fep.independent_credit, false, "folded trace " .. eid .. " must have independent_credit = false")
      end
    end,
  },

  {
    name = "cache_hit_session_only_exact_key_and_policy_gated",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_p05(ctx, "cache_hit")
      local ladder = require("coach.ladder")
      local policy = require("coach.policy")

      local snippet_a = "var sw = new StreamWriter(\"a.txt\"); // comment A"
      local snippet_b = "var sw = new StreamWriter(\"a.txt\"); // comment B"
      local other_root = ctx.storage.path("p05_cache_hit_other_root")
      vim.fn.mkdir(other_root, "p")

      local opts_a = {
        canonical_root = env.personal_root,
        policy_version = policy.get_policy_version(),
        endpoint = "https://openrouter.ai/api/v1",
        model = "flash",
      }
      ladder.cache_set("CA2000", 5, snippet_a, "```csharp\nusing var sw = new StreamWriter(\"a.txt\");\n```", "flash", opts_a)

      -- Zero files written to disk cache dir!
      local disk_files = vim.fn.globpath(env.cache_dir, "*", false, true)
      A.eq(#disk_files, 0, "session cache MUST NOT persist answers to disk")

      -- Exact hit succeeds in memory
      local hit = ladder.cache_get("CA2000", 5, snippet_a, opts_a)
      A.truthy(hit ~= nil, "exact session cache hit must succeed")

      -- No comment stripping: changing comment must MISS
      A.eq(ladder.cache_get("CA2000", 5, snippet_b, opts_a), nil, "comment change must miss session cache")

      -- No cross-root reuse
      A.eq(
        ladder.cache_get("CA2000", 5, snippet_a, vim.tbl_extend("force", opts_a, { canonical_root = other_root })),
        nil,
        "different root must miss session cache"
      )

      -- Different endpoint/model/level/policy_version must MISS
      A.eq(
        ladder.cache_get("CA2000", 5, snippet_a, vim.tbl_extend("force", opts_a, { model = "deep" })),
        nil,
        "different model must miss session cache"
      )
      A.eq(
        ladder.cache_get("CA2000", 5, snippet_a, vim.tbl_extend("force", opts_a, { policy_version = opts_a.policy_version + 1 })),
        nil,
        "different policy_version must miss session cache"
      )

      -- Policy gate on cache hit: study mode refuses L5 even on cache hit (records NO unseen answer!)
      local study_ep = ladder.new_episode({
        rule_id = "CA2000",
        mode = "study",
        project_root = env.study_root,
        canonical_root = env.personal_root,
      })
      local study_res, study_err = nil, nil
      ladder.fetch_escalation(study_ep, 5, snippet_a, { confirmed = true, endpoint = opts_a.endpoint, model = "flash" }, function(r, e)
        study_res, study_err = r, e
      end)
      A.eq(study_res, nil, "study mode must refuse L5 cache hit")
      A.eq(study_err, "refused_study_mode", "refusal code must be refused_study_mode")
      A.eq(study_ep.answer_disclosed, false, "refused L5 cache hit must record no unseen answer")
      A.eq(study_ep.max_level_viewed, 0, "refused L5 cache hit must not raise max_level_viewed")

      -- Work mode WITHOUT affirmative confirmation refuses L5 even on cache hit!
      local work_ep = ladder.new_episode({
        rule_id = "CA2000",
        mode = "work",
        project_root = env.personal_root,
        canonical_root = env.personal_root,
      })
      ladder.reduce(work_ep, { type = "open" })
      local unconf_res, unconf_err = nil, nil
      ladder.fetch_escalation(work_ep, 5, snippet_a, { confirmed = false, endpoint = opts_a.endpoint, model = "flash" }, function(r, e)
        unconf_res, unconf_err = r, e
      end)
      A.eq(unconf_res, nil, "unconfirmed L5 cache hit must be denied")
      A.eq(unconf_err, "requires_confirmation", "unconfirmed L5 cache hit must require confirmation")
      A.eq(work_ep.answer_disclosed, false, "unconfirmed L5 cache hit records no unseen answer")
      A.eq(work_ep.max_level_viewed, 1, "unconfirmed L5 cache hit leaves max_level_viewed at 1")

      -- Work mode WITH affirmative confirmation allows L5 cache hit and marks assisted + answer_disclosed
      local conf_res, conf_err = nil, nil
      ladder.fetch_escalation(work_ep, 5, snippet_a, { confirmed = true, endpoint = opts_a.endpoint, model = "flash" }, function(r, e)
        conf_res, conf_err = r, e
      end)
      A.eq(conf_err, nil, "confirmed work L5 cache hit succeeds")
      A.truthy(conf_res and conf_res.cached == true, "returned cached result")
      A.eq(work_ep.answer_disclosed, true, "confirmed L5 cache hit marks answer_disclosed")
      A.eq(work_ep.assistance, "assisted", "confirmed L5 cache hit marks assisted")
      A.eq(work_ep.max_level_viewed, 5, "confirmed L5 cache hit raises max_level_viewed = 5")

      -- Re-viewing L1 after cache hit cannot lower assistance
      ladder.reduce(work_ep, { type = "view", level = 1 })
      A.eq(work_ep.assistance, "assisted", "assistance stays assisted after stepping back from cache hit")
      A.eq(work_ep.max_level_viewed, 5, "max_level_viewed stays 5 after stepping back from cache hit")
    end,
  },

  {
    name = "denied_cancelled_failed_streaming_bypass_and_duplicate_callbacks",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_p05(ctx, "callbacks_and_cancels")
      local ladder = require("coach.ladder")
      local policy = require("coach.policy")

      -- 1. Cancelled before display -> late token & completion callbacks record NO unseen answer
      local ep1 = ladder.new_episode({
        rule_id = "CA2000",
        mode = "work",
        project_root = env.personal_root,
      })
      ladder.reduce(ep1, { type = "open" })
      local req = ladder.reduce(ep1, { type = "request_reveal", level = 5, confirmed = true })
      A.eq(req.status, "pending", "request_reveal starts pending")
      A.eq(#req.events, 0, "request itself emits zero reveal events")
      A.eq(ep1.answer_disclosed, false, "pending request has not disclosed answer")
      A.eq(ep1.max_level_viewed, 1, "pending request does not elevate max_level_viewed")

      ladder.reduce(ep1, { type = "cancel_reveal", request_id = req.request_id, reason = "user_cancelled" })
      local late_tok = ladder.reduce(ep1, { type = "reveal_token", request_id = req.request_id, token = "using var x;" })
      local late_done = ladder.reduce(ep1, { type = "complete_reveal", request_id = req.request_id, text = "using var x;" })
      A.eq(late_tok.denied, true, "late token after cancel must be rejected")
      A.eq(late_done.denied, true, "late completion after cancel must be rejected")
      A.eq(ep1.answer_disclosed, false, "cancelled response MUST record no unseen answer")
      A.eq(ep1.max_level_viewed, 1, "cancelled response MUST not raise max_level_viewed")
      A.eq(ep1.assistance, "unobserved", "cancelled response MUST not raise assistance")

      -- 2. Streaming reveal via fetch_escalation: first token logs ONCE; extra tokens & duplicate callbacks emit ZERO extras
      local ep2 = ladder.new_episode({
        rule_id = "CA2000",
        mode = "work",
        project_root = env.personal_root,
      })
      ladder.reduce(ep2, { type = "open" })

      local captured_transport = nil
      local cb_calls = 0
      ladder.fetch_escalation(ep2, 5, "var s = new FileStream(...);", {
        confirmed = true,
        transport = function(t_opts)
          captured_transport = t_opts
        end,
      }, function()
        cb_calls = cb_calls + 1
      end)

      A.truthy(captured_transport ~= nil, "mock transport invoked")
      A.eq(ep2.answer_disclosed, false, "not disclosed before first streamed token")

      local seq_before = ep2.seq
      captured_transport.on_delta("using ", "using ")
      A.eq(ep2.answer_disclosed, true, "first streamed token marks answer_disclosed")
      A.eq(ep2.assistance, "assisted", "first streamed token marks assisted")
      A.eq(ep2.max_level_viewed, 5, "first streamed token raises max_level_viewed = 5")
      A.eq(ep2.seq, seq_before + 1, "first streamed token logs exactly once")

      -- Subsequent streamed tokens + completion + duplicate callback fire zero extra logs
      captured_transport.on_delta("var s = ...", "using var s = ...;")
      captured_transport.on_delta(";", "using var s = ...;;")
      captured_transport.callback({ text = "using var s = ...;;" }, nil, { cost = 0.001 })
      captured_transport.callback({ text = "using var s = ...;;" }, nil, { cost = 0.001 })
      A.eq(ep2.seq, seq_before + 1, "subsequent tokens and duplicate callbacks must not double-log")
      A.eq(cb_calls, 1, "duplicate transport callback must only invoke caller once")

      -- Explicit callback_id deduplication on reducer
      local d1 = ladder.reduce(ep2, { type = "attempt", callback_id = "cb-attempt-1", has_prediction = true })
      local d2 = ladder.reduce(ep2, { type = "attempt", callback_id = "cb-attempt-1", has_prediction = true })
      A.eq(#d1.events, 1, "first callback emits event")
      A.eq(d2.status, "duplicate_ignored", "duplicate callback_id is ignored")
      A.eq(#d2.events, 0, "duplicate callback_id emits zero events")

      -- 3. Confirmed bypass with transport failure -> marks assisted & bypass_confirmed WITHOUT claiming answer seen!
      local ep_byp = ladder.new_episode({
        rule_id = "CA2000",
        mode = "work",
        project_root = env.personal_root,
      })
      ladder.reduce(ep_byp, { type = "open" })
      local byp_denied = ladder.reduce(ep_byp, { type = "bypass", confirmed = false })
      A.eq(byp_denied.denied, true, "unconfirmed bypass denied")
      A.eq(ep_byp.bypass_confirmed, false, "unconfirmed bypass not recorded")

      local byp_fail = ladder.reduce(ep_byp, { type = "bypass", confirmed = true, transport_failed = true })
      A.eq(byp_fail.denied, false, "confirmed bypass recorded even on transport failure")
      A.eq(#byp_fail.events, 1, "bypass logged once")
      A.eq(ep_byp.bypass_confirmed, true, "bypass_confirmed = true")
      A.eq(ep_byp.bypass_transport_failed, true, "bypass_transport_failed = true")
      A.eq(ep_byp.assistance, "assisted", "confirmed bypass disqualifies practice attempt (assisted)")
      A.eq(ep_byp.answer_disclosed, false, "failed bypass MUST NOT claim an answer was seen")
      A.eq(ep_byp.max_level_viewed, 1, "failed bypass MUST NOT falsely raise max_level_viewed to 5")

      -- 4. Lost/pending record -> unknown (and monotone when already assisted)
      local ep_lost = ladder.new_episode({ rule_id = "CA2000", mode = "study", project_root = env.study_root })
      ladder.reduce(ep_lost, { type = "record_lost" })
      A.eq(ep_lost.record_unknown, true, "record_lost marks record_unknown")
      A.eq(ep_lost.assistance, "unknown", "lost record yields unknown, never none")
      ladder.reduce(ep_lost, { type = "reveal", level = 2 })
      ladder.reduce(ep_lost, { type = "record_lost" })
      A.eq(ep_lost.assistance, "assisted", "lost record after L2 cannot lower assistance below assisted")

      -- 5. Switching mode from study -> work closes active study attempt as `closed_practice`
      --    and cancels pending reveals without undoing help or granting export rights!
      local unknown_root = ctx.storage.path("p05_unknown_root")
      vim.fn.mkdir(unknown_root, "p")
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(env.study_root, "Lab.cs"))
      local active = ladder.process_findings(buf, {
        { rule_id = "CA2000", lnum = 3, col = 4, end_lnum = 3, end_col = 20, anchor = "a1" },
      }, {
        project_root = env.study_root,
        mode = "study",
        analyzer_id = "roslyn",
        revision = 1,
      })
      local study_ep = active[1]
      ladder.reduce(study_ep, { type = "open" })
      ladder.reduce(study_ep, { type = "reveal", level = 2 })
      local pend = ladder.reduce(study_ep, { type = "request_reveal", level = 4, rule = { allow_skeleton = true }, enforce_attempt_gate = false })
      A.eq(pend.status, "pending", "pending L4 skeleton started")

      ladder.set_mode("work", { root = env.study_root })
      A.eq(study_ep.terminal_state, "closed_practice", "switching study -> work closes active study episode as closed_practice")
      A.eq(study_ep.assistance, "assisted", "mode switch cannot undo prior L2 assistance")
      A.eq(study_ep.pending_reveals[pend.request_id].status, "cancelled", "mode switch cancels pending reveals")

      -- Switching to work on an unknown root still never grants export/AI rights in policy
      local ai_auth = policy.authorize_ai_request({ path = vim.fs.joinpath(unknown_root, "X.cs") })
      A.eq(ai_auth.allowed, false, "work mode switch never grants export/AI rights on unknown root")
      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "stale_analyzer_and_separate_terminal_states",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_p05(ctx, "stale_and_terminals")
      local ladder = require("coach.ladder")

      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(env.study_root, "Export.cs"))

      local active = ladder.process_findings(buf, {
        { rule_id = "CA2000", lnum = 10, col = 4, end_lnum = 10, end_col = 30, anchor = "w1" },
      }, {
        project_root = env.study_root,
        mode = "study",
        analyzer_id = "roslyn",
        revision = 5,
      })
      A.eq(#active, 1, "one active episode created")
      local ep = active[1]
      ladder.reduce(ep, { type = "open" })
      ladder.reduce(ep, { type = "reveal", level = 2 })

      -- 1. Stale analyzer flag -> ignored, episode stays open & assisted!
      local r_stale1 = ladder.reconcile_findings(buf, {}, {
        analyzer_id = "roslyn",
        revision = 6,
        stale_analyzer = true,
      })
      A.eq(#r_stale1, 0, "stale_analyzer=true must not close episode")
      A.eq(ep.terminal_state, "open", "episode remains open after stale analyzer")
      A.eq(ep.assistance, "assisted", "assistance preserved after stale analyzer")

      -- 2. Older revision (< ep.revision) -> ignored!
      local r_stale2 = ladder.reconcile_findings(buf, {}, {
        analyzer_id = "roslyn",
        revision = 4,
        analyzer_fresh = true,
      })
      A.eq(#r_stale2, 0, "older revision must not close episode")
      A.eq(ep.terminal_state, "open", "episode remains open on older revision")

      -- 3. Same revision (== ep.revision) -> ignored!
      local r_same = ladder.reconcile_findings(buf, {}, {
        analyzer_id = "roslyn",
        revision = 5,
        analyzer_fresh = true,
      })
      A.eq(#r_same, 0, "same revision cannot prove absence")
      A.eq(ep.terminal_state, "open", "episode remains open on same revision")

      -- 4. Different analyzer_id -> ignored!
      local r_other = ladder.reconcile_findings(buf, {}, {
        analyzer_id = "other_analyzer",
        revision = 6,
        analyzer_fresh = true,
      })
      A.eq(#r_other, 0, "mismatched analyzer cannot clear roslyn episode")
      A.eq(ep.terminal_state, "open", "episode remains open on mismatched analyzer")

      -- 5. Comparable newer revision from SAME fresh analyzer -> `cleared` (v1 `resolved_guided` since L2 assisted!)
      local r_clear = ladder.reconcile_findings(buf, {}, {
        analyzer_id = "roslyn",
        revision = 6,
        analyzer_fresh = true,
      })
      A.eq(#r_clear, 1, "fresh newer revision from same analyzer clears episode")
      A.eq(r_clear[1].terminal_state, "cleared", "terminal_state = cleared")
      A.eq(r_clear[1].outcome, "resolved_guided", "assisted clear projects to v1 resolved_guided")
      A.eq(ep.terminal_state, "cleared", "ep.terminal_state = cleared")
      A.eq(ep.assistance, "assisted", "L2 remains assisted after clear")
      A.eq(ep.independent_credit, false, "cleared episode has zero independent credit")

      -- Duplicate terminal transition is a no-op
      local dup_term = ladder.reduce(ep, { type = "terminate", terminal_state = "dismissed_fp" })
      A.eq(dup_term.status, "already_terminal", "second terminal transition ignored")
      A.eq(ep.terminal_state, "cleared", "terminal_state remains immutable once terminal")

      -- 6. Verify all other separate terminal states: analyzer_lost -> unknown, expired, unloaded, dismissed_fp, dismissed_known
      local active2 = ladder.process_findings(buf, {
        { rule_id = "CA1001", lnum = 20, col = 2, end_lnum = 20, end_col = 25, anchor = "f_lost" },
      }, {
        project_root = env.study_root,
        mode = "study",
        analyzer_id = "roslyn",
        revision = 10,
        ignore_cooldown = true,
      })
      local ep_lost = active2[1]
      local r_lost = ladder.reconcile_findings(buf, {}, { analyzer_id = "roslyn", analyzer_lost = true })
      A.eq(#r_lost, 1, "analyzer_lost terminates active episode")
      A.eq(ep_lost.terminal_state, "unknown", "analyzer_lost yields terminal_state = unknown")
      A.eq(r_lost[1].outcome, "open", "unknown terminal emits v1 outcome = open")

      -- Expired after TTL (15 min + 1s)
      local active3 = ladder.process_findings(buf, {
        { rule_id = "CA1001", lnum = 25, col = 2, end_lnum = 25, end_col = 25, anchor = "f_exp" },
      }, {
        project_root = env.study_root,
        mode = "study",
        analyzer_id = "roslyn",
        revision = 11,
        ignore_cooldown = true,
      })
      local ep_exp = active3[1]
      ctx.clock.advance(15 * 60 + 5)
      local r_exp = ladder.reconcile_findings(buf, {}, {
        analyzer_id = "roslyn",
        revision = 12,
        analyzer_fresh = true,
      })
      A.eq(#r_exp, 1, "expired episode closed")
      A.eq(ep_exp.terminal_state, "expired", "TTL expiry yields terminal_state = expired")

      -- Dismissed FP vs Dismissed Known
      local ep_fp = ladder.new_episode({ rule_id = "CA2000", bufnr = buf, project_root = env.study_root, lnum = 30 })
      local ep_kn = ladder.new_episode({ rule_id = "CA1001", bufnr = buf, project_root = env.study_root, lnum = 35 })
      ladder.dismiss(ep_fp, "occurrence", "fp")
      ladder.dismiss(ep_kn, "occurrence", "known")
      A.eq(ep_fp.terminal_state, "dismissed_fp", "fp dismissal has terminal_state = dismissed_fp")
      A.eq(ep_kn.terminal_state, "dismissed_known", "known dismissal has terminal_state = dismissed_known")

      -- Buffer unload -> unloaded
      local active4 = ladder.process_findings(buf, {
        { rule_id = "CA2000", lnum = 40, col = 2, end_lnum = 40, end_col = 20, anchor = "f_unload" },
      }, {
        project_root = env.study_root,
        mode = "study",
        analyzer_id = "roslyn",
        revision = 13,
        ignore_cooldown = true,
      })
      local ep_unl = active4[1]
      ladder.clear_buffer(buf)
      A.eq(ep_unl.terminal_state, "unloaded", "clear_buffer yields terminal_state = unloaded")

      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "two_nearby_findings_stay_distinct",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_p05(ctx, "nearby_distinct")
      local ladder = require("coach.ladder")

      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(env.study_root, "Batch.cs"))

      -- Two findings of the SAME rule 1 line apart + a third on the SAME line at a different column!
      local f1 = { rule_id = "CA2000", lnum = 10, col = 4, end_lnum = 10, end_col = 25, anchor = "streamA" }
      local f2 = { rule_id = "CA2000", lnum = 11, col = 4, end_lnum = 11, end_col = 25, anchor = "streamB" }
      local f3 = { rule_id = "CA2000", lnum = 10, col = 30, end_lnum = 10, end_col = 52, anchor = "streamC" }

      local active = ladder.process_findings(buf, { f1, f2, f3 }, {
        project_root = env.study_root,
        mode = "study",
        analyzer_id = "roslyn",
        revision = 1,
        ignore_cooldown = true,
        max_per_save = 5,
      })
      A.eq(#active, 3, "all three nearby/same-line findings must create distinct active episodes")

      local ep1, ep2, ep3 = active[1], active[2], active[3]
      A.neq(ep1.episode_id, ep2.episode_id, "adjacent-line findings have distinct episode IDs")
      A.neq(ep1.episode_id, ep3.episode_id, "same-line findings have distinct episode IDs")
      A.neq(ep2.episode_id, ep3.episode_id, "finding 2 and 3 have distinct episode IDs")
      A.neq(ep1.finding_key, ep2.finding_key, "adjacent-line findings have distinct finding keys")
      A.neq(ep1.finding_key, ep3.finding_key, "same-line findings have distinct finding keys")

      -- Escalate ONLY ep1 to L2; ep2 and ep3 MUST remain unobserved at L0!
      ladder.reduce(ep1, { type = "open" })
      ladder.reduce(ep1, { type = "reveal", level = 2 })
      A.eq(ep1.assistance, "assisted", "ep1 is assisted at L2")
      A.eq(ep2.assistance, "unobserved", "nearby ep2 must stay unobserved")
      A.eq(ep2.max_level_viewed, 0, "nearby ep2 max_level_viewed stays 0")
      A.eq(ep3.assistance, "unobserved", "same-line ep3 must stay unobserved")

      -- Fresh analyzer clears ONLY f1 while f2 and f3 remain -> MUST NOT steal f2 or f3 to keep ep1 alive!
      local closed = ladder.reconcile_findings(buf, { f2, f3 }, {
        analyzer_id = "roslyn",
        revision = 2,
        analyzer_fresh = true,
      })
      A.eq(#closed, 1, "exactly one episode (ep1) should clear")
      A.eq(closed[1].episode.episode_id, ep1.episode_id, "cleared episode must be ep1")
      A.eq(ep1.terminal_state, "cleared", "ep1 is cleared")
      A.eq(ep2.terminal_state, "open", "nearby ep2 remains open and distinct")
      A.eq(ep3.terminal_state, "open", "same-line ep3 remains open and distinct")

      -- Occurrence dismissal of ep2 must NOT dismiss ep3!
      ladder.dismiss(ep2, "occurrence", "known")
      A.eq(ep2.terminal_state, "dismissed_known", "ep2 dismissed")
      A.eq(ep3.terminal_state, "open", "ep3 unaffected by ep2 occurrence dismissal")
      local remaining = ladder.get_episodes(buf)
      A.eq(#remaining, 1, "only ep3 remains active")
      A.eq(remaining[1].episode_id, ep3.episode_id, "remaining active episode is ep3")

      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "preserve_historical_reads_and_out_of_order_fold",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_p05(ctx, "historical_and_fold")
      local ledger = require("coach.ledger")
      local policy = require("coach.policy")

      local now = ctx.clock.now()
      local ep_id = policy.new_episode_id(99, env.data_dir)
      local phash = policy.project_hash(env.study_root)

      -- Mix historical v3 rows (resolved_self, hint_escalated, sample_events.json style)
      -- with out-of-order v4 practice rows + duplicate event_id!
      local rows = {
        -- Historical v3 records (no `practice` object)
        vim.json.encode({
          schema_version = 1,
          event_id = "fixture-0001",
          ts = os.date("!%Y-%m-%dT%H:%M:%SZ", now - 3600),
          project_hash = phash,
          mode = "study",
          event_type = "hint_escalated",
          rule_id = "CA2000",
          level = 2,
          max_level_viewed = 2,
          outcome = "open",
        }),
        vim.json.encode({
          schema_version = 1,
          event_id = "ev-legacy-0002",
          ts = os.date("!%Y-%m-%dT%H:%M:%SZ", now - 1800),
          ts_epoch = now - 1800,
          project_hash = phash,
          mode = "study",
          event_type = "resolved_self",
          rule_id = "CA2000",
          level = 1,
          max_level_viewed = 2,
          outcome = "resolved_self",
        }),
        -- Out-of-order v4 practice events for ep_id: seq 3 (L1 view), seq 1 (L1 open + attempt),
        -- seq 2 (L2 assisted), duplicate of seq 2, seq 4 (test pass), seq 5 (cleared)
        vim.json.encode({
          schema_version = 1,
          event_id = "ev-v4-seq3",
          ts = os.date("!%Y-%m-%dT%H:%M:%SZ", now - 300),
          ts_epoch = now - 300,
          project_hash = phash,
          mode = "study",
          event_type = "hint_shown",
          rule_id = "CA2000",
          level = 1,
          max_level_viewed = 2,
          outcome = "open",
          practice = {
            episode_id = ep_id,
            seq = 3,
            topic_id = "gc-non-determinism",
            unit_id = "w04",
            origin = "manual",
            attempt = "before_help",
            assistance = "assisted",
            check = "none",
            result = "not_run",
            terminal_state = "open",
          },
        }),
        vim.json.encode({
          schema_version = 1,
          event_id = "ev-v4-seq1",
          ts = os.date("!%Y-%m-%dT%H:%M:%SZ", now - 500),
          ts_epoch = now - 500,
          project_hash = phash,
          mode = "study",
          event_type = "self_explanation",
          rule_id = "CA2000",
          level = 1,
          max_level_viewed = 1,
          outcome = "open",
          practice = {
            episode_id = ep_id,
            seq = 1,
            topic_id = "gc-non-determinism",
            unit_id = "w04",
            origin = "manual",
            attempt = "before_help",
            assistance = "unobserved",
            check = "none",
            result = "not_run",
            first_attempt_before_help = true,
            first_attempt_has_prediction = true,
            first_attempt_has_mechanism = true,
            first_attempt_verdict = "contradicted",
            terminal_state = "open",
          },
        }),
        vim.json.encode({
          schema_version = 1,
          event_id = "ev-v4-seq2",
          ts = os.date("!%Y-%m-%dT%H:%M:%SZ", now - 400),
          ts_epoch = now - 400,
          project_hash = phash,
          mode = "study",
          event_type = "hint_shown",
          rule_id = "CA2000",
          level = 2,
          max_level_viewed = 2,
          outcome = "open",
          practice = {
            episode_id = ep_id,
            seq = 2,
            topic_id = "gc-non-determinism",
            unit_id = "w04",
            origin = "manual",
            attempt = "before_help",
            assistance = "assisted",
            check = "none",
            result = "not_run",
            terminal_state = "open",
          },
        }),
        -- Duplicate event_id of seq 2
        vim.json.encode({
          schema_version = 1,
          event_id = "ev-v4-seq2",
          ts = os.date("!%Y-%m-%dT%H:%M:%SZ", now - 400),
          ts_epoch = now - 400,
          project_hash = phash,
          mode = "study",
          event_type = "hint_shown",
          rule_id = "CA2000",
          level = 2,
          max_level_viewed = 2,
          outcome = "open",
          practice = {
            episode_id = ep_id,
            seq = 2,
            topic_id = "gc-non-determinism",
            unit_id = "w04",
            origin = "manual",
            attempt = "before_help",
            assistance = "assisted",
            check = "none",
            result = "not_run",
            terminal_state = "open",
          },
        }),
        vim.json.encode({
          schema_version = 1,
          event_id = "ev-v4-seq4",
          ts = os.date("!%Y-%m-%dT%H:%M:%SZ", now - 200),
          ts_epoch = now - 200,
          project_hash = phash,
          mode = "study",
          event_type = "hint_shown",
          rule_id = "CA2000",
          level = 1,
          max_level_viewed = 2,
          outcome = "open",
          practice = {
            episode_id = ep_id,
            seq = 4,
            topic_id = "gc-non-determinism",
            unit_id = "w04",
            origin = "manual",
            attempt = "before_help",
            assistance = "unobserved", -- out-of-order/lower attempt MUST NOT lower folded assistance!
            check = "test",
            execution = "passed",
            result = "not_run",
            first_attempt_verdict = "matched", -- MUST NOT overwrite earlier contradicted first_attempt_verdict!
            terminal_state = "open",
          },
        }),
        vim.json.encode({
          schema_version = 1,
          event_id = "ev-v4-seq5",
          ts = os.date("!%Y-%m-%dT%H:%M:%SZ", now - 100),
          ts_epoch = now - 100,
          project_hash = phash,
          mode = "study",
          event_type = "episode_resolved",
          rule_id = "CA2000",
          level = 1,
          max_level_viewed = 2,
          outcome = "resolved_guided",
          practice = {
            episode_id = ep_id,
            seq = 5,
            topic_id = "gc-non-determinism",
            unit_id = "w04",
            origin = "manual",
            attempt = "before_help",
            assistance = "assisted",
            check = "test",
            execution = "passed",
            result = "not_run",
            terminal_state = "cleared",
          },
        }),
      }
      write_lines(env.events_path, rows)

      -- 1. Historical reads preserved intact
      local read_raw = ledger.read_events(nil, { annotate_legacy = true })
      A.eq(#read_raw, 8, "all 8 raw JSONL rows preserved on read")
      A.eq(read_raw[1].event_id, "fixture-0001", "legacy fixture row preserved")
      A.eq(read_raw[1].legacy, true, "legacy hint_escalated row labeled legacy")
      A.eq(read_raw[2].event_type, "resolved_self", "historical resolved_self preserved on read")
      A.eq(read_raw[2].legacy, true, "historical resolved_self labeled legacy")
      A.eq(read_raw[3].legacy, false, "v4 practice row not labeled legacy")

      -- 2. Summary reads historical data cleanly + separates legacy_resolved_self + zero independent credit
      local summary = ledger.get_summary(true)
      A.eq(summary.totals.legacy_events, 2, "2 legacy events counted")
      A.eq(summary.totals.legacy_resolved_self_7d, 1, "legacy resolved_self labeled separately")
      A.eq(summary.totals.cleared_7d, 1, "v4 cleared terminal counted")
      A.eq(summary.totals.assisted_episodes_7d, 1, "assisted episode counted")
      A.eq(summary.totals.independent_credit_7d, 0, "independent_credit_7d is always 0")

      -- 3. Out-of-order folding by (episode_id, seq) with deduplication & monotonicity
      local folded = ledger.fold_episodes(read_raw)
      A.eq(#folded.legacy_events, 2, "legacy rows kept separate from folded episodes")
      local fep = folded.episodes[ep_id]
      A.truthy(fep ~= nil, "folded practice episode exists")
      A.eq(fep.event_count, 5, "duplicate event_id ev-v4-seq2 deduplicated (6 -> 5)")
      A.eq(fep.view_level, 1, "view_level reflects highest seq (1)")
      A.eq(fep.max_level_viewed, 2, "max_level_viewed stays 2 monotonically")
      A.eq(fep.assistance, "assisted", "out-of-order fold preserves assisted floor")
      A.eq(fep.first_attempt_before_help, true, "first_attempt_before_help preserved")
      A.eq(fep.first_attempt_verdict, "contradicted", "immutable first_attempt_verdict preserved despite later matched")
      A.eq(fep.execution, "passed", "test execution tracked separately")
      A.eq(fep.result, "not_run", "passing test did not turn prediction result into matched")
      A.eq(fep.terminal_state, "cleared", "separate terminal_state preserved")
      A.eq(fep.independent_credit, false, "folded episode never yields independent credit")

      -- 4. Studio v1 projection strips `practice` for old servers and keeps it for `practice_v1`
      local clean_disk_events = ledger.read_events()
      local v4_ev = clean_disk_events[8]
      local ok_v1, err_v1, proj_v1 = ledger.project_for_export(v4_ev, {})
      A.truthy(ok_v1, "v1 projection succeeds: " .. tostring(err_v1))
      A.eq(proj_v1.practice, nil, "old Studio server gets strict v1 event without practice object")
      A.eq(proj_v1.outcome, "resolved_guided", "v1 outcome preserved")

      local ok_ext, err_ext, proj_ext = ledger.project_for_export(v4_ev, { "practice_v1" })
      A.truthy(ok_ext, "practice_v1 projection succeeds: " .. tostring(err_ext))
      A.truthy(type(proj_ext.practice) == "table", "practice_v1 server receives validated practice object")
      A.eq(proj_ext.practice.episode_id, ep_id, "practice_v1 keeps opaque episode_id")
      A.eq(proj_ext.practice.terminal_state, "cleared", "practice_v1 keeps terminal_state")
    end,
  },
}

return M
