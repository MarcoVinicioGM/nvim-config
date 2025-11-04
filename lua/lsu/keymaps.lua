-- ~/.config/nvim/lua/lsu/keymaps.lua
-- Keybindings

local keymap = vim.keymap.set

-- Window navigation
keymap("n", "<C-h>", "<C-w>h", { desc = "Navigate left window" })
keymap("n", "<C-j>", "<C-w>j", { desc = "Navigate down window" })
keymap("n", "<C-k>", "<C-w>k", { desc = "Navigate up window" })
keymap("n", "<C-l>", "<C-w>l", { desc = "Navigate right window" })

-- Window resizing
keymap("n", "<C-Up>", "<C-w>+", { desc = "Increase window height" })
keymap("n", "<C-Down>", "<C-w>-", { desc = "Decrease window height" })
keymap("n", "<C-Left>", "<C-w><", { desc = "Decrease window width" })
keymap("n", "<C-Right>", "<C-w>>", { desc = "Increase window width" })

-- Buffer navigation
keymap("n", "<leader>bn", "<cmd>bnext<cr>", { desc = "Next buffer" })
keymap("n", "<leader>bp", "<cmd>bprevious<cr>", { desc = "Previous buffer" })
keymap("n", "<leader>bd", "<cmd>bdelete<cr>", { desc = "Delete buffer" })

-- Visual mode indenting
keymap("v", "<", "<gv", { desc = "Indent left (stay in visual)" })
keymap("v", ">", ">gv", { desc = "Indent right (stay in visual)" })

-- Paste without losing clipboard
keymap("v", "p", '"_dP', { desc = "Paste without losing clipboard" })

-- Escape alternative
keymap("i", "jk", "<Esc>", { desc = "Exit insert mode" })

-- Save shortcuts
keymap("n", "<C-s>", "<cmd>w<cr>", { desc = "Save file" })
keymap("i", "<C-s>", "<Esc><cmd>w<cr>a", { desc = "Save file (insert)" })

-- Clear search highlight
keymap("n", "<leader>h", "<cmd>nohlsearch<cr>", { desc = "Clear search highlight" })

-- TELESCOPE FUZZY FINDING
keymap("n", "<leader>ff", "<cmd>Telescope find_files<cr>", { desc = "Find files" })
keymap("n", "<leader>fg", "<cmd>Telescope live_grep<cr>", { desc = "Find text (grep)" })
keymap("n", "<leader>fb", "<cmd>Telescope buffers<cr>", { desc = "Find buffers" })
keymap("n", "<leader>fo", "<cmd>Telescope oldfiles<cr>", { desc = "Find old files (recent)" })
keymap("n", "<leader>fh", "<cmd>Telescope help_tags<cr>", { desc = "Find help" })

