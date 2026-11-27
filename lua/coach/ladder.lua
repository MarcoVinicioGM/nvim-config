-- coach/ladder.lua
-- Socratic ladder state machine (L0-L5), anti-annoyance governor,
-- dismiss-and-memorize persistence, automatic buffer-fix verifier,
-- Tier 2 Laya noise-gate & self-explanation grading, and Tier 3 L4/L5
-- OpenRouter escalation with 30-day disk cache.
--
-- Mode policy (PLAN §3):
--   * study: refuses L5 ("refused_study_mode") and caps at L3 unless rule.allow_skeleton == true.
--   * work:  allows L4/L5 after explicit in-float confirmation; supports <leader>aE escape hatch.

local M = {}

local rules = require("coach.rules")
local ledger = require("coach.ledger")

-- ==================== CONSTANTS (PLAN §3.5) ====================
local PER_RULE_COOLDOWN_SEC = 20 * 60 -- 20 min per (file_hash, rule_id)
local GLOBAL_HOUR_CAP = 12 -- max 12 proactive nudges per rolling hour
local MAX_PER_SAVE = 3 -- max 3 distinct findings per save
local BADGE_PULSE_COOLDOWN_SEC = 5 * 60 -- max 1 badge pulse per 5 min
local THRASH_WINDOW_SEC = 30 -- rapid save thrash window
local THRASH_MAX_SAVES = 3 -- >3 saves in 30s suppresses nudges
local EPISODE_TTL_SEC = 15 * 60 -- auto-verify fix window
local HINT_CACHE_TTL_SEC = 30 * 86400 -- 30-day L4/L5 disk cache
local LAYA_TIMEOUT_MS = 1500 -- hard timeout per C4 (~340ms measured CPU latency)

local STATE_BY_LEVEL = {
  [0] = "L0_SIGNAL",
  [1] = "L1_QUESTION",
  [2] = "L2_NUDGE",
  [3] = "L3_CONCEPT_DOC",
  [4] = "L4_GUIDED",
  [5] = "L5_ANSWER",
}

local STUDY_REFUSAL_MSG =
  "Study-lab guard active (SOUL.md): full code solutions are disabled in study mode. Use [d] for the official Microsoft Learn doc, run <leader>md for staged diff review, or run :CoachMode work if this is non-study code."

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
  cache_dir_override = nil,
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
    anchor = opts.anchor or ((opts.rule_id or "UNKNOWN") .. ":" .. tostring(opts.lnum or 0)),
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
    l4_text = nil,
    l5_text = nil,
  }
end

--- Check whether escalating ep to lvl is permitted under study/work mode rules.
function M.check_escalation_policy(ep, target_level, opts)
  opts = opts or {}
  if type(ep) ~= "table" then
    return "invalid_episode", "Episode table required"
  end
  local lvl = tonumber(target_level)
  if not lvl or lvl < 0 or lvl > 5 then
    return "invalid_level", "Target level must be 0..5"
  end

  local mode = opts.mode or ep.mode or M.get_mode()
  if mode == "study" then
    if lvl >= 5 then
      return "refused_study_mode", STUDY_REFUSAL_MSG
    end
    if lvl == 4 then
      local rule = opts.rule or rules.get(ep.rule_id)
      if not (rule and rule.allow_skeleton == true) then
        return "refused_study_mode", STUDY_REFUSAL_MSG
      end
    end
  end

  return "allowed", nil
end

--- Escalate an episode to target_level (0..5).
--- Returns:
---   "refused_study_mode", msg  -- study mode refuses L5, and L4 unless rule.allow_skeleton == true
---   "invalid_level", msg       -- when target_level out of range
---   "allowed", nil             -- transition succeeded
function M.escalate(ep, target_level, opts)
  opts = opts or {}
  local status, err_msg = M.check_escalation_policy(ep, target_level, opts)
  if status ~= "allowed" then
    return status, err_msg
  end

  local lvl = tonumber(target_level)
  local mode = opts.mode or ep.mode or M.get_mode()

  ep.level = lvl
  if lvl > (ep.max_level_viewed or 0) then
    ep.max_level_viewed = lvl
  end
  ep.state = STATE_BY_LEVEL[lvl] or ep.state

  if opts.record_ledger ~= false and lvl >= 1 then
    local event_type = (lvl >= 5) and "answer_viewed" or "hint_shown"
    pcall(ledger.record, {
      mode = mode,
      event_type = event_type,
      rule_id = ep.rule_id,
      habit_category = ep.habit_category,
      curriculum_ref = ep.curriculum_ref,
      blind_spot_match = ep.blind_spot_match,
      level = ep.level,
      max_level_viewed = ep.max_level_viewed,
      bypassed_ladder = ep.bypassed_ladder,
      llm_tier = opts.llm_tier or "none",
      cost_usd = opts.cost_usd or 0.0,
      cached = opts.cached,
      project_root = ep.project_root,
    })
  end

  return "allowed", nil
end

-- ==================== L4/L5 DISK CACHE (30-DAY) ====================

function M.normalize_code(snippet)
  if type(snippet) ~= "string" then
    return ""
  end
  local s = snippet:gsub("\r\n", "\n")
  s = s:gsub("//[^\n]*", "")
  s = s:gsub("%s+", " ")
  s = s:gsub("^%s+", ""):gsub("%s+$", "")
  return s
end

function M.cache_key(rule_id, level, code_snippet)
  local normalized = M.normalize_code(code_snippet)
  local raw = tostring(rule_id or "UNKNOWN") .. "|" .. tostring(level) .. "|" .. normalized
  local digest
  if vim and vim.fn and vim.fn.sha256 then
    local ok, h = pcall(vim.fn.sha256, raw)
    if ok and type(h) == "string" then
      digest = h:sub(1, 16)
    end
  end
  if not digest then
    local hash = 5381
    for i = 1, #raw do
      hash = ((hash * 33) + raw:byte(i)) % 4294967296
    end
    digest = string.format("%08x", hash)
  end
  local safe_rule = tostring(rule_id or "UNKNOWN"):gsub("[^%w_%-]", "_")
  return string.format("%s_L%d_%s", safe_rule, tonumber(level) or 4, digest)
end

function M.cache_get(rule_id, level, code_snippet, now)
  now = now or os.time()
  local key = M.cache_key(rule_id, level, code_snippet)
  local path = join_path(M.get_cache_dir(), key .. ".json")
  local entry = load_json_file(path)
  if not entry or type(entry.text) ~= "string" or entry.text == "" then
    return nil
  end
  local age = now - (tonumber(entry.created_at) or 0)
  if age > HINT_CACHE_TTL_SEC then
    return nil
  end
  return entry
end

function M.cache_set(rule_id, level, code_snippet, text, model, now)
  now = now or os.time()
  local key = M.cache_key(rule_id, level, code_snippet)
  local path = join_path(M.get_cache_dir(), key .. ".json")
  return save_json_file(path, {
    key = key,
    rule_id = rule_id,
    level = level,
    model = model or "flash",
    created_at = now,
    text = text,
  })
end

-- ==================== TIER 3: L4/L5 OPENROUTER ESCALATION ====================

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

--- Explicitly fetch L4 (skeleton) or L5 (full answer) via 30-day cache or OpenRouter (config.ai).
--- Never fires automatically — must only be called from an explicit user action/confirmation.
--- cb(result_table_or_nil, err_code_or_nil, err_msg_or_nil)
function M.fetch_escalation(ep, target_level, code_snippet, opts, cb)
  opts = opts or {}
  local policy, policy_msg = M.check_escalation_policy(ep, target_level, opts)
  if policy ~= "allowed" then
    cb(nil, policy, policy_msg)
    return
  end

  local lvl = tonumber(target_level)
  if lvl ~= 4 and lvl ~= 5 then
    cb(nil, "invalid_level", "fetch_escalation only handles L4 and L5")
    return
  end

  -- 1. Free 30-day disk cache hit
  local cached = M.cache_get(ep.rule_id, lvl, code_snippet)
  if cached then
    if lvl == 4 then
      ep.l4_text = cached.text
    else
      ep.l5_text = cached.text
    end
    M.escalate(ep, lvl, {
      mode = opts.mode or ep.mode or M.get_mode(),
      llm_tier = "none",
      cost_usd = 0.0,
      cached = true,
    })
    cb({ text = cached.text, cached = true, level = lvl, cost_usd = 0.0 }, nil, nil)
    return
  end

  -- 2. Enforce daily OpenRouter budget before dispatch (C5)
  local ok_tr, tracker = pcall(require, "utils.ai-tracker")
  if ok_tr and tracker.check_budget then
    local allowed, _, budget_msg = tracker.check_budget()
    if not allowed then
      pcall(ledger.record, {
        mode = opts.mode or ep.mode or M.get_mode(),
        event_type = "budget_blocked",
        rule_id = ep.rule_id,
        habit_category = ep.habit_category,
        curriculum_ref = ep.curriculum_ref,
        blind_spot_match = ep.blind_spot_match,
        level = lvl,
        max_level_viewed = ep.max_level_viewed,
        llm_tier = "flash",
        project_root = ep.project_root,
      })
      cb(nil, "budget_blocked", budget_msg)
      return
    end
  end

  local ok_ai, ai = pcall(require, "config.ai")
  if not ok_ai or not ai.call_ai then
    cb(nil, "ai_unavailable", "config.ai is unavailable")
    return
  end

  local system_prompt, user_prompt = M.build_escalation_prompt(ep, lvl, code_snippet)
  local model_tier = opts.model or "flash"

  ai.call_ai({
    model = model_tier,
    system = system_prompt,
    prompt = user_prompt,
    temperature = 0.2,
    max_tokens = 900,
    stream = opts.stream ~= false,
    on_delta = opts.on_delta,
    operation = string.format("Coach %s L%d", ep.rule_id, lvl),
    show_notification = false,
    callback = function(data, err, usage)
      if err or not data or not data.text then
        if type(err) == "string" and err:find("hard budget", 1, true) then
          pcall(ledger.record, {
            mode = opts.mode or ep.mode or M.get_mode(),
            event_type = "budget_blocked",
            rule_id = ep.rule_id,
            habit_category = ep.habit_category,
            curriculum_ref = ep.curriculum_ref,
            blind_spot_match = ep.blind_spot_match,
            level = lvl,
            max_level_viewed = ep.max_level_viewed,
            llm_tier = model_tier,
            project_root = ep.project_root,
          })
          cb(nil, "budget_blocked", err)
          return
        end
        cb(nil, "ai_error", tostring(err or "OpenRouter request failed"))
        return
      end

      M.cache_set(ep.rule_id, lvl, code_snippet, data.text, model_tier)
      if lvl == 4 then
        ep.l4_text = data.text
      else
        ep.l5_text = data.text
      end

      local cost = (usage and tonumber(usage.cost)) or 0.0
      M.escalate(ep, lvl, {
        mode = opts.mode or ep.mode or M.get_mode(),
        llm_tier = model_tier,
        cost_usd = cost,
        cached = false,
      })

      cb({
        text = data.text,
        cached = false,
        level = lvl,
        cost_usd = cost,
        usage = usage,
      }, nil, nil)
    end,
  })
end

-- ==================== TIER 2: LAYA NOISE GATE & SELF-EXPLANATION ====================

--- Async Tier 2 Laya noise gate (C4: never sync/keystroke; debounced >=800ms or explicit).
--- Degrades to "nudge" (Tier 0/1 heuristic) if Laya is offline, times out (>1500ms), or low confidence.
function M.triage_finding_laya(finding, code_snippet, cb)
  local ok_s1, s1 = pcall(require, "utils.system1")
  if not ok_s1 or not s1.decide then
    cb({ decision = "nudge", source = "fallback" })
    return
  end

  local snippet = (code_snippet or finding.message or ""):sub(1, 600)
  s1.decide({
    question = "Is this C# code a real habit opportunity worth nudging on, or incomplete WIP scaffolding that should stay silent?",
    options = { "nudge", "stay_silent" },
    state = string.format("Rule: %s\nMessage: %s\nCode:\n%s", finding.rule_id or "", finding.message or "", snippet),
    task = "choice",
    timeout_ms = LAYA_TIMEOUT_MS,
  }, function(res, err)
    if not res or err then
      cb({ decision = "nudge", source = "fallback", error = err })
      return
    end
    local label = tostring(res.label or "nudge")
    local conf = tonumber(res.confidence) or 0
    if label == "stay_silent" and conf >= 0.65 then
      cb({
        decision = "stay_silent",
        confidence = conf,
        latency_ms = res.latency_ms,
        escalate = res.escalate,
        source = "laya",
      })
    else
      cb({
        decision = "nudge",
        confidence = conf,
        latency_ms = res.latency_ms,
        escalate = res.escalate,
        source = "laya",
      })
    end
  end)
end

--- Async Tier 2 Laya grader for explicit `[a]` self-explanation submissions.
--- Returns { verdict = "got_it"|"partial"|"guessing"|nil, confidence, latency_ms, source = "laya"|"offline" }.
function M.grade_explanation(ep, answer_text, cb)
  local rule = rules.get(ep.rule_id) or {}
  local rubric = rule.mechanism_rubric or "Verify against the official Microsoft Learn documentation."

  local ok_s1, s1 = pcall(require, "utils.system1")
  if not ok_s1 or not s1.decide then
    cb({ verdict = nil, source = "offline", rubric = rubric })
    return
  end

  s1.decide({
    question = "Compare the learner's explanation to the canonical C# mechanism rubric. Did they explain the mechanism accurately (got_it), partially (partial), or guess (guessing)?",
    options = { "got_it", "partial", "guessing" },
    state = string.format(
      "Rule: %s (%s)\nCanonical rubric: %s\nLearner explanation: %s",
      ep.rule_id or "",
      rule.title or "",
      rubric,
      tostring(answer_text or ""):sub(1, 500)
    ),
    task = "choice",
    timeout_ms = LAYA_TIMEOUT_MS,
  }, function(res, err)
    if not res or err then
      cb({ verdict = nil, source = "offline", rubric = rubric, error = err })
      return
    end
    local label = tostring(res.label or "")
    if label ~= "got_it" and label ~= "partial" and label ~= "guessing" then
      cb({ verdict = nil, source = "offline", rubric = rubric })
      return
    end
    local passed = (label == "got_it")
    M.record_self_explanation(ep, passed, "laya")
    cb({
      verdict = label,
      passed = passed,
      confidence = tonumber(res.confidence) or 0,
      latency_ms = res.latency_ms,
      escalate = res.escalate,
      source = "laya",
      rubric = rubric,
    })
  end)
end

function M.record_self_explanation(ep, passed, llm_tier)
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
    llm_tier = llm_tier or "none",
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
  local event_type = (reason == "fp") and "dismissed_fp" or "episode_dismissed"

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
    event_type = event_type,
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

  if vim and vim.fn and vim.fn.mode then
    local ok_m, mode = pcall(vim.fn.mode)
    if ok_m and type(mode) == "string" and mode:match("^[iRvV\22c]") then
      return true, "active_editing_mode"
    end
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

  local existing_by_key = {}
  local still_active = {}
  for _, ep in ipairs(state.active_episodes[bufnr] or {}) do
    local key = ep.rule_id .. ":" .. ep.anchor
    existing_by_key[key] = ep
    table.insert(still_active, ep)
  end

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

--- Remove an active episode suppressed retroactively by async Tier 2 Laya noise gate.
function M.suppress_episode(bufnr, episode_id)
  local list = state.active_episodes[bufnr]
  if not list then
    return false
  end
  for i = #list, 1, -1 do
    if list[i].id == episode_id and (list[i].max_level_viewed or 0) == 0 then
      table.remove(list, i)
      return true
    end
  end
  return false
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
      ep.lnum = match.lnum
      ep.col = match.col
      ep.end_lnum = match.end_lnum
      ep.end_col = match.end_col
      table.insert(remaining, ep)
    else
      local age = now - (ep.created_at or now)
      if age <= EPISODE_TTL_SEC then
        local outcome, event_type
        if ep.bypassed_ladder or (ep.max_level_viewed or 0) >= 5 then
          outcome = "needed_answer"
          event_type = "episode_resolved"
          ep.state = "NEEDED_ANSWER"
        elseif (ep.max_level_viewed or 0) == 4 then
          outcome = "resolved_guided"
          event_type = "resolved_guided"
          ep.state = "RESOLVED_GUIDED"
        else
          outcome = "resolved_self"
          event_type = "resolved_self"
          ep.state = "RESOLVED_SELF"
        end

        pcall(ledger.record, {
          mode = ep.mode or M.get_mode(),
          event_type = event_type,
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

--- Return an active episode covering (or within `tolerance` lines of) the cursor line.
--- Used by the Socratic guard on <leader>ae / <leader>aw.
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
  state.cache_dir_override = nil
end

return M
