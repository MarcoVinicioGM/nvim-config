-- tests/suites/shipment.lua
-- P08 shipment suite: verifies the first predictive card (COACH_REF_BY_VALUE),
-- zero title/citation/rubric/variant leak before commitment, clean-line `<leader>mc`
-- without LSP, Tree-sitter parser, or Git, progressive stage reveal, immutable wrong
-- first prediction staying contradicted after green tests, study-mode L4 static sketch,
-- keymap table contract, fixture invariants, and `dotnet test` execution (or honest PEND
-- when dotnet SDK is absent on the host).

local M = {}

local function write_file(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "wb"))
  fd:write(content)
  fd:close()
end

local function read_file(path)
  local fd = io.open(path, "rb")
  if not fd then
    return nil
  end
  local data = fd:read("*a")
  fd:close()
  return data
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

local function make_buf(path, lines, ft)
  if path then
    write_file(path, table.concat(lines, "\n") .. "\n")
  end
  local buf = vim.api.nvim_create_buf(true, false)
  if path then
    vim.api.nvim_buf_set_name(buf, path)
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].filetype = ft or "cs"
  vim.bo[buf].buftype = ""
  return buf
end

local function find_buf_keymap_cb(bufnr, lhs)
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "n")) do
    if m.lhs == lhs and type(m.callback) == "function" then
      return m.callback
    end
  end
  return nil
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
  local coach = require("coach")

  close_all_floats()
  pcall(vim.uv.run, "nowait")
  package.loaded["coach.bridge"] = nil
  coach._cancel_all_timers()
  ui.close_card()
  ui._reset_ui_state_for_tests()
  policy.reset()
  ladder.reset_state_for_tests()
  ladder.set_clock(function()
    return ctx.clock.now()
  end)
  ctx.http.reset()

  local root = vim.fs.joinpath(ctx.storage.dirs.root, "shipment_" .. tag)
  vim.fn.mkdir(root, "p")
  write_file(vim.fs.joinpath(root, ".coach-study"), "study\n")
  local data_dir = vim.fs.joinpath(ctx.storage.dirs.data, "coach")
  vim.fn.mkdir(data_dir, "p")
  local events_path = vim.fs.joinpath(data_dir, "events_shipment_" .. tag .. ".jsonl")
  ledger.set_path(events_path)
  policy.set_personal_roots({ root })

  return {
    root = root,
    data_dir = data_dir,
    events_path = events_path,
    policy = policy,
    ledger = ledger,
    ladder = ladder,
    ui = ui,
    coach = coach,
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
    name = "no_title_citation_rubric_or_variant_leak_before_commitment",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_env(ctx, "no_leak")
      local rules = require("coach.rules")
      local ex = rules.get_exercise("shipment")
      A.truthy(ex ~= nil, "shipment exercise registered in coach.rules")
      A.eq(ex.id, "COACH_REF_BY_VALUE", "canonical exercise id")

      local buf = make_buf(vim.fs.joinpath(env.root, "Lab.cs"), {
        "var first = new Shipment(4);",
        "var alias = first;",
        "BatchAdjustments.AdjustByValue(first);",
      })
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_win_set_cursor(0, { 3, 0 })

      with_ui_stubs(function()
        local chooser_items = nil
        vim.ui.select = function(items, _opts, cb)
          chooser_items = items
          cb(items[2], 2)
        end

        env.coach.open_card_at_cursor()
        A.truthy(chooser_items ~= nil, "clean-line mc offered practice chooser")
        A.eq(chooser_items[1], "Cancel", "chooser defaults to Cancel first")
        -- Chooser label itself must not leak rule title or concept name.
        local chooser_str = table.concat(chooser_items, "\n"):lower()
        A.falsy(chooser_str:find("ref-by-value", 1, true), "chooser must not leak topic id")
        A.falsy(chooser_str:find("by ref", 1, true), "chooser must not leak ref variant")
        A.falsy(chooser_str:find("struct", 1, true), "chooser must not leak struct variant")

        A.eq(env.ui._is_card_open(), true, "shipment card opened at L1")
        local lines = env.ui._get_card_lines()
        local card_text = table.concat(lines, "\n")
        local cfg = env.ui._get_card_win_config()
        local win_title = flatten_win_text(cfg and cfg.title)
        local win_footer = flatten_win_text(cfg and cfg.footer)
        local all_visible = table.concat({ win_title, card_text, win_footer }, "\n")
        local all_lower = all_visible:lower()

        -- 1. Question comes FIRST before status line.
        local q_pos = card_text:find("Before running", 1, true)
        local status_pos = card_text:find("**Mode:**", 1, true)
        A.truthy(q_pos ~= nil and status_pos ~= nil and q_pos < status_pos, "question must appear before status line")

        -- 2. ZERO title / rule ID / topic / habit / blind-spot star leak before commitment!
        A.falsy(all_visible:find(ex.title, 1, true), "must not leak rule.title before commitment")
        A.falsy(all_visible:find("COACH_REF_BY_VALUE", 1, true), "must not leak rule.id before commitment")
        A.falsy(all_lower:find("ref-by-value", 1, true), "must not leak topic_id before commitment")
        A.falsy(all_lower:find("passed by value", 1, true), "must not leak title phrase before commitment")
        A.falsy(all_lower:find("types_oop", 1, true), "must not leak habit before commitment")
        A.falsy(all_visible:find("★", 1, true), "must not leak blind-spot star before commitment")
        A.falsy(all_lower:find("blind spot", 1, true), "must not leak blind-spot label before commitment")

        -- 3. ZERO citation leak before commitment!
        A.falsy(all_lower:find("learn.microsoft.com", 1, true), "must not leak Microsoft Learn URL before commitment")
        A.falsy(all_lower:find("method-parameters", 1, true), "must not leak method-parameters slug before commitment")
        A.falsy(all_lower:find("builtin-types/struct", 1, true), "must not leak struct doc slug before commitment")
        A.falsy(all_lower:find("method parameters", 1, true), "must not leak doc title before commitment")
        A.falsy(all_lower:find("structure types", 1, true), "must not leak struct doc title before commitment")
        A.falsy(all_lower:find("official doc", 1, true), "must not leak Official Doc section before commitment")
        A.falsy(all_lower:find("curriculum", 1, true), "must not leak Curriculum ref before commitment")
        A.falsy(all_lower:find("book 1", 1, true), "must not leak Book 1 citation before commitment")

        -- 4. ZERO rubric / oracle / L2 clue leak before commitment!
        A.falsy(all_lower:find("5 and 5", 1, true), "must not leak Case 1 oracle before commitment")
        A.falsy(all_lower:find("20 and 5", 1, true), "must not leak Case 2 oracle before commitment")
        A.falsy(all_lower:find("see 5", 1, true), "must not leak oracle value before commitment")
        A.falsy(all_lower:find("copies the reference", 1, true), "must not leak mechanism rubric before commitment")
        A.falsy(all_lower:find("track the caller", 1, true), "must not leak L2 clue before commitment")
        A.falsy(all_lower:find("variable slot", 1, true), "must not leak rubric phrasing before commitment")
        A.falsy(all_lower:find("rebind", 1, true), "must not leak rebinding explanation before commitment")

        -- 5. ZERO check prompt or later variant leak before commitment!
        A.falsy(all_lower:find("break after the increment", 1, true), "must not leak Check instructions before commitment")
        A.falsy(all_lower:find("change one thing", 1, true), "must not leak Change one thing before commitment")
        A.falsy(all_lower:find("by `ref`", 1, true), "must not leak ref variant before commitment")
        A.falsy(all_lower:find("by ref", 1, true), "must not leak ref variant before commitment")
        A.falsy(all_lower:find("struct", 1, true), "must not leak struct variant before commitment")
        A.falsy(all_lower:find("list<int>", 1, true), "must not leak mutable list variant before commitment")
        A.falsy(all_lower:find("cloning", 1, true), "must not leak struct list clue before commitment")

        -- 6. Attempting [c] before commitment is blocked and leaks nothing!
        local card_buf = env.ui._get_card_buf()
        local c_cb = find_buf_keymap_cb(card_buf, "c")
        A.truthy(c_cb ~= nil, "[c] handler bound to guard premature stage advance")
        c_cb()
        local after_c = table.concat(env.ui._get_card_lines(), "\n"):lower()
        A.falsy(after_c:find("change one thing", 1, true), "premature [c] must not reveal next variant")
        A.falsy(after_c:find("by `ref`", 1, true), "premature [c] must not reveal ref variant")
        A.truthy(after_c:find("commit first", 1, true) ~= nil, "premature [c] prompts to commit first")

        -- 7. Pressing [n] at L1 without a prediction asks whether to skip (Cancel default!).
        local ep = env.ui._get_active_episode()
        A.eq(ep.assistance, "unobserved", "manual uncued L1 starts unobserved")
        local n_cb = find_buf_keymap_cb(card_buf, "n")
        A.truthy(n_cb ~= nil, "[n] handler bound")

        local skip_items = nil
        vim.ui.select = function(items, _opts, cb)
          skip_items = items
          cb(items[1], 1) -- Cancel!
        end
        n_cb()
        A.truthy(skip_items ~= nil and skip_items[1]:match("^No") ~= nil, "L1 skip confirmation defaults to No/cancel")
        A.eq(ep.view_level, 1, "cancelling L1 skip stays at L1")
        A.eq(ep.assistance, "unobserved", "cancelling L1 skip does not mark assisted")
        A.eq(ep.skipped, false, "cancelling L1 skip does not mark skipped")

        -- Confirming L1 skip marks skipped + assisted and reveals L2 clue (still no L3 title/citation!).
        vim.ui.select = function(items, _opts, cb)
          cb(items[2], 2) -- Yes, skip
        end
        n_cb()
        A.eq(ep.skipped, true, "confirming L1 skip sets skipped")
        A.eq(ep.attempt_state, "skipped", "attempt_state becomes skipped")
        A.eq(ep.view_level, 2, "confirmed skip advances to L2")
        A.eq(ep.assistance, "assisted", "L2 immediately marks assisted")
        local l2_text = table.concat(env.ui._get_card_lines(), "\n")
        A.truthy(l2_text:find("Track the caller's variable", 1, true) ~= nil, "L2 shows discriminating clue")
        A.falsy(l2_text:lower():find("learn.microsoft.com", 1, true), "L2 must still not leak L3 citation")
        A.falsy(l2_text:find(ex.title, 1, true), "L2 must still not leak L3 title")
      end)

      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "mc_works_without_lsp_parser_or_git_and_restores_focus",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_env(ctx, "no_lsp_parser_git")

      -- Create an isolated directory with NO .git, NO .csproj, NO .sln.
      local no_git_dir = vim.fs.joinpath(ctx.storage.dirs.root, "isolated_no_git")
      vim.fn.mkdir(no_git_dir, "p")
      local cs_path = vim.fs.joinpath(no_git_dir, "Scratch.cs")
      local buf = make_buf(cs_path, {
        "class Scratch {",
        "  void Run() {",
        "    var a = 1;",
        "    var b = 2;",
        "  }",
        "}",
      }, "cs")

      local orig_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(orig_win, buf)
      vim.api.nvim_win_set_cursor(orig_win, { 3, 0 })

      -- Place an unrelated distant episode on line 5 to prove mc never jumps to it.
      env.ladder.process_findings(buf, {
        { rule_id = "CA2000", lnum = 4, col = 0, anchor = "distant_ep" },
      }, { project_root = no_git_dir, now = ctx.clock.now(), ignore_cooldown = true })

      -- Disable LSP, Tree-sitter c_sharp parser, and forbid any git/system calls!
      local orig_get_clients = vim.lsp.get_clients
      local orig_ts_inspect = vim.treesitter and vim.treesitter.language and vim.treesitter.language.inspect
      local system_calls = {}
      vim.lsp.get_clients = function()
        return {}
      end
      if vim.treesitter and vim.treesitter.language then
        vim.treesitter.language.inspect = function()
          error("no c_sharp parser installed")
        end
      end
      ctx.http.mock_system(function(call)
        table.insert(system_calls, call)
        error("mc on clean line must not spawn git or external processes")
      end)

      local ok_run, err_run = pcall(function()
        with_ui_stubs(function()
          -- 1. Cancel chooser -> card stays closed, never jumps to distant CA2000!
          vim.ui.select = function(items, _opts, cb)
            cb(items[1], 1) -- Cancel
          end
          env.coach.open_card_at_cursor()
          A.eq(env.ui._is_card_open(), false, "cancelling chooser keeps card closed and does not jump to distant episode")

          -- 2. Select Shipment exercise -> opens without LSP, parser, or Git!
          vim.ui.select = function(items, _opts, cb)
            cb(items[2], 2)
          end
          env.coach.open_card_at_cursor()
          A.eq(env.ui._is_card_open(), true, "mc opens shipment card without LSP, parser, or Git")
          local ep1 = env.ui._get_active_episode()
          A.eq(ep1.rule_id, "COACH_REF_BY_VALUE")
          A.eq(ep1.origin, "manual")
          A.eq(ep1.cued, false)
          A.eq(ep1.mode, "study", "unknown no-git root stays in study mode")

          -- 3. Press [q] -> closes card and restores focus to originating editor window!
          local card_buf = env.ui._get_card_buf()
          local q_cb = find_buf_keymap_cb(card_buf, "q")
          A.truthy(q_cb ~= nil, "[q] handler bound")
          q_cb()
          A.eq(env.ui._is_card_open(), false, "[q] closes card")
          A.eq(vim.api.nvim_get_current_win(), orig_win, "[q] restores focus to originating window")

          -- 4. Pressing mc again on the same line reopens the SAME episode (no duplicate chooser/episode)!
          local chooser_called_again = false
          vim.ui.select = function()
            chooser_called_again = true
          end
          env.coach.open_card_at_cursor()
          A.eq(chooser_called_again, false, "re-pressing mc on same line reopens existing exercise episode")
          A.eq(env.ui._get_active_episode().episode_id, ep1.episode_id, "same episode_id reused")
          env.ui.close_card()

          -- 5. Also works on a completely unnamed/unsaved scratch buffer!
          local scratch = make_buf(nil, { "var s = new Shipment(4);" }, "cs")
          vim.api.nvim_win_set_buf(orig_win, scratch)
          vim.api.nvim_win_set_cursor(orig_win, { 1, 0 })
          local ok_direct = env.coach.open_card_at_cursor({ exercise_id = "shipment" })
          A.eq(ok_direct, true, "explicit exercise_id works on unnamed scratch buffer")
          A.eq(env.ui._is_card_open(), true)
          env.ui.close_card()
          vim.api.nvim_buf_delete(scratch, { force = true })
        end)
      end)

      vim.lsp.get_clients = orig_get_clients
      if vim.treesitter and vim.treesitter.language and orig_ts_inspect then
        vim.treesitter.language.inspect = orig_ts_inspect
      end
      vim.api.nvim_buf_delete(buf, { force = true })

      if not ok_run then
        error(err_run, 0)
      end
      A.eq(#system_calls, 0, "mc on clean line makes zero git/system calls")
      A.eq(#ctx.http.http_calls, 0, "mc makes zero HTTP calls")
    end,
  },

  {
    name = "progressive_stage_reveal_and_private_in_memory_prediction",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_env(ctx, "progressive_stages")
      local buf = make_buf(vim.fs.joinpath(env.root, "ShipmentRun.cs"), {
        "var first = new Shipment(4);",
        "var alias = first;",
        "BatchAdjustments.AdjustByValue(first);",
      })
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_win_set_cursor(0, { 3, 0 })

      local CANARY_PRED = "CANARY_PRIVATE_PRED_999"
      local CANARY_MECH = "CANARY_PRIVATE_MECH_888"

      with_ui_stubs(function()
        env.coach.open_card_at_cursor({ exercise_id = "shipment" })
        local ep = env.ui._get_active_episode()
        local card_buf = env.ui._get_card_buf()

        -- Card buffer must be private nofile with no swap/undo files.
        A.eq(vim.bo[card_buf].buftype, "nofile")
        A.eq(vim.bo[card_buf].swapfile, false)
        A.eq(vim.bo[card_buf].undofile, false)

        -- Stage 1 commit via [a]
        local prompts = {}
        local inputs = { CANARY_PRED, CANARY_MECH }
        local idx = 0
        vim.ui.input = function(opts, cb)
          table.insert(prompts, opts and opts.prompt or "")
          idx = idx + 1
          cb(inputs[idx])
        end

        local a_cb = find_buf_keymap_cb(card_buf, "a")
        A.truthy(a_cb ~= nil, "[a] bound on predictive card")
        a_cb()

        -- Stage 1 Check now revealed; Stage 2 (ref) and Stage 3 (struct) STILL hidden!
        local s1_post = table.concat(env.ui._get_card_lines(), "\n")
        A.truthy(s1_post:find("**Check**", 1, true) ~= nil, "Stage 1 Check revealed after committing prediction")
        A.truthy(s1_post:find("Break after the increment", 1, true) ~= nil, "Stage 1 breakpoint observation shown")
        A.falsy(s1_post:lower():find("by `ref`", 1, true), "Stage 2 ref variant still hidden until [c]")
        A.falsy(s1_post:lower():find("list<int>", 1, true), "Stage 3 struct list variant still hidden")
        A.eq(ep.first_attempt.before_help, true, "first attempt recorded before help")
        A.eq(ep.first_attempt.has_prediction, true)
        A.eq(ep.first_attempt.has_mechanism, true)
        A.eq(ep.attempt_state, "before_help")
        A.eq(ep.assistance, "unobserved", "committing a prediction without L2+ keeps assistance unobserved")

        -- Advance to Stage 2 (`by_ref`) via [c]
        local c_cb = find_buf_keymap_cb(card_buf, "c")
        c_cb()
        local s2_pre = table.concat(env.ui._get_card_lines(), "\n")
        A.truthy(s2_pre:find("**Change one thing**", 1, true) ~= nil, "Stage 2 Change one thing shown after Stage 1 commit")
        A.truthy(s2_pre:find("`ref`", 1, true) ~= nil, "Stage 2 asks to pass first variable by ref")
        A.falsy(s2_pre:find("**Check**", 1, true), "Stage 2 Check hidden before Stage 2 prediction commitment")
        A.falsy(s2_pre:lower():find("list<int>", 1, true), "Stage 3 struct variant still hidden before Stage 2 commit")

        -- Commit Stage 2 with "I don't know yet" (explicitly valid prediction per Strategy §1)
        inputs = { "I don't know yet", "" }
        idx = 0
        a_cb = find_buf_keymap_cb(card_buf, "a")
        a_cb()
        local s2_post = table.concat(env.ui._get_card_lines(), "\n")
        A.truthy(s2_post:find("**Check**", 1, true) ~= nil, "Stage 2 Check revealed after Stage 2 commit")
        A.falsy(s2_post:lower():find("list<int>", 1, true), "Stage 3 still hidden until [c]")

        -- Advance to Stage 3 (`struct_mutable_list`) via [c]
        c_cb = find_buf_keymap_cb(card_buf, "c")
        c_cb()
        local s3_pre = table.concat(env.ui._get_card_lines(), "\n")
        A.truthy(s3_pre:find("`struct`", 1, true) ~= nil, "Stage 3 shows struct variant")
        A.truthy(s3_pre:find("List<int>", 1, true) ~= nil, "Stage 3 includes mutable List<int>")
        A.falsy(s3_pre:find("**Check**", 1, true), "Stage 3 Check hidden until Stage 3 prediction committed")

        inputs = { "both see 5, then only second sees 20", "struct copies list reference, not clone" }
        idx = 0
        a_cb = find_buf_keymap_cb(card_buf, "a")
        a_cb()
        local s3_post = table.concat(env.ui._get_card_lines(), "\n")
        A.truthy(s3_post:find("**Check**", 1, true) ~= nil, "Stage 3 Check revealed after Stage 3 commit")

        -- Immutable first_attempt preserved from Stage 1!
        A.eq(ep.first_attempt.before_help, true)
        A.eq(ep._private_stages[1].first_prediction, CANARY_PRED, "original Stage 1 prediction immutable in memory")
        A.eq(ep._private_stages[1].first_mechanism, CANARY_MECH, "original Stage 1 mechanism immutable in memory")
      end)

      -- Wait for async ledger writes to flush before checking on-disk JSONL.
      A.truthy(
        ctx.wait_until(function()
          return #env.ledger.read_events() >= 2
        end, 500),
        "metadata events recorded for predictive exercise"
      )
      -- Privacy check: ZERO raw prediction/mechanism text anywhere in ledger JSONL on disk!
      local raw_ledger = read_file(env.events_path) or ""
      A.falsy(raw_ledger:find(CANARY_PRED, 1, true), "raw prediction canary must NEVER be written to ledger")
      A.falsy(raw_ledger:find(CANARY_MECH, 1, true), "raw mechanism canary must NEVER be written to ledger")
      local events = env.ledger.read_events()
      A.truthy(#events >= 2, "metadata events recorded for predictive exercise")
      for _, ev in ipairs(events) do
        local ok_v, verr = env.policy.validate_event_record(ev)
        A.eq(ok_v, true, "every predictive event must pass strict policy validation: " .. tostring(verr))
        A.eq(ev.rule_id, "COACH_REF_BY_VALUE", "rule_id allowlisted and preserved")
        A.eq(ev.practice.topic_id, "ref-by-value", "topic_id preserved")
        A.eq(ev.practice.unit_id, "w01", "unit_id preserved")
      end

      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "deliberately_wrong_first_prediction_remains_contradicted_after_green_tests",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_env(ctx, "wrong_first_pred")
      local buf = make_buf(vim.fs.joinpath(env.root, "ShipmentTests.cs"), {
        "var first = new Shipment(4);",
        "var alias = first;",
        "BatchAdjustments.AdjustByValue(first);",
      })
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_win_set_cursor(0, { 3, 0 })

      with_ui_stubs(function()
        env.coach.open_card_at_cursor({ exercise_id = "shipment" })
        local ep = env.ui._get_active_episode()
        local card_buf = env.ui._get_card_buf()

        -- 1. Commit a deliberately WRONG first prediction ("first=20, alias=20")
        local inputs = { "first=20, alias=20", "assigning new Shipment(20) replaces the shared object" }
        local i = 0
        vim.ui.input = function(_, cb)
          i = i + 1
          cb(inputs[i])
        end
        find_buf_keymap_cb(card_buf, "a")()
        A.eq(ep.first_attempt.verdict, "not_run", "verdict starts not_run before check")
        A.eq(ep.first_attempt.verdict_locked, false)

        -- 2. Run green test (dotnet test passes asserting 5 and 5), contradicting wrong prediction!
        local select_seq = { 1, 1, 2 } -- test -> passed -> contradicted
        local s_idx = 0
        vim.ui.select = function(items, _opts, cb)
          s_idx = s_idx + 1
          local pick = select_seq[s_idx]
          cb(items[pick], pick)
        end
        find_buf_keymap_cb(card_buf, "v")()

        A.eq(ep.first_attempt.verdict, "contradicted", "wrong first prediction locked as contradicted")
        A.eq(ep.first_attempt.verdict_locked, true)
        A.eq(ep.prediction_result, "contradicted")
        A.eq(ep.execution_state, "passed", "test execution is green/passed")
        A.eq(ep.last_check, "test")
        A.eq(ep.independent_credit, false)

        local txt1 = table.concat(env.ui._get_card_lines(), "\n")
        A.truthy(txt1:find("contradicted", 1, true) ~= nil, "card displays contradicted verdict")
        A.truthy(txt1:find("What changed?", 1, true) ~= nil, "contradicted card asks What changed?")

        -- 3. Now retry with the right prediction AND run green tests again recording matched:
        inputs = { "first=5, alias=5", "parameter is a copied reference; rebinding only updates callee slot" }
        i = 0
        find_buf_keymap_cb(card_buf, "a")()

        select_seq = { 1, 1, 1 } -- test -> passed -> matched
        s_idx = 0
        find_buf_keymap_cb(card_buf, "v")()

        -- Advance to Stage 2, close, and reopen card:
        find_buf_keymap_cb(card_buf, "c")()
        find_buf_keymap_cb(card_buf, "q")()
        env.coach.open_card_at_cursor()

        -- Deliberately wrong first prediction MUST REMAIN contradicted even after green tests & retry!
        A.eq(ep.first_attempt.verdict, "contradicted", "first prediction remains contradicted after green tests and retry")
        A.eq(ep.prediction_result, "contradicted", "episode prediction_result remains contradicted")
        A.eq(ep.execution_state, "passed", "green test execution recorded separately")
        A.eq(ep.latest_attempt.verdict, "matched", "retry verdict tracked separately on latest_attempt")
        A.eq(ep.independent_credit, false, "zero independent credit granted")
        A.eq(ep._private_stages[1].first_prediction, "first=20, alias=20", "first prediction text stayed immutable")

        -- 4. Also verify a docs-only check leaves execution unrun and marks assisted!
        env.ui.close_card()
        vim.api.nvim_win_set_cursor(0, { 1, 0 })
        env.coach.open_card_at_cursor({ exercise_id = "shipment" })
        local ep_docs = env.ui._get_active_episode()
        card_buf = env.ui._get_card_buf()
        select_seq = { 3, 1 } -- docs (no execution prompt!) -> matched
        s_idx = 0
        find_buf_keymap_cb(card_buf, "v")()
        A.eq(ep_docs.last_check, "docs")
        A.eq(ep_docs.execution_state, "not_run", "docs check alone must leave execution unrun")
        A.eq(ep_docs.assistance, "assisted", "docs check transitions to assisted")
      end)

      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "ladder_l2_l3_l4_study_skeleton_docs_keymaps_and_budget",
    fn = function(ctx)
      local A = ctx.assert
      local env = reset_env(ctx, "l2_l3_l4_docs")
      local keymaps = require("coach.keymaps")
      local buf = make_buf(vim.fs.joinpath(env.root, "Budget.cs"), {
        "BatchAdjustments.AdjustByValue(first);",
      })
      vim.api.nvim_set_current_buf(buf)
      vim.api.nvim_win_set_cursor(0, { 1, 0 })

      with_ui_stubs(function(ui_state)
        local harness = require("harness")
        local ok_open = false
        local stats = harness.measure_ms(ctx.clock, function()
          ok_open = env.coach.open_card_at_cursor({ exercise_id = "shipment" })
        end, {
          iterations = 9,
          before = function()
            close_all_floats()
            env.ui.close_card()
            env.ui._reset_ui_state_for_tests()
            env.ladder.reset_state_for_tests()
            env.ladder.set_clock(function()
              return ctx.clock.now()
            end)
            vim.api.nvim_set_current_buf(buf)
            vim.api.nvim_win_set_cursor(0, { 1, 0 })
          end,
        })
        A.eq(ok_open, true, "opened predictive exercise shipment")
        local budget_msg = string.format(
          "predictive card open/render must stay <5.0ms median (median %.2fms, max %.2fms, n=%d, cold %.2fms discarded)",
          stats.median_ms,
          stats.max_ms,
          #stats.samples,
          stats.cold_ms
        )
        print("  INFO  " .. budget_msg)
        A.truthy(stats.median_ms < 5.0, budget_msg)

        local ep = env.ui._get_active_episode()
        local card_buf = env.ui._get_card_buf()

        -- Commit prediction first so [n] advances cleanly through L2 -> L3 -> L4
        local inputs = { "5 and 5", "reference copied by value" }
        local i = 0
        vim.ui.input = function(_, cb)
          i = i + 1
          cb(inputs[i])
        end
        find_buf_keymap_cb(card_buf, "a")()

        -- L1 -> L2
        find_buf_keymap_cb(card_buf, "n")()
        A.eq(ep.view_level, 2)
        A.eq(ep.assistance, "assisted")

        -- L2 -> L3: names mechanism + checked links (method-parameters & struct), zero myths!
        find_buf_keymap_cb(card_buf, "n")()
        A.eq(ep.view_level, 3)
        local l3_text = table.concat(env.ui._get_card_lines(), "\n")
        A.truthy(l3_text:find("https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/keywords/method-parameters", 1, true) ~= nil, "L3 cites method-parameters")
        A.truthy(l3_text:find("https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/builtin-types/struct", 1, true) ~= nil, "L3 cites structure types")
        A.falsy(l3_text:lower():find("struct means stack", 1, true), "never teach struct means stack")
        A.falsy(l3_text:lower():find("16 bytes", 1, true), "never teach size threshold as language law")

        -- [d] opens verified Microsoft Learn URL via vim.ui.open
        find_buf_keymap_cb(card_buf, "d")()
        A.eq(#ui_state.opens, 1, "[d] opened verified doc URL")
        A.eq(ui_state.opens[1], "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/keywords/method-parameters")

        -- L3 -> L4: vetted static trace sketch in study mode with ZERO AI/HTTP calls!
        find_buf_keymap_cb(card_buf, "n")()
        A.eq(ep.view_level, 4, "catalog-approved L4 sketch allowed in study mode")
        local l4_text = table.concat(env.ui._get_card_lines(), "\n")
        A.truthy(l4_text:find("Before call", 1, true) ~= nil, "L4 shows reviewed Before call blank")
        A.truthy(l4_text:find("After mutation", 1, true) ~= nil, "L4 shows reviewed After mutation blank")
        A.truthy(l4_text:find("After rebinding", 1, true) ~= nil, "L4 shows reviewed After rebinding blank")
        A.truthy(l4_text:find("___", 1, true) ~= nil, "L4 has meaningful blanks")
        A.eq(#ctx.http.http_calls, 0, "static L4 sketch makes zero HTTP/AI calls")

        -- L4 -> L5 in study mode MUST still be refused!
        find_buf_keymap_cb(card_buf, "n")()
        A.eq(ep.view_level, 4, "L5 stays blocked in study mode")
        local blocked_txt = table.concat(env.ui._get_card_lines(), "\n")
        A.truthy(blocked_txt:find("Blocked (Study Mode)", 1, true) ~= nil, "L5 refusal displayed in study mode")
        A.eq(#ctx.http.http_calls, 0, "zero HTTP calls on L5 study refusal")
      end)

      -- Keymaps contract check: 7 lowercase <leader>m* bindings + card_actions table
      local expected_m = {
        ["<leader>mc"] = true,
        ["<leader>md"] = true,
        ["<leader>mk"] = true,
        ["<leader>ml"] = true,
        ["<leader>mw"] = true,
        ["<leader>mz"] = true,
        ["<leader>ms"] = true,
      }
      local found_m = 0
      for _, row in ipairs(keymaps.bindings) do
        if expected_m[row.lhs] then
          found_m = found_m + 1
        end
      end
      A.eq(found_m, 7, "all 7 lowercase <leader>m* bindings preserved")
      for _, k in ipairs({ "a", "v", "c", "n", "f", "!", "r", "d", "k", "x", "q", "<Esc>" }) do
        A.truthy(keymaps.card_action(k) ~= nil, "card_actions must define key '" .. k .. "'")
      end
      local km_lines = table.concat(keymaps.format_lines(), "\n")
      A.truthy(km_lines:find("%[v%] record check", 1, false) ~= nil, ":CoachKeys lists [v] record check")
      A.truthy(km_lines:find("%[c%] change one thing", 1, false) ~= nil, ":CoachKeys lists [c] change one thing")

      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "fixture_structure_fresh_setup_and_both_variables_asserted",
    fn = function(ctx)
      local A = ctx.assert
      local rules = require("coach.rules")
      local detectors = require("coach.detectors")

      -- 1. Exercise metadata invariants: manual only, not automatic, separate from Studio formal items, flagged for human review.
      local ex = rules.get("COACH_REF_BY_VALUE")
      A.truthy(ex ~= nil)
      A.eq(ex.manual_only, true, "shipment exercise is manual-only")
      A.eq(ex.automatic, false, "shipment exercise is never automatic on save")
      A.eq(ex.studio_formal_item, false, "shipment exercise stays separate from Studio formal items")
      A.eq(ex.review_status, "pending_human_review", "wording flagged for human review")
      A.eq(detectors.AUTOMATIC_CODES["COACH_REF_BY_VALUE"], nil, "not in automatic save codes")

      -- 2. Synthetic C# fixture exists under tests/fixtures/Shipment.
      local fix_dir = vim.fs.joinpath(ctx.fixtures_dir, "Shipment")
      local csproj = read_file(vim.fs.joinpath(fix_dir, "Shipment.csproj"))
      local batch = read_file(vim.fs.joinpath(fix_dir, "ShipmentBatch.cs"))
      local tests_cs = read_file(vim.fs.joinpath(fix_dir, "ShipmentTests.cs"))

      A.truthy(csproj ~= nil and csproj:find("xunit", 1, true) ~= nil, "Shipment.csproj exists with xunit")
      A.truthy(batch ~= nil, "ShipmentBatch.cs exists")
      A.truthy(tests_cs ~= nil, "ShipmentTests.cs exists")

      -- Zero interface extraction in fixture!
      A.falsy(batch:match("%f[%w]interface%f[%W]"), "fixture must not declare interfaces")
      A.falsy(tests_cs:match("%f[%w]interface%f[%W]"), "fixture tests must not declare interfaces")

      -- Concrete types present
      A.truthy(batch:find("class Shipment", 1, true) ~= nil, "concrete Shipment class")
      A.truthy(batch:find("AdjustByValue(Shipment shipment)", 1, true) ~= nil, "by-value method")
      A.truthy(batch:find("AdjustByRef(ref Shipment shipment)", 1, true) ~= nil, "by-ref method")
      A.truthy(batch:find("struct ShipmentLedger", 1, true) ~= nil, "concrete struct with mutable List")
      A.truthy(batch:find("List<int> Adjustments", 1, true) ~= nil, "mutable List<int> field on struct")

      -- Fresh setup per case: two separate `var first = new Shipment(4);` setups, no shared mutable Shipment field!
      local _, setup_count = tests_cs:gsub("var first = new Shipment%(4%);", "")
      A.eq(setup_count, 2, "fresh `var first = new Shipment(4);` setup in BOTH Case 1 and Case 2")
      A.falsy(tests_cs:find("private Shipment ", 1, true), "no shared mutable Shipment field across tests")

      -- Both caller variables asserted in BOTH Shipment cases + both struct variables in Case 3!
      A.truthy(tests_cs:find("Assert.Equal(5, first.Count);", 1, true) ~= nil, "Case 1 asserts first.Count == 5")
      A.truthy(tests_cs:find("Assert.Equal(5, alias.Count);", 1, true) ~= nil, "Case 1 asserts alias.Count == 5")
      A.truthy(tests_cs:find("Assert.Equal(20, first.Count);", 1, true) ~= nil, "Case 2 asserts first.Count == 20")
      A.truthy(tests_cs:find("Assert.Equal(5, alias.Count);", 1, true) ~= nil, "Case 2 asserts alias.Count == 5")
      A.truthy(tests_cs:find("Assert.Equal(new[] { 4, 5 }, first.Adjustments);", 1, true) ~= nil, "Case 3 asserts first.Adjustments")
      A.truthy(tests_cs:find("Assert.Equal(new[] { 4, 5 }, copy.Adjustments);", 1, true) ~= nil, "Case 3 asserts copy.Adjustments before rebind")
      A.truthy(tests_cs:find("Assert.Equal(new[] { 20 }, copy.Adjustments);", 1, true) ~= nil, "Case 3 asserts copy.Adjustments after rebind")
    end,
  },

  {
    name = "dotnet_test_shipment_fixture",
    fn = function(ctx)
      local dotnet = vim.fn.exepath("dotnet")
      if not dotnet or dotnet == "" then
        ctx.pending("dotnet SDK not installed on this host; run `dotnet test` in tests/fixtures/Shipment on a .NET 8+ host")
        return
      end

      local fix_dir = vim.fs.joinpath(ctx.fixtures_dir, "Shipment")
      local res = vim.system({ dotnet, "test", "--no-restore", "--verbosity", "minimal" }, {
        cwd = fix_dir,
        text = true,
      }):wait()

      if res.code ~= 0 then
        local out = tostring(res.stdout or "") .. "\n" .. tostring(res.stderr or "")
        if out:find("NETSDK1004", 1, true) or out:find("project.assets.json", 1, true) then
          ctx.pending("NuGet packages not restored offline; run `dotnet test` inside tests/fixtures/Shipment")
          return
        end
        error("dotnet test failed (exit " .. tostring(res.code) .. "):\n" .. out)
      end
    end,
  },
}

return M
