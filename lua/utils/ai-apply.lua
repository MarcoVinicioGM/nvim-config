-- utils/ai-apply.lua
-- Diff-preview apply: previews AI-proposed code as a unified diff and lets
-- you accept it into the buffer explicitly. Philosophy: AI proposes,
-- you accept.
--
-- P18 safety contract. A proposal is only ever written when ALL hold:
--   * the model reply holds exactly one eligible, complete fenced block;
--   * the target buffer is still the same loaded, modifiable buffer;
--   * the target range still holds the exact original bytes captured at
--     request time (re-read from the buffer, compared byte for byte);
--   * the buffer's changedtick is unchanged since the preview was opened;
--   * the preview is still open (not cancelled / closed / superseded), and
--     it has not been applied already.
-- Apply is a single buffer edit, so one `u` restores the original text.

local M = {}

-- ============================================================================
-- TARGET CAPTURE (what would this change replace / where would it go?)
-- ============================================================================

local lsp_ctx = require("utils.lsp-context")

--- Fill in the binding fields of a target: the buffer name, and a digest of the
--- original bytes. Idempotent; never overwrites fields already captured.
function M.bind(target)
  if type(target) ~= "table" then
    return target
  end
  local b = target.bufnr
  if target.name == nil and type(b) == "number" and vim.api.nvim_buf_is_valid(b) then
    target.name = vim.api.nvim_buf_get_name(b)
  end
  if target.original_sha == nil and type(target.original) == "table" then
    target.original_sha = vim.fn.sha256(table.concat(target.original, "\n"))
  end
  return target
end

--- Whole-line replace target for a selection. `anchor` and `cursor` are the
--- 1-based rows at the two ends of the selection in ANY order, so a reverse
--- selection (cursor above the anchor) yields the same target as a forward one.
function M.selection_target(bufnr, anchor, cursor, tick)
  local count = vim.api.nvim_buf_line_count(bufnr)
  local start = math.max(1, math.min(anchor, cursor))
  local stop = math.min(count, math.max(anchor, cursor))
  local lines = vim.api.nvim_buf_get_lines(bufnr, start - 1, stop, true)
  return M.bind({
    bufnr = bufnr,
    changedtick = tick or vim.api.nvim_buf_get_changedtick(bufnr),
    kind = "replace",
    start = start,
    stop = stop,
    original = lines,
    selection = { anchor = anchor, cursor = cursor, reversed = anchor > cursor },
  })
end

-- Decide the apply target from the current mode/cursor.
-- kind: "replace" (selection or enclosing function) | "insert" (above cursor) | "new" (scratch buffer)
-- opts (all optional, used by tests and callers that already captured state):
--   bufnr, mode, anchor, cursor (rows). When anchor is given the visual mode
--   is not exited.
function M.get_target(opts)
  opts = opts or {}
  local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local mode = opts.mode or vim.fn.mode()

  if mode == "v" or mode == "V" or mode == "\22" then
    local anchor = opts.anchor
    local cursor = opts.cursor
    local live = anchor == nil
    if live then
      anchor = vim.fn.getpos("v")[2]
      cursor = vim.fn.getpos(".")[2]
    end
    local target = M.selection_target(bufnr, anchor, cursor or anchor, tick)
    if live then
      vim.api.nvim_input("<Esc>")
    end
    return target
  end

  local lnum = opts.cursor or vim.api.nvim_win_get_cursor(0)[1]
  local range = lsp_ctx.enclosing_node_range(bufnr, lnum)
  if range then
    local lines = vim.api.nvim_buf_get_lines(bufnr, range.start - 1, range["end"], true)
    return M.bind({
      bufnr = bufnr,
      changedtick = tick,
      kind = "replace",
      start = range.start,
      stop = range["end"],
      original = lines,
    })
  end

  local anchor_line = vim.api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, false)[1]
  return M.bind({
    bufnr = bufnr,
    changedtick = tick,
    kind = "insert",
    start = lnum,
    stop = lnum - 1,
    original = {},
    anchor_line = anchor_line,
  })
end

-- ============================================================================
-- CODE BLOCK EXTRACTION
-- ============================================================================

--- Extract fenced code blocks from a markdown response.
--- Returns (blocks, partial): blocks is a list of { lang = string|nil, code = string }
--- for every COMPLETE fence; partial is { lang, code } for a trailing fence that
--- was never closed (a truncated reply), else nil.
function M.code_blocks(text)
  local blocks = {}
  local lang = nil
  local buf = {}
  local inside = false
  for line in ((text or "") .. "\n"):gmatch("(.-)\n") do
    line = line:gsub("\r$", "")
    local info = line:match("^%s*```([^`]*)$")
    if info ~= nil then
      info = vim.trim(info)
      if inside then
        if info == "" then
          table.insert(blocks, { lang = lang ~= "" and lang or nil, code = table.concat(buf, "\n") })
          inside, buf = false, {}
        else
          -- ```lang inside an open fence is content, not a closing fence
          table.insert(buf, line)
        end
      else
        inside = true
        lang = info:match("^(%S+)") or ""
      end
    elseif inside then
      table.insert(buf, line)
    end
  end
  local partial = nil
  if inside then
    partial = { lang = lang ~= "" and lang or nil, code = table.concat(buf, "\n") }
  end
  return blocks, partial
end

local LANG_ALIASES = {
  cs = { "cs", "csharp", "c#", "c-sharp" },
  csharp = { "cs", "csharp", "c#", "c-sharp" },
  lua = { "lua" },
  python = { "python", "py" },
  javascript = { "javascript", "js", "jsx" },
  javascriptreact = { "javascript", "js", "jsx" },
  typescript = { "typescript", "ts", "tsx" },
  typescriptreact = { "typescript", "ts", "tsx" },
  sh = { "sh", "bash", "shell", "zsh" },
  bash = { "sh", "bash", "shell", "zsh" },
  rust = { "rust", "rs" },
  go = { "go", "golang" },
  cpp = { "cpp", "c++", "cc" },
  c = { "c" },
  json = { "json" },
  yaml = { "yaml", "yml" },
  markdown = { "markdown", "md" },
}

local NON_CODE_LANGS = {
  diff = true,
  patch = true,
  text = true,
  txt = true,
  plain = true,
  plaintext = true,
  output = true,
  console = true,
  log = true,
  markdown = true,
  md = true,
  ["shell-session"] = true,
}

local function lang_matches(lang, ft)
  lang = tostring(lang):lower()
  ft = tostring(ft or ""):lower()
  if lang == ft then
    return true
  end
  for _, alias in ipairs(LANG_ALIASES[ft] or {}) do
    if alias == lang then
      return true
    end
  end
  return false
end

--- Pick the one block that may become a replacement/insertion. A block is
--- eligible when it has no language label, or the label matches the buffer's
--- filetype, or (single-fence replies only) the label is not a known non-code
--- format such as diff/text/output. Anything other than exactly one eligible
--- block is ambiguous and is refused: Neovim never guesses between fences.
--- Returns block | nil, reason ("no_code_block" | "ambiguous_blocks")
function M.choose_block(blocks, filetype)
  if #blocks == 0 then
    return nil, "no_code_block"
  end
  local eligible = {}
  for _, blk in ipairs(blocks) do
    local ok = false
    if blk.lang == nil or filetype == nil or filetype == "" then
      ok = blk.lang == nil or not NON_CODE_LANGS[blk.lang:lower()]
    elseif lang_matches(blk.lang, filetype) then
      ok = true
    elseif #blocks == 1 and not NON_CODE_LANGS[blk.lang:lower()] then
      ok = true
    end
    if ok then
      table.insert(eligible, blk)
    end
  end
  if #eligible == 1 then
    return eligible[1], nil
  end
  return nil, "ambiguous_blocks"
end

local function split_proposal(code)
  local lines = vim.split(code or "", "\n", { plain = true })
  for i, l in ipairs(lines) do
    lines[i] = l:gsub("\r$", "")
  end
  while #lines > 0 and lines[1] == "" do
    table.remove(lines, 1)
  end
  while #lines > 0 and lines[#lines] == "" do
    table.remove(lines)
  end
  return lines
end

-- ============================================================================
-- BINDING CHECKS
-- ============================================================================

local REASONS = {
  buffer_gone = "the target buffer no longer exists",
  buffer_unloaded = "the target buffer is no longer loaded",
  buffer_renamed = "the target buffer now refers to another file",
  buffer_changed = "the buffer changed after the preview was opened",
  target_changed = "the target lines changed since the request",
  range_gone = "the target range no longer exists",
  not_modifiable = "the target buffer is read-only",
  inactive = "this preview is no longer active",
  no_change = "the proposal is identical to the current code",
  empty_proposal = "the proposal is empty",
  incomplete_response = "the response ended inside a code fence (partial result)",
  ambiguous_blocks = "the response holds several code blocks; refusing to guess",
  no_code_block = "no code block in the response",
  write_failed = "the buffer edit failed",
}

local function read_current(target)
  local b = target.bufnr
  if target.start_col ~= nil and target.end_col ~= nil then
    return vim.api.nvim_buf_get_text(b, target.start - 1, target.start_col, target.stop - 1, target.end_col, {})
  end
  return vim.api.nvim_buf_get_lines(b, target.start - 1, target.stop, false)
end

--- Re-validate the target against the live buffer. `expect_tick` (optional) is
--- the changedtick the preview was opened at.
function M.check_binding(target, expect_tick)
  local b = target and target.bufnr
  if type(b) ~= "number" or not vim.api.nvim_buf_is_valid(b) then
    return false, "buffer_gone"
  end
  if not vim.api.nvim_buf_is_loaded(b) then
    return false, "buffer_unloaded"
  end
  if target.name ~= nil and vim.api.nvim_buf_get_name(b) ~= target.name then
    return false, "buffer_renamed"
  end
  if not vim.bo[b].modifiable or vim.bo[b].readonly then
    return false, "not_modifiable"
  end
  local count = vim.api.nvim_buf_line_count(b)
  if target.kind == "replace" then
    if
      type(target.start) ~= "number"
      or type(target.stop) ~= "number"
      or target.start < 1
      or target.stop < target.start
      or target.stop > count
    then
      return false, "range_gone"
    end
    local ok, cur = pcall(read_current, target)
    if not ok or not vim.deep_equal(cur, target.original or {}) then
      return false, "target_changed"
    end
  elseif target.kind == "insert" then
    if type(target.start) ~= "number" or target.start < 1 or target.start > count + 1 then
      return false, "range_gone"
    end
    if target.anchor_line ~= nil and vim.api.nvim_buf_get_lines(b, target.start - 1, target.start, false)[1] ~= target.anchor_line then
      return false, "target_changed"
    end
  end
  if expect_tick ~= nil and vim.api.nvim_buf_get_changedtick(b) ~= expect_tick then
    return false, "buffer_changed"
  end
  return true, nil
end

-- ============================================================================
-- DIFF PREVIEW + APPLY
-- ============================================================================

local function unified_diff(original, proposed)
  local ok, diff = pcall(vim.diff, table.concat(original, "\n") .. "\n", table.concat(proposed, "\n") .. "\n", {
    algorithm = "histogram",
    ctxlen = 3,
    result_type = "unified",
  })
  if ok and diff and diff ~= "" then
    return vim.split(diff, "\n")
  end
  return vim.split(table.concat(proposed, "\n"), "\n")
end

-- One buffer edit => one undo step. The undo sequence is closed first so the
-- edit can never be glued to a previous change.
local function write_proposal(target, new_lines)
  local bufnr = target.bufnr
  pcall(vim.api.nvim_buf_call, bufnr, function()
    vim.cmd("let &undolevels = &undolevels")
  end)
  local ok, err = pcall(function()
    if target.kind == "replace" then
      if target.start_col ~= nil and target.end_col ~= nil then
        vim.api.nvim_buf_set_text(bufnr, target.start - 1, target.start_col, target.stop - 1, target.end_col, new_lines)
      else
        vim.api.nvim_buf_set_lines(bufnr, target.start - 1, target.stop, false, new_lines)
      end
    else
      vim.api.nvim_buf_set_lines(bufnr, target.start - 1, target.start - 1, false, new_lines)
    end
  end)
  return ok, err
end

local function verify_apply_policy(target, opts)
  opts = opts or {}
  if not opts.origin then
    return true, nil
  end
  local ok_p, policy = pcall(require, "coach.policy")
  if not ok_p or not policy.authorize_reopen then
    return true, nil
  end
  local auth = policy.authorize_reopen(opts.origin, {
    check_tick = true,
    check_current_root = true,
    float_buf = opts.float_buf,
  })
  if not auth.allowed then
    local reason_msg = policy.format_denial_reason and policy.format_denial_reason(auth.reason) or tostring(auth.reason)
    vim.notify("AI apply blocked by policy: " .. reason_msg, vim.log.levels.WARN, { title = "AI Policy" })
    return false, auth.reason
  end
  if
    not opts.skip_tick
    and target
    and type(target.changedtick) == "number"
    and target.bufnr
    and vim.api.nvim_buf_is_valid(target.bufnr)
  then
    if vim.api.nvim_buf_get_changedtick(target.bufnr) ~= target.changedtick then
      vim.notify("AI apply blocked: target buffer changed since request.", vim.log.levels.WARN, { title = "AI Policy" })
      return false, "target_changed"
    end
  end
  return true, nil
end

local function notify_rejected(reason)
  vim.notify(
    "AI apply rejected: " .. (REASONS[reason] or tostring(reason)) .. ". Nothing was changed.",
    vim.log.levels.WARN,
    { title = "AI Apply" }
  )
end

-- Registry of open previews (at most one is live at a time).
local sessions = {}
local next_session_id = 0

local function close_session(session, state)
  if session.state == "open" then
    session.state = state
  end
  sessions[session.id] = nil
  if session.win and vim.api.nvim_win_is_valid(session.win) then
    pcall(vim.api.nvim_win_close, session.win, true)
  end
end

--- Cancel every open preview. Used when the originating output is scrubbed.
function M.cancel_previews(_reason)
  local open = {}
  for _, session in pairs(sessions) do
    if session.state == "open" then
      table.insert(open, session)
    end
  end
  for _, session in ipairs(open) do
    close_session(session, "cancelled")
  end
  return #open
end

--- Number of previews that could still be confirmed (tests / diagnostics).
function M.open_previews()
  local n = 0
  for _, s in pairs(sessions) do
    if s.state == "open" then
      n = n + 1
    end
  end
  return n
end

--- Preview proposed lines against the target with a unified diff float.
--- Keys: a = apply, y = yank proposed, q/<Esc> = close.
--- Returns (true, nil, session) | (false, reason). session.confirm() does what `a` does.
function M.preview(target, proposed_lines, opts)
  opts = opts or {}
  if type(target) ~= "table" or type(proposed_lines) ~= "table" then
    return false, "no_target"
  end
  M.bind(target)

  local ok_pre, pre_err = verify_apply_policy(target, opts)
  if not ok_pre then
    return false, pre_err
  end

  -- The preview must show what will really be replaced: re-prove the binding now.
  local bound, why = M.check_binding(target, nil)
  if not bound then
    notify_rejected(why)
    return false, why
  end
  if type(target.changedtick) == "number" and vim.api.nvim_buf_get_changedtick(target.bufnr) ~= target.changedtick then
    notify_rejected("buffer_changed")
    return false, "buffer_changed"
  end

  local proposal = {}
  for i, l in ipairs(proposed_lines) do
    proposal[i] = tostring(l):gsub("\r$", "")
  end
  if target.kind == "replace" and #proposal == 0 then
    notify_rejected("empty_proposal")
    return false, "empty_proposal"
  end
  if target.kind == "replace" and vim.deep_equal(proposal, target.original) then
    notify_rejected("no_change")
    return false, "no_change"
  end

  -- Only one live preview at a time; a new one supersedes the old one.
  M.cancel_previews("superseded")

  local title = opts.title or " AI Apply "
  local diff_lines
  if target.kind == "replace" then
    diff_lines = unified_diff(target.original, proposal)
  else
    diff_lines = vim.list_extend({ "+" }, proposal)
  end

  local ui = require("utils.ui-helpers")
  local lines = {}
  vim.list_extend(lines, diff_lines)
  vim.list_extend(lines, { "", "---", "**`a`** apply | **`y`** yank | **`q`** close" })

  next_session_id = next_session_id + 1
  local session = {
    id = next_session_id,
    state = "open",
    target = target,
    proposal = proposal,
    tick = vim.api.nvim_buf_get_changedtick(target.bufnr),
  }

  function session.confirm()
    if session.state ~= "open" then
      notify_rejected("inactive")
      return false, "inactive"
    end
    local ok_now = verify_apply_policy(target, {
      origin = opts.origin,
      float_buf = session.buf,
      skip_tick = true, -- the stricter preview-tick check below applies
    })
    if not ok_now then
      close_session(session, "blocked")
      return false, "policy"
    end
    local ok_b, reason = M.check_binding(target, session.tick)
    if not ok_b then
      close_session(session, "rejected")
      notify_rejected(reason)
      return false, reason
    end
    -- Mark as consumed BEFORE writing so no re-entrant/double confirm can apply twice.
    session.state = "applied"
    local ok_w, err = write_proposal(target, proposal)
    close_session(session, "applied")
    if not ok_w then
      vim.notify("AI apply failed: " .. tostring(err), vim.log.levels.ERROR, { title = "AI Apply" })
      return false, "write_failed"
    end
    if target.kind == "replace" then
      vim.notify(
        string.format("Applied %d lines (replaced %d)", #proposal, target.stop - target.start + 1),
        vim.log.levels.INFO
      )
    else
      vim.notify(string.format("Inserted %d lines above line %d", #proposal, target.start), vim.log.levels.INFO)
    end
    return true, nil
  end

  function session.cancel()
    close_session(session, "cancelled")
  end

  sessions[session.id] = session

  local preview_buf, preview_win
  preview_buf, preview_win = ui.create_floating_window(lines, {
    title = title,
    filetype = "diff",
    extra_keymaps = {
      {
        key = "a",
        desc = "Apply",
        action = function()
          session.confirm()
        end,
      },
      {
        key = "y",
        desc = "Yank proposed",
        action = function()
          if session.state ~= "open" then
            return
          end
          local ok_now = verify_apply_policy(target, { origin = opts.origin, float_buf = preview_buf, skip_tick = true })
          if not ok_now then
            return
          end
          local text = table.concat(proposal, "\n")
          if not pcall(vim.fn.setreg, "+", text) then
            vim.fn.setreg('"', text)
          end
          vim.notify("Proposed code yanked to +", vim.log.levels.INFO)
        end,
      },
    },
  })
  session.buf, session.win = preview_buf, preview_win

  -- Closing the float by any route (q, <Esc>, :close, wipe) cancels the preview.
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = preview_buf,
    once = true,
    callback = function()
      if session.state == "open" then
        session.state = "cancelled"
      end
      sessions[session.id] = nil
    end,
  })
  return true, nil, session
end

-- ============================================================================
-- OFFER (route an AI response into the right flow)
-- ============================================================================

local function normal_window(prefer_buf)
  local function is_float(w)
    local ok, cfg = pcall(vim.api.nvim_win_get_config, w)
    return ok and cfg.relative ~= ""
  end
  local cur = vim.api.nvim_get_current_win()
  if not is_float(cur) then
    return cur
  end
  if prefer_buf and vim.api.nvim_buf_is_valid(prefer_buf) then
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if not is_float(w) and vim.api.nvim_win_get_buf(w) == prefer_buf then
        return w
      end
    end
  end
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if not is_float(w) then
      return w
    end
  end
  return cur
end

local function buf_filetype(bufnr)
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    return vim.bo[bufnr].filetype
  end
  return ""
end

-- Scratch output (generated unit tests): never touches the source buffer.
local function open_scratch(target, text, opts)
  local blocks, partial = M.code_blocks(text)
  local first = blocks[1] or partial
  local code = first and first.code or text
  if partial and not blocks[1] then
    vim.notify("Response ended inside a code fence; showing the partial output.", vim.log.levels.WARN)
  end
  local lines = split_proposal(code)
  local bufnr = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].filetype = opts.filetype or (first and first.lang) or buf_filetype(target.bufnr)
  vim.bo[bufnr].bufhidden = "hide"
  local win = normal_window(target.bufnr)
  local new_win
  vim.api.nvim_win_call(win, function()
    vim.cmd("vsplit")
    new_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(0, bufnr)
  end)
  -- like the original flow, focus lands in the scratch split
  if new_win and vim.api.nvim_win_is_valid(new_win) then
    vim.api.nvim_set_current_win(new_win)
  end
  vim.notify("Opened in scratch buffer — save where you want it", vim.log.levels.INFO)
  return true, nil, bufnr
end

--- Route an AI response into the right apply flow for a target.
--- kind "new" (or opts.open_buffer) opens a scratch buffer instead (e.g. unit tests).
--- Returns (true, nil, session_or_scratch_buf) | (false, reason).
function M.offer(target, text, opts)
  opts = opts or {}
  text = text or ""
  local scratch = opts.open_buffer or target.kind == "new"
  local ok_pre, pre_err = verify_apply_policy(target, {
    origin = opts.origin,
    float_buf = opts.float_buf,
    skip_tick = scratch, -- scratch output never edits the source buffer
  })
  if not ok_pre then
    return false, pre_err
  end

  if scratch then
    return open_scratch(target, text, opts)
  end

  local blocks, partial = M.code_blocks(text)
  if partial then
    notify_rejected("incomplete_response")
    return false, "incomplete_response"
  end

  local filetype = opts.filetype or buf_filetype(target.bufnr)

  if target.kind == "insert" then
    -- Docstrings/comments: a single block; a reply with no fence at all is used as-is.
    local code
    if #blocks == 0 then
      code = text
    else
      local blk, reason = M.choose_block(blocks, filetype)
      if not blk then
        notify_rejected(reason)
        return false, reason
      end
      code = blk.code
    end
    local lines = split_proposal(code)
    if #lines == 0 then
      notify_rejected("empty_proposal")
      return false, "empty_proposal"
    end
    return M.preview(target, lines, opts)
  end

  -- replace
  if #blocks == 0 then
    vim.notify("No code block found in response — showing raw text", vim.log.levels.WARN)
    local ui = require("utils.ui-helpers")
    ui.show_markdown(text, " AI Response ")
    return false, "no_code_block"
  end
  local blk, reason = M.choose_block(blocks, filetype)
  if not blk then
    notify_rejected(reason)
    return false, reason
  end
  local proposed = split_proposal(blk.code)
  if #proposed == 0 then
    notify_rejected("empty_proposal")
    return false, "empty_proposal"
  end
  return M.preview(target, proposed, opts)
end

return M
