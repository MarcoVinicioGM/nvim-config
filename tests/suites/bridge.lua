-- tests/suites/bridge.lua
-- P14 honest progress with older-server fallback suite:
--   * Capability negotiation (v1 vs extended `practice_v1` + `handoff_idempotent_v1`)
--   * Export redaction & conservative v1 projection (never emits `resolved_self` or `hint_escalated`)
--   * Disconnected assisted session from two installations -> same topic, distinct events, one handoff
--   * Strict old v1 server accepts only the 10 v1 contract fields
--   * Expired snapshot never advertises stale capabilities, opens access, or discards pending work
--   * HTTP 404 falls back to v1 without discarding pending work
--   * Bad TLS certificate never uses `-k`, falls back to HTTP, opens access, or discards pending work
--   * Retry on reconnect negotiates first, lifts transient backoff, drains events/concepts/handoffs,
--     and respects HTTP 401 auth_blocked
--   * Legacy ID migration preserves valid opaque IDs, detects retired rule IDs & old rotated files,
--     never deletes legacy files, and is idempotent
--   * `:checkhealth coach` reads cached queue & probe status with zero blocking probes

local M = {}

local V1_FIELDS = {
  schema_version = true,
  event_id = true,
  ts = true,
  project_hash = true,
  mode = true,
  event_type = true,
  rule_id = true,
  level = true,
  max_level_viewed = true,
  outcome = true,
}

local V1_OUTCOMES = {
  open = true,
  resolved_guided = true,
  needed_answer = true,
  dismissed_fp = true,
  dismissed_known = true,
  dismissed = true,
  pending_handoff = true,
  flagged = true,
  clean = true,
}

local function write_file(path, content)
  local dir = path:match("^(.*)[/\\][^/\\]+$")
  if dir then
    vim.fn.mkdir(dir, "p")
  end
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local function setup_install(ctx, tag, url)
  local policy = require("coach.policy")
  local spool = require("coach.spool")
  local ledger = require("coach.ledger")
  local bridge = require("coach.bridge")
  local capture = require("coach.capture")
  local diff_coach = require("coach.diff_coach")

  local base = ctx.storage.path("bridge-" .. tag)
  local root = vim.fs.joinpath(base, "personal-app")
  local data_dir = vim.fs.joinpath(base, "data")
  vim.fn.mkdir(root, "p")
  vim.fn.mkdir(data_dir, "p")
  write_file(vim.fs.joinpath(root, "Program.cs"), "class Program {}\n")

  local env = {
    base = base,
    root = root,
    data_dir = data_dir,
    origin = nil,
    policy = policy,
    spool = spool,
    ledger = ledger,
    bridge = bridge,
    capture = capture,
    diff_coach = diff_coach,
  }

  function env.activate()
    spool.set_fs_hooks(nil)
    spool.clear_disk_errors()
    policy.reset()
    bridge.stop_retry_timer()
    policy.set_personal_roots({ root })
    ledger.set_path(vim.fs.joinpath(data_dir, "events.jsonl"))
    capture.set_inbox_path(vim.fs.joinpath(data_dir, "concept_inbox.jsonl"))
    diff_coach.set_pending_queue_path(vim.fs.joinpath(data_dir, "pending_diff_reviews.jsonl"))
    bridge.set_data_dir(data_dir)
    bridge.set_url(url or "http://127.0.0.1:8850")
    env.origin = policy.capture_origin({ path = vim.fs.joinpath(root, "Program.cs") })
    return env.origin
  end

  env.activate()
  return env
end

local function reset_env(ctx)
  ctx.http.reset()
  ctx.clock.reset()
  vim.env.COACH_TUTOR_TOKEN = nil
  vim.env.COACH_TUTOR_URL = nil
  vim.env.OPENROUTER_API_KEY = nil
  vim.env.COACH_PLANE_MODE = nil
  vim.env.NVIM_NO_DOWNLOAD = nil
  vim.env.NVIM_OFFLINE = nil
end

local function make_studio(ctx, opts)
  opts = opts or {}
  local s = {
    capabilities = opts.capabilities or {},
    strict_v1 = opts.strict_v1 == true,
    context_status = opts.context_status or 200,
    context_err = opts.context_err,
    events_status = opts.events_status or 200,
    events_err = opts.events_err,
    concepts_status = opts.concepts_status or 200,
    handoff_status = opts.handoff_status or 200,
    handoff_err = opts.handoff_err,
    order = {},
    context_calls = 0,
    events = {},
    events_by_id = {},
    concepts = {},
    handoffs_by_id = {},
    handoff_calls = 0,
    clients_seen = {},
    rejected_events = {},
    last_raw_event_payloads = {},
  }

  function s.install()
    ctx.http.mock_http(function(call)
      local url = call.url or ""
      local body_str = (call.opts and call.opts.body) or ""
      local resp

      if url:match("/api/ide/context$") then
        table.insert(s.order, "context")
        s.context_calls = s.context_calls + 1
        if s.context_err then
          if call.opts and call.opts.on_error then
            call.opts.on_error({ message = s.context_err })
          end
          return { err = s.context_err }
        end
        if s.context_status ~= 200 then
          resp = { status = s.context_status, body = '{"ok":false}' }
        else
          local payload = {
            schema_version = 1,
            coach_mode_hint = "work", -- untrusted hint; must be stripped!
            curriculum = {
              active = { book = 1, chapter = 2 },
              unlocked = { { book = 1, chapter = 1 }, { book = 1, chapter = 2 } },
            },
            ide_focus_rules = { "CA2000" },
            blind_spots = { { id = "ref-by-value", rule_ids = { "COACH_REF_BY_VALUE" } } },
          }
          if #s.capabilities > 0 then
            payload.capabilities = s.capabilities
          end
          resp = { status = 200, body = vim.json.encode(payload) }
        end
      elseif url:match("/api/ide/events$") then
        table.insert(s.order, "events")
        if s.events_err then
          if call.opts and call.opts.on_error then
            call.opts.on_error({ message = s.events_err })
          end
          return { err = s.events_err }
        end
        if s.events_status ~= 200 then
          resp = { status = s.events_status, body = '{"ok":false}' }
        else
          local dec = vim.json.decode(body_str)
          table.insert(s.last_raw_event_payloads, dec)
          if dec and dec.client_id then
            s.clients_seen[dec.client_id] = true
          end
          local evs = (dec and dec.events) or {}
          local bad = nil
          if s.strict_v1 then
            for _, ev in ipairs(evs) do
              for k, _ in pairs(ev) do
                if not V1_FIELDS[k] then
                  bad = "non_v1_field:" .. tostring(k)
                  break
                end
              end
              if not bad and (ev.event_type == "resolved_self" or ev.event_type == "hint_escalated") then
                bad = "forbidden_legacy_event_type:" .. tostring(ev.event_type)
              end
              if not bad and ev.outcome ~= nil and not V1_OUTCOMES[ev.outcome] then
                bad = "non_v1_outcome:" .. tostring(ev.outcome)
              end
              if bad then
                break
              end
            end
          end

          if bad then
            table.insert(s.rejected_events, bad)
            resp = { status = 400, body = vim.json.encode({ ok = false, error = bad }) }
          else
            local accepted = 0
            local duplicates = 0
            for _, ev in ipairs(evs) do
              local eid = ev.event_id
              if s.events_by_id[eid] then
                duplicates = duplicates + 1
              else
                s.events_by_id[eid] = ev
                table.insert(s.events, { client_id = dec and dec.client_id, event = ev })
                accepted = accepted + 1
              end
            end
            resp = {
              status = 200,
              body = vim.json.encode({ ok = true, accepted = accepted, duplicates = duplicates }),
            }
          end
        end
      elseif url:match("/api/ide/concepts$") then
        table.insert(s.order, "concepts")
        if s.concepts_status ~= 200 then
          resp = { status = s.concepts_status, body = '{"ok":false}' }
        else
          local dec = vim.json.decode(body_str)
          local items = (dec and dec.concepts) or {}
          for _, c in ipairs(items) do
            table.insert(s.concepts, c)
          end
          resp = { status = 200, body = vim.json.encode({ ok = true, accepted = #items, duplicates = 0 }) }
        end
      elseif url:match("/api/ide/diff%-handoff$") then
        table.insert(s.order, "handoff")
        s.handoff_calls = s.handoff_calls + 1
        if s.handoff_err then
          if call.opts and call.opts.on_error then
            call.opts.on_error({ message = s.handoff_err })
          end
          return { err = s.handoff_err }
        end
        if s.handoff_status ~= 200 then
          resp = { status = s.handoff_status, body = '{"ok":false}' }
        else
          local dec = vim.json.decode(body_str)
          local eid = dec.event_id
          if not s.handoffs_by_id[eid] then
            s.handoffs_by_id[eid] = {
              handoff_id = "ho-idemp-" .. eid,
              event_id = eid,
              record = dec,
            }
          end
          local rec = s.handoffs_by_id[eid]
          resp = {
            status = 200,
            body = vim.json.encode({ ok = true, handoff_id = rec.handoff_id, event_id = eid }),
          }
        end
      else
        resp = { status = 404, body = '{"ok":false}' }
      end

      if call.opts and call.opts.callback then
        call.opts.callback(resp)
      end
      return resp
    end)
  end

  function s.handoff_count()
    local n = 0
    for _ in pairs(s.handoffs_by_id) do
      n = n + 1
    end
    return n
  end

  function s.client_count()
    local n = 0
    for _ in pairs(s.clients_seen) do
      n = n + 1
    end
    return n
  end

  return s
end

M.tests = {
  {
    name = "capability_negotiation_v1_vs_extended",
    fn = function(ctx)
      local A = ctx.assert
      reset_env(ctx)

      -- 1. Extended server advertises practice_v1 + handoff_idempotent_v1.
      local ext_env = setup_install(ctx, "cap-ext")
      local ext_studio = make_studio(ctx, {
        capabilities = { "practice_v1", "handoff_idempotent_v1" },
      })
      ext_studio.install()

      ext_env.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "COACH_REF_BY_VALUE",
        habit_category = "types_oop",
        level = 2,
        max_level_viewed = 2,
        outcome = "open",
        practice = {
          episode_id = "ep-ext-1",
          seq = 2,
          topic_id = "ref-by-value",
          unit_id = "w01",
          origin = "manual",
          attempt = "before_help",
          assistance = "assisted",
          check = "test",
          result = "contradicted",
          terminal_state = "open",
        },
      })

      local ext_res
      ext_env.bridge.sync_all({ origin = ext_env.origin, force_context = true }, function(r)
        ext_res = r
      end)
      A.truthy(ctx.wait_until(function() return ext_res ~= nil end, 1000), "extended sync_all completed")
      A.truthy(ext_res.ok, "extended sync_all succeeded")
      A.eq(ext_studio.order[1], "context", "sync_all must negotiate context BEFORE sending events")
      A.eq(ext_env.bridge.get_capabilities(), { "practice_v1", "handoff_idempotent_v1" }, "negotiated extended capabilities")
      A.eq(#ext_studio.events, 1, "1 event received by extended server")
      A.truthy(ext_studio.events[1].event.practice ~= nil, "extended server receives validated practice object")
      A.eq(ext_studio.events[1].event.practice.topic_id, "ref-by-value", "practice topic_id preserved")
      A.eq(ext_studio.events[1].event.practice.assistance, "assisted", "practice assistance floor preserved")

      -- 2. Older v1 server advertises NO capabilities -> practice stripped, only v1 fields sent.
      local v1_env = setup_install(ctx, "cap-v1")
      local v1_studio = make_studio(ctx, { capabilities = {}, strict_v1 = true })
      v1_studio.install()

      v1_env.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "COACH_REF_BY_VALUE",
        habit_category = "types_oop",
        level = 2,
        max_level_viewed = 2,
        outcome = "contradicted",
        practice = {
          episode_id = "ep-v1-1",
          seq = 2,
          topic_id = "ref-by-value",
          unit_id = "w01",
          origin = "manual",
          attempt = "before_help",
          assistance = "assisted",
          check = "test",
          result = "contradicted",
          terminal_state = "open",
        },
      })

      local v1_res
      v1_env.bridge.sync_all({ origin = v1_env.origin, force_context = true }, function(r)
        v1_res = r
      end)
      A.truthy(ctx.wait_until(function() return v1_res ~= nil end, 1000), "v1 sync_all completed")
      A.truthy(v1_res.ok, "strict v1 server accepted projected event")
      A.eq(#v1_studio.rejected_events, 0, "zero rejections from strict v1 server")
      A.eq(v1_env.bridge.get_capabilities(), {}, "no capabilities negotiated on v1 server")
      A.eq(v1_studio.events[1].event.practice, nil, "practice stripped for v1 server")
      A.eq(v1_studio.events[1].event.outcome, "open", "non-v1 outcome downgraded to open")
      A.eq(v1_studio.events[1].event.host, nil, "local-only host field stripped for v1 server")
      A.eq(v1_studio.events[1].event.ts_epoch, nil, "local-only ts_epoch stripped for v1 server")
    end,
  },

  {
    name = "export_redaction_and_v1_projection",
    fn = function(ctx)
      local A = ctx.assert
      reset_env(ctx)
      local env = setup_install(ctx, "export-redact")

      local ph = env.policy.project_hash(env.root)
      -- 1. Confirmed assisted clear -> resolved_guided on v1 server
      local ok1, err1, p1 = env.ledger.project_for_export({
        schema_version = 1,
        event_id = "proj-1",
        ts = "2026-12-21T20:30:00Z",
        ts_epoch = 1766349000,
        host = "linux",
        project_hash = ph,
        mode = "study",
        event_type = "episode_resolved",
        rule_id = "CA2000",
        habit_category = "disposal",
        level = 2,
        max_level_viewed = 2,
        outcome = "cleared",
        practice = {
          episode_id = "ep-1",
          seq = 3,
          topic_id = "gc-non-determinism",
          assistance = "assisted",
          terminal_state = "cleared",
        },
      }, {})
      A.truthy(ok1, err1)
      A.eq(p1.practice, nil, "practice stripped")
      A.eq(p1.outcome, "resolved_guided", "assisted clear projects to resolved_guided")
      A.eq(p1.host, nil, "host stripped on v1")
      A.eq(p1.habit_category, nil, "habit_category stripped on v1")

      -- 2. Disclosed answer -> needed_answer on v1 server
      local ok2, _, p2 = env.ledger.project_for_export({
        schema_version = 1,
        event_id = "proj-2",
        ts = "2026-12-21T20:31:00Z",
        project_hash = ph,
        mode = "work",
        event_type = "episode_resolved",
        rule_id = "CA2000",
        level = 5,
        max_level_viewed = 5,
        outcome = "cleared",
        practice = {
          episode_id = "ep-2",
          seq = 4,
          topic_id = "gc-non-determinism",
          assistance = "assisted",
          answer_disclosed = true,
          terminal_state = "cleared",
        },
      }, {})
      A.truthy(ok2)
      A.eq(p2.outcome, "needed_answer", "disclosed answer projects to needed_answer")

      -- 3. Legacy resolved_self and hint_escalated redacted even on extended server
      local ok3, _, p3 = env.ledger.project_for_export({
        schema_version = 1,
        event_id = "legacy-id-keep-99",
        ts = "2026-12-21T20:32:00Z",
        project_hash = ph,
        mode = "study",
        event_type = "resolved_self",
        rule_id = "CA2000",
        level = 1,
        max_level_viewed = 1,
        outcome = "resolved_self",
      }, { "practice_v1" })
      A.truthy(ok3)
      A.eq(p3.event_id, "legacy-id-keep-99", "original event_id preserved verbatim")
      A.eq(p3.event_type, "episode_resolved", "never emit resolved_self event_type")
      A.eq(p3.outcome, "open", "never emit resolved_self outcome")

      local ok4, _, p4 = env.ledger.project_for_export({
        schema_version = 1,
        event_id = "legacy-he-100",
        ts = "2026-12-21T20:33:00Z",
        project_hash = ph,
        mode = "study",
        event_type = "hint_escalated",
        rule_id = "CA2000",
        level = 2,
        max_level_viewed = 2,
        outcome = "open",
      }, {})
      A.truthy(ok4)
      A.eq(p4.event_type, "hint_shown", "hint_escalated projected to hint_shown")

      -- 4. Canary in forbidden nested field rejected & quarantined at export
      local ok5, err5 = env.ledger.project_for_export({
        schema_version = 1,
        event_id = "bad-canary-1",
        ts = "2026-12-21T20:34:00Z",
        project_hash = ph,
        mode = "study",
        event_type = "hint_shown",
        rule_id = "CA2000",
        level = 1,
        max_level_viewed = 1,
        practice = {
          episode_id = "ep-bad",
          secret_source = "CANARY_SOURCE_CODE",
        },
      }, { "practice_v1" })
      A.falsy(ok5, "forbidden nested practice field rejected")
      A.match(tostring(err5), "forbidden_practice_field", "clear rejection reason")
    end,
  },

  {
    name = "disconnected_assisted_session_two_installations",
    fn = function(ctx)
      local A = ctx.assert
      reset_env(ctx)

      local studio = make_studio(ctx, {
        capabilities = { "practice_v1", "handoff_idempotent_v1" },
      })
      studio.install()

      -- Simulate two distinct installations (separate data_dir, random client_id, salted hash).
      local inst_a = setup_install(ctx, "inst-a")
      local inst_b = setup_install(ctx, "inst-b")

      -- Record offline assisted session on Installation A (same topic ref-by-value) + 1 handoff.
      inst_a.activate()
      inst_a.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "COACH_REF_BY_VALUE",
        level = 1,
        max_level_viewed = 1,
        outcome = "open",
        practice = {
          episode_id = "ep-a-1",
          seq = 1,
          topic_id = "ref-by-value",
          unit_id = "w01",
          origin = "manual",
          attempt = "before_help",
          assistance = "hint",
          check = "none",
          result = "not_run",
        },
      })
      inst_a.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "COACH_REF_BY_VALUE",
        level = 2,
        max_level_viewed = 2,
        outcome = "open",
        practice = {
          episode_id = "ep-a-1",
          seq = 2,
          topic_id = "ref-by-value",
          unit_id = "w01",
          origin = "manual",
          attempt = "before_help",
          assistance = "assisted",
          check = "test",
          result = "contradicted",
        },
      })
      local shared_ho = {
        schema_version = 1,
        event_id = "ho-shared-session-1",
        ts = "2026-12-21T20:30:00Z",
        project_hash = inst_a.policy.project_hash(inst_a.root),
        mode = "study",
        hunk_count = 1,
        finding_count = 1,
        rule_ids = { "COACH_REF_BY_VALUE" },
      }
      A.truthy(inst_a.ledger.record_handoff(shared_ho, { data_dir = inst_a.data_dir }))

      -- Replay Installation A while offline -> queued; then reconnect.
      studio.context_err = "connection refused"
      studio.events_err = "connection refused"
      studio.handoff_err = "connection refused"
      local off_a
      inst_a.bridge.sync_all({ origin = inst_a.origin, force_context = true }, function(r)
        off_a = r
      end)
      A.truthy(ctx.wait_until(function() return off_a ~= nil end, 1000), "offline A attempted")
      A.falsy(off_a.ok, "offline A stayed queued")
      A.eq(inst_a.bridge.status().unsent_events, 2, "A events preserved offline")

      -- Record offline assisted session on Installation B (same topic ref-by-value)
      -- + duplicate retry of the same handoff event_id (idempotent on Studio).
      inst_b.activate()
      inst_b.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "COACH_REF_BY_VALUE",
        level = 1,
        max_level_viewed = 1,
        outcome = "open",
        practice = {
          episode_id = "ep-b-1",
          seq = 1,
          topic_id = "ref-by-value",
          unit_id = "w01",
          origin = "manual",
          attempt = "before_help",
          assistance = "hint",
          check = "none",
          result = "not_run",
        },
      })
      inst_b.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "COACH_REF_BY_VALUE",
        level = 2,
        max_level_viewed = 2,
        outcome = "open",
        practice = {
          episode_id = "ep-b-1",
          seq = 2,
          topic_id = "ref-by-value",
          unit_id = "w01",
          origin = "manual",
          attempt = "before_help",
          assistance = "assisted",
          check = "debugger",
          result = "contradicted",
        },
      })
      A.truthy(inst_b.ledger.record_handoff(shared_ho, { data_dir = inst_b.data_dir }))

      -- Also verify A's handoff stayed safely queued (NOT stranded in held/) while offline!
      A.eq(inst_a.bridge.status().unsent_handoffs, 1, "A handoff stayed queued in ready/ while offline")
      A.eq(inst_a.bridge.status().held_uncertain, 0, "offline connection refusal must not strand handoff in held/")

      -- Both installations reconnect to the upgraded Studio server.
      studio.context_err = nil
      studio.events_err = nil
      studio.handoff_err = nil

      inst_a.activate()
      local rec_a
      inst_a.bridge.on_reconnect({ origin = inst_a.origin }, function(r)
        rec_a = r
      end)
      A.truthy(ctx.wait_until(function() return rec_a ~= nil end, 1000), "A reconnected")
      A.truthy(rec_a.ok, "A drained on reconnect")

      inst_b.activate()
      local rec_b
      inst_b.bridge.on_reconnect({ origin = inst_b.origin }, function(r)
        rec_b = r
      end)
      A.truthy(ctx.wait_until(function() return rec_b ~= nil end, 1000), "B reconnected")
      A.truthy(rec_b.ok, "B drained on reconnect")

      -- Studio sees: same topic, distinct client_ids, 4 distinct events, and 1 handoff!
      A.eq(studio.client_count(), 2, "two distinct installation client_ids")
      A.eq(#studio.events, 4, "4 distinct events across both installations")
      local topics_seen = {}
      local assisted_count = 0
      for _, row in ipairs(studio.events) do
        topics_seen[row.event.practice.topic_id] = true
        if row.event.practice.assistance == "assisted" then
          assisted_count = assisted_count + 1
        end
      end
      A.eq(topics_seen, { ["ref-by-value"] = true }, "Studio sees the exact same topic from both installations")
      A.eq(assisted_count, 2, "both installations preserved assisted level")
      A.eq(studio.handoff_count(), 1, "Studio sees exactly ONE deduplicated handoff")
      A.eq(studio.handoff_calls, 2, "both handoff POSTs reached idempotent server")
    end,
  },

  {
    name = "old_server_accepts_only_v1_fields",
    fn = function(ctx)
      local A = ctx.assert
      reset_env(ctx)
      local env = setup_install(ctx, "strict-v1")
      local studio = make_studio(ctx, { capabilities = {}, strict_v1 = true })
      studio.install()

      env.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "CA2000",
        habit_category = "disposal",
        curriculum_ref = { book = 1, chapter = 12 },
        level = 2,
        max_level_viewed = 2,
        outcome = "open",
        practice = {
          episode_id = "ep-old-1",
          seq = 1,
          topic_id = "gc-non-determinism",
          unit_id = "w04",
          origin = "save",
          attempt = "before_help",
          assistance = "assisted",
          check = "none",
          result = "not_run",
        },
      })
      env.ledger.record({
        mode = "study",
        event_type = "episode_resolved",
        rule_id = "CA2000",
        level = 2,
        max_level_viewed = 2,
        outcome = "cleared",
        practice = {
          episode_id = "ep-old-1",
          seq = 2,
          topic_id = "gc-non-determinism",
          unit_id = "w04",
          origin = "save",
          attempt = "before_help",
          assistance = "assisted",
          check = "test",
          result = "matched",
          terminal_state = "cleared",
        },
      })

      local res
      env.bridge.sync_all({ origin = env.origin, force_context = true }, function(r)
        res = r
      end)
      A.truthy(ctx.wait_until(function() return res ~= nil end, 1000), "strict v1 sync completed")
      A.truthy(res.ok, "strict v1 server accepted all projected events")
      A.eq(#studio.rejected_events, 0, "zero non-v1 fields leaked")
      A.eq(#studio.events, 2, "2 events stored on strict v1 server")
      A.eq(studio.events[2].event.outcome, "resolved_guided", "assisted clear mapped to resolved_guided")
    end,
  },

  {
    name = "expired_snapshot_never_opens_access_or_discards_work",
    fn = function(ctx)
      local A = ctx.assert
      reset_env(ctx)
      local env = setup_install(ctx, "expired-snap")
      local studio = make_studio(ctx, {
        capabilities = { "practice_v1", "handoff_idempotent_v1" },
        strict_v1 = true, -- pretend server downgraded while snapshot was cached
      })
      studio.install()

      -- Fetch fresh snapshot with extended capabilities + untrusted coach_mode_hint = "work".
      local fetched
      env.bridge.fetch_context({ origin = env.origin, force = true }, function(s)
        fetched = s
      end)
      A.truthy(ctx.wait_until(function() return fetched ~= nil end, 1000), "initial snapshot fetched")
      A.eq(fetched.coach_mode_hint, nil, "coach_mode_hint stripped on receipt")
      A.eq(env.bridge.get_capabilities(), { "practice_v1", "handoff_idempotent_v1" }, "fresh snapshot advertises caps")

      -- Expire snapshot by advancing deterministic clock past 15-min TTL.
      ctx.clock.advance(env.bridge.config.snapshot_ttl_sec + 10)
      local snap, age, fresh = env.bridge.read_snapshot()
      A.truthy(snap ~= nil, "expired snapshot file still exists")
      A.falsy(fresh, "snapshot is expired")
      A.truthy(age >= env.bridge.config.snapshot_ttl_sec, "age exceeds TTL")

      local st = env.bridge.status()
      A.eq(st.snapshot_status, "expired", "status reports expired snapshot")
      A.truthy(st.snapshot_expired, "snapshot_expired flag is true")
      A.eq(env.bridge.get_capabilities(), {}, "expired snapshot NEVER advertises capabilities")
      A.eq(st.capabilities, {}, "status exposes empty capabilities when snapshot expired")

      -- Queue event with practice -> direct flush MUST strip practice (no stale practice_v1!).
      env.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "COACH_REF_BY_VALUE",
        level = 2,
        max_level_viewed = 2,
        outcome = "open",
        practice = {
          episode_id = "ep-exp-1",
          seq = 1,
          topic_id = "ref-by-value",
          assistance = "assisted",
        },
      })
      studio.capabilities = {} -- server is actually v1 now
      local ev_res
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        ev_res = r
      end)
      A.truthy(ctx.wait_until(function() return ev_res ~= nil end, 1000), "flush completed")
      A.truthy(ev_res.ok, "expired snapshot forced safe v1 projection")
      A.eq(studio.events[1].event.practice, nil, "practice stripped when snapshot expired")

      -- Handoff timeout with expired snapshot MUST hold uncertain (no stale handoff_idempotent_v1!).
      studio.handoff_err = "timeout after 1500ms"
      A.truthy(env.ledger.record_handoff({
        schema_version = 1,
        event_id = "ho-exp-1",
        ts = "2026-12-21T20:46:00Z",
        project_hash = env.policy.project_hash(env.root),
        mode = "study",
        hunk_count = 1,
        finding_count = 1,
        rule_ids = { "CA2000" },
      }, { data_dir = env.data_dir }))
      local ho_res
      env.bridge.flush_handoffs({ origin = env.origin, manual = true }, function(r)
        ho_res = r
      end)
      A.truthy(ctx.wait_until(function() return ho_res ~= nil end, 1000), "handoff flush completed")
      A.falsy(ho_res.ok, "handoff timeout fails safely")
      A.truthy(ho_res.uncertain, "marked uncertain")
      A.eq(ho_res.held_uncertain, 1, "expired snapshot held uncertain handoff instead of auto-retrying")
    end,
  },

  {
    name = "http_404_context_falls_back_to_v1_and_preserves_pending",
    fn = function(ctx)
      local A = ctx.assert
      reset_env(ctx)
      local env = setup_install(ctx, "http-404")
      local studio = make_studio(ctx, {
        context_status = 404,
        strict_v1 = true,
      })
      studio.install()

      env.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "CA2000",
        level = 2,
        max_level_viewed = 2,
        outcome = "contradicted",
        practice = {
          episode_id = "ep-404-1",
          seq = 1,
          topic_id = "gc-non-determinism",
          assistance = "assisted",
        },
      })

      local res
      env.bridge.sync_all({ origin = env.origin, force_context = true }, function(r)
        res = r
      end)
      A.truthy(ctx.wait_until(function() return res ~= nil end, 1000), "404 sync completed")
      A.truthy(res.not_found, "sync flags HTTP 404")
      A.truthy(res.fallback_v1, "404 falls back to v1")
      A.eq(res.capabilities, {}, "no capabilities on 404")
      A.eq(#studio.events, 1, "pending event delivered as v1 instead of discarded")
      A.eq(studio.events[1].event.practice, nil, "v1 projection applied on 404 fallback")
      A.eq(env.bridge.status().last_probe.http_status, 404, "cached probe records HTTP 404")
      A.truthy(env.bridge.status().not_found, "status exposes not_found")

      -- 404 on POST /api/ide/events itself MUST preserve pending work in queue!
      studio.events_status = 404
      env.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "CA2000",
        level = 1,
        max_level_viewed = 1,
        outcome = "open",
      })
      local res2
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        res2 = r
      end)
      A.truthy(ctx.wait_until(function() return res2 ~= nil end, 1000), "events 404 completed")
      A.falsy(res2.ok, "events 404 fails")
      A.truthy(res2.not_found, "events 404 flagged")
      A.eq(env.bridge.status().unsent_events, 1, "pending event NEVER discarded on HTTP 404")
    end,
  },

  {
    name = "bad_certificate_never_opens_access_or_discards_work",
    fn = function(ctx)
      local A = ctx.assert
      reset_env(ctx)

      -- Static check: bridge.lua must NEVER disable TLS verification (-k / --insecure).
      local src = read_file(vim.fs.joinpath(ctx.root, "lua", "coach", "bridge.lua")) or ""
      A.falsy(src:find('"%s*%-k%s*"'), "bridge.lua must never pass -k to curl")
      A.falsy(src:find("--insecure", 1, true), "bridge.lua must never pass --insecure to curl")

      local env = setup_install(ctx, "bad-cert", "https://hermes-box.tail5637ac.ts.net:8442")
      local studio = make_studio(ctx, {
        context_err = "curl: (60) SSL certificate problem: self signed certificate in certificate chain",
      })
      studio.install()

      env.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "CA2000",
        level = 1,
        max_level_viewed = 1,
        outcome = "open",
      })

      local res
      env.bridge.sync_all({ origin = env.origin, force_context = true }, function(r)
        res = r
      end)
      A.truthy(ctx.wait_until(function() return res ~= nil end, 1000), "bad cert sync completed")
      A.falsy(res.ok, "bad cert fails closed")
      A.truthy(res.cert_error, "cert_error flagged")
      A.eq(#studio.events, 0, "MUST NOT send events over untrusted TLS endpoint")
      A.eq(env.bridge.status().unsent_events, 1, "pending work NEVER discarded on bad cert")
      A.eq(env.bridge.get_capabilities(), {}, "no capabilities opened on bad cert")
      A.truthy(env.bridge.status().cert_error, "status exposes cert_error")
      A.truthy(env.bridge.status().last_probe.cert_error, "cached probe records cert_error")

      -- Ensure no HTTP fallback URL was ever attempted.
      for _, call in ipairs(ctx.http.http_calls) do
        A.falsy(call.url:match("^http://hermes%-box"), "must never downgrade HTTPS Studio URL to HTTP")
      end
    end,
  },

  {
    name = "retry_on_reconnect_drains_events_concepts_and_handoffs",
    fn = function(ctx)
      local A = ctx.assert
      reset_env(ctx)
      local env = setup_install(ctx, "reconnect")
      local studio = make_studio(ctx, {
        capabilities = { "practice_v1", "handoff_idempotent_v1" },
        context_err = "connection refused",
        events_err = "connection refused",
        handoff_err = "connection refused",
      })
      studio.install()

      env.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "CA2000",
        level = 1,
        max_level_viewed = 1,
        outcome = "open",
      })
      A.truthy(env.ledger.record_concept({
        schema_version = 1,
        event_id = "con-rec-1",
        ts = "2026-12-21T20:30:00Z",
        project_hash = env.policy.project_hash(env.root),
        mode = "study",
        symbol = "IDisposable",
        has_definition = true,
        curriculum_ref = { book = 1, chapter = 12 },
        unlocked = true,
        spoiler_guarded = true,
        status = "pending",
      }, { data_dir = env.data_dir }))
      A.truthy(env.ledger.record_handoff({
        schema_version = 1,
        event_id = "ho-rec-1",
        ts = "2026-12-21T20:30:00Z",
        project_hash = env.policy.project_hash(env.root),
        mode = "study",
        hunk_count = 1,
        finding_count = 1,
        rule_ids = { "CA2000" },
      }, { data_dir = env.data_dir }))

      -- Force transient backoff on events stream.
      local f1
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        f1 = r
      end)
      A.truthy(ctx.wait_until(function() return f1 ~= nil end, 1000), "offline flush ran")
      A.falsy(f1.ok, "offline flush failed")
      A.truthy(env.spool.read_cursor(env.data_dir, "events").backoff_until_epoch > ctx.clock.now(), "backoff set")

      -- Reconnect: server is back online.
      studio.order = {}
      studio.context_err = nil
      studio.events_err = nil
      studio.handoff_err = nil
      local rc
      env.bridge.on_reconnect({ origin = env.origin }, function(r)
        rc = r
      end)
      A.truthy(ctx.wait_until(function() return rc ~= nil end, 1000), "on_reconnect completed")
      A.truthy(rc.ok, "on_reconnect drained all queues despite prior transient backoff")
      A.eq(studio.order[1], "context", "on_reconnect negotiated context first")
      A.eq(#studio.events, 1, "event drained")
      A.eq(#studio.concepts, 1, "concept drained")
      A.eq(studio.handoff_count(), 1, "handoff drained")

      -- Verify on_reconnect(manual=false) does NOT bypass HTTP 401 auth_blocked!
      env.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "CA2000",
        level = 1,
        max_level_viewed = 1,
        outcome = "open",
      })
      studio.events_status = 401
      local auth1
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        auth1 = r
      end)
      A.truthy(ctx.wait_until(function() return auth1 ~= nil end, 1000), "401 flush ran")
      A.truthy(auth1.auth_blocked, "401 set auth_blocked")

      studio.events_status = 200
      local rc2
      env.bridge.on_reconnect({ origin = env.origin, manual = false }, function(r)
        rc2 = r
      end)
      A.truthy(ctx.wait_until(function() return rc2 ~= nil end, 1000), "reconnect after 401 finished")
      A.truthy(rc2.events.auth_blocked, "on_reconnect must NOT bypass auth_blocked without manual/settings change")
      A.eq(#studio.events, 1, "no event sent while auth_blocked")
    end,
  },

  {
    name = "migrate_old_ids_preserves_valid_ids_and_detects_legacy",
    fn = function(ctx)
      local A = ctx.assert
      reset_env(ctx)
      local env = setup_install(ctx, "migrate-ids")
      local ph = env.policy.project_hash(env.root)

      local events_path = vim.fs.joinpath(env.data_dir, "events.jsonl")
      local rotated_path = events_path .. ".1"
      write_file(
        events_path,
        table.concat({
          vim.json.encode({
            schema_version = 1,
            event_id = "legacy-mbp-001",
            ts = "2025-11-01T10:00:00Z",
            project_hash = ph,
            mode = "study",
            event_type = "resolved_self",
            rule_id = "IDE0063",
            level = 1,
            max_level_viewed = 1,
            outcome = "resolved_self",
          }),
          vim.json.encode({
            schema_version = 1,
            event_id = "legacy-mbp-002",
            ts = "2025-11-01T10:05:00Z",
            project_hash = ph,
            mode = "study",
            event_type = "hint_escalated",
            rule_id = "CA2000",
            level = 2,
            max_level_viewed = 2,
            outcome = "open",
          }),
        }, "\n") .. "\n"
      )
      write_file(rotated_path, '{"event_id":"old-rot-1"}\n')

      local mig1 = env.ledger.migrate_legacy_ids({
        data_dir = env.data_dir,
        spool_dir = env.ledger.get_spool_dir(),
        events_path = events_path,
      })
      A.eq(mig1.preserved_ids, 2, "2 valid legacy event_ids preserved")
      A.eq(mig1.legacy_events, 2, "2 legacy events detected")
      A.eq(mig1.legacy_event_types, 2, "resolved_self and hint_escalated counted")
      A.eq(mig1.retired_rule_ids, 1, "retired IDE0063 detected")
      A.eq(mig1.resolved_topics.IDE0063, "gc-non-determinism", "retired rule mapped to topic without aliasing code")
      A.eq(mig1.ambiguous_rotation_files, { "events.jsonl.1" }, "old rotated file flagged as ambiguous")
      A.eq(mig1.migrated_events, 2, "2 valid legacy events migrated into spool")

      -- Legacy files MUST NOT be deleted.
      A.eq(vim.fn.filereadable(events_path), 1, "legacy events.jsonl preserved")
      A.eq(vim.fn.filereadable(rotated_path), 1, "legacy events.jsonl.1 preserved")

      -- Migrated records keep original event_ids and retired rule_id verbatim!
      local sp_recs = env.spool.read_all_records(env.ledger.get_spool_dir(), "events", { include_done = true })
      local ids = {}
      for _, r in ipairs(sp_recs) do
        ids[r.event_id] = r
      end
      A.truthy(ids["legacy-mbp-001"] ~= nil, "legacy-mbp-001 preserved verbatim")
      A.eq(ids["legacy-mbp-001"].rule_id, "IDE0063", "retired rule_id preserved verbatim (not aliased to CA2000)")
      A.truthy(ids["legacy-mbp-002"] ~= nil, "legacy-mbp-002 preserved verbatim")

      -- Idempotent on second run.
      local mig2 = env.ledger.migrate_legacy_ids({
        data_dir = env.data_dir,
        spool_dir = env.ledger.get_spool_dir(),
        events_path = events_path,
      })
      A.eq(mig2.migrated_events, 0, "second migration does not duplicate records")

      -- Exporting migrated legacy records never emits resolved_self or hint_escalated.
      local studio = make_studio(ctx, { capabilities = {}, strict_v1 = true })
      studio.install()
      local res
      env.bridge.sync_all({ origin = env.origin, force_context = true }, function(r)
        res = r
      end)
      A.truthy(ctx.wait_until(function() return res ~= nil end, 1000), "migrated sync completed")
      A.truthy(res.ok, "strict v1 server accepted migrated legacy records after export projection")
      A.eq(studio.events_by_id["legacy-mbp-001"].event_type, "episode_resolved", "resolved_self redacted at export")
      A.eq(studio.events_by_id["legacy-mbp-001"].outcome, "open", "resolved_self outcome redacted to open")
      A.eq(studio.events_by_id["legacy-mbp-002"].event_type, "hint_shown", "hint_escalated projected to hint_shown")
    end,
  },

  {
    name = "health_reads_cached_status_with_zero_blocking_probes",
    fn = function(ctx)
      local A = ctx.assert
      reset_env(ctx)
      local env = setup_install(ctx, "health-cached", "https://hermes-box.tail5637ac.ts.net:8442")

      -- Static check: health.lua must NOT call proc:wait() or spawn curl.
      local hsrc = read_file(vim.fs.joinpath(ctx.root, "lua", "coach", "health.lua")) or ""
      A.falsy(hsrc:find("proc:wait", 1, true), "health.lua must never call proc:wait()")
      A.falsy(hsrc:find('"curl"', 1, true), "health.lua must never spawn curl")

      -- Seed a cached bad-cert probe + pending event + expired snapshot.
      local studio = make_studio(ctx, {
        context_err = "curl: (60) SSL certificate problem: certificate has expired",
      })
      studio.install()
      env.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "CA2000",
        level = 1,
        max_level_viewed = 1,
        outcome = "open",
      })
      local sr
      env.bridge.sync_all({ origin = env.origin, force_context = true }, function(r)
        sr = r
      end)
      A.truthy(ctx.wait_until(function() return sr ~= nil end, 1000), "bad cert cached")

      -- Clear spies and switch network guard to throw on ANY call.
      ctx.http.reset()
      local orig_health = vim.health
      local messages = {}
      vim.health = {
        start = function(m) table.insert(messages, "start:" .. tostring(m)) end,
        ok = function(m) table.insert(messages, "ok:" .. tostring(m)) end,
        info = function(m) table.insert(messages, "info:" .. tostring(m)) end,
        warn = function(m) table.insert(messages, "warn:" .. tostring(m)) end,
        error = function(m) table.insert(messages, "error:" .. tostring(m)) end,
      }
      local ok_h, err_h = pcall(function()
        require("coach.health").check()
      end)
      vim.health = orig_health
      A.truthy(ok_h, "health.check failed: " .. tostring(err_h))
      A.eq(#ctx.http.http_calls, 0, "health.check must make ZERO HTTP calls even outside offline mode")
      A.eq(#ctx.http.system_calls, 0, "health.check must make ZERO vim.system calls")

      local joined = table.concat(messages, "\n")
      A.match(joined, "TLS certificate verification failed", "health reports cached cert error")
      A.match(joined, "unsent events=1", "health reports cached unsent event count")
      A.match(joined, "v1 fallback", "health reports v1 fallback capabilities")
      A.match(joined, "Cached queue lag:", "health reports cached queue lag")
    end,
  },
}

return M
