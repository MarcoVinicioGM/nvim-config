-- ============================================================================
-- CENTRAL AI CONFIGURATION (v4 P02 policy-gated)
-- Single source of truth for all AI calls in Neovim.
-- Enforces coach/policy.lua origin, study-mode, destination, header, and
-- loopback model/billing isolation BEFORE any request leaves Neovim.
-- ============================================================================

local M = {}

local policy = require("coach.policy")

local DEFAULT_CLOUD_BASE = "https://openrouter.ai/api/v1"

local internal = {
  last_synced_base = nil,
  api_base_override = nil,
}

-- Model presets. Change slugs here to swap ALL AI calls.
-- Speed note: GLM 5.3-flash has MANDATORY reasoning — it burns seconds and
-- tokens thinking before the first content token, so it is the "deep" tier,
-- not the default. The fast tiers are non-reasoning models that start
-- streaming instantly.
M.models = {
  micro = "openai/gpt-oss-20b", -- cheapest: commit msgs, docstrings ($0.03/$0.13 per M)
  flash = "qwen/qwen3-coder-30b-a3b-instruct", -- instant, code-tuned ($0.07/$0.28 per M)
  deep = "z-ai/glm-5.3-flash", -- reasoning: explain/fix quality ($0.15/$0.50 per M)
}
M.default_model = "flash"

-- General Parameters
M.max_tokens = 4096
M.temperature = 0.7
M.timeout = 60000 -- milliseconds

-- Cost Tracking (log path owned by utils/ai-tracker.lua)
M.track_costs = true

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
  M.refresh_config()
end

M.refresh_config()

-- ============================================================================
-- MODEL RESOLUTION
-- ============================================================================

function M.resolve_model(model, opts)
  if opts and opts.force_local_model then
    return policy.get_setting("AI_LOCAL_MODEL") or "local"
  end
  local base = effective_api_base(opts)
  local dest = policy.classify_ai_destination(base, "/chat/completions")
  if dest.force_local_model then
    return policy.get_setting("AI_LOCAL_MODEL") or "local"
  end
  model = model or M.default_model
  if M.models[model] then
    return M.models[model]
  end
  return model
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

-- ============================================================================
-- TRACKED CALLBACK (cost/usage bookkeeping shared by both paths)
-- ============================================================================

local function tracked_callback(opts, model, data, error, usage, bill_paid)
  -- The request is over (success or failure): clear the waiting spinner.
  require("utils.ai-spinner").stop()

  local callback = opts.callback
  if error then
    if callback then
      callback(nil, redact_error_message(error), nil)
    end
    return
  end

  usage = usage or {}
  if bill_paid then
    local tracker = require("utils.ai-tracker")

    -- Prefer the API's own cost when available; fall back to token math.
    local cost = usage.cost
    if not cost then
      cost = tracker.calculate_cost(model, usage.prompt_tokens or 0, usage.output_tokens or 0)
    end
    usage.cost = cost

    tracker.update_stats(model, usage.total_tokens or 0, cost)

    if M.track_costs then
      tracker.log_usage({
        model = model,
        prompt_tokens = usage.prompt_tokens or 0,
        output_tokens = usage.output_tokens or 0,
        total_tokens = usage.total_tokens or 0,
        cost = cost,
        operation = opts.operation or "AI Call",
      })
    end

    if opts.show_notification ~= false then
      vim.notify(
        string.format(
          "%s | $%.5f | %d tok | session $%.4f (%d calls)",
          opts.operation or "AI",
          cost,
          usage.total_tokens or 0,
          tracker.session_stats.total_cost,
          tracker.session_stats.total_calls
        ),
        vim.log.levels.INFO,
        { title = "AI", timeout = 2000 }
      )
    end
  else
    usage.cost = 0
  end

  if callback then
    callback(data, nil, usage)
  end
end

-- ============================================================================
-- STREAMING CALL (SSE)
-- ============================================================================

local function call_openrouter_stream(opts, model, auth)
  local curl = require("plenary.curl")
  local chunks = {}
  local reasoning_chunks = {}
  local sse_buffer = ""
  local usage = nil
  local finished = false

  local on_delta = opts.on_delta

  local messages = {}
  if opts.system then
    table.insert(messages, { role = "system", content = opts.system })
  end
  table.insert(messages, { role = "user", content = opts.prompt })

  local body = {
    model = model,
    messages = messages,
    max_tokens = opts.max_tokens or M.max_tokens,
    temperature = opts.temperature or M.temperature,
    stream = true,
    stream_options = { include_usage = true },
  }

  local handle_error = function(msg)
    if finished then
      return
    end
    finished = true
    tracked_callback(opts, model, nil, msg, nil, auth.bill_paid)
  end

  curl.post(auth.url, {
    body = vim.fn.json_encode(body),
    headers = auth.headers,
    raw = { "--max-redirs", "0" },
    timeout = M.timeout,
    stream = vim.schedule_wrap(function(_, lines)
      if finished or not lines then
        return
      end
      local chunk = type(lines) == "table" and table.concat(lines, "\n") or lines
      sse_buffer = sse_buffer .. chunk .. "\n"
      while true do
        local nl = sse_buffer:find("\n")
        if not nl then
          break
        end
        local line = sse_buffer:sub(1, nl - 1)
        sse_buffer = sse_buffer:sub(nl + 1)
        line = line:gsub("\r$", "")
        if line:sub(1, 6) == "data: " then
          local payload = line:sub(7)
          if payload == "[DONE]" then
            goto continue
          end
          local ok, data = pcall(vim.fn.json_decode, payload)
          if ok and type(data) == "table" then
            if data.error then
              handle_error(data.error.message or "AI stream error")
              return
            end
            if data.usage then
              usage = data.usage
            end
            local choice = data.choices and data.choices[1]
            local delta = choice and choice.delta or {}
            local reasoning = delta.reasoning
            if reasoning and reasoning ~= "" then
              table.insert(reasoning_chunks, reasoning)
              if opts.on_reasoning then
                opts.on_reasoning(table.concat(reasoning_chunks))
              end
            end
            if delta.content and delta.content ~= "" then
              table.insert(chunks, delta.content)
              if on_delta then
                on_delta(delta.content, table.concat(chunks))
              end
            end
          end
        end
        ::continue::
      end
    end),
    callback = vim.schedule_wrap(function(response)
      if finished then
        return
      end
      if not response or response.status ~= 200 then
        handle_error(string.format("AI API error: %s", tostring(response and response.status or "no_response")))
        return
      end
      finished = true
      local text = table.concat(chunks)
      local parsed_usage = nil
      if usage then
        parsed_usage = {
          prompt_tokens = usage.prompt_tokens or 0,
          output_tokens = usage.completion_tokens or 0,
          total_tokens = usage.total_tokens or 0,
          cost = usage.cost,
        }
      else
        parsed_usage = {
          prompt_tokens = math.floor(#opts.prompt / 4),
          output_tokens = math.floor(#text / 4),
          total_tokens = math.floor((#opts.prompt + #text) / 4),
        }
      end
      tracked_callback(opts, model, { text = text, raw = usage }, nil, parsed_usage, auth.bill_paid)
    end),
  })
end

-- ============================================================================
-- NON-STREAMING CALL
-- ============================================================================

local function call_openrouter(opts, model, auth)
  local messages = {}
  if opts.system then
    table.insert(messages, { role = "system", content = opts.system })
  end
  table.insert(messages, { role = "user", content = opts.prompt })

  local body = {
    model = model,
    messages = messages,
    max_tokens = opts.max_tokens or M.max_tokens,
    temperature = opts.temperature or M.temperature,
  }

  if opts.response_format then
    body.response_format = opts.response_format
  end

  require("plenary.curl").post(auth.url, {
    body = vim.fn.json_encode(body),
    headers = auth.headers,
    raw = { "--max-redirs", "0" },
    timeout = M.timeout,
    callback = vim.schedule_wrap(function(response)
      if not response or response.status ~= 200 then
        tracked_callback(
          opts,
          model,
          nil,
          string.format("AI API error: %s", tostring(response and response.status or "no_response")),
          nil,
          auth.bill_paid
        )
        return
      end

      local ok, data = pcall(vim.fn.json_decode, response.body)
      if not ok or not data then
        tracked_callback(opts, model, nil, "Failed to parse AI response", nil, auth.bill_paid)
        return
      end

      if data.error then
        tracked_callback(opts, model, nil, "AI error: " .. (data.error.message or "unknown"), nil, auth.bill_paid)
        return
      end

      local text = ""
      if data.choices and data.choices[1] and data.choices[1].message then
        text = data.choices[1].message.content or ""
      end

      local usage = nil
      if data.usage then
        usage = {
          prompt_tokens = data.usage.prompt_tokens or 0,
          output_tokens = data.usage.completion_tokens or 0,
          total_tokens = data.usage.total_tokens or 0,
          cost = data.usage.cost,
        }
      end

      tracked_callback(opts, model, { text = text, raw = data }, nil, usage, auth.bill_paid)
    end),
  })
end

-- ============================================================================
-- UNIFIED AI CALL (POLICY-GATED)
-- ============================================================================

function M.call_ai(opts)
  if not opts or not opts.prompt then
    if opts and opts.callback then
      opts.callback(nil, "Prompt is required", nil)
    end
    return
  end
  if not opts.callback then
    vim.notify("call_ai requires a callback function", vim.log.levels.ERROR)
    return
  end

  local api_base = effective_api_base(opts)
  local auth = policy.authorize_ai_request({
    origin = opts.origin,
    bufnr = opts.bufnr,
    path = opts.path,
    project_root = opts.project_root,
    mode = opts.mode,
    check_tick = opts.check_tick,
    api_base = api_base,
    model = opts.model,
    endpoint_path = "/chat/completions",
  })

  if not auth.allowed then
    opts.callback(nil, "AI request blocked by policy: " .. tostring(auth.reason), nil)
    return
  end

  if auth.bill_paid then
    local tracker = require("utils.ai-tracker")
    local allowed, _, budget_msg = tracker.check_budget()
    if not allowed then
      opts.callback(nil, budget_msg, nil)
      return
    end
  end

  local model = auth.force_local_model and auth.effective_model or M.resolve_model(opts.model, { api_base = api_base })

  -- Show the "waiting for AI" spinner on the statusline until completion.
  require("utils.ai-spinner").start()

  if opts.stream ~= false then
    call_openrouter_stream(opts, model, auth)
  else
    call_openrouter(opts, model, auth)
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
