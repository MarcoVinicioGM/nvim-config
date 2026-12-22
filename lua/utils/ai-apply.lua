-- utils/ai-apply.lua
-- Diff-preview apply: previews AI-proposed code as a unified diff and lets
-- you accept it into the buffer explicitly. Philosophy: AI proposes,
-- you accept.

local M = {}

-- ============================================================================
-- TARGET CAPTURE (what would this change replace / where would it go?)
-- ============================================================================

local lsp_ctx = require("utils.lsp-context")

-- Decide the apply target from the current mode/cursor.
-- kind: "replace" (selection or enclosing function) | "insert" (above cursor) | "new" (scratch buffer)
function M.get_target()
  local bufnr = vim.api.nvim_get_current_buf()
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local mode = vim.fn.mode()

  if mode == "v" or mode == "V" then
    local _, srow = unpack(vim.fn.getpos("v"))
    local _, erow = unpack(vim.fn.getpos("."))
    local start = math.min(srow, erow)
    local stop = math.max(srow, erow)
    local lines = vim.api.nvim_buf_get_lines(bufnr, start - 1, stop, true)
    vim.api.nvim_input("<Esc>")
    return { bufnr = bufnr, changedtick = tick, kind = "replace", start = start, stop = stop, original = lines }
  end

  local lnum = vim.api.nvim_win_get_cursor(0)[1]
  local range = lsp_ctx.enclosing_node_range(bufnr, lnum)
  if range then
    local lines = vim.api.nvim_buf_get_lines(bufnr, range.start - 1, range["end"], true)
    return { bufnr = bufnr, changedtick = tick, kind = "replace", start = range.start, stop = range["end"], original = lines }
  end

  return { bufnr = bufnr, changedtick = tick, kind = "insert", start = lnum, stop = lnum - 1, original = {} }
end

-- ============================================================================
-- CODE BLOCK EXTRACTION
-- ============================================================================

--- Extract fenced code blocks from a markdown response.
--- Returns list of { lang = string, code = string }
function M.code_blocks(text)
  local blocks = {}
  local lang = nil
  local buf = {}
  local inside = false
  for line in (text .. "\n"):gmatch("(.-)\n") do
    local fence = line:match("^%s*```%s*([%w+-]*)%s*$")
    if fence ~= nil then
      if inside then
        table.insert(blocks, { lang = lang ~= "" and lang or nil, code = table.concat(buf, "\n") })
        inside, buf = false, {}
      else
        inside, lang = true, fence
      end
    elseif inside then
      table.insert(buf, line)
    end
  end
  return blocks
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

local function apply_replace(target, new_lines)
  local bufnr = target.bufnr
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  vim.api.nvim_buf_set_lines(bufnr, target.start - 1, target.stop, false, new_lines)
  vim.notify(
    string.format("Applied %d lines (replaced %d)", #new_lines, target.stop - target.start + 1),
    vim.log.levels.INFO
  )
end

local function apply_insert(target, new_lines)
  local bufnr = target.bufnr
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  vim.api.nvim_buf_set_lines(bufnr, target.start - 1, target.start - 1, false, new_lines)
  vim.notify(string.format("Inserted %d lines above line %d", #new_lines, target.start), vim.log.levels.INFO)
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
    vim.notify("AI apply blocked by policy: " .. tostring(auth.reason), vim.log.levels.WARN, { title = "AI Policy" })
    return false, auth.reason
  end
  if target and type(target.changedtick) == "number" and target.bufnr and vim.api.nvim_buf_is_valid(target.bufnr) then
    if vim.api.nvim_buf_get_changedtick(target.bufnr) ~= target.changedtick then
      vim.notify("AI apply blocked: target buffer changed since request.", vim.log.levels.WARN, { title = "AI Policy" })
      return false, "target_changed"
    end
  end
  return true, nil
end

--- Preview proposed lines against the target with a unified diff float.
--- Keys: a = apply, y = yank proposed, q/<Esc> = close.
function M.preview(target, proposed_lines, opts)
  opts = opts or {}
  local ok_pre, pre_err = verify_apply_policy(target, opts)
  if not ok_pre then
    return false, pre_err
  end
  local title = opts.title or " AI Apply "
  local filetype = opts.filetype or vim.bo[target.bufnr].filetype

  local diff_lines
  if target.kind == "replace" then
    diff_lines = unified_diff(target.original, proposed_lines)
  else
    diff_lines = vim.list_extend({ "+" }, proposed_lines)
  end

  local ui = require("utils.ui-helpers")
  local lines = {}
  vim.list_extend(lines, diff_lines)
  vim.list_extend(lines, { "", "---", "**`a`** apply | **`y`** yank | **`q`** close" })

  local preview_buf, preview_win
  preview_buf, preview_win = ui.create_floating_window(lines, {
    title = title,
    filetype = "diff",
    extra_keymaps = {
      {
        key = "a",
        desc = "Apply",
        action = function()
          local ok_now = verify_apply_policy(target, { origin = opts.origin, float_buf = preview_buf })
          if not ok_now then
            if preview_win and vim.api.nvim_win_is_valid(preview_win) then
              vim.api.nvim_win_close(preview_win, true)
            end
            return
          end
          if target.kind == "replace" then
            apply_replace(target, proposed_lines)
          else
            apply_insert(target, proposed_lines)
          end
        end,
      },
      {
        key = "y",
        desc = "Yank proposed",
        action = function()
          local ok_now = verify_apply_policy(target, { origin = opts.origin, float_buf = preview_buf })
          if not ok_now then
            return
          end
          vim.fn.setreg("+", table.concat(proposed_lines, "\n"))
          vim.notify("Proposed code yanked to +", vim.log.levels.INFO)
        end,
      },
    },
  })
  return true, nil
end

--- Route an AI response into the right apply flow for a target.
--- kind "new" opens a scratch buffer instead (e.g. unit tests).
function M.offer(target, text, opts)
  opts = opts or {}
  local ok_pre, pre_err = verify_apply_policy(target, opts)
  if not ok_pre then
    return false, pre_err
  end
  local blocks = M.code_blocks(text)

  if opts.open_buffer or target.kind == "new" then
    local code = #blocks > 0 and blocks[1].code or text
    local lines = vim.split(code, "\n")
    -- strip leading/trailing blank lines
    while #lines > 0 and lines[1] == "" do
      table.remove(lines, 1)
    end
    while #lines > 0 and lines[#lines] == "" do
      table.remove(lines)
    end
    local bufnr = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.bo[bufnr].filetype = opts.filetype or (blocks[1] and blocks[1].lang) or vim.bo[target.bufnr].filetype
    vim.bo[bufnr].bufhidden = "hide"
    vim.cmd("vsplit")
    vim.api.nvim_win_set_buf(0, bufnr)
    vim.notify("Opened in scratch buffer — save where you want it", vim.log.levels.INFO)
    return
  end

  if target.kind == "insert" then
    -- Docstrings/comments: prefer a single block; otherwise whole text.
    local code = #blocks > 0 and blocks[1].code or text
    M.preview(target, vim.split(code, "\n"), opts)
    return
  end

  -- replace: use the block that looks like the full proposal (largest block)
  if #blocks == 0 then
    vim.notify("No code block found in response — showing raw text", vim.log.levels.WARN)
    local ui = require("utils.ui-helpers")
    ui.show_markdown(text, " AI Response ")
    return
  end
  table.sort(blocks, function(a, b)
    return #a.code > #b.code
  end)
  local proposed = vim.split(blocks[1].code, "\n")
  while #proposed > 0 and proposed[1] == "" do
    table.remove(proposed, 1)
  end
  while #proposed > 0 and proposed[#proposed] == "" do
    table.remove(proposed)
  end
  M.preview(target, proposed, opts)
end

return M
