-- coach/ledger.lua
-- Append-only JSONL event ledger at stdpath("data")/coach/events.jsonl.
-- Strictly metadata-only: rule id, level, mode, hashed repo id, timestamps, outcome.
-- ZERO source code, ZERO code snippets, ZERO file paths beyond a hash.
-- Features:
--   * 10 MB rotation (keeps .1 and .2 archives)
--   * Non-blocking vim.uv fs writes with safe fallback for headless/stubbed tests
--   * Rolling 7-day & 30-day per-rule summaries, self-solve rate, and queue lag metrics

local M = {}

local MAX_BYTES = 10 * 1024 * 1024 -- 10 MB
local SCHEMA_VERSION = 1

M.VALID_EVENT_TYPES = {
  nudge_shown = true,
  hint_shown = true,
  hint_escalated = true, -- Phase 2 compatibility
  answer_viewed = true,
  self_explanation = true,
  resolved_self = true,
  resolved_guided = true,
  episode_resolved = true, -- Phase 2 compatibility
  dismissed_fp = true,
  episode_dismissed = true, -- Phase 2 compatibility
  concept_captured = true,
  diff_review = true,
  test_failure = true,
  bypassed_ladder = true,
  budget_blocked = true,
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
  if vim and vim.fn and vim.fn.sha256 then
    local ok, h = pcall(vim.fn.sha256, input)
    if ok and type(h) == "string" then
      return h:sub(1, 12)
    end
  end
  local hash = 5381
  for i = 1, #input do
    hash = ((hash * 33) + input:byte(i)) % 4294967296
  end
  return string.format("%012x", hash)
end

local function make_event_id()
  state.seq = state.seq + 1
  local now = os.time()
  local rand = math.random(100000, 999999)
  return string.format("ev-%d-%d-%d", now, state.seq, rand)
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

local function sanitize_curriculum_ref(ref)
  if type(ref) ~= "table" then
    return nil
  end
  return {
    book = tonumber(ref.book),
    chapter = tonumber(ref.chapter),
  }
end

--- Build a strictly metadata-only EventRecord (zero code, zero snippets, zero paths).
function M.build_record(fields)
  fields = fields or {}
  local rec = {
    schema_version = SCHEMA_VERSION,
    event_id = fields.event_id or make_event_id(),
    ts = fields.ts or os.date("!%Y-%m-%dT%H:%M:%SZ"),
    ts_epoch = fields.ts_epoch or os.time(),
    host = fields.host or host_tag(),
    project_hash = fields.project_hash or M.project_hash(fields.project_root),
    mode = (fields.mode == "study" or fields.mode == "work") and fields.mode or "work",
    event_type = fields.event_type or "nudge_shown",
    rule_id = tostring(fields.rule_id or "UNKNOWN"):sub(1, 64),
    habit_category = tostring(fields.habit_category or "general"):sub(1, 32),
    curriculum_ref = sanitize_curriculum_ref(fields.curriculum_ref),
    blind_spot_match = fields.blind_spot_match == true,
    level = tonumber(fields.level) or 0,
    max_level_viewed = tonumber(fields.max_level_viewed) or tonumber(fields.level) or 0,
    outcome = fields.outcome and tostring(fields.outcome):sub(1, 32) or nil,
    self_explained = fields.self_explained == true,
    time_to_fix_sec = tonumber(fields.time_to_fix_sec),
    bypassed_ladder = fields.bypassed_ladder == true or fields.event_type == "bypassed_ladder",
    llm_tier = tostring(fields.llm_tier or "none"):sub(1, 16),
    cost_usd = tonumber(fields.cost_usd) or 0.0,
  }
  if fields.cached ~= nil then
    rec.cached = fields.cached == true
  end
  if fields.hunk_count ~= nil then
    rec.hunk_count = tonumber(fields.hunk_count)
  end
  if fields.finding_count ~= nil then
    rec.finding_count = tonumber(fields.finding_count)
  end
  if fields.failure_streak ~= nil then
    rec.failure_streak = tonumber(fields.failure_streak)
  end
  if fields.unlocked ~= nil then
    rec.unlocked = fields.unlocked == true
  end
  return rec
end

--- Append an event asynchronously via vim.uv (falls back gracefully if uv unavailable).
function M.record(fields, cb)
  local rec = M.build_record(fields)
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

--- Read all events from disk (up to limit tail if specified).
function M.read_events(limit)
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

--- Compute rolling 7-day & 30-day per-rule statistics from events.jsonl.
function M.get_summary(force_refresh)
  if state.summary_cache and not force_refresh then
    return state.summary_cache
  end

  local now = os.time()
  local cutoff_7d = now - (7 * 86400)
  local cutoff_30d = now - (30 * 86400)
  local events = M.read_events()

  local by_rule = {}
  local totals = {
    total_events = #events,
    nudges_7d = 0,
    nudges_30d = 0,
    hints_shown_7d = 0,
    answers_viewed_7d = 0,
    resolved_self_7d = 0,
    resolved_guided_7d = 0,
    needed_answer_7d = 0,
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
        resolved_guided = 0,
        needed_answer = 0,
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
      if outcome == "resolved_self" or et == "resolved_self" then
        r.resolved_self = r.resolved_self + 1
        totals.resolved_self_7d = totals.resolved_self_7d + 1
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
