-- ============================================================================
-- CENTRAL AI CONFIGURATION (v4 P02 policy-gated + P17 hardened transport)
-- Single source of truth for all AI calls in Neovim.
-- Enforces:
--   * coach/policy.lua origin, study-mode, destination, header, and plane-mode isolation.
--   * Loopback overrides force AI_LOCAL_MODEL for every tier (micro, flash, deep),
--     strip all bearer credentials, disable redirects, and never bill or fall back to cloud.
--   * Bounded requests (input chars, max_tokens, response bytes, SSE buffer/line bytes,
--     timeout deadline timer, max concurrent requests).
--   * Shared serialized paid admission via utils/ai-tracker.lua (reserve before send,
--     reconcile once, retain reservation when usage is unclear; release only if unsent).
--   * Exact-once spinner release via utils/ai-spinner.lua tokens.
--   * Robust SSE split-frame handling, strict malformed-response errors, and zero leaked
--     pending requests on cancel, error, disconnect, timeout, or overlapping calls.
--   * Neovim 0.10.4 API floor only (vim.uv, vim.json, vim.schedule_wrap).
-- ============================================================================

local M = {}

local policy = require("coach.policy")

local DEFAULT_CLOUD_BASE = "https://openrouter.ai/api/v1"

local internal = {
  last_synced_base = nil,
  api_base_override = nil,
  req_seq = 0,
  active_requests = {}, -- [req_id] = { id, origin, cancel }
  last_local_status = "unknown", -- "unknown" | "available" | "disconnected"
  last_error = nil,
}

-- Model presets. Change slugs here to swap ALL AI calls.
-- Keep preset keys (micro / flash / deep / local) stable for coach/policy.lua and ledger validation.
M.models = {
  micro = "openai/gpt-oss-20b", -- cheapest: tiny deterministic ops (commit msgs, docstrings)
  flash = "deepseek/deepseek-v4.1-flash-1214", -- default fast/coding tier
  deep = "deepseek/deepseek-v4-pro", -- reasoning tier: large/complex inputs or explicit escalation
}
M.default_model = "flash"

-- Deterministic automatic tier selection thresholds (pure Lua, zero network/timers).
--   Tier  | Condition
--   ------+----------------------------------------------------------------------
--   local | Always forced when api_base resolves to a loopback endpoint.
--   micro | Tiny deterministic ops ("Commit Message", "Docstring") with
--         | total_chars <= micro_max_chars (~1k est. tokens).
--   deep  | Large inputs (total_chars > deep_min_chars, ~3k+ est. tokens),
--         | explicitly reasoning-class ops ("Deep", "Coach ... L4/L5"), or
--         | Explain/Fix/Review ops with long/complex inputs (>= reasoning_deep_min_chars
--         | or existing code + fix/rewrite instruction >= reasoning_code_min_chars).
--   flash | Default fast/coding tier for all other modest requests.
M.tier_policy = {
  chars_per_token = 4,
  micro_max_chars = 4000,
  deep_min_chars = 12000,
  reasoning_deep_min_chars = 6000,
  reasoning_code_min_chars = 3500,
  micro_operations = {
    ["commit message"] = true,
    ["docstring"] = true,
  },
  explicit_deep_operations = {
    ["deep"] = true,
    ["coach l4"] = true,
    ["coach l5"] = true,
    ["coach l4-l5"] = true,
  },
  reasoning_operations = {
    ["explain"] = true,
    ["explain/fix"] = true,
    ["fix"] = true,
    ["review"] = true,
    ["mentor review"] = true,
  },
}

-- General & bounded request parameters
M.max_tokens = 4096
M.max_output_tokens = 8192
M.max_input_chars = 200000
M.max_response_bytes = 4 * 1024 * 1024 -- 4 MiB
M.max_sse_buffer_bytes = 512 * 1024 -- 512 KiB
M.max_sse_line_bytes = 256 * 1024 -- 256 KiB
M.temperature = 0.7
M.timeout = 60000 -- milliseconds
M.max_timeout = 120000 -- milliseconds
M.max_concurrent_requests = 8

-- Cost Tracking (log & reservation state owned by utils/ai-tracker.lua)
M.track_costs = true

local function is_finite_number(n)
  return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

local function is_finite_nonneg(n)
  return is_finite_number(n) and n >= 0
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

local function json_encode(tbl)
  if vim and vim.json and vim.json.encode then
    return pcall(vim.json.encode, tbl)
  end
  if vim and vim.fn and vim.fn.json_encode then
    return pcall(vim.fn.json_encode, tbl)
  end
  return false, "no json encoder"
end

local function count_active_requests()
  local n = 0
  for _ in pairs(internal.active_requests) do
    n = n + 1
  end
  return n
end

local function effective_api_base(opts)
  if opts and type(opts.api_base) == "string" and opts.api_base ~= "" then
    return (opts.api_base:gsub("/+$", ""))
  end
  if internal.api_base_override then
    return internal.api_base_override
  end
  -- Respect explicit direct assignment to M.api_base when different from last synced value.
  if type(M.api_base) == "string" and M.api_base ~= "" and M.api_base ~= internal.last_synced_base then
    return (M.api_base:gsub("/+$", ""))
  end
  local env_base = policy.get_setting("AI_API_BASE") or DEFAULT_CLOUD_BASE
  return (env_base:gsub("/+$", ""))
end

local function redact_error_message(msg)
  local s = tostring(msg or "AI request failed")
  local key = policy.get_setting("OPENROUTER_API_KEY")
  if key and key ~= "" then
    s = s:gsub(vim.pesc(key), "[REDACTED]")
  end
  local tok = policy.get_setting("COACH_TUTOR_TOKEN")
  if tok and tok ~= "" then
    s = s:gsub(vim.pesc(tok), "[REDACTED]")
  end
  return s
end

--- Refresh public config fields from isolated policy settings (shell wins over secrets.env).
function M.refresh_config(opts)
  if opts and opts.reload_settings then
    policy.reload_settings()
  else
    policy.load_settings()
  end

  M.openrouter_key = policy.get_setting("OPENROUTER_API_KEY")
  local base = internal.api_base_override or ((policy.get_setting("AI_API_BASE") or DEFAULT_CLOUD_BASE):gsub("/+$", ""))
  M.api_base = base
  internal.last_synced_base = base

  local dest = policy.classify_ai_destination(base, "/chat/completions")
  M.local_mode = dest.kind == "loopback"
  if M.local_mode then
    M.models["local"] = policy.get_setting("AI_LOCAL_MODEL") or "local"
    M.default_model = "local"
  else
    M.models["local"] = nil
    M.default_model = "flash"
  end
end

function M.set_api_base(url)
  if url == nil or url == "" then
    internal.api_base_override = nil
  else
    internal.api_base_override = (tostring(url):gsub("/+$", ""))
  end
  internal.last_local_status = "unknown"
  internal.last_error = nil
  M.refresh_config()
end

function M.active_count()
  return count_active_requests()
end

--- Report current AI provider, effective model, plane-mode status, and cached availability.
--- Never performs network probes.
function M.get_provider_info(opts)
  opts = opts or {}
  policy.load_settings()
  local base = effective_api_base(opts)
  local dest = policy.classify_ai_destination(base, "/chat/completions")
  local plane = policy.is_plane_mode()
  local has_cloud_key = (policy.get_setting("OPENROUTER_API_KEY") or "") ~= ""

  local availability = "configured"
  if not dest.allowed then
    availability = "untrusted"
  elseif plane and dest.kind ~= "loopback" then
    availability = "blocked_plane_mode"
  elseif dest.kind == "openrouter_cloud" and not has_cloud_key then
    availability = "missing_key"
  elseif dest.kind == "loopback" and internal.last_local_status == "disconnected" then
    availability = "disconnected"
  elseif dest.kind == "loopback" and internal.last_local_status == "available" then
    availability = "available"
  end

  return {
    provider = dest.kind,
    base = base,
    url = dest.url,
    plane_mode = plane,
    local_mode = dest.kind == "loopback",
    bill_paid = dest.bill_paid == true,
    effective_model = M.resolve_model(opts.model, { api_base = base }),
    allowed_in_plane = dest.kind == "loopback",
    has_cloud_key = has_cloud_key,
    availability = availability,
    last_local_status = internal.last_local_status,
    last_error = internal.last_error,
    active_requests = count_active_requests(),
  }
end

M.refresh_config()

-- ============================================================================
-- AUTOMATIC TIER SELECTION & MODEL RESOLUTION
-- ============================================================================

local PRESET_TIERS = {
  micro = true,
  flash = true,
  deep = true,
  ["local"] = true,
}

local function is_loopback_opts(opts)
  if opts and opts.force_local_model then
    return true
  end
  local base = effective_api_base(opts)
  local dest = policy.classify_ai_destination(base, "/chat/completions")
  return dest.force_local_model == true
end

local function normalize_operation(op)
  if type(op) ~= "string" then
    return ""
  end
  return (op:lower():gsub("^%s+", ""):gsub("%s+$", ""))
end

local function has_code_and_rewrite(prompt, context, op)
  local p = type(prompt) == "string" and prompt or ""
  local c = type(context) == "string" and context or ""
  local has_code = (c ~= "") or (p:find("```", 1, true) ~= nil)
  if not has_code then
    local nl = 0
    for _ in p:gmatch("\n") do
      nl = nl + 1
      if nl >= 6 then
        has_code = true
        break
      end
    end
  end
  if not has_code then
    return false
  end
  local low = p:lower()
  if
    op:find("fix", 1, true)
    or op:find("refactor", 1, true)
    or op:find("review", 1, true)
    or low:find("fix", 1, true)
    or low:find("rewrite", 1, true)
    or low:find("refactor", 1, true)
    or low:find("error:", 1, true)
    or low:find("root cause", 1, true)
    or low:find("diagnosis", 1, true)
  then
    return true
  end
  return false
end

--- Deterministic automatic tier selection over input size, operation kind, and complexity.
--- Pure Lua: zero network, zero timers.
function M.pick_tier(opts)
  opts = opts or {}
  if is_loopback_opts(opts) then
    return "local"
  end

  if type(opts.model) == "string" and opts.model ~= "" and opts.model ~= "auto" then
    if PRESET_TIERS[opts.model] then
      return opts.model
    end
  end

  local tp = M.tier_policy
  local prompt = type(opts.prompt) == "string" and opts.prompt or ""
  local system = type(opts.system) == "string" and opts.system or ""
  local context = type(opts.context) == "string" and opts.context or ""
  local total_chars = #prompt + #system + #context

  if total_chars > tp.deep_min_chars then
    return "deep"
  end

  local op = normalize_operation(opts.operation)

  if tp.micro_operations[op] then
    if total_chars <= tp.micro_max_chars then
      return "micro"
    end
    return "flash"
  end

  if tp.explicit_deep_operations[op] or op:match("^coach%s+.*l[45]$") or op:match("^coach%s+l[45]") then
    return "deep"
  end

  if tp.reasoning_operations[op] then
    if total_chars >= tp.reasoning_deep_min_chars then
      return "deep"
    end
    if total_chars >= tp.reasoning_code_min_chars and has_code_and_rewrite(prompt, context, op) then
      return "deep"
    end
    return "flash"
  end

  if total_chars >= tp.reasoning_deep_min_chars and has_code_and_rewrite(prompt, context, op) then
    return "deep"
  end

  return "flash"
end

--- Resolve an explicit tier or nil/"auto" into a tier key ("micro"|"flash"|"deep"|"local")
--- or pass through a custom model slug unchanged (loopback always forces "local").
function M.resolve_tier(model_or_nil, opts)
  opts = opts or {}
  if is_loopback_opts(opts) then
    return "local"
  end
  if model_or_nil == nil or model_or_nil == "" or model_or_nil == "auto" then
    return M.pick_tier({
      prompt = opts.prompt,
      system = opts.system,
      context = opts.context,
      operation = opts.operation,
      api_base = opts.api_base,
      force_local_model = opts.force_local_model,
    })
  end
  return model_or_nil
end

function M.resolve_model(model, opts)
  if opts and opts.force_local_model then
    return policy.get_setting("AI_LOCAL_MODEL") or "local"
  end
  local base = effective_api_base(opts)
  local dest = policy.classify_ai_destination(base, "/chat/completions")
  if dest.force_local_model then
    return policy.get_setting("AI_LOCAL_MODEL") or "local"
  end
  local resolved = model
  if resolved == nil or resolved == "" or resolved == "auto" then
    if opts and (opts.prompt ~= nil or opts.system ~= nil or opts.context ~= nil or opts.operation ~= nil) then
      resolved = M.pick_tier(opts)
    else
      resolved = M.default_model
    end
  end
  if M.models[resolved] then
    return M.models[resolved]
  end
  return resolved
end

-- ============================================================================
-- REQUEST VALIDATION, USAGE, TIMERS, & FINALIZATION
-- ============================================================================

local function validate_request_bounds(opts)
  if type(opts.prompt) ~= "string" then
    return nil, "prompt_required", "Prompt must be a string"
  end
  if opts.system ~= nil and type(opts.system) ~= "string" then
    return nil, "invalid_system", "System prompt must be a string"
  end
  local total_chars = #opts.prompt + (opts.system and #opts.system or 0)
  if total_chars > M.max_input_chars then
    return nil, "request_too_large", string.format("Prompt exceeds max_input_chars (%d > %d)", total_chars, M.max_input_chars)
  end

  local max_tokens = opts.max_tokens
  if max_tokens == nil then
    max_tokens = M.max_tokens
  end
  if not is_finite_number(max_tokens) or max_tokens <= 0 or max_tokens > M.max_output_tokens then
    return nil, "invalid_max_tokens", string.format("max_tokens must be in (0, %d]", M.max_output_tokens)
  end
  max_tokens = math.floor(max_tokens)
  if max_tokens < 1 then
    return nil, "invalid_max_tokens", "max_tokens must be >= 1"
  end

  local temperature = opts.temperature
  if temperature == nil then
    temperature = M.temperature
  end
  if not is_finite_number(temperature) or temperature < 0 or temperature > 2 then
    return nil, "invalid_temperature", "temperature must be in [0, 2]"
  end

  local timeout_ms = opts.timeout
  if timeout_ms == nil then
    timeout_ms = M.timeout
  end
  if not is_finite_number(timeout_ms) or timeout_ms <= 0 then
    return nil, "invalid_timeout", "timeout must be a positive finite number"
  end
  timeout_ms = math.min(math.floor(timeout_ms), M.max_timeout)

  if count_active_requests() >= M.max_concurrent_requests then
    return nil, "too_many_requests", string.format("Maximum concurrent AI requests reached (%d)", M.max_concurrent_requests)
  end

  return {
    max_tokens = max_tokens,
    temperature = temperature,
    timeout_ms = timeout_ms,
  }, nil, nil
end

--- Validate API-returned usage table strictly. Returns normalized table or nil if unclear/malformed.
local function parse_usage(raw_usage)
  if type(raw_usage) ~= "table" then
    return nil
  end
  local cost = raw_usage.cost
  local has_cost = is_finite_nonneg(cost)
  local pt = raw_usage.prompt_tokens
  local ot = raw_usage.completion_tokens
  if ot == nil then
    ot = raw_usage.output_tokens
  end
  local tt = raw_usage.total_tokens

  local has_tokens = is_finite_nonneg(pt) and is_finite_nonneg(ot)
  if not has_cost and not has_tokens then
    return nil
  end

  local out = {
    prompt_tokens = has_tokens and pt or (is_finite_nonneg(pt) and pt or 0),
    output_tokens = has_tokens and ot or (is_finite_nonneg(ot) and ot or 0),
    total_tokens = is_finite_nonneg(tt) and tt or ((is_finite_nonneg(pt) and pt or 0) + (is_finite_nonneg(ot) and ot or 0)),
    cost = has_cost and cost or nil,
  }
  return out
end

local function shutdown_job(job)
  if type(job) ~= "table" then
    return
  end
  pcall(function()
    if type(job.shutdown) == "function" then
      job:shutdown(0, 15)
    elseif type(job.kill) == "function" then
      job:kill(15)
    end
  end)
end

local function stop_timer(t)
  if not t then
    return
  end
  pcall(function()
    if type(t.is_closing) ~= "function" or not t:is_closing() then
      t:stop()
      t:close()
    end
  end)
end

local function start_deadline_timer(timeout_ms, on_timeout)
  if not (vim and vim.uv and vim.uv.new_timer) then
    return nil
  end
  local t = vim.uv.new_timer()
  if not t then
    return nil
  end
  t:start(timeout_ms, 0, vim.schedule_wrap(on_timeout))
  return t
end

local function verify_inflight_origin(auth, opts)
  if type(auth) ~= "table" or type(auth.origin) ~= "table" then
    return false, "missing_origin"
  end
  local ok_orig, oerr = policy.verify_origin(auth.origin, { check_tick = opts and opts.check_tick })
  if not ok_orig then
    return false, oerr or "origin_drift"
  end
  if auth.origin.root_class ~= "personal" then
    return false, "denied_origin:" .. tostring(auth.origin.root_class or "unknown")
  end
  if auth.origin.mode == "study" then
    return false, "denied_study_mode"
  end
  return true, nil
end

--- Create an exact-once request finalizer shared by SSE and JSON transports.
local function create_finalizer(opts, model, auth, req_id, spinner_token, reservation_id)
  local finished = false
  local job = nil
  local timer = nil

  local function finalize(data, err_msg, usage, reason_opts)
    if finished then
      return false
    end
    finished = true
    reason_opts = reason_opts or {}

    stop_timer(timer)
    timer = nil
    internal.active_requests[req_id] = nil

    if err_msg then
      shutdown_job(job)
    end
    job = nil

    -- Track local loopback availability accurately without network probing.
    if auth.dest and auth.dest.kind == "loopback" then
      if err_msg then
        local e = tostring(err_msg)
        if not e:find("AI request cancelled:", 1, true) then
          internal.last_local_status = "disconnected"
          internal.last_error = redact_error_message(e):sub(1, 200)
        end
      else
        internal.last_local_status = "available"
        internal.last_error = nil
      end
    end

    -- Reconcile paid budget reservation ONCE; retain when usage is unclear/error/cancelled after send.
    local final_usage = usage
    if auth.bill_paid and reservation_id then
      local tracker = require("utils.ai-tracker")
      if reason_opts.before_send then
        tracker.release(reservation_id, reason_opts.reason or "before_send")
      else
        local clear_usage = (not err_msg) and final_usage or nil
        local _, info = tracker.reconcile(reservation_id, clear_usage, {
          operation = opts.operation or "AI Call",
          track_costs = M.track_costs,
          reason = reason_opts.reason or (err_msg and "request_failed" or "unclear_usage"),
        })
        if not err_msg and info and type(info) == "table" then
          if final_usage == nil then
            final_usage = {}
          end
          if info.status == "reconciled" and info.actual_usd ~= nil then
            final_usage.cost = info.actual_usd
          elseif info.status == "retained" then
            final_usage.cost_retained = info.reserved_usd
          end
          if opts.show_notification ~= false and info.status == "reconciled" then
            vim.notify(
              string.format(
                "%s | $%.5f | %d tok | session $%.4f (%d calls)",
                opts.operation or "AI",
                info.actual_usd or 0,
                info.total_tokens or 0,
                tracker.session_stats.total_cost,
                tracker.session_stats.total_calls
              ),
              vim.log.levels.INFO,
              { title = "AI", timeout = 2000 }
            )
          end
        end
      end
    elseif final_usage then
      final_usage.cost = 0
    end

    -- Release THIS request's spinner token exactly once.
    require("utils.ai-spinner").stop(spinner_token)

    local callback = opts.callback
    if callback then
      if err_msg then
        callback(nil, redact_error_message(err_msg), nil)
      else
        callback(data, nil, final_usage or { cost = 0 })
      end
    end
    return true
  end

  return {
    is_finished = function()
      return finished
    end,
    set_job = function(j)
      job = j
      if finished and j then
        shutdown_job(j)
      end
    end,
    set_timer = function(t)
      timer = t
      if finished and t then
        stop_timer(t)
      end
    end,
    finish_ok = function(data, usage)
      return finalize(data, nil, usage, {})
    end,
    finish_error = function(msg, reason_opts)
      return finalize(nil, msg, nil, reason_opts)
    end,
  }
end

function M.cancel_all(reason)
  local list = {}
  for _, entry in pairs(internal.active_requests) do
    table.insert(list, entry)
  end
  for _, entry in ipairs(list) do
    if type(entry.cancel) == "function" then
      pcall(entry.cancel, reason or "cancelled")
    end
  end
end

function M.cancel_for_root(canonical_root, reason)
  if type(canonical_root) ~= "string" or canonical_root == "" then
    return M.cancel_all(reason)
  end
  local list = {}
  for _, entry in pairs(internal.active_requests) do
    if entry.origin and entry.origin.canonical_root == canonical_root then
      table.insert(list, entry)
    end
  end
  for _, entry in ipairs(list) do
    if type(entry.cancel) == "function" then
      pcall(entry.cancel, reason or "cancelled")
    end
  end
end

-- ============================================================================
-- STREAMING CALL (SSE)
-- ============================================================================

local function is_complete_bare_sse_line(s)
  local line = s:gsub("\r$", "")
  if line == "" then
    return true
  end
  if line:sub(1, 1) == ":" then
    return true
  end
  if line:sub(1, 6) == "event:" or line:sub(1, 3) == "id:" or line:sub(1, 6) == "retry:" then
    return true
  end
  if line:sub(1, 5) == "data:" then
    local payload = line:sub(6)
    if payload:sub(1, 1) == " " then
      payload = payload:sub(2)
    end
    if payload == "[DONE]" then
      return true
    end
    local ok, data = json_decode(payload)
    return ok and type(data) == "table"
  end
  return false
end

local function call_openrouter_stream(opts, model, auth, bounds, reservation_id)
  local curl = require("plenary.curl")
  local chunks = {}
  local reasoning_chunks = {}
  local sse_buffer = ""
  local total_output_bytes = 0
  local usage_raw = nil
  local usage_invalid = false
  local saw_done = false

  internal.req_seq = internal.req_seq + 1
  local req_id = internal.req_seq
  local spinner_token = require("utils.ai-spinner").start()
  local fin = create_finalizer(opts, model, auth, req_id, spinner_token, reservation_id)

  local on_delta = opts.on_delta

  local messages = {}
  if opts.system then
    table.insert(messages, { role = "system", content = opts.system })
  end
  table.insert(messages, { role = "user", content = opts.prompt })

  local body = {
    model = model,
    messages = messages,
    max_tokens = bounds.max_tokens,
    temperature = bounds.temperature,
    stream = true,
    stream_options = { include_usage = true },
  }

  local ok_enc, encoded_body = json_encode(body)
  if not ok_enc then
    fin.finish_error("Failed to encode AI request body", { before_send = true, reason = "encode_failed" })
    return nil
  end

  local function clear_buffers()
    chunks = {}
    reasoning_chunks = {}
    sse_buffer = ""
  end

  local function fail(msg, reason_opts)
    clear_buffers()
    fin.finish_error(msg, reason_opts)
  end

  local function cancel(reason)
    fail("AI request cancelled: " .. tostring(reason or "cancelled"), { reason = tostring(reason or "cancelled") })
  end

  internal.active_requests[req_id] = {
    id = req_id,
    origin = auth.origin,
    cancel = cancel,
  }

  local function process_sse_line(raw_line)
    local line = raw_line:gsub("\r$", "")
    if #line > M.max_sse_line_bytes then
      fail("SSE line exceeded size limit", { reason = "sse_line_limit" })
      return false
    end
    if line == "" or line:sub(1, 1) == ":" then
      return true
    end
    if line:sub(1, 6) == "event:" or line:sub(1, 3) == "id:" or line:sub(1, 6) == "retry:" then
      return true
    end
    if line:sub(1, 5) ~= "data:" then
      fail("Malformed SSE response line", { reason = "malformed_sse" })
      return false
    end
    local payload = line:sub(6)
    if payload:sub(1, 1) == " " then
      payload = payload:sub(2)
    end
    if payload == "[DONE]" then
      saw_done = true
      return true
    end

    local ok_dec, data = json_decode(payload)
    if not ok_dec or type(data) ~= "table" then
      fail("Malformed SSE response JSON", { reason = "malformed_sse" })
      return false
    end
    if data.error then
      local emsg = type(data.error) == "table" and (data.error.message or "AI stream error") or tostring(data.error)
      fail(emsg, { reason = "stream_error" })
      return false
    end
    if data.usage ~= nil then
      if type(data.usage) == "table" then
        local parsed = parse_usage(data.usage)
        if parsed then
          usage_raw = data.usage
        else
          usage_invalid = true
        end
      else
        usage_invalid = true
      end
    end
    if data.choices ~= nil then
      if type(data.choices) ~= "table" then
        fail("Malformed SSE response choices", { reason = "malformed_sse" })
        return false
      end
      local choice = data.choices[1]
      if choice ~= nil then
        if type(choice) ~= "table" then
          fail("Malformed SSE response choice", { reason = "malformed_sse" })
          return false
        end
        local delta = choice.delta
        if delta ~= nil then
          if type(delta) ~= "table" then
            fail("Malformed SSE response delta", { reason = "malformed_sse" })
            return false
          end
          if type(delta.reasoning) == "string" and delta.reasoning ~= "" then
            local ok_r, r_err = verify_inflight_origin(auth, opts)
            if not ok_r then
              cancel(r_err)
              return false
            end
            total_output_bytes = total_output_bytes + #delta.reasoning
            if total_output_bytes > M.max_response_bytes then
              fail("AI response exceeded size limit", { reason = "response_too_large" })
              return false
            end
            table.insert(reasoning_chunks, delta.reasoning)
            if opts.on_reasoning then
              opts.on_reasoning(table.concat(reasoning_chunks))
            end
          end
          if type(delta.content) == "string" and delta.content ~= "" then
            local ok_c, c_err = verify_inflight_origin(auth, opts)
            if not ok_c then
              cancel(c_err)
              return false
            end
            total_output_bytes = total_output_bytes + #delta.content
            if total_output_bytes > M.max_response_bytes then
              fail("AI response exceeded size limit", { reason = "response_too_large" })
              return false
            end
            table.insert(chunks, delta.content)
            if on_delta then
              on_delta(delta.content, table.concat(chunks))
            end
          end
        end
      end
    end
    return true
  end

  local function feed_sse(lines)
    if type(lines) == "table" then
      local joined = table.concat(lines, "\n") .. "\n"
      sse_buffer = sse_buffer .. joined
    elseif type(lines) == "string" then
      if lines:find("\n", 1, true) or lines:find("\r", 1, true) then
        sse_buffer = sse_buffer .. lines
      elseif sse_buffer == "" and is_complete_bare_sse_line(lines) then
        process_sse_line(lines)
        return
      else
        sse_buffer = sse_buffer .. lines
        if #sse_buffer > M.max_sse_buffer_bytes then
          fail("SSE buffer exceeded size limit", { reason = "sse_buffer_limit" })
          return
        end
        if is_complete_bare_sse_line(sse_buffer) then
          local complete = sse_buffer
          sse_buffer = ""
          process_sse_line(complete)
        end
        return
      end
    else
      return
    end

    if #sse_buffer > M.max_sse_buffer_bytes then
      fail("SSE buffer exceeded size limit", { reason = "sse_buffer_limit" })
      return
    end

    while not fin.is_finished() do
      local nl = sse_buffer:find("\n", 1, true)
      if not nl then
        break
      end
      local line = sse_buffer:sub(1, nl - 1)
      sse_buffer = sse_buffer:sub(nl + 1)
      if not process_sse_line(line) then
        return
      end
    end

    if not fin.is_finished() and #sse_buffer > M.max_sse_buffer_bytes then
      fail("SSE buffer exceeded size limit", { reason = "sse_buffer_limit" })
    end
  end

  fin.set_timer(start_deadline_timer(bounds.timeout_ms, function()
    if not fin.is_finished() then
      fail("AI request timed out", { reason = "timeout" })
    end
  end))

  local ok_post, job_or_err = pcall(curl.post, auth.url, {
    body = encoded_body,
    headers = auth.headers,
    raw = { "--max-redirs", "0" },
    timeout = bounds.timeout_ms,
    on_error = vim.schedule_wrap(function(err)
      if fin.is_finished() then
        return
      end
      local msg = type(err) == "table" and (err.message or err.stderr) or tostring(err or "connection error")
      fail("AI connection error: " .. msg, { reason = "connection_error" })
    end),
    stream = vim.schedule_wrap(function(err, lines)
      if fin.is_finished() then
        return
      end
      if err then
        fail("AI stream error: " .. tostring(err), { reason = "stream_error" })
        return
      end
      if lines == nil then
        return
      end
      local ok_live, live_err = verify_inflight_origin(auth, opts)
      if not ok_live then
        cancel(live_err)
        return
      end
      feed_sse(lines)
    end),
    callback = vim.schedule_wrap(function(response)
      if fin.is_finished() then
        return
      end
      local ok_live, live_err = verify_inflight_origin(auth, opts)
      if not ok_live then
        cancel(live_err)
        return
      end
      if not response or response.status ~= 200 then
        fail(
          string.format("AI API error: %s", tostring(response and response.status or "no_response")),
          { reason = "http_error" }
        )
        return
      end

      -- Flush any remaining partial SSE tail at EOF; incomplete/invalid frame is an error.
      if sse_buffer ~= "" then
        local tail = sse_buffer
        sse_buffer = ""
        if not process_sse_line(tail) then
          return
        end
      end

      if fin.is_finished() then
        return
      end

      local text = table.concat(chunks)
      local parsed_usage = nil
      if not usage_invalid and usage_raw then
        parsed_usage = parse_usage(usage_raw)
      end

      clear_buffers()
      fin.finish_ok({ text = text, raw = usage_raw, done = saw_done }, parsed_usage)
    end),
  })

  if not ok_post then
    fail("AI transport error: " .. tostring(job_or_err), { before_send = true, reason = "transport_throw" })
    return nil
  end
  fin.set_job(job_or_err)

  return { id = req_id, origin = auth.origin, cancel = cancel }
end

-- ============================================================================
-- NON-STREAMING CALL (JSON)
-- ============================================================================

local function call_openrouter(opts, model, auth, bounds, reservation_id)
  internal.req_seq = internal.req_seq + 1
  local req_id = internal.req_seq
  local spinner_token = require("utils.ai-spinner").start()
  local fin = create_finalizer(opts, model, auth, req_id, spinner_token, reservation_id)

  local messages = {}
  if opts.system then
    table.insert(messages, { role = "system", content = opts.system })
  end
  table.insert(messages, { role = "user", content = opts.prompt })

  local body = {
    model = model,
    messages = messages,
    max_tokens = bounds.max_tokens,
    temperature = bounds.temperature,
  }

  if opts.response_format then
    body.response_format = opts.response_format
  end

  local ok_enc, encoded_body = json_encode(body)
  if not ok_enc then
    fin.finish_error("Failed to encode AI request body", { before_send = true, reason = "encode_failed" })
    return nil
  end

  local function cancel(reason)
    fin.finish_error("AI request cancelled: " .. tostring(reason or "cancelled"), { reason = tostring(reason or "cancelled") })
  end

  internal.active_requests[req_id] = {
    id = req_id,
    origin = auth.origin,
    cancel = cancel,
  }

  fin.set_timer(start_deadline_timer(bounds.timeout_ms, function()
    if not fin.is_finished() then
      fin.finish_error("AI request timed out", { reason = "timeout" })
    end
  end))

  local ok_post, job_or_err = pcall(require("plenary.curl").post, auth.url, {
    body = encoded_body,
    headers = auth.headers,
    raw = { "--max-redirs", "0" },
    timeout = bounds.timeout_ms,
    on_error = vim.schedule_wrap(function(err)
      if fin.is_finished() then
        return
      end
      local msg = type(err) == "table" and (err.message or err.stderr) or tostring(err or "connection error")
      fin.finish_error("AI connection error: " .. msg, { reason = "connection_error" })
    end),
    callback = vim.schedule_wrap(function(response)
      if fin.is_finished() then
        return
      end
      local ok_live, live_err = verify_inflight_origin(auth, opts)
      if not ok_live then
        cancel(live_err)
        return
      end
      if not response or response.status ~= 200 then
        fin.finish_error(
          string.format("AI API error: %s", tostring(response and response.status or "no_response")),
          { reason = "http_error" }
        )
        return
      end

      if type(response.body) ~= "string" then
        fin.finish_error("Malformed AI response body", { reason = "malformed_json" })
        return
      end
      if #response.body > M.max_response_bytes then
        fin.finish_error("AI response exceeded size limit", { reason = "response_too_large" })
        return
      end

      local ok_dec, data = json_decode(response.body)
      if not ok_dec or type(data) ~= "table" then
        fin.finish_error("Failed to parse AI response", { reason = "malformed_json" })
        return
      end

      if data.error then
        local emsg = type(data.error) == "table" and (data.error.message or "unknown") or tostring(data.error)
        fin.finish_error("AI error: " .. emsg, { reason = "api_error" })
        return
      end

      if
        type(data.choices) ~= "table"
        or type(data.choices[1]) ~= "table"
        or type(data.choices[1].message) ~= "table"
        or type(data.choices[1].message.content) ~= "string"
      then
        fin.finish_error("Malformed AI response: missing choices[1].message.content", { reason = "malformed_json" })
        return
      end

      local text = data.choices[1].message.content
      local usage = parse_usage(data.usage)
      fin.finish_ok({ text = text, raw = data }, usage)
    end),
  })

  if not ok_post then
    fin.finish_error("AI transport error: " .. tostring(job_or_err), { before_send = true, reason = "transport_throw" })
    return nil
  end
  fin.set_job(job_or_err)

  return { id = req_id, origin = auth.origin, cancel = cancel }
end

-- ============================================================================
-- UNIFIED AI CALL (POLICY-GATED, BOUNDED, RESERVED)
-- ============================================================================

function M.call_ai(opts)
  if not opts or type(opts.prompt) ~= "string" then
    if opts and opts.callback then
      opts.callback(nil, "Prompt is required", nil)
    end
    return nil, "prompt_required"
  end
  if not opts.callback then
    vim.notify("call_ai requires a callback function", vim.log.levels.ERROR)
    return nil, "callback_required"
  end

  local api_base = effective_api_base(opts)
  local resolved_tier = M.resolve_tier(opts.model, {
    api_base = api_base,
    prompt = opts.prompt,
    system = opts.system,
    context = opts.context,
    operation = opts.operation,
  })
  local auth = policy.authorize_ai_request({
    origin = opts.origin,
    bufnr = opts.bufnr,
    path = opts.path,
    project_root = opts.project_root,
    mode = opts.mode,
    check_tick = opts.check_tick,
    api_base = api_base,
    model = resolved_tier,
    endpoint_path = "/chat/completions",
  })

  if not auth.allowed then
    opts.callback(nil, "AI request blocked by policy: " .. policy.format_denial_reason(auth.reason), nil)
    return nil, auth.reason
  end

  local bounds, bound_err, bound_msg = validate_request_bounds(opts)
  if not bounds then
    opts.callback(nil, bound_msg or bound_err, nil)
    return nil, bound_err
  end

  local model = auth.force_local_model and auth.effective_model
    or M.resolve_model(resolved_tier, { api_base = api_base })

  local reservation_id = nil
  if auth.bill_paid then
    local tracker = require("utils.ai-tracker")
    local res = tracker.reserve({
      model = model,
      prompt = opts.prompt,
      system = opts.system,
      max_output_tokens = bounds.max_tokens,
      operation = opts.operation or "AI Call",
    })
    if not res or not res.allowed then
      opts.callback(nil, (res and res.message) or "AI budget admission blocked", nil)
      return nil, (res and res.reason) or "budget_blocked"
    end
    reservation_id = res.reservation_id
  end

  if opts.stream ~= false then
    return call_openrouter_stream(opts, model, auth, bounds, reservation_id), nil
  else
    return call_openrouter(opts, model, auth, bounds, reservation_id), nil
  end
end

-- ============================================================================
-- UTILITIES
-- ============================================================================

function M.show_stats()
  require("utils.ai-tracker").show_stats()
end

function M.reset_stats()
  require("utils.ai-tracker").reset_stats()
end

function M.view_log()
  require("utils.ai-tracker").view_log()
end

return M