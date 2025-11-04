-- ~/.config/nvim/lua/lsu/init.lua
-- This orchestrates loading your entire configuration

require("lsu.options")
require("lsu.plugins.core")
require("lsu.keymaps")
require("lsu.autocmds")
require'nvim-web-devicons'.get_icon(filename, extension, options)
