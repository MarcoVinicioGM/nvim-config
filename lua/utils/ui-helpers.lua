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

    vim.api.nvim_set_option_value("buftype", "nofile", { buf = manager.buf_id })
    vim.api.nvim_set_option_value("bufhidden", "hide", { buf = manager.buf_id })
    vim.api.nvim_set_option_value("swapfile", false, { buf = manager.buf_id })
    vim.api.nvim_set_option_value("undofile", false, { buf = manager.buf_id })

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
    if vim.bo[buf].filetype ~= ft then
      vim.bo[buf].filetype = ft
    end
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
    _bound_buf = nil,
    _bound_keys = {}, -- [mode .. "\0" .. key] = { mode = mode, key = key, desc = desc, action = fn }
    _prev_win = nil,
    _on_close = nil,
    _seq = 0,
  }

  local function is_valid_win(win)
    return type(win) == "number" and vim.api.nvim_win_is_valid(win)
  end

  local function remember_prev_win()
    local cur = vim.api.nvim_get_current_win()
    local existing = manager.get()
    if is_valid_win(cur) and cur ~= existing then
      manager._prev_win = cur
    end
  end

  function manager.prev_win()
    return manager._prev_win
  end

  function manager.is_open()
    return manager.get() ~= nil
  end

  function manager.seq()
    return manager._seq
  end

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
    if opts.preserve_prev_win ~= true then
      remember_prev_win()
    end
    manager._seq = manager._seq + 1
    manager._on_close = opts.on_close

    local buf = manager.buf_mgr.get()

    local width_ratio = opts.width_ratio or 0.75
    local height_ratio = opts.height_ratio or 0.75

    local cols = vim.o.columns
    local lines_o = vim.o.lines
    local width = math.floor(cols * width_ratio)
    local height = math.floor(lines_o * height_ratio)
    local col = math.floor((cols - width) / 2)
    local row = math.floor((lines_o - height) / 2)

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
    local enter = opts.focus ~= false
    local win = vim.api.nvim_open_win(buf, enter, win_opts)
    manager.win_id = win

    -- Set window options directly (`style = "minimal"` already sets signcolumn = "no").
    local wo_scope = { win = win }
    vim.api.nvim_set_option_value("wrap", opts.wrap ~= false, wo_scope)
    vim.api.nvim_set_option_value("linebreak", opts.linebreak ~= false, wo_scope)
    vim.api.nvim_set_option_value("conceallevel", opts.conceallevel or 2, wo_scope)
    vim.api.nvim_set_option_value("cursorline", opts.cursorline ~= false, wo_scope)
    if opts.winblend and opts.winblend ~= 0 then
      vim.api.nvim_set_option_value("winblend", opts.winblend, wo_scope)
    end

    -- Setup close keymaps
    manager._setup_close_keymaps(buf, opts.extra_keymaps, opts.on_close)

    return win
  end

  -- Setup standard close keymaps (and re-bind extra_keymaps cleanly using stable per-buffer dispatchers)
  function manager._setup_close_keymaps(buf, extra_keymaps, on_close)
    manager._on_close = on_close
    if manager._bound_buf ~= buf then
      manager._bound_buf = buf
      manager._bound_keys = {}
    end
    local bound = manager._bound_keys

    local close_fn = function()
      if type(manager._on_close) == "function" then
        manager._on_close("user_closed")
      else
        manager.close({ restore_focus = true })
      end
    end

    local desired = {
      ["n\0q"] = { mode = "n", key = "q", desc = "Close window and restore focus", action = close_fn },
      ["n\0<Esc>"] = { mode = "n", key = "<Esc>", desc = "Close window and restore focus", action = close_fn },
    }

    if extra_keymaps then
      for _, mapping in ipairs(extra_keymaps) do
        local modes = type(mapping.mode) == "table" and mapping.mode or { mapping.mode or "n" }
        for _, mode in ipairs(modes) do
          desired[mode .. "\0" .. mapping.key] = {
            mode = mode,
            key = mapping.key,
            desc = mapping.desc,
            action = mapping.action,
          }
        end
      end
    end

    -- Delete only keys that are no longer active on this surface.
    for slot, prev in pairs(bound) do
      if not desired[slot] then
        pcall(vim.keymap.del, prev.mode, prev.key, { buffer = buf })
        bound[slot] = nil
      end
    end

    -- Update active dispatchers in place; only call vim.keymap.set for newly added keys or changed desc.
    for slot, spec in pairs(desired) do
      local existing = bound[slot]
      if existing and existing.desc == spec.desc then
        existing.action = spec.action
      else
        local entry = {
          mode = spec.mode,
          key = spec.key,
          desc = spec.desc,
          action = spec.action,
        }
        bound[slot] = entry
        vim.keymap.set(spec.mode, spec.key, function()
          local cur = bound[slot]
          if cur and type(cur.action) == "function" then
            return cur.action()
          end
        end, { buffer = buf, silent = true, nowait = true, desc = spec.desc })
      end
    end
  end

  -- Show existing window or create new one
  function manager.show(opts)
    opts = opts or {}
    local existing_win = manager.get()
    local just_opened = false
    if not existing_win then
      existing_win = manager.open(opts)
      just_opened = true
    else
      if opts.preserve_prev_win ~= true then
        remember_prev_win()
      end
      manager._seq = manager._seq + 1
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
      manager._setup_close_keymaps(manager.buf_mgr.get(), opts.extra_keymaps, opts.on_close)
    end
    if opts.focus ~= false and not just_opened and vim.api.nvim_get_current_win() ~= existing_win then
      vim.api.nvim_set_current_win(existing_win)
    end
    if opts.scroll_to_top ~= false then
      pcall(vim.api.nvim_win_set_cursor, existing_win, { 1, 0 })
    end
    return existing_win
  end

  -- Toggle window visibility (close when open, open when closed)
  function manager.toggle(opts)
    local existing_win = manager.get()
    if existing_win then
      manager.close({ restore_focus = true })
    else
      manager.open(opts)
    end
  end

  -- Close window and restore focus to the originating window when requested (default true)
  function manager.close(opts)
    opts = opts or {}
    local restore = opts.restore_focus ~= false
    local prev = manager._prev_win
    local win = manager.get()
    local was_current = win ~= nil and vim.api.nvim_get_current_win() == win
    manager._seq = manager._seq + 1
    manager._on_close = nil
    manager._prev_win = nil
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    manager.win_id = nil
    if restore and (was_current or opts.force_restore_focus == true) and is_valid_win(prev) then
      pcall(vim.api.nvim_set_current_win, prev)
    end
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

-- Normalize 1-based visual selection endpoints so start <= end (handles reverse selections).
function M.normalize_selection(srow, scol, erow, ecol)
  srow = tonumber(srow) or 1
  scol = tonumber(scol) or 1
  erow = tonumber(erow) or srow
  ecol = tonumber(ecol) or scol
  if srow > erow or (srow == erow and scol > ecol) then
    return erow, ecol, srow, scol
  end
  return srow, scol, erow, ecol
end

-- Advance a 1-based byte offset to the inclusive end byte of the UTF-8 character starting at col.
local function utf8_char_end_byte(line, byte_pos_1)
  local len = #line
  if len == 0 then
    return 0
  end
  local pos = math.max(1, math.min(byte_pos_1, len))
  local b = line:byte(pos)
  if not b then
    return pos
  end
  local step = 1
  if b >= 0xF0 then
    step = 4
  elseif b >= 0xE0 then
    step = 3
  elseif b >= 0xC0 then
    step = 2
  end
  -- If byte_pos_1 landed on a continuation byte (10xxxxxx), walk forward to end of char.
  if b >= 0x80 and b < 0xC0 then
    local e = pos
    while e < len do
      local nb = line:byte(e + 1)
      if not nb or nb < 0x80 or nb >= 0xC0 then
        break
      end
      e = e + 1
    end
    return e
  end
  return math.min(len, pos + step - 1)
end

-- Snap a 1-based byte offset backward to the start byte of its UTF-8 character.
local function utf8_char_start_byte(line, byte_pos_1)
  local len = #line
  if len == 0 then
    return 1
  end
  local pos = math.max(1, math.min(byte_pos_1, len))
  while pos > 1 do
    local b = line:byte(pos)
    if not b or b < 0x80 or b >= 0xC0 then
      break
    end
    pos = pos - 1
  end
  return pos
end

-- Extract normalized visual selection text from a buffer.
-- Handles forward and reverse selections in char/line/block visual modes, UTF-8 multibyte
-- characters, and trailing CRLF (\r) characters.
-- Returns text (string), start_line (1-based), end_line (1-based).
function M.get_visual_selection(bufnr, opts)
  opts = opts or {}
  bufnr = (bufnr and bufnr ~= 0) and bufnr or vim.api.nvim_get_current_buf()
  local mode = opts.mode or vim.fn.mode()
  local srow, scol, erow, ecol
  if opts.start_pos and opts.end_pos then
    srow, scol = opts.start_pos[1], opts.start_pos[2]
    erow, ecol = opts.end_pos[1], opts.end_pos[2]
  else
    local sp = vim.fn.getpos("v")
    local ep = vim.fn.getpos(".")
    srow, scol = sp[2], sp[3]
    erow, ecol = ep[2], ep[3]
  end

  local total = vim.api.nvim_buf_line_count(bufnr)
  if total == 0 then
    return "", 1, 1
  end

  srow, scol, erow, ecol = M.normalize_selection(srow, scol, erow, ecol)
  srow = math.max(1, math.min(srow, total))
  erow = math.max(srow, math.min(erow, total))

  local lines
  if mode == "V" or mode == "\22" then
    lines = vim.api.nvim_buf_get_lines(bufnr, srow - 1, erow, false)
  else
    local start_text = vim.api.nvim_buf_get_lines(bufnr, srow - 1, srow, false)[1] or ""
    local end_text = vim.api.nvim_buf_get_lines(bufnr, erow - 1, erow, false)[1] or ""
    local clean_start_len = #(start_text:gsub("\r$", ""))
    local clean_end_len = #(end_text:gsub("\r$", ""))
    local safe_scol = (clean_start_len > 0) and (utf8_char_start_byte(start_text:gsub("\r$", ""), scol) - 1) or 0
    local safe_ecol = (clean_end_len > 0) and utf8_char_end_byte(end_text:gsub("\r$", ""), ecol) or 0
    if srow == erow and safe_ecol < safe_scol then
      safe_ecol = safe_scol
    end
    local ok, raw = pcall(vim.api.nvim_buf_get_text, bufnr, srow - 1, safe_scol, erow - 1, safe_ecol, {})
    lines = (ok and type(raw) == "table") and raw or {}
  end

  for i, l in ipairs(lines) do
    lines[i] = l:gsub("\r$", "")
  end

  if opts.exit_visual ~= false and not opts.start_pos then
    pcall(vim.api.nvim_input, "<Esc>")
  end

  return table.concat(lines, "\n"), srow, erow
end

-- Get code context and errors from current buffer
function M.get_context_data()
  local mode = vim.fn.mode()
  local code_content = ""
  local error_list = {}

  if mode == "v" or mode == "V" or mode == "\22" then
    local start_line, end_line
    code_content, start_line, end_line = M.get_visual_selection(0, { mode = mode, exit_visual = true })
    -- Get errors from ALL selected lines
    for i = start_line - 1, end_line - 1 do
      local diags = vim.diagnostic.get(0, { lnum = i })
      for _, d in pairs(diags) do
        table.insert(error_list, d.message)
      end
    end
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
