-- coach/ledger.lua
-- Append-only JSONL event ledger at stdpath("data")/coach/events.jsonl.
-- Strictly metadata-only: opaque IDs, rule/topic/unit IDs, level, mode, hashed repo id,
-- timestamps, attempt/assistance/check/terminal-state practice facts.
-- ZERO source code, ZERO code snippets, ZERO file paths beyond a salted hash.
-- Features:
--   * Opaque session-randomized event IDs via coach.policy
--   * Strict validation via coach.policy before append (never emits new `resolved_self`)
--   * Preserves historical v3 reads (labels legacy records cleanly)
--   * Out-of-order episode folding by (episode_id, seq) with monotonic maximum assistance
--   * Non-blocking vim.uv fs writes with safe fallback for headless/stubbed tests

local M = {}

local policy = require("coach.policy")

local MAX_BYTES = 10 * 1024 * 1024 -- 10 MB

M.VALID_EVENT_TYPES = {
  nudge_shown = true,
  hint_shown = true,
  hint_escalated = true, -- historical legacy read compatibility
  answer_viewed = true,
  self_explanation = true,
  resolved_self = true, -- historical legacy read compatibility ONLY (never emitted on new records)
  resolved_guided = true,
  episode_resolved = true,
  dismissed_fp = true,
  episode_dismissed = true,
  concept_captured = true,
  diff_review = true,
  test_failure = true,
  bypassed_ladder = true,
  budget_blocked = true,
}

local TERMINAL_STATES = {
  cleared = true,
  dismissed_fp = true,
  dismissed_known = true,
  closed_practice = true,
  expired = true,
  unloaded = true,
  unknown = true,
}

local state = {
  path_override = nil,
  seq = 0,
  summary_cache = nil,
}

local function join_path(...)
  if vim and vim.fs and vim.fs.joinpath then
    return vim.fs.joinpath(...)
  end
  return table.concat({ ... }, "/")
end

function M.get_dir()
  if state.path_override then
    return (state.path_override:match("^(.*)[/\\][^/\\]+$") or ".")
  end
  local base = (vim and vim.fn and vim.fn.stdpath and vim.fn.stdpath("data")) or "."
  return join_path(base, "coach")
end

function M.get_path()
  if state.path_override then
    return state.path_override
  end
  return join_path(M.get_dir(), "events.jsonl")
end

function M.set_path(path)
  state.path_override = path
  state.summary_cache = nil
end

function M.project_hash(root)
  local input = root or (vim and vim.fn and vim.fn.getcwd and vim.fn.getcwd()) or "unknown"
  return policy.project_hash(input)
end

local function make_event_id()
  state.seq = state.seq + 1
  return policy.new_event_id(state.seq, M.get_dir())
end

local function host_tag()
  if vim and vim.fn and vim.fn.has then
    if vim.fn.has("win32") == 1 then
      return "windows"
    elseif vim.fn.has("macunix") == 1 then
      return "macos"
    end
  end
  return "linux"
end

local function json_encode(tbl)
  if vim and vim.json and vim.json.encode then
    return pcall(vim.json.encode, tbl)
  end
  if vim and vim.fn and vim.fn.json_encode then
    return pcall(vim.fn.json_encode, tbl)
  end
  return false, "no json encoder"
end

local function json_decode(str)
  if vim and vim.json and vim.json.decode then
    return pcall(vim.json.decode, str)
  end
  if vim and vim.fn and vim.fn.json_decode then
    return pcall(vim.fn.json_decode, str)
  end
  return false, "no json decoder"
end

local function ensure_dir(dir)
  if vim and vim.fn and vim.fn.mkdir then
    pcall(vim.fn.mkdir, dir, "p")
  end
end

local function rotate_if_needed(path)
  local uv = vim and vim.uv
  if not uv or not uv.fs_stat then
    return
  end
  local stat = uv.fs_stat(path)
  if not stat or (stat.size or 0) < MAX_BYTES then
    return
  end
  local p1 = path .. ".1"
  local p2 = path .. ".2"
  pcall(uv.fs_unlink, p2)
  pcall(uv.fs_rename, p1, p2)
  pcall(uv.fs_rename, path, p1)
end

--- Build a strictly metadata-only EventRecord (zero code, zero snippets, zero paths, zero nested free text).
--- Never emits new `resolved_self` claims.
function M.build_record(fields)
  fields = fields or {}
  local defaults = {
    event_id = make_event_id(),
    ts = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    ts_epoch = os.time(),
    host = host_tag(),
    project_hash = M.project_hash(fields.project_root),
  }
  return policy.sanitize_new_event(fields, defaults)
end

--- Project an event record for Studio export according to advertised capabilities.
function M.project_for_export(rec, capabilities)
  return policy.project_event_v1(rec, capabilities)
end

--- Append an event asynchronously via vim.uv (falls back gracefully if uv unavailable).
--- Calls cb(ok, err) on completion so callers can mark lost/failed writes as `unknown`.
function M.record(fields, cb)
  local rec = M.build_record(fields)
  local ok_val, val_err = policy.validate_event_record(rec)
  if not ok_val then
    if cb then
      cb(false, val_err or "validation_failed")
    end
    return rec
  end

  local ok_enc, line = json_encode(rec)
  if not ok_enc then
    if cb then
      cb(false, line)
    end
    return rec
  end

  local dir = M.get_dir()
  local path = M.get_path()
  ensure_dir(dir)
  rotate_if_needed(path)

  local payload = line .. "\n"
  state.summary_cache = nil

  local uv = vim and vim.uv
  if uv and uv.fs_open and uv.fs_write and uv.fs_close then
    uv.fs_open(path, "a", 420, function(open_err, fd)
      if open_err or not fd then
        if cb then
          cb(false, open_err)
        end
        return
      end
      uv.fs_write(fd, payload, -1, function(write_err)
        uv.fs_close(fd, function()
          if cb then
            cb(not write_err, write_err)
          end
        end)
      end)
    end)
  else
    local f = io.open(path, "a")
    if f then
      f:write(payload)
      f:close()
      if cb then
        cb(true, nil)
      end
    elseif cb then
      cb(false, "io.open failed")
    end
  end

  local bridge = package.loaded["coach.bridge"]
  if type(bridge) == "table" and bridge.notify_event_recorded then
    pcall(bridge.notify_event_recorded)
  end

  return rec
end

--- Identify historical pre-v4 / legacy records (including legacy `resolved_self` or missing `practice`).
function M.is_legacy_event(ev)
  if type(ev) ~= "table" then
    return false
  end
  if ev.event_type == "resolved_self" or ev.outcome == "resolved_self" or ev.event_type == "hint_escalated" then
    return true
  end
  if type(ev.practice) ~= "table" then
    return true
  end
  if ev.practice.legacy == true then
    return true
  end
  return false
end

--- Read all events from disk (up to limit tail if specified), preserving historical reads.
function M.read_events(limit, opts)
  opts = opts or {}
  local path = M.get_path()
  local f = io.open(path, "r")
  if not f then
    return {}
  end
  local events = {}
  for line in f:lines() do
    if line ~= "" then
      local ok, obj = json_decode(line)
      if ok and type(obj) == "table" then
        if opts.annotate_legacy then
          obj.legacy = M.is_legacy_event(obj)
        end
        table.insert(events, obj)
      end
    end
  end
  f:close()

  if limit and #events > limit then
    local sliced = {}
    for i = #events - limit + 1, #events do
      table.insert(sliced, events[i])
    end
    return sliced
  end
  return events
end

local function parse_ts_epoch(ev)
  if type(ev.ts_epoch) == "number" then
    return ev.ts_epoch
  end
  if type(ev.ts) == "string" then
    local y, m, d, H, Min, S = ev.ts:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
    if y then
      return os.time({
        year = tonumber(y),
        month = tonumber(m),
        day = tonumber(d),
        hour = tonumber(H),
        min = tonumber(Min),
        sec = tonumber(S),
      })
    end
  end
  return 0
end

local function infer_event_assistance(ev)
  local pr = type(ev.practice) == "table" and ev.practice or nil
  local a = pr and pr.assistance or "unobserved"
  if ev.bypassed_ladder or ev.event_type == "bypassed_ladder" or ev.event_type == "answer_viewed" then
    a = policy.max_assistance(a, "assisted")
  end
  local ml = math.max(tonumber(ev.level) or 0, tonumber(ev.max_level_viewed) or 0)
  if ml >= 2 then
    a = policy.max_assistance(a, "assisted")
  end
  return a
end

--- Fold out-of-order events by (episode_id, seq) with monotonic maximum assistance,
--- immutable first attempts, separate terminal states, and zero independent credit.
--- Legacy events without `practice.episode_id` are returned separately under `legacy_events`.
function M.fold_episodes(events)
  local seen_ids = {}
  local grouped = {}
  local legacy_events = {}

  for idx, ev in ipairs(events or {}) do
    if type(ev) == "table" then
      local eid = ev.event_id
      local is_dup = (type(eid) == "string" and eid ~= "" and seen_ids[eid] == true)
      if not is_dup then
        if type(eid) == "string" and eid ~= "" then
          seen_ids[eid] = true
        end
        local pr = type(ev.practice) == "table" and ev.practice or nil
        local ep_id = pr and pr.episode_id or nil
        if type(ep_id) == "string" and ep_id ~= "" then
          grouped[ep_id] = grouped[ep_id] or {}
          table.insert(grouped[ep_id], { ev = ev, idx = idx, ts = parse_ts_epoch(ev) })
        else
          local copy = {}
          for k, v in pairs(ev) do
            copy[k] = v
          end
          copy.legacy = true
          table.insert(legacy_events, copy)
        end
      end
    end
  end

  local episodes = {}
  for ep_id, items in pairs(grouped) do
    table.sort(items, function(a, b)
      local sa = (a.ev.practice and tonumber(a.ev.practice.seq)) or 0
      local sb = (b.ev.practice and tonumber(b.ev.practice.seq)) or 0
      if sa ~= sb then
        return sa < sb
      end
      if a.ts ~= b.ts then
        return a.ts < b.ts
      end
      local ida = tostring(a.ev.event_id or "")
      local idb = tostring(b.ev.event_id or "")
      if ida ~= idb then
        return ida < idb
      end
      return a.idx < b.idx
    end)

    local acc = {
      episode_id = ep_id,
      rule_id = "UNKNOWN",
      topic_id = "general",
      unit_id = nil,
      origin = "manual",
      mode = "study",
      view_level = 0,
      max_level_viewed = 0,
      assistance = "unobserved",
      independent_credit = false, -- ALWAYS false in Neovim
      attempt = "none",
      first_attempt_before_help = nil,
      first_attempt_verdict = nil,
      first_attempt_has_prediction = nil,
      first_attempt_has_mechanism = nil,
      check = "none",
      execution = "not_run",
      result = "not_run",
      bypass_confirmed = false,
      answer_disclosed = false,
      terminal_state = "open",
      event_count = #items,
      max_seq = 0,
      last_ts = 0,
    }

    for _, item in ipairs(items) do
      local ev = item.ev
      local pr = ev.practice or {}
      acc.rule_id = ev.rule_id or acc.rule_id
      acc.mode = ev.mode or acc.mode
      if pr.topic_id then
        acc.topic_id = pr.topic_id
      end
      if pr.unit_id then
        acc.unit_id = pr.unit_id
      end
      if pr.origin then
        acc.origin = pr.origin
      end

      local seq = tonumber(pr.seq) or 0
      if seq >= acc.max_seq then
        acc.max_seq = seq
        acc.view_level = tonumber(ev.level) or acc.view_level
      end
      if item.ts > acc.last_ts then
        acc.last_ts = item.ts
      end

      -- Monotonic maximum level and assistance
      local ml = math.max(tonumber(ev.level) or 0, tonumber(ev.max_level_viewed) or 0)
      if ml > acc.max_level_viewed then
        acc.max_level_viewed = ml
      end
      acc.assistance = policy.max_assistance(acc.assistance, infer_event_assistance(ev))
      acc.independent_credit = false

      -- Immutable first attempt preservation
      if acc.attempt == "none" and pr.attempt and pr.attempt ~= "none" then
        acc.attempt = pr.attempt
      end
      if acc.first_attempt_before_help == nil and pr.first_attempt_before_help ~= nil then
        acc.first_attempt_before_help = pr.first_attempt_before_help == true
      end
      if acc.first_attempt_has_prediction == nil and pr.first_attempt_has_prediction ~= nil then
        acc.first_attempt_has_prediction = pr.first_attempt_has_prediction == true
      end
      if acc.first_attempt_has_mechanism == nil and pr.first_attempt_has_mechanism ~= nil then
        acc.first_attempt_has_mechanism = pr.first_attempt_has_mechanism == true
      end
      if
        (acc.first_attempt_verdict == nil or acc.first_attempt_verdict == "not_run")
        and (pr.first_attempt_verdict == "matched" or pr.first_attempt_verdict == "contradicted")
      then
        acc.first_attempt_verdict = pr.first_attempt_verdict
      end

      -- Checks & execution (kept strictly separate from prediction result)
      if pr.check and pr.check ~= "none" then
        acc.check = pr.check
      end
      if pr.execution and pr.execution ~= "not_run" and pr.check ~= "docs" then
        acc.execution = pr.execution
      end
      if (acc.result == "not_run" or acc.result == "unknown") and (pr.result == "matched" or pr.result == "contradicted") then
        acc.result = pr.result
      end

      if ev.bypassed_ladder or ev.event_type == "bypassed_ladder" or pr.bypass_confirmed then
        acc.bypass_confirmed = true
      end
      if ev.event_type == "answer_viewed" or pr.answer_disclosed then
        acc.answer_disclosed = true
      end

      -- Terminal state (once set, stays terminal)
      if acc.terminal_state == "open" and pr.terminal_state and TERMINAL_STATES[pr.terminal_state] then
        acc.terminal_state = pr.terminal_state
      end
    end

    episodes[ep_id] = acc
  end

  return {
    episodes = episodes,
    legacy_events = legacy_events,
  }
end

--- Compute rolling 7-day & 30-day per-rule statistics from events.jsonl.
--- Preserves historical legacy reads (clearly labeled) and folds v4 practice episodes.
function M.get_summary(force_refresh)
  if state.summary_cache and not force_refresh then
    return state.summary_cache
  end

  local now = os.time()
  local cutoff_7d = now - (7 * 86400)
  local cutoff_30d = now - (30 * 86400)
  local events = M.read_events()
  local folded = M.fold_episodes(events)

  local by_rule = {}
  local totals = {
    total_events = #events,
    nudges_7d = 0,
    nudges_30d = 0,
    hints_shown_7d = 0,
    answers_viewed_7d = 0,
    resolved_self_7d = 0, -- historical legacy records only
    legacy_resolved_self_7d = 0,
    legacy_events = #folded.legacy_events,
    resolved_guided_7d = 0,
    needed_answer_7d = 0,
    cleared_7d = 0,
    closed_practice_7d = 0,
    unknown_terminal_7d = 0,
    attempted_before_help_7d = 0,
    assisted_episodes_7d = 0,
    independent_credit_7d = 0, -- ALWAYS 0 in Neovim
    dismissed_fp_7d = 0,
    bypasses_7d = 0,
    concepts_7d = 0,
    diff_reviews_7d = 0,
    test_failures_7d = 0,
    budget_blocked_7d = 0,
    self_solve_pct_7d = 0,
  }

  for _, ev in ipairs(events) do
    local t = parse_ts_epoch(ev)
    local rid = ev.rule_id or "UNKNOWN"
    local r = by_rule[rid]
    if not r then
      r = {
        rule_id = rid,
        habit_category = ev.habit_category or "general",
        count_7d = 0,
        count_30d = 0,
        resolved_self = 0,
        legacy_resolved_self = 0,
        resolved_guided = 0,
        needed_answer = 0,
        cleared = 0,
        dismissed_fp = 0,
        dismissed_known = 0,
        last_seen = 0,
        blind_spot = ev.blind_spot_match == true,
      }
      by_rule[rid] = r
    end
    if t > r.last_seen then
      r.last_seen = t
    end
    if ev.blind_spot_match then
      r.blind_spot = true
    end

    if t >= cutoff_30d then
      if ev.event_type == "nudge_shown" then
        r.count_30d = r.count_30d + 1
        totals.nudges_30d = totals.nudges_30d + 1
      end
    end

    if t >= cutoff_7d then
      local et = ev.event_type
      if et == "nudge_shown" then
        r.count_7d = r.count_7d + 1
        totals.nudges_7d = totals.nudges_7d + 1
      elseif et == "hint_shown" or et == "hint_escalated" then
        totals.hints_shown_7d = totals.hints_shown_7d + 1
      elseif et == "answer_viewed" then
        totals.answers_viewed_7d = totals.answers_viewed_7d + 1
      elseif et == "concept_captured" then
        totals.concepts_7d = totals.concepts_7d + 1
      elseif et == "diff_review" then
        totals.diff_reviews_7d = totals.diff_reviews_7d + 1
      elseif et == "test_failure" then
        totals.test_failures_7d = totals.test_failures_7d + 1
      elseif et == "budget_blocked" then
        totals.budget_blocked_7d = totals.budget_blocked_7d + 1
      end

      if ev.bypassed_ladder or et == "bypassed_ladder" then
        totals.bypasses_7d = totals.bypasses_7d + 1
      end

      local outcome = ev.outcome
      local pr = type(ev.practice) == "table" and ev.practice or nil
      if outcome == "resolved_self" or et == "resolved_self" then
        -- Historical legacy record only
        r.resolved_self = r.resolved_self + 1
        r.legacy_resolved_self = r.legacy_resolved_self + 1
        totals.resolved_self_7d = totals.resolved_self_7d + 1
        totals.legacy_resolved_self_7d = totals.legacy_resolved_self_7d + 1
      elseif outcome == "resolved_guided" or et == "resolved_guided" then
        r.resolved_guided = r.resolved_guided + 1
        totals.resolved_guided_7d = totals.resolved_guided_7d + 1
      elseif outcome == "needed_answer" then
        r.needed_answer = r.needed_answer + 1
        totals.needed_answer_7d = totals.needed_answer_7d + 1
      elseif outcome == "dismissed_fp" or et == "dismissed_fp" then
        r.dismissed_fp = r.dismissed_fp + 1
        totals.dismissed_fp_7d = totals.dismissed_fp_7d + 1
      elseif outcome == "dismissed_known" then
        r.dismissed_known = r.dismissed_known + 1
      end

      if pr and et == "episode_resolved" then
        if pr.terminal_state == "cleared" then
          r.cleared = r.cleared + 1
          totals.cleared_7d = totals.cleared_7d + 1
        elseif pr.terminal_state == "closed_practice" then
          totals.closed_practice_7d = totals.closed_practice_7d + 1
        elseif pr.terminal_state == "unknown" or pr.terminal_state == "expired" or pr.terminal_state == "unloaded" then
          totals.unknown_terminal_7d = totals.unknown_terminal_7d + 1
        end
      end
    end
  end

  for _, ep in pairs(folded.episodes) do
    if ep.last_ts >= cutoff_7d then
      if ep.attempt == "before_help" then
        totals.attempted_before_help_7d = totals.attempted_before_help_7d + 1
      end
      if ep.assistance == "assisted" then
        totals.assisted_episodes_7d = totals.assisted_episodes_7d + 1
      end
    end
  end

  local resolved_total = totals.resolved_self_7d + totals.resolved_guided_7d + totals.needed_answer_7d
  if resolved_total > 0 then
    totals.self_solve_pct_7d = math.floor((totals.resolved_self_7d / resolved_total) * 100 + 0.5)
  end

  local ranked = {}
  for _, r in pairs(by_rule) do
    local denom = r.resolved_self + r.resolved_guided + r.needed_answer
    r.self_solve_pct = denom > 0 and math.floor((r.resolved_self / denom) * 100 + 0.5) or nil
    table.insert(ranked, r)
  end
  table.sort(ranked, function(a, b)
    if a.count_7d ~= b.count_7d then
      return a.count_7d > b.count_7d
    end
    if a.count_30d ~= b.count_30d then
      return a.count_30d > b.count_30d
    end
    return a.rule_id < b.rule_id
  end)

  state.summary_cache = {
    totals = totals,
    by_rule = by_rule,
    ranked = ranked,
    episodes = folded.episodes,
  }
  return state.summary_cache
end

function M.file_size_bytes(path)
  local target = path or M.get_path()
  local uv = vim and vim.uv
  if uv and uv.fs_stat then
    local stat = uv.fs_stat(target)
    return stat and stat.size or 0
  end
  local f = io.open(target, "rb")
  if not f then
    return 0
  end
  local size = f:seek("end") or 0
  f:close()
  return size
end

local function count_jsonl_lines(path)
  local f = io.open(path, "r")
  if not f then
    return 0
  end
  local n = 0
  for line in f:lines() do
    if line ~= "" then
      n = n + 1
    end
  end
  f:close()
  return n
end

--- Compute local spool queue lag against sync-state.json (consumed by Phase 4 bridge).
function M.queue_lag()
  local dir = M.get_dir()
  local total_bytes = M.file_size_bytes()
  local synced_bytes = 0
  local last_sync_ts = nil

  local sync_path = join_path(dir, "sync-state.json")
  local f = io.open(sync_path, "r")
  if f then
    local content = f:read("*a")
    f:close()
    local ok, data = json_decode(content)
    if ok and type(data) == "table" then
      synced_bytes = tonumber(data.byte_offset) or 0
      last_sync_ts = data.last_sync_ts
    end
  end

  local unsynced_bytes = math.max(0, total_bytes - synced_bytes)
  local concept_inbox_count = count_jsonl_lines(join_path(dir, "concept_inbox.jsonl"))
  local pending_diff_reviews = count_jsonl_lines(join_path(dir, "pending_diff_reviews.jsonl"))

  return {
    total_bytes = total_bytes,
    synced_bytes = synced_bytes,
    unsynced_bytes = unsynced_bytes,
    last_sync_ts = last_sync_ts,
    concept_inbox_count = concept_inbox_count,
    pending_diff_reviews = pending_diff_reviews,
  }
end

return M
