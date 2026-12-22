-- utils/system1.lua
-- System 1 layer: local typed decisions via the optional CPU Laya HTTP server.
-- Gated by coach/policy.lua (v4 P02): denies unknown/employer/study/drifted origins,
-- restricts destination to approved loopback only, strips bearer headers, disables
-- redirects, and passes JSON bodies via stdin (never argv).
-- (Scheduled for removal in P03.)

local M = {}

local policy = require("coach.policy")

local DEFAULT_URL = "http://127.0.0.1:8720"
local HEALTH_TTL_SEC = 30
local HEALTH_TIMEOUT_MS = 1000
local DECIDE_TIMEOUT_MS = 1500

local state = {
  url = nil,
  healthy = nil, -- true | false | nil (unknown)
  checked_at = 0,
  last_error = nil,
  health_info = nil,
}

local function normalize_url(url)
  if not url or url == "" then
    return DEFAULT_URL
  end
  return (url:gsub("/+$", ""))
end

local function json_encode(tbl)
  if vim and vim.json and vim.json.encode then
    return pcall(vim.json.encode, tbl)
  end
  return pcall(vim.fn.json_encode, tbl)
end

local function json_decode(str)
  if not str or str == "" then
    return false, "empty body"
  end
  if vim and vim.json and vim.json.decode then
    return pcall(vim.json.decode, str)
  end
  return pcall(vim.fn.json_decode, str)
end

--- Async HTTP helper: prefers plenary.curl; falls back to async vim.system({"curl", ...})
--- passing request bodies via stdin (never argv) and disabling redirects.
local function http_request(method, url, opts, on_done)
  opts = opts or {}
  local timeout_ms = opts.timeout or DECIDE_TIMEOUT_MS

  local ok_curl, curl = pcall(require, "plenary.curl")
  if ok_curl and curl then
    local done = false
    local function finish(status, body, err)
      if done then
        return
      end
      done = true
      on_done(status, body, err)
    end

    local fn = (method == "POST") and curl.post or curl.get
    local req_opts = {
      timeout = timeout_ms,
      headers = opts.headers,
      body = opts.body,
      raw = { "--max-redirs", "0" },
      callback = vim.schedule_wrap(function(response)
        if not response then
          finish(nil, nil, "no response")
          return
        end
        finish(response.status, response.body or "", nil)
      end),
      on_error = vim.schedule_wrap(function(err)
        local msg = type(err) == "table" and (err.message or err.stderr) or tostring(err or "connection error")
        finish(nil, nil, msg)
      end),
    }

    local req_ok, req_err = pcall(fn, url, req_opts)
    if not req_ok then
      finish(nil, nil, tostring(req_err))
    end
    return
  end

  if not (vim and vim.system) then
    vim.schedule(function()
      on_done(nil, nil, "neither plenary.curl nor vim.system available")
    end)
    return
  end

  local marker = "\n__LAYA_HTTP_STATUS__:"
  local timeout_sec = string.format("%.3f", math.max(0.2, timeout_ms / 1000))
  local cmd = {
    "curl",
    "-sS",
    "--max-redirs",
    "0",
    "--max-time",
    timeout_sec,
    "--connect-timeout",
    timeout_sec,
    "-X",
    method,
    "-w",
    marker .. "%{http_code}",
  }
  if method == "POST" then
    table.insert(cmd, "-H")
    table.insert(cmd, "Content-Type: application/json")
  end
  local sys_opts = { text = true }
  if opts.body then
    table.insert(cmd, "--data-binary")
    table.insert(cmd, "@-")
    sys_opts.stdin = opts.body
  end
  table.insert(cmd, url)

  local ok_sys, sys_err = pcall(
    vim.system,
    cmd,
    sys_opts,
    vim.schedule_wrap(function(obj)
      if not obj or obj.code ~= 0 then
        local msg = (obj and obj.stderr and obj.stderr ~= "") and vim.trim(obj.stderr) or "curl failed"
        on_done(nil, nil, msg)
        return
      end
      local out = obj.stdout or ""
      local idx = out:find(marker, 1, true)
      if not idx then
        on_done(nil, out, "missing http status marker")
        return
      end
      local body = out:sub(1, idx - 1)
      local code = tonumber(out:sub(idx + #marker))
      on_done(code, body, nil)
    end)
  )
  if not ok_sys then
    vim.schedule(function()
      on_done(nil, nil, tostring(sys_err))
    end)
  end
end

-- ==================== PUBLIC CONFIG & CIRCUIT BREAKER ====================

function M.get_url()
  if state.url then
    return state.url
  end
  return normalize_url(policy.get_setting("COACH_LAYA_URL"))
end

function M.set_url(url)
  if url == nil or url == "" then
    state.url = nil
  else
    state.url = normalize_url(url)
  end
  M.invalidate()
end

function M.invalidate(err)
  state.healthy = false
  state.checked_at = os.time()
  state.last_error = err
end

function M.reset()
  state.healthy = nil
  state.checked_at = 0
  state.last_error = nil
  state.health_info = nil
end

function M.status()
  local age = state.checked_at > 0 and (os.time() - state.checked_at) or nil
  return {
    url = M.get_url(),
    healthy = state.healthy,
    checked_at = state.checked_at,
    age_sec = age,
    ttl_sec = HEALTH_TTL_SEC,
    last_error = state.last_error,
    health_info = state.health_info,
  }
end

local function health_probe(cb, opts)
  opts = opts or {}
  local auth = policy.authorize_classifier_request({
    base_url = M.get_url(),
    endpoint_path = "/health",
    origin = opts.origin,
    bufnr = opts.bufnr,
    path = opts.path,
    project_root = opts.project_root,
    mode = opts.mode,
    carries_source = opts.carries_source,
  })
  if not auth.allowed then
    state.healthy = false
    state.checked_at = os.time()
    state.last_error = "classifier_blocked:" .. tostring(auth.reason)
    state.health_info = nil
    cb(false, state.last_error)
    return
  end

  http_request("GET", auth.url, { timeout = HEALTH_TIMEOUT_MS }, function(status, body, err)
    if err or status ~= 200 then
      state.healthy = false
      state.checked_at = os.time()
      state.last_error = err or ("HTTP " .. tostring(status))
      state.health_info = nil
      cb(false, state.last_error)
      return
    end
    local ok_json, data = json_decode(body)
    if ok_json and type(data) == "table" and data.status == "ok" then
      state.healthy = true
      state.checked_at = os.time()
      state.last_error = nil
      state.health_info = {
        status = data.status,
        device = data.device,
        threads = data.threads,
        default_model = data.default_model,
        loaded_models = data.loaded_models,
      }
      cb(true, nil)
      return
    end
    state.healthy = false
    state.checked_at = os.time()
    state.last_error = "unhealthy /health payload"
    state.health_info = nil
    cb(false, state.last_error)
  end)
end

function M.available(cb, opts)
  opts = opts or {}
  local auth = policy.authorize_classifier_request({
    base_url = M.get_url(),
    endpoint_path = "/health",
    origin = opts.origin,
    bufnr = opts.bufnr,
    path = opts.path,
    project_root = opts.project_root,
    mode = opts.mode,
    carries_source = opts.carries_source,
  })
  if not auth.allowed then
    cb(false, "classifier_blocked:" .. tostring(auth.reason))
    return
  end

  local now = os.time()
  if state.healthy ~= nil and (now - state.checked_at) < HEALTH_TTL_SEC then
    cb(state.healthy, state.last_error)
    return
  end
  health_probe(cb, opts)
end

--- Extract { label, confidence } from either a /decide response, a probability map, or a string.
function M.extract_choice(answer)
  if type(answer) == "table" then
    if answer.label ~= nil and type(answer.confidence) == "number" then
      return { label = tostring(answer.label), confidence = answer.confidence }
    end
    local label, conf = nil, -1
    for k, v in pairs(answer) do
      if type(v) == "number" and v > conf then
        label, conf = k, v
      end
    end
    if label then
      return { label = label, confidence = conf }
    end
  elseif type(answer) == "string" and answer ~= "" then
    return { label = answer, confidence = 1.0 }
  end
  return nil
end

-- ==================== PRIMARY PRIMITIVE: POST /decide ====================

function M.decide(opts, cb)
  if type(opts) ~= "table" or not opts.question or opts.question == "" then
    cb(nil, "decide requires opts.question")
    return
  end

  -- Gate BEFORE health probe or any outbound request.
  local auth = policy.authorize_classifier_request({
    base_url = M.get_url(),
    endpoint_path = "/decide",
    origin = opts.origin,
    bufnr = opts.bufnr,
    path = opts.path,
    project_root = opts.project_root,
    mode = opts.mode,
    carries_source = true,
  })
  if not auth.allowed then
    cb(nil, "classifier_blocked:" .. tostring(auth.reason))
    return
  end

  M.available(function(ok, avail_err)
    if not ok then
      cb(nil, avail_err or state.last_error or "laya offline")
      return
    end

    -- Re-verify origin & destination after async health check (catches root drift).
    local reauth = policy.authorize_classifier_request({
      base_url = M.get_url(),
      endpoint_path = "/decide",
      origin = auth.origin,
      carries_source = true,
    })
    if not reauth.allowed then
      cb(nil, "classifier_blocked:" .. tostring(reauth.reason))
      return
    end

    local payload = {
      question = opts.question,
    }
    if opts.options ~= nil then
      payload.options = opts.options
    end
    if opts.state ~= nil then
      payload.state = opts.state
    end
    if opts.task ~= nil then
      payload.task = opts.task
    end
    if opts.model ~= nil then
      payload.model = opts.model
    end

    local ok_enc, body = json_encode(payload)
    if not ok_enc then
      cb(nil, "json encode error")
      return
    end

    http_request("POST", reauth.url, {
      body = body,
      headers = reauth.headers,
      timeout = opts.timeout_ms or DECIDE_TIMEOUT_MS,
    }, function(status, resp_body, err)
      if err or status ~= 200 then
        local msg = err or ("HTTP " .. tostring(status))
        M.invalidate(msg)
        cb(nil, msg)
        return
      end

      local ok_dec, data = json_decode(resp_body)
      if not ok_dec or type(data) ~= "table" or data.label == nil then
        M.invalidate("invalid /decide response payload")
        cb(nil, "invalid /decide response payload")
        return
      end

      cb(data, nil)
    end)
  end, { origin = auth.origin, carries_source = true })
end

-- ==================== LEGACY COMPATIBILITY OVER /decide ====================

local function normalize_task(raw_task, options)
  if raw_task == "choice" or raw_task == "score" or raw_task == "noul" then
    return raw_task
  end
  if options == nil then
    return nil
  end
  return "choice"
end

function M.predict(state_text, questions, cb, opts)
  opts = opts or {}
  if type(questions) ~= "table" then
    cb(nil, "questions table required")
    return
  end

  local auth = policy.authorize_classifier_request({
    base_url = M.get_url(),
    endpoint_path = "/decide",
    origin = opts.origin,
    bufnr = opts.bufnr,
    path = opts.path,
    project_root = opts.project_root,
    mode = opts.mode,
    carries_source = true,
  })
  if not auth.allowed then
    cb(nil, "classifier_blocked:" .. tostring(auth.reason))
    return
  end

  local keys = {}
  for k, _ in pairs(questions) do
    table.insert(keys, k)
  end
  table.sort(keys, function(a, b)
    return tostring(a) < tostring(b)
  end)

  if #keys == 0 then
    cb({ answers = {}, decisions = {} }, nil)
    return
  end

  local answers = {}
  local decisions = {}
  local idx = 1

  local function run_next()
    if idx > #keys then
      cb({ answers = answers, decisions = decisions }, nil)
      return
    end

    local key = keys[idx]
    local spec = questions[key]
    idx = idx + 1

    if type(spec) ~= "table" then
      spec = { question = tostring(spec) }
    end

    local options = spec.options or spec.criteria
    local task = normalize_task(spec.task or spec.type, options)
    local question = spec.question or spec.instructions or tostring(key)

    M.decide({
      question = question,
      options = options,
      state = state_text,
      task = task,
      model = spec.model,
      timeout_ms = spec.timeout_ms,
      origin = auth.origin,
    }, function(res, err)
      if not res then
        cb(nil, err or ("decide failed for " .. tostring(key)))
        return
      end

      decisions[key] = res
      if res.task == "score" then
        answers[key] = tonumber(res.label) or (res.raw and tonumber(res.raw.score)) or res.probabilities
      elseif res.task == "choice" then
        if type(res.probabilities) == "table" and next(res.probabilities) ~= nil then
          answers[key] = res.probabilities
        else
          answers[key] = { [tostring(res.label)] = tonumber(res.confidence) or 1.0 }
        end
      else
        answers[key] = res.label
      end

      run_next()
    end)
  end

  run_next()
end

function M.choice(state_text, spec, cb)
  spec = spec or {}
  local options = spec.options or spec.criteria
  local question = spec.question or spec.instructions or "Choose the best option"
  M.decide({
    question = question,
    options = options,
    state = state_text,
    task = normalize_task(spec.task or spec.type or "choice", options),
    model = spec.model,
    timeout_ms = spec.timeout_ms,
    origin = spec.origin,
    bufnr = spec.bufnr,
    path = spec.path,
    project_root = spec.project_root,
    mode = spec.mode,
  }, function(res, err)
    if not res then
      cb(nil, err)
      return
    end
    cb({
      label = tostring(res.label),
      confidence = tonumber(res.confidence) or 0,
      latency_ms = res.latency_ms,
      probabilities = res.probabilities,
      escalate = res.escalate,
      task = res.task,
      raw = res,
    }, nil)
  end)
end

-- ==========================================================================
-- COMMANDS
-- ==========================================================================

pcall(vim.api.nvim_create_user_command, "AILayaStatus", function()
  M.reset()
  M.available(function(ok, err)
    if ok then
      local info = state.health_info or {}
      vim.notify(
        string.format(
          "System 1 (Laya): healthy at %s (status=%s, device=%s, threads=%s)",
          M.get_url(),
          tostring(info.status or "ok"),
          tostring(info.device or "?"),
          tostring(info.threads or "?")
        ),
        vim.log.levels.INFO
      )
    else
      vim.notify(
        string.format(
          "System 1 (Laya): unavailable at %s (%s). Tier 0/1 works offline.",
          M.get_url(),
          err or state.last_error or "unreachable"
        ),
        vim.log.levels.WARN
      )
    end
  end)
end, { desc = "Check Laya System 1 server status" })

return M
