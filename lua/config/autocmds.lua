-- Autocmds are automatically loaded on the VeryLazy event
-- Default autocmds that are always set: https://github.com/LazyVim/LazyVim/blob/main/lua/lazyvim/config/autocmds.lua
--
-- Add any additional autocmds here
-- with `vim.api.nvim_create_autocmd`
--
-- Or remove existing autocmds by their group name (which is prefixed with `lazyvim_` for the defaults)
-- e.g. vim.api.nvim_del_augroup_by_name("lazyvim_wrap_spell")
-- Add custom commands to remove comments
--
local create_cmd = vim.api.nvim_create_user_command

-- Command to remove Python/Bash style comments
create_cmd("RemovePythonComments", "%s/\\s*#.*$//", {})

-- Command to remove C/C++/Java style comments
create_cmd("RemoveCComments", "%s/\\s*\\/\\/.*$//", {})

-- Command to remove CSS/C multiline comments
create_cmd("RemoveMultilineComments", "%s/\\/\\*\\_\\.\\{-}\\*\\///g", {})

-- Command to remove HTML comments
create_cmd("RemoveHTMLComments", "%s/<!--\\_\\.\\{-}-->//g", {})
