-- In lua/config/keymaps.lua
local map = vim.keymap.set

-- DAP keymaps (new, conflict-free bindings)
map("n", "<leader>dc", function()
  require("dap").continue()
end, { desc = "DAP: Continue" })
map("n", "<leader>do", function()
  require("dap").step_over()
end, { desc = "DAP: Step Over" })
map("n", "<leader>di", function()
  require("dap").step_into()
end, { desc = "DAP: Step Into" })
map("n", "<leader>du", function()
  require("dap").step_out()
end, { desc = "DAP: Step Out" })
map("n", "<leader>db", function()
  require("dap").toggle_breakpoint()
end, { desc = "DAP: Toggle Breakpoint" })

-- In lua/config/keymaps.lua
map("n", "<leader>e", ":Neotree toggle<CR>", { desc = "Toggle File Explorer" })
