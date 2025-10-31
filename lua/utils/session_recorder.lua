-- ~/.config/nvim/lua/utils/session_recorder.lua

local M = {}

local session_data = { hist_start = 0 }
local MACRO_REGISTER = "a"

function M.start()
  vim.fn.setreg(MACRO_REGISTER, "")
  session_data.hist_start = vim.fn.histnr(":")
  vim.notify("Recording session started. Keystrokes -> @" .. MACRO_REGISTER, vim.log.levels.INFO)
  print("Begin recording your macro with 'q" .. MACRO_REGISTER .. "'...")
end

function M.stop()
  if session_data.hist_start == 0 then
    vim.notify("No recording session started. Use :StartSessionRecord first.", vim.log.levels.WARN)
    return
  end
  vim.notify("Recording session ended. Gathering data...", vim.log.levels.INFO)

  local macro_content = vim.fn.getreg(MACRO_REGISTER)
  if macro_content and macro_content ~= "" then
    macro_content = "`" .. macro_content:gsub("`", "\\`") .. "`"
  else
    macro_content = "`(No macro recorded)`"
  end

  local history_end = vim.fn.histnr(":")
  local commands = {}
  for i = session_data.hist_start + 1, history_end do
    local cmd = vim.fn.histget(":", i)
    if cmd then
      table.insert(commands, cmd)
    end
  end

  local output_lines = {
    "### Neovim Session for Review",
    "",
    "**My Goal:**",
    "-- DESCRIBE YOUR GOAL HERE --",
    "",
    "---",
    "",
    "**1. Starting Code:**",
    "```",
    "-- PASTE STARTING CODE HERE --",
    "```",
    "",
    "**2. My Workflow:**",
    "* **Macro Recording (`@" .. MACRO_REGISTER .. "`):** " .. macro_content,
  }
  if #commands > 0 then
    table.insert(output_lines, "* **Command History (`:`):**")
    for _, cmd in ipairs(commands) do
      table.insert(output_lines, "    * `" .. cmd:gsub("`", "\\`") .. "`")
    end
  end
  table.insert(output_lines, "")
  table.insert(output_lines, "**3. Final Code:**")
  table.insert(output_lines, "```")
  table.insert(output_lines, "-- PASTE FINAL CODE HERE --")
  table.insert(output_lines, "```")

  local final_output = table.concat(output_lines, "\n")
  vim.fn.setreg("+", final_output)
  vim.notify("Session data copied to clipboard!", vim.log.levels.INFO)
  session_data.hist_start = 0
end

return M
