-- coach/ladder.lua
-- Socratic ladder state machine (L0-L5), anti-annoyance governor,
-- dismiss-and-memorize persistence, and automatic buffer-fix verifier.
--
-- Mode policy (Decision 3):
--   * study: caps ladder at L3 and refuses L4/L5 full solutions (SOUL.md:65-67).
--   * work:  allows L4/L5 after confirmation and supports <leader>aE escape hatch.

local M = {}

local rules = require("coach.rules")
local ledger = require("coach.ledger")

-- ==================== CONSTANTS (Decision 6 & §3.5) ====================
local PER_RULE_COOLDOWN_SEC = 20 * 60 -- 20 min per (file_hash, rule_id)
local GLOBAL_HOUR_CAP = 12 -- max 12 proactive nudges per rolling hour
local MAX_PER_SAVE = 3 -- max 3 distinct findings per save
local BADGE_PULSE_COOLDOWN_SEC = 5 * 60 -- max 1 badge pulse per 5 min
local THRASH_WINDOW_SEC = 30 -- rapid save thrash window
local THRASH_MAX_SAVES = 3 -- >3 saves in 30s suppresses nudges
local EPISODE_TTL_SEC = 15 * 60 -- auto-verify fix window

local STATE_BY_LEVEL = {
  [0] = "L0_SIGNAL",
  [1] = "L1_QUESTION",
  [2] = "L2_NUDGE",
  [3] = "L3_CONCEPT_DOC",
  [4] = "L4_GUIDED",
  [5] = "L5_ANSWER",
}

local STUDY_REFUSAL_MSG =
  "Study-lab guard active (SOUL.md): full code solutions are disabled in study mode. Use [d] for the official Microsoft Learn doc, or run :CoachMode work if this is non-study code."

-- ==================== STATE ====================
local state = {
  mode_override = nil, -- "study" | "work" | nil (auto-detect)
  detected_mode = "work",
  quiet_until = 0, -- epoch seconds; math.huge = quiet for session
  active_episodes = {}, -- [bufnr] = { Episode, ... }
  save_timestamps = {}, -- [bufnr] = { epoch, ... }
  rule_cooldowns = {}, -- ["file_hash:rule_id"] = last_surfaced_epoch
  hourly_nudges = {}, -- { epoch, ... }
  last_badge_pulse = 0,
  dismissed_occurrences = {}, -- ["file_hash:anchor:rule_id"] = true
  muted_rules = nil, -- lazy loaded from stdpath("data")/coach/muted-rules.json
  repo_ignores_cache = {}, -- [root] = { [rule_id] = true }
  seq = 0,
}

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

local function get_repo_ignores(root)
  if not root or root == "" then
    return {}
  end
  if not state.repo_ignores_cache[root] then
    local data = load_json_file(join_path(root, ".coach-ignore.json")) or {}
    local set = {}
    for _, rid in ipairs(data.rules or {}) do
      set[rid] = true
    end
    state.repo_ignores_cache[root] = set
  end
  return state.repo_ignores_cache[root]
end

-- ==================== MODE POLICY ====================

function M.detect_mode(bufnr, markers)
  markers = markers or { ".coach-study", "CURRICULUM.md", ".study-mode" }
  if vim and vim.fs and vim.fs.root then
    local ok, found = pcall(vim.fs.root, bufnr or 0, markers)
    if ok and found then
      state.detected_mode = "study"
      return "study"
    end
  end
  state.detected_mode = "work"
  return "work"
end

function M.get_mode()
  return state.mode_override or state.detected_mode or "work"
end

function M.set_mode(mode)
  if mode == "auto" or mode == nil then
    state.mode_override = nil
    return M.get_mode()
  end
  if mode ~= "study" and mode ~= "work" then
    return nil, "Mode must be 'study', 'work', or 'auto'"
  end
  state.mode_override = mode
  return mode
end

-- ==================== QUIET MODE ====================

function M.is_quiet(now)
  now = now or os.time()
  return state.quiet_until > now
end

function M.set_quiet(duration_sec)
  if duration_sec == false or duration_sec == 0 then
    state.quiet_until = 0
  elseif duration_sec == true or duration_sec == "session" then
    state.quiet_until = math.huge
  else
    state.quiet_until = os.time() + (tonumber(duration_sec) or (30 * 60))
  end
  return M.is_quiet()
end

function M.toggle_quiet()
  if M.is_quiet() then
    state.quiet_until = 0
    return false
  else
    state.quiet_until = math.huge
    return true
  end
end

-- ==================== EPISODE STATE MACHINE ====================

function M.new_episode(opts)
  opts = opts or {}
  state.seq = state.seq + 1
  local rule = rules.get(opts.rule_id)
  local now = opts.created_at or os.time()
  return {
    id = string.format("ep-%d-%d", now, state.seq),
    bufnr = opts.bufnr or 0,
    file_hash = opts.file_hash or "buf0",
    project_root = opts.project_root,
    anchor = opts.anchor or (opts.rule_id .. ":" .. tostring(opts.lnum or 0)),
    rule_id = opts.rule_id or "UNKNOWN",
    habit_category = (rule and rule.habit) or opts.habit_category or "general",
    curriculum_ref = rule and rule.curriculum_ref or nil,
    blind_spot_match = opts.blind_spot_match ~= nil and opts.blind_spot_match or rules.has_blind_spot(rule),
    lnum = opts.lnum or 0,
    col = opts.col or 0,
    end_lnum = opts.end_lnum or opts.lnum or 0,
    end_col = opts.end_col or opts.col or 0,
    message = opts.message or (rule and rule.levels[0]) or opts.rule_id,
    symbol = opts.symbol,
    source = opts.source or "pattern",
    mode = opts.mode or M.get_mode(),
    state = "L0_SIGNAL",
    level = 0,
    max_level_viewed = 0,
    created_at = now,
    self_explained = false,
    bypassed_ladder = false,
    attempts = 0,
  }
end

--- Escalate an episode to target_level (0..5).
--- Returns:
---   "refused_study_mode", msg  -- when mode == "study" and target_level >= 4
---   "invalid_level", msg       -- when target_level out of range
---   "allowed", nil             -- transition succeeded
function M.escalate(ep, target_level, opts)
  opts = opts or {}
  if type(ep) ~= "table" then
    return "invalid_episode", "Episode table required"
  end
  local lvl = tonumber(target_level)
  if not lvl or lvl < 0 or lvl > 5 then
    return "invalid_level", "Target level must be 0..5"
  end

  local mode = opts.mode or ep.mode or M.get_mode()
  if mode == "study" and lvl >= 4 then
    return "refused_study_mode", STUDY_REFUSAL_MSG
  end

  ep.level = lvl
  if lvl > (ep.max_level_viewed or 0) then
    ep.max_level_viewed = lvl
  end
  ep.state = STATE_BY_LEVEL[lvl] or ep.state

  if opts.record_ledger ~= false then
    pcall(ledger.record, {
      mode = mode,
      event_type = "hint_escalated",
      rule_id = ep.rule_id,
      habit_category = ep.habit_category,
      curriculum_ref = ep.curriculum_ref,
      blind_spot_match = ep.blind_spot_match,
      level = ep.level,
      max_level_viewed = ep.max_level_viewed,
      bypassed_ladder = ep.bypassed_ladder,
      project_root = ep.project_root,
    })
  end

  return "allowed", nil
end

function M.record_self_explanation(ep, passed)
  ep.attempts = (ep.attempts or 0) + 1
  if passed then
    ep.self_explained = true
  end
  pcall(ledger.record, {
    mode = ep.mode or M.get_mode(),
    event_type = "self_explanation",
    rule_id = ep.rule_id,
    habit_category = ep.habit_category,
    curriculum_ref = ep.curriculum_ref,
    blind_spot_match = ep.blind_spot_match,
    level = ep.level,
    max_level_viewed = ep.max_level_viewed,
    self_explained = passed == true,
    project_root = ep.project_root,
  })
  return ep.self_explained
end

--- Dismiss-and-memorize an episode:
---   scope: "occurrence" | "repo" | "global_30d"
---   reason: "fp" (false positive) | "known" (already know)
function M.dismiss(ep, scope, reason)
  scope = scope or "occurrence"
  reason = reason or "known"
  local outcome = (reason == "fp") and "dismissed_fp" or "dismissed_known"

  if scope == "occurrence" then
    local key = ep.file_hash .. ":" .. ep.anchor .. ":" .. ep.rule_id
    state.dismissed_occurrences[key] = true
  elseif scope == "repo" and ep.project_root and ep.project_root ~= "" then
    local set = get_repo_ignores(ep.project_root)
    set[ep.rule_id] = true
    local list = {}
    for rid, _ in pairs(set) do
      table.insert(list, rid)
    end
    table.sort(list)
    save_json_file(join_path(ep.project_root, ".coach-ignore.json"), { rules = list })
  elseif scope == "global_30d" then
    local muted = get_muted_rules()
    muted[ep.rule_id] = os.time() + (30 * 86400)
    save_json_file(muted_rules_path(), muted)
  end

  ep.state = "DISMISSED"
  local list = state.active_episodes[ep.bufnr]
  if list then
    for i = #list, 1, -1 do
      if list[i].id == ep.id then
        table.remove(list, i)
      end
    end
  end

  pcall(ledger.record, {
    mode = ep.mode or M.get_mode(),
    event_type = "episode_dismissed",
    rule_id = ep.rule_id,
    habit_category = ep.habit_category,
    curriculum_ref = ep.curriculum_ref,
    blind_spot_match = ep.blind_spot_match,
    level = ep.level,
    max_level_viewed = ep.max_level_viewed,
    outcome = outcome,
    project_root = ep.project_root,
  })

  return outcome
end

-- ==================== ANTI-ANNOYANCE GOVERNOR ====================

function M.record_save(bufnr, now)
  now = now or os.time()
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
  now = now or os.time()
  local list = state.save_timestamps[bufnr] or {}
  local count = 0
  for _, ts in ipairs(list) do
    if (now - ts) <= THRASH_WINDOW_SEC then
      count = count + 1
    end
  end
  return count > THRASH_MAX_SAVES
end

function M.should_suppress_environment(bufnr, now)
  now = now or os.time()
  if M.is_quiet(now) then
    return true, "quiet_mode"
  end

  -- Suppress in insert / replace / visual / command-line modes
  if vim and vim.fn and vim.fn.mode then
    local ok_m, mode = pcall(vim.fn.mode)
    if ok_m and type(mode) == "string" and mode:match("^[iRvV\22c]") then
      return true, "active_editing_mode"
    end
  end

  -- Suppress during active DAP debug session
  if package.loaded.dap then
    local ok_d, session = pcall(function()
      return require("dap").session()
    end)
    if ok_d and session ~= nil then
      return true, "dap_active"
    end
  end

  -- Suppress in terminal buffers
  if vim and vim.api and bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    local ok_bt, bt = pcall(function()
      return vim.bo[bufnr].buftype
    end)
    if ok_bt and bt == "terminal" then
      return true, "terminal_focus"
    end
  end

  -- Suppress on rapid-thrash buffers
  if bufnr and M.is_thrashing(bufnr, now) then
    return true, "rapid_thrash"
  end

  return false, nil
end

function M.is_dismissed(finding, file_hash, project_root, now)
  now = now or os.time()
  local occ_key = (file_hash or "") .. ":" .. (finding.anchor or "") .. ":" .. finding.rule_id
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
  now = now or os.time()
  if (now - state.last_badge_pulse) >= BADGE_PULSE_COOLDOWN_SEC then
    state.last_badge_pulse = now
    return true
  end
  return false
end

--- Apply anti-annoyance governor (cooldowns, hourly cap, dismiss memory, priority sort)
--- and return newly approved Episode[] (max 3 per save).
function M.process_findings(bufnr, findings, ctx)
  ctx = ctx or {}
  local now = ctx.now or os.time()
  local file_hash = ctx.file_hash or ("buf" .. tostring(bufnr))
  local project_root = ctx.project_root

  -- Always verify fixes first even if new nudges are throttled
  local resolved = M.verify_fixes(bufnr, findings, now)

  local suppressed, reason = M.should_suppress_environment(bufnr, now)
  if suppressed then
    return state.active_episodes[bufnr] or {}, resolved, reason
  end

  -- Keep existing active episodes that are still present in findings
  local existing_by_key = {}
  local still_active = {}
  for _, ep in ipairs(state.active_episodes[bufnr] or {}) do
    local key = ep.rule_id .. ":" .. ep.anchor
    existing_by_key[key] = ep
    table.insert(still_active, ep)
  end

  -- Rank candidate new findings: blind_spot > severity_rank > in_hunk
  local candidates = {}
  for _, f in ipairs(findings or {}) do
    local key = f.rule_id .. ":" .. f.anchor
    if not existing_by_key[key] and not M.is_dismissed(f, file_hash, project_root, now) then
      local rule = rules.get(f.rule_id)
      local cd_key = file_hash .. ":" .. f.rule_id
      local last_cd = state.rule_cooldowns[cd_key] or 0
      if (now - last_cd) >= PER_RULE_COOLDOWN_SEC then
        table.insert(candidates, {
          finding = f,
          blind_spot = rules.has_blind_spot(rule),
          severity = rule and rule.severity_rank or 1,
          in_hunk = f.in_hunk == true,
        })
      end
    end
  end

  table.sort(candidates, function(a, b)
    if a.blind_spot ~= b.blind_spot then
      return a.blind_spot
    end
    if a.severity ~= b.severity then
      return a.severity > b.severity
    end
    if a.in_hunk ~= b.in_hunk then
      return a.in_hunk
    end
    return a.finding.lnum < b.finding.lnum
  end)

  local hourly_count = prune_hourly_nudges(now)
  local surfaced_this_save = 0

  for _, c in ipairs(candidates) do
    if surfaced_this_save >= MAX_PER_SAVE then
      break
    end
    if hourly_count >= GLOBAL_HOUR_CAP then
      break
    end
    local f = c.finding
    local ep = M.new_episode({
      bufnr = bufnr,
      file_hash = file_hash,
      project_root = project_root,
      anchor = f.anchor,
      rule_id = f.rule_id,
      lnum = f.lnum,
      col = f.col,
      end_lnum = f.end_lnum,
      end_col = f.end_col,
      message = f.message,
      symbol = f.symbol,
      source = f.source,
      blind_spot_match = c.blind_spot,
      created_at = now,
    })

    table.insert(still_active, ep)
    state.rule_cooldowns[file_hash .. ":" .. f.rule_id] = now
    table.insert(state.hourly_nudges, now)
    hourly_count = hourly_count + 1
    surfaced_this_save = surfaced_this_save + 1

    pcall(ledger.record, {
      mode = ep.mode,
      event_type = "nudge_shown",
      rule_id = ep.rule_id,
      habit_category = ep.habit_category,
      curriculum_ref = ep.curriculum_ref,
      blind_spot_match = ep.blind_spot_match,
      level = 0,
      max_level_viewed = 0,
      project_root = project_root,
    })
  end

  state.active_episodes[bufnr] = still_active
  return still_active, resolved, nil
end

-- ==================== AUTO-VERIFY FIX ON SAVE ====================

function M.verify_fixes(bufnr, current_findings, now)
  now = now or os.time()
  local active = state.active_episodes[bufnr]
  if not active or #active == 0 then
    return {}
  end

  local present_anchors = {}
  local present_rule_lines = {}
  for _, f in ipairs(current_findings or {}) do
    present_anchors[f.rule_id .. ":" .. f.anchor] = f
    present_rule_lines[f.rule_id] = present_rule_lines[f.rule_id] or {}
    table.insert(present_rule_lines[f.rule_id], f)
  end

  local remaining = {}
  local resolved = {}

  for _, ep in ipairs(active) do
    local exact = present_anchors[ep.rule_id .. ":" .. ep.anchor]
    local nearby = nil
    if not exact and present_rule_lines[ep.rule_id] then
      for _, f in ipairs(present_rule_lines[ep.rule_id]) do
        if math.abs(f.lnum - ep.lnum) <= 5 then
          nearby = f
          break
        end
      end
    end

    local match = exact or nearby
    if match then
      -- Update line position in case user inserted lines above
      ep.lnum = match.lnum
      ep.col = match.col
      ep.end_lnum = match.end_lnum
      ep.end_col = match.end_col
      table.insert(remaining, ep)
    else
      local age = now - (ep.created_at or now)
      if age <= EPISODE_TTL_SEC then
        local outcome
        if ep.bypassed_ladder or (ep.max_level_viewed or 0) >= 5 then
          outcome = "needed_answer"
          ep.state = "NEEDED_ANSWER"
        elseif (ep.max_level_viewed or 0) == 4 then
          outcome = "resolved_guided"
          ep.state = "RESOLVED_GUIDED"
        else
          outcome = "resolved_self"
          ep.state = "RESOLVED_SELF"
        end

        pcall(ledger.record, {
          mode = ep.mode or M.get_mode(),
          event_type = "episode_resolved",
          rule_id = ep.rule_id,
          habit_category = ep.habit_category,
          curriculum_ref = ep.curriculum_ref,
          blind_spot_match = ep.blind_spot_match,
          level = ep.level,
          max_level_viewed = ep.max_level_viewed,
          outcome = outcome,
          self_explained = ep.self_explained,
          time_to_fix_sec = math.max(0, age),
          bypassed_ladder = ep.bypassed_ladder,
          project_root = ep.project_root,
        })
        table.insert(resolved, { episode = ep, outcome = outcome })
      end
    end
  end

  state.active_episodes[bufnr] = remaining
  return resolved
end

function M.get_episodes(bufnr)
  return state.active_episodes[bufnr] or {}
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

function M.clear_buffer(bufnr)
  state.active_episodes[bufnr] = nil
  state.save_timestamps[bufnr] = nil
end

function M.reset_state_for_tests()
  state.mode_override = nil
  state.detected_mode = "work"
  state.quiet_until = 0
  state.active_episodes = {}
  state.save_timestamps = {}
  state.rule_cooldowns = {}
  state.hourly_nudges = {}
  state.last_badge_pulse = 0
  state.dismissed_occurrences = {}
  state.muted_rules = {}
  state.repo_ignores_cache = {}
end

return M
