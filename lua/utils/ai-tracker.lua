-- ============================================================================
-- AI USAGE TRACKER (v3)
-- Session stats, usage log, and daily OpenRouter spend guard.
-- Cost comes from the OpenRouter API itself (usage.cost); calculate_cost is
-- only a fallback when the API omits pricing.
-- ============================================================================

local M = {}

-- Fallback pricing (per 1M tokens) for models missing API-side cost.
local PRICING = {
  ["openai/gpt-oss-20b"] = { input = 0.03, output = 0.13 },
  ["qwen/qwen3-coder-30b-a3b-instruct"] = { input = 0.07, output = 0.28 },
  ["z-ai/glm-5.3-flash"] = { input = 0.15, output = 0.50 },
  ["z-ai/glm-5.3"] = { input = 0.70, output = 2.20 },
  ["openai/gpt-5-nano"] = { input = 0.05, output = 0.40 },
  __default = { input = 0.15, output = 0.50 },
}

-- Daily budget thresholds (Decision 8: $0.10/day soft warn, $0.25/day hard block)
M.budget = {
  soft_daily_usd = 0.10,
  hard_daily_usd = 0.25,
}

M.session_stats = {
  total_calls = 0,
  total_tokens = 0,
  total_cost = 0,
  by_model = {},
}

local log_file = vim.fs.joinpath(vim.fn.stdpath("data"), "ai-usage.log")

local daily_state = {
  date = nil,
  spend_usd = 0,
  soft_warned = false,
  override_date = nil,
}

local function today_str()
  return os.date("%Y-%m-%d")
end

-- Seed today's spend from ai-usage.log once per calendar day.
local function sync_daily_spend()
  local today = today_str()
  if daily_state.date == today then
    return daily_state.spend_usd
  end

  local total = 0
  local file = io.open(log_file, "r")
  if file then
    local prefix = "[" .. today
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

  daily_state.date = today
  daily_state.spend_usd = total
  daily_state.soft_warned = false
  return total
end

local function get_base_model(model_name)
  if not model_name then
    return nil
  end
  local base = model_name:gsub(":free$", ""):gsub(":online$", "")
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

function M.get_log_file()
  return log_file
end

function M.get_daily_spend()
  return sync_daily_spend()
end

function M.is_budget_overridden()
  return daily_state.override_date == today_str()
end

function M.override_daily_budget()
  daily_state.override_date = today_str()
  vim.notify(
    string.format(
      "AI daily hard budget ($%.2f) overridden for %s (today's spend: $%.4f)",
      M.budget.hard_daily_usd,
      daily_state.override_date,
      sync_daily_spend()
    ),
    vim.log.levels.WARN,
    { title = "AI Budget" }
  )
end

-- Returns: allowed (boolean), status ("ok"|"soft_warn"|"hard_blocked"), message (string|nil)
function M.check_budget()
  local spend = sync_daily_spend()
  local hard = M.budget.hard_daily_usd or 0.25
  local soft = M.budget.soft_daily_usd or 0.10

  if spend >= hard and not M.is_budget_overridden() then
    local msg = string.format(
      "Daily OpenRouter hard budget reached ($%.4f / $%.2f). Run :CoachBudgetOverride to allow calls for the rest of today.",
      spend,
      hard
    )
    return false, "hard_blocked", msg
  end

  if spend >= soft and not daily_state.soft_warned then
    daily_state.soft_warned = true
    local msg = string.format(
      "Daily OpenRouter spend warning: $%.4f (soft limit $%.2f, hard block $%.2f)",
      spend,
      soft,
      hard
    )
    vim.notify(msg, vim.log.levels.WARN, { title = "AI Budget" })
    return true, "soft_warn", msg
  end

  return true, "ok", nil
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
  local c = cost or 0
  M.session_stats.total_calls = M.session_stats.total_calls + 1
  M.session_stats.total_tokens = M.session_stats.total_tokens + (tokens or 0)
  M.session_stats.total_cost = M.session_stats.total_cost + c

  sync_daily_spend()
  daily_state.spend_usd = daily_state.spend_usd + c

  if not M.session_stats.by_model[model] then
    M.session_stats.by_model[model] = { calls = 0, tokens = 0, cost = 0 }
  end
  local stats = M.session_stats.by_model[model]
  stats.calls = stats.calls + 1
  stats.tokens = stats.tokens + (tokens or 0)
  stats.cost = stats.cost + c
end

function M.show_stats()
  local daily = sync_daily_spend()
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
      "Today:   $%.4f (soft $%.2f / hard $%.2f%s)",
      daily,
      M.budget.soft_daily_usd,
      M.budget.hard_daily_usd,
      M.is_budget_overridden() and ", OVERRIDDEN" or ""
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
  vim.cmd("split " .. vim.fn.fnameescape(log_file))
end

pcall(vim.api.nvim_create_user_command, "CoachBudgetOverride", function()
  M.override_daily_budget()
end, { desc = "Override OpenRouter daily hard spend cap for today" })

return M
