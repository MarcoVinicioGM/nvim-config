-- coach/ladder.lua
-- Centralized attempt & assistance state machine (v4 P05):
--   * Opaque episode IDs (<install>-<session>-<seq>)
--   * Single pure-capable reducer (M.reduce) with injected clock
--   * Separate view_level vs monotonic max_level_viewed and monotonic assistance
--   * Immutable first attempts + explicit skips + observed checks
--   * Separate terminal states (cleared, dismissed_fp, dismissed_known, closed_practice,
--     expired, unloaded, unknown) — never emits new `resolved_self` or independent credit
--   * Bounded in-memory session cache only (zero disk answer caching, zero comment stripping)
--   * Distinct identity per finding (two nearby findings stay strictly distinct)
--   * Delegates root/mode/disclosure authority to coach/policy.lua (no global detected_mode)

local M = {}

local rules = require("coach.rules")
local ledger = require("coach.ledger")
local policy = require("coach.policy")

-- ==================== CONSTANTS ====================
local PER_RULE_COOLDOWN_SEC = 20 * 60 -- 20 min per rule_id across files
local GLOBAL_HOUR_CAP = 12 -- max 12 proactive nudges per rolling hour
local MAX_PER_SAVE = 1 -- at most 1 surfaced finding per buffer on automatic save
local BADGE_PULSE_COOLDOWN_SEC = 5 * 60 -- max 1 badge pulse per 5 min
local THRASH_WINDOW_SEC = 30 -- rapid save thrash window
local THRASH_MAX_SAVES = 3 -- 4th save in 30s suppresses nudges for that buffer
local EPISODE_TTL_SEC = 15 * 60 -- bounded episode lifetime
local SESSION_CACHE_MAX = 64 -- bounded in-memory session cache (zero disk writes)

local STATE_BY_LEVEL = {
  [0] = "L0_SIGNAL",
  [1] = "L1_QUESTION",
  [2] = "L2_NUDGE",
  [3] = "L3_CONCEPT_DOC",
  [4] = "L4_GUIDED",
  [5] = "L5_ANSWER",
}

local TERMINAL_STATE_LABEL = {
  cleared = "CLEARED",
  dismissed_fp = "DISMISSED_FP",
  dismissed_known = "DISMISSED_KNOWN",
  closed_practice = "CLOSED_PRACTICE",
  expired = "EXPIRED",
  unloaded = "UNLOADED",
  unknown = "UNKNOWN",
}

local VALID_TERMINAL_STATES = {
  cleared = true,
  dismissed_fp = true,
  dismissed_known = true,
  closed_practice = true,
  expired = true,
  unloaded = true,
  unknown = true,
}

-- ==================== STATE ====================
local state = {
  clock_fn = nil, -- optional injected clock returning epoch seconds
  quiet_until = 0, -- epoch seconds; math.huge = quiet for session
  active_episodes = {}, -- [bufnr] = { Episode, ... }
  save_timestamps = {}, -- [bufnr] = { epoch, ... }
  rule_cooldowns = {}, -- [rule_id] = last_surfaced_epoch (across files)
  hourly_nudges = {}, -- { epoch, ... }
  last_badge_pulse = nil,
  dismissed_occurrences = {}, -- ["file_hash:finding_key"] = true
  muted_rules = nil, -- lazy loaded from stdpath("data")/coach/muted-rules.json
  local_repo_ignores = nil, -- lazy loaded from stdpath("data")/coach/repo-ignores.json
  repo_ignores_cache = {}, -- [canonical_root] = { [rule_id] = true } (merged local + read-only legacy)
  cache_dir_override = nil, -- kept only for path-helper compatibility; answers are never written to disk
  anchor_ns = nil, -- lazy extmark namespace for live episode anchors
  session_cache = {}, -- [cache_key] = { text, model, level, rule_id, created_at }
  session_cache_order = {}, -- FIFO/LRU eviction queue
  seq = 0,
  req_seq = 0,
}

local function now_sec(override)
  if type(override) == "number" then
    return override
  end
  if type(state.clock_fn) == "function" then
    return state.clock_fn()
  end
  return os.time()
end

function M.set_clock(fn)
  state.clock_fn = fn
end

local function join_path(...)
  if vim and vim.fs and vim.fs.joinpath then
    return vim.fs.joinpath(...)
  end
  return table.concat({ ... }, "/")
end

local function muted_rules_path()
  local base = (vim and vim.fn and vim.fn.stdpath and vim.fn.stdpath("data")) or "."
  return join_path(base, "coach", "muted-rules.json")
end

local function repo_ignores_path()
  local base = (vim and vim.fn and vim.fn.stdpath and vim.fn.stdpath("data")) or "."
  return join_path(base, "coach", "repo-ignores.json")
end

function M.get_repo_ignores_path()
  return repo_ignores_path()
end

function M.get_muted_rules_path()
  return muted_rules_path()
end

--- Path helper retained for compatibility; answer payloads are kept in memory only (zero disk cache).
function M.get_cache_dir()
  if state.cache_dir_override then
    return state.cache_dir_override
  end
  local base = (vim and vim.fn and vim.fn.stdpath and vim.fn.stdpath("cache")) or "."
  return join_path(base, "coach", "hints")
end

function M.set_cache_dir(dir)
  state.cache_dir_override = dir
end

local function load_json_file(path)
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local content = f:read("*a")
  f:close()
  if not content or content == "" then
    return nil
  end
  local ok, data = pcall(function()
    if vim and vim.json and vim.json.decode then
      return vim.json.decode(content)
    end
    return vim.fn.json_decode(content)
  end)
  return ok and type(data) == "table" and data or nil
end

local function save_json_file(path, tbl)
  local dir = path:match("^(.*)[/\\][^/\\]+$")
  if dir and vim and vim.fn and vim.fn.mkdir then
    pcall(vim.fn.mkdir, dir, "p")
  end
  local ok, encoded = pcall(function()
    if vim and vim.json and vim.json.encode then
      return vim.json.encode(tbl)
    end
    return vim.fn.json_encode(tbl)
  end)
  if not ok then
    return false
  end
  local f = io.open(path, "w")
  if not f then
    return false
  end
  f:write(encoded .. "\n")
  f:close()
  return true
end

local function get_muted_rules()
  if state.muted_rules == nil then
    state.muted_rules = load_json_file(muted_rules_path()) or {}
  end
  return state.muted_rules
end

local function get_local_repo_ignores_map()
  if state.local_repo_ignores == nil then
    state.local_repo_ignores = load_json_file(repo_ignores_path()) or {}
  end
  return state.local_repo_ignores
end

local function canonical_root_key(root)
  if type(root) ~= "string" or root == "" then
    return nil
  end
  return policy.canonicalize_path(root) or root
end

local function get_repo_ignores(root)
  if not root or root == "" then
    return {}
  end
  local ckey = canonical_root_key(root)
  if not state.repo_ignores_cache[ckey] then
    local set = {}
    -- 1. Read legacy <root>/.coach-ignore.json (READ-ONLY; never write into projects).
    local legacy = load_json_file(join_path(root, ".coach-ignore.json")) or {}
    for _, rid in ipairs(legacy.rules or {}) do
      set[rid] = true
    end
    -- 2. Merge local preferences stored under stdpath("data")/coach/repo-ignores.json.
    local local_map = get_local_repo_ignores_map()
    local local_entry = local_map[ckey] or local_map[root]
    if type(local_entry) == "table" then
      for _, rid in ipairs(local_entry.rules or local_entry) do
        if type(rid) == "string" then
          set[rid] = true
        end
      end
    end
    state.repo_ignores_cache[ckey] = set
  end
  return state.repo_ignores_cache[ckey]
end

local function get_anchor_ns()
  if state.anchor_ns == nil and vim and vim.api and vim.api.nvim_create_namespace then
    state.anchor_ns = vim.api.nvim_create_namespace("coach_anchors")
  end
  return state.anchor_ns
end

local function attach_anchor(ep)
  if not (ep and vim and vim.api and type(ep.bufnr) == "number" and ep.bufnr > 0 and vim.api.nvim_buf_is_valid(ep.bufnr)) then
    return
  end
  local ns = get_anchor_ns()
  if not ns then
    return
  end
  local line_count = vim.api.nvim_buf_line_count(ep.bufnr)
  if line_count <= 0 then
    return
  end
  local row = math.max(0, math.min(tonumber(ep.lnum) or 0, line_count - 1))
  local ok_e, id = pcall(vim.api.nvim_buf_set_extmark, ep.bufnr, ns, row, 0, {
    id = ep.extmark_id,
    right_gravity = true,
  })
  if ok_e and id then
    ep.extmark_id = id
  end
end

local function clear_anchor(ep)
  if not (ep and ep.extmark_id and vim and vim.api and type(ep.bufnr) == "number" and vim.api.nvim_buf_is_valid(ep.bufnr)) then
    return
  end
  local ns = get_anchor_ns()
  if ns then
    pcall(vim.api.nvim_buf_del_extmark, ep.bufnr, ns, ep.extmark_id)
  end
  ep.extmark_id = nil
end

function M.sync_anchor(ep)
  if not (ep and ep.extmark_id and vim and vim.api and type(ep.bufnr) == "number" and vim.api.nvim_buf_is_valid(ep.bufnr)) then
    return nil
  end
  local ns = get_anchor_ns()
  if not ns then
    return nil
  end
  local ok, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, ep.bufnr, ns, ep.extmark_id, {})
  if ok and type(pos) == "table" and pos[1] ~= nil then
    local delta = pos[1] - (ep.lnum or 0)
    ep.lnum = pos[1]
    ep.end_lnum = math.max(ep.lnum, (ep.end_lnum or ep.lnum) + delta)
    return ep.lnum
  end
  return nil
end

local function sha256_hex(raw)
  if vim and vim.fn and vim.fn.sha256 then
    local ok, h = pcall(vim.fn.sha256, raw)
    if ok and type(h) == "string" and #h > 0 then
      return h
    end
  end
  local hash = 5381
  for i = 1, #raw do
    hash = ((hash * 33) + raw:byte(i)) % 4294967296
  end
  return string.format("%08x", hash)
end

-- ==================== MODE POLICY (PER-ROOT, NO GLOBAL DETECTED MODE) ====================

--- Resolve mode for a buffer without mutating any global detected_mode.
function M.detect_mode(bufnr, markers)
  return policy.resolve_mode({
    bufnr = bufnr or 0,
    study_markers = markers,
    ignore_session_override = true,
  })
end

function M.get_mode(opts)
  return policy.resolve_mode(opts)
end

local function close_study_episodes_for_work_switch(target_canonical_root, now)
  local closed = {}
  for _, list in pairs(state.active_episodes) do
    local snapshot = {}
    for _, ep in ipairs(list) do
      table.insert(snapshot, ep)
    end
    for _, ep in ipairs(snapshot) do
      local root_matches = (target_canonical_root == nil)
        or (ep.canonical_root == target_canonical_root)
        or (ep.project_root ~= nil and policy.canonicalize_path(ep.project_root) == target_canonical_root)
      if ep.mode == "study" and ep.terminal_state == "open" and root_matches then
        local res = M.reduce(ep, {
          type = "terminate",
          terminal_state = "closed_practice",
          reason = "mode_switched_to_work",
          now = now,
        })
        table.insert(closed, res)
      end
    end
  end
  return closed
end

--- Set mode ("study" | "work" | "auto") scoped to a root when opts.root/opts.bufnr is given,
--- or session fallback when no root is active. Switching to "work" closes active study episodes
--- as `closed_practice` and cancels pending reveals without undoing help or granting export rights.
function M.set_mode(mode, opts)
  opts = opts or {}
  local now = now_sec(opts.now)

  local target_root = nil
  if type(opts.root) == "string" and opts.root ~= "" then
    target_root = policy.canonicalize_path(opts.root)
  elseif type(opts.bufnr) == "number" then
    local cls = policy.classify_origin({ bufnr = opts.bufnr })
    target_root = cls.canonical_root or cls.canonical_path
  end

  if mode == "auto" or mode == nil then
    if target_root then
      policy.set_root_mode_override(target_root, "auto")
    else
      policy.set_session_mode_override("auto")
      if vim and vim.api then
        local cur = vim.api.nvim_get_current_buf()
        local cls = policy.classify_origin({ bufnr = cur })
        if cls.canonical_root then
          policy.set_root_mode_override(cls.canonical_root, "auto")
        end
      end
    end
    return M.get_mode(opts)
  end

  if mode ~= "study" and mode ~= "work" then
    return nil, "Mode must be 'study', 'work', or 'auto'"
  end

  if target_root then
    local ok, err = policy.set_root_mode_override(target_root, mode)
    if not ok then
      return nil, err
    end
  else
    policy.set_session_mode_override(mode)
  end

  if mode == "work" then
    close_study_episodes_for_work_switch(target_root, now)
  end

  -- Cancel any in-flight AI requests on mode change (prevents mid-stream leaks).
  local loaded_ai = package.loaded["config.ai"]
  if type(loaded_ai) == "table" then
    if target_root and loaded_ai.cancel_for_root then
      pcall(loaded_ai.cancel_for_root, target_root, "mode_changed:" .. mode)
    elseif loaded_ai.cancel_all then
      pcall(loaded_ai.cancel_all, "mode_changed:" .. mode)
    end
  end

  -- When entering study mode, scrub cached work UI buffers so reopen cannot leak work answers.
  if mode == "study" then
    for _, mod_name in ipairs({ "ai-tools", "mentor-rag", "coach.csharp_docs_internal" }) do
      local mod = package.loaded[mod_name]
      if type(mod) == "table" and mod.clear_cached_output then
        pcall(mod.clear_cached_output, "mode_changed:study")
      end
    end
  end

  return mode
end

-- ==================== QUIET MODE ====================

function M.is_quiet(now)
  now = now_sec(now)
  return state.quiet_until > now
end

function M.set_quiet(duration_sec, now)
  now = now_sec(now)
  if duration_sec == false or duration_sec == 0 then
    state.quiet_until = 0
  elseif duration_sec == true or duration_sec == "session" then
    state.quiet_until = math.huge
  else
    state.quiet_until = now + (tonumber(duration_sec) or (30 * 60))
  end
  return M.is_quiet(now)
end

function M.toggle_quiet(now)
  now = now_sec(now)
  if M.is_quiet(now) then
    state.quiet_until = 0
    return false
  else
    state.quiet_until = math.huge
    return true
  end
end

-- ==================== FINDING IDENTITY & EPISODE CREATION ====================

--- Build a distinct finding identity so two nearby findings (same rule on adjacent lines
--- or different columns on the same line) never collide or merge.
function M.finding_key(f)
  if type(f) ~= "table" then
    return "UNKNOWN:0:0:0:0"
  end
  if type(f.finding_key) == "string" and f.finding_key ~= "" then
    return f.finding_key
  end
  local rid = tostring(f.rule_id or "UNKNOWN")
  local lnum = tonumber(f.lnum) or 0
  local col = tonumber(f.col) or 0
  local end_lnum = tonumber(f.end_lnum) or lnum
  local end_col = tonumber(f.end_col) or col
  local anchor = tostring(f.anchor or "")
  return string.format("%s|%s|%d:%d-%d:%d", rid, anchor, lnum, col, end_lnum, end_col)
end

local function normalize_origin(raw)
  if
    raw == "save"
    or raw == "manual"
    or raw == "review"
    or raw == "test"
    or raw == "mentor"
    or raw == "docs"
    or raw == "ai"
  then
    return raw
  end
  return "manual"
end

local function ensure_episode_fields(ep, now)
  now = now_sec(now)
  if not ep.episode_id then
    if type(ep.id) == "string" and ep.id:match("^[A-Za-z0-9_%-]+$") then
      ep.episode_id = ep.id
    else
      state.seq = state.seq + 1
      ep.episode_id = policy.new_episode_id(state.seq, ledger.get_dir())
      ep.id = ep.episode_id
    end
  end
  if not ep.id then
    ep.id = ep.episode_id
  end
  if ep.seq == nil then
    ep.seq = 0
  end
  if ep.origin == nil then
    ep.origin = "manual"
  end
  if ep.view_level == nil then
    ep.view_level = tonumber(ep.level) or 0
  end
  if ep.level == nil then
    ep.level = ep.view_level
  end
  if ep.max_level_viewed == nil then
    ep.max_level_viewed = ep.view_level
  end
  if ep.assistance == nil then
    if ep.bypassed_ladder or ep.max_level_viewed >= 2 then
      ep.assistance = "assisted"
    elseif ep.cued and ep.max_level_viewed >= 1 then
      ep.assistance = "hint"
    else
      ep.assistance = "unobserved"
    end
  end
  ep.independent_credit = false
  if ep.attempt_state == nil then
    ep.attempt_state = "none"
  end
  if ep.attempt_count == nil then
    ep.attempt_count = tonumber(ep.attempts) or 0
  end
  if ep.attempts == nil then
    ep.attempts = ep.attempt_count
  end
  if ep.skipped == nil then
    ep.skipped = false
  end
  if ep.checks == nil then
    ep.checks = {}
  end
  if ep.last_check == nil then
    ep.last_check = "none"
  end
  if ep.execution_state == nil then
    ep.execution_state = "not_run"
  end
  if ep.prediction_result == nil then
    ep.prediction_result = "not_run"
  end
  if ep.disclosed_levels == nil then
    ep.disclosed_levels = {}
  end
  if ep.pending_reveals == nil then
    ep.pending_reveals = {}
  end
  if ep.completed_callbacks == nil then
    ep.completed_callbacks = {}
  end
  if ep.terminal_state == nil then
    ep.terminal_state = "open"
  end
  if ep.topic_id == nil then
    local rule = rules.get(ep.rule_id)
    ep.topic_id = policy.topic_id_for_rule(ep.rule_id, rule)
  end
  if ep.finding_key == nil then
    ep.finding_key = M.finding_key(ep)
  end
  if ep.created_at == nil then
    ep.created_at = now
  end
  if ep.updated_at == nil then
    ep.updated_at = now
  end
  return ep
end

function M.new_episode(opts)
  opts = opts or {}
  state.seq = state.seq + 1
  local rule = rules.get(opts.rule_id)
  local now = now_sec(opts.created_at or opts.now)
  local opaque_id = policy.new_episode_id(state.seq, ledger.get_dir())

  local origin = normalize_origin(opts.origin or ((opts.source == "roslyn" or opts.source == "diagnostic") and "save" or "manual"))
  local cued = opts.cued
  if cued == nil then
    cued = (origin == "save" or opts.source == "roslyn" or opts.source == "diagnostic")
  end

  local canonical_root = nil
  local snap = opts.origin_snapshot
  if
    type(snap) == "table"
    and snap.policy_version == policy.get_policy_version()
    and type(snap.canonical_root) == "string"
    and snap.canonical_root ~= ""
    and (opts.canonical_root == nil or opts.canonical_root == snap.canonical_root)
  then
    canonical_root = snap.canonical_root
  elseif type(opts.canonical_root) == "string" and opts.canonical_root ~= "" then
    canonical_root = policy.canonicalize_path(opts.canonical_root) or opts.canonical_root
  elseif type(opts.project_root) == "string" and opts.project_root ~= "" then
    canonical_root = policy.canonicalize_path(opts.project_root)
  end

  local mode = opts.mode
  if mode ~= "study" and mode ~= "work" then
    mode = policy.resolve_mode({ bufnr = opts.bufnr, path = opts.project_root })
  end

  local topic_id = policy.is_valid_topic_id(opts.topic_id) and opts.topic_id
    or policy.topic_id_for_rule(opts.rule_id, rule)
  local unit_id = policy.is_valid_unit_id(opts.unit_id) and opts.unit_id or nil

  local lnum = tonumber(opts.lnum) or 0
  local col = tonumber(opts.col) or 0
  local end_lnum = tonumber(opts.end_lnum) or lnum
  local end_col = tonumber(opts.end_col) or col
  local anchor = opts.anchor
    or string.format("%s:%d:%d:%d:%d", tostring(opts.rule_id or "UNKNOWN"), lnum, col, end_lnum, end_col)

  local ep = {
    -- Opaque identity
    id = opaque_id,
    episode_id = opaque_id,
    seq = 0,

    -- Origin, anchor & revision
    origin = origin,
    cued = cued == true,
    bufnr = opts.bufnr or 0,
    file_hash = opts.file_hash or ("buf" .. tostring(opts.bufnr or 0)),
    project_root = opts.project_root,
    canonical_root = canonical_root,
    origin_snapshot = opts.origin_snapshot,
    revision = tonumber(opts.revision) or 0,
    analyzer_id = opts.analyzer_id,
    extmark_id = opts.extmark_id,
    anchor = anchor,
    finding_key = opts.finding_key or M.finding_key({
      rule_id = opts.rule_id or "UNKNOWN",
      anchor = anchor,
      lnum = lnum,
      col = col,
      end_lnum = end_lnum,
      end_col = end_col,
    }),
    lnum = lnum,
    col = col,
    end_lnum = end_lnum,
    end_col = end_col,

    -- Topic & rule metadata
    rule_id = opts.rule_id or "UNKNOWN",
    original_code = opts.original_code,
    has_native_diag = opts.has_native_diag == true,
    topic_id = topic_id,
    unit_id = unit_id,
    habit_category = (rule and rule.habit) or opts.habit_category or "general",
    curriculum_ref = rule and rule.curriculum_ref or opts.curriculum_ref or nil,
    blind_spot_match = opts.blind_spot_match ~= nil and opts.blind_spot_match or rules.has_blind_spot(rule),
    message = opts.message or (rule and rule.levels[0]) or opts.rule_id,
    symbol = opts.symbol,
    source = opts.source or "manual",
    mode = mode,

    -- View vs monotonic assistance
    state = "L0_SIGNAL",
    view_level = 0,
    level = 0,
    max_level_viewed = 0,
    assistance = "unobserved",
    independent_credit = false,
    is_open = false,

    -- Immutable first attempt & explicit skip
    attempt_state = "none",
    first_attempt = nil,
    latest_attempt = nil,
    attempt_count = 0,
    attempts = 0,
    skipped = false,
    skip_reason = nil,
    self_explained = false,

    -- Observed checks (separate from prediction verdict)
    checks = {},
    last_check = "none",
    execution_state = "not_run",
    prediction_result = "not_run",

    -- Disclosures, pending reveals, bypasses & deduplication
    disclosed_levels = {},
    disclosed_docs = false,
    disclosed_fix = false,
    answer_disclosed = false,
    bypassed_ladder = false,
    bypass_confirmed = false,
    bypass_transport_failed = false,
    pending_reveals = {},
    completed_callbacks = {},
    record_unknown = false,

    -- Terminal state (strictly separate)
    terminal_state = "open",
    terminal_reason = nil,
    closed_at = nil,
    created_at = now,
    updated_at = now,

    -- Ephemeral in-memory display text (never written to ledger or disk)
    l4_text = nil,
    l5_text = nil,
  }
  return ep
end

--- Build the strictly validated metadata-only `practice` projection for ledger events.
function M.practice_snapshot(ep)
  ensure_episode_fields(ep)
  local pr = {
    episode_id = ep.episode_id,
    seq = ep.seq,
    topic_id = ep.topic_id,
    unit_id = ep.unit_id,
    origin = ep.origin,
    attempt = ep.attempt_state,
    assistance = ep.assistance,
    check = ep.last_check,
    result = ep.prediction_result,
    execution = ep.execution_state,
    terminal_state = ep.terminal_state,
  }
  if ep.first_attempt then
    pr.first_attempt_verdict = ep.first_attempt.verdict
    pr.first_attempt_before_help = ep.first_attempt.before_help == true
    pr.first_attempt_has_prediction = ep.first_attempt.has_prediction == true
    pr.first_attempt_has_mechanism = ep.first_attempt.has_mechanism == true
  end
  if ep.bypass_confirmed then
    pr.bypass_confirmed = true
  end
  if ep.answer_disclosed then
    pr.answer_disclosed = true
  end
  return pr
end

-- ==================== SINGLE REDUCER ====================

local function cancel_all_pending_reveals(ep, reason)
  for _, req in pairs(ep.pending_reveals or {}) do
    if req.status == "pending" then
      req.status = "cancelled"
      req.cancel_reason = reason
    end
  end
end

local function emit_event(ep, payload, opts, emitted_out)
  payload.mode = payload.mode or ep.mode or M.get_mode({ bufnr = ep.bufnr, path = ep.project_root })
  payload.rule_id = payload.rule_id or ep.rule_id
  payload.habit_category = payload.habit_category or ep.habit_category
  payload.curriculum_ref = payload.curriculum_ref or ep.curriculum_ref
  payload.blind_spot_match = payload.blind_spot_match ~= nil and payload.blind_spot_match or ep.blind_spot_match
  payload.level = payload.level ~= nil and payload.level or ep.view_level
  payload.max_level_viewed = math.max(payload.level, ep.max_level_viewed or 0)
  payload.bypassed_ladder = ep.bypassed_ladder == true
  payload.project_root = payload.project_root or ep.project_root
  payload.practice = M.practice_snapshot(ep)
  if opts and type(opts.now) == "number" then
    payload.ts_epoch = opts.now
    payload.ts = os.date("!%Y-%m-%dT%H:%M:%SZ", opts.now)
  end

  local rec = ledger.build_record(payload)
  table.insert(emitted_out, rec)

  if not opts or opts.record_ledger ~= false then
    local on_write_done = function(ok)
      if not ok then
        -- A pending or lost record means unknown (never lowers assistance below hint/assisted).
        ep.record_unknown = true
        ep.assistance = policy.max_assistance(ep.assistance, "unknown")
      end
    end
    if opts and opts.defer_ledger == true and vim and vim.schedule then
      local spool_dir = ledger.get_spool_dir()
      local mirror_path = ledger.get_path()
      vim.schedule(function()
        pcall(ledger.record_prebuilt, rec, on_write_done, {
          spool_dir = spool_dir,
          mirror_path = mirror_path,
        })
      end)
    else
      pcall(ledger.record_prebuilt, rec, on_write_done)
    end
  end
  return rec
end

local function apply_visible_level(ep, lvl, mode, extra, opts, emitted_out)
  ep.view_level = lvl
  ep.level = lvl
  if lvl > (ep.max_level_viewed or 0) then
    ep.max_level_viewed = lvl
  end
  ep.state = STATE_BY_LEVEL[lvl] or ep.state
  ep.independent_credit = false

  if lvl >= 2 then
    ep.assistance = policy.max_assistance(ep.assistance, "assisted")
  elseif lvl == 1 then
    local floor = policy.assistance_for_disclosure("l1", { cued = ep.cued })
    ep.assistance = policy.max_assistance(ep.assistance, floor)
  end

  if lvl >= 5 then
    ep.answer_disclosed = true
  end

  -- Log ONCE on first visible disclosure of this level; redraws and re-views are not new reveals.
  if lvl >= 1 and not ep.disclosed_levels[lvl] then
    ep.disclosed_levels[lvl] = true
    ep.seq = ep.seq + 1
    local event_type = (lvl >= 5) and "answer_viewed" or "hint_shown"
    emit_event(ep, {
      mode = mode,
      event_type = event_type,
      level = lvl,
      max_level_viewed = ep.max_level_viewed,
      outcome = "open",
      llm_tier = (extra and extra.llm_tier) or "none",
      cost_usd = (extra and extra.cost_usd) or 0.0,
      cached = extra and extra.cached,
    }, opts, emitted_out)
    return true
  end
  return false
end

local function remove_active_episode(ep)
  local list = state.active_episodes[ep.bufnr]
  if not list then
    return
  end
  for i = #list, 1, -1 do
    if list[i].episode_id == ep.episode_id or list[i].id == ep.id then
      table.remove(list, i)
    end
  end
end

--- Single reducer for card, staged review, test, mentor, docs, direct AI, and cache hits.
--- Returns { status, changed, denied, reason, message, episode, events }.
function M.reduce(ep, action, opts)
  opts = opts or {}
  action = action or {}
  local now = now_sec(action.now or opts.now)
  local emitted = {}

  if type(ep) ~= "table" then
    return {
      status = "invalid_episode",
      changed = false,
      denied = true,
      reason = "invalid_episode",
      message = "Episode table required",
      episode = nil,
      events = emitted,
    }
  end

  ensure_episode_fields(ep, now)
  ep.independent_credit = false

  -- Duplicate callback deduplication
  local cb_id = action.callback_id
  if type(cb_id) == "string" and cb_id ~= "" then
    if ep.completed_callbacks[cb_id] then
      return {
        status = "duplicate_ignored",
        changed = false,
        denied = false,
        reason = "duplicate_callback",
        episode = ep,
        events = emitted,
      }
    end
  end

  local atype = tostring(action.type or "")

  -- Once terminal, ignore further mutating transitions (idempotent terminal states).
  if ep.terminal_state ~= "open" and atype ~= "record_lost" then
    return {
      status = "already_terminal",
      changed = false,
      denied = false,
      reason = "already_terminal:" .. tostring(ep.terminal_state),
      episode = ep,
      events = emitted,
    }
  end

  local function mark_cb_seen()
    if type(cb_id) == "string" and cb_id ~= "" then
      ep.completed_callbacks[cb_id] = true
    end
  end

  local emit_opts = {
    now = now,
    record_ledger = (action.record_ledger ~= nil) and action.record_ledger or opts.record_ledger,
    defer_ledger = (action.defer_ledger == true) or (opts.defer_ledger == true),
  }

  -- 1. SURFACE (L0 opportunity)
  if atype == "surface" then
    mark_cb_seen()
    if not ep.disclosed_levels[0] then
      ep.disclosed_levels[0] = true
      ep.seq = ep.seq + 1
      ep.updated_at = now
      emit_event(ep, {
        event_type = "nudge_shown",
        level = 0,
        max_level_viewed = ep.max_level_viewed,
        outcome = "open",
      }, emit_opts, emitted)
      return { status = "allowed", changed = true, denied = false, episode = ep, events = emitted }
    end
    return { status = "allowed", changed = false, denied = false, episode = ep, events = emitted }
  end

  -- 2. OPEN / REOPEN CARD
  if atype == "open" or atype == "reopen" then
    mark_cb_seen()
    local was_open = ep.is_open
    ep.is_open = true
    ep.updated_at = now
    local changed = not was_open
    if (ep.view_level or 0) < 1 then
      local mode = action.mode or opts.mode or ep.mode
      local logged = apply_visible_level(ep, 1, mode, nil, emit_opts, emitted)
      changed = changed or logged
    end
    return { status = "allowed", changed = changed, denied = false, episode = ep, events = emitted }
  end

  -- 3. CLOSE CARD (cancels pending un-disclosed reveals; NEVER lowers assistance or terminates)
  if atype == "close" then
    mark_cb_seen()
    local was_open = ep.is_open
    ep.is_open = false
    ep.updated_at = now
    cancel_all_pending_reveals(ep, "card_closed")
    return { status = "allowed", changed = was_open, denied = false, episode = ep, events = emitted }
  end

  -- 4. VIEW / REVEAL / ESCALATE (L0..L5)
  if atype == "view" or atype == "reveal" or atype == "escalate" then
    local lvl = tonumber(action.level)
    local auth = policy.authorize_disclosure(ep, lvl, {
      mode = action.mode or opts.mode,
      rule = action.rule or opts.rule,
      origin = action.origin or opts.origin,
      check_tick = action.check_tick or opts.check_tick,
      enforce_attempt_gate = action.enforce_attempt_gate == true or opts.enforce_attempt_gate == true,
      require_confirmation = action.require_confirmation == true or opts.require_confirmation == true,
      confirmed = action.confirmed ~= nil and action.confirmed or opts.confirmed,
    })
    if not auth.allowed then
      return {
        status = auth.status,
        changed = false,
        denied = true,
        reason = auth.reason,
        message = auth.message,
        episode = ep,
        events = emitted,
      }
    end
    mark_cb_seen()
    ep.updated_at = now
    if lvl >= 1 then
      ep.is_open = true
    end
    local prev_view = ep.view_level
    local logged = apply_visible_level(ep, lvl, auth.mode, {
      llm_tier = action.llm_tier or opts.llm_tier,
      cost_usd = action.cost_usd or opts.cost_usd,
      cached = action.cached ~= nil and action.cached or opts.cached,
    }, emit_opts, emitted)
    return {
      status = "allowed",
      changed = logged or (prev_view ~= lvl),
      denied = false,
      episode = ep,
      events = emitted,
    }
  end

  -- 5. CACHE HIT (policy-gated even on hit; confirmation still required at L5; monotonic assistance)
  if atype == "cache_hit" then
    local lvl = tonumber(action.level)
    local auth = policy.authorize_disclosure(ep, lvl, {
      mode = action.mode or opts.mode,
      rule = action.rule or opts.rule,
      origin = action.origin or opts.origin,
      check_tick = action.check_tick or opts.check_tick,
      enforce_attempt_gate = (action.enforce_attempt_gate ~= false) and (lvl == 4),
      require_confirmation = (action.require_confirmation ~= false) and (lvl == 5),
      confirmed = action.confirmed ~= nil and action.confirmed or opts.confirmed,
    })
    if not auth.allowed then
      return {
        status = auth.status,
        changed = false,
        denied = true,
        reason = auth.reason,
        message = auth.message,
        episode = ep,
        events = emitted,
      }
    end
    mark_cb_seen()
    ep.updated_at = now
    ep.is_open = true
    if lvl == 4 and type(action.text) == "string" then
      ep.l4_text = action.text
    elseif lvl == 5 and type(action.text) == "string" then
      ep.l5_text = action.text
    end
    local logged = apply_visible_level(ep, lvl, auth.mode, {
      llm_tier = "none",
      cost_usd = 0.0,
      cached = true,
    }, emit_opts, emitted)
    return { status = "allowed", changed = logged or true, denied = false, episode = ep, events = emitted }
  end

  -- 6. ASYNC REVEAL LIFECYCLE: request_reveal -> reveal_token -> complete_reveal | cancel_reveal | fail_reveal
  if atype == "request_reveal" then
    local lvl = tonumber(action.level)
    local auth = policy.authorize_disclosure(ep, lvl, {
      mode = action.mode or opts.mode,
      rule = action.rule or opts.rule,
      origin = action.origin or opts.origin,
      check_tick = action.check_tick or opts.check_tick,
      enforce_attempt_gate = (action.enforce_attempt_gate ~= false) and (lvl == 4),
      require_confirmation = (action.require_confirmation ~= false) and (lvl == 5),
      confirmed = action.confirmed ~= nil and action.confirmed or opts.confirmed,
    })
    if not auth.allowed then
      return {
        status = auth.status,
        changed = false,
        denied = true,
        reason = auth.reason,
        message = auth.message,
        episode = ep,
        events = emitted,
      }
    end
    mark_cb_seen()
    state.req_seq = state.req_seq + 1
    local req_id = action.request_id or string.format("req-%d", state.req_seq)
    ep.pending_reveals[req_id] = {
      request_id = req_id,
      level = lvl,
      mode = auth.mode,
      origin = action.origin or opts.origin,
      status = "pending",
      disclosed = false,
      policy_version = policy.get_policy_version(),
      revision = ep.revision,
      started_at = now,
      llm_tier = action.llm_tier or "flash",
    }
    ep.updated_at = now
    -- Requests are NOT reveals: zero state elevation and zero ledger events!
    return {
      status = "pending",
      request_id = req_id,
      changed = true,
      denied = false,
      episode = ep,
      events = emitted,
    }
  end

  if atype == "reveal_token" then
    local req = ep.pending_reveals[action.request_id]
    if not req or req.status ~= "pending" then
      return {
        status = "stale_or_cancelled",
        changed = false,
        denied = true,
        reason = req and ("reveal_" .. tostring(req.status)) or "unknown_request",
        episode = ep,
        events = emitted,
      }
    end
    if req.policy_version ~= policy.get_policy_version() then
      req.status = "cancelled"
      return {
        status = "policy_changed",
        changed = false,
        denied = true,
        reason = "policy_changed",
        episode = ep,
        events = emitted,
      }
    end
    if req.origin ~= nil then
      local ok_o, oerr = policy.verify_origin(req.origin)
      if not ok_o then
        req.status = "cancelled"
        return {
          status = "origin_drift",
          changed = false,
          denied = true,
          reason = oerr or "origin_drift",
          episode = ep,
          events = emitted,
        }
      end
    end
    mark_cb_seen()
    local tok = action.token
    if type(tok) ~= "string" or tok == "" then
      return { status = "allowed", changed = false, denied = false, episode = ep, events = emitted }
    end
    if req.level == 4 and type(action.full_text) == "string" then
      ep.l4_text = action.full_text
    elseif req.level == 5 and type(action.full_text) == "string" then
      ep.l5_text = action.full_text
    end
    ep.updated_at = now
    if not req.disclosed then
      req.disclosed = true
      ep.is_open = true
      apply_visible_level(ep, req.level, req.mode, {
        llm_tier = action.llm_tier or req.llm_tier,
        cost_usd = action.cost_usd or 0.0,
        cached = false,
      }, emit_opts, emitted)
      return { status = "disclosed", changed = true, denied = false, episode = ep, events = emitted }
    end
    return { status = "allowed", changed = false, denied = false, episode = ep, events = emitted }
  end

  if atype == "complete_reveal" then
    local req = ep.pending_reveals[action.request_id]
    if not req or req.status ~= "pending" then
      return {
        status = "stale_or_cancelled",
        changed = false,
        denied = true,
        reason = req and ("reveal_" .. tostring(req.status)) or "unknown_request",
        episode = ep,
        events = emitted,
      }
    end
    if req.policy_version ~= policy.get_policy_version() then
      req.status = "cancelled"
      return {
        status = "policy_changed",
        changed = false,
        denied = true,
        reason = "policy_changed",
        episode = ep,
        events = emitted,
      }
    end
    if req.origin ~= nil then
      local ok_o, oerr = policy.verify_origin(req.origin)
      if not ok_o then
        req.status = "cancelled"
        return {
          status = "origin_drift",
          changed = false,
          denied = true,
          reason = oerr or "origin_drift",
          episode = ep,
          events = emitted,
        }
      end
    end
    mark_cb_seen()
    req.status = "completed"
    ep.updated_at = now
    if req.level == 4 and type(action.text) == "string" then
      ep.l4_text = action.text
    elseif req.level == 5 and type(action.text) == "string" then
      ep.l5_text = action.text
    end
    if not req.disclosed and type(action.text) == "string" and action.text ~= "" then
      req.disclosed = true
      ep.is_open = true
      apply_visible_level(ep, req.level, req.mode, {
        llm_tier = action.llm_tier or req.llm_tier,
        cost_usd = action.cost_usd or 0.0,
        cached = action.cached == true,
      }, emit_opts, emitted)
      return { status = "disclosed", changed = true, denied = false, episode = ep, events = emitted }
    end
    return { status = "completed", changed = false, denied = false, episode = ep, events = emitted }
  end

  if atype == "cancel_reveal" or atype == "fail_reveal" then
    mark_cb_seen()
    local req = ep.pending_reveals[action.request_id]
    if not req or req.status ~= "pending" then
      return { status = "ignored", changed = false, denied = false, episode = ep, events = emitted }
    end
    req.status = (atype == "cancel_reveal") and "cancelled" or "failed"
    req.cancel_reason = action.reason
    ep.updated_at = now
    -- Cancellation/failure before display records ZERO unseen answer and does not raise assistance.
    -- If already disclosed mid-stream, prior assistance remains monotone.
    return { status = req.status, changed = true, denied = false, episode = ep, events = emitted }
  end

  -- 7. DOCS / PASSAGE / CODE-ACTION FIX / SUPPLIED SOLUTION DISCLOSURES
  if atype == "disclose_docs" or atype == "disclose_passage" then
    mark_cb_seen()
    ep.updated_at = now
    ep.assistance = policy.max_assistance(ep.assistance, "assisted")
    if (ep.max_level_viewed or 0) < 3 then
      ep.max_level_viewed = 3
    end
    if ep.last_check == "none" then
      ep.last_check = "docs"
    end
    -- Documentation alone leaves execution_state unchanged ("not_run" if nothing ran).
    if not ep.disclosed_docs then
      ep.disclosed_docs = true
      ep.disclosed_levels[3] = true
      ep.seq = ep.seq + 1
      emit_event(ep, {
        event_type = "hint_shown",
        level = math.max(ep.view_level, 3),
        max_level_viewed = ep.max_level_viewed,
        outcome = "open",
      }, emit_opts, emitted)
      return { status = "allowed", changed = true, denied = false, episode = ep, events = emitted }
    end
    return { status = "allowed", changed = false, denied = false, episode = ep, events = emitted }
  end

  if atype == "disclose_code_action_fix" or atype == "disclose_solution" then
    mark_cb_seen()
    ep.updated_at = now
    ep.assistance = policy.max_assistance(ep.assistance, "assisted")
    if not ep.disclosed_fix then
      ep.disclosed_fix = true
      ep.seq = ep.seq + 1
      emit_event(ep, {
        event_type = (atype == "disclose_solution") and "answer_viewed" or "hint_shown",
        level = ep.view_level,
        max_level_viewed = ep.max_level_viewed,
        outcome = "open",
      }, emit_opts, emitted)
      return { status = "allowed", changed = true, denied = false, episode = ep, events = emitted }
    end
    return { status = "allowed", changed = false, denied = false, episode = ep, events = emitted }
  end

  -- 8. CONFIRMED DIRECT BYPASS (marks assisted even on transport failure, without claiming unseen answer!)
  if atype == "bypass" then
    local auth = policy.authorize_disclosure(ep, 5, {
      mode = action.mode or opts.mode,
      origin = action.origin or opts.origin,
      bypass = true,
      require_confirmation = true,
      confirmed = action.confirmed == true,
    })
    if not auth.allowed then
      return {
        status = auth.status,
        changed = false,
        denied = true,
        reason = auth.reason,
        message = auth.message,
        episode = ep,
        events = emitted,
      }
    end
    mark_cb_seen()
    ep.updated_at = now
    local already_logged = ep.bypass_confirmed == true
    ep.bypass_confirmed = true
    ep.bypassed_ladder = true
    ep.assistance = policy.max_assistance(ep.assistance, "assisted")
    if action.transport_failed == true then
      ep.bypass_transport_failed = true
      -- Transport failed: NEVER claim an answer was seen!
    elseif action.answer_visible == true then
      ep.answer_disclosed = true
      ep.max_level_viewed = 5
      ep.view_level = 5
      ep.level = 5
      ep.state = STATE_BY_LEVEL[5]
    end
    if not already_logged then
      ep.seq = ep.seq + 1
      emit_event(ep, {
        mode = auth.mode,
        event_type = "bypassed_ladder",
        level = ep.view_level,
        max_level_viewed = ep.max_level_viewed,
        outcome = "open",
        llm_tier = action.llm_tier or "deep",
      }, emit_opts, emitted)
      return { status = "allowed", changed = true, denied = false, episode = ep, events = emitted }
    end
    return { status = "allowed", changed = false, denied = false, episode = ep, events = emitted }
  end

  -- 9. COMMIT ATTEMPT (immutable first attempt; retries stored in latest_attempt)
  if atype == "attempt" then
    mark_cb_seen()
    ep.updated_at = now
    ep.attempt_count = (ep.attempt_count or 0) + 1
    ep.attempts = ep.attempt_count
    ep.seq = ep.seq + 1

    local verdict = action.verdict
    if verdict ~= "matched" and verdict ~= "contradicted" and verdict ~= "not_run" and verdict ~= "unknown" then
      if action.passed == true then
        verdict = "matched"
      elseif action.passed == false then
        verdict = "contradicted"
      else
        verdict = "not_run"
      end
    end

    if ep.first_attempt == nil then
      local before_help = (not ep.skipped)
        and (ep.assistance ~= "assisted")
        and ((ep.max_level_viewed or 0) <= 1)
        and (not ep.disclosed_docs)
        and (not ep.disclosed_fix)
        and (not ep.bypass_confirmed)

      ep.first_attempt = {
        seq = ep.seq,
        ts = now,
        before_help = before_help,
        cued = ep.cued == true,
        has_prediction = action.has_prediction ~= false,
        has_mechanism = action.has_mechanism == true,
        verdict = verdict,
        check_kind = action.check_kind,
        verdict_locked = (verdict == "matched" or verdict == "contradicted"),
      }
      ep.attempt_state = before_help and "before_help" or "after_help"
      if ep.first_attempt.verdict_locked then
        ep.prediction_result = verdict
      end
    else
      -- Immutable first_attempt: retries NEVER overwrite first_attempt!
      ep.latest_attempt = {
        seq = ep.seq,
        ts = now,
        before_help = false,
        has_prediction = action.has_prediction ~= false,
        has_mechanism = action.has_mechanism == true,
        verdict = verdict,
      }
    end

    if action.passed == true or verdict == "matched" then
      ep.self_explained = true
    end

    emit_event(ep, {
      event_type = "self_explanation",
      level = ep.view_level,
      max_level_viewed = ep.max_level_viewed,
      self_explained = (action.passed == true or verdict == "matched"),
      llm_tier = action.llm_tier or "none",
      outcome = "open",
    }, emit_opts, emitted)

    return { status = "allowed", changed = true, denied = false, episode = ep, events = emitted }
  end

  -- 10. EXPLICIT SKIP (unlocks L4 without fabricating an attempt; cannot erase first_attempt)
  if atype == "skip" then
    mark_cb_seen()
    ep.updated_at = now
    if ep.first_attempt ~= nil then
      return { status = "allowed", changed = false, denied = false, episode = ep, events = emitted }
    end
    local was_skipped = ep.skipped
    ep.skipped = true
    ep.attempt_state = "skipped"
    ep.skip_reason = action.reason or "explicit_skip"
    return { status = "allowed", changed = not was_skipped, denied = false, episode = ep, events = emitted }
  end

  -- 11. OBSERVED CHECK (test / debugger / docs / self_report — kept separate from prediction match!)
  if atype == "observe_check" then
    mark_cb_seen()
    ep.updated_at = now
    local kind = action.check
    if kind == "self-report" then
      kind = "self_report"
    end
    if kind ~= "test" and kind ~= "debugger" and kind ~= "docs" and kind ~= "self_report" then
      return {
        status = "invalid_check",
        changed = false,
        denied = true,
        reason = "invalid_check_kind",
        episode = ep,
        events = emitted,
      }
    end

    local exec = action.execution
    if kind == "docs" then
      -- Documentation check alone leaves execution unrun AND transitions to assisted (L3).
      ep.assistance = policy.max_assistance(ep.assistance, "assisted")
      if (ep.max_level_viewed or 0) < 3 then
        ep.max_level_viewed = 3
      end
      ep.disclosed_docs = true
      if ep.last_check == "none" then
        ep.last_check = "docs"
      end
      exec = "not_run"
    elseif kind == "self_report" then
      ep.last_check = "self_report"
      exec = "not_run"
    else
      -- "test" or "debugger"
      ep.last_check = kind
      if exec == "passed" or exec == "failed" or exec == "error" or exec == "unknown" then
        ep.execution_state = exec
      elseif exec == "pass" then
        ep.execution_state = "passed"
        exec = "passed"
      elseif exec == "fail" then
        ep.execution_state = "failed"
        exec = "failed"
      end
    end

    -- Explicit prediction verdict (a passing test NEVER automatically sets verdict = "matched"!)
    local verdict = action.verdict
    if verdict == "matched" or verdict == "contradicted" then
      if ep.first_attempt ~= nil and not ep.first_attempt.verdict_locked then
        ep.first_attempt.verdict = verdict
        ep.first_attempt.check_kind = kind
        ep.first_attempt.verdict_locked = true
        ep.prediction_result = verdict
      elseif ep.first_attempt ~= nil and ep.first_attempt.verdict_locked then
        -- First attempt verdict is IMMUTABLE; store retry verdict on latest_attempt only.
        if ep.latest_attempt then
          ep.latest_attempt.verdict = verdict
        else
          ep.latest_attempt = { seq = ep.seq + 1, ts = now, before_help = false, verdict = verdict }
        end
      else
        ep.prediction_result = verdict
      end
    end

    table.insert(ep.checks, {
      check = kind,
      execution = exec or "not_run",
      verdict = verdict or "not_run",
      revision = action.revision or ep.revision,
      ts = now,
    })

    ep.seq = ep.seq + 1
    emit_event(ep, {
      event_type = (kind == "test" and exec == "failed") and "test_failure" or "hint_shown",
      level = ep.view_level,
      max_level_viewed = ep.max_level_viewed,
      outcome = "open",
    }, emit_opts, emitted)

    return { status = "allowed", changed = true, denied = false, episode = ep, events = emitted }
  end

  -- 12. MOVE LINES / REVISION UPDATE (cannot lower assistance)
  if atype == "move_lines" then
    mark_cb_seen()
    ep.updated_at = now
    if type(action.lnum) == "number" then
      ep.lnum = action.lnum
    end
    if type(action.col) == "number" then
      ep.col = action.col
    end
    if type(action.end_lnum) == "number" then
      ep.end_lnum = action.end_lnum
    end
    if type(action.end_col) == "number" then
      ep.end_col = action.end_col
    end
    if type(action.revision) == "number" then
      ep.revision = action.revision
    end
    return { status = "allowed", changed = true, denied = false, episode = ep, events = emitted }
  end

  -- 13. PENDING / LOST RECORD -> UNKNOWN (monotone: never lowers hint/assisted!)
  if atype == "record_lost" then
    mark_cb_seen()
    ep.updated_at = now
    ep.record_unknown = true
    ep.assistance = policy.max_assistance(ep.assistance, "unknown")
    return { status = "unknown", changed = true, denied = false, episode = ep, events = emitted }
  end

  -- 14. SEPARATE TERMINAL STATES (never emits resolved_self, never grants independent credit)
  if atype == "terminate" then
    local term = action.terminal_state
    if not VALID_TERMINAL_STATES[term] then
      return {
        status = "invalid_terminal_state",
        changed = false,
        denied = true,
        reason = "invalid_terminal_state",
        episode = ep,
        events = emitted,
      }
    end
    mark_cb_seen()
    cancel_all_pending_reveals(ep, "episode_" .. term)
    ep.is_open = false
    ep.terminal_state = term
    ep.terminal_reason = action.reason
    ep.closed_at = now
    ep.updated_at = now
    ep.state = TERMINAL_STATE_LABEL[term] or "UNKNOWN"
    ep.independent_credit = false
    ep.seq = ep.seq + 1

    remove_active_episode(ep)
    clear_anchor(ep)

    local event_type, outcome
    if term == "dismissed_fp" then
      event_type = "dismissed_fp"
      outcome = "dismissed_fp"
    elseif term == "dismissed_known" then
      event_type = "episode_dismissed"
      outcome = "dismissed_known"
    elseif term == "cleared" then
      event_type = "episode_resolved"
      if ep.answer_disclosed or ep.bypass_confirmed or (ep.max_level_viewed or 0) >= 5 then
        outcome = "needed_answer"
      elseif ep.assistance == "assisted" then
        outcome = "resolved_guided"
      else
        -- Confirmed analyzer clear without L2+ help: record cleared in practice.terminal_state,
        -- v1 outcome = "open" (NEVER emit new `resolved_self`!).
        outcome = "open"
      end
    else
      -- closed_practice, expired, unloaded, unknown
      event_type = "episode_resolved"
      outcome = "open"
    end

    emit_event(ep, {
      event_type = event_type,
      level = ep.view_level,
      max_level_viewed = ep.max_level_viewed,
      outcome = outcome,
      self_explained = ep.self_explained,
      time_to_fix_sec = math.max(0, now - (ep.created_at or now)),
    }, emit_opts, emitted)

    return {
      status = "terminated",
      terminal_state = term,
      outcome = outcome,
      changed = true,
      denied = false,
      episode = ep,
      events = emitted,
    }
  end

  return {
    status = "unknown_action",
    changed = false,
    denied = true,
    reason = "unknown_action:" .. atype,
    episode = ep,
    events = emitted,
  }
end

-- ==================== COMPATIBLE ESCALATION WRAPPERS ====================

--- Check whether escalating ep to lvl is permitted under centralized policy rules.
function M.check_escalation_policy(ep, target_level, opts)
  local auth = policy.authorize_disclosure(ep, target_level, opts)
  return auth.status, auth.message
end

--- Escalate / navigate an episode to target_level (0..5) via the single reducer.
function M.escalate(ep, target_level, opts)
  opts = opts or {}
  local res = M.reduce(ep, {
    type = "escalate",
    level = target_level,
    mode = opts.mode,
    rule = opts.rule,
    origin = opts.origin,
    check_tick = opts.check_tick,
    enforce_attempt_gate = opts.enforce_attempt_gate,
    require_confirmation = opts.require_confirmation,
    confirmed = opts.confirmed,
    llm_tier = opts.llm_tier,
    cost_usd = opts.cost_usd,
    cached = opts.cached,
    record_ledger = opts.record_ledger,
    now = opts.now,
    callback_id = opts.callback_id,
  })
  return res.status, res.message
end

-- ==================== BOUNDED IN-MEMORY SESSION CACHE (ZERO DISK WRITES) ====================

--- Exact session cache key (NO comment stripping, NO cross-root reuse, includes policy_version,
--- canonical_root, endpoint, model, rule_id, level, and exact request bytes).
function M.session_cache_key(opts)
  opts = opts or {}
  local rule_id = tostring(opts.rule_id or "UNKNOWN")
  local level = tostring(tonumber(opts.level) or 4)
  local snippet = type(opts.code_snippet) == "string" and opts.code_snippet or ""
  local root = tostring(opts.canonical_root or opts.project_root or "unknown_root")
  local pver = tostring(opts.policy_version or policy.get_policy_version())
  local endpoint = tostring(opts.endpoint or "default")
  local model = tostring(opts.model or "flash")
  local raw = table.concat({ rule_id, level, root, pver, endpoint, model, snippet }, "\0")
  local digest = sha256_hex(raw):sub(1, 24)
  local safe_rule = rule_id:gsub("[^%w_%-]", "_")
  return string.format("%s_L%s_%s", safe_rule, level, digest)
end

function M.cache_key(rule_id, level, code_snippet, opts)
  opts = opts or {}
  return M.session_cache_key({
    rule_id = rule_id,
    level = level,
    code_snippet = code_snippet,
    canonical_root = opts.canonical_root or opts.project_root,
    policy_version = opts.policy_version,
    endpoint = opts.endpoint,
    model = opts.model,
  })
end

function M.cache_get(rule_id, level, code_snippet, opts)
  opts = (type(opts) == "table") and opts or {}
  local key = M.cache_key(rule_id, level, code_snippet, opts)
  local entry = state.session_cache[key]
  if not entry or type(entry.text) ~= "string" or entry.text == "" then
    return nil
  end
  return entry
end

function M.cache_set(rule_id, level, code_snippet, text, model, opts)
  opts = (type(opts) == "table") and opts or {}
  if type(text) ~= "string" or text == "" then
    return false
  end
  local key = M.cache_key(rule_id, level, code_snippet, {
    canonical_root = opts.canonical_root or opts.project_root,
    policy_version = opts.policy_version,
    endpoint = opts.endpoint,
    model = model or opts.model,
  })
  if not state.session_cache[key] then
    table.insert(state.session_cache_order, key)
    while #state.session_cache_order > SESSION_CACHE_MAX do
      local oldest = table.remove(state.session_cache_order, 1)
      state.session_cache[oldest] = nil
    end
  end
  state.session_cache[key] = {
    key = key,
    rule_id = rule_id,
    level = tonumber(level) or 4,
    model = model or opts.model or "flash",
    created_at = now_sec(opts.now),
    text = text,
  }
  return true
end

function M.clear_session_cache()
  state.session_cache = {}
  state.session_cache_order = {}
end

-- ==================== L4/L5 ESCALATION VIA SINGLE REDUCER ====================

function M.build_escalation_prompt(ep, level, code_snippet)
  local rule = rules.get(ep.rule_id) or {}
  local rubric = rule.mechanism_rubric or "Explain the concrete CLR/.NET mechanism clearly."
  local doc_url = rule.doc_url or "https://learn.microsoft.com/en-us/dotnet/csharp/"
  local snippet = (code_snippet and code_snippet ~= "") and code_snippet or "(code snippet unavailable)"

  local system_prompt = table.concat({
    "You are a direct, mechanism-first C#/.NET coach.",
    "Never preach extracting unnecessary interfaces (concrete business objects are preferred; mention interfaces only where BCL requires them like IDisposable or IEnumerable<T>).",
    "Be concise, technical, and avoid patronizing filler.",
  }, " ")

  if level == 4 then
    local user_prompt = table.concat({
      string.format("Task: Generate a Level 4 GUIDED SKELETON for rule %s (%s).", ep.rule_id, rule.title or ep.rule_id),
      "Strict rules:",
      "- Return a minimal 3-5 line structural sketch referencing the learner's actual variable/method names.",
      "- Leave `<placeholder>` gaps for the learner to fill in — NEVER output a complete copy-paste solution.",
      "- Add 1 concise sentence tying back to the CLR mechanism: " .. rubric,
      "- Reference official doc: " .. doc_url,
      "",
      "Code context:",
      "```csharp",
      snippet,
      "```",
    }, "\n")
    return system_prompt, user_prompt
  end

  local user_prompt = table.concat({
    string.format("Task: Generate a Level 5 WORKED ANSWER + MICRO-REFLECTION for rule %s (%s).", ep.rule_id, rule.title or ep.rule_id),
    "Strict rules:",
    "- Show the minimal idiomatic C# fix in ONE fenced ```csharp code block.",
    "- Follow with 1-2 sentences explaining the exact CLR/compiler mechanism: " .. rubric,
    "- End with a single 1-line reflection question checking whether the learner understands why the fix works.",
    "- Reference official doc: " .. doc_url,
    "",
    "Code context:",
    "```csharp",
    snippet,
    "```",
  }, "\n")
  return system_prompt, user_prompt
end

--- Fetch L4 (skeleton) or L5 (full answer) via bounded in-memory session cache or injected/config.ai
--- transport, routed entirely through the single reducer (M.reduce).
--- Denials, cancellations, and transport failures before display record ZERO unseen answers.
function M.fetch_escalation(ep, target_level, code_snippet, opts, cb)
  opts = opts or {}
  cb = cb or function() end
  ensure_episode_fields(ep)

  local lvl = tonumber(target_level)
  if lvl ~= 4 and lvl ~= 5 then
    cb(nil, "invalid_level", "fetch_escalation only handles L4 and L5")
    return nil
  end

  local bound_origin = opts.origin
  if bound_origin == nil then
    local has_buf_name = type(ep.bufnr) == "number"
      and ep.bufnr > 0
      and vim
      and vim.api
      and vim.api.nvim_buf_is_valid(ep.bufnr)
      and vim.api.nvim_buf_get_name(ep.bufnr) ~= ""
    if has_buf_name or (type(ep.project_root) == "string" and ep.project_root ~= "") or (type(ep.canonical_root) == "string" and ep.canonical_root ~= "") then
      bound_origin = policy.capture_origin({
        bufnr = has_buf_name and ep.bufnr or nil,
        path = ep.project_root or ep.canonical_root,
      })
    end
  end

  local model_tier = opts.model or "flash"
  local endpoint = opts.endpoint or policy.get_setting("AI_API_BASE") or "https://openrouter.ai/api/v1"
  local cache_opts = {
    canonical_root = (bound_origin and bound_origin.canonical_root) or ep.canonical_root or ep.project_root,
    policy_version = policy.get_policy_version(),
    endpoint = endpoint,
    model = model_tier,
  }

  -- 1. Bounded in-memory session cache hit — STILL policy-gated (including L5 confirmation!)
  local cached = M.cache_get(ep.rule_id, lvl, code_snippet, cache_opts)
  if cached then
    local res = M.reduce(ep, {
      type = "cache_hit",
      level = lvl,
      mode = opts.mode,
      origin = bound_origin,
      enforce_attempt_gate = opts.enforce_attempt_gate,
      require_confirmation = (opts.require_confirmation ~= false) and (lvl == 5),
      confirmed = opts.confirmed,
      text = cached.text,
      now = opts.now,
    })
    if res.denied then
      cb(nil, res.status, res.message)
      return nil
    end
    cb({ text = cached.text, cached = true, level = lvl, cost_usd = 0.0 }, nil, nil)
    return nil
  end

  -- 2. Register pending reveal via reducer (requests are NOT reveals; denials emit nothing)
  local req_res = M.reduce(ep, {
    type = "request_reveal",
    level = lvl,
    mode = opts.mode,
    origin = bound_origin,
    enforce_attempt_gate = opts.enforce_attempt_gate,
    require_confirmation = (opts.require_confirmation ~= false) and (lvl == 5),
    confirmed = opts.confirmed,
    llm_tier = model_tier,
    now = opts.now,
  })
  if req_res.denied then
    cb(nil, req_res.status, req_res.message)
    return nil
  end
  local req_id = req_res.request_id

  -- 3. Enforce daily budget before dispatch
  local ok_tr, tracker = pcall(require, "utils.ai-tracker")
  if ok_tr and tracker.check_budget then
    local allowed, _, budget_msg = tracker.check_budget()
    if not allowed then
      M.reduce(ep, { type = "fail_reveal", request_id = req_id, reason = "budget_blocked", now = opts.now })
      pcall(ledger.record, {
        mode = opts.mode or ep.mode or M.get_mode({ bufnr = ep.bufnr, path = ep.project_root }),
        event_type = "budget_blocked",
        rule_id = ep.rule_id,
        habit_category = ep.habit_category,
        curriculum_ref = ep.curriculum_ref,
        blind_spot_match = ep.blind_spot_match,
        level = ep.view_level,
        max_level_viewed = ep.max_level_viewed,
        llm_tier = model_tier,
        project_root = ep.project_root,
        practice = M.practice_snapshot(ep),
      })
      cb(nil, "budget_blocked", budget_msg)
      return nil
    end
  end

  local transport = opts.transport
  if not transport then
    local ok_ai, ai = pcall(require, "config.ai")
    if not ok_ai or not ai.call_ai then
      M.reduce(ep, { type = "fail_reveal", request_id = req_id, reason = "ai_unavailable", now = opts.now })
      cb(nil, "ai_unavailable", "config.ai is unavailable")
      return nil
    end
    transport = ai.call_ai
  end

  local system_prompt, user_prompt = M.build_escalation_prompt(ep, lvl, code_snippet)
  local settled = false

  transport({
    model = model_tier,
    system = system_prompt,
    prompt = user_prompt,
    origin = bound_origin,
    temperature = 0.2,
    max_tokens = 900,
    stream = opts.stream ~= false,
    on_delta = function(delta, full_text)
      local tres = M.reduce(ep, {
        type = "reveal_token",
        request_id = req_id,
        token = delta or full_text,
        full_text = full_text,
        llm_tier = model_tier,
      })
      if not tres.denied and opts.on_delta then
        opts.on_delta(delta, full_text)
      end
    end,
    operation = string.format("Coach %s L%d", ep.rule_id, lvl),
    show_notification = false,
    callback = function(data, err, usage)
      if settled then
        return
      end
      settled = true

      if err or not data or not data.text then
        M.reduce(ep, {
          type = "fail_reveal",
          request_id = req_id,
          reason = tostring(err or "ai_error"),
        })
        if type(err) == "string" and err:find("hard budget", 1, true) then
          pcall(ledger.record, {
            mode = opts.mode or ep.mode or M.get_mode({ bufnr = ep.bufnr, path = ep.project_root }),
            event_type = "budget_blocked",
            rule_id = ep.rule_id,
            habit_category = ep.habit_category,
            curriculum_ref = ep.curriculum_ref,
            blind_spot_match = ep.blind_spot_match,
            level = ep.view_level,
            max_level_viewed = ep.max_level_viewed,
            llm_tier = model_tier,
            project_root = ep.project_root,
            practice = M.practice_snapshot(ep),
          })
          cb(nil, "budget_blocked", err)
          return
        end
        cb(nil, "ai_error", tostring(err or "AI request failed"))
        return
      end

      local cost = (usage and tonumber(usage.cost)) or 0.0
      local cres = M.reduce(ep, {
        type = "complete_reveal",
        request_id = req_id,
        text = data.text,
        llm_tier = model_tier,
        cost_usd = cost,
        cached = false,
      })
      if cres.denied then
        cb(nil, cres.status, cres.reason)
        return
      end

      M.cache_set(ep.rule_id, lvl, code_snippet, data.text, model_tier, cache_opts)
      cb({
        text = data.text,
        cached = false,
        level = lvl,
        cost_usd = cost,
        usage = usage,
      }, nil, nil)
    end,
  })

  return req_id
end

-- ==================== SELF-EXPLANATION RUBRIC (LOCAL ONLY) ====================

--- Return the canonical mechanism rubric for honest local self-grading (zero background inference).
function M.grade_explanation(ep, _answer_text, cb)
  local rule = rules.get(ep.rule_id) or {}
  local rubric = rule.mechanism_rubric or "Verify against the official Microsoft Learn documentation."
  cb({ verdict = nil, source = "offline", rubric = rubric })
end

function M.record_self_explanation(ep, passed, llm_tier, opts)
  opts = opts or {}
  M.reduce(ep, {
    type = "attempt",
    passed = passed == true,
    has_prediction = opts.has_prediction ~= false,
    has_mechanism = opts.has_mechanism ~= false,
    verdict = passed == true and "matched" or "contradicted",
    check_kind = opts.check_kind or "self_report",
    llm_tier = llm_tier or "none",
    now = opts.now,
  })
  return ep.self_explained
end

--- Dismiss-and-memorize an episode via the single reducer.
---   scope: "occurrence" | "repo" | "global_30d"
---   reason: "fp" (false positive) | "known" (already know)
function M.dismiss(ep, scope, reason, opts)
  opts = opts or {}
  ensure_episode_fields(ep)
  local now = now_sec(opts.now)
  scope = scope or "occurrence"
  reason = reason or "known"
  local term = (reason == "fp") and "dismissed_fp" or "dismissed_known"

  if scope == "occurrence" then
    local key = (ep.file_hash or "") .. ":" .. ep.finding_key
    state.dismissed_occurrences[key] = true
  elseif scope == "repo" and ep.project_root and ep.project_root ~= "" then
    -- Store repo-scoped ignores under stdpath("data")/coach/repo-ignores.json.
    -- Legacy <root>/.coach-ignore.json is read-only and NEVER written to.
    local ckey = canonical_root_key(ep.project_root)
    local local_map = get_local_repo_ignores_map()
    local existing = local_map[ckey]
    local set = {}
    if type(existing) == "table" then
      for _, rid in ipairs(existing.rules or existing) do
        if type(rid) == "string" then
          set[rid] = true
        end
      end
    end
    set[ep.rule_id] = true
    local list = {}
    for rid, _ in pairs(set) do
      table.insert(list, rid)
    end
    table.sort(list)
    local_map[ckey] = { rules = list, reason = reason, updated_at = now }
    save_json_file(repo_ignores_path(), local_map)
    local merged = get_repo_ignores(ep.project_root)
    merged[ep.rule_id] = true
  elseif scope == "global_30d" then
    local muted = get_muted_rules()
    muted[ep.rule_id] = now + (30 * 86400)
    save_json_file(muted_rules_path(), muted)
  end

  M.reduce(ep, {
    type = "terminate",
    terminal_state = term,
    reason = scope,
    now = now,
    record_ledger = opts.record_ledger,
  })

  return term
end

-- ==================== ANTI-ANNOYANCE GOVERNOR ====================

function M.record_save(bufnr, now)
  now = now_sec(now)
  local list = state.save_timestamps[bufnr] or {}
  local kept = {}
  for _, ts in ipairs(list) do
    if (now - ts) <= THRASH_WINDOW_SEC then
      table.insert(kept, ts)
    end
  end
  table.insert(kept, now)
  state.save_timestamps[bufnr] = kept
  return #kept
end

function M.is_thrashing(bufnr, now)
  now = now_sec(now)
  local list = state.save_timestamps[bufnr] or {}
  local count = 0
  for _, ts in ipairs(list) do
    if (now - ts) <= THRASH_WINDOW_SEC then
      count = count + 1
    end
  end
  return count > THRASH_MAX_SAVES
end

function M.should_suppress_environment(bufnr, now, opts)
  opts = opts or {}
  now = now_sec(now)
  if M.is_quiet(now) then
    return true, "quiet_mode"
  end

  local mode = opts.mode_override
  if mode == nil and vim and vim.fn and vim.fn.mode then
    local ok_m, m = pcall(vim.fn.mode)
    if ok_m and type(m) == "string" then
      mode = m
    end
  end
  if type(mode) == "string" and mode:match("^[iRvV\22ct]") then
    return true, "active_editing_mode"
  end

  if package.loaded.dap then
    local ok_d, session = pcall(function()
      return require("dap").session()
    end)
    if ok_d and session ~= nil then
      return true, "dap_active"
    end
  end

  if vim and vim.api and bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    local ok_bt, bt = pcall(function()
      return vim.bo[bufnr].buftype
    end)
    if ok_bt and bt == "terminal" then
      return true, "terminal_focus"
    end
  end

  if bufnr and M.is_thrashing(bufnr, now) then
    return true, "rapid_thrash"
  end

  return false, nil
end

function M.is_dismissed(finding, file_hash, project_root, now)
  now = now_sec(now)
  local fkey = M.finding_key(finding)
  local occ_key = (file_hash or "") .. ":" .. fkey
  if state.dismissed_occurrences[occ_key] then
    return true
  end
  local muted = get_muted_rules()
  local until_ts = muted[finding.rule_id]
  if type(until_ts) == "number" and until_ts > now then
    return true
  end
  if project_root and get_repo_ignores(project_root)[finding.rule_id] then
    return true
  end
  return false
end

local function prune_hourly_nudges(now)
  local kept = {}
  for _, ts in ipairs(state.hourly_nudges) do
    if (now - ts) < 3600 then
      table.insert(kept, ts)
    end
  end
  state.hourly_nudges = kept
  return #kept
end

function M.can_pulse_badge(now)
  now = now_sec(now)
  if state.last_badge_pulse == nil or (now - state.last_badge_pulse) >= BADGE_PULSE_COOLDOWN_SEC then
    state.last_badge_pulse = now
    return true
  end
  return false
end

function M.can_surface_rule(rule_id, now)
  now = now_sec(now)
  local last_cd = state.rule_cooldowns[rule_id]
  if last_cd == nil then
    return true
  end
  return (now - last_cd) >= PER_RULE_COOLDOWN_SEC
end

function M.hourly_nudge_count(now)
  now = now_sec(now)
  return prune_hourly_nudges(now)
end

--- Apply anti-annoyance governor (cooldowns across files, hourly cap, dismiss memory, priority sort)
--- and return active Episode[], resolved[], suppress_reason, newly_surfaced[].
--- Verification/reconciliation is separated: pass `ctx.reconcile = true` or call `reconcile_findings` directly.
function M.process_findings(bufnr, findings, ctx)
  ctx = ctx or {}
  local now = now_sec(ctx.now)
  local file_hash = ctx.file_hash or ("buf" .. tostring(bufnr))
  local project_root = ctx.project_root

  local resolved = {}
  if ctx.reconcile == true then
    resolved = M.reconcile_findings(bufnr, findings, ctx)
  end

  local suppressed, reason = M.should_suppress_environment(bufnr, now, { mode_override = ctx.mode_override })
  if suppressed then
    return state.active_episodes[bufnr] or {}, resolved, reason, {}
  end

  local existing_by_key = {}
  local still_active = {}
  for _, ep in ipairs(state.active_episodes[bufnr] or {}) do
    ensure_episode_fields(ep, now)
    existing_by_key[ep.finding_key] = ep
    table.insert(still_active, ep)
  end

  local active_topic = ctx.active_topic
  -- Deduplicate incoming findings strictly by finding_key (never merge distinct nearby findings).
  local seen_candidate_keys = {}
  local candidates = {}
  local surfaced_rules_this_save = {}
  for _, f in ipairs(findings or {}) do
    local fkey = M.finding_key(f)
    if
      not existing_by_key[fkey]
      and not seen_candidate_keys[fkey]
      and not M.is_dismissed(f, file_hash, project_root, now)
    then
      seen_candidate_keys[fkey] = true
      local rule = rules.get(f.rule_id)
      local last_cd = state.rule_cooldowns[f.rule_id]
      local bypass_cd = ctx.ignore_cooldown == true or surfaced_rules_this_save[f.rule_id]
      if bypass_cd or last_cd == nil or (now - last_cd) >= PER_RULE_COOLDOWN_SEC then
        local topic_id = f.topic_id or policy.topic_id_for_rule(f.rule_id, rule)
        local active_topic_match = (f.active_topic_match == true)
          or (active_topic ~= nil and active_topic ~= "" and topic_id == active_topic)
        table.insert(candidates, {
          finding = f,
          finding_key = fkey,
          active_topic_match = active_topic_match,
          blind_spot = rules.has_blind_spot(rule),
          in_hunk = f.in_hunk == true,
        })
      end
    end
  end

  -- §5 step 4 ranking: active topic -> known blind spot -> line -> col -> rule_id.
  table.sort(candidates, function(a, b)
    if a.active_topic_match ~= b.active_topic_match then
      return a.active_topic_match
    end
    if a.blind_spot ~= b.blind_spot then
      return a.blind_spot
    end
    if a.finding.lnum ~= b.finding.lnum then
      return (a.finding.lnum or 0) < (b.finding.lnum or 0)
    end
    if (a.finding.col or 0) ~= (b.finding.col or 0) then
      return (a.finding.col or 0) < (b.finding.col or 0)
    end
    return tostring(a.finding.rule_id or "") < tostring(b.finding.rule_id or "")
  end)

  local hourly_count = prune_hourly_nudges(now)
  local surfaced_this_save = 0
  local max_per_save = ctx.max_per_save or MAX_PER_SAVE
  local newly_surfaced = {}

  for _, c in ipairs(candidates) do
    if surfaced_this_save >= max_per_save then
      break
    end
    if not ctx.ignore_cooldown and hourly_count >= GLOBAL_HOUR_CAP then
      break
    end
    local f = c.finding
    local ep = M.new_episode({
      bufnr = bufnr,
      file_hash = file_hash,
      project_root = project_root,
      anchor = f.anchor,
      finding_key = c.finding_key,
      rule_id = f.rule_id,
      original_code = f.original_code,
      has_native_diag = f.has_native_diag == true,
      lnum = f.lnum,
      col = f.col,
      end_lnum = f.end_lnum,
      end_col = f.end_col,
      message = f.message,
      symbol = f.symbol,
      source = f.source,
      origin = ctx.origin or "save",
      cued = (ctx.cued ~= nil) and ctx.cued or true,
      revision = ctx.revision or 0,
      analyzer_id = f.analyzer_id or ctx.analyzer_id,
      unit_id = f.unit_id or ctx.unit_id,
      topic_id = f.topic_id,
      mode = ctx.mode,
      blind_spot_match = c.blind_spot,
      created_at = now,
    })

    attach_anchor(ep)
    table.insert(still_active, ep)
    table.insert(newly_surfaced, ep)
    surfaced_rules_this_save[f.rule_id] = true
    state.rule_cooldowns[f.rule_id] = now
    table.insert(state.hourly_nudges, now)
    hourly_count = hourly_count + 1
    surfaced_this_save = surfaced_this_save + 1

    M.reduce(ep, { type = "surface", now = now, record_ledger = ctx.record_ledger })
  end

  state.active_episodes[bufnr] = still_active
  return still_active, resolved, nil, newly_surfaced
end

-- ==================== FRESH ANALYZER RECONCILIATION (SEPARATE TERMINAL STATES) ====================

--- Reconcile active episodes against a new findings snapshot without ever merging nearby
--- findings or inferring `resolved_self` from absence/stale analyzers.
function M.reconcile_findings(bufnr, current_findings, ctx)
  if type(ctx) == "number" then
    ctx = { now = ctx }
  end
  ctx = ctx or {}
  local now = now_sec(ctx.now)
  local active = state.active_episodes[bufnr]
  if not active or #active == 0 then
    return {}
  end

  -- Stale analyzer snapshot: ignore completely (do NOT clear or resolve anything).
  if ctx.stale_analyzer == true then
    return {}
  end

  -- Explicit analyzer loss or staging invalidates live anchors as `unknown`.
  if ctx.analyzer_lost == true or ctx.staged == true then
    local term_reason = ctx.analyzer_lost and "analyzer_lost" or "staged"
    local closed = {}
    local snapshot = {}
    for _, ep in ipairs(active) do
      table.insert(snapshot, ep)
    end
    for _, ep in ipairs(snapshot) do
      if not ctx.analyzer_id or not ep.analyzer_id or ep.analyzer_id == ctx.analyzer_id then
        local tres = M.reduce(ep, {
          type = "terminate",
          terminal_state = "unknown",
          reason = term_reason,
          now = now,
          record_ledger = ctx.record_ledger,
        })
        table.insert(closed, {
          episode = ep,
          terminal_state = "unknown",
          outcome = tres.outcome,
          reason = term_reason,
        })
      end
    end
    return closed
  end

  -- Index current findings by exact finding_key (strictly 1-to-1, never fuzzy ±5 lines!).
  local present_by_key = {}
  for _, f in ipairs(current_findings or {}) do
    local fk = M.finding_key(f)
    present_by_key[fk] = f
  end

  local claimed_keys = {}
  local remaining = {}
  local closed = {}

  for _, ep in ipairs(active) do
    ensure_episode_fields(ep, now)

    -- Manual predictive exercises on legal code have no analyzer diagnostic;
    -- analyzer reconciliation must never clear or mark them unknown.
    if ep.source == "predictive" then
      table.insert(remaining, ep)
    else
      -- Stale revision or mismatched analyzer cannot clear this episode.
      local wrong_analyzer = (ctx.analyzer_id ~= nil and ep.analyzer_id ~= nil and ctx.analyzer_id ~= ep.analyzer_id)
      local stale_rev = (type(ctx.revision) == "number" and type(ep.revision) == "number" and ctx.revision < ep.revision)
      if wrong_analyzer or stale_rev then
        table.insert(remaining, ep)
      else
        local match = nil
        if present_by_key[ep.finding_key] and not claimed_keys[ep.finding_key] then
          match = present_by_key[ep.finding_key]
          claimed_keys[ep.finding_key] = true
        end

        if match then
          ep.lnum = match.lnum or ep.lnum
          ep.col = match.col or ep.col
          ep.end_lnum = match.end_lnum or ep.end_lnum
          ep.end_col = match.end_col or ep.end_col
          if type(ctx.revision) == "number" and ctx.revision > (ep.revision or 0) then
            ep.revision = ctx.revision
          end
          table.insert(remaining, ep)
        else
          local age = now - (ep.created_at or now)
          local same_analyzer = (ep.analyzer_id == nil or ctx.analyzer_id == ep.analyzer_id)
          local newer_rev = (type(ctx.revision) ~= "number" or type(ep.revision) ~= "number" or ctx.revision > ep.revision)

          if age > EPISODE_TTL_SEC then
            local tres = M.reduce(ep, {
              type = "terminate",
              terminal_state = "expired",
              reason = "ttl_expired",
              now = now,
              record_ledger = ctx.record_ledger,
            })
            table.insert(closed, { episode = ep, terminal_state = "expired", outcome = tres.outcome })
          elseif ctx.ambiguous == true then
            local tres = M.reduce(ep, {
              type = "terminate",
              terminal_state = "unknown",
              reason = "ambiguous_movement",
              now = now,
              record_ledger = ctx.record_ledger,
            })
            table.insert(closed, { episode = ep, terminal_state = "unknown", outcome = tres.outcome })
          elseif ctx.analyzer_fresh == true and same_analyzer and newer_rev then
            -- Same analyzer confirmed absence on a comparable newer revision -> `cleared` only!
            local tres = M.reduce(ep, {
              type = "terminate",
              terminal_state = "cleared",
              reason = "analyzer_confirmed_clear",
              now = now,
              record_ledger = ctx.record_ledger,
            })
            table.insert(closed, { episode = ep, terminal_state = "cleared", outcome = tres.outcome })
          elseif type(ctx.revision) == "number" and type(ep.revision) == "number" and ctx.revision == ep.revision then
            -- Same revision without newer confirmation: keep open (stale/duplicate snapshot).
            table.insert(remaining, ep)
          else
            -- Unverified absence without fresh analyzer confirmation -> `unknown` (never `resolved_self`).
            local tres = M.reduce(ep, {
              type = "terminate",
              terminal_state = "unknown",
              reason = "unverified_absence",
              now = now,
              record_ledger = ctx.record_ledger,
            })
            table.insert(closed, { episode = ep, terminal_state = "unknown", outcome = tres.outcome })
          end
        end
      end
    end
  end

  state.active_episodes[bufnr] = remaining
  return closed
end

--- Backward-compatible alias for reconcile_findings.
function M.verify_fixes(bufnr, current_findings, now_or_ctx)
  return M.reconcile_findings(bufnr, current_findings, now_or_ctx)
end

function M.get_episodes(bufnr)
  return state.active_episodes[bufnr] or {}
end

--- Register an explicit manual/predictive episode on `bufnr` without consuming
--- proactive save cooldowns, hourly nudge caps, or emitting `nudge_shown`.
function M.register_episode(bufnr, ep)
  if type(ep) ~= "table" then
    return nil
  end
  bufnr = bufnr or ep.bufnr or 0
  ep.bufnr = bufnr
  ensure_episode_fields(ep)
  local list = state.active_episodes[bufnr]
  if not list then
    list = {}
    state.active_episodes[bufnr] = list
  end
  for _, existing in ipairs(list) do
    if existing.episode_id == ep.episode_id or existing.finding_key == ep.finding_key then
      return existing
    end
  end
  attach_anchor(ep)
  table.insert(list, ep)
  return ep
end

function M.find_episode_near(bufnr, lnum)
  local eps = state.active_episodes[bufnr] or {}
  if #eps == 0 then
    return nil
  end
  local best, best_dist = nil, math.huge
  for _, ep in ipairs(eps) do
    local dist = math.abs((ep.lnum or 0) - lnum)
    if dist < best_dist then
      best, best_dist = ep, dist
    end
  end
  return best
end

--- Return an active episode covering (or within `tolerance` lines of) the cursor line.
function M.find_episode_at(bufnr, lnum, tolerance)
  tolerance = tolerance or 1
  local eps = state.active_episodes[bufnr] or {}
  local best, best_dist = nil, math.huge
  for _, ep in ipairs(eps) do
    local s = ep.lnum or 0
    local e = ep.end_lnum or s
    if lnum >= (s - tolerance) and lnum <= (e + tolerance) then
      local dist = math.abs(s - lnum)
      if dist < best_dist then
        best, best_dist = ep, dist
      end
    end
  end
  return best
end

--- Unload buffer: terminates active episodes with separate `unloaded` state (cancels pending reveals).
function M.clear_buffer(bufnr, opts)
  opts = opts or {}
  local active = state.active_episodes[bufnr]
  if active and #active > 0 then
    local snapshot = {}
    for _, ep in ipairs(active) do
      table.insert(snapshot, ep)
    end
    for _, ep in ipairs(snapshot) do
      if ep.terminal_state == "open" then
        M.reduce(ep, {
          type = "terminate",
          terminal_state = "unloaded",
          reason = "buffer_unloaded",
          now = opts.now,
          record_ledger = opts.record_ledger,
        })
      end
    end
  end
  state.active_episodes[bufnr] = nil
  state.save_timestamps[bufnr] = nil
end

function M.reset_state_for_tests()
  state.clock_fn = nil
  state.quiet_until = 0
  state.active_episodes = {}
  state.save_timestamps = {}
  state.rule_cooldowns = {}
  state.hourly_nudges = {}
  state.last_badge_pulse = nil
  state.dismissed_occurrences = {}
  state.muted_rules = {}
  state.local_repo_ignores = {}
  state.repo_ignores_cache = {}
  state.cache_dir_override = nil
  state.session_cache = {}
  state.session_cache_order = {}
  state.seq = 0
  state.req_seq = 0
  policy.set_session_mode_override("auto")
end

return M
