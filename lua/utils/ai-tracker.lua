-- ============================================================================
-- AI USAGE TRACKER (v2)
-- Session stats + usage log. Cost comes from the OpenRouter API itself
-- (usage.cost); calculate_cost is only a rough fallback for streaming
-- responses where the API omitted pricing.
-- ============================================================================

local M = {}

-- Fallback pricing (per 1M tokens) for models missing API-side cost.
local PRICING = {
  ["openai/gpt-oss-20b"] = { input = 0.03, output = 0.13 },
  ["z-ai/glm-5.3-flash"] = { input = 0.15, output = 0.50 },
  ["z-ai/glm-5.3"] = { input = 0.70, output = 2.20 },
  ["openai/gpt-5-nano"] = { input = 0.05, output = 0.40 },
  __default = { input = 0.15, output = 0.50 },
}

M.session_stats = {
  total_calls = 0,
  total_tokens = 0,
  total_cost = 0,
  by_model = {},
}

local log_file = vim.fn.stdpath("data") .. "/ai-usage.log"

local function get_base_model(model_name)
  if not model_name then
    return nil
  end
  local base = model_name:gsub(":free$", "")
  if PRICING[base] then
    return base
  end
  for pricing_model, _ in pairs(PRICING) do
    if pricing_model ~= "__default" and base:match(vim.pesc(pricing_model)) then
      return pricing_model
    end
  end
  return nil
end

function M.calculate_cost(model, prompt_tokens, output_tokens)
  local pricing = PRICING[get_base_model(model)] or PRICING.__default
  local input_cost = (prompt_tokens / 1000000) * pricing.input
  local output_cost = (output_tokens / 1000000) * pricing.output
  return input_cost + output_cost, input_cost, output_cost
end

function M.log_usage(data)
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
  local file = io.open(log_file, "a")
  if file then
    file:write(entry)
    file:close()
  end
end

function M.update_stats(model, tokens, cost)
  M.session_stats.total_calls = M.session_stats.total_calls + 1
  M.session_stats.total_tokens = M.session_stats.total_tokens + (tokens or 0)
  M.session_stats.total_cost = M.session_stats.total_cost + (cost or 0)

  if not M.session_stats.by_model[model] then
    M.session_stats.by_model[model] = { calls = 0, tokens = 0, cost = 0 }
  end
  local stats = M.session_stats.by_model[model]
  stats.calls = stats.calls + 1
  stats.tokens = stats.tokens + (tokens or 0)
  stats.cost = stats.cost + (cost or 0)
end

function M.show_stats()
  local lines = {
    "=== AI Usage (session) ===",
    "",
    string.format(
      "Total: %d calls | %d tokens | $%.4f",
      M.session_stats.total_calls,
      M.session_stats.total_tokens,
      M.session_stats.total_cost
    ),
    "",
    "By Model:",
  }
  for model, stats in pairs(M.session_stats.by_model) do
    table.insert(lines, string.format("  %s: %d calls | %d tok | $%.4f", model, stats.calls, stats.tokens, stats.cost))
  end
  table.insert(lines, "")
  table.insert(lines, "Log: " .. log_file)
  vim.notify(table.concat(lines, "\n"), vim.log.levels.INFO, { title = "AI Stats" })
end

function M.reset_stats()
  M.session_stats = { total_calls = 0, total_tokens = 0, total_cost = 0, by_model = {} }
  vim.notify("Session statistics reset", vim.log.levels.INFO)
end

function M.view_log()
  vim.cmd("split " .. log_file)
end

return M
