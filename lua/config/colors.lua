local theme = require("config.theme_setups.kanagawa") -- or change to your desired theme file
theme()

vim.api.nvim_create_user_command("ToggleTheme", function()
  require("config.theme_toggle").toggle()
end, {})
