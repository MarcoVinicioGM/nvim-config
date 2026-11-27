-- utils/system1.lua
-- System 1 layer: local typed decisions via the optional Laya HTTP server.
-- Default URL: COACH_LAYA_URL or http://127.0.0.1:8720 (CPU or remote host).
-- Contract:
--   GET  /health  -> {"ok": true}
--   POST /predict -> {"state": ..., "questions": {...}} -> {"ok": true, "result": {"answers": ...}}
-- Hardened: 30s TTL circuit breaker, immediate invalidation on failure,
-- 1500ms hard timeout, 100% async, OS-agnostic (macOS/Windows/Linux).

local M = {}

local DEFAULT_URL = "http://127.0.0.1:8720"
local HEALTH_TTL_SEC = 30
local HEALTH_TIMEOUT_MS = 500
local PREDICT_TIMEOUT_MS = 1500

local state = {
  url = nil,
  healthy = nil, -- true | false | nil (unknown)
  checked_at = 0,
  last_error = nil,
}

local function normalize_url(url)
  if not url or url == "" then
    return DEFAULT_URL
  end
  return (url:gsub("/+$", ""))
end

function M.get_url()
  if state.url then
    return state.url
  end
  return normalize_url(vim.env.COACH_LAYA_URL)
end

function M.set_url(url)
  state.url = normalize_url(url)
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
  }
end

local function health_probe(cb)
  local ok_curl, curl = pcall(require, "plenary.curl")
  if not ok_curl then
    state.healthy = false
    state.checked_at = os.time()
    state.last_error = "plenary.curl unavailable"
    cb(false)
    return
  end

  local done = false
  local function finish(is_ok, err)
    if done then
      return
    end
    done = true
    state.healthy = is_ok
    state.checked_at = os.time()
    state.last_error = err
    cb(is_ok)
  end

  local req_ok, req_err = pcall(curl.get, M.get_url() .. "/health", {
    timeout = HEALTH_TIMEOUT_MS,
    callback = vim.schedule_wrap(function(response)
      if response and response.status == 200 then
        local decoded_ok, data = pcall(vim.json.decode, response.body or "")
        if decoded_ok and type(data) == "table" and data.ok == true then
          finish(true, nil)
          return
        end
      end
      finish(false, response and ("HTTP " .. tostring(response.status)) or "unreachable")
    end),
    on_error = vim.schedule_wrap(function(err)
      finish(false, type(err) == "table" and err.message or tostring(err or "connection error"))
    end),
  })

  if not req_ok then
    finish(false, tostring(req_err))
  end
end

function M.available(cb)
  local now = os.time()
  if state.healthy ~= nil and (now - state.checked_at) < HEALTH_TTL_SEC then
    cb(state.healthy)
    return
  end
  health_probe(cb)
end

--- Extract { label, confidence } from a Laya choice answer (table of scores or string).
function M.extract_choice(answer)
  if type(answer) == "table" then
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

--- questions: laya question spec, e.g.
--- { intent = { type = "choice", instructions = "...", criteria = {"a","b"} } }
--- cb(result_table) on success, cb(nil) when unavailable/failed.
function M.predict(state_text, questions, cb)
  M.available(function(ok)
    if not ok then
      cb(nil)
      return
    end

    local ok_curl, curl = pcall(require, "plenary.curl")
    if not ok_curl then
      M.invalidate("plenary.curl unavailable")
      cb(nil)
      return
    end

    local done = false
    local function finish(result, err)
      if done then
        return
      end
      done = true
      if not result then
        M.invalidate(err or "predict failed")
      end
      cb(result)
    end

    local encode_ok, body = pcall(vim.json.encode, { state = state_text, questions = questions })
    if not encode_ok then
      finish(nil, "json encode error")
      return
    end

    local req_ok, req_err = pcall(curl.post, M.get_url() .. "/predict", {
      body = body,
      headers = { ["Content-Type"] = "application/json" },
      timeout = PREDICT_TIMEOUT_MS,
      callback = vim.schedule_wrap(function(response)
        if not response or response.status ~= 200 then
          finish(nil, response and ("HTTP " .. tostring(response.status)) or "no response")
          return
        end
        local ok_json, data = pcall(vim.json.decode, response.body or "")
        if ok_json and type(data) == "table" and data.ok and type(data.result) == "table" then
          finish(data.result, nil)
        else
          finish(nil, "invalid response payload")
        end
      end),
      on_error = vim.schedule_wrap(function(err)
        finish(nil, type(err) == "table" and err.message or tostring(err or "connection error"))
      end),
    })

    if not req_ok then
      finish(nil, tostring(req_err))
    end
  end)
end

--- Convenience: single-choice question. cb({label=..., confidence=...}) or cb(nil).
function M.choice(state_text, spec, cb)
  M.predict(state_text, { decision = spec }, function(result)
    if not result or not result.answers then
      cb(nil)
      return
    end
    cb(M.extract_choice(result.answers.decision))
  end)
end

-- ==========================================================================
-- COMMANDS
-- ==========================================================================

pcall(vim.api.nvim_create_user_command, "AILayaStatus", function()
  M.reset()
  M.available(function(ok)
    if ok then
      vim.notify("System 1 (Laya): healthy at " .. M.get_url(), vim.log.levels.INFO)
    else
      vim.notify(
        string.format(
          "System 1 (Laya): offline at %s (%s). Set COACH_LAYA_URL or run without Laya (Tier 0/1 works offline).",
          M.get_url(),
          state.last_error or "unreachable"
        ),
        vim.log.levels.WARN
      )
    end
  end)
end, { desc = "Check Laya System 1 server status" })

return M
