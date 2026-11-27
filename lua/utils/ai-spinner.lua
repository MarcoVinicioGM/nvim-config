-- utils/ai-spinner.lua
-- Refcounted "Waiting for AI" indicator. config/ai.lua calls start() at the
-- start of every call and stop() in the tracked callback; overlapping calls
-- keep the spinner alive until all in-flight requests complete.

local M = {}

local FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local timer = nil
local frame = 0
local pending_count = 0

local function repaint()
  pcall(function()
    require("lualine").refresh({ place = { "statusline" } })
  end)
end

local function halt_timer()
  if timer then
    timer:stop()
    timer:close()
    timer = nil
  end
end

function M.count()
  return pending_count
end

function M.start()
  pending_count = pending_count + 1
  vim.g.ai_pending = true
  vim.g.ai_spinner = FRAMES[1]
  if timer then
    return
  end

  frame = 0
  timer = vim.uv.new_timer()
  timer:start(
    0,
    100,
    vim.schedule_wrap(function()
      if pending_count <= 0 or not vim.g.ai_pending then
        pending_count = 0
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

function M.stop()
  pending_count = math.max(0, pending_count - 1)
  if pending_count > 0 then
    return
  end
  vim.g.ai_pending = false
  vim.g.ai_spinner = nil
  halt_timer()
  repaint()
end

function M.reset()
  pending_count = 0
  vim.g.ai_pending = false
  vim.g.ai_spinner = nil
  halt_timer()
  repaint()
end

return M
