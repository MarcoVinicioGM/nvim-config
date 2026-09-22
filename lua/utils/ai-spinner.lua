-- utils/ai-spinner.lua
-- "Waiting for AI" indicator. config/ai.lua flips vim.g.ai_pending at the
-- start of every call (streaming or not) and clears it in the tracked
-- callback; this module animates a braille spinner in vim.g.ai_spinner and
-- nudges lualine to repaint. The timer only runs while a request is in
-- flight, so it costs nothing when idle.

local M = {}

local FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local timer = nil
local frame = 0

local function repaint()
  pcall(function()
    require("lualine").refresh({ place = { "statusline" } })
  end)
end

function M.start()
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
      if not vim.g.ai_pending then
        M.stop()
        return
      end
      frame = frame + 1
      vim.g.ai_spinner = FRAMES[(frame % #FRAMES) + 1]
      repaint()
    end)
  )
end

function M.stop()
  vim.g.ai_pending = false
  vim.g.ai_spinner = nil
  if timer then
    timer:stop()
    timer:close()
    timer = nil
  end
  repaint()
end

return M
