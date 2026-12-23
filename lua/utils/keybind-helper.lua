-- utils/keybind-helper.lua
-- Fuzzy "what's the keybind for X?" helper.
--
-- Sources:
--   1. live mappings (vim.api.nvim_get_keymap / buffer keymaps)
--   2. static scan of <config>/lua/**/*.lua for "<leader>x" + desc in lazy
--      plugin specs (catches keybinds of not-yet-loaded lazy plugins)
--
-- In the picker: type to fuzzy-filter, <CR> executes the mapping,
-- <C-e> opens the config file where it's defined, <C-c>/<Esc> closes.

local M = {}

-- ============================================================================
-- COLLECTION
-- ============================================================================

local function norm(mode)
  if mode == "x" or mode == "s" then
    return "v"
  end
  return mode
end

local function add_entry(out, seen, mode, lhs, desc)
  if not lhs or lhs == "" or not desc or desc == "" then
    return
  end
  if lhs:find("<SNR>") then
    return
  end
  local key = norm(mode) .. "|" .. lhs .. "|" .. desc
  if seen[key] then
    return
  end
  seen[key] = true
  table.insert(out, { mode = norm(mode), lhs = lhs, desc = desc })
end

local function collect_live(out, seen)
  for _, mode in ipairs({ "n", "v", "i" }) do
    for _, m in ipairs(vim.api.nvim_get_keymap(mode)) do
      add_entry(out, seen, mode, vim.fn.keytrans(m.lhs or ""), m.desc or m.rhs or "")
    end
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(0, mode)) do
      add_entry(out, seen, mode, vim.fn.keytrans(m.lhs or ""), m.desc or m.rhs or "")
    end
  end
end

-- Scan a lua file for key specs: a "<leader>..." string followed (within a
-- short window) by desc = "...". Works on multi-line stylua-formatted specs.
local function collect_from_file(path, out, seen)
  local ok, content = pcall(vim.fn.readfile, path)
  if not ok or #content == 0 then
    return
  end
  local text = table.concat(content, "\n")

  local pos = 1
  while true do
    local s, e, lhs = text:find('"(<[^"]*)"', pos) -- group = '<...' incl. the '<'
    if not s then
      break
    end
    if lhs:sub(1, 1) == "<" then
      local window = text:sub(e, e + 300)
      local desc = window:match('desc%s*=%s*"([^"]+)"')
      if desc then
        add_entry(out, seen, "n", lhs, desc)
      end
    end
    pos = e + 1
  end
end

function M.collect()
  local out, seen = {}, {}
  collect_live(out, seen)

  local config_dir = vim.fn.stdpath("config") .. "/lua"
  for _, f in ipairs(vim.fn.glob(config_dir .. "/**/*.lua", true, true)) do
    collect_from_file(f, out, seen)
  end
  return out
end

-- ============================================================================
-- SOURCE LOOKUP (<C-e>)
-- ============================================================================

local function find_definition(lhs, cb)
  local config_dir = vim.fn.stdpath("config")
  if vim.fn.executable("rg") ~= 1 then
    cb({})
    return
  end
  vim.fn.jobstart({ "rg", "-l", "-F", lhs, config_dir }, {
    stdout_buffered = true,
    on_stdout = function(_, data)
      local files = {}
      for _, line in ipairs(data or {}) do
        if line ~= "" then
          table.insert(files, line)
        end
      end
      cb(files)
    end,
    on_exit = function() end,
  })
end

-- ============================================================================
-- PICKER (telescope)
-- ============================================================================

local function entry_display(entry)
  return string.format("%-3s %-22s %s", entry.mode, entry.lhs, entry.desc)
end

function M.open()
  local ok_telescope, pickers = pcall(require, "telescope.pickers")
  if not ok_telescope then
    return vim.notify("keybind-helper needs telescope.nvim", vim.log.levels.ERROR)
  end
  local finders = require("telescope.finders")
  local conf = require("telescope.config").values
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")

  local results = M.collect()

  pickers
    .new({}, {
      prompt_title = " Keybind Helper ",
      finder = finders.new_table({
        results = results,
        entry_maker = function(entry)
          return {
            value = entry,
            display = entry_display(entry),
            ordinal = entry.desc .. " " .. entry.lhs,
          }
        end,
      }),
      sorter = conf.generic_sorter({}),
      attach_mappings = function(prompt_bufnr, map)
        -- <CR>: execute the mapping
        map("i", "<CR>", function()
          local selection = action_state.get_selected_entry()
          actions.close(prompt_bufnr)
          if not selection then
            return
          end
          local entry = selection.value
          local keys = vim.api.nvim_replace_termcodes(entry.lhs, true, false, true)
          vim.api.nvim_feedkeys(keys, "tm", false)
        end)
        -- <C-e>: jump to the config file defining it
        map("i", "<C-e>", function()
          local selection = action_state.get_selected_entry()
          if not selection then
            return
          end
          local entry = selection.value
          actions.close(prompt_bufnr)
          find_definition(entry.lhs, function(files)
            if #files == 0 then
              vim.notify("Not found in config files (built-in or default mapping)", vim.log.levels.WARN)
              return
            end
            vim.cmd("split " .. files[1])
            vim.notify(
              #files > 1 and ("Also in: " .. table.concat(vim.list_slice(files, 2), ", ")) or "",
              vim.log.levels.INFO
            )
          end)
        end)
        return true
      end,
    })
    :find()
end

vim.api.nvim_create_user_command("KeyHelper", function()
  M.open()
end, { desc = "Fuzzy keybind helper" })

return M
