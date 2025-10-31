local M = {}
local themes = {
  "kanagawa",
  "catppuccin",
  "nightfox",
  "zenbones",
}
local state = 1

function M.toggle()
  state = state % #themes + 1
  local theme = require("config." .. themes[state])
  theme()
  print("Theme switched to: " .. themes[state])
end

return M
