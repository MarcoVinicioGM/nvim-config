-- coach/ledger.lua
-- Single durable-write facade over coach/spool.lua (v4 P12).
-- Owns durable appends for events, concepts, diff handoffs, and quarantine records.
-- Strictly metadata-only: opaque IDs, rule/topic/unit IDs, level, mode, hashed repo id,
-- timestamps, attempt/assistance/check/terminal-state practice facts.
-- ZERO source code, ZERO code snippets, ZERO file paths beyond a salted hash.
-- Features:
--   * Opaque session-randomized event IDs via coach.policy
--   * Strict validation via coach.policy before append (never emits new `resolved_self`)
--   * Durable per-writer immutable JSONL segments via coach.spool (never rotates away unsent bytes)
--   * Preserves historical v3 reads (labels legacy records cleanly)
--   * Out-of-order episode folding by (episode_id, seq) with monotonic maximum assistance
--   * Surfaces disk failures as sync_state = "unknown"

local M = {}

local policy = require("coach.policy")
local spool = require("coach.spool")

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

local V1_EXPORT_FIELDS = {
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

local V1_ALLOWED_OUTCOMES = {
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

local RETIRED_RULE_FALLBACK = {
  IDE0063 = { topic_id = "gc-non-determinism", unit_id = "w04" },
  RCS1229 = { topic_id = "async-void", unit_id = "w05" },
  RCS1075 = { topic_id = "exception-handling", unit_id = "w04" },
}

local state = {
  path_override = nil,
  seq = 0,
  summary_cache = nil,
  weekly_cache = nil,
  cached_queue_status = nil,
  last_migration = nil,
  last_write_state = "ok",
  last_write_error = nil,
  summary_disk_reads = 0,
}

M.MAX_SUMMARY_BYTES = 256 * 1024 -- Bounded cold read ceiling for summary/weekly aggregates (v4 §7)
M.DELAYED_CHECK_DAYS = 7
M.FP_WINDOW_DISPLAYS = 10
M.FP_DEMOTE_THRESHOLD = 2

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
  state.weekly_cache = nil
  state.cached_queue_status = nil
  state.last_migration = nil
  state.last_write_state = "ok"
  state.last_write_error = nil
end

function M.invalidate_caches()
  state.summary_cache = nil
  state.weekly_cache = nil
  state.cached_queue_status = nil
end

function M._get_summary_disk_reads()
  return state.summary_disk_reads
end

function M.get_spool_dir()
  local dir = M.get_dir()
  if state.path_override then
    local base = state.path_override:match("[^/\\]+$") or "events.jsonl"
    if base ~= "events.jsonl" then
      local stem = base:gsub("%.jsonl$", "")
      return join_path(dir, ".spool-" .. stem)
    end
  end
  return dir
end

function M.get_last_write_state()
  local ev_err = spool.get_disk_error(M.get_spool_dir(), "events")
  if ev_err or state.last_write_state == "unknown" then
    return {
      sync_state = "unknown",
      disk_error = true,
      error = ev_err or state.last_write_error,
    }
  end
  return {
    sync_state = state.last_write_state,
    disk_error = false,
    error = nil,
  }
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

-- Note: unsafe blind rotation (deleting .2 / renaming .1 without checking acks) was
-- removed in v4 P12. Segment rotation is managed exclusively by coach.spool, which
-- never rotates away or deletes unsent bytes.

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

local function has_capability(capabilities, cap_name)
  if type(capabilities) ~= "table" then
    return false
  end
  for _, c in ipairs(capabilities) do
    if c == cap_name then
      return true
    end
  end
  return false
end

--- Resolve historical/retired rule metadata (topic_id, unit_id) without aliasing rule_id.
function M.resolve_legacy_topic_unit(rule_id)
  if type(rule_id) ~= "string" or rule_id == "" then
    return nil, nil
  end
  local ok_r, rules = pcall(require, "coach.rules")
  if ok_r and type(rules) == "table" then
    if type(rules.HISTORICAL_RULES) == "table" and type(rules.HISTORICAL_RULES[rule_id]) == "table" then
      local hr = rules.HISTORICAL_RULES[rule_id]
      return hr.topic_id, hr.unit_id
    end
    if type(rules.get_topic_id) == "function" then
      local tid = rules.get_topic_id(rule_id)
      local uid = type(rules.get_unit_id) == "function" and rules.get_unit_id(rule_id) or nil
      if tid then
        return tid, uid
      end
    end
  end
  local fb = RETIRED_RULE_FALLBACK[rule_id]
  if fb then
    return fb.topic_id, fb.unit_id
  end
  return nil, nil
end

--- Project and redact an event record for Studio export according to negotiated capabilities.
---   * Never emits new `resolved_self` or legacy `hint_escalated` event types.
---   * Preserves original opaque `event_id` verbatim.
---   * When `practice_v1` is NOT negotiated (old v1 server fallback or missing/expired snapshot),
---     emits ONLY the 10 v1 contract fields and maps practice outcomes conservatively.
function M.project_for_export(rec, capabilities)
  local ok, err, clean = policy.project_event_v1(rec, capabilities)
  if not ok or not clean then
    return false, err or "invalid_event_record", nil
  end

  local pr = (type(rec) == "table" and type(rec.practice) == "table") and rec.practice or nil
  local has_practice_v1 = has_capability(capabilities, "practice_v1")

  -- Legacy event_type / outcome export hygiene (never emit resolved_self outward).
  if clean.event_type == "resolved_self" then
    clean.event_type = "episode_resolved"
    if clean.outcome == nil or clean.outcome == "resolved_self" then
      clean.outcome = "open"
    end
  elseif clean.event_type == "hint_escalated" then
    clean.event_type = "hint_shown"
  end
  if clean.outcome == "resolved_self" then
    clean.outcome = "open"
  end

  if has_practice_v1 then
    return true, nil, clean
  end

  -- Conservative v1 outcome projection for older servers (Strategy §6).
  local outcome = clean.outcome
  if pr then
    if pr.answer_disclosed == true and (clean.event_type == "episode_resolved" or clean.event_type == "answer_viewed") then
      outcome = "needed_answer"
    elseif pr.terminal_state == "cleared" and pr.assistance == "assisted" and clean.event_type == "episode_resolved" then
      outcome = "resolved_guided"
    end
  end
  if outcome ~= nil and not V1_ALLOWED_OUTCOMES[outcome] then
    outcome = "open"
  end

  local v1 = {}
  for k, _ in pairs(V1_EXPORT_FIELDS) do
    if k == "outcome" then
      if outcome ~= nil then
        v1.outcome = outcome
      end
    elseif clean[k] ~= nil then
      v1[k] = clean[k]
    end
  end
  return true, nil, v1
end

--- Persist an already-built EventRecord durably via coach.spool.
--- Supports optional `write_opts.spool_dir` / `write_opts.mirror_path` for deferred writes.
function M.record_prebuilt(rec, cb, write_opts)
  write_opts = write_opts or {}
  local ok_val, val_err = policy.validate_event_record(rec)
  if not ok_val then
    if cb then
      cb(false, val_err or "validation_failed", { sync_state = "unknown" })
    end
    return rec
  end

  local ok_enc, line = json_encode(rec)
  if not ok_enc then
    state.last_write_state = "unknown"
    state.last_write_error = tostring(line)
    if cb then
      cb(false, line, { sync_state = "unknown", disk_error = true })
    end
    return rec
  end

  local dir = write_opts.spool_dir or M.get_spool_dir()
  local mirror_path = write_opts.mirror_path or M.get_path()
  state.summary_cache = nil
  state.weekly_cache = nil
  state.cached_queue_status = nil

  local ok_sp, sp_err, sp_info = spool.append(dir, "events", line .. "\n", {
    mirror_path = mirror_path,
  })
  if not ok_sp or (sp_info and sp_info.disk_error) then
    state.last_write_state = "unknown"
    state.last_write_error = sp_err or (sp_info and sp_info.mirror_error) or "spool_write_failed"
  else
    state.last_write_state = "queued"
    state.last_write_error = nil
  end

  if cb then
    cb(ok_sp and not (sp_info and sp_info.disk_error), sp_err or (sp_info and sp_info.mirror_error), sp_info)
  end

  if ok_sp then
    local bridge = package.loaded["coach.bridge"]
    if type(bridge) == "table" and bridge.notify_event_recorded then
      pcall(bridge.notify_event_recorded)
    end
  end

  return rec
end

--- Append an event durably via coach.spool (immutable segment committed after fsync+close).
--- Calls cb(ok, err, info) on completion so callers can mark lost/failed writes as `unknown`.
function M.record(fields, cb)
  local rec = M.build_record(fields)
  return M.record_prebuilt(rec, cb)
end

--- Append a validated catalog concept record durably via coach.spool.
--- Single durable write path for coach/capture.lua (no independent appender).
function M.record_concept(candidate, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  local ok_val, val_err, clean = policy.validate_concept_record(candidate)
  if not ok_val or not clean then
    if cb then
      cb(false, val_err or "invalid_concept_record", { sync_state = "unknown" })
    end
    return false, val_err or "invalid_concept_record", nil
  end
  local dir = opts.data_dir or M.get_dir()
  local mirror_path = opts.mirror_path
  state.weekly_cache = nil
  state.cached_queue_status = nil
  local ok_sp, sp_err, sp_info = spool.append(dir, "concepts", clean, {
    mirror_path = mirror_path,
    writer_id = opts.writer_id,
  })
  if not ok_sp or (sp_info and sp_info.disk_error) then
    state.last_write_state = "unknown"
    state.last_write_error = sp_err or (sp_info and sp_info.mirror_error) or "concept_write_failed"
  end
  if cb then
    cb(ok_sp, sp_err, sp_info)
  end
  return ok_sp, sp_err, clean
end

--- Append a validated metadata-only diff handoff record durably via coach.spool.
--- Single durable write path for coach/diff_coach.lua and coach/bridge.lua.
function M.record_handoff(candidate, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  local ok_val, val_err, clean = policy.validate_handoff_record(candidate)
  if not ok_val or not clean then
    if cb then
      cb(false, val_err or "invalid_handoff_record", { sync_state = "unknown" })
    end
    return false, val_err or "invalid_handoff_record", nil
  end
  local dir = opts.data_dir or M.get_dir()
  local mirror_path = opts.mirror_path
  state.weekly_cache = nil
  state.cached_queue_status = nil
  local ok_sp, sp_err, sp_info = spool.append(dir, "handoffs", clean, {
    mirror_path = mirror_path,
    writer_id = opts.writer_id,
  })
  if not ok_sp or (sp_info and sp_info.disk_error) then
    state.last_write_state = "unknown"
    state.last_write_error = sp_err or (sp_info and sp_info.mirror_error) or "handoff_write_failed"
  end
  if cb then
    cb(ok_sp, sp_err, sp_info)
  end
  return ok_sp, sp_err, clean
end

--- Quarantine a raw invalid/legacy record via coach.spool.
function M.quarantine_line(queue_name, raw_line, reason, data_dir)
  return spool.quarantine_line(data_dir or M.get_dir(), queue_name, raw_line, reason)
end

--- Create a stateful per-writer handle for offline batching & segment rotation.
function M.new_writer(stream, opts)
  opts = opts or {}
  local dir = opts.data_dir or M.get_dir()
  return spool.new_writer(dir, stream or "events", opts)
end

--- Identify historical pre-v4 / legacy records (including legacy `resolved_self`, `hint_escalated`,
--- retired rule IDs like `IDE0063`, or missing `practice`).
function M.is_legacy_event(ev)
  if type(ev) ~= "table" then
    return false
  end
  if ev.event_type == "resolved_self" or ev.outcome == "resolved_self" or ev.event_type == "hint_escalated" then
    return true
  end
  if type(ev.rule_id) == "string" and RETIRED_RULE_FALLBACK[ev.rule_id] ~= nil then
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

--- Non-destructively scan and migrate valid legacy records & IDs into the spool.
--- Design invariants:
---   * Preserves valid existing opaque `event_id`s verbatim (never regenerates them).
---   * Never modifies or deletes legacy files (`events.jsonl`, `concept_inbox.jsonl`,
---     `pending_diff_reviews.jsonl`, or old rotated `events.jsonl.1` / `.2`).
---   * Flags ambiguous old rotated files instead of blindly replaying or deleting them.
---   * Counts retired rule IDs and legacy event types (`resolved_self`, `hint_escalated`)
---     without inventing fake analyzer codes.
---   * Idempotent across repeated calls.
function M.migrate_legacy_ids(opts)
  opts = opts or {}
  local data_dir = opts.data_dir or M.get_dir()
  local spool_dir = opts.spool_dir or M.get_spool_dir()
  local events_path = opts.events_path or M.get_path()
  local concepts_path = opts.concepts_path or join_path(data_dir, "concept_inbox.jsonl")
  local handoffs_path = opts.handoffs_path or join_path(data_dir, "pending_diff_reviews.jsonl")

  local report = {
    preserved_ids = 0,
    legacy_events = 0,
    retired_rule_ids = 0,
    legacy_event_types = 0,
    resolved_topics = {},
    ambiguous_rotation_files = {},
    migrated_events = 0,
    migrated_concepts = 0,
    migrated_handoffs = 0,
    quarantined = 0,
    updated_epoch = os.time(),
  }

  -- Detect old v3 rotated ledger files (events.jsonl.1, events.jsonl.2, ...).
  -- Never delete or blindly replay ambiguous rotation offsets.
  for i = 1, 5 do
    local rot_path = events_path .. "." .. tostring(i)
    local rf = io.open(rot_path, "rb")
    if rf then
      rf:close()
      local bname = rot_path:match("[^/\\]+$") or rot_path
      table.insert(report.ambiguous_rotation_files, bname)
    end
  end

  local seen_ids = {}
  local f = io.open(events_path, "r")
  if f then
    for line in f:lines() do
      if line ~= "" then
        local ok_dec, obj = json_decode(line)
        if ok_dec and type(obj) == "table" then
          local eid = obj.event_id
          if type(eid) == "string" and eid ~= "" and not seen_ids[eid] then
            local ok_val = policy.validate_event_record(obj)
            if ok_val then
              seen_ids[eid] = true
              report.preserved_ids = report.preserved_ids + 1
            end
          end
          if M.is_legacy_event(obj) then
            report.legacy_events = report.legacy_events + 1
          end
          if obj.event_type == "resolved_self" or obj.event_type == "hint_escalated" or obj.outcome == "resolved_self" then
            report.legacy_event_types = report.legacy_event_types + 1
          end
          if type(obj.rule_id) == "string" and RETIRED_RULE_FALLBACK[obj.rule_id] then
            report.retired_rule_ids = report.retired_rule_ids + 1
            local tid = M.resolve_legacy_topic_unit(obj.rule_id)
            if tid then
              report.resolved_topics[obj.rule_id] = tid
            end
          end
        end
      end
    end
    f:close()
  end

  if opts.migrate_spool ~= false then
    local ev_mig = spool.migrate_legacy(spool_dir, "events", {
      legacy_path = events_path,
      validator = policy.validate_event_record,
      quarantine_name = "events",
    })
    local co_mig = spool.migrate_legacy(data_dir, "concepts", {
      legacy_path = concepts_path,
      validator = policy.validate_concept_record,
      quarantine_name = "concept_inbox",
    })
    local ho_mig = spool.migrate_legacy(data_dir, "handoffs", {
      legacy_path = handoffs_path,
      validator = policy.validate_handoff_record,
      quarantine_name = "pending_diff_reviews",
    })
    report.migrated_events = (ev_mig and ev_mig.migrated) or 0
    report.migrated_concepts = (co_mig and co_mig.migrated) or 0
    report.migrated_handoffs = (ho_mig and ho_mig.migrated) or 0
    report.quarantined = ((ev_mig and ev_mig.quarantined) or 0)
      + ((co_mig and co_mig.quarantined) or 0)
      + ((ho_mig and ho_mig.quarantined) or 0)
  end

  state.last_migration = report
  state.weekly_cache = nil
  state.cached_queue_status = nil
  return report
end

function M.get_last_migration()
  return state.last_migration
end

--- Read all events from legacy events.jsonl and committed spool segments.
--- Preserves raw duplicate rows inside events.jsonl (for historical audit / fold_episodes testing),
--- while deduplicating spool segment rows against event_ids already read from events.jsonl.
function M.read_events(limit, opts)
  opts = opts or {}
  local events = {}
  local file_seen = {}

  local path = M.get_path()
  local f = io.open(path, "r")
  if f then
    for line in f:lines() do
      if line ~= "" then
        local ok, obj = json_decode(line)
        if ok and type(obj) == "table" then
          local eid = obj.event_id
          if type(eid) == "string" and eid ~= "" then
            file_seen[eid] = true
          end
          if opts.annotate_legacy then
            obj.legacy = M.is_legacy_event(obj)
          end
          table.insert(events, obj)
        end
      end
    end
    f:close()
  end

  local spool_records = spool.read_all_records(M.get_spool_dir(), "events", { include_done = true })
  for _, obj in ipairs(spool_records) do
    local eid = obj.event_id
    if type(eid) ~= "string" or eid == "" or not file_seen[eid] then
      if type(eid) == "string" and eid ~= "" then
        file_seen[eid] = true
      end
      if opts.annotate_legacy then
        obj.legacy = M.is_legacy_event(obj)
      end
      table.insert(events, obj)
    end
  end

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

--- Read bounded trailing events from events.jsonl (skips head when file exceeds MAX_SUMMARY_BYTES).
local function read_events_bounded(max_bytes)
  local limit_bytes = max_bytes or M.MAX_SUMMARY_BYTES
  local path = M.get_path()
  local total_size = M.file_size_bytes(path)
  local truncated = false
  local skipped_bytes = 0
  local events = {}
  local file_seen = {}

  local f = io.open(path, "rb")
  if f then
    if total_size > limit_bytes then
      truncated = true
      skipped_bytes = total_size - limit_bytes
      f:seek("set", skipped_bytes)
      -- Discard partial first line after seek so JSON decode stays aligned.
      local _ = f:read("*l")
    end
    local chunk = f:read("*a") or ""
    f:close()
    for line in chunk:gmatch("[^\r\n]+") do
      if line ~= "" then
        local ok, obj = json_decode(line)
        if ok and type(obj) == "table" then
          local eid = obj.event_id
          if type(eid) == "string" and eid ~= "" then
            file_seen[eid] = true
          end
          table.insert(events, obj)
        end
      end
    end
  end

  if not truncated then
    local spool_records = spool.read_all_records(M.get_spool_dir(), "events", { include_done = true })
    for _, obj in ipairs(spool_records) do
      local eid = obj.event_id
      if type(eid) ~= "string" or eid == "" or not file_seen[eid] then
        if type(eid) == "string" and eid ~= "" then
          file_seen[eid] = true
        end
        table.insert(events, obj)
      end
    end
  end

  return events, truncated, skipped_bytes
end

--- Compute rolling 7-day & 30-day per-rule statistics from events.jsonl.
--- Preserves historical legacy reads (clearly labeled) and folds v4 practice episodes.
--- Cached in memory until mutated or `force_refresh == true`.
function M.get_summary(force_refresh)
  if state.summary_cache and not force_refresh then
    return state.summary_cache
  end

  state.summary_disk_reads = state.summary_disk_reads + 1
  local now = os.time()
  local cutoff_7d = now - (7 * 86400)
  local cutoff_30d = now - (30 * 86400)
  local events, truncated, skipped_bytes = read_events_bounded(M.MAX_SUMMARY_BYTES)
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

  -- Build bounded per-rule false-positive calibration (last 10 displays, raw denominator).
  local fp_events_by_rule = {}
  for _, ev in ipairs(events) do
    local et = ev.event_type
    local outcome = ev.outcome
    if et == "nudge_shown" or et == "dismissed_fp" or outcome == "dismissed_fp" then
      local rid = ev.rule_id or "UNKNOWN"
      fp_events_by_rule[rid] = fp_events_by_rule[rid] or {}
      table.insert(fp_events_by_rule[rid], {
        ts = parse_ts_epoch(ev),
        is_display = (et == "nudge_shown"),
        is_fp = (et == "dismissed_fp" or outcome == "dismissed_fp"),
      })
    end
  end
  local fp_calibration = {}
  for rid, items in pairs(fp_events_by_rule) do
    table.sort(items, function(a, b)
      return a.ts < b.ts
    end)
    local displays = 0
    local fp_total = 0
    local earliest = nil
    local window_fp = 0
    local recent_displays = {}
    for _, it in ipairs(items) do
      if it.ts > 0 and (earliest == nil or it.ts < earliest) then
        earliest = it.ts
      end
      if it.is_display then
        displays = displays + 1
        table.insert(recent_displays, { fp = false })
        if #recent_displays > M.FP_WINDOW_DISPLAYS then
          table.remove(recent_displays, 1)
        end
      end
      if it.is_fp then
        fp_total = fp_total + 1
        if #recent_displays > 0 then
          recent_displays[#recent_displays].fp = true
        else
          window_fp = window_fp + 1
        end
      end
    end
    for _, slot in ipairs(recent_displays) do
      if slot.fp then
        window_fp = window_fp + 1
      end
    end
    local fp_last_10 = math.min(window_fp, math.max(displays, fp_total))
    local age_days = earliest and math.max(0, (now - earliest) / 86400) or 0
    table.insert(fp_calibration, {
      rule_id = rid,
      displays_total = displays,
      fp_total = fp_total,
      fp_last_10 = fp_last_10,
      window_size = math.min(displays, M.FP_WINDOW_DISPLAYS),
      age_days = math.floor(age_days + 0.5),
      demote_to_manual = (fp_last_10 >= M.FP_DEMOTE_THRESHOLD),
    })
  end
  table.sort(fp_calibration, function(a, b)
    if a.demote_to_manual ~= b.demote_to_manual then
      return a.demote_to_manual
    end
    if a.fp_last_10 ~= b.fp_last_10 then
      return a.fp_last_10 > b.fp_last_10
    end
    return a.rule_id < b.rule_id
  end)

  state.summary_cache = {
    totals = totals,
    by_rule = by_rule,
    ranked = ranked,
    episodes = folded.episodes,
    fp_calibration = fp_calibration,
    truncated = truncated,
    skipped_bytes = skipped_bytes,
    computed_epoch = now,
  }
  state.weekly_cache = nil
  return state.summary_cache
end

--- Return cached summary aggregate without forcing a disk re-read.
function M.get_cached_summary()
  return M.get_summary(false)
end

local function is_ambiguous_topic(ep)
  local tid = ep and ep.topic_id
  if type(tid) ~= "string" or tid == "" or tid == "unknown" then
    return true
  end
  if tid == "general" and (type(ep.unit_id) ~= "string" or ep.unit_id == "") then
    return true
  end
  return false
end

local function has_fresh_studio_check(ep, studio_checks, delay_sec)
  if type(studio_checks) ~= "table" or #studio_checks == 0 then
    return false
  end
  local ep_topic = ep.topic_id
  local ep_unit = ep.unit_id
  for _, ch in ipairs(studio_checks) do
    if type(ch) == "table" and not ch.ambiguous and not ch.override then
      local ts = tonumber(ch.ts_epoch) or 0
      if ts >= (ep.last_ts + delay_sec) then
        local topic_match = (type(ep_topic) == "string" and ep_topic ~= "" and ep_topic ~= "general" and ch.topic_id == ep_topic)
        local unit_match = (not topic_match and type(ep_unit) == "string" and ep_unit ~= "" and ch.unit_id == ep_unit)
        local diff_case = (ch.case_id == nil or ch.case_id ~= ep.episode_id)
        if (topic_match or unit_match) and diff_case then
          return true
        end
      end
    end
  end
  return false
end

--- Compute the `mw` weekly delayed-check view from cached aggregates (STRATEGY-V4 §8 / P19).
--- Never estimates transfer from editor activity alone.
--- Never includes streaks, token savings, LOC, hint-depth targets, speed-to-fix scores, or retirement by silence.
--- Uses cached summary & cached queue status (zero disk rescans on warm calls).
function M.get_weekly_review(opts)
  opts = opts or {}
  local can_use_cache = (not opts.force_refresh)
    and opts.now == nil
    and opts.studio_checks == nil
    and opts.queue_status == nil
  if can_use_cache and state.weekly_cache then
    return state.weekly_cache
  end

  local now = tonumber(opts.now) or os.time()
  local delay_sec = M.DELAYED_CHECK_DAYS * 86400
  local summary = M.get_summary(opts.force_refresh == true)
  local queue = opts.queue_status or state.cached_queue_status or {
    sync_state = "unknown",
    unsent_events = 0,
    unsynced_bytes = 0,
    quarantined_events = 0,
    held_uncertain_handoffs = 0,
    last_sync_ts = nil,
  }
  local t = summary.totals or {}
  local studio_checks = opts.studio_checks

  local due_delayed = {}
  local awaiting = {}
  local excluded_ambiguous = 0
  local override_count = 0
  local missing_topic_mapping = false

  for _, ep in pairs(summary.episodes or {}) do
    local is_assisted = (ep.assistance == "assisted")
      or ((ep.max_level_viewed or 0) >= 2)
      or ep.bypass_confirmed == true
      or ep.answer_disclosed == true
    local has_override = (ep.bypass_confirmed == true)
    if has_override then
      override_count = override_count + 1
    end

    if is_assisted and not has_override then
      if is_ambiguous_topic(ep) then
        excluded_ambiguous = excluded_ambiguous + 1
      elseif ep.last_ts and ep.last_ts > 0 then
        local has_topic = (type(ep.topic_id) == "string" and ep.topic_id ~= "" and ep.topic_id ~= "general")
        if not has_topic then
          missing_topic_mapping = true
        end
        local checked = has_fresh_studio_check(ep, studio_checks, delay_sec)
        if not checked then
          local age_sec = math.max(0, now - ep.last_ts)
          local item = {
            episode_id = ep.episode_id,
            rule_id = ep.rule_id,
            topic_id = has_topic and ep.topic_id or nil,
            unit_id = ep.unit_id,
            level_scope = has_topic and "topic" or "unit",
            assistance = ep.assistance,
            max_level_viewed = ep.max_level_viewed or 0,
            attempt = ep.attempt,
            first_attempt_verdict = ep.first_attempt_verdict,
            check = ep.check or "none",
            execution = ep.execution or "not_run",
            terminal_state = ep.terminal_state or "open",
            last_ts = ep.last_ts,
            age_days = math.floor(age_sec / 86400),
            age_sec = age_sec,
          }
          if age_sec >= delay_sec then
            table.insert(due_delayed, item)
          else
            table.insert(awaiting, item)
          end
        end
      end
    end
  end

  table.sort(due_delayed, function(a, b)
    if a.last_ts ~= b.last_ts then
      return a.last_ts < b.last_ts
    end
    local ta = tostring(a.topic_id or a.unit_id or "")
    local tb = tostring(b.topic_id or b.unit_id or "")
    if ta ~= tb then
      return ta < tb
    end
    return tostring(a.episode_id) < tostring(b.episode_id)
  end)

  table.sort(awaiting, function(a, b)
    if a.last_ts ~= b.last_ts then
      return a.last_ts < b.last_ts
    end
    return tostring(a.episode_id) < tostring(b.episode_id)
  end)

  -- Optional Studio check aggregation (counts unsuccessful and assisted in denominator).
  local transfer_by_key = {}
  local studio_ambiguous = 0
  local studio_overrides = 0
  local studio_unit_level = false
  if type(studio_checks) == "table" then
    for _, ch in ipairs(studio_checks) do
      if type(ch) == "table" then
        if ch.ambiguous then
          studio_ambiguous = studio_ambiguous + 1
        elseif ch.override then
          studio_overrides = studio_overrides + 1
        else
          local has_topic = (type(ch.topic_id) == "string" and ch.topic_id ~= "")
          local key = has_topic and ch.topic_id or tostring(ch.unit_id or "unknown")
          local scope = has_topic and "topic" or "unit"
          if not has_topic then
            studio_unit_level = true
          end
          local bucket = transfer_by_key[key]
          if not bucket then
            bucket = { key = key, scope = scope, passing = 0, eligible = 0 }
            transfer_by_key[key] = bucket
          end
          bucket.eligible = bucket.eligible + 1
          if ch.passed == true and ch.assistance == "none" then
            bucket.passing = bucket.passing + 1
          end
        end
      end
    end
  end
  local transfer_rows = {}
  for _, row in pairs(transfer_by_key) do
    table.insert(transfer_rows, row)
  end
  table.sort(transfer_rows, function(a, b)
    return a.key < b.key
  end)

  local total_excluded_ambiguous = excluded_ambiguous + studio_ambiguous
  local total_overrides = override_count + studio_overrides
  local report_scope = (missing_topic_mapping or studio_unit_level) and "unit" or "topic"

  local status
  local quiet_week
  local unresolved = nil
  local missing_evidence = {}
  local next_action

  if #due_delayed > 0 then
    status = "action_available"
    quiet_week = false
    unresolved = due_delayed[1]
    table.insert(
      missing_evidence,
      string.format(
        "No fresh Studio check recorded at least %d days after assisted practice (%dd old).",
        M.DELAYED_CHECK_DAYS,
        unresolved.age_days
      )
    )
    if unresolved.execution == "not_run" then
      table.insert(missing_evidence, "Execution check (test/debugger) was not run in the editor.")
    end
    if unresolved.first_attempt_verdict == nil or unresolved.first_attempt_verdict == "not_run" then
      table.insert(missing_evidence, "First prediction verdict is still unverified.")
    end
    if unresolved.level_scope == "unit" then
      table.insert(missing_evidence, "Topic mapping unavailable — reporting unit-level result.")
    end
    local target_label = unresolved.topic_id and ("topic `" .. unresolved.topic_id .. "`")
      or ("unit `" .. tostring(unresolved.unit_id or "unknown") .. "` (unit-level)")
    next_action = string.format(
      "Run a fresh unassisted prediction check in Studio for %s (different case, no hints).",
      target_label
    )
  elseif #awaiting > 0 then
    status = "awaiting_check"
    quiet_week = true
    table.insert(
      missing_evidence,
      string.format(
        "%d assisted prediction(s) waiting for the %d-day delayed check window.",
        #awaiting,
        M.DELAYED_CHECK_DAYS
      )
    )
    next_action = "Insufficient evidence for a delayed check yet — wait until 7 days have elapsed or open Studio when due."
  else
    status = "insufficient_evidence"
    quiet_week = true
    table.insert(
      missing_evidence,
      string.format(
        "Insufficient evidence: no assisted predictions eligible for a delayed (>= %dd) fresh Studio check.",
        M.DELAYED_CHECK_DAYS
      )
    )
    if (t.legacy_resolved_self_7d or 0) > 0 then
      table.insert(
        missing_evidence,
        string.format(
          "%d legacy resolved_self row(s) are historical only and cannot establish independent understanding.",
          t.legacy_resolved_self_7d
        )
      )
    end
    next_action = "Insufficient evidence — a quiet week can have zero editor hints. Practice one prediction (<leader>mc) when ready."
  end

  local demoted_rules = {}
  for _, cal in ipairs(summary.fp_calibration or {}) do
    if cal.demote_to_manual then
      table.insert(demoted_rules, cal)
    end
  end

  local result = {
    status = status,
    quiet_week = quiet_week,
    window_days = M.DELAYED_CHECK_DAYS,
    report_scope = report_scope,
    unresolved_prediction = unresolved,
    due_delayed_count = #due_delayed,
    awaiting_check_count = #awaiting,
    missing_evidence = missing_evidence,
    next_action = next_action,
    transfer_rows = transfer_rows,
    excluded_ambiguous_count = total_excluded_ambiguous,
    override_count = total_overrides,
    legacy_resolved_self_7d = t.legacy_resolved_self_7d or 0,
    legacy_events = t.legacy_events or 0,
    fp_calibration = summary.fp_calibration or {},
    demoted_rules = demoted_rules,
    observability = {
      sync_state = queue.sync_state or "unknown",
      unsent_events = queue.unsent_events or 0,
      unsynced_bytes = queue.unsynced_bytes or 0,
      quarantined_events = queue.quarantined_events or 0,
      held_uncertain_handoffs = queue.held_uncertain_handoffs or 0,
      last_sync_ts = queue.last_sync_ts,
      blocked_spend_7d = t.budget_blocked_7d or 0,
      truncated = summary.truncated == true,
      skipped_bytes = summary.skipped_bytes or 0,
    },
    computed_epoch = now,
  }

  if can_use_cache then
    state.weekly_cache = result
  end
  return result
end

function M.get_cached_weekly_review(opts)
  return M.get_weekly_review(opts)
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

--- Compute local spool queue lag from coach.spool cursor & segments (never blocks on network).
--- Updates the in-memory cached queue status returned by `get_cached_queue_status()`.
function M.queue_lag()
  local dir = M.get_dir()
  local ev_st = spool.status(M.get_spool_dir(), "events")
  local c_st = spool.status(dir, "concepts")
  local h_st = spool.status(dir, "handoffs")
  local total_bytes = M.file_size_bytes()
  local legacy_concepts = count_jsonl_lines(join_path(dir, "concept_inbox.jsonl"))
  local legacy_handoffs = count_jsonl_lines(join_path(dir, "pending_diff_reviews.jsonl"))

  local sync_state = ev_st.sync_state
  if ev_st.disk_error or c_st.disk_error or h_st.disk_error or state.last_write_state == "unknown" then
    sync_state = "unknown"
  end

  local lag = {
    total_bytes = math.max(total_bytes, ev_st.pending_bytes or 0),
    synced_bytes = math.max(0, total_bytes - (ev_st.pending_bytes or 0)),
    unsynced_bytes = ev_st.pending_bytes or 0,
    unsent_events = ev_st.pending_count or 0,
    ready_segments = ev_st.ready_segments or 0,
    claimed_segments = ev_st.claimed_segments or 0,
    quarantined_events = ev_st.quarantined_count or 0,
    quarantined_concepts = c_st.quarantined_count or 0,
    quarantined_handoffs = h_st.quarantined_count or 0,
    held_uncertain_handoffs = h_st.held_uncertain or 0,
    partial_tail = ev_st.partial_tail == true or c_st.partial_tail == true or h_st.partial_tail == true,
    sync_state = sync_state,
    disk_error = ev_st.disk_error or c_st.disk_error or h_st.disk_error or state.last_write_state == "unknown",
    last_sync_ts = ev_st.last_sync_ts or c_st.last_sync_ts or h_st.last_sync_ts,
    concept_inbox_count = math.max(c_st.pending_count or 0, legacy_concepts),
    pending_diff_reviews = math.max(h_st.pending_count or 0, legacy_handoffs),
    last_migration = state.last_migration,
    updated_epoch = os.time(),
  }
  state.cached_queue_status = lag
  return lag
end

--- Return cached queue status without unnecessary disk rescans (no network, <1ms).
--- Pass `{ refresh = true }` to recompute from local spool metadata.
function M.get_cached_queue_status(opts)
  opts = opts or {}
  if state.cached_queue_status and not opts.refresh then
    return state.cached_queue_status
  end
  return M.queue_lag()
end

return M
