-- coach/diff_coach.lua
-- Commit-time Socratic Diff Coach (<leader>md, v4 P11):
--   1. Async `vim.system({"git", "diff", "--cached", "--unified=3", "--", "*.cs"})`
--   2. CRLF-, space-, Unicode/quoted-path-, and rename-aware unified diff parser
--   3. Attributable findings only (no concatenated-fragment parsing, no regex linting, no Laya)
--   4. Shared Episode via coach/ladder.lua reducer (no private hint ladder; L2 logged!)
--   5. Single reusable Coach window via coach/ui.lua with keymaps from coach/keymaps.lua
--      (<CR> jump if index matches worktree else read-only staged view, [a] answer, [v] check,
--      [n] next hint, [j]/[p] (aliases ]/[) next/prev hunk, [d] doc, [k] capture,
--      [s] metadata-only handoff, [x] dismiss, [q]/<Esc> close & restore focus).

local M = {}

local rules = require("coach.rules")
local ladder = require("coach.ladder")
local ledger = require("coach.ledger")
local policy = require("coach.policy")
local keymaps = require("coach.keymaps")
local ui = require("coach.ui")

local state = {
  pending_queue_override = nil,
  review_seq = 0,
}

local function join_path(...)
  if vim and vim.fs and vim.fs.joinpath then
    return vim.fs.joinpath(...)
  end
  return table.concat({ ... }, "/")
end

function M.pending_queue_path()
  if state.pending_queue_override then
    return state.pending_queue_override
  end
  return join_path(ledger.get_dir(), "pending_diff_reviews.jsonl")
end

function M.set_pending_queue_path(path)
  state.pending_queue_override = path
end

function M._get_review_seq()
  return state.review_seq
end

function M.cancel_pending()
  state.review_seq = state.review_seq + 1
  return state.review_seq
end

local function json_encode(tbl)
  if vim and vim.json and vim.json.encode then
    return pcall(vim.json.encode, tbl)
  end
  return pcall(vim.fn.json_encode, tbl)
end

-- ==================== GIT PATH UNQUOTING & UNIFIED DIFF PARSER ====================

local ESCAPE_MAP = {
  a = "\a",
  b = "\b",
  f = "\f",
  n = "\n",
  r = "\r",
  t = "\t",
  v = "\v",
  ["\\"] = "\\",
  ['"'] = '"',
}

--- Unquote a git C-quoted path (handles spaces, UTF-8 octal \NNN bytes, \" and \\).
--- Passes unquoted paths through unchanged (stripping trailing \r).
function M.unquote_git_path(raw)
  if type(raw) ~= "string" then
    return ""
  end
  local s = raw:gsub("\r$", "")
  if #s >= 2 and s:sub(1, 1) == '"' and s:sub(-1) == '"' then
    local inner = s:sub(2, -2)
    local out = {}
    local i = 1
    local len = #inner
    while i <= len do
      local ch = inner:sub(i, i)
      if ch == "\\" and i < len then
        local oct = inner:sub(i + 1, i + 3)
        if oct:match("^[0-7][0-7][0-7]$") then
          table.insert(out, string.char(tonumber(oct, 8)))
          i = i + 4
        else
          local nxt = inner:sub(i + 1, i + 1)
          table.insert(out, ESCAPE_MAP[nxt] or nxt)
          i = i + 2
        end
      else
        table.insert(out, ch)
        i = i + 1
      end
    end
    return table.concat(out)
  end
  return s
end

local function strip_git_prefix(path, prefix)
  if path == "/dev/null" then
    return "/dev/null"
  end
  local unquoted = M.unquote_git_path(path)
  if unquoted == "/dev/null" then
    return "/dev/null"
  end
  if unquoted:sub(1, #prefix) == prefix then
    return unquoted:sub(#prefix + 1)
  end
  return unquoted
end

local function normalize_rel_path(path)
  if type(path) ~= "string" then
    return ""
  end
  local p = path:gsub("\\", "/"):gsub("\r$", "")
  p = p:gsub("^%./", "")
  return p
end

local function split_lines_strip_cr(text)
  if type(text) ~= "string" or text == "" then
    return {}, false
  end
  local has_crlf = text:find("\r\n", 1, true) ~= nil
  local normalized = text:gsub("\r\n", "\n")
  -- Drop a single trailing newline so file lines don't get a phantom empty final line.
  normalized = normalized:gsub("\n$", "")
  local lines = {}
  for line in (normalized .. "\n"):gmatch("(.-)\n") do
    table.insert(lines, (line:gsub("\r$", "")))
  end
  return lines, has_crlf
end

--- Parse `git diff --cached --unified=3 -- "*.cs"` output into BOTH file metadata (including
--- pure 100% renames without hunks) and hunks (with CRLF, spaces, Unicode, and rename metadata).
function M.parse_unified_diff_with_files(diff_text)
  if type(diff_text) ~= "string" or diff_text == "" then
    return { hunks = {}, files = {}, has_crlf = false }
  end

  local hunks = {}
  local files = {}
  local cur_file_entry = nil
  local cur_old_file = nil
  local cur_file = nil
  local cur_hunk = nil
  local cur_new_line = 0
  local cur_old_line = 0
  local any_crlf = diff_text:find("\r\n", 1, true) ~= nil

  local function ensure_file_entry()
    if not cur_file_entry then
      cur_file_entry = {
        old_file = nil,
        file = nil,
        renamed = false,
        similarity = nil,
        is_new = false,
        is_deleted = false,
        has_crlf = false,
        hunks = {},
      }
      table.insert(files, cur_file_entry)
    end
    return cur_file_entry
  end

  local normalized_text = diff_text:gsub("\r\n", "\n")
  for raw_line in (normalized_text .. "\n"):gmatch("(.-)\n") do
    local line_had_cr = raw_line:sub(-1) == "\r"
    local line = line_had_cr and raw_line:sub(1, -2) or raw_line
    if line_had_cr then
      any_crlf = true
    end

    if line:match("^diff %-%-git ") then
      cur_file_entry = {
        old_file = nil,
        file = nil,
        renamed = false,
        similarity = nil,
        is_new = false,
        is_deleted = false,
        has_crlf = false,
        hunks = {},
      }
      table.insert(files, cur_file_entry)
      cur_old_file = nil
      cur_file = nil
      cur_hunk = nil
    elseif line:match("^similarity index (%d+)%%") then
      local fe = ensure_file_entry()
      fe.similarity = tonumber(line:match("^similarity index (%d+)%%"))
    elseif line:match("^new file mode ") then
      local fe = ensure_file_entry()
      fe.is_new = true
    elseif line:match("^deleted file mode ") then
      local fe = ensure_file_entry()
      fe.is_deleted = true
    elseif line:match("^rename from ") then
      local fe = ensure_file_entry()
      fe.old_file = normalize_rel_path(M.unquote_git_path(line:sub(13)))
      fe.renamed = true
      cur_old_file = fe.old_file
    elseif line:match("^rename to ") then
      local fe = ensure_file_entry()
      fe.file = normalize_rel_path(M.unquote_git_path(line:sub(11)))
      fe.renamed = true
      cur_file = fe.file
    elseif line:match("^%-%-%- ") then
      -- Git appends a trailing tab to `---`/`+++` header lines when paths contain spaces.
      local raw_minus = line:sub(5):gsub("\t+$", "")
      local minus_file = strip_git_prefix(raw_minus, "a/")
      local fe = ensure_file_entry()
      if minus_file == "/dev/null" then
        fe.is_new = true
      else
        cur_old_file = normalize_rel_path(minus_file)
        if not fe.old_file then
          fe.old_file = cur_old_file
        end
      end
      cur_hunk = nil
    elseif line:match("^%+%+%+ ") then
      -- Git appends a trailing tab to `---`/`+++` header lines when paths contain spaces.
      local raw_plus = line:sub(5):gsub("\t+$", "")
      local plus_file = strip_git_prefix(raw_plus, "b/")
      local fe = ensure_file_entry()
      if plus_file == "/dev/null" then
        fe.is_deleted = true
        cur_file = nil
      else
        cur_file = normalize_rel_path(plus_file)
        fe.file = cur_file
        if fe.old_file and fe.old_file ~= fe.file then
          fe.renamed = true
        end
      end
      cur_hunk = nil
    else
      local old_start, old_count, new_start, new_count, header =
        line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@%s*(.*)$")
      if new_start and cur_file then
        local os_num = tonumber(old_start) or 1
        local oc_num = (old_count ~= "" and tonumber(old_count)) or 1
        local ns = tonumber(new_start) or 1
        local nc = (new_count ~= "" and tonumber(new_count)) or 1
        local fe = ensure_file_entry()
        if any_crlf then
          fe.has_crlf = true
        end
        cur_old_line = os_num
        cur_new_line = ns
        cur_hunk = {
          file = cur_file,
          old_file = fe.old_file or cur_old_file or cur_file,
          renamed = fe.renamed == true,
          similarity = fe.similarity,
          is_new = fe.is_new == true,
          has_crlf = any_crlf,
          old_start = os_num,
          old_count = oc_num,
          new_start = ns,
          new_count = nc,
          header = header or "",
          added_lines = {},
          removed_lines = {},
          context_lines = {},
          raw_lines = { line },
          findings = {},
          triage = nil,
          episode = nil,
        }
        table.insert(hunks, cur_hunk)
        table.insert(fe.hunks, cur_hunk)
      elseif cur_hunk then
        local prefix = line:sub(1, 1)
        if prefix == "\\" then
          -- "\ No newline at end of file" — preserve raw line without shifting line counters.
          table.insert(cur_hunk.raw_lines, line)
        elseif prefix == "+" then
          table.insert(cur_hunk.added_lines, { lnum = cur_new_line, text = line:sub(2) })
          table.insert(cur_hunk.raw_lines, line)
          cur_new_line = cur_new_line + 1
        elseif prefix == " " then
          table.insert(cur_hunk.context_lines, { lnum = cur_new_line, text = line:sub(2) })
          table.insert(cur_hunk.raw_lines, line)
          cur_new_line = cur_new_line + 1
          cur_old_line = cur_old_line + 1
        elseif prefix == "-" then
          table.insert(cur_hunk.removed_lines, { lnum = cur_old_line, text = line:sub(2) })
          table.insert(cur_hunk.raw_lines, line)
          cur_old_line = cur_old_line + 1
        end
      end
    end
  end

  return { hunks = hunks, files = files, has_crlf = any_crlf }
end

--- Parse `git diff --cached --unified=3 -- "*.cs"` output into hunks.
--- Returns list of hunks with CRLF stripped, unquoted Unicode/spaced paths, and rename metadata.
function M.parse_unified_diff(diff_text)
  return M.parse_unified_diff_with_files(diff_text).hunks
end

-- ==================== INDEX VS WORKTREE COMPARISON ====================

--- Compare a staged hunk's new-side lines (added + context) against worktree file lines.
--- Returns matches (boolean), reason (string|nil).
--- Never guesses or silently jumps to a shifted working-tree line after partial staging.
function M.hunk_matches_worktree(hunk, worktree_lines, index_lines)
  if type(hunk) ~= "table" or type(worktree_lines) ~= "table" then
    return false, "missing_worktree"
  end

  -- Check every new-side line (context + added) at its exact staged 1-indexed line number.
  for _, item in ipairs(hunk.context_lines or {}) do
    local wt = worktree_lines[item.lnum]
    if wt == nil or wt:gsub("\r$", "") ~= (item.text or ""):gsub("\r$", "") then
      return false, "worktree_differs_at_context"
    end
  end
  for _, item in ipairs(hunk.added_lines or {}) do
    local wt = worktree_lines[item.lnum]
    if wt == nil or wt:gsub("\r$", "") ~= (item.text or ""):gsub("\r$", "") then
      return false, "worktree_differs_at_added"
    end
  end

  -- If index_lines were supplied, also verify the target line count matches around the hunk.
  if type(index_lines) == "table" and #index_lines ~= #worktree_lines then
    return false, "index_worktree_line_count_differs"
  end

  return true, nil
end

local function read_worktree_lines(abs_path)
  if type(abs_path) ~= "string" or abs_path == "" then
    return nil
  end
  local f = io.open(abs_path, "rb")
  if not f then
    return nil
  end
  local content = f:read("*a")
  f:close()
  local lines = split_lines_strip_cr(content)
  return lines
end

--- Open a read-only buffer containing the staged (index) version of `hunk.file`.
--- Checks review generation token so stale async callbacks stay closed.
function M.open_staged_readonly(hunk, repo_root, opts)
  opts = opts or {}
  local cb = opts.on_done or function() end
  if not hunk or not hunk.file or hunk.file == "" then
    cb(nil, "missing_file")
    return false
  end
  local req_seq = opts.review_seq or state.review_seq
  local target_line = opts.target_line or hunk.new_start or 1

  local function finish_with_content(content, err)
    if req_seq ~= state.review_seq then
      cb(nil, "stale_callback")
      return
    end
    if err or type(content) ~= "string" then
      vim.notify("Coach Diff: cannot load staged index view (" .. tostring(err or "unknown") .. ")", vim.log.levels.WARN)
      cb(nil, err or "staged_read_failed")
      return
    end
    local lines = split_lines_strip_cr(content)
    ui.close_for_external_ui("open_staged_readonly")
    local buf = vim.api.nvim_create_buf(true, true)
    pcall(vim.api.nvim_buf_set_name, buf, "[Staged] " .. hunk.file)
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].swapfile = false
    vim.bo[buf].undofile = false
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].filetype = "cs"
    vim.bo[buf].modifiable = false
    vim.bo[buf].readonly = true
    vim.api.nvim_set_current_buf(buf)
    local safe_line = math.max(1, math.min(target_line, math.max(1, #lines)))
    pcall(vim.api.nvim_win_set_cursor, 0, { safe_line, 0 })
    cb({ buf = buf, line = safe_line, readonly = true }, nil)
  end

  if opts.index_content ~= nil then
    finish_with_content(opts.index_content, nil)
    return true
  end

  vim.system(
    { "git", "show", ":" .. hunk.file },
    { text = true, cwd = repo_root },
    vim.schedule_wrap(function(obj)
      if not obj or obj.code ~= 0 then
        local err = (obj and obj.stderr and obj.stderr ~= "") and vim.trim(obj.stderr) or "git show failed"
        finish_with_content(nil, err)
        return
      end
      finish_with_content(obj.stdout or "", nil)
    end)
  )
  return true
end

-- ==================== ATTRIBUTABLE FINDING MATCHING (NO CONCATENATED PARSING) ====================

local function count_nontrivial_added(added_lines)
  local count = 0
  for _, item in ipairs(added_lines or {}) do
    local t = vim.trim((item.text or ""):gsub("\r$", ""))
    if t ~= "" and not t:match("^//") and not t:match("^using%s+[%w_%.]+%s*;") and t ~= "{" and t ~= "}" then
      count = count + 1
    end
  end
  return count
end

--- Filter attributable analyzer findings strictly onto each hunk's real staged added lines.
--- Never concatenates added fragments as a program and never runs regex linting.
function M.scan_hunks(hunks, opts)
  opts = opts or {}
  local supplied = opts.findings or {}
  local flagged = {}
  local ambiguous = {}

  for _, hunk in ipairs(hunks or {}) do
    if #(hunk.added_lines or {}) > 0 then
      local added_by_lnum = {}
      for _, item in ipairs(hunk.added_lines) do
        added_by_lnum[item.lnum] = item
      end

      local matched = {}
      local seen_key = {}

      local function consider_finding(f)
        if type(f) ~= "table" then
          return
        end
        local f_file = f.file and normalize_rel_path(f.file) or hunk.file
        if f_file ~= normalize_rel_path(hunk.file) then
          return
        end
        local lnum = tonumber(f.lnum)
        if not lnum or not added_by_lnum[lnum] then
          return
        end
        local rid = f.rule_id
        if not rid or not rules.get(rid) then
          return
        end
        local key = tostring(rid) .. ":" .. tostring(lnum) .. ":" .. tostring(f.col or 0)
        if seen_key[key] then
          return
        end
        seen_key[key] = true
        table.insert(matched, {
          rule_id = rid,
          original_code = f.original_code,
          habit = (rules.get(rid) and rules.get(rid).habit) or f.habit or "general",
          lnum = lnum, -- 1-indexed staged line
          col = tonumber(f.col) or 0,
          message = f.message,
          source = f.source or "analyzer",
          symbol = f.symbol,
        })
      end

      for _, f in ipairs(hunk.findings or {}) do
        consider_finding(f)
      end
      for _, f in ipairs(supplied) do
        consider_finding(f)
      end

      hunk.findings = matched
      if #hunk.findings > 0 then
        hunk.triage = { source = "analyzer", decision = "review" }
        table.insert(flagged, hunk)
      elseif count_nontrivial_added(hunk.added_lines) >= 3 then
        table.insert(ambiguous, hunk)
      end
    end
  end

  return flagged, ambiguous
end

-- ==================== HEURISTIC HUNK TRIAGE ====================

local function heuristic_triage(hunk)
  local nontrivial = count_nontrivial_added(hunk.added_lines)
  if nontrivial >= 12 then
    return {
      source = "heuristic",
      decision = "review",
      question = "This staged hunk adds substantial new logic ("
        .. nontrivial
        .. " lines). Which edge case, null input, or failure path could break an invariant here?",
    }
  end
  return { source = "heuristic", decision = "skip" }
end

--- Deterministically triage ambiguous hunks using local line-count heuristics (no background inference).
function M.triage_hunks(ambiguous, cb)
  if not ambiguous or #ambiguous == 0 then
    cb({})
    return
  end

  local kept = {}
  for _, h in ipairs(ambiguous) do
    local t = heuristic_triage(h)
    h.triage = t
    if t.decision == "review" then
      table.insert(kept, h)
    end
  end
  cb(kept)
end

-- ==================== METADATA-ONLY DIFF HANDOFF (PHASE 4 BRIDGE) ====================

--- Build a strictly metadata-only diff handoff payload (zero source code, zero diff text, zero paths, zero free-form request).
function M.build_handoff_payload(hunks, project_root, event_id)
  local rule_ids = {}
  local seen = {}
  local total_findings = 0
  for _, h in ipairs(hunks or {}) do
    for _, f in ipairs(h.findings or {}) do
      total_findings = total_findings + 1
      if f.rule_id and policy.is_valid_rule_id(f.rule_id) and not seen[f.rule_id] then
        seen[f.rule_id] = true
        table.insert(rule_ids, f.rule_id)
      end
    end
  end
  table.sort(rule_ids)

  local mode = ladder.get_mode({ path = project_root })
  if mode ~= "study" and mode ~= "work" then
    mode = "study"
  end

  return {
    schema_version = 1,
    event_id = (type(event_id) == "string" and event_id:match("^[A-Za-z0-9_%-]+$")) and event_id
      or ("diff-" .. tostring(os.time())),
    ts = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    project_hash = policy.project_hash(project_root),
    mode = mode,
    hunk_count = #(hunks or {}),
    finding_count = total_findings,
    rule_ids = rule_ids,
    status = "pending_sync",
  }
end

--- Record a metadata-only pending diff review hand-off locally (offline queue).
--- ZERO source code, ZERO snippets, ZERO raw file paths, ZERO free-form request text.
function M.record_pending_handoff(hunks, project_root)
  local auth = policy.authorize_capture({ project_root = project_root })
  if not auth.allowed then
    return nil, auth.reason
  end

  local payload = M.build_handoff_payload(hunks, auth.origin.canonical_root or project_root)
  local top_rule = payload.rule_ids[1] or "DIFF_REVIEW"

  local rec = ledger.record({
    mode = payload.mode,
    event_type = "diff_review",
    rule_id = top_rule,
    habit_category = "general",
    level = 1,
    max_level_viewed = 1,
    outcome = "pending_handoff",
    hunk_count = payload.hunk_count,
    finding_count = payload.finding_count,
    project_root = auth.origin.canonical_root or project_root,
  })
  if rec and rec.event_id then
    payload.event_id = rec.event_id
  end

  local ok_val, val_err, clean_payload = policy.validate_handoff_record(payload)
  if not ok_val or not clean_payload then
    return nil, val_err or "invalid_handoff"
  end

  local ok_enc, encoded = json_encode(clean_payload)
  if ok_enc then
    local path = M.pending_queue_path()
    local dir = path:match("^(.*)[/\\][^/\\]+$")
    if dir and vim and vim.fn and vim.fn.mkdir then
      pcall(vim.fn.mkdir, dir, "p")
    end
    local line = encoded .. "\n"
    local uv = vim and vim.uv
    if uv and uv.fs_open and uv.fs_write and uv.fs_close then
      uv.fs_open(path, "a", 420, function(open_err, fd)
        if open_err or not fd then
          return
        end
        uv.fs_write(fd, line, -1, function()
          uv.fs_close(fd, function() end)
        end)
      end)
    else
      local f = io.open(path, "a")
      if f then
        f:write(line)
        f:close()
      end
    end
  end

  return clean_payload, nil
end

--- Post a metadata-only diff handoff request via coach.bridge; falls back to local queue offline.
function M.send_handoff(hunks, project_root, cb)
  cb = cb or function() end
  local auth = policy.authorize_capture({ project_root = project_root })
  if not auth.allowed then
    cb({
      ok = false,
      online = false,
      queued = false,
      blocked = true,
      error = auth.reason,
    })
    return nil, auth.reason
  end

  local payload = M.build_handoff_payload(hunks, auth.origin.canonical_root or project_root)
  local top_rule = payload.rule_ids[1] or "DIFF_REVIEW"

  local rec = ledger.record({
    mode = payload.mode,
    event_type = "diff_review",
    rule_id = top_rule,
    habit_category = "general",
    level = 1,
    max_level_viewed = 1,
    outcome = "pending_handoff",
    hunk_count = payload.hunk_count,
    finding_count = payload.finding_count,
    project_root = auth.origin.canonical_root or project_root,
  })
  if rec and rec.event_id then
    payload.event_id = rec.event_id
  end

  local ok_b, bridge = pcall(require, "coach.bridge")
  if not ok_b or not bridge.post_diff_handoff then
    M.record_pending_handoff(hunks, project_root)
    cb({
      ok = false,
      online = false,
      queued = true,
      event_id = payload.event_id,
      hunk_count = payload.hunk_count,
      finding_count = payload.finding_count,
    })
    return payload
  end

  bridge.post_diff_handoff(payload, { origin = auth.origin }, function(res)
    res = res or { ok = false, online = false, queued = true, event_id = payload.event_id }
    res.hunk_count = payload.hunk_count
    res.finding_count = payload.finding_count
    cb(res)
  end)
  return payload
end

-- ==================== SHARED EPISODE & SINGLE-WINDOW REVIEW ====================

local function first_staged_lnum(hunk, primary)
  return (primary and primary.lnum)
    or (hunk.added_lines and hunk.added_lines[1] and hunk.added_lines[1].lnum)
    or hunk.new_start
    or 1
end

local function ensure_hunk_episode(hunk, project_root, opts)
  opts = opts or {}
  if type(hunk.episode) == "table" and hunk.episode.episode_id then
    return hunk.episode
  end
  local primary = hunk.findings and hunk.findings[1] or nil
  local rule_id = (primary and primary.rule_id) or "DIFF_REVIEW"
  local lnum0 = math.max(0, first_staged_lnum(hunk, primary) - 1)
  local end_lnum0 = math.max(lnum0, lnum0 + math.max(0, #(hunk.added_lines or {}) - 1))
  local ep = ladder.new_episode({
    rule_id = rule_id,
    original_code = primary and primary.original_code or nil,
    origin = "review",
    cued = primary ~= nil,
    source = (primary and primary.source) or "review",
    bufnr = 0,
    file_hash = policy.project_hash(tostring(project_root or "") .. ":" .. tostring(hunk.file or "")),
    project_root = project_root,
    lnum = lnum0,
    end_lnum = end_lnum0,
    mode = opts.mode,
    now = opts.now,
  })
  hunk.episode = ep
  return ep
end

--- Open staged diff review inside the SINGLE reusable Coach window (`coach/ui.lua`),
--- driven by shared `coach/ladder.lua` episodes and `coach/keymaps.lua` review actions.
function M.open_review_for_hunks(review_hunks, all_hunk_count, project_root, opts)
  opts = opts or {}
  local current_idx = 1
  local review_seq = state.review_seq + 1
  state.review_seq = review_seq
  local last_view_seq = nil
  local private_preds = {} -- [episode_id] = { first_prediction, first_mechanism } (memory only!)

  local render
  render = function(notice)
    if review_seq ~= state.review_seq then
      return
    end
    if #review_hunks == 0 then
      ui.close_window("review_empty")
      vim.notify("Coach Diff: all hunks reviewed/dismissed.", vim.log.levels.INFO)
      return
    end

    current_idx = math.max(1, math.min(current_idx, #review_hunks))
    local hunk = review_hunks[current_idx]
    local primary = hunk.findings and hunk.findings[1] or nil
    local rule = primary and rules.get(primary.rule_id) or nil
    local ep = ensure_hunk_episode(hunk, project_root, opts)
    local mode = ladder.get_mode({ path = project_root })

    -- Open/view via shared reducer (logs L1 once per episode; monotonic max_level_viewed & assistance).
    ladder.reduce(ep, { type = "open", mode = mode, now = opts.now })
    local lvl = math.max(1, math.min(ep.view_level or 1, 3))

    local basename = (hunk.file or ""):match("[^/\\]+$") or hunk.file or "?"
    local lines = {}

    -- Neutral title before L3: zero rule code/topic/title leak!
    local title
    if lvl < 3 then
      title = string.format(" Coach Review (%d/%d) · L%d ", current_idx, #review_hunks, lvl)
    elseif rule then
      title = string.format(" Coach Review (%d/%d) · L%d/3 · %s ", current_idx, #review_hunks, lvl, rule.id)
    else
      title = string.format(" Coach Review (%d/%d) · L%d ", current_idx, #review_hunks, lvl)
    end

    -- Question FIRST (Strategy §4).
    if rule then
      if lvl >= 3 then
        table.insert(lines, string.format("# %s — %s", rule.id, rule.title))
        table.insert(lines, "")
      end
      local body = rule.levels[lvl] or rule.levels[1] or ""
      for _, l in ipairs(vim.split(body, "\n")) do
        table.insert(lines, l)
      end
      if lvl >= 3 and rule.doc_url then
        table.insert(lines, "")
        table.insert(lines, string.format("**Official Doc:** [%s](%s)", rule.doc_title or rule.id, rule.doc_url))
      end
      if #(hunk.findings or {}) > 1 then
        table.insert(lines, "")
        table.insert(lines, string.format("_+%d additional finding(s) in this hunk._", #hunk.findings - 1))
      end
    else
      local q = (hunk.triage and hunk.triage.question)
        or "Review this staged C# hunk: what edge case, null input, or exception path could break?"
      table.insert(lines, q)
      if lvl >= 2 then
        table.insert(lines, "")
        table.insert(lines, "Trace the caller-visible state and each early-exit or exception path in this hunk.")
      end
      if lvl >= 3 then
        table.insert(lines, "")
        table.insert(
          lines,
          "**Official Doc:** [C# coding conventions](https://learn.microsoft.com/en-us/dotnet/csharp/fundamentals/coding-style/coding-conventions)"
        )
      end
    end

    table.insert(lines, "")
    local meta_parts = {
      string.format("**File:** `%s`", basename),
      string.format("**Staged Line:** `%d`", first_staged_lnum(hunk, primary)),
      string.format("**Hunks:** `%d`", all_hunk_count),
    }
    if hunk.renamed and hunk.old_file then
      local old_base = hunk.old_file:match("[^/\\]+$") or hunk.old_file
      table.insert(meta_parts, string.format("**Renamed:** `%s → %s`", old_base, basename))
    end
    if hunk.has_crlf then
      table.insert(meta_parts, "**EOL:** `CRLF`")
    end
    table.insert(lines, table.concat(meta_parts, " | "))

    table.insert(lines, "")
    table.insert(lines, "### Added Lines Preview (Index)")
    table.insert(lines, "```csharp")
    local max_preview = math.min(#(hunk.added_lines or {}), 18)
    for i = 1, max_preview do
      local item = hunk.added_lines[i]
      table.insert(lines, string.format("%4d | %s", item.lnum, item.text))
    end
    if #(hunk.added_lines or {}) > max_preview then
      table.insert(lines, string.format("... (%d more added lines)", #hunk.added_lines - max_preview))
    end
    table.insert(lines, "```")

    if notice and notice ~= "" then
      vim.list_extend(lines, { "", "---", "", notice })
    end

    -- One concise status line + footer.
    local status_parts = {
      string.format("**Mode:** `%s`", mode),
      string.format("**Level:** `L%d`", lvl),
      string.format("**Max Viewed:** `L%d`", ep.max_level_viewed or lvl),
      string.format("**Assistance:** `%s`", ep.assistance or "unobserved"),
      string.format("**Check:** `%s`", ep.last_check or "none"),
    }
    local footer_str = " <CR> open | [a] answer | [v] check | [n] next | [j]/[p] hunk | [d] doc | [k] capture | [s] handoff | [x] dismiss | [q] close "
    vim.list_extend(lines, {
      "",
      "---",
      table.concat(status_parts, " | "),
      "**Keys:** <CR> open staged/file | [a] answer | [v] check | [n] next hint | [j]/[p] (aliases ]/[) hunk | [d] doc | [k] capture | [s] handoff | [x] dismiss | [q] close",
    })

    local handlers = {
      ["<CR>"] = function()
        local target_file = project_root and join_path(project_root, hunk.file) or hunk.file
        local target_line = first_staged_lnum(hunk, primary)
        local wt_lines = read_worktree_lines(target_file)
        local matches, mismatch_reason = M.hunk_matches_worktree(hunk, wt_lines)

        if wt_lines and matches then
          -- Close Coach window cleanly before opening the target file.
          state.review_seq = state.review_seq + 1
          ui.close_for_external_ui("diff_jump")
          vim.cmd("edit " .. vim.fn.fnameescape(target_file))
          pcall(vim.api.nvim_win_set_cursor, 0, { math.max(1, target_line), 0 })
          return
        end

        -- Index and worktree differ (partial staging / rename / missing): open read-only staged view!
        local open_seq = state.review_seq
        M.open_staged_readonly(hunk, project_root, {
          review_seq = open_seq,
          target_line = target_line,
          on_done = function(_, err)
            if err and err ~= "stale_callback" then
              vim.notify(
                "Coach Diff: worktree differs (" .. tostring(mismatch_reason) .. ") and staged view failed: " .. tostring(err),
                vim.log.levels.WARN
              )
            end
          end,
        })
      end,

      a = function()
        vim.ui.input({ prompt = "Prediction (expected behavior, or 'I don't know yet'): " }, function(pred)
          if not pred or vim.trim(pred) == "" then
            return
          end
          vim.ui.input({ prompt = "Mechanism (which line / why): " }, function(mech)
            local clean_pred = vim.trim(pred)
            local clean_mech = (type(mech) == "string") and vim.trim(mech) or ""
            if not private_preds[ep.episode_id] then
              private_preds[ep.episode_id] = {
                first_prediction = clean_pred,
                first_mechanism = clean_mech,
              }
            end
            ladder.reduce(ep, {
              type = "attempt",
              has_prediction = true,
              has_mechanism = (clean_mech ~= ""),
              verdict = "not_run",
              mode = mode,
              now = opts.now,
            })
            render("**Prediction committed** _(kept privately in memory only)_.")
          end)
        end)
      end,

      v = function()
        local check_items = {
          { id = "test", label = "test — unit test run" },
          { id = "debugger", label = "debugger — stepped with breakpoint" },
          { id = "docs", label = "docs — checked official reference (leaves execution unrun)" },
          { id = "self_report", label = "self-report — reasoned without running" },
        }
        local check_labels = {}
        for _, it in ipairs(check_items) do
          table.insert(check_labels, it.label)
        end
        vim.ui.select(check_labels, { prompt = "How did you check this staged hunk?" }, function(c_choice, c_idx)
          if not c_choice then
            return
          end
          local check_kind = (check_items[c_idx] and check_items[c_idx].id) or "self_report"
          local verdict_items = {
            { id = "matched", label = "matched — observation matched prediction" },
            { id = "contradicted", label = "contradicted — observation contradicted prediction" },
            { id = "not_run", label = "not_run — not verified yet" },
          }
          local verdict_labels = {}
          for _, it in ipairs(verdict_items) do
            table.insert(verdict_labels, it.label)
          end
          vim.ui.select(verdict_labels, { prompt = "Did your prediction match?" }, function(v_choice, v_idx)
            if not v_choice then
              return
            end
            local verdict = (verdict_items[v_idx] and verdict_items[v_idx].id) or "not_run"
            ladder.reduce(ep, {
              type = "observe_check",
              check = check_kind,
              execution = "not_run",
              verdict = verdict,
              mode = mode,
              now = opts.now,
            })
            render(string.format("**Check recorded:** `%s` (`%s`).", check_kind, verdict))
          end)
        end)
      end,

      n = function()
        local cur_lvl = math.max(1, math.min(ep.view_level or 1, 3))
        if cur_lvl >= 3 then
          render("_Already at L3 in staged review. Press `[d]` for docs or `[s]` to queue Study Studio handoff._")
          return
        end
        local next_lvl = cur_lvl + 1
        local res = ladder.reduce(ep, {
          type = "escalate",
          level = next_lvl,
          mode = mode,
          rule = rule,
          now = opts.now,
        })
        if res.denied then
          render("**Blocked:** " .. tostring(res.message or res.reason))
        else
          render()
        end
      end,

      j = function()
        current_idx = (current_idx % #review_hunks) + 1
        render()
      end,

      p = function()
        current_idx = ((current_idx - 2) % #review_hunks) + 1
        render()
      end,

      d = function()
        local target_url = (rule and rule.doc_url)
          or "https://learn.microsoft.com/en-us/dotnet/csharp/fundamentals/coding-style/coding-conventions"
        if rules.is_verified_url and not rules.is_verified_url(target_url) then
          render("**Doc Open Blocked:** unverified_catalog_url")
          return
        end
        local auth = policy.authorize_open_url(target_url, { path = project_root })
        if not auth.allowed then
          render("**Doc Open Blocked:** " .. tostring(auth.reason))
          return
        end
        ladder.reduce(ep, { type = "disclose_docs", now = opts.now })
        vim.ui.open(auth.url)
        render()
      end,

      k = function()
        local ok_cap, capture = pcall(require, "coach.capture")
        if ok_cap and capture.capture_rule and rule then
          local entry, cap_err = capture.capture_rule(rule, ep)
          if entry then
            render(string.format("**Captured:** `%s` queued in local `concept_inbox.jsonl`.", entry.symbol))
          else
            render("_Capture skipped: " .. tostring(cap_err or "unmapped_concept") .. "._")
          end
        else
          render("_No mapped catalog concept for this hunk (zero raw source persisted)._")
        end
      end,

      s = function()
        local captured_view_seq = last_view_seq
        local captured_review_seq = review_seq
        render("_Sending metadata-only diff handoff to Study Studio..._")
        captured_view_seq = last_view_seq
        M.send_handoff(review_hunks, project_root, function(res)
          -- Stale callback guard: NEVER reopen a closed window or overwrite another view!
          if captured_review_seq ~= state.review_seq or not ui.is_window_open("review", captured_view_seq) then
            return
          end
          if res and res.online and res.handoff_id then
            render(
              string.format(
                "**Study Studio handoff sent:** `handoff_id = %s` (metadata-only: `%d` hunk(s), `%d` finding(s)).",
                res.handoff_id,
                res.hunk_count or #review_hunks,
                res.finding_count or 0
              )
            )
          elseif res and res.blocked then
            render("**Handoff blocked by policy:** `" .. tostring(res.error or "denied") .. "`.")
          else
            render(
              string.format(
                "**Queued locally (Study Studio offline):** metadata-only handoff `%s` queued for replay (`%d` hunk(s), `%d` finding(s)).",
                (res and res.event_id) or "pending",
                (res and res.hunk_count) or #review_hunks,
                (res and res.finding_count) or 0
              )
            )
          end
        end)
      end,

      x = function()
        ladder.reduce(ep, {
          type = "terminate",
          terminal_state = "dismissed_known",
          reason = "review_dismiss",
          now = opts.now,
        })
        table.remove(review_hunks, current_idx)
        render()
      end,

      q = function()
        state.review_seq = state.review_seq + 1
        ui.close_window("user_closed")
      end,
    }

    local view = ui.show_view({
      surface = "review",
      title = title,
      footer = footer_str,
      lines = lines,
      filetype = "markdown",
      handlers = handlers,
      on_close = function(reason)
        state.review_seq = state.review_seq + 1
        ui.close_window(reason or "user_closed")
      end,
    })
    last_view_seq = view.view_seq
  end

  render()
  return review_seq
end

-- ==================== PUBLIC ENTRYPOINT (<leader>md) ====================

local function resolve_git_root(cwd)
  if vim and vim.fs and vim.fs.root then
    local ok, root = pcall(vim.fs.root, cwd or 0, ".git")
    if ok and root then
      return root
    end
  end
  return nil
end

function M.review_staged(opts)
  opts = opts or {}
  local cwd = opts.cwd or (vim.fn.expand("%:p:h") ~= "" and vim.fn.expand("%:p:h") or vim.fn.getcwd())
  local git_root = resolve_git_root(cwd)

  local req_seq = state.review_seq + 1
  state.review_seq = req_seq

  vim.system(
    { "git", "rev-parse", "--show-toplevel" },
    { text = true, cwd = git_root or cwd },
    vim.schedule_wrap(function(rev)
      if req_seq ~= state.review_seq then
        return
      end
      if not rev or rev.code ~= 0 then
        vim.notify("Coach Diff: not inside a git repository.", vim.log.levels.INFO, { title = "Coach Diff" })
        if opts.on_done then
          opts.on_done(nil, "not_git_repo")
        end
        return
      end

      local repo_root = vim.trim((rev.stdout or ""):gsub("\r$", ""))
      if repo_root == "" then
        repo_root = git_root or cwd
      end

      vim.system(
        { "git", "diff", "--cached", "--unified=3", "--", "*.cs" },
        { text = true, cwd = repo_root },
        vim.schedule_wrap(function(obj)
          if req_seq ~= state.review_seq then
            return
          end
          if not obj or obj.code ~= 0 then
            local err = (obj and obj.stderr and obj.stderr ~= "") and vim.trim(obj.stderr) or "git diff --cached failed"
            vim.notify("Coach Diff: " .. err, vim.log.levels.WARN, { title = "Coach Diff" })
            if opts.on_done then
              opts.on_done(nil, err)
            end
            return
          end

          local diff_text = obj.stdout or ""
          if vim.trim(diff_text) == "" then
            vim.notify(
              "Coach Diff: no staged C# (*.cs) changes to review. Stage files with `git add` first.",
              vim.log.levels.INFO,
              { title = "Coach Diff" }
            )
            if opts.on_done then
              opts.on_done({}, nil)
            end
            return
          end

          local parsed = M.parse_unified_diff_with_files(diff_text)
          local hunks = parsed.hunks
          if #hunks == 0 then
            local renamed_only = 0
            for _, f in ipairs(parsed.files) do
              if f.renamed then
                renamed_only = renamed_only + 1
              end
            end
            if renamed_only > 0 then
              vim.notify(
                string.format("Coach Diff: %d pure rename(s) staged with no added C# lines.", renamed_only),
                vim.log.levels.INFO,
                { title = "Coach Diff" }
              )
            else
              vim.notify("Coach Diff: staged C# diff has no added hunks to review.", vim.log.levels.INFO, { title = "Coach Diff" })
            end
            if opts.on_done then
              opts.on_done({}, nil)
            end
            return
          end

          local flagged, ambiguous = M.scan_hunks(hunks, { findings = opts.findings })
          M.triage_hunks(ambiguous, function(triaged)
            if req_seq ~= state.review_seq then
              return
            end
            local review_hunks = {}
            for _, h in ipairs(flagged) do
              table.insert(review_hunks, h)
            end
            for _, h in ipairs(triaged) do
              table.insert(review_hunks, h)
            end

            local total_findings = 0
            local first_rule = "DIFF_REVIEW"
            for _, h in ipairs(review_hunks) do
              total_findings = total_findings + #(h.findings or {})
              if first_rule == "DIFF_REVIEW" and h.findings and h.findings[1] then
                first_rule = h.findings[1].rule_id
              end
            end

            if #review_hunks == 0 then
              pcall(ledger.record, {
                mode = ladder.get_mode({ path = repo_root }),
                event_type = "diff_review",
                rule_id = first_rule,
                habit_category = "general",
                level = 0,
                max_level_viewed = 0,
                outcome = "clean",
                hunk_count = #hunks,
                finding_count = total_findings,
                project_root = repo_root,
              })
              if opts.on_done then
                opts.on_done(review_hunks, nil)
              end
              vim.notify(
                string.format("Coach Diff: scanned %d staged C# hunk(s) — no habit issues flagged.", #hunks),
                vim.log.levels.INFO,
                { title = "Coach Diff" }
              )
              return
            end

            -- Pre-create shared episodes so callers checking on_done see real episode IDs.
            for _, h in ipairs(review_hunks) do
              ensure_hunk_episode(h, repo_root, opts)
            end

            if opts.open_ui ~= false then
              M.open_review_for_hunks(review_hunks, #hunks, repo_root, opts)
            end

            if opts.on_done then
              opts.on_done(review_hunks, nil)
            end
          end)
        end)
      )
    end)
  )
end

return M
