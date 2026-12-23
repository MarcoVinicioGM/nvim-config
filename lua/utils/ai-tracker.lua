-- ============================================================================
-- AI USAGE TRACKER (v4 P17)
-- Session stats, usage log, and serialized daily OpenRouter spend admission.
-- Design invariants:
--   * Keeps $0.10/day soft warning and $0.25/day hard block per installation.
--   * Centralizes paid admission: reserves a conservative input + output
--     allowance BEFORE sending, reconciles actual usage ONCE, and retains
--     the reservation when usage is unclear or incomplete.
--   * Serializes paid admission across local Neovim sessions via an atomic
--     mkdir lock under stdpath("data"). Fails closed on lock/disk errors.
--   * Blocks unknown pricing or invalid/non-finite token estimates.
--   * Unrestricted day-long budget override is retired (STRATEGY-V4 §7/§8).
--   * These are local guardrails, not a provider billing guarantee.
--   * Neovim 0.10.4 API floor only (vim.uv, vim.fs.joinpath, vim.json).
-- ============================================================================

local M = {}

local uv = vim.uv

-- Fallback pricing (per 1M tokens) for known models.
local PRICING = {
  ["openai/gpt-oss-20b"] = { input = 0.03, output = 0.13 },
  ["deepseek/deepseek-v4.1-flash-1214"] = { input = 0.10, output = 0.30 },
  ["deepseek/deepseek-v4-pro"] = { input = 0.50, output = 1.50 },
  ["qwen/qwen3-coder-30b-a3b-instruct"] = { input = 0.07, output = 0.28 },
  ["z-ai/glm-5.3-flash"] = { input = 0.15, output = 0.50 },
  ["z-ai/glm-5.3"] = { input = 0.70, output = 2.20 },
  ["openai/gpt-5-nano"] = { input = 0.05, output = 0.40 },
}

-- Daily budget thresholds (Decision 8: $0.10/day soft warn, $0.25/day hard block)
M.budget = {
  soft_daily_usd = 0.10,
  hard_daily_usd = 0.25,
}

M.lock_timeout_ms = 2000
M.lock_stale_sec = 10

M.session_stats = {
  total_calls = 0,
  total_tokens = 0,
  total_cost = 0,
  by_model = {},
}

local data_dir_override = nil
local res_seq = 0

local function join_path(...)
  if vim and vim.fs and vim.fs.joinpath then
    return vim.fs.joinpath(...)
  end
  return table.concat({ ... }, "/")
end

local function data_dir()
  if data_dir_override and data_dir_override ~= "" then
    return data_dir_override
  end
  return vim.fn.stdpath("data")
end

local function log_path()
  return join_path(data_dir(), "ai-usage.log")
end

local function state_path()
  return join_path(data_dir(), "ai-budget-state.json")
end

local function lock_path()
  return join_path(data_dir(), "ai-budget.lock")
end

local function today_str()
  return os.date("%Y-%m-%d")
end

local function is_finite_nonneg(n)
  return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge and n >= 0
end

local function is_finite_pos(n)
  return is_finite_nonneg(n) and n > 0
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
  if type(str) ~= "string" or str == "" then
    return false, "empty"
  end
  if vim and vim.json and vim.json.decode then
    return pcall(vim.json.decode, str)
  end
  if vim and vim.fn and vim.fn.json_decode then
    return pcall(vim.fn.json_decode, str)
  end
  return false, "no json decoder"
end

local function ensure_data_dir()
  local dir = data_dir()
  if dir and dir ~= "" and vim and vim.fn and vim.fn.mkdir then
    pcall(vim.fn.mkdir, dir, "p")
  end
end

local function random_hex(nbytes)
  if uv and uv.random then
    local ok, bytes = pcall(uv.random, nbytes)
    if ok and type(bytes) == "string" and #bytes == nbytes then
      local out = {}
      for i = 1, #bytes do
        out[i] = string.format("%02x", bytes:byte(i))
      end
      return table.concat(out)
    end
  end
  local out = {}
  for i = 1, nbytes do
    out[i] = string.format("%02x", math.random(0, 255))
  end
  return table.concat(out)
end

-- Seed today's spend from ai-usage.log (used when state file is absent or rolls over).
local function read_log_spend_for_date(date_str)
  local total = 0
  local file = io.open(log_path(), "r")
  if file then
    local prefix = "[" .. date_str
    for line in file:lines() do
      if line:sub(1, #prefix) == prefix then
        local cost = line:match("%$([%d%.]+)%s*$")
        if cost then
          total = total + (tonumber(cost) or 0)
        end
      end
    end
    file:close()
  end
  return total
end

local function sum_reservations(reservations)
  local active_usd = 0
  local retained_usd = 0
  local active_count = 0
  if type(reservations) == "table" then
    for _, res in pairs(reservations) do
      if type(res) == "table" and is_finite_nonneg(res.reserved_usd) then
        if res.status == "retained" then
          retained_usd = retained_usd + res.reserved_usd
        else
          active_usd = active_usd + res.reserved_usd
          active_count = active_count + 1
        end
      end
    end
  end
  return active_usd, retained_usd, active_count
end

local function empty_state(date_str, seeded_usd)
  return {
    version = 1,
    date = date_str,
    settled_usd = seeded_usd or 0,
    soft_warned = false,
    reservations = {},
  }
end

local function read_state_unlocked()
  local today = today_str()
  local f = io.open(state_path(), "r")
  if not f then
    return empty_state(today, read_log_spend_for_date(today)), true
  end
  local raw = f:read("*a")
  f:close()

  local ok, data = json_decode(raw)
  if not ok or type(data) ~= "table" then
    -- Corrupt state file: fail closed for callers that require writes.
    return nil, false, "budget_state_corrupt"
  end

  if data.date ~= today then
    return empty_state(today, read_log_spend_for_date(today)), true
  end

  local settled = tonumber(data.settled_usd)
  if not is_finite_nonneg(settled) then
    return nil, false, "budget_state_corrupt"
  end

  local reservations = type(data.reservations) == "table" and data.reservations or {}
  -- Ensure legacy log spend is not lower than state if log grew externally.
  local log_spend = read_log_spend_for_date(today)
  if log_spend > settled then
    settled = log_spend
  end

  return {
    version = 1,
    date = today,
    settled_usd = settled,
    soft_warned = data.soft_warned == true,
    reservations = reservations,
  }, true
end

local function write_state_unlocked(st)
  ensure_data_dir()
  local ok_enc, encoded = json_encode(st)
  if not ok_enc then
    return false, "budget_encode_failed"
  end

  local target = state_path()
  local tmp = target .. "." .. tostring(uv and uv.os_getpid and uv.os_getpid() or 0) .. "." .. random_hex(4) .. ".tmp"
  local f = io.open(tmp, "w")
  if not f then
    return false, "budget_write_failed"
  end
  local ok_w = f:write(encoded .. "\n")
  local ok_fl = f:flush()
  local ok_cl = f:close()
  if not ok_w or not ok_fl or not ok_cl then
    pcall(os.remove, tmp)
    return false, "budget_write_failed"
  end

  local ok_ren = os.rename(tmp, target)
  if not ok_ren then
    -- Windows rename-over-existing fallback
    pcall(os.remove, target)
    ok_ren = os.rename(tmp, target)
  end
  if not ok_ren then
    pcall(os.remove, tmp)
    return false, "budget_rename_failed"
  end
  return true, nil
end

--- Acquire an atomic cross-process directory lock for budget admission/reconciliation.
local function with_budget_lock(fn)
  ensure_data_dir()
  local lpath = lock_path()
  local deadline_ms = (uv and uv.now and uv.now() or (os.time() * 1000)) + (M.lock_timeout_ms or 2000)
  local acquired = false
  local tries = 0

  while not acquired do
    tries = tries + 1
    local ok_mk, err_name = uv.fs_mkdir(lpath, 448) -- 0700
    if ok_mk then
      acquired = true
      break
    end
    if err_name ~= "EEXIST" then
      return false, "lock_unavailable:" .. tostring(err_name or "error")
    end

    -- Check for stale lock from a crashed process.
    local stat = uv.fs_stat(lpath)
    if stat and stat.mtime and stat.mtime.sec then
      local age = os.time() - stat.mtime.sec
      if age >= (M.lock_stale_sec or 10) then
        pcall(uv.fs_rmdir, lpath)
      end
    end

    local now_ms = uv and uv.now and uv.now() or (os.time() * 1000)
    if (now_ms >= deadline_ms and tries > 3) or tries >= 400 then
      return false, "lock_timeout"
    end
    if uv and uv.sleep then
      uv.sleep(math.min(10, 2 + (tries % 5)))
    end
  end

  local ok_run, r1, r2, r3 = pcall(fn)
  pcall(uv.fs_rmdir, lpath)
  if not ok_run then
    return false, "lock_callback_error:" .. tostring(r1)
  end
  return true, r1, r2, r3
end

local function get_base_model(model_name)
  if type(model_name) ~= "string" or model_name == "" then
    return nil
  end
  local base = model_name:gsub(":free$", ""):gsub(":online$", "")
  if PRICING[base] then
    return base
  end
  for pricing_model, _ in pairs(PRICING) do
    if base:match(vim.pesc(pricing_model)) then
      return pricing_model
    end
  end
  return nil
end

local function new_reservation_id()
  res_seq = res_seq + 1
  local pid = (uv and uv.os_getpid and uv.os_getpid()) or 0
  return string.format("res-%d-%d-%s", pid, res_seq, random_hex(4))
end

-- ==================== PUBLIC API ====================

function M.set_data_dir(dir)
  data_dir_override = dir
end

function M.get_log_file()
  return log_path()
end

function M.get_state_file()
  return state_path()
end

function M.get_lock_path()
  return lock_path()
end

function M.is_known_model(model)
  return get_base_model(model) ~= nil
end

function M.get_pricing(model)
  local base = get_base_model(model)
  if not base then
    return nil
  end
  local p = PRICING[base]
  return { input = p.input, output = p.output, model = base }
end

--- Read current daily budget state (committed = settled + active reservations + retained).
function M.get_budget_state()
  local st, ok, err = read_state_unlocked()
  if not ok or not st then
    return nil, err or "budget_state_unavailable"
  end
  local active_usd, retained_usd, active_count = sum_reservations(st.reservations)
  local committed = st.settled_usd + active_usd + retained_usd
  local hard = tonumber(M.budget.hard_daily_usd) or 0.25
  local soft = tonumber(M.budget.soft_daily_usd) or 0.10
  return {
    date = st.date,
    settled_usd = st.settled_usd,
    reserved_usd = active_usd,
    retained_usd = retained_usd,
    committed_usd = committed,
    active_reservations = active_count,
    soft_daily_usd = soft,
    hard_daily_usd = hard,
    remaining_usd = math.max(0, hard - committed),
    soft_warned = st.soft_warned,
  }, nil
end

function M.get_daily_spend()
  local bs = M.get_budget_state()
  if not bs then
    return read_log_spend_for_date(today_str())
  end
  return bs.committed_usd
end

--- Unrestricted day-long budget override is permanently disabled in v4 (STRATEGY-V4 §7/§8).
function M.is_budget_overridden()
  return false
end

function M.override_daily_budget()
  local msg = "Daily OpenRouter budget override is disabled in v4. Wait until tomorrow or adjust local thresholds intentionally."
  vim.notify(msg, vim.log.levels.WARN, { title = "AI Budget" })
  return false, "override_disabled", msg
end

--- Calculate cost for a known model. Returns nil, nil, nil, err if model or token counts are unknown/invalid.
function M.calculate_cost(model, prompt_tokens, output_tokens)
  local base = get_base_model(model)
  if not base then
    return nil, nil, nil, "unknown_model_pricing"
  end
  if not is_finite_nonneg(prompt_tokens) or not is_finite_nonneg(output_tokens) then
    return nil, nil, nil, "invalid_token_estimate"
  end
  local pricing = PRICING[base]
  local input_cost = (prompt_tokens / 1000000) * pricing.input
  local output_cost = (output_tokens / 1000000) * pricing.output
  local total = input_cost + output_cost
  if not is_finite_nonneg(total) then
    return nil, nil, nil, "invalid_cost_estimate"
  end
  return total, input_cost, output_cost, nil
end

--- Estimate conservative prompt tokens from text (chars/3 ceil to avoid under-reserving).
function M.estimate_prompt_tokens(prompt, system)
  local p_len = type(prompt) == "string" and #prompt or 0
  local s_len = type(system) == "string" and #system or 0
  local total_chars = p_len + s_len
  if total_chars == 0 then
    return 0
  end
  -- +16 overhead for role/framing tokens.
  return math.ceil(total_chars / 3) + 16
end

--- Non-reserving budget check (reads latest shared state including active reservations).
--- Returns: allowed (boolean), status ("ok"|"soft_warn"|"hard_blocked"|"error"), message (string|nil)
function M.check_budget()
  local bs, err = M.get_budget_state()
  if not bs then
    return false, "error", "Daily budget state unavailable (" .. tostring(err) .. "); paid call blocked."
  end
  if bs.committed_usd >= bs.hard_daily_usd then
    local msg = string.format(
      "Daily OpenRouter hard budget reached ($%.4f / $%.2f). Paid calls are blocked until tomorrow.",
      bs.committed_usd,
      bs.hard_daily_usd
    )
    return false, "hard_blocked", msg
  end
  if bs.committed_usd >= bs.soft_daily_usd then
    local msg = string.format(
      "Daily OpenRouter spend warning: $%.4f (soft limit $%.2f, hard block $%.2f)",
      bs.committed_usd,
      bs.soft_daily_usd,
      bs.hard_daily_usd
    )
    return true, "soft_warn", msg
  end
  return true, "ok", nil
end

--- Atomically reserve a conservative paid allowance BEFORE sending a request.
--- Serialized across local sessions via mkdir lock. Fails closed on unknown estimates or lock/disk errors.
--- Returns: { allowed, status, reservation_id, reserved_usd, committed_usd, message, reason }
function M.reserve(opts)
  opts = opts or {}
  local model = opts.model
  if not get_base_model(model) then
    return {
      allowed = false,
      status = "unknown_estimate",
      reason = "unknown_model_pricing",
      message = "Unknown pricing estimate for model '" .. tostring(model) .. "'; paid call blocked.",
    }
  end

  local est_prompt = opts.prompt_tokens
  if est_prompt == nil then
    if opts.prompt ~= nil or opts.system ~= nil then
      est_prompt = M.estimate_prompt_tokens(opts.prompt, opts.system)
    end
  end
  local est_output = opts.max_output_tokens
  if not is_finite_nonneg(est_prompt) or not is_finite_pos(est_output) then
    return {
      allowed = false,
      status = "unknown_estimate",
      reason = "invalid_token_estimate",
      message = "Invalid or missing token estimate; paid call blocked.",
    }
  end

  local reserved_usd, _, _, cerr = M.calculate_cost(model, est_prompt, est_output)
  if cerr or not is_finite_nonneg(reserved_usd) then
    return {
      allowed = false,
      status = "unknown_estimate",
      reason = cerr or "invalid_cost_estimate",
      message = "Unable to compute conservative cost estimate; paid call blocked.",
    }
  end

  -- Support explicit minimum reservation override ONLY if valid positive finite (useful for exact tests).
  if opts.min_reserved_usd ~= nil then
    if not is_finite_nonneg(opts.min_reserved_usd) then
      return {
        allowed = false,
        status = "unknown_estimate",
        reason = "invalid_min_reserved",
        message = "Invalid minimum reservation amount; paid call blocked.",
      }
    end
    if opts.min_reserved_usd > reserved_usd then
      reserved_usd = opts.min_reserved_usd
    end
  end

  local hard = tonumber(M.budget.hard_daily_usd) or 0.25
  local soft = tonumber(M.budget.soft_daily_usd) or 0.10
  if not is_finite_nonneg(hard) or not is_finite_nonneg(soft) then
    return {
      allowed = false,
      status = "unknown_estimate",
      reason = "invalid_budget_threshold",
      message = "Invalid daily budget threshold; paid call blocked.",
    }
  end

  local ok_lock, result = with_budget_lock(function()
    local st, ok_st, st_err = read_state_unlocked()
    if not ok_st or not st then
      return {
        allowed = false,
        status = "state_error",
        reason = st_err or "budget_state_corrupt",
        message = "Budget state unavailable (" .. tostring(st_err) .. "); paid call blocked.",
      }
    end

    local active_usd, retained_usd = sum_reservations(st.reservations)
    local committed_before = st.settled_usd + active_usd + retained_usd
    local committed_after = committed_before + reserved_usd

    if committed_before >= hard or committed_after > hard + 1e-12 then
      return {
        allowed = false,
        status = "hard_blocked",
        reason = "budget_blocked",
        committed_usd = committed_before,
        reserved_usd = reserved_usd,
        message = string.format(
          "Daily OpenRouter hard budget reached ($%.4f committed + $%.4f requested > $%.2f). Paid calls are blocked.",
          committed_before,
          reserved_usd,
          hard
        ),
      }
    end

    local res_id = opts.reservation_id or new_reservation_id()
    if st.reservations[res_id] then
      return {
        allowed = false,
        status = "duplicate_reservation",
        reason = "duplicate_reservation_id",
        message = "Duplicate budget reservation ID rejected.",
      }
    end

    local warn_msg = nil
    local status = "ok"
    if committed_after >= soft and not st.soft_warned then
      st.soft_warned = true
      status = "soft_warn"
      warn_msg = string.format(
        "Daily OpenRouter spend warning: $%.4f (soft limit $%.2f, hard block $%.2f)",
        committed_after,
        soft,
        hard
      )
    end

    st.reservations[res_id] = {
      id = res_id,
      date = st.date,
      model = get_base_model(model),
      operation = tostring(opts.operation or "AI Call"):sub(1, 64),
      reserved_usd = reserved_usd,
      prompt_tokens_est = est_prompt,
      output_tokens_est = est_output,
      ts = os.time(),
      status = "reserved",
    }

    local ok_w, w_err = write_state_unlocked(st)
    if not ok_w then
      return {
        allowed = false,
        status = "state_error",
        reason = w_err or "budget_write_failed",
        message = "Failed to persist budget reservation (" .. tostring(w_err) .. "); paid call blocked.",
      }
    end

    return {
      allowed = true,
      status = status,
      reservation_id = res_id,
      reserved_usd = reserved_usd,
      committed_usd = committed_after,
      message = warn_msg,
    }
  end)

  if not ok_lock then
    return {
      allowed = false,
      status = "lock_error",
      reason = tostring(result),
      message = "Failed to acquire shared budget lock (" .. tostring(result) .. "); paid call blocked.",
    }
  end

  if result and result.status == "soft_warn" and result.message then
    pcall(vim.notify, result.message, vim.log.levels.WARN, { title = "AI Budget" })
  end

  return result
end

--- Reconcile a reservation EXACTLY ONCE after the request finishes.
--- When usage is clear/valid: settles actual cost and releases the reservation.
--- When usage is unclear/missing/malformed: retains the reservation (status = "retained")
--- so spend remains conservatively accounted for.
--- Returns: ok (boolean), info (table)
function M.reconcile(reservation_id, actual_usage, opts)
  opts = opts or {}
  if type(reservation_id) ~= "string" or reservation_id == "" then
    return false, { status = "invalid_id" }
  end

  local ok_lock, info = with_budget_lock(function()
    local st, ok_st, st_err = read_state_unlocked()
    if not ok_st or not st then
      return { ok = false, status = "state_error", reason = st_err }
    end

    local res = st.reservations[reservation_id]
    if not res then
      -- Already reconciled or released (or from a prior day): idempotent no-op.
      return { ok = false, status = "already_settled", reservation_id = reservation_id }
    end
    if res.status == "retained" then
      -- Already marked retained once; do not double-count or silently downgrade.
      return { ok = false, status = "already_retained", reservation_id = reservation_id, reserved_usd = res.reserved_usd }
    end

    -- Determine whether actual usage is clear and trustworthy.
    local actual_cost = nil
    local p_tok = 0
    local o_tok = 0
    local t_tok = 0
    local usage_clear = false

    if type(actual_usage) == "table" then
      if is_finite_nonneg(actual_usage.cost) then
        actual_cost = actual_usage.cost
        p_tok = is_finite_nonneg(actual_usage.prompt_tokens) and actual_usage.prompt_tokens or 0
        o_tok = is_finite_nonneg(actual_usage.output_tokens) and actual_usage.output_tokens or 0
        t_tok = is_finite_nonneg(actual_usage.total_tokens) and actual_usage.total_tokens or (p_tok + o_tok)
        usage_clear = true
      elseif is_finite_nonneg(actual_usage.prompt_tokens) and is_finite_nonneg(actual_usage.output_tokens) then
        local c, _, _, cerr = M.calculate_cost(res.model, actual_usage.prompt_tokens, actual_usage.output_tokens)
        if not cerr and is_finite_nonneg(c) then
          actual_cost = c
          p_tok = actual_usage.prompt_tokens
          o_tok = actual_usage.output_tokens
          t_tok = is_finite_nonneg(actual_usage.total_tokens) and actual_usage.total_tokens or (p_tok + o_tok)
          usage_clear = true
        end
      end
    end

    if usage_clear then
      st.reservations[reservation_id] = nil
      st.settled_usd = st.settled_usd + actual_cost
      local ok_w, w_err = write_state_unlocked(st)
      if not ok_w then
        return { ok = false, status = "state_error", reason = w_err }
      end
      return {
        ok = true,
        status = "reconciled",
        reservation_id = reservation_id,
        model = res.model,
        operation = opts.operation or res.operation,
        reserved_usd = res.reserved_usd,
        actual_usd = actual_cost,
        prompt_tokens = p_tok,
        output_tokens = o_tok,
        total_tokens = t_tok,
        committed_usd = st.settled_usd + (function()
          local a, r = sum_reservations(st.reservations)
          return a + r
        end)(),
      }
    else
      -- Usage unclear: retain full conservative reservation!
      res.status = "retained"
      res.retained_reason = tostring(opts.reason or "unclear_usage"):sub(1, 64)
      res.retained_ts = os.time()
      local ok_w, w_err = write_state_unlocked(st)
      if not ok_w then
        return { ok = false, status = "state_error", reason = w_err }
      end
      return {
        ok = true,
        status = "retained",
        reservation_id = reservation_id,
        model = res.model,
        operation = opts.operation or res.operation,
        reserved_usd = res.reserved_usd,
        actual_usd = nil,
      }
    end
  end)

  if not ok_lock then
    return false, { status = "lock_error", reason = tostring(info) }
  end

  if info and info.ok and info.status == "reconciled" then
    M.update_stats(info.model, info.total_tokens or 0, info.actual_usd or 0)
    if opts.track_costs ~= false then
      M.log_usage({
        model = info.model,
        prompt_tokens = info.prompt_tokens or 0,
        output_tokens = info.output_tokens or 0,
        total_tokens = info.total_tokens or 0,
        cost = info.actual_usd or 0,
        operation = info.operation or "AI Call",
      })
    end
  end

  return (info and info.ok) == true, info
end

--- Release an unused reservation when the request NEVER left the client (e.g., synchronous error pre-send).
function M.release(reservation_id, reason)
  if type(reservation_id) ~= "string" or reservation_id == "" then
    return false, "invalid_id"
  end
  local ok_lock, info = with_budget_lock(function()
    local st, ok_st, st_err = read_state_unlocked()
    if not ok_st or not st then
      return { ok = false, status = "state_error", reason = st_err }
    end
    local res = st.reservations[reservation_id]
    if not res then
      return { ok = false, status = "not_found" }
    end
    if res.status == "retained" then
      return { ok = false, status = "already_retained" }
    end
    st.reservations[reservation_id] = nil
    local ok_w, w_err = write_state_unlocked(st)
    if not ok_w then
      return { ok = false, status = "state_error", reason = w_err }
    end
    return { ok = true, status = "released", reason = reason }
  end)
  if not ok_lock then
    return false, tostring(info)
  end
  return (info and info.ok) == true, info and info.status
end

function M.log_usage(data)
  ensure_data_dir()
  local entry = string.format(
    "[%s] %s | %s | in: %d | out: %d | total: %d | $%.6f\n",
    os.date("%Y-%m-%d %H:%M:%S"),
    data.operation or "unknown",
    data.model or "?",
    data.prompt_tokens or 0,
    data.output_tokens or 0,
    data.total_tokens or 0,
    data.cost or 0
  )
  local file = io.open(log_path(), "a")
  if file then
    file:write(entry)
    file:close()
  end
end

function M.update_stats(model, tokens, cost)
  local c = is_finite_nonneg(cost) and cost or 0
  local tok = is_finite_nonneg(tokens) and tokens or 0
  model = model or "?"
  M.session_stats.total_calls = M.session_stats.total_calls + 1
  M.session_stats.total_tokens = M.session_stats.total_tokens + tok
  M.session_stats.total_cost = M.session_stats.total_cost + c

  if not M.session_stats.by_model[model] then
    M.session_stats.by_model[model] = { calls = 0, tokens = 0, cost = 0 }
  end
  local stats = M.session_stats.by_model[model]
  stats.calls = stats.calls + 1
  stats.tokens = stats.tokens + tok
  stats.cost = stats.cost + c
end

function M.show_stats()
  local bs = M.get_budget_state()
  local committed = bs and bs.committed_usd or M.get_daily_spend()
  local settled = bs and bs.settled_usd or committed
  local reserved = bs and (bs.reserved_usd + bs.retained_usd) or 0
  local lines = {
    "=== AI Usage (session & today) ===",
    "",
    string.format(
      "Session: %d calls | %d tokens | $%.4f",
      M.session_stats.total_calls,
      M.session_stats.total_tokens,
      M.session_stats.total_cost
    ),
    string.format(
      "Today:   $%.4f committed ($%.4f settled + $%.4f reserved/retained) | soft $%.2f / hard $%.2f",
      committed,
      settled,
      reserved,
      M.budget.soft_daily_usd,
      M.budget.hard_daily_usd
    ),
    "",
    "By Model:",
  }
  for model, stats in pairs(M.session_stats.by_model) do
    table.insert(lines, string.format("  %s: %d calls | %d tok | $%.4f", model, stats.calls, stats.tokens, stats.cost))
  end
  table.insert(lines, "")
  table.insert(lines, "Log: " .. log_path())
  vim.notify(table.concat(lines, "\n"), vim.log.levels.INFO, { title = "AI Stats" })
end

function M.reset_stats()
  M.session_stats = { total_calls = 0, total_tokens = 0, total_cost = 0, by_model = {} }
  vim.notify("Session statistics reset", vim.log.levels.INFO)
end

function M.view_log()
  vim.cmd("split " .. vim.fn.fnameescape(log_path()))
end

return M