-- ============================================================================
-- CENTRAL AI CONFIGURATION
-- Single source of truth for all AI calls in Neovim
-- ============================================================================

local M = {}

-- ============================================================================
-- CONFIGURATION
-- ============================================================================

-- API Keys (read from environment variables)
M.openrouter_key = os.getenv("OPENROUTER_API_KEY")
M.gemini_key = os.getenv("API_KEY") -- Your $5 remaining credit

-- Model Selection - Change this ONE value to switch ALL AI calls
M.default_model = "default_flash" -- or "powerful" or "free"

-- Preset Models (easy swap)
M.models = {
  default_flash = "openai/gpt-oss-20b", -- Fast & cheap ($0.07/M, 275 TPS)
  powerful = "google/gemini-3-flash-preview", -- Complex reasoning ($2.00/M, 62.3 coding capability)
}

-- Fallback Strategy
M.use_gemini_fallback = true -- Try Gemini $5 FIRST before OpenRouter
M.gemini_fallback_models = { "google/gemini-3-flash-preview" }

-- General Parameters
M.max_tokens = 4096
M.temperature = 0.7

-- Cost Tracking
M.track_costs = true
M.log_file = vim.fn.stdpath("data") .. "/ai-usage.log"

-- HTTP Settings
M.timeout = 30000 -- milliseconds
M.http_referrer = "https://github.com/yourusername/neovim"

-- Session Stats (tracked by ai-tracker)
M.session_stats = {
  total_calls = 0,
  total_cost = 0,
  gemini_remaining = 5.00, -- Estimated remaining credit
}

-- ============================================================================
-- HELPER FUNCTIONS
-- ============================================================================

-- Resolve model name (handle presets)
local function resolve_model(model)
  if not model then
    model = M.default_model
  end
  -- If it's a preset name, resolve it
  if M.models[model] then
    return M.models[model]
  end
  -- Otherwise assume it's a full model name
  return model
end

-- Check if model is a Gemini model (for fallback logic)
-- Case-insensitive to detect "gemini-3-flash-preview" etc.
local function is_gemini_model(model)
  return model:lower():match("gemini") ~= nil
end

-- ============================================================================
-- OPENROUTER API CALL
-- ============================================================================

local function call_openrouter(opts, callback)
  if not M.openrouter_key then
    callback(nil, "OPENROUTER_API_KEY not set", nil)
    return
  end

  local model = resolve_model(opts.model)
  local prompt = opts.prompt
  local max_tokens = opts.max_tokens or M.max_tokens
  local temperature = opts.temperature or M.temperature

  -- Build messages array
  local messages = {}
  if opts.system then
    table.insert(messages, { role = "system", content = opts.system })
  end
  table.insert(messages, { role = "user", content = prompt })

  local body = {
    model = model,
    messages = messages,
    max_tokens = max_tokens,
    temperature = temperature,
  }

  local url = "https://openrouter.ai/api/v1/chat/completions"

  require("plenary.curl").post(url, {
    body = vim.fn.json_encode(body),
    headers = {
      ["Authorization"] = "Bearer " .. M.openrouter_key,
      ["Content-Type"] = "application/json",
      ["HTTP-Referrer"] = M.http_referrer,
      ["X-Title"] = "Neovim AI Config",
    },
    timeout = M.timeout,
    callback = vim.schedule_wrap(function(response)
      if response.status ~= 200 then
        local error_msg = string.format("OpenRouter API error: %d - %s", response.status, response.body)
        callback(nil, error_msg, nil)
        return
      end

      local ok, data = pcall(vim.fn.json_decode, response.body)
      if not ok or not data then
        callback(nil, "Failed to parse OpenRouter response", nil)
        return
      end

      -- Extract response text and usage
      local text = ""
      if data.choices and data.choices[1] and data.choices[1].message then
        text = data.choices[1].message.content
      end

      local usage = {
        prompt_tokens = (data.usage and data.usage.prompt_tokens) or 0,
        output_tokens = (data.usage and data.usage.completion_tokens) or 0,
        total_tokens = (data.usage and data.usage.total_tokens) or 0,
      }

      callback({ text = text, raw = data }, nil, usage)
    end),
  })
end

-- ============================================================================
-- GEMINI API CALL (Fallback to preserve $5 credit)
-- ============================================================================

local function call_gemini(opts, callback)
  if not M.gemini_key then
    callback(nil, "API_KEY (Gemini) not set", nil)
    return
  end

  local model = opts.model
  local prompt = opts.prompt
  local tools = opts.tools
  local generation_config = opts.generation_config

  -- Map common model names to Gemini-specific names if needed
  if model == "default_flash" or model == "google/gemini-2.5-flash" then
    model = "google/gemini-3-flash-preview"
  elseif model == "powerful" then
    model = "google/gemini-3-flash-preview"
  end

  -- Ensure it's a Gemini model name
  if not is_gemini_model(model) then
    -- Not a Gemini model, can't use Gemini API
    callback(nil, "Not a Gemini model", nil)
    return
  end

  local url = string.format(
    "https://generativelanguage.googleapis.com/v1beta/models/%s:generateContent?key=%s",
    model,
    M.gemini_key
  )

  local body = {
    contents = { { parts = { { text = prompt } } } },
  }

  if generation_config then
    body.generationConfig = generation_config
  end

  if tools then
    body.tools = tools
  end

  require("plenary.curl").post(url, {
    body = vim.fn.json_encode(body),
    headers = { ["Content-Type"] = "application/json" },
    timeout = M.timeout,
    callback = vim.schedule_wrap(function(response)
      if response.status ~= 200 then
        local error_msg = string.format("Gemini API error: %d - %s", response.status, response.body)
        callback(nil, error_msg, nil)
        return
      end

      local ok, data = pcall(vim.fn.json_decode, response.body)
      if not ok or not data then
        callback(nil, "Failed to parse Gemini response", nil)
        return
      end

      -- Extract response text
      local text = ""
      if data.candidates and data.candidates[1] and data.candidates[1].content then
        text = data.candidates[1].content.parts[1].text
      end

      -- Extract token usage
      local usage_metadata = data.usageMetadata or {}
      local usage = {
        prompt_tokens = usage_metadata.promptTokenCount or 0,
        output_tokens = usage_metadata.candidatesTokenCount or 0,
        total_tokens = usage_metadata.totalTokenCount or 0,
      }

      callback({ text = text, raw = data }, nil, usage)
    end),
  })
end

-- ============================================================================
-- UNIFIED AI CALL FUNCTION
-- This is what all plugins should use
-- ============================================================================

function M.call_ai(opts)
  --[[
    opts = {
      prompt = "Your prompt here",        -- REQUIRED
      model = "default_flash",            -- Optional: model preset or full name
      operation = "Code Review",          -- Optional: for logging
      max_tokens = 4096,                  -- Optional: override default
      temperature = 0.7,                  -- Optional: override default
      system = "You are a...",            -- Optional: system message (OpenRouter only)
      tools = {...},                      -- Optional: Gemini grounding tools
      generation_config = {...},          -- Optional: Gemini-specific config
      show_notification = true,           -- Optional: show cost notification (default true)
      callback = function(data, error, usage)
        -- data.text = response text
        -- usage = {prompt_tokens, output_tokens, total_tokens, cost}
      end
    }
  ]]
  --

  local callback = opts.callback
  if not callback then
    vim.notify("call_ai requires a callback function", vim.log.levels.ERROR)
    return
  end

  if not opts.prompt then
    callback(nil, "Prompt is required", nil)
    return
  end

  local model = resolve_model(opts.model)
  local operation = opts.operation or "AI Call"

  -- Load the tracker for cost calculation
  local tracker = require("utils.ai-tracker")

  -- Wrapper callback that adds cost tracking
  local tracked_callback = function(data, error, usage)
    if error then
      callback(nil, error, nil)
      return
    end

    -- Calculate cost using tracker
    local cost, input_cost, output_cost = tracker.calculate_cost(model, usage.prompt_tokens, usage.output_tokens)

    -- Add cost to usage table
    usage.cost = cost
    usage.input_cost = input_cost
    usage.output_cost = output_cost

    -- Update session statistics
    tracker.update_stats(model, usage.total_tokens, cost)

    -- Log usage
    if M.track_costs then
      tracker.log_usage({
        model = model,
        prompt_tokens = usage.prompt_tokens,
        output_tokens = usage.output_tokens,
        total_tokens = usage.total_tokens,
        cost = cost,
        operation = operation,
      })
    end

    -- Show notification (unless disabled)
    if opts.show_notification ~= false then
      local notification = string.format(
        "📊 %s\n💰 Cost: $%.6f\n🔢 Tokens: %d (in: %d, out: %d)\n💵 Session: $%.4f (%d calls)",
        operation,
        cost,
        usage.total_tokens,
        usage.prompt_tokens,
        usage.output_tokens,
        tracker.session_stats.total_cost,
        tracker.session_stats.total_calls
      )
      vim.notify(notification, vim.log.levels.INFO, { title = "AI Tracker", timeout = 5000 })
    end

    -- Update Gemini remaining estimate if using Gemini
    if is_gemini_model(model) then
      M.session_stats.gemini_remaining = M.session_stats.gemini_remaining - cost
    end

    callback(data, nil, usage)
  end

  -- ============================================================================
  -- FALLBACK CHAIN: Try Gemini first (if enabled), then OpenRouter
  -- ============================================================================

  if M.use_gemini_fallback and M.gemini_key and is_gemini_model(model) then
    -- Try Gemini first
    call_gemini(opts, function(data, error, usage)
      if error then
        -- Gemini failed, fall back to OpenRouter
        vim.notify("Gemini failed, using OpenRouter...", vim.log.levels.WARN)
        call_openrouter(opts, tracked_callback)
      else
        -- Gemini succeeded
        tracked_callback(data, error, usage)
      end
    end)
  else
    -- Use OpenRouter directly
    call_openrouter(opts, tracked_callback)
  end
end

-- ============================================================================
-- UTILITY FUNCTIONS
-- ============================================================================

function M.show_stats()
  local tracker = require("utils.ai-tracker")
  tracker.show_stats()

  -- Also show Gemini remaining estimate
  if M.use_gemini_fallback then
    vim.notify(
      string.format("Gemini remaining: ~$%.2f", M.session_stats.gemini_remaining),
      vim.log.levels.INFO,
      { title = "Gemini Balance" }
    )
  end
end

function M.reset_stats()
  local tracker = require("utils.ai-tracker")
  tracker.reset_stats()
  M.session_stats.gemini_remaining = 5.00
  vim.notify("Session statistics reset", vim.log.levels.INFO)
end

function M.view_log()
  local tracker = require("utils.ai-tracker")
  tracker.view_log()
end

return M
