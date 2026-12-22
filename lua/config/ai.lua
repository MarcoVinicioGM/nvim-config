-- ============================================================================
-- CENTRAL AI CONFIGURATION (v2)
-- Single source of truth for all AI calls in Neovim.
-- OpenRouter-only. Two tiers: micro (cheapest) and flash (fast default).
-- Supports streaming (SSE) and non-streaming calls with real cost tracking.
-- ============================================================================

local M = {}

-- ============================================================================
-- SECRETS
-- Loaded from <config>/secrets.env (gitignored) so GUI-launched nvim works.
-- Accepts KEY=value, KEY="value", and export KEY=value lines.
-- Real environment variables (.zshrc) take precedence over the file, so the
-- shell and this file can both set the key without fighting each other.
-- ============================================================================

local function load_secrets()
  local path = vim.fs.joinpath(vim.fn.stdpath("config"), "secrets.env")
  if vim.fn.filereadable(path) == 0 then
    return
  end
  for _, line in ipairs(vim.fn.readfile(path)) do
    local key, value = line:match("^%s*export%s+([%w_]+)%s*=%s*(.-)%s*$")
    if not key then
      key, value = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
    end
    if key and value then
      value = value:gsub('^"(.*)"$', "%1"):gsub("^'(.*)'$", "%1")
      if value ~= "" and vim.env[key] == nil then
        vim.env[key] = value
      end
    end
  end
end

load_secrets()

-- ============================================================================
-- CONFIGURATION
-- ============================================================================

M.openrouter_key = os.getenv("OPENROUTER_API_KEY")

-- Optional OpenAI-compatible endpoint override (offline / plane use):
--   AI_API_BASE=http://127.0.0.1:8080/v1  (a local llama-server, Ollama, LM Studio...)
--   AI_LOCAL_MODEL=<served model name>    (default "local"; llama-server accepts anything)
-- When AI_API_BASE is set, ALL calls go there, no API key is required, and the
-- "local" preset becomes the default model.
M.api_base = (os.getenv("AI_API_BASE") or "https://openrouter.ai/api/v1"):gsub("/+$", "")
M.local_mode = M.api_base ~= "https://openrouter.ai/api/v1"

local function request_headers()
  local headers = { ["Content-Type"] = "application/json" }
  if M.openrouter_key and M.openrouter_key ~= "" then
    headers["Authorization"] = "Bearer " .. M.openrouter_key
  end
  return headers
end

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

if M.local_mode then
  M.models["local"] = os.getenv("AI_LOCAL_MODEL") or "local"
  M.default_model = "local"
end

-- General Parameters
M.max_tokens = 4096
M.temperature = 0.7
M.timeout = 60000 -- milliseconds

-- Cost Tracking (log path owned by utils/ai-tracker.lua)
M.track_costs = true

-- ============================================================================
-- MODEL RESOLUTION
-- ============================================================================

function M.resolve_model(model)
  model = model or M.default_model
  if M.models[model] then
    return M.models[model]
  end
  return model
end

-- ============================================================================
-- TRACKED CALLBACK (cost/usage bookkeeping shared by both paths)
-- ============================================================================

local function tracked_callback(opts, model, data, error, usage)
  -- The request is over (success or failure): clear the waiting spinner.
  require("utils.ai-spinner").stop()

  local callback = opts.callback
  if error then
    if callback then
      callback(nil, error, nil)
    end
    return
  end

  usage = usage or {}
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

  if callback then
    callback(data, nil, usage)
  end
end

-- ============================================================================
-- STREAMING CALL (SSE)
-- ============================================================================

local function call_openrouter_stream(opts, model)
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
    tracked_callback(opts, model, nil, msg, nil)
  end

  curl.post(M.api_base .. "/chat/completions", {
    body = vim.fn.json_encode(body),
    headers = request_headers(),
    timeout = M.timeout,
    -- plenary.curl wires opts.stream straight into plenary Job's on_stdout:
    -- the callback fires on the libuv thread with (job_id, lines_table,
    -- event). Because vim.fn.* APIs are not callable from that thread, the
    -- whole handler is schedule_wrap'd onto the main loop. Chunks arrive as
    -- an array of partial-line strings; we join them and feed the SSE line
    -- parser, which keeps unterminated remainders in the buffer.
    stream = vim.schedule_wrap(function(_, lines)
      if finished or not lines then
        return
      end
      -- plenary Job delivers stdout as raw pieces: one SSE line per call
      -- (possibly with an empty piece between flushes), WITHOUT the trailing
      -- newline. So each piece is appended as its own line for the parser.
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
              handle_error(data.error.message or "OpenRouter stream error")
              return
            end
            if data.usage then
              usage = data.usage
            end
            local choice = data.choices and data.choices[1]
            local delta = choice and choice.delta or {}
            -- Reasoning models emit delta.reasoning before delta.content;
            -- surface it so the caller can show "thinking…" progress.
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
      if response.status ~= 200 then
        handle_error(string.format("OpenRouter API error: %d - %s", response.status, response.body))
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
        -- Rough fallback if the API omitted usage stats.
        parsed_usage = {
          prompt_tokens = math.floor(#opts.prompt / 4),
          output_tokens = math.floor(#text / 4),
          total_tokens = math.floor((#opts.prompt + #text) / 4),
        }
      end
      tracked_callback(opts, model, { text = text, raw = usage }, nil, parsed_usage)
    end),
  })
end

-- ============================================================================
-- NON-STREAMING CALL
-- ============================================================================

local function call_openrouter(opts, model)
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

  require("plenary.curl").post(M.api_base .. "/chat/completions", {
    body = vim.fn.json_encode(body),
    headers = request_headers(),
    timeout = M.timeout,
    callback = vim.schedule_wrap(function(response)
      if response.status ~= 200 then
        tracked_callback(
          opts,
          model,
          nil,
          string.format("OpenRouter API error: %d - %s", response.status, response.body),
          nil
        )
        return
      end

      local ok, data = pcall(vim.fn.json_decode, response.body)
      if not ok or not data then
        tracked_callback(opts, model, nil, "Failed to parse OpenRouter response", nil)
        return
      end

      if data.error then
        tracked_callback(opts, model, nil, "OpenRouter error: " .. (data.error.message or "unknown"), nil)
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

      tracked_callback(opts, model, { text = text, raw = data }, nil, usage)
    end),
  })
end

-- ============================================================================
-- UNIFIED AI CALL
-- opts = {
--   prompt = "...",                 REQUIRED
--   model = "flash" | "micro" | slug,
--   operation = "Explain",          for logging/notifications
--   system = "...",                 optional system message
--   temperature = 0.7,
--   max_tokens = 4096,
--   stream = true,                  default: true
--   on_delta = function(delta, full_text),  streaming progress
--   response_format = { type = "json_object" },  non-streaming only
--   show_notification = true,
--   callback = function(data, error, usage) end
-- }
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
  if not M.openrouter_key and not M.local_mode then
    opts.callback(nil, "OPENROUTER_API_KEY not set (add it to ~/.config/nvim/secrets.env)", nil)
    return
  end

  local tracker = require("utils.ai-tracker")
  local allowed, _, budget_msg = tracker.check_budget()
  if not allowed then
    opts.callback(nil, budget_msg, nil)
    return
  end

  local model = M.resolve_model(opts.model)

  -- Show the "waiting for AI" spinner on the statusline until completion.
  require("utils.ai-spinner").start()

  if opts.stream ~= false then
    call_openrouter_stream(opts, model)
  else
    call_openrouter(opts, model)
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
