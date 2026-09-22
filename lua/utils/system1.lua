-- utils/system1.lua
-- System 1 layer: millisecond typed decisions via the optional Laya sidecar
-- (see sidecar/laya_server.py). Everything degrades gracefully: if the
-- sidecar isn't running/installed, every call returns nil and callers fall
-- back to their non-AI path (e.g. vim.ui.select).
--
-- Jev (TypeSafe API) escalation stub: set TYPESAFE_API_KEY and implement
-- escalate() to enable the Laya -> Jev cascade.

local M = {}

local HOST = "http://127.0.0.1:8787"
local state = { healthy = nil, spawning = false }

local function health_cb(cb)
  require("plenary.curl").get(HOST .. "/health", {
    timeout = 500,
    callback = vim.schedule_wrap(function(response)
      if response.status == 200 then
        cb(true)
      else
        cb(false)
      end
    end),
  })
end

-- Spawn the sidecar if the venv exists (created by :AILayaSetup).
local function try_spawn(cb)
  if state.spawning then
    cb(false)
    return
  end
  state.spawning = true
  local py = vim.fn.stdpath("config") .. "/sidecar/.venv/bin/python"
  local script = vim.fn.stdpath("config") .. "/sidecar/laya_server.py"
  if vim.fn.filereadable(py) == 0 or vim.fn.filereadable(script) == 0 then
    state.spawning = false
    cb(false)
    return
  end
  vim.fn.jobstart({ py, script }, { detach = true, on_stderr = function() end })
  -- give the model a moment to bind the port (weights load lazily after)
  vim.defer_fn(function()
    health_cb(function(ok)
      state.spawning = false
      state.healthy = ok or nil
      cb(ok)
    end)
  end, 1500)
end

function M.available(cb)
  if state.healthy then
    cb(true)
    return
  end
  health_cb(function(ok)
    if ok then
      state.healthy = true
      cb(true)
    else
      try_spawn(cb)
    end
  end)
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
    require("plenary.curl").post(HOST .. "/predict", {
      body = vim.fn.json_encode({ state = state_text, questions = questions }),
      headers = { ["Content-Type"] = "application/json" },
      timeout = 2000,
      callback = vim.schedule_wrap(function(response)
        if response.status ~= 200 then
          cb(nil)
          return
        end
        local ok_json, data = pcall(vim.fn.json_decode, response.body)
        if ok_json and data and data.ok then
          cb(data.result)
        else
          cb(nil)
        end
      end),
    })
  end)
end

--- Convenience: single-choice question. cb({label=..., confidence=...}) or cb(nil).
function M.choice(state_text, spec, cb)
  M.predict(state_text, { decision = spec }, function(result)
    if not result then
      cb(nil)
      return
    end
    local answer = result.answers and result.answers.decision
    if type(answer) == "table" then
      local label, conf = nil, 0
      for k, v in pairs(answer) do
        if type(v) == "number" and v > conf then
          label, conf = k, v
        end
      end
      if label then
        cb({ label = label, confidence = conf })
        return
      end
    elseif type(answer) == "string" then
      cb({ label = answer, confidence = 1.0 })
      return
    end
    cb(nil)
  end)
end

-- ==========================================================================
-- COMMANDS
-- ==========================================================================

vim.api.nvim_create_user_command("AILayaSetup", function()
  local dir = vim.fn.stdpath("config") .. "/sidecar"
  vim.notify("Setting up Laya sidecar (downloads ~700MB on first run)…", vim.log.levels.INFO)
  vim.fn.jobstart({ "uv", "venv", dir .. "/.venv" }, {
    cwd = dir,
    on_exit = function(_, code)
      if code ~= 0 then
        vim.notify("uv venv failed — is uv installed?", vim.log.levels.ERROR)
        return
      end
      vim.fn.jobstart({ "uv", "pip", "install", "--python", dir .. "/.venv/bin/python", "laya-mlx" }, {
        cwd = dir,
        on_exit = function(_, code2)
          if code2 == 0 then
            vim.notify("Laya sidecar ready. It will auto-start on first AI decision.", vim.log.levels.INFO)
            state.healthy = nil
          else
            vim.notify("laya-mlx install failed", vim.log.levels.ERROR)
          end
        end,
      })
    end,
  })
end, { desc = "Install the optional Laya System 1 sidecar" })

vim.api.nvim_create_user_command("AILayaStatus", function()
  M.available(function(ok)
    if ok then
      vim.notify("System 1 (Laya sidecar): running at " .. HOST, vim.log.levels.INFO)
    else
      vim.notify("System 1 (Laya sidecar): not running (optional — install with :AILayaSetup)", vim.log.levels.WARN)
    end
  end)
end, { desc = "Check Laya sidecar status" })

return M
