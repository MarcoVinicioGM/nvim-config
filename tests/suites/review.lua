-- tests/suites/review.lua
-- P11 review suite: verifies one reusable Coach window for card/review/ledger/keys,
-- keymaps table ownership & aliases (j/p + ]/[, f/!, q/<Esc>), shared episode with
-- staged L2 logged, CRLF/spaces/Unicode/rename parsing against real `git diff --cached`,
-- reverse visual selections, index-vs-worktree partial staging safety, focus restoration,
-- stale callbacks staying closed, :CoachKeys, and single-owner :verbose nmap <leader>mc.

local M = {}

local function write_file_bin(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "wb"))
  fd:write(content)
  fd:close()
end

local function close_all_floats()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) then
      local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
      if ok and type(cfg) == "table" and type(cfg.relative) == "string" and cfg.relative ~= "" then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
  end
end

local function find_buf_keymap_cb(bufnr, lhs)
  local decoded = vim.api.nvim_replace_termcodes(lhs, true, false, true)
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "n")) do
    local mlhs = vim.api.nvim_replace_termcodes(m.lhs, true, false, true)
    if (m.lhs == lhs or mlhs == decoded) and type(m.callback) == "function" then
      return m.callback, m
    end
  end
  return nil, nil
end

local function flatten_win_text(val)
  if type(val) == "string" then
    return val
  end
  if type(val) == "table" then
    local parts = {}
    for _, item in ipairs(val) do
      if type(item) == "string" then
        table.insert(parts, item)
      elseif type(item) == "table" and type(item[1]) == "string" then
        table.insert(parts, item[1])
      end
    end
    return table.concat(parts, "")
  end
  return ""
end

local function reset_env(ctx, tag)
  local policy = require("coach.policy")
  local ledger = require("coach.ledger")
  local ladder = require("coach.ladder")
  local ui = require("coach.ui")
  local diff_coach = require("coach.diff_coach")
  local capture = require("coach.capture")

  close_all_floats()
  diff_coach.cancel_pending()
  ui.close_window("test_reset")
  ui._reset_ui_state_for_tests()
  policy.reset()
  ladder.reset_state_for_tests()
  ladder.set_clock(function()
    return ctx.clock.now()
  end)
  ctx.http.reset()

  local root = vim.fs.joinpath(ctx.storage.dirs.root, "review_" .. tag)
  vim.fn.mkdir(root, "p")
  local data_dir = vim.fs.joinpath(ctx.storage.dirs.data, "coach")
  vim.fn.mkdir(data_dir, "p")
  local events_path = vim.fs.joinpath(data_dir, "events_review_" .. tag .. ".jsonl")
  ledger.set_path(events_path)
  capture.set_inbox_path(vim.fs.joinpath(data_dir, "concept_inbox_review_" .. tag .. ".jsonl"))
  diff_coach.set_pending_queue_path(vim.fs.joinpath(data_dir, "pending_diff_" .. tag .. ".jsonl"))
  policy.set_personal_roots({ root })

  return {
    root = root,
    data_dir = data_dir,
    events_path = events_path,
    policy = policy,
    ledger = ledger,
    ladder = ladder,
    ui = ui,
    diff_coach = diff_coach,
    capture = capture,
  }
end

local function with_ui_stubs(fn)
  local orig_input = vim.ui.input
  local orig_select = vim.ui.select
  local orig_notify = vim.notify
  local orig_open = vim.ui.open

  local state = {
    notifications = {},
    opens = {},
  }
  vim.notify = function(msg, level, opts)
    table.insert(state.notifications, { msg = tostring(msg or ""), level = level, opts = opts })
  end
  vim.ui.open = function(url)
    table.insert(state.opens, url)
  end

  local ok, err = pcall(fn, state)

  vim.ui.input = orig_input
  vim.ui.select = orig_select
  vim.notify = orig_notify
  vim.ui.open = orig_open
  close_all_floats()

  if not ok then
    error(err, 0)
  end
end

M.tests = {
  {
    name = "git_fixture_crlf_spaces_unicode_paths_and_renames",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_env(ctx, "git_fixture")

      local unicode_rel = "Space Dir/Café Order.cs"
      local old_mod_rel = "Old Folder/Legacy Writer.cs"
      local new_mod_rel = "New Folder/Café Writer.cs"
      local old_pure_rel = "Pure Old/Item One.cs"
      local new_pure_rel = "Pure New/Item Two.cs"

      -- Exact byte-for-byte format emitted by `git diff --cached --unified=3 -- "*.cs"`
      -- (including CRLF hunk lines and git's trailing tab on spaced `---`/`+++` headers!).
      local diff_quoted = table.concat({
        'diff --git a/Old Folder/Legacy Writer.cs "b/New Folder/Caf\\303\\251 Writer.cs"',
        "similarity index 67%",
        "rename from Old Folder/Legacy Writer.cs",
        'rename to "New Folder/Caf\\303\\251 Writer.cs"',
        "index 9ec4f3c..12d7eb8 100644",
        "--- a/Old Folder/Legacy Writer.cs\t",
        '+++ "b/New Folder/Caf\\303\\251 Writer.cs"\t',
        "@@ -3,5 +3,6 @@ class LegacyWriter {",
        "   void Write(string path) {\r",
        "     var a = 1;\r",
        "     var b = 2;\r",
        "+    using var w = new StreamWriter(path);\r",
        "   }\r",
        " }\r",
        "diff --git a/Pure Old/Item One.cs b/Pure New/Item Two.cs",
        "similarity index 100%",
        "rename from Pure Old/Item One.cs",
        "rename to Pure New/Item Two.cs",
        'diff --git "a/Space Dir/Caf\\303\\251 Order.cs" "b/Space Dir/Caf\\303\\251 Order.cs"',
        "index 8d8ad13..249d1a8 100644",
        '--- "a/Space Dir/Caf\\303\\251 Order.cs"\t',
        '+++ "b/Space Dir/Caf\\303\\251 Order.cs"\t',
        "@@ -1,5 +1,6 @@",
        " class CafeOrder {\r",
        "   public int Count() {\r",
        "-    return 1;\r",
        "+    var bonus = 2;\r",
        "+    return 1 + bonus;\r",
        "   }\r",
        " }\r",
      }, "\n") .. "\n"

      local diff_raw = table.concat({
        "diff --git a/Old Folder/Legacy Writer.cs b/New Folder/Café Writer.cs",
        "similarity index 67%",
        "rename from Old Folder/Legacy Writer.cs",
        "rename to New Folder/Café Writer.cs",
        "index 9ec4f3c..12d7eb8 100644",
        "--- a/Old Folder/Legacy Writer.cs\t",
        "+++ b/New Folder/Café Writer.cs\t",
        "@@ -3,5 +3,6 @@ class LegacyWriter {",
        "   void Write(string path) {\r",
        "     var a = 1;\r",
        "     var b = 2;\r",
        "+    using var w = new StreamWriter(path);\r",
        "   }\r",
        " }\r",
        "diff --git a/Pure Old/Item One.cs b/Pure New/Item Two.cs",
        "similarity index 100%",
        "rename from Pure Old/Item One.cs",
        "rename to Pure New/Item Two.cs",
        "diff --git a/Space Dir/Café Order.cs b/Space Dir/Café Order.cs",
        "index 8d8ad13..249d1a8 100644",
        "--- a/Space Dir/Café Order.cs\t",
        "+++ b/Space Dir/Café Order.cs\t",
        "@@ -1,5 +1,6 @@",
        " class CafeOrder {\r",
        "   public int Count() {\r",
        "-    return 1;\r",
        "+    var bonus = 2;\r",
        "+    return 1 + bonus;\r",
        "   }\r",
        " }\r",
      }, "\n") .. "\n"

      for _, case in ipairs({
        { label = "default_quotepath", text = diff_quoted },
        { label = "utf8_raw_quotepath_false", text = diff_raw },
      }) do
        local parsed = env.diff_coach.parse_unified_diff_with_files(case.text)
        A.eq(parsed.has_crlf, true, case.label .. ": CRLF detected")
        A.eq(#parsed.files, 3, case.label .. ": all 3 staged C# files captured (including pure rename)")

        local by_file = {}
        for _, f in ipairs(parsed.files) do
          by_file[f.file] = f
          A.falsy(f.file:find("\t", 1, true), case.label .. ": trailing tab stripped from file")
          A.falsy(f.file:find("\r", 1, true), case.label .. ": CR stripped from file")
          A.falsy(f.file:sub(1, 2) == "b/", case.label .. ": b/ prefix stripped")
        end

        local cafe = by_file[unicode_rel]
        A.truthy(cafe ~= nil, case.label .. ": decoded Unicode spaced path cleanly")
        A.eq(#cafe.hunks, 1, case.label .. ": CafeOrder has 1 hunk")
        A.eq(cafe.hunks[1].added_lines[1].lnum, 3, case.label .. ": exact staged line number")
        A.eq(cafe.hunks[1].added_lines[1].text, "    var bonus = 2;", case.label .. ": trailing CR stripped")
        A.falsy(cafe.hunks[1].added_lines[1].text:find("\r", 1, true), case.label .. ": no CR in added text")

        local ren_mod = by_file[new_mod_rel]
        A.truthy(ren_mod ~= nil, case.label .. ": renamed+edited Unicode path decoded cleanly")
        A.eq(ren_mod.renamed, true, case.label .. ": rename flag set")
        A.eq(ren_mod.old_file, old_mod_rel, case.label .. ": old_file preserved")
        A.eq(ren_mod.hunks[1].renamed, true, case.label .. ": hunk carries rename flag")
        A.eq(ren_mod.hunks[1].old_file, old_mod_rel, case.label .. ": hunk carries old_file")
        A.eq(ren_mod.hunks[1].added_lines[1].lnum, 6, case.label .. ": rename hunk line mapping preserved")

        local ren_pure = by_file[new_pure_rel]
        A.truthy(ren_pure ~= nil, case.label .. ": pure 100% rename captured")
        A.eq(ren_pure.renamed, true, case.label .. ": pure rename flagged")
        A.eq(ren_pure.old_file, old_pure_rel, case.label .. ": pure rename old_file preserved")
        A.eq(#ren_pure.hunks, 0, case.label .. ": pure rename has 0 hunks")
      end

      -- Also verify direct unquote_git_path edge cases
      A.eq(
        env.diff_coach.unquote_git_path('"b/Space Dir/Caf\\303\\251 \\"A\\".cs"'),
        'b/Space Dir/Café "A".cs',
        "unquote_git_path decodes UTF-8 octal, quotes, and spaces"
      )

      -- Verify scan_hunks ignores findings on non-added lines and does NOT call regex linting
      local hunks_exact = env.diff_coach.parse_unified_diff(diff_quoted)
      local flagged, _ = env.diff_coach.scan_hunks(hunks_exact, {
        findings = {
          { file = unicode_rel, lnum = 1, rule_id = "CA2000" }, -- context line, NOT added!
          { file = unicode_rel, lnum = 3, rule_id = "CA2000" }, -- added line -> matched!
        },
      })
      A.eq(#flagged, 1, "only exact added staged line matches")
      A.eq(flagged[1].findings[1].lnum, 3, "matched lnum is exact staged line")
    end,
  },

  {
    name = "reverse_selections_crlf_and_unicode",
    fn = function(ctx)
      local A = ctx.assert
      local ui_helpers = require("utils.ui-helpers")
      local env = reset_env(ctx, "reverse_sel")

      -- Test normalize_selection directly
      local sr, sc, er, ec = ui_helpers.normalize_selection(5, 10, 2, 3)
      A.eq({ sr, sc, er, ec }, { 2, 3, 5, 10 }, "multi-line reverse selection normalized")
      sr, sc, er, ec = ui_helpers.normalize_selection(3, 15, 3, 4)
      A.eq({ sr, sc, er, ec }, { 3, 4, 3, 15 }, "single-line reverse selection normalized")

      -- Test CRLF + Unicode charwise reverse selection in real buffer
      local buf = vim.api.nvim_create_buf(true, true)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
        "var café = new IDisposable();\r",
        "var stream = new MemoryStream();\r",
      })

      -- Reverse selection on line 1 covering "IDisposable"
      local line1 = "var café = new IDisposable();\r"
      local s_idx = line1:find("IDisposable", 1, true)
      local e_idx = s_idx + #"IDisposable" - 1
      local txt = ui_helpers.get_visual_selection(buf, {
        mode = "v",
        start_pos = { 1, e_idx }, -- reversed!
        end_pos = { 1, s_idx },
      })
      A.eq(txt, "IDisposable", "reverse charwise selection with Unicode prefix extracts exact symbol")

      -- Reverse selection covering UTF-8 word "café" (multi-byte char at end!)
      local cafe_start = line1:find("café", 1, true)
      local cafe_end_start_byte = cafe_start + #"caf"
      local cafe_txt = ui_helpers.get_visual_selection(buf, {
        mode = "v",
        start_pos = { 1, cafe_end_start_byte }, -- reversed starting on multibyte char!
        end_pos = { 1, cafe_start },
      })
      A.eq(cafe_txt, "café", "reverse charwise selection preserves full UTF-8 character")

      -- Reverse linewise selection strips trailing CRLF
      local lines_txt, sl, el = ui_helpers.get_visual_selection(buf, {
        mode = "V",
        start_pos = { 2, 1 },
        end_pos = { 1, 1 },
      })
      A.eq(sl, 1)
      A.eq(el, 2)
      A.falsy(lines_txt:find("\r", 1, true), "reverse linewise selection strips CRLF")

      -- Capture extraction reuses normalized reverse selection
      local cap_sym = env.capture.extract_symbol_from_cursor({
        bufnr = buf,
        mode = "v",
        start_pos = { 1, e_idx },
        end_pos = { 1, s_idx },
      })
      A.eq(cap_sym, "IDisposable", "capture.extract_symbol_from_cursor handles reverse selection")

      -- Capture from staged episode with bufnr=0 uses shared episode metadata
      local rules = require("coach.rules")
      local ep = env.ladder.new_episode({
        rule_id = "CA2000",
        origin = "review",
        bufnr = 0,
        project_root = env.root,
      })
      local entry, cap_err = env.capture.capture_rule(rules.get("CA2000"), ep)
      A.eq(cap_err, nil, "capture_rule works from staged review episode with bufnr=0")
      A.eq(entry.symbol, "CA2000", "captured rule resolves to canonical catalog symbol")

      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "different_index_and_worktree_lines_open_readonly_staged_view",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_env(ctx, "partial_stage")
      local repo = env.root
      local rel = "Batch Dir/Order Processor.cs"
      local abs = vim.fs.joinpath(repo, rel)

      -- Index version has StreamWriter at line 3; worktree has 3 unstaged header lines inserted above it!
      local staged_content = "class P {\n  void Run() {\n    var w = new StreamWriter(\"a.txt\");\n    w.WriteLine(\"hi\");\n  }\n}\n"
      local wt_content = "// extra unstaged 1\n// extra unstaged 2\n// extra unstaged 3\n" .. staged_content
      write_file_bin(abs, wt_content)

      local diff_text = table.concat({
        "diff --git a/Batch Dir/Order Processor.cs b/Batch Dir/Order Processor.cs",
        "index 1111111..2222222 100644",
        "--- a/Batch Dir/Order Processor.cs\t",
        "+++ b/Batch Dir/Order Processor.cs\t",
        "@@ -1,5 +1,6 @@",
        " class P {",
        "   void Run() {",
        '-    var x = 1;',
        '+    var w = new StreamWriter("a.txt");',
        '+    w.WriteLine("hi");',
        "   }",
        " }",
      }, "\n") .. "\n"

      local hunks = env.diff_coach.parse_unified_diff(diff_text)
      A.eq(#hunks, 1, "one staged hunk parsed")
      local h = hunks[1]
      A.eq(h.file, rel, "spaced filename parsed cleanly without trailing tab")
      A.eq(h.added_lines[1].lnum, 3, "staged line is 3")

      -- Direct comparison must detect mismatch!
      local wt_lines = vim.split(wt_content:gsub("\n$", ""), "\n")
      local idx_lines = vim.split(staged_content:gsub("\n$", ""), "\n")
      local matches, reason = env.diff_coach.hunk_matches_worktree(h, wt_lines, idx_lines)
      A.eq(matches, false, "shifted worktree must not match staged hunk")
      A.truthy(reason ~= nil, "mismatch reason provided")

      -- Pressing <CR> in review must open read-only STAGED view instead of jumping to wrong worktree line!
      local orig_win = vim.api.nvim_get_current_win()
      local orig_buf = vim.api.nvim_get_current_buf()
      ctx.http.mock_system(function(call, on_exit)
        if call.cmd and call.cmd[1] == "git" and call.cmd[2] == "show" then
          A.eq(call.cmd[3], ":" .. rel, "git show uses exact spaced staged path argv")
          on_exit({ code = 0, stdout = staged_content, stderr = "" })
          return { wait = function() return { code = 0, stdout = staged_content, stderr = "" } end }
        end
        error("unexpected system call in partial stage test: " .. tostring(call.raw))
      end)
      with_ui_stubs(function()
        env.diff_coach.open_review_for_hunks(hunks, #hunks, repo)
        A.eq(env.ui._is_window_open(), true, "review window open")
        local review_buf = env.ui._get_card_buf()
        local cr_cb = find_buf_keymap_cb(review_buf, "<CR>")
        A.truthy(cr_cb ~= nil, "<CR> handler bound from keymaps table")
        cr_cb()

        local opened_staged = ctx.wait_until(function()
          return vim.api.nvim_get_current_buf() ~= orig_buf
            and vim.api.nvim_get_current_buf() ~= review_buf
        end, 1000)
        A.eq(opened_staged, true, "read-only staged buffer opened")
        A.eq(env.ui._is_window_open(), false, "Coach window closed before staged buffer took focus")

        local sbuf = vim.api.nvim_get_current_buf()
        A.eq(vim.bo[sbuf].readonly, true, "staged view is readonly")
        A.eq(vim.bo[sbuf].modifiable, false, "staged view is non-modifiable")
        A.eq(vim.bo[sbuf].buftype, "nofile", "staged view is nofile")
        local slines = vim.api.nvim_buf_get_lines(sbuf, 0, -1, false)
        A.truthy(slines[3]:find("StreamWriter", 1, true) ~= nil, "staged view shows index line 3 (not shifted worktree line)")
        local cur_row = vim.api.nvim_win_get_cursor(orig_win)[1]
        A.eq(cur_row, 3, "cursor placed on exact staged line 3")

        vim.api.nvim_win_set_buf(orig_win, orig_buf)
        pcall(vim.api.nvim_buf_delete, sbuf, { force = true })
      end)
    end,
  },

  {
    name = "single_reusable_window_aliases_shared_episode_and_staged_l2_logged",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_env(ctx, "shared_ep_l2")
      local keymaps = require("coach.keymaps")

      -- Confirm diff_coach no longer creates its own window manager
      local dc_src = table.concat(vim.fn.readfile(vim.fs.joinpath(ctx.root, "lua", "coach", "diff_coach.lua")), "\n")
      A.falsy(dc_src:find("create_window_manager", 1, true), "diff_coach must not own a separate window manager")
      A.falsy(dc_src:find("scan_text", 1, true), "diff_coach must not call detectors.scan_text")

      local orig_buf = vim.api.nvim_create_buf(true, true)
      vim.api.nvim_buf_set_lines(orig_buf, 0, -1, false, { "class Host {}" })
      local orig_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(orig_win, orig_buf)

      local hunk1 = {
        file = "Order/Exporter.cs",
        old_file = "Order/Exporter.cs",
        renamed = false,
        new_start = 4,
        new_count = 2,
        added_lines = { { lnum = 4, text = "var w = new StreamWriter(path);" } },
        context_lines = {},
        findings = { { rule_id = "CA2000", lnum = 4, col = 4, source = "analyzer" } },
      }
      local hunk2 = {
        file = "Order/Schedule.cs",
        old_file = "Order/Schedule.cs",
        renamed = false,
        new_start = 9,
        new_count = 2,
        added_lines = { { lnum = 9, text = "public decimal Fee() => 1m;" } },
        context_lines = {},
        findings = { { rule_id = "CS0108", lnum = 9, col = 4, source = "analyzer" } },
      }

      with_ui_stubs(function(ui_state)
        -- 1. Open card -> capture single reusable buf & win IDs
        local card_ep = env.ladder.new_episode({ rule_id = "COACH_REF_BY_VALUE", origin = "manual", bufnr = orig_buf, project_root = env.root })
        env.ui.open_card(card_ep)
        local shared_buf = env.ui._get_card_buf()
        local shared_win = env.ui._get_card_win()
        A.eq(env.ui._get_view_kind(), "card")

        -- 2. Open staged review -> REUSES the exact same buffer and window!
        env.diff_coach.open_review_for_hunks({ hunk1, hunk2 }, 2, env.root)
        A.eq(env.ui._get_view_kind(), "review")
        A.eq(env.ui._get_card_buf(), shared_buf, "review reuses the exact same Coach buffer")
        A.eq(env.ui._get_card_win(), shared_win, "review reuses the exact same Coach window")
        A.eq(env.ui._is_card_open(), false, "_is_card_open is false while review surface is active")
        A.eq(env.ui._is_window_open(), true, "_is_window_open is true for review surface")

        -- Neutral title at L1 (zero rule code/title leak!)
        local cfg1 = env.ui._get_card_win_config()
        local title1 = flatten_win_text(cfg1 and cfg1.title)
        A.falsy(title1:find("CA2000", 1, true), "review L1 title must not leak CA2000")

        -- Verify ALL review local actions from keymaps table are bound (including j/p + ]/[ aliases & k capture!)
        for _, key in ipairs({ "<CR>", "a", "v", "n", "j", "p", "]", "[", "d", "k", "s", "x", "q", "<Esc>" }) do
          local cb = find_buf_keymap_cb(shared_buf, key)
          A.truthy(cb ~= nil, "review window must bind table action '" .. key .. "'")
          A.truthy(keymaps.review_action(key) ~= nil, "keymaps.review_actions must define '" .. key .. "'")
        end

        -- Advance hunk1 from L1 -> L2 via [n] (uses SHARED episode, logs staged L2!)
        local ep1 = hunk1.episode
        A.truthy(ep1 ~= nil and ep1.episode_id ~= nil, "hunk1 uses real shared Episode")
        A.eq(ep1.origin, "review", "shared episode origin is 'review'")
        A.eq(ep1.view_level, 1)
        find_buf_keymap_cb(shared_buf, "n")()
        A.eq(ep1.view_level, 2, "n advances hunk1 to L2")
        A.eq(ep1.max_level_viewed, 2, "max_level_viewed is 2")
        A.eq(ep1.assistance, "assisted", "staged L2 immediately marks assisted")

        -- Cycle to hunk2 via [j], verify hunk2 shown; cycle back via [p] and aliases ]/[
        find_buf_keymap_cb(shared_buf, "j")()
        local lines2 = table.concat(env.ui._get_card_lines(), "\n")
        A.truthy(lines2:find("Schedule.cs", 1, true) ~= nil, "[j] moves to next hunk")
        find_buf_keymap_cb(shared_buf, "p")()
        local lines1_back = table.concat(env.ui._get_card_lines(), "\n")
        A.truthy(lines1_back:find("Exporter.cs", 1, true) ~= nil, "[p] moves back to prev hunk")
        A.eq(hunk1.episode.episode_id, ep1.episode_id, "same episode reused on revisit")
        A.eq(hunk1.episode.max_level_viewed, 2, "revisit never lowers max_level_viewed")
        A.eq(hunk1.episode.assistance, "assisted", "revisit never lowers assistance")

        -- Aliases ] and [ work identically
        find_buf_keymap_cb(shared_buf, "]")()
        A.truthy(table.concat(env.ui._get_card_lines(), "\n"):find("Schedule.cs", 1, true) ~= nil, "[]] alias moves next")
        find_buf_keymap_cb(shared_buf, "[")()
        A.truthy(table.concat(env.ui._get_card_lines(), "\n"):find("Exporter.cs", 1, true) ~= nil, "[[] alias moves prev")

        -- [k] captures without colliding with j/p
        find_buf_keymap_cb(shared_buf, "k")()
        local after_k = table.concat(env.ui._get_card_lines(), "\n")
        A.truthy(after_k:find("Captured:", 1, true) ~= nil, "[k] captures concept in review without collision")

        -- [d] opens verified doc via vim.ui.open
        find_buf_keymap_cb(shared_buf, "d")()
        A.eq(#ui_state.opens, 1, "[d] opens verified doc URL")
        A.eq(ep1.disclosed_docs, true, "[d] marks disclosed_docs via shared reducer")

        -- 3. Switch to ledger -> STILL the exact same reusable buffer & window!
        env.ui.open_ledger()
        A.eq(env.ui._get_view_kind(), "ledger")
        A.eq(env.ui._get_card_buf(), shared_buf, "ledger reuses the exact same Coach buffer")
        A.eq(env.ui._get_card_win(), shared_win, "ledger reuses the exact same Coach window")

        -- 4. Press [q] -> closes window AND restores focus to originating editor window!
        find_buf_keymap_cb(shared_buf, "q")()
        A.eq(env.ui._is_window_open(), false, "[q] closes shared Coach window")
        A.eq(vim.api.nvim_get_current_win(), orig_win, "[q] restores focus to orig_win")
      end)

      -- Verify staged L2 event was actually persisted to ledger!
      local found_l2 = false
      local flushed = ctx.wait_until(function()
        local evs = env.ledger.read_events()
        for _, ev in ipairs(evs) do
          if ev.event_type == "hint_shown"
            and ev.level == 2
            and ev.max_level_viewed == 2
            and type(ev.practice) == "table"
            and ev.practice.origin == "review"
            and ev.practice.assistance == "assisted"
          then
            local ok_v = env.policy.validate_event_record(ev)
            if ok_v then
              found_l2 = true
              return true
            end
          end
        end
        return false
      end, 1000)
      A.eq(flushed, true, "staged L2 hint_shown event logged with origin=review & assistance=assisted")
      A.eq(found_l2, true, "staged L2 event passes strict policy validation")

      vim.api.nvim_buf_delete(orig_buf, { force = true })
    end,
  },

  {
    name = "q_restores_focus_and_stale_callbacks_stay_closed",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_env(ctx, "stale_callbacks")

      local orig_buf = vim.api.nvim_create_buf(true, true)
      vim.api.nvim_buf_set_lines(orig_buf, 0, -1, false, { "class FocusHost {}" })
      local orig_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(orig_win, orig_buf)

      -- Case A: late handoff callback after [q] stays closed and preserves focus!
      local saved_bridge = package.loaded["coach.bridge"]
      local pending_handoff_cb = nil
      package.loaded["coach.bridge"] = {
        post_diff_handoff = function(_payload, _opts, cb)
          pending_handoff_cb = cb
        end,
      }

      local ok_run, err_run = pcall(function()
        with_ui_stubs(function()
          local hunk = {
            file = "Focus.cs",
            new_start = 1,
            added_lines = { { lnum = 1, text = "var w = new StreamWriter(p);" } },
            context_lines = {},
            findings = { { rule_id = "CA2000", lnum = 1 } },
          }
          env.diff_coach.open_review_for_hunks({ hunk }, 1, env.root)
          local buf = env.ui._get_card_buf()
          find_buf_keymap_cb(buf, "s")()
          A.truthy(type(pending_handoff_cb) == "function", "async handoff started")

          -- Close via <Esc> alias -> restores focus
          find_buf_keymap_cb(buf, "<Esc>")()
          A.eq(env.ui._is_window_open(), false, "<Esc> closes review window")
          A.eq(vim.api.nvim_get_current_win(), orig_win, "<Esc> restores focus")

          -- Now deliver the STALE handoff reply -> window MUST stay closed!
          pending_handoff_cb({ ok = true, online = true, handoff_id = "ho-late-999" })
          A.eq(env.ui._is_window_open(), false, "late handoff callback must NOT reopen closed window")
          A.eq(vim.api.nvim_get_current_win(), orig_win, "focus remains on orig_win")
        end)

        -- Case B: late git callback in review_staged after cancel_pending() stays closed!
        local pending_git_cbs = {}
        ctx.http.mock_system(function(call, on_exit)
          table.insert(pending_git_cbs, { call = call, on_exit = on_exit })
          return { wait = function() return { code = 0 } end }
        end)

        with_ui_stubs(function()
          env.diff_coach.review_staged({ cwd = env.root })
          A.eq(#pending_git_cbs, 1, "git rev-parse started")
          env.diff_coach.cancel_pending()
          -- Fire late git callback
          pending_git_cbs[1].on_exit({ code = 0, stdout = env.root .. "\n", stderr = "" })
          pcall(vim.uv.run, "nowait")
          A.eq(env.ui._is_window_open(), false, "stale git rev-parse callback stays closed")
          A.eq(#pending_git_cbs, 1, "cancelled review must not spawn follow-up git diff")
        end)

        -- Case C: late open_staged_readonly callback stays closed!
        with_ui_stubs(function()
          local staged_err = nil
          local hunk = { file = "Late.cs", new_start = 1, added_lines = {} }
          env.diff_coach.open_staged_readonly(hunk, env.root, {
            on_done = function(_, err)
              staged_err = err
            end,
          })
          local last_cb = pending_git_cbs[#pending_git_cbs]
          env.diff_coach.cancel_pending()
          last_cb.on_exit({ code = 0, stdout = "class Late {}\n", stderr = "" })
          ctx.wait_until(function() return staged_err ~= nil end, 500)
          A.eq(staged_err, "stale_callback", "late git show callback rejected as stale")
          A.eq(vim.api.nvim_get_current_buf(), orig_buf, "stale git show must not replace current buffer")
        end)
      end)

      package.loaded["coach.bridge"] = saved_bridge
      vim.api.nvim_buf_delete(orig_buf, { force = true })
      if not ok_run then
        error(err_run, 0)
      end
    end,
  },

  {
    name = "coach_keys_and_single_owner_mc_and_lazy_specs",
    fn = function(ctx)
      local A = ctx.assert
      local keymaps = require("coach.keymaps")

      -- Apply twice to confirm idempotent single owner (never double-registers!)
      keymaps.apply()
      keymaps.apply()

      local verbose_mc = vim.api.nvim_exec2("verbose nmap <leader>mc", { output = true }).output
      A.truthy(verbose_mc:find("Coach: open Card", 1, true) ~= nil, ":verbose nmap <leader>mc shows Coach desc")
      A.truthy(verbose_mc:find("coach/keymaps%.lua") ~= nil, ":verbose nmap <leader>mc owned by coach/keymaps.lua")

      -- Verify plugins/mentor.lua consumes keymaps.lazy_keys("mentor") with preserved mI/mR and NO mc!
      local mentor_spec = dofile(vim.fs.joinpath(ctx.root, "lua", "plugins", "mentor.lua"))
      local mkeys = mentor_spec[1].keys
      A.eq(#mkeys, 7, "plugins/mentor.lua exposes all 7 mentor keys from keymaps table")
      local has_mI, has_mR, has_mc = false, false, false
      for _, row in ipairs(mkeys) do
        if row[1] == "<leader>mI" then
          has_mI = true
        elseif row[1] == "<leader>mR" then
          has_mR = true
        elseif row[1] == "<leader>mc" then
          has_mc = true
        end
      end
      A.eq(has_mI, true, "mentor preserves <leader>mI")
      A.eq(has_mR, true, "mentor preserves <leader>mR")
      A.eq(has_mc, false, "mentor must NOT duplicate <leader>mc")

      -- Verify plugins/wk-groups.lua only registers group headers (no duplicate mapping owners)
      local wk_spec = dofile(vim.fs.joinpath(ctx.root, "lua", "plugins", "wk-groups.lua"))
      local groups = wk_spec[1].opts.spec
      local found_m_group = false
      for _, g in ipairs(groups) do
        A.eq(g[2], nil, "wk-groups must not define rhs mappings")
        if g[1] == "<leader>m" then
          found_m_group = true
          A.eq(g.group, "Mentor / Coach")
        end
      end
      A.eq(found_m_group, true, "wk-groups declares <leader>m group from keymaps table")

      -- Verify :CoachKeys output lists single owner, aliases, mentor keys, and lowercase actions
      local lines = table.concat(keymaps.format_lines(), "\n")
      A.truthy(lines:find("single owner", 1, true) ~= nil, ":CoachKeys notes single owner")
      A.truthy(lines:find("<leader>mc", 1, true) ~= nil, ":CoachKeys lists <leader>mc")
      A.truthy(lines:find("<leader>md", 1, true) ~= nil, ":CoachKeys lists <leader>md")
      A.truthy(lines:find("<leader>mI", 1, true) ~= nil, ":CoachKeys lists <leader>mI")
      A.truthy(lines:find("<leader>mR", 1, true) ~= nil, ":CoachKeys lists <leader>mR")
      A.truthy(lines:find("%[j%]/%[p%]", 1, false) ~= nil, ":CoachKeys lists j/p review navigation")
      A.truthy(lines:find("aliases %]/%[", 1, false) ~= nil, ":CoachKeys lists ]/[ aliases")
      A.truthy(lines:find("%[b%] rebuild index", 1, false) ~= nil, ":CoachKeys lists lowercase rebuild inside mi")
      A.truthy(lines:find("%[r%] retrieve chunks", 1, false) ~= nil, ":CoachKeys lists lowercase retrieve inside mq")
    end,
  },
}

return M
