-- tests/suites/replay.lua
-- P12 crash-safe spool & replay suite:
--   * Single durable write path in coach/ledger.lua + coach/spool.lua (no independent appenders)
--   * Two concurrent writers, 205 events, offline segment rotation (never drops unsent bytes)
--   * Partial tail preserved (never sent, never quarantined, never starves later segments)
--   * Invalid middle row isolated once in quarantine/ without blocking valid rows
--   * Crash/restart after server commit recovers abandoned claim and deduplicates cleanly
--   * Short acknowledgement & over-ack never advance cursor
--   * HTTP 401 stops auto-retry until settings change or manual retry
--   * Timeout backoff & held uncertain handoffs + v1/extended receipt handling
--   * Disk failure on append and on cursor persist surfaces sync_state = "unknown"
--   * No exit-time HTTP wait & non-destructive legacy migration preserving original event IDs

local M = {}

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

local function read_lines(path)
  local raw = read_file(path)
  if not raw or raw == "" then
    return {}
  end
  local out = {}
  for line in (raw .. "\n"):gmatch("(.-)\n") do
    if line ~= "" then
      table.insert(out, line)
    end
  end
  return out
end

local function setup_env(ctx, tag)
  ctx.http.reset()
  vim.env.COACH_TUTOR_TOKEN = nil
  vim.env.COACH_TUTOR_URL = nil
  vim.env.OPENROUTER_API_KEY = nil
  vim.env.COACH_PLANE_MODE = nil

  local policy = require("coach.policy")
  local spool = require("coach.spool")
  local ledger = require("coach.ledger")
  local bridge = require("coach.bridge")
  local capture = require("coach.capture")
  local diff_coach = require("coach.diff_coach")

  spool.set_fs_hooks(nil)
  spool.clear_disk_errors()
  policy.reset()
  bridge.stop_retry_timer()

  local base = ctx.storage.path("replay-" .. tag)
  local root = vim.fs.joinpath(base, "personal-app")
  local data_dir = vim.fs.joinpath(base, "data")
  vim.fn.mkdir(root, "p")
  vim.fn.mkdir(data_dir, "p")
  write_file(vim.fs.joinpath(root, "Program.cs"), "class Program {}\n")

  policy.set_personal_roots({ root })
  ledger.set_path(vim.fs.joinpath(data_dir, "events.jsonl"))
  capture.set_inbox_path(vim.fs.joinpath(data_dir, "concept_inbox.jsonl"))
  diff_coach.set_pending_queue_path(vim.fs.joinpath(data_dir, "pending_diff_reviews.jsonl"))
  bridge.set_data_dir(data_dir)
  bridge.set_url("http://127.0.0.1:8850")

  local origin = policy.capture_origin({ path = vim.fs.joinpath(root, "Program.cs") })

  return {
    base = base,
    root = root,
    data_dir = data_dir,
    origin = origin,
    policy = policy,
    spool = spool,
    ledger = ledger,
    bridge = bridge,
    capture = capture,
    diff_coach = diff_coach,
  }
end

local function make_event(env, id, extra)
  local ev = {
    schema_version = 1,
    event_id = id,
    ts = "2025-12-21T20:30:00Z",
    ts_epoch = 1766349000,
    host = "linux",
    project_hash = env.policy.project_hash(env.root),
    mode = "study",
    event_type = "hint_shown",
    rule_id = "CA2000",
    habit_category = "disposal",
    level = 1,
    max_level_viewed = 1,
    outcome = "open",
  }
  if extra then
    for k, v in pairs(extra) do
      ev[k] = v
    end
  end
  return ev
end

--- Fake deduplicating Studio receiver tracking exact received event IDs & per-ID counts.
local function make_fake_receiver(ctx, opts)
  opts = opts or {}
  local r = {
    stored_ids = {},
    id_counts = {},
    batches = {},
    handoffs = {},
    calls = 0,
    handler = opts.handler,
  }

  function r.install()
    ctx.http.mock_http(function(call)
      r.calls = r.calls + 1
      local body_str = (call.opts and call.opts.body) or ""
      local custom = r.handler and r.handler(call, r, body_str) or nil
      if custom then
        if call.opts and call.opts.callback then
          if custom.err then
            call.opts.on_error({ message = custom.err })
          else
            call.opts.callback({ status = custom.status or 200, body = custom.body or "" })
          end
        end
        return custom
      end

      if call.url:match("/api/ide/events$") then
        local dec = vim.json.decode(body_str)
        local evs = (dec and dec.events) or {}
        table.insert(r.batches, #evs)
        local accepted = 0
        local duplicates = 0
        for _, ev in ipairs(evs) do
          local eid = ev.event_id
          r.id_counts[eid] = (r.id_counts[eid] or 0) + 1
          if r.stored_ids[eid] then
            duplicates = duplicates + 1
          else
            r.stored_ids[eid] = true
            accepted = accepted + 1
          end
        end
        local resp = {
          status = 200,
          body = vim.json.encode({ ok = true, accepted = accepted, duplicates = duplicates }),
        }
        if call.opts and call.opts.callback then
          call.opts.callback(resp)
        end
        return resp
      elseif call.url:match("/api/ide/concepts$") then
        local dec = vim.json.decode(body_str)
        local items = (dec and dec.concepts) or {}
        local resp = {
          status = 200,
          body = vim.json.encode({ ok = true, accepted = #items, duplicates = 0 }),
        }
        if call.opts and call.opts.callback then
          call.opts.callback(resp)
        end
        return resp
      elseif call.url:match("/api/ide/diff%-handoff$") then
        local dec = vim.json.decode(body_str)
        table.insert(r.handoffs, dec)
        local resp = {
          status = 200,
          body = vim.json.encode({ ok = true, handoff_id = "ho-v1-" .. tostring(#r.handoffs) }),
        }
        if call.opts and call.opts.callback then
          call.opts.callback(resp)
        end
        return resp
      end

      local resp = { status = 200, body = '{"ok":true,"schema_version":1}' }
      if call.opts and call.opts.callback then
        call.opts.callback(resp)
      end
      return resp
    end)
  end

  function r.unique_count()
    local n = 0
    for _ in pairs(r.stored_ids) do
      n = n + 1
    end
    return n
  end

  return r
end

local function list_files(dir)
  local req = vim.uv.fs_scandir(dir)
  if not req then
    return {}
  end
  local out = {}
  while true do
    local name, typ = vim.uv.fs_scandir_next(req)
    if not name then
      break
    end
    if typ == "file" or typ == nil then
      table.insert(out, name)
    end
  end
  table.sort(out)
  return out
end

M.tests = {
  {
    name = "single_durable_write_path_no_independent_appenders",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "single-path")

      -- Static check: no independent file appenders in capture, diff_coach, or bridge;
      -- no unsafe blind rotate_if_needed in ledger.
      for _, rel in ipairs({ "lua/coach/capture.lua", "lua/coach/diff_coach.lua", "lua/coach/bridge.lua" }) do
        local src = read_file(vim.fs.joinpath(ctx.root, rel)) or ""
        A.falsy(src:find('io%.open%([^%)]-["\']a["\']'), rel .. " must not call io.open in append mode")
        A.falsy(src:find('fs_open%([^%)]-["\']a["\']'), rel .. " must not call fs_open in append mode")
        A.falsy(src:find("queue_handoff_locally", 1, true), rel .. " must not retain queue_handoff_locally")
      end
      local led_src = read_file(vim.fs.joinpath(ctx.root, "lua", "coach", "ledger.lua")) or ""
      A.falsy(led_src:find("local function rotate_if_needed", 1, true), "ledger must remove blind rotate_if_needed")

      -- Runtime check: capture & diff_coach persist through spool ready segments.
      local cap_e, cap_err = env.capture.capture_symbol("IDisposable", { origin = env.origin, silent = true })
      A.eq(cap_err, nil, "capture should succeed via spool")
      A.truthy(cap_e ~= nil, "capture entry returned")

      local ho, ho_err = env.diff_coach.record_pending_handoff({
        { findings = { { rule_id = "CA2000" } } },
      }, env.root)
      A.eq(ho_err, nil, "diff handoff should succeed via spool")
      A.truthy(ho ~= nil, "handoff payload returned")

      local ev_st = env.spool.status(env.data_dir, "events")
      local co_st = env.spool.status(env.data_dir, "concepts")
      local ho_st = env.spool.status(env.data_dir, "handoffs")
      A.eq(ev_st.pending_count, 2, "capture + handoff each recorded 1 event via spool")
      A.eq(co_st.pending_count, 1, "capture wrote concept segment via spool")
      A.eq(ho_st.pending_count, 1, "diff_coach wrote handoff segment via spool")
    end,
  },

  {
    name = "two_writers_205_events_and_offline_rotation",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "two-writers-205")

      -- Simulate offline receiver first.
      local rec = make_fake_receiver(ctx, {
        handler = function()
          return { err = "connection refused" }
        end,
      })
      rec.install()

      -- Two writers with aggressive rotation (max 40 records per segment).
      local w1 = env.ledger.new_writer("events", {
        data_dir = env.data_dir,
        writer_id = "alpha",
        max_segment_records = 40,
      })
      local w2 = env.ledger.new_writer("events", {
        data_dir = env.data_dir,
        writer_id = "beta",
        max_segment_records = 40,
      })

      local expected_ids = {}
      for i = 1, 103 do
        local id_a = string.format("alpha-%04d", i)
        expected_ids[id_a] = true
        local ok_a, err_a = w1:append(make_event(env, id_a))
        A.truthy(ok_a, "writer alpha append " .. i .. " failed: " .. tostring(err_a))

        if i <= 102 then
          local id_b = string.format("beta-%04d", i)
          expected_ids[id_b] = true
          local ok_b, err_b = w2:append(make_event(env, id_b))
          A.truthy(ok_b, "writer beta append " .. i .. " failed: " .. tostring(err_b))
        end
      end

      -- Active (uncommitted) tail segments must NOT be visible to bridge before commit!
      local before_commit_st = env.spool.status(env.data_dir, "events")
      A.truthy(before_commit_st.ready_segments >= 4, "offline rotation produced multiple ready segments")
      A.truthy(before_commit_st.pending_count < 205, "uncommitted active tails stay ineligible until flushed/closed")

      -- Flush & commit both writers (close).
      local seg_a = w1:commit()
      local seg_b = w2:commit()
      A.truthy(seg_a ~= nil and seg_b ~= nil, "both writers committed final tail segments")

      -- Offline flush must keep ALL 205 events intact across all rotated segments.
      local off_res
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(res)
        off_res = res
      end)
      A.truthy(ctx.wait_until(function() return off_res ~= nil end, 1000), "offline flush finished")
      A.falsy(off_res.ok, "offline flush reports failure")
      A.eq(off_res.unsent, 205, "zero rotated-away bytes: all 205 events preserved offline")

      -- Bring fake receiver online and drain!
      rec.handler = nil
      local on_res
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(res)
        on_res = res
      end)
      A.truthy(ctx.wait_until(function() return on_res ~= nil end, 2000), "online drain finished")
      A.truthy(on_res.ok, "online drain succeeded")
      A.eq(on_res.sent, 205, "all 205 events sent")
      A.eq(on_res.accepted, 205, "all 205 events accepted")
      A.eq(on_res.duplicates, 0, "zero duplicates on clean replay")
      A.eq(on_res.unsent, 0, "zero events remaining unsent")

      -- Every batch must respect <= 100 limit.
      for _, bsz in ipairs(rec.batches) do
        A.truthy(bsz >= 1 and bsz <= 100, "batch size must be in [1, 100], got " .. tostring(bsz))
      end

      -- Receiver holds EVERY expected ID exactly once!
      A.eq(rec.unique_count(), 205, "receiver stored all 205 unique IDs")
      for eid, _ in pairs(expected_ids) do
        A.eq(rec.id_counts[eid], 1, "event " .. eid .. " must arrive exactly once")
      end

      local final_st = env.spool.status(env.data_dir, "events")
      A.eq(final_st.sync_state, "synced", "final state synced")
      A.eq(final_st.ready_segments, 0, "all committed segments moved to done/")
      A.eq(final_st.claimed_segments, 0, "zero lingering claimed segments")
      A.eq(final_st.ack_count, 205, "durable ack_count == 205")
    end,
  },

  {
    name = "partial_tail_preserved_and_does_not_starve_later_segment",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "partial-tail")

      local rec = make_fake_receiver(ctx)
      rec.install()

      -- Segment 1: two valid complete lines + incomplete tail lacking '\n'.
      local partial_tail = '{"schema_version":1,"event_id":"tail-001","ts":"2025-12-21T20:30:00Z"'
      local seg1_content = vim.json.encode(make_event(env, "pt-001"))
        .. "\n"
        .. vim.json.encode(make_event(env, "pt-002"))
        .. "\n"
        .. partial_tail
      local seg1 = env.spool.write_raw_segment(env.data_dir, "events", seg1_content, {
        ready_name = "0000000001-seg1.jsonl",
      })
      A.truthy(seg1 ~= nil, "seg1 committed")

      -- Segment 2: one complete valid line behind seg1.
      local seg2 = env.spool.write_raw_segment(
        env.data_dir,
        "events",
        vim.json.encode(make_event(env, "pt-003")) .. "\n",
        { ready_name = "0000000002-seg2.jsonl" }
      )
      A.truthy(seg2 ~= nil, "seg2 committed")

      local res
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        res = r
      end)
      A.truthy(ctx.wait_until(function() return res ~= nil end, 1000), "drain completed")
      A.truthy(res.ok, "drain succeeded despite partial tail")
      A.eq(res.sent, 3, "sent pt-001, pt-002, and pt-003 without starvation")
      A.eq(res.quarantined, 0, "incomplete tail MUST NOT be quarantined")
      A.eq(res.partial_tail, true, "partial_tail reported in status")
      A.eq(rec.id_counts["pt-001"], 1, "pt-001 received once")
      A.eq(rec.id_counts["pt-002"], 1, "pt-002 received once")
      A.eq(rec.id_counts["pt-003"], 1, "pt-003 received once (not starved)")

      -- Seg1 MUST remain in ready/ with intact partial tail bytes and cursor NOT past tail!
      local d = env.spool.stream_dirs(env.data_dir, "events")
      local seg1_path = vim.fs.joinpath(d.ready, seg1)
      local seg1_raw = read_file(seg1_path)
      A.truthy(seg1_raw ~= nil and seg1_raw:sub(-#partial_tail) == partial_tail, "partial tail preserved verbatim")

      local cur = env.spool.read_cursor(env.data_dir, "events")
      local stall = cur.stalled_partials and cur.stalled_partials[seg1]
      local stalled_off = type(stall) == "table" and stall.offset or stall
      local expected_tail_start = #seg1_raw - #partial_tail
      A.eq(stalled_off, expected_tail_start, "cursor stopped strictly at start of partial tail")
      A.eq(type(stall) == "table" and stall.size or nil, #seg1_raw, "stalled tail tracks exact preserved byte size")

      -- Complete the partial tail later -> resumes and delivers tail-001 cleanly!
      local completion = ',"project_hash":"'
        .. env.policy.project_hash(env.root)
        .. '","mode":"study","event_type":"hint_shown","rule_id":"CA2000","level":1,"max_level_viewed":1}\n'
      local f = assert(io.open(seg1_path, "ab"))
      f:write(completion)
      f:close()

      local res2
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        res2 = r
      end)
      A.truthy(ctx.wait_until(function() return res2 ~= nil end, 1000), "resume drain completed")
      A.truthy(res2.ok, "resume drain succeeded")
      A.eq(res2.sent, 1, "completed tail line delivered once")
      A.eq(rec.id_counts["tail-001"], 1, "tail-001 received once")
      A.eq(rec.unique_count(), 4, "all 4 IDs received exactly once")
    end,
  },

  {
    name = "invalid_middle_row_quarantined_once_without_blocking_valid_rows",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "invalid-middle")

      local attempt = 0
      local rec = make_fake_receiver(ctx, {
        handler = function(call)
          if call.url:match("/api/ide/events$") then
            attempt = attempt + 1
            if attempt == 1 then
              return { err = "Operation timed out after 1500 milliseconds" }
            end
          end
          return nil
        end,
      })
      rec.install()

      local bad_json = "{not valid json at all"
      local bad_field = vim.json.encode(make_event(env, "bad-field-1", { secret_note = "CANARY_BAD_MIDDLE" }))
      local seg_content = table.concat({
        vim.json.encode(make_event(env, "mid-valid-1")),
        bad_json,
        bad_field,
        vim.json.encode(make_event(env, "mid-valid-2")),
      }, "\n") .. "\n"

      env.spool.write_raw_segment(env.data_dir, "events", seg_content)

      -- Attempt 1 fails with timeout -> invalid rows quarantined ONCE, valid rows unacked.
      local res1
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        res1 = r
      end)
      A.truthy(ctx.wait_until(function() return res1 ~= nil end, 1000), "first attempt finished")
      A.falsy(res1.ok, "first attempt timed out")
      A.eq(res1.quarantined, 2, "2 invalid middle rows isolated locally")
      A.eq(env.spool.status(env.data_dir, "events").ack_count, 0, "cursor did NOT advance on timeout")

      -- Attempt 2 succeeds -> valid rows delivered once, invalid rows NOT re-quarantined!
      local res2
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        res2 = r
      end)
      A.truthy(ctx.wait_until(function() return res2 ~= nil end, 1000), "retry finished")
      A.truthy(res2.ok, "retry succeeded")
      A.eq(res2.sent, 2, "both valid rows delivered")
      A.eq(res2.quarantined, 0, "invalid rows NOT double-quarantined on retry")
      A.eq(rec.id_counts["mid-valid-1"], 1, "mid-valid-1 received once")
      A.eq(rec.id_counts["mid-valid-2"], 1, "mid-valid-2 received once")
      A.eq(rec.id_counts["bad-field-1"], nil, "forbidden-field row NEVER sent")

      local qpath = vim.fs.joinpath(env.data_dir, "quarantine", "events.quarantine.jsonl")
      local qlines = read_lines(qpath)
      A.eq(#qlines, 2, "quarantine file contains exactly 2 isolated rows (no duplicates)")
    end,
  },

  {
    name = "restart_after_server_commit_deduplicated_via_claim_recovery",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "restart-commit")

      local rec = make_fake_receiver(ctx)
      rec.install()

      local seg_content = vim.json.encode(make_event(env, "rc-001"))
        .. "\n"
        .. vim.json.encode(make_event(env, "rc-002"))
        .. "\n"
        .. vim.json.encode(make_event(env, "rc-003"))
        .. "\n"
      env.spool.write_raw_segment(env.data_dir, "events", seg_content, {
        ready_name = "0000000001-crash.jsonl",
      })

      -- Simulate: bridge claimed segment, server committed all 3 IDs, then process crashed
      -- BEFORE persisting cursor.json update!
      local claim = env.spool.claim_next(env.data_dir, "events")
      A.truthy(claim ~= nil, "segment claimed")
      rec.stored_ids["rc-001"] = true
      rec.stored_ids["rc-002"] = true
      rec.stored_ids["rc-003"] = true

      -- Confirm segment is sitting abandoned in claimed/ and ack_count is still 0.
      local d = env.spool.stream_dirs(env.data_dir, "events")
      A.eq(#list_files(d.claimed), 1, "abandoned segment sits in claimed/")
      A.eq(env.spool.read_cursor(env.data_dir, "events").ack_count, 0, "ack_count still 0 pre-restart")

      -- Restart / next drain: recovers abandoned claim, replays, receiver reports 0 accepted + 3 duplicates!
      local res
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        res = r
      end)
      A.truthy(ctx.wait_until(function() return res ~= nil end, 1000), "post-restart drain finished")
      A.truthy(res.ok, "duplicate ack (0 + 3 == 3) accepted as durable commit")
      A.eq(res.sent, 3, "replayed 3 events")
      A.eq(res.accepted, 0, "0 newly accepted")
      A.eq(res.duplicates, 3, "3 duplicates recognized")
      A.eq(rec.unique_count(), 3, "server still has exactly 3 unique IDs")
      A.eq(#list_files(d.claimed), 0, "claimed/ empty after recovery")
      A.eq(#list_files(d.done), 1, "segment moved to done/ after durable ack")
      A.eq(env.spool.read_cursor(env.data_dir, "events").ack_count, 3, "ack_count durably updated to 3")
    end,
  },

  {
    name = "short_acknowledgement_never_advances_cursor",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "short-ack")

      local mode = "short"
      local rec = make_fake_receiver(ctx, {
        handler = function(call)
          if call.url:match("/api/ide/events$") then
            if mode == "short" then
              return { status = 200, body = '{"ok":true,"accepted":3,"duplicates":0}' }
            elseif mode == "over" then
              return { status = 200, body = '{"ok":true,"accepted":6,"duplicates":0}' }
            elseif mode == "good" then
              return { status = 200, body = '{"ok":true,"accepted":2,"duplicates":3}' }
            end
          end
          return nil
        end,
      })
      rec.install()

      local lines = {}
      for i = 1, 5 do
        table.insert(lines, vim.json.encode(make_event(env, "sa-" .. i)))
      end
      env.spool.write_raw_segment(env.data_dir, "events", table.concat(lines, "\n") .. "\n")

      -- 1. Short ack (3 != 5)
      local res1
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        res1 = r
      end)
      A.truthy(ctx.wait_until(function() return res1 ~= nil end, 1000), "short ack handled")
      A.falsy(res1.ok, "short ack rejected")
      A.truthy(res1.short_ack, "short_ack flag set")
      local cur1 = env.spool.read_cursor(env.data_dir, "events")
      A.eq(cur1.ack_count, 0, "cursor ack_count MUST NOT advance on short ack")
      A.eq(cur1.ack_offset, 0, "cursor ack_offset MUST NOT advance on short ack")
      A.eq(cur1.consecutive_failures, 1, "backoff failure counter incremented")

      -- 2. Over-ack (6 != 5)
      mode = "over"
      local res2
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        res2 = r
      end)
      A.truthy(ctx.wait_until(function() return res2 ~= nil end, 1000), "over ack handled")
      A.falsy(res2.ok, "over ack rejected")
      A.eq(env.spool.read_cursor(env.data_dir, "events").ack_count, 0, "cursor MUST NOT advance on over ack")

      -- 3. Automatic retry while in backoff is skipped!
      local res_bo
      env.bridge.flush_events({ origin = env.origin, manual = false }, function(r)
        res_bo = r
      end)
      A.truthy(res_bo ~= nil and res_bo.backoff == true, "auto retry respects bounded backoff")

      -- 4. Valid ack (2 + 3 == 5) on manual retry succeeds and advances cursor!
      mode = "good"
      local res3
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        res3 = r
      end)
      A.truthy(ctx.wait_until(function() return res3 ~= nil end, 1000), "valid ack handled")
      A.truthy(res3.ok, "accepted+duplicates == sent succeeds")
      A.eq(env.spool.read_cursor(env.data_dir, "events").ack_count, 5, "cursor advances durably to 5")
    end,
  },

  {
    name = "http_401_blocks_auto_retry_until_settings_change_or_manual_retry",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "auth-401")

      local BAD_TOK = "bad-secret-token-401"
      local GOOD_TOK = "good-secret-token-200"
      vim.env.COACH_TUTOR_TOKEN = BAD_TOK

      local calls_seen = 0
      local rec = make_fake_receiver(ctx, {
        handler = function(call)
          if call.url:match("/api/ide/events$") then
            calls_seen = calls_seen + 1
            local auth_hdr = call.opts and call.opts.headers and call.opts.headers.Authorization or ""
            if auth_hdr ~= ("Bearer " .. GOOD_TOK) then
              return { status = 401, body = '{"ok":false,"error":"unauthorized"}' }
            end
          end
          return nil
        end,
      })
      rec.install()

      env.spool.write_raw_segment(env.data_dir, "events", vim.json.encode(make_event(env, "auth-1")) .. "\n")

      -- 1. First flush gets 401 -> auth_blocked persisted, token NOT leaked on disk.
      local res1
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        res1 = r
      end)
      A.truthy(ctx.wait_until(function() return res1 ~= nil end, 1000), "401 handled")
      A.falsy(res1.ok, "401 fails")
      A.truthy(res1.auth_blocked, "auth_blocked flag set")
      A.eq(calls_seen, 1, "1 HTTP call made")
      A.eq(env.spool.read_cursor(env.data_dir, "events").ack_count, 0, "cursor untouched on 401")

      local cur_raw = read_file(env.spool.stream_dirs(env.data_dir, "events").cursor) or ""
      A.falsy(cur_raw:find(BAD_TOK, 1, true), "raw bearer token must NEVER be stored in cursor.json")

      -- 2. Automatic retry MUST NOT send any HTTP request while auth_blocked and settings unchanged!
      local res2
      env.bridge.flush_events({ origin = env.origin, manual = false }, function(r)
        res2 = r
      end)
      A.truthy(res2 ~= nil and res2.auth_blocked == true, "auto retry skipped due to auth_blocked")
      A.eq(calls_seen, 1, "zero additional HTTP calls on auto retry after 401")

      -- 3. Manual retry with same bad token DOES attempt once and re-blocks.
      local res3
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        res3 = r
      end)
      A.truthy(ctx.wait_until(function() return res3 ~= nil end, 1000), "manual retry attempted")
      A.eq(calls_seen, 2, "manual retry bypassed auth_blocked")
      A.truthy(res3.auth_blocked, "still auth_blocked with bad token")

      -- 4. Settings change (new valid token) automatically lifts auth block even on non-manual flush!
      vim.env.COACH_TUTOR_TOKEN = GOOD_TOK
      local res4
      env.bridge.flush_events({ origin = env.origin, manual = false }, function(r)
        res4 = r
      end)
      A.truthy(ctx.wait_until(function() return res4 ~= nil end, 1000), "settings-change retry succeeded")
      A.truthy(res4.ok, "settings change lifted auth block and drained")
      A.eq(rec.id_counts["auth-1"], 1, "auth-1 delivered once")
    end,
  },

  {
    name = "timeout_handoff_held_uncertain_and_v1_receipts_supported",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "handoff-timeout")

      A.eq(env.bridge.config.timeout_ms, 1500, "default bridge timeout stays 1500ms")

      local handoff_mode = "v1_ok"
      local handoff_calls = 0
      local rec = make_fake_receiver(ctx, {
        handler = function(call)
          if call.url:match("/api/ide/diff%-handoff$") then
            handoff_calls = handoff_calls + 1
            if handoff_mode == "v1_ok" then
              return { status = 200, body = '{"ok":true,"handoff_id":"ho-v1-legacy"}' }
            elseif handoff_mode == "mismatch" then
              return { status = 200, body = '{"ok":true,"handoff_id":"ho-wrong","event_id":"other-ev"}' }
            elseif handoff_mode == "timeout" then
              return { err = "timeout after 1500ms" }
            end
          end
          return nil
        end,
      })
      rec.install()

      local function make_ho(eid)
        return {
          schema_version = 1,
          event_id = eid,
          ts = "2025-12-21T20:30:00Z",
          project_hash = env.policy.project_hash(env.root),
          mode = "work",
          hunk_count = 1,
          finding_count = 1,
          rule_ids = { "CA2000" },
        }
      end

      -- 1. Existing v1 receipt (no echoed event_id) succeeds!
      A.truthy(env.ledger.record_handoff(make_ho("ho-1"), { data_dir = env.data_dir }))
      local r1
      env.bridge.flush_handoffs({ origin = env.origin, manual = true }, function(r)
        r1 = r
      end)
      A.truthy(ctx.wait_until(function() return r1 ~= nil end, 1000), "v1 handoff flushed")
      A.truthy(r1.ok, "v1 receipt accepted")
      A.eq(r1.sent, 1, "1 handoff sent")
      A.eq(r1.handoff_ids[1], "ho-v1-legacy", "v1 handoff_id preserved")

      -- 2. Mismatched event_id in extended receipt -> held as uncertain!
      handoff_mode = "mismatch"
      A.truthy(env.ledger.record_handoff(make_ho("ho-2"), { data_dir = env.data_dir }))
      local r2
      env.bridge.flush_handoffs({ origin = env.origin, manual = true }, function(r)
        r2 = r
      end)
      A.truthy(ctx.wait_until(function() return r2 ~= nil end, 1000), "mismatch handoff handled")
      A.falsy(r2.ok, "mismatched event_id rejected")
      A.truthy(r2.uncertain, "mismatch treated as uncertain")
      A.eq(r2.held_uncertain, 1, "mismatched handoff held for reconciliation")

      -- 3. Timeout on non-idempotent v1 server -> held as uncertain, NOT auto-retried!
      handoff_mode = "timeout"
      A.truthy(env.ledger.record_handoff(make_ho("ho-3"), { data_dir = env.data_dir }))
      local r3
      env.bridge.flush_handoffs({ origin = env.origin, manual = true }, function(r)
        r3 = r
      end)
      A.truthy(ctx.wait_until(function() return r3 ~= nil end, 1000), "timeout handoff handled")
      A.falsy(r3.ok, "timeout fails")
      A.truthy(r3.uncertain, "timeout treated as uncertain")
      A.eq(r3.held_uncertain, 2, "2 uncertain handoffs held")
      local calls_before = handoff_calls

      -- Subsequent flush must NOT auto-retry held uncertain handoffs!
      local r4
      env.bridge.flush_handoffs({ origin = env.origin, manual = false }, function(r)
        r4 = r
      end)
      A.truthy(ctx.wait_until(function() return r4 ~= nil end, 1000), "follow-up flush completed")
      A.eq(handoff_calls, calls_before, "held uncertain handoffs must NOT be automatically retried")

      local held = env.spool.list_held(env.data_dir, "handoffs")
      A.eq(#held, 2, "2 held records retained on disk for reconciliation")
      A.eq(env.bridge.status().sync_state, "held_uncertain", "bridge status reports held_uncertain")
    end,
  },

  {
    name = "disk_failure_surfaces_unknown_sync_state_and_protects_cursor",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "disk-fail")

      -- Case A: Disk full / write failure on ledger.record -> sync_state = "unknown", nothing in ready/.
      env.spool.set_fs_hooks({
        write_file = function()
          return false, "ENOSPC: no space left on device", true
        end,
      })

      local cb_ok, cb_err, cb_info
      env.ledger.record({
        mode = "study",
        event_type = "hint_shown",
        rule_id = "CA2000",
        level = 1,
        max_level_viewed = 1,
        project_root = env.root,
      }, function(ok, err, info)
        cb_ok, cb_err, cb_info = ok, err, info
      end)
      A.falsy(cb_ok, "disk failure callback reports ok=false")
      A.match(tostring(cb_err), "ENOSPC", "disk failure error preserved")
      A.eq(cb_info.sync_state, "unknown", "failed disk write reports sync_state=unknown")
      A.eq(env.ledger.get_last_write_state().sync_state, "unknown", "ledger exposes unknown sync state")
      A.eq(env.ledger.queue_lag().sync_state, "unknown", "queue_lag exposes unknown sync state")
      A.eq(env.bridge.status().sync_state, "unknown", "bridge.status exposes unknown sync state")
      local d = env.spool.stream_dirs(env.data_dir, "events")
      A.eq(#list_files(d.ready), 0, "no corrupt segment committed to ready/ on disk failure")

      -- Case B: Restore write for segment append, then fail ONLY cursor.json persistence AFTER HTTP 200!
      env.spool.set_fs_hooks(nil)
      env.spool.clear_disk_errors()
      env.ledger.set_path(vim.fs.joinpath(env.data_dir, "events.jsonl"))

      local rec = make_fake_receiver(ctx)
      rec.install()

      env.spool.write_raw_segment(
        env.data_dir,
        "events",
        vim.json.encode(make_event(env, "df-1")) .. "\n" .. vim.json.encode(make_event(env, "df-2")) .. "\n"
      )

      -- Fail rename into cursor.json (after claim already succeeded).
      env.spool.set_fs_hooks({
        rename = function(src, dst)
          if tostring(dst):match("cursor%.json$") and rec.calls > 0 then
            return false, "EIO: cursor persist failed", true
          end
          local ok, err = vim.uv.fs_rename(src, dst)
          return ok ~= nil and ok ~= false, err, true
        end,
      })

      local r_fail
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        r_fail = r
      end)
      A.truthy(ctx.wait_until(function() return r_fail ~= nil end, 1000), "cursor-fail flush finished")
      A.falsy(r_fail.ok, "cursor write failure MUST NOT report success")
      A.truthy(r_fail.disk_error, "disk_error flag set")
      A.eq(r_fail.sync_state, "unknown", "cursor failure surfaces unknown sync state")
      A.eq(#list_files(d.done), 0, "segment MUST NOT move to done/ when cursor persist fails")
      A.eq(env.spool.read_cursor(env.data_dir, "events").ack_count, 0, "ack_count did NOT advance")

      -- Restore disk and replay: receiver deduplicates (0 accepted + 2 duplicates) and cursor advances!
      env.spool.set_fs_hooks(nil)
      env.spool.clear_disk_errors()
      local r_ok
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        r_ok = r
      end)
      A.truthy(ctx.wait_until(function() return r_ok ~= nil end, 1000), "recovery flush finished")
      A.truthy(r_ok.ok, "recovery flush succeeded")
      A.eq(r_ok.duplicates, 2, "receiver deduplicated replayed events after cursor failure")
      A.eq(rec.unique_count(), 2, "exactly 2 unique IDs stored")
      A.eq(#list_files(d.done), 1, "segment moved to done/ once cursor persisted")
    end,
  },

  {
    name = "no_exit_wait_and_legacy_migration_preserves_ids",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "no-exit-wait")

      -- 1. init.lua must NOT register a VimLeavePre HTTP flush autocmd.
      local init_src = read_file(vim.fs.joinpath(ctx.root, "lua", "coach", "init.lua")) or ""
      A.falsy(init_src:find('nvim_create_autocmd%("VimLeavePre"', 1), "init.lua must not flush on VimLeavePre")

      -- 2. bridge.flush_on_leave() returns immediately with zero HTTP calls.
      local rec = make_fake_receiver(ctx)
      rec.install()
      local leave_res = env.bridge.flush_on_leave()
      A.eq(leave_res.skipped, "no_exit_wait", "flush_on_leave is a non-blocking no-op")
      A.eq(rec.calls, 0, "zero HTTP calls on exit")

      -- 3. Seed legacy events.jsonl and verify non-destructive migration preserves original IDs.
      local legacy_path = vim.fs.joinpath(env.data_dir, "events.jsonl")
      write_file(
        legacy_path,
        vim.json.encode(make_event(env, "legacy-keep-1"))
          .. "\n"
          .. vim.json.encode(make_event(env, "legacy-keep-2"))
          .. "\n"
      )

      local r_mig
      env.bridge.flush_events({ origin = env.origin, manual = true }, function(r)
        r_mig = r
      end)
      A.truthy(ctx.wait_until(function() return r_mig ~= nil end, 1000), "legacy migration drain finished")
      A.truthy(r_mig.ok, "legacy migration drain succeeded")
      A.eq(r_mig.sent, 2, "2 migrated legacy events sent")
      A.eq(rec.id_counts["legacy-keep-1"], 1, "original event_id legacy-keep-1 preserved")
      A.eq(rec.id_counts["legacy-keep-2"], 1, "original event_id legacy-keep-2 preserved")
      A.eq(vim.fn.filereadable(legacy_path), 1, "legacy events.jsonl MUST NOT be deleted")
    end,
  },
}

return M
