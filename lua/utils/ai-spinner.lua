-- utils/ai-spinner.lua
-- Refcounted "Waiting for AI" indicator (v4 P17 token-based exact-once release).
-- config/ai.lua calls token = start() at the start of every call and stop(token)
-- in the finalized callback; overlapping calls keep the spinner alive until all
-- in-flight requests complete, and duplicate stop(token) calls are safe no-ops.

local M = {}

local FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local timer = nil
local frame = 0
local next_token = 0
local active_tokens = {} -- [token] = true
local token_count = 0
local anon_count = 0

local function total_count()
  return token_count + anon_count
end

local function repaint()
  pcall(function()
    require("lualine").refresh({ place = { "statusline" } })
  end)
end

local function halt_timer()
  local t = timer
  timer = nil
  if t then
    pcall(function()
      if type(t.is_closing) ~= "function" or not t:is_closing() then
        t:stop()
        t:close()
      end
    end)
  end
end

local function ensure_timer()
  if timer then
    return
  end
  frame = 0
  local t = vim.uv.new_timer()
  if not t then
    return
  end
  timer = t
  t:start(
    0,
    100,
    vim.schedule_wrap(function()
      if total_count() <= 0 or not vim.g.ai_pending then
        active_tokens = {}
        token_count = 0
        anon_count = 0
        vim.g.ai_pending = false
        vim.g.ai_spinner = nil
        halt_timer()
        repaint()
        return
      end
      frame = frame + 1
      vim.g.ai_spinner = FRAMES[(frame % #FRAMES) + 1]
      repaint()
    end)
  )
end

function M.count()
  return total_count()
end

function M.is_token_active(token)
  return token ~= nil and active_tokens[token] == true
end

function M.start()
  next_token = next_token + 1
  local token = next_token
  active_tokens[token] = true
  token_count = token_count + 1
  vim.g.ai_pending = true
  vim.g.ai_spinner = FRAMES[1]
  ensure_timer()
  return token
end

function M.stop(token)
  if token ~= nil then
    if not active_tokens[token] then
      -- Duplicate or unknown token release: safe no-op.
      return false
    end
    active_tokens[token] = nil
    token_count = math.max(0, token_count - 1)
  else
    -- Legacy untokenized caller compatibility.
    if anon_count > 0 then
      anon_count = anon_count - 1
    elseif token_count > 0 then
      local k = next(active_tokens)
      if k ~= nil then
        active_tokens[k] = nil
        token_count = math.max(0, token_count - 1)
      end
    end
  end

  if total_count() > 0 then
    return true
  end
  vim.g.ai_pending = false
  vim.g.ai_spinner = nil
  halt_timer()
  repaint()
  return true
end

function M.reset()
  active_tokens = {}
  token_count = 0
  anon_count = 0
  vim.g.ai_pending = false
  vim.g.ai_spinner = nil
  halt_timer()
  repaint()
end

return M