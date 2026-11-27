-- utils/ui-helpers.lua
-- Shared UI utilities for consistent floating window management across plugins
--
-- This module provides reusable window creation and buffer management
-- based on the gemini.lua implementation pattern

local M = {}

-- ============================================================
-- BUFFER MANAGER
-- ============================================================
-- Creates a manager for persistent buffers with validation
-- Usage:
--   local buf_mgr = M.create_buffer_manager("MyPlugin")
--   local buf = buf_mgr.get()
--   buf_mgr.clear()
-- ============================================================

function M.create_buffer_manager(name_prefix)
  local manager = {
    buf_id = nil,
    name_prefix = name_prefix or "FloatingWindow",
  }

  function manager.get()
    if manager.buf_id and vim.api.nvim_buf_is_valid(manager.buf_id) then
      return manager.buf_id
    end

    manager.buf_id = vim.api.nvim_create_buf(false, true)
    pcall(vim.api.nvim_buf_set_name, manager.buf_id, manager.name_prefix .. "-" .. manager.buf_id)

    vim.bo[manager.buf_id].bufhidden = "hide"
    vim.bo[manager.buf_id].swapfile = false

    return manager.buf_id
  end

  function manager.clear()
    local buf = manager.get()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
  end

  function manager.set_lines(lines)
    local buf = manager.get()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  end

  function manager.set_filetype(ft)
    local buf = manager.get()
    vim.bo[buf].filetype = ft
  end

  return manager
end

-- ============================================================
-- WINDOW MANAGER
-- ============================================================
-- Creates a manager for persistent windows with validation and toggle
-- Usage:
--   local win_mgr = M.create_window_manager(buf_mgr)
--   local win = win_mgr.open({ title = "My Window" })
--   win_mgr.toggle()
--   win_mgr.close()
-- ============================================================

function M.create_window_manager(buffer_manager)
  local manager = {
    win_id = nil,
    buf_mgr = buffer_manager,
    _extra_keys = {},
  }

  -- Get valid window if it exists
  function manager.get()
    if manager.win_id and vim.api.nvim_win_is_valid(manager.win_id) then
      local buf = manager.buf_mgr.get()
      if vim.api.nvim_win_get_buf(manager.win_id) == buf then
        return manager.win_id
      end
    end

    -- Search for any window displaying our buffer
    local buf = manager.buf_mgr.get()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_buf(win) == buf then
        manager.win_id = win
        return win
      end
    end

    return nil
  end

  -- Open or create window
  function manager.open(opts)
    opts = opts or {}
    local buf = manager.buf_mgr.get()

    local width_ratio = opts.width_ratio or 0.75
    local height_ratio = opts.height_ratio or 0.75

    local width = math.floor(vim.o.columns * width_ratio)
    local height = math.floor(vim.o.lines * height_ratio)
    local col = math.floor((vim.o.columns - width) / 2)
    local row = math.floor((vim.o.lines - height) / 2)

    local win_opts = {
      relative = "editor",
      width = width,
      height = height,
      col = col,
      row = row,
      style = "minimal",
      border = opts.border or "rounded",
      title = opts.title or " Window ",
      title_pos = opts.title_pos or "center",
    }
    if opts.footer then
      win_opts.footer = opts.footer
      win_opts.footer_pos = "center"
    end
    manager.win_id = vim.api.nvim_open_win(buf, true, win_opts)

    -- Set window options
    vim.wo[manager.win_id].wrap = opts.wrap ~= false -- default true
    vim.wo[manager.win_id].linebreak = opts.linebreak ~= false -- default true
    vim.wo[manager.win_id].conceallevel = opts.conceallevel or 2
    vim.wo[manager.win_id].cursorline = opts.cursorline ~= false -- default true
    vim.wo[manager.win_id].winblend = opts.winblend or 0
    vim.wo[manager.win_id].signcolumn = "no"

    -- Setup close keymaps
    manager._setup_close_keymaps(buf, opts.extra_keymaps)

    return manager.win_id
  end

  -- Setup standard close keymaps (and re-bind extra_keymaps cleanly)
  function manager._setup_close_keymaps(buf, extra_keymaps)
    local close_fn = function()
      manager.close()
    end

    vim.keymap.set("n", "q", close_fn, { buffer = buf, silent = true, nowait = true })
    vim.keymap.set("n", "<Esc>", close_fn, { buffer = buf, silent = true, nowait = true })

    -- Remove previously registered extra keymaps so stale bindings do not linger
    if manager._extra_keys then
      for _, prev in ipairs(manager._extra_keys) do
        pcall(vim.keymap.del, prev.mode, prev.key, { buffer = buf })
      end
    end
    manager._extra_keys = {}

    -- Add any extra keymaps
    if extra_keymaps then
      for _, mapping in ipairs(extra_keymaps) do
        local mode = mapping.mode or "n"
        vim.keymap.set(
          mode,
          mapping.key,
          mapping.action,
          { buffer = buf, silent = true, nowait = true, desc = mapping.desc }
        )
        table.insert(manager._extra_keys, { mode = mode, key = mapping.key })
      end
    end
  end

  -- Show existing window or create new one
  function manager.show(opts)
    opts = opts or {}
    local existing_win = manager.get()
    if not existing_win then
      existing_win = manager.open(opts)
    else
      local win_cfg = {}
      if opts.title ~= nil then
        win_cfg.title = opts.title
      end
      if opts.footer ~= nil then
        win_cfg.footer = opts.footer
        win_cfg.footer_pos = "center"
      end
      if not vim.tbl_isempty(win_cfg) then
        pcall(vim.api.nvim_win_set_config, existing_win, win_cfg)
      end
      manager._setup_close_keymaps(manager.buf_mgr.get(), opts.extra_keymaps)
    end
    vim.api.nvim_set_current_win(existing_win)
    pcall(vim.api.nvim_win_set_cursor, existing_win, { 1, 0 })
    return existing_win
  end

  -- Toggle window visibility (close when open, open when closed)
  function manager.toggle(opts)
    local existing_win = manager.get()
    if existing_win then
      manager.close()
    else
      manager.open(opts)
    end
  end

  -- Close window
  function manager.close()
    local win = manager.get()
    if win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    manager.win_id = nil
  end

  return manager
end

-- ============================================================
-- SIMPLE FLOATING WINDOW (Stateless, for one-off use)
-- ============================================================
-- Creates a floating window with a buffer containing the given lines
-- Returns: buf, win
-- Usage:
--   local buf, win = M.create_floating_window(lines, {
--     title = "My Window",
--     width_ratio = 0.8,
--     filetype = "markdown"
--   })
-- ============================================================

function M.create_floating_window(lines, opts)
  opts = opts or {}

  -- Create buffer
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)

  -- Set buffer options
  if opts.filetype then
    vim.bo[buf].filetype = opts.filetype
  end
  vim.bo[buf].bufhidden = opts.bufhidden or "wipe"
  vim.bo[buf].modifiable = opts.modifiable ~= false -- default true

  -- Calculate dimensions
  local width_ratio = opts.width_ratio or 0.75
  local height_ratio = opts.height_ratio or 0.75

  local width = math.floor(vim.o.columns * width_ratio)
  local height = math.floor(vim.o.lines * height_ratio)
  local col = math.floor((vim.o.columns - width) / 2)
  local row = math.floor((vim.o.lines - height) / 2)

  local win_opts = {
    relative = "editor",
    width = width,
    height = height,
    col = col,
    row = row,
    style = "minimal",
    border = opts.border or "rounded",
    title = opts.title or " Window ",
    title_pos = opts.title_pos or "center",
  }
  if opts.footer then
    win_opts.footer = opts.footer
    win_opts.footer_pos = "center"
  end
  local win = vim.api.nvim_open_win(buf, true, win_opts)

  -- Set window options
  vim.wo[win].wrap = opts.wrap ~= false -- default true
  vim.wo[win].linebreak = opts.linebreak ~= false -- default true
  vim.wo[win].conceallevel = opts.conceallevel or 2
  vim.wo[win].cursorline = opts.cursorline ~= false -- default true
  vim.wo[win].winblend = opts.winblend or 0
  vim.wo[win].signcolumn = "no"

  -- Setup close keymaps
  local close_fn = function()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end

  vim.keymap.set("n", "q", close_fn, { buffer = buf, silent = true, nowait = true })
  vim.keymap.set("n", "<Esc>", close_fn, { buffer = buf, silent = true, nowait = true })

  -- Add any extra keymaps
  if opts.extra_keymaps then
    for _, mapping in ipairs(opts.extra_keymaps) do
      vim.keymap.set(
        mapping.mode or "n",
        mapping.key,
        mapping.action,
        { buffer = buf, silent = true, nowait = true, desc = mapping.desc }
      )
    end
  end

  -- Scroll to top if requested
  if opts.scroll_to_top ~= false then
    pcall(vim.api.nvim_win_set_cursor, win, { 1, 0 })
  end

  return buf, win
end

-- ============================================================
-- CONVENIENCE WRAPPER (Simple case - just show content)
-- ============================================================
-- Show markdown content in a floating window
-- Usage:
--   M.show_markdown(content_string, "My Title")
-- ============================================================

function M.show_markdown(content, title)
  local lines = vim.split(content, "\n")
  return M.create_floating_window(lines, {
    title = title or " Markdown ",
    filetype = "markdown",
    modifiable = false,
  })
end

-- ============================================================
-- HELPER UTILITIES (from gemini.lua)
-- ============================================================

-- Flatten lines with embedded newlines
function M.flatten_lines(lines)
  local flat = {}
  for _, line in ipairs(lines) do
    for sub in (line .. "\n"):gmatch("(.-)\n") do
      table.insert(flat, sub)
    end
  end
  return flat
end

-- Get code context and errors from current buffer
function M.get_context_data()
  local mode = vim.fn.mode()
  local code_content = ""
  local error_list = {}

  if mode == "v" or mode == "V" or mode == "\22" then
    local _, srow, scol = unpack(vim.fn.getpos("v"))
    local _, erow, ecol = unpack(vim.fn.getpos("."))
    -- Normalize reversed visual selections so start <= end
    if srow > erow or (srow == erow and scol > ecol) then
      srow, erow = erow, srow
      scol, ecol = ecol, scol
    end
    local start_line = srow
    local end_line = erow
    local lines
    if mode == "V" or mode == "\22" then
      lines = vim.api.nvim_buf_get_lines(0, start_line - 1, end_line, false)
    else
      local end_text = vim.api.nvim_buf_get_lines(0, end_line - 1, end_line, false)[1] or ""
      local safe_scol = math.max(0, scol - 1)
      local safe_ecol = math.min(math.max(0, ecol), #end_text)
      if start_line == end_line and safe_ecol < safe_scol then
        safe_ecol = safe_scol
      end
      lines = vim.api.nvim_buf_get_text(0, start_line - 1, safe_scol, end_line - 1, safe_ecol, {})
    end
    code_content = table.concat(lines, "\n")
    -- Get errors from ALL selected lines
    for i = start_line - 1, end_line - 1 do
      local diags = vim.diagnostic.get(0, { lnum = i })
      for _, d in pairs(diags) do
        table.insert(error_list, d.message)
      end
    end
    vim.api.nvim_input("<Esc>")
  else
    -- Normal mode: get ±10 lines of context
    local line_num = vim.api.nvim_win_get_cursor(0)[1] - 1
    code_content = table.concat(
      vim.api.nvim_buf_get_lines(
        0,
        math.max(0, line_num - 10),
        math.min(vim.api.nvim_buf_line_count(0), line_num + 10),
        false
      ),
      "\n"
    )
    local diags = vim.diagnostic.get(0, { lnum = line_num })
    for _, d in pairs(diags) do
      table.insert(error_list, d.message)
    end
  end
  return code_content, table.concat(error_list, "\n")
end

return M
