-- coach/diff_coach.lua
-- Commit-time Socratic Diff Coach (<leader>md, PLAN §4 Rank 3):
--   1. Async `vim.system({"git", "diff", "--cached", "--unified=3", "--", "*.cs"})`
--   2. Tier 0 scan of ADDED lines only via coach.detectors
--   3. Tier 2 Laya sequential triage of ambiguous hunks (hard 1500ms timeout, heuristic fallback)
--   4. Interactive Socratic hunk review float (reusing utils.ui-helpers):
--      <CR> jump, [n] next hint, ]/[ cycle hunks, [d] doc, [s] queue pending handoff
--      for Phase 4 sync (metadata-only), [x] dismiss, [q] close.

local M = {}

local detectors = require("coach.detectors")
local rules = require("coach.rules")
local ladder = require("coach.ladder")
local ledger = require("coach.ledger")
local policy = require("coach.policy")
local ui_helpers = require("utils.ui-helpers")

local LAYA_TIMEOUT_MS = 1500
local MAX_AMBIGUOUS_LAYA_HUNKS = 3

local diff_buf_mgr = ui_helpers.create_buffer_manager("CoachDiff")
local diff_win_mgr = ui_helpers.create_window_manager(diff_buf_mgr)

local state = {
  pending_queue_override = nil,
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

local function json_encode(tbl)
  if vim and vim.json and vim.json.encode then
    return pcall(vim.json.encode, tbl)
  end
  return pcall(vim.fn.json_encode, tbl)
end

-- ==================== UNIFIED DIFF PARSER ====================

--- Parse `git diff --cached --unified=3 -- *.cs` output into hunks.
--- Returns list of { file, new_start, new_count, header, added_lines = { { lnum, text }, ... }, raw_lines = { ... } }
function M.parse_unified_diff(diff_text)
  if type(diff_text) ~= "string" or diff_text == "" then
    return {}
  end

  local hunks = {}
  local cur_file = nil
  local cur_hunk = nil
  local cur_new_line = 0

  for line in (diff_text .. "\n"):gmatch("(.-)\n") do
    local plus_file = line:match("^%+%+%+ b/(.+)$")
    if plus_file then
      cur_file = plus_file
      cur_hunk = nil
    elseif line:match("^%+%+%+ /dev/null") then
      cur_file = nil
      cur_hunk = nil
    else
      local new_start, new_count, header = line:match("^@@ %-%d+,?%d* %+(%d+),?(%d*) @@%s*(.*)$")
      if new_start and cur_file then
        local ns = tonumber(new_start) or 1
        local nc = tonumber(new_count) or 1
        cur_new_line = ns
        cur_hunk = {
          file = cur_file,
          new_start = ns,
          new_count = nc,
          header = header or "",
          added_lines = {},
          raw_lines = { line },
          findings = {},
          hint_level = 1,
          triage = nil,
        }
        table.insert(hunks, cur_hunk)
      elseif cur_hunk then
        local prefix = line:sub(1, 1)
        if prefix == "+" and line:sub(1, 3) ~= "+++" then
          table.insert(cur_hunk.added_lines, { lnum = cur_new_line, text = line:sub(2) })
          table.insert(cur_hunk.raw_lines, line)
          cur_new_line = cur_new_line + 1
        elseif prefix == " " then
          table.insert(cur_hunk.raw_lines, line)
          cur_new_line = cur_new_line + 1
        elseif prefix == "-" and line:sub(1, 3) ~= "---" then
          table.insert(cur_hunk.raw_lines, line)
        end
      end
    end
  end

  return hunks
end

-- ==================== TIER 0: SCAN ADDED LINES ONLY ====================

local function count_nontrivial_added(added_lines)
  local count = 0
  for _, item in ipairs(added_lines or {}) do
    local t = vim.trim(item.text or "")
    if t ~= "" and not t:match("^//") and not t:match("^using%s+[%w_%.]+%s*;") and t ~= "{" and t ~= "}" then
      count = count + 1
    end
  end
  return count
end

--- Run Tier 0 detectors strictly on each hunk's added lines, mapping line numbers
--- back to real file line numbers (1-indexed).
function M.scan_hunks(hunks)
  local flagged = {}
  local ambiguous = {}

  for _, hunk in ipairs(hunks or {}) do
    if #hunk.added_lines > 0 then
      local added_texts = {}
      for _, item in ipairs(hunk.added_lines) do
        table.insert(added_texts, item.text)
      end
      local joined = table.concat(added_texts, "\n")
      local findings = detectors.scan_text(joined)
      hunk.findings = {}
      for _, f in ipairs(findings) do
        local mapped = hunk.added_lines[(f.lnum or 0) + 1]
        local real_lnum = mapped and mapped.lnum or hunk.new_start
        table.insert(hunk.findings, {
          rule_id = f.rule_id,
          habit = f.habit,
          lnum = real_lnum, -- 1-indexed file line
          message = f.message,
          source = f.source,
          symbol = f.symbol,
        })
      end

      if #hunk.findings > 0 then
        hunk.triage = { source = "tier0", decision = "review" }
        table.insert(flagged, hunk)
      elseif count_nontrivial_added(hunk.added_lines) >= 3 then
        table.insert(ambiguous, hunk)
      end
    end
  end

  return flagged, ambiguous
end

-- ==================== TIER 2: SEQUENTIAL LAYA HUNK TRIAGE ====================

local function heuristic_triage(hunk)
  local nontrivial = count_nontrivial_added(hunk.added_lines)
  if nontrivial >= 12 then
    return {
      source = "heuristic",
      decision = "review",
      question = "This staged hunk adds substantial new logic (" .. nontrivial .. " lines). Which edge case, null input, or failure path could break an invariant here?",
    }
  end
  return { source = "heuristic", decision = "skip" }
end

--- Sequentially triage up to MAX_AMBIGUOUS_LAYA_HUNKS ambiguous hunks with Laya (C4: never parallel-blast CPU).
--- Degrades cleanly to heuristic when Laya is offline or slow.
function M.triage_hunks(ambiguous, cb)
  if not ambiguous or #ambiguous == 0 then
    cb({})
    return
  end

  local ok_s1, s1 = pcall(require, "utils.system1")
  if not ok_s1 or not s1.decide then
    local kept = {}
    for _, h in ipairs(ambiguous) do
      local t = heuristic_triage(h)
      h.triage = t
      if t.decision == "review" then
        table.insert(kept, h)
      end
    end
    cb(kept)
    return
  end

  local limit = math.min(#ambiguous, MAX_AMBIGUOUS_LAYA_HUNKS)
  local kept = {}
  local idx = 1

  local function next_hunk()
    if idx > limit then
      cb(kept)
      return
    end
    local hunk = ambiguous[idx]
    idx = idx + 1

    local preview_lines = {}
    for _, item in ipairs(hunk.added_lines) do
      table.insert(preview_lines, "+ " .. item.text)
    end
    local snippet = table.concat(preview_lines, "\n"):sub(1, 900)

    s1.decide({
      question = "Does this staged C# diff hunk contain a non-trivial design, nullability, disposal, async, or edge-case question worth Socratic pre-commit review?",
      options = { "review", "skip" },
      state = string.format("Header: %s\nAdded C# lines:\n%s", hunk.header or "", snippet),
      task = "choice",
      timeout_ms = LAYA_TIMEOUT_MS,
    }, function(res, err)
      if not res or err then
        -- Offline/timeout: fall back to heuristic for this and remaining hunks
        local t = heuristic_triage(hunk)
        hunk.triage = t
        if t.decision == "review" then
          table.insert(kept, hunk)
        end
        for rem = idx, limit do
          local rh = ambiguous[rem]
          local rt = heuristic_triage(rh)
          rh.triage = rt
          if rt.decision == "review" then
            table.insert(kept, rh)
          end
        end
        cb(kept)
        return
      end

      local label = tostring(res.label or "skip")
      local conf = tonumber(res.confidence) or 0
      hunk.triage = {
        source = "laya",
        decision = label,
        confidence = conf,
        latency_ms = res.latency_ms,
        question = "Pre-commit check (Laya triage): trace the nullability, exception paths, and resource lifetimes of this added C# block before committing.",
      }
      if label == "review" and conf >= 0.55 then
        table.insert(kept, hunk)
      end
      next_hunk()
    end)
  end

  next_hunk()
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

  local mode = ladder.get_mode()
  if mode ~= "study" and mode ~= "work" then
    mode = "study"
  end

  return {
    schema_version = 1,
    event_id = (type(event_id) == "string" and event_id:match("^[A-Za-z0-9_%-]+$")) and event_id or ("diff-" .. tostring(os.time())),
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

-- ==================== INTERACTIVE SOCRATIC HUNK REVIEW FLOAT ====================

local function open_review_float(review_hunks, all_hunk_count, project_root)
  local current_idx = 1

  local render
  render = function(notice)
    if #review_hunks == 0 then
      diff_win_mgr.close()
      vim.notify("Coach Diff: all hunks reviewed/dismissed.", vim.log.levels.INFO)
      return
    end
    current_idx = math.max(1, math.min(current_idx, #review_hunks))
    local hunk = review_hunks[current_idx]
    local primary = hunk.findings and hunk.findings[1] or nil
    local rule = primary and rules.get(primary.rule_id) or nil
    local lvl = math.max(1, math.min(hunk.hint_level or 1, 3))

    local basename = (hunk.file or ""):match("[^/\\]+$") or hunk.file or "?"
    local lines = {
      string.format("# Pre-Commit Socratic Diff Review (%d/%d)", current_idx, #review_hunks),
      "",
      string.format(
        "**File:** `%s` | **Line:** `%d` | **Staged C# Hunks:** `%d` | **Mode:** `%s`",
        basename,
        (primary and primary.lnum) or hunk.new_start or 1,
        all_hunk_count,
        ladder.get_mode()
      ),
      "",
      "---",
      "",
    }

    if rule then
      table.insert(lines, string.format("## [%s · L%d/3] %s", rule.id, lvl, rule.title))
      table.insert(lines, "")
      for _, l in ipairs(vim.split(rule.levels[lvl] or rule.levels[1] or "", "\n")) do
        table.insert(lines, l)
      end
      if lvl >= 3 then
        table.insert(lines, "")
        table.insert(lines, string.format("**Official Doc:** [%s](%s)", rule.doc_title or rule.id, rule.doc_url))
      end
      if #hunk.findings > 1 then
        table.insert(lines, "")
        table.insert(lines, string.format("_+%d additional finding(s) in this hunk._", #hunk.findings - 1))
      end
    else
      local q = (hunk.triage and hunk.triage.question)
        or "Review this staged C# hunk: what edge case, null input, or exception path could break?"
      table.insert(lines, "## Socratic Hunk Check (" .. (hunk.triage and hunk.triage.source or "tier2") .. ")")
      table.insert(lines, "")
      table.insert(lines, q)
    end

    table.insert(lines, "")
    table.insert(lines, "### Added Lines Preview")
    table.insert(lines, "```csharp")
    local max_preview = math.min(#hunk.added_lines, 18)
    for i = 1, max_preview do
      local item = hunk.added_lines[i]
      table.insert(lines, string.format("%4d | %s", item.lnum, item.text))
    end
    if #hunk.added_lines > max_preview then
      table.insert(lines, string.format("... (%d more added lines)", #hunk.added_lines - max_preview))
    end
    table.insert(lines, "```")

    if notice and notice ~= "" then
      vim.list_extend(lines, { "", "---", "", notice })
    end

    vim.list_extend(lines, {
      "",
      "---",
      "**Keys:** `<CR>` Jump to line | `[n]` Next hint | `]`/`[` Next/Prev hunk | `[d]` Doc | `[s]` Queue Study Studio handoff | `[x]` Dismiss | `[q]` Close",
    })

    local buf = diff_buf_mgr.get()
    vim.bo[buf].modifiable = true
    diff_buf_mgr.set_lines(lines)
    diff_buf_mgr.set_filetype("markdown")
    vim.bo[buf].modifiable = false

    local extra = {
      {
        key = "<CR>",
        desc = "Jump to hunk file:line",
        action = function()
          local target_file = project_root and join_path(project_root, hunk.file) or hunk.file
          local target_line = (primary and primary.lnum) or hunk.new_start or 1
          diff_win_mgr.close()
          if target_file and vim.fn.filereadable(target_file) == 1 then
            vim.cmd("edit " .. vim.fn.fnameescape(target_file))
            pcall(vim.api.nvim_win_set_cursor, 0, { math.max(1, target_line), 0 })
          else
            vim.notify("Coach Diff: cannot open " .. tostring(target_file), vim.log.levels.WARN)
          end
        end,
      },
      {
        key = "n",
        desc = "Next hint level (L1-L3)",
        action = function()
          if rule then
            hunk.hint_level = math.min(3, (hunk.hint_level or 1) + 1)
            render()
          else
            render("_No deeper static rule hint for this heuristic/Laya hunk. Press `[s]` to queue Study Studio handoff._")
          end
        end,
      },
      {
        key = "]",
        desc = "Next flagged hunk",
        action = function()
          current_idx = (current_idx % #review_hunks) + 1
          render()
        end,
      },
      {
        key = "[",
        desc = "Previous flagged hunk",
        action = function()
          current_idx = ((current_idx - 2) % #review_hunks) + 1
          render()
        end,
      },
      {
        key = "d",
        desc = "Open Microsoft Learn doc",
        action = function()
          if rule and rule.doc_url then
            vim.ui.open(rule.doc_url)
          else
            vim.ui.open("https://learn.microsoft.com/en-us/dotnet/csharp/fundamentals/coding-style/coding-conventions")
          end
        end,
      },
      {
        key = "s",
        desc = "Send metadata-only diff handoff to Study Studio",
        action = function()
          render("_Sending metadata-only diff handoff to Study Studio..._")
          M.send_handoff(review_hunks, project_root, function(res)
            if res and res.online and res.handoff_id then
              render(
                string.format(
                  "**Study Studio handoff sent:** `handoff_id = %s` (metadata-only: `%d` hunk(s), `%d` finding(s)).",
                  res.handoff_id,
                  res.hunk_count or #review_hunks,
                  res.finding_count or 0
                )
              )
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
      },
      {
        key = "x",
        desc = "Dismiss current hunk",
        action = function()
          pcall(ledger.record, {
            mode = ladder.get_mode(),
            event_type = "diff_review",
            rule_id = (primary and primary.rule_id) or "DIFF_REVIEW",
            habit_category = (rule and rule.habit) or "general",
            level = hunk.hint_level or 1,
            max_level_viewed = hunk.hint_level or 1,
            outcome = "dismissed",
            hunk_count = 1,
            finding_count = #(hunk.findings or {}),
            project_root = project_root,
          })
          table.remove(review_hunks, current_idx)
          render()
        end,
      },
    }

    diff_win_mgr.show({
      title = string.format(" Coach Diff (%d/%d) ", current_idx, #review_hunks),
      footer = " <CR> jump | [n] hint | ]/[ hunk | [d] doc | [s] handoff | [x] dismiss | [q] close ",
      extra_keymaps = extra,
    })
  end

  render()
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

  vim.system(
    { "git", "rev-parse", "--show-toplevel" },
    { text = true, cwd = git_root or cwd },
    vim.schedule_wrap(function(rev)
      if not rev or rev.code ~= 0 then
        vim.notify("Coach Diff: not inside a git repository.", vim.log.levels.INFO, { title = "Coach Diff" })
        if opts.on_done then
          opts.on_done(nil, "not_git_repo")
        end
        return
      end

      local repo_root = vim.trim(rev.stdout or "")
      if repo_root == "" then
        repo_root = git_root or cwd
      end

      vim.system(
        { "git", "diff", "--cached", "--unified=3", "--", "*.cs" },
        { text = true, cwd = repo_root },
        vim.schedule_wrap(function(obj)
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

          local hunks = M.parse_unified_diff(diff_text)
          if #hunks == 0 then
            vim.notify("Coach Diff: staged C# diff has no added hunks to review.", vim.log.levels.INFO, { title = "Coach Diff" })
            if opts.on_done then
              opts.on_done({}, nil)
            end
            return
          end

          local flagged, ambiguous = M.scan_hunks(hunks)
          M.triage_hunks(ambiguous, function(triaged)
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

            pcall(ledger.record, {
              mode = ladder.get_mode(),
              event_type = "diff_review",
              rule_id = first_rule,
              habit_category = "general",
              level = #review_hunks > 0 and 1 or 0,
              max_level_viewed = #review_hunks > 0 and 1 or 0,
              outcome = #review_hunks > 0 and "flagged" or "clean",
              hunk_count = #hunks,
              finding_count = total_findings,
              project_root = repo_root,
            })

            if opts.on_done then
              opts.on_done(review_hunks, nil)
            end

            if #review_hunks == 0 then
              vim.notify(
                string.format("Coach Diff: scanned %d staged C# hunk(s) — no habit issues flagged.", #hunks),
                vim.log.levels.INFO,
                { title = "Coach Diff" }
              )
              return
            end

            open_review_float(review_hunks, #hunks, repo_root)
          end)
        end)
      )
    end)
  )
end

return M
