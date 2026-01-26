-- ============================================================================
-- AI USAGE TRACKER
-- Unified cost tracking for OpenRouter + Gemini
-- ============================================================================

local M = {}

-- ============================================================================
-- PRICING TABLE (per 1M tokens, December 2025 rates)
-- ============================================================================

local PRICING = {
  -- OPENROUTER MODELS (primary)
  ["google/gemini-2.5-flash"] = { input = 0.075, output = 0.30 }, -- $0.075/$0.30 per 1M
  ["google/gemini-2.5-pro"] = { input = 1.25, output = 5.00 }, -- $1.25/$5.00 per 1M
  ["anthropic/claude-3.7-sonnet"] = { input = 3.00, output = 15.00 }, -- $3.00/$15 per 1M
  ["anthropic/claude-3-opus"] = { input = 15.00, output = 60.00 }, -- $15/$60 per 1M (expensive)
  ["meta-llama/llama-3.1-70b-instruct:free"] = { input = 0, output = 0 }, -- FREE
  ["meta-llama/llama-3.1-8b-instruct:free"] = { input = 0, output = 0 }, -- FREE
  ["deepseek/deepseek-chat"] = { input = 0.14, output = 0.28 }, -- DeepSeek (v3.2)
  ["mistral/ministral-24b"] = { input = 0.14, output = 0.42 }, -- Mistral small
  ["microsoft/phi-4"] = { input = 0.50, output = 1.50 }, -- Phi (cheap, strong reasoning)
  ["qwen/qwen-3-32b"] = { input = 0.30, output = 0.90 }, -- Qwen multilingual

  -- NEW BENCHMARK MODELS (Dec 2025)
  ["MiMo-V2-Flash (Reasoning)"] = { input = 0.10, output = 0.30 }, -- Fast reasoning model
  ["google/gemini-3-pro-preview"] = { input = 2.00, output = 12.00 }, -- Powerful model
  ["openai/gpt-oss-20b"] = { input = 0.035, output = 0.14 }, -- Fast & cheap model
  ["openai/gpt-oss-120b"] = { input = 0.15, output = 0.60 }, -- High-speed coding model
  ["openai/gpt-5-nano"] = { input = 0.05, output = 0.40 }, -- Cost-effective model

  -- GEMINI (legacy fallback, Dec 2025 rates)
  ["google/gemini-3-flash"] = { input = 0.50, output = 3.00 },
  ["google/gemini-3-flash-preview"] = { input = 0.50, output = 3.00 },
  ["google/gemini-3-pro"] = { input = 1.25, output = 10.00 },
  ["google/gemini-3-pro-preview"] = { input = 1.25, output = 10.00 },
  ["gemini-2.5-flash-lite"] = { input = 0.075, output = 0.30 },
  ["gemini-2.5-flash"] = { input = 0.35, output = 1.75 },
  ["gemini-2.5-pro"] = { input = 3.50, output = 17.50 },

  -- Legacy Gemini models
  ["gemini-1.5-flash"] = { input = 0.075, output = 0.30 },
  ["gemini-1.5-pro"] = { input = 1.25, output = 5.00 },

  -- DEFAULT if model not found
  __default = { input = 1.25, output = 5.00 },
}

-- ============================================================================
-- SESSION TRACKING
-- ============================================================================

M.session_stats = {
  total_calls = 0,
  total_tokens = 0,
  total_cost = 0,
  by_model = {},
}

-- Log file path
local log_file = vim.fn.stdpath("data") .. "/ai-usage.log"

-- ============================================================================
-- HELPER FUNCTIONS
-- ============================================================================

-- Extract base model name (strip :free suffix and handle variants)
local function get_base_model(model_name)
  if not model_name then return nil end
  -- Strip :free suffix if present
  local base = model_name:gsub(":free$", "")

  -- Try exact match first
  if PRICING[base] then
    return base
  end

  -- Try to match base model pattern
  for pricing_model, _ in pairs(PRICING) do
    if pricing_model ~= "__default" and base:match(pricing_model) then
      return pricing_model
    end
  end

  return nil
end

-- ============================================================================
-- COST CALCULATION (EXACT LOGIC FROM gemini-tracker.lua)
-- ============================================================================

function M.calculate_cost(model, prompt_tokens, output_tokens)
  local base_model = get_base_model(model)
  local pricing = PRICING[base_model] or PRICING.__default

  local input_cost = (prompt_tokens / 1000000) * pricing.input
  local output_cost = (output_tokens / 1000000) * pricing.output
  local total_cost = input_cost + output_cost

  return total_cost, input_cost, output_cost
end

-- ============================================================================
-- LOGGING
-- ============================================================================

function M.log_usage(data)
  local timestamp = os.date("%Y-%m-%d %H:%M:%S")
  local log_entry = string.format(
    "[%s] Model: %s | Prompt: %d | Output: %d | Total: %d | Cost: $%.6f | Operation: %s\n",
    timestamp,
    data.model,
    data.prompt_tokens,
    data.output_tokens,
    data.total_tokens,
    data.cost,
    data.operation or "unknown"
  )

  local file = io.open(log_file, "a")
  if file then
    file:write(log_entry)
    file:close()
  end
end

-- ============================================================================
-- STATISTICS MANAGEMENT
-- ============================================================================

function M.update_stats(model, tokens, cost)
  M.session_stats.total_calls = M.session_stats.total_calls + 1
  M.session_stats.total_tokens = M.session_stats.total_tokens + tokens
  M.session_stats.total_cost = M.session_stats.total_cost + cost

  if not M.session_stats.by_model[model] then
    M.session_stats.by_model[model] = { calls = 0, tokens = 0, cost = 0 }
  end

  M.session_stats.by_model[model].calls = M.session_stats.by_model[model].calls + 1
  M.session_stats.by_model[model].tokens = M.session_stats.by_model[model].tokens + tokens
  M.session_stats.by_model[model].cost = M.session_stats.by_model[model].cost + cost
end

function M.show_stats()
  local lines = { "=== AI Usage Statistics ===" }
  table.insert(lines, "")
  table.insert(
    lines,
    string.format(
      "Total: %d calls | %d tokens | $%.4f",
      M.session_stats.total_calls,
      M.session_stats.total_tokens,
      M.session_stats.total_cost
    )
  )
  table.insert(lines, "")
  table.insert(lines, "By Model:")

  for model, stats in pairs(M.session_stats.by_model) do
    table.insert(
      lines,
      string.format("  %s: %d calls | %d tokens | $%.4f", model, stats.calls, stats.tokens, stats.cost)
    )
  end

  table.insert(lines, "")
  table.insert(lines, string.format("Log file: %s", log_file))

  vim.notify(table.concat(lines, "\n"), vim.log.levels.INFO, { title = "AI Stats" })
end

function M.reset_stats()
  M.session_stats = {
    total_calls = 0,
    total_tokens = 0,
    total_cost = 0,
    by_model = {},
  }
  vim.notify("Session statistics reset", vim.log.levels.INFO)
end

function M.view_log()
  vim.cmd("split " .. log_file)
end

-- ============================================================================
-- LEGACY COMPATIBILITY WRAPPER (for gradual migration)
-- Maps old tracker.call_gemini() calls to new ai.call_ai()
-- ============================================================================

function M.call_gemini(opts)
  -- Redirect to the new unified API
  local ai = require("config.ai")

  -- Map old opts to new format
  local new_opts = {
    prompt = opts.prompt,
    model = opts.model,
    operation = opts.operation,
    tools = opts.tools,
    generation_config = opts.generation_config,
    show_notification = opts.show_notification,
    callback = function(data, error, usage)
      if error then
        if opts.callback then
          opts.callback(nil, error, nil)
        end
        return
      end

      -- Map response back to Gemini format for compatibility
      local gemini_response = data.raw or {
        candidates = { { content = { parts = { { text = data.text } } } } },
      }

      if opts.callback then
        opts.callback(gemini_response, nil, usage)
      end
    end,
  }

  ai.call_ai(new_opts)
end

return M
