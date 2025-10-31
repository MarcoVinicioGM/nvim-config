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

-- In lua/config/keymaps.lua (add this line)
map("n", "<leader>o", "<cmd>AerialToggle<CR>", { desc = "Toggle Code Outline" })

-- In lua/config/keymaps.lua
-- Testing keymaps
map("n", "<leader>tt", function()
  require("neotest").run.run()
end, { desc = "Run Nearest Test" })
map("n", "<leader>tT", function()
  require("neotest").run.run(vim.fn.expand("%"))
end, { desc = "Run Tests in File" })
map("n", "<leader>ts", function()
  require("neotest").summary.toggle()
end, { desc = "Toggle Test Summary" })

-- lua/config/keymaps.lua
-- Keymap to find and switch projects
map("n", "<leader>fp", "<cmd>Telescope projects<CR>", { desc = "Find Projects" })

-- ~/.config/nvim/lua/config/keymaps.lua (add to the end of the file)

-- Load our custom session recorder utility
local session_recorder = require("utils.session_recorder")

-- Create user commands that call the functions from our utility module
vim.api.nvim_create_user_command(
  "StartSessionRecord",
  session_recorder.start,
  { desc = "Start a recording session for LLM review" }
)
vim.api.nvim_create_user_command(
  "EndSessionRecord",
  session_recorder.stop,
  { desc = "End recording session and copy data to clipboard" }
)

-- Create convenient keymaps for the commands
-- <leader>rs => "Record Start"
vim.keymap.set("n", "<leader>rs", "<cmd>StartSessionRecord<cr>", { desc = "Start Recording Session" })
-- <leader>re => "Record End"
vim.keymap.set("n", "<leader>re", "<cmd>EndSessionRecord<cr>", { desc = "End Recording Session & Copy" })
