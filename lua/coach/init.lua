-- coach/init.lua
-- Entry point for the local-first C# Coach (Phase 2 + Phase 3).
-- Zero external dependencies required; degrades cleanly offline without
-- Roslyn, dotnet, git, neotest, or nvim-dap.

local M = {}

local detectors = require("coach.detectors")
local ladder = require("coach.ladder")
local ledger = require("coach.ledger")
local policy = require("coach.policy")
local rules = require("coach.rules")
local ui = require("coach.ui")
local keymaps = require("coach.keymaps")

M.config = {
  tutor_url = vim.env.COACH_TUTOR_URL or "http://127.0.0.1:8850",
  study_markers = { ".coach-study", "CURRICULUM.md", ".study-mode" },
  debounce_ms = 400, -- Bounded save coalesce timer (BufWritePost only; zero DiagnosticChanged/TextChanged)
  hunk_scoped = true,
  whisper_mode = true,
}

local state = {
  initialized = false,
  timers = {}, -- [bufnr] = uv_timer
  generations = {}, -- [bufnr] = monotonically increasing integer generation
  root_cache = {}, -- [bufnr] = { name = string, pv = number, root = string }
  hash_cache = {}, -- [bufnr] = { name = string, hash = string }
}

local function next_generation(bufnr)
  local g = (state.generations[bufnr] or 0) + 1
  state.generations[bufnr] = g
  return g
end

local function is_csharp_buffer(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  if vim.bo[bufnr].buftype ~= "" then
    return false
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return false
  end
  if vim.bo[bufnr].filetype == "cs" then
    return true
  end
  return name:lower():sub(-3) == ".cs"
end

local function project_root_for(bufnr)
  local valid = type(bufnr) == "number" and vim.api.nvim_buf_is_valid(bufnr)
  local name = valid and vim.api.nvim_buf_get_name(bufnr) or ""
  if valid and name ~= "" then
    local cached = state.root_cache[bufnr]
    if cached and cached.name == name then
      return cached.root
    end
  end

  local resolved = nil
  if vim.fs and vim.fs.root then
    local ok, root = pcall(vim.fs.root, bufnr, { ".git", ".sln", ".csproj", ".editorconfig" })
    if ok and root then
      resolved = root
    end
  end
  if not resolved and valid and type(name) == "string" and name ~= "" then
    local dir = vim.fn.fnamemodify(name, ":p:h")
    if dir and dir ~= "" then
      resolved = dir
    end
  end
  if not resolved then
    resolved = vim.fn.getcwd()
  end

  if valid and name ~= "" then
    state.root_cache[bufnr] = { name = name, root = resolved }
  end
  return resolved
end

local function file_hash_for(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return "buf" .. tostring(bufnr)
  end
  local cached = state.hash_cache[bufnr]
  if cached and cached.name == name then
    return cached.hash
  end
  local hash = vim.fn.sha256(name):sub(1, 16)
  state.hash_cache[bufnr] = { name = name, hash = hash }
  return hash
end

local function cancel_timer(map, bufnr)
  local t = map[bufnr]
  if t then
    pcall(function()
      t:stop()
      t:close()
    end)
    map[bufnr] = nil
  end
end

local function cancel_all_timers()
  local bufs = {}
  for b, _ in pairs(state.timers) do
    table.insert(bufs, b)
  end
  for _, b in ipairs(bufs) do
    cancel_timer(state.timers, b)
    next_generation(b)
  end
  state.root_cache = {}
  state.hash_cache = {}
end

--- Explicit legacy-compatible buffer scan (manual when `opts.hunk_scoped == false`).
--- Fixes Lua `and/or` bug so explicit `hunk_scoped = false` is preserved.
--- Never widens scope when `hunk_scoped` is true and `eligible_ranges` are absent/empty.
function M.scan_buffer(bufnr, opts)
  opts = opts or {}
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return {}
  end
  if vim.bo[bufnr].buftype ~= "" then
    return {}
  end

  local root = opts.project_root or project_root_for(bufnr)
  ladder.detect_mode(bufnr, M.config.study_markers)

  local hunk_scoped = M.config.hunk_scoped
  if opts.hunk_scoped ~= nil then
    hunk_scoped = opts.hunk_scoped
  end

  local findings = detectors.scan_buffer(bufnr, {
    coach_ns = ui.ns,
    hunk_scoped = hunk_scoped,
    eligible_ranges = opts.eligible_ranges,
    automatic = opts.automatic,
    allowed_namespaces = opts.allowed_namespaces,
    require_attached_client = opts.require_attached_client,
  })

  local episodes = ladder.process_findings(bufnr, findings, {
    file_hash = file_hash_for(bufnr),
    project_root = root,
    origin = hunk_scoped and "save" or "manual",
    cued = true,
    max_per_save = opts.max_per_save or 1,
    active_topic = opts.active_topic,
    reconcile = opts.reconcile == true,
    now = opts.now,
    mode_override = opts.mode_override,
  })

  ui.publish_hints(bufnr, episodes, { now = opts.now })

  return episodes
end

--- Bounded automatic save pipeline (separated from manual inspection & verification):
---   1. Rejects non-C#, generated, oversized, and suppressed contexts BEFORE work.
---   2. Runs async `git diff --unified=0 -- :(literal)<relpath>` against the index (zero padding).
---   3. Re-checks staleness (generation + changedtick) and suppression AGAIN BEFORE display.
---   4. Surfaces at most 1 eligible finding per buffer; zero toasts, focus changes, or AI calls.
function M.save_scan(bufnr, opts, on_done)
  if type(opts) == "function" then
    on_done = opts
    opts = {}
  end
  opts = opts or {}
  on_done = on_done or function() end
  bufnr = bufnr or vim.api.nvim_get_current_buf()

  local function finish(episodes, skip_reason)
    on_done(episodes or {}, skip_reason)
  end

  if not is_csharp_buffer(bufnr) then
    finish({}, "not_csharp_file")
    return nil
  end

  local now = opts.now
  local suppressed, sup_reason = ladder.should_suppress_environment(bufnr, now, { mode_override = opts.mode_override })
  if suppressed then
    if sup_reason == "quiet_mode" then
      ui.clear_all_hints()
    end
    finish(ladder.get_episodes(bufnr), sup_reason)
    return nil
  end

  if detectors.is_generated_buffer(bufnr) then
    finish({}, "generated_file")
    return nil
  end

  local ok_lim, lim_reason = detectors.check_buffer_limits(bufnr)
  if not ok_lim then
    finish({}, lim_reason)
    return nil
  end

  local gen = opts.generation or state.generations[bufnr] or next_generation(bufnr)
  local tick = opts.changedtick or vim.api.nvim_buf_get_changedtick(bufnr)
  local root = opts.root or project_root_for(bufnr)
  local file_hash = file_hash_for(bufnr)

  local function is_stale()
    if not vim.api.nvim_buf_is_valid(bufnr) then
      return true
    end
    if state.generations[bufnr] ~= gen then
      return true
    end
    if vim.api.nvim_buf_get_changedtick(bufnr) ~= tick then
      return true
    end
    return false
  end

  return detectors.get_eligible_ranges_async(bufnr, root, {
    changedtick = tick,
    is_stale = is_stale,
    rel_path = opts.rel_path,
    max_changed_lines = opts.max_changed_lines,
  }, function(ranges, range_reason)
    if is_stale() then
      finish({}, "stale")
      return
    end

    -- Re-check suppression AGAIN before display!
    local sup2, sup2_reason = ladder.should_suppress_environment(bufnr, now, { mode_override = opts.mode_override })
    if sup2 then
      if sup2_reason == "quiet_mode" then
        ui.clear_all_hints()
      end
      finish(ladder.get_episodes(bufnr), sup2_reason)
      return
    end

    if range_reason or #ranges == 0 then
      finish({}, range_reason or "no_eligible_ranges")
      return
    end

    local findings, scan_reason = detectors.scan_eligible(bufnr, ranges, {
      coach_ns = ui.ns,
      automatic = true,
      allowed_namespaces = opts.allowed_namespaces,
      require_attached_client = opts.require_attached_client,
    })
    if scan_reason then
      finish({}, scan_reason)
      return
    end

    local episodes, _, proc_reason = ladder.process_findings(bufnr, findings, {
      file_hash = file_hash,
      project_root = root,
      origin = "save",
      cued = true,
      max_per_save = 1,
      active_topic = opts.active_topic,
      revision = tick,
      reconcile = false, -- Verification is separated into M.verify_buffer.
      now = now,
      mode_override = opts.mode_override,
      record_ledger = opts.record_ledger,
    })
    if proc_reason then
      finish(episodes, proc_reason)
      return
    end

    ui.publish_hints(bufnr, episodes, { now = now })
    finish(episodes, nil)
  end)
end

--- Separated verification path: explicitly reconciles active episodes against a fresh
--- analyzer snapshot without widening save scope or inferring `resolved_self`.
function M.verify_buffer(bufnr, opts)
  opts = opts or {}
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return {}
  end
  local findings = detectors.scan_roslyn(bufnr, ui.ns, {
    automatic = opts.automatic ~= false,
    allowed_namespaces = opts.allowed_namespaces,
    require_attached_client = opts.require_attached_client,
  })
  local closed = ladder.reconcile_findings(bufnr, findings, opts)
  ui.publish_hints(bufnr, ladder.get_episodes(bufnr), { now = opts.now })
  return closed
end

local function schedule_save_scan(bufnr, opts)
  opts = opts or {}
  if not is_csharp_buffer(bufnr) then
    return false, "not_csharp_file"
  end

  local now = opts.now
  local gen = next_generation(bufnr)
  cancel_timer(state.timers, bufnr)

  ladder.record_save(bufnr, now)

  -- Reject BEFORE work (fourth save in 30s suppresses this buffer; never replays later).
  local suppressed, sup_reason = ladder.should_suppress_environment(bufnr, now, { mode_override = opts.mode_override })
  if suppressed then
    if sup_reason == "quiet_mode" then
      ui.clear_all_hints()
    end
    return false, sup_reason
  end

  if detectors.is_generated_buffer(bufnr) then
    return false, "generated_file"
  end

  local ok_lim, lim_reason = detectors.check_buffer_limits(bufnr)
  if not ok_lim then
    return false, lim_reason
  end

  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local root = project_root_for(bufnr)

  local timer = vim.uv.new_timer()
  state.timers[bufnr] = timer
  timer:start(
    M.config.debounce_ms,
    0,
    vim.schedule_wrap(function()
      cancel_timer(state.timers, bufnr)
      if not vim.api.nvim_buf_is_valid(bufnr) then
        return
      end
      if state.generations[bufnr] ~= gen then
        return
      end
      if vim.api.nvim_buf_get_changedtick(bufnr) ~= tick then
        return
      end
      M.save_scan(bufnr, {
        generation = gen,
        changedtick = tick,
        root = root,
        now = now,
        mode_override = opts.mode_override,
      })
    end)
  )
  return true, nil
end

-- ==================== KEYMAP ACTIONS ====================

--- Open (or reuse) a manual predictive practice exercise at the given buffer/line.
--- Works without LSP, Tree-sitter parser, or Git.
function M.open_practice_exercise(exercise_id, opts)
  opts = opts or {}
  local ex = rules.get_exercise(exercise_id)
  if not ex then
    vim.notify("Coach: unknown practice exercise '" .. tostring(exercise_id) .. "'", vim.log.levels.WARN)
    return false, "unknown_exercise"
  end

  local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
  local lnum = opts.lnum
  if lnum == nil then
    lnum = vim.api.nvim_win_get_cursor(0)[1] - 1
  end

  -- Reuse an existing open episode for this exercise at this exact line if present.
  local existing = ladder.find_episode_at(bufnr, lnum, 0)
  if existing and existing.rule_id == ex.id then
    return ui.open_card(existing)
  end

  local root = opts.project_root or project_root_for(bufnr)
  -- Capture live origin ONCE and thread through episode creation + open/render
  -- (preserves fresh realpath & study-marker checks while avoiding 7x duplicate fs walks).
  local has_named_buf = type(bufnr) == "number"
    and bufnr > 0
    and vim.api.nvim_buf_is_valid(bufnr)
    and vim.api.nvim_buf_get_name(bufnr) ~= ""
  local origin = has_named_buf and policy.capture_origin({ bufnr = bufnr })
    or (type(root) == "string" and root ~= "" and policy.capture_origin({ path = root }) or nil)
  local resolved_mode = opts.mode
  if resolved_mode ~= "study" and resolved_mode ~= "work" then
    resolved_mode = origin and policy.resolve_mode_from_origin(origin, {})
      or policy.resolve_mode({ bufnr = bufnr, path = root })
  end

  local ep = ladder.new_episode({
    rule_id = ex.id,
    topic_id = ex.topic_id,
    unit_id = ex.unit_id,
    origin = "manual",
    cued = false,
    source = "predictive",
    bufnr = bufnr,
    file_hash = file_hash_for(bufnr),
    project_root = root,
    canonical_root = origin and origin.canonical_root or nil,
    origin_snapshot = origin,
    lnum = lnum,
    end_lnum = lnum,
    mode = resolved_mode,
    now = opts.now,
  })
  ep = ladder.register_episode(bufnr, ep) or ep
  return ui.open_card(ep, { origin = origin, mode = resolved_mode })
end

--- Manual inspection at cursor (`<leader>mc`): never jumps to an unrelated distant episode.
--- On a clean line without an active episode or finding, offers a tiny spoiler-free
--- practice chooser (or opens an explicit exercise via `opts.exercise_id`) without requiring
--- LSP, Tree-sitter parser, or Git.
function M.open_card_at_cursor(opts)
  opts = opts or {}
  local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
  local lnum = opts.lnum
  if lnum == nil then
    lnum = vim.api.nvim_win_get_cursor(0)[1] - 1
  end

  if type(opts.exercise_id) == "string" and opts.exercise_id ~= "" then
    return M.open_practice_exercise(opts.exercise_id, {
      bufnr = bufnr,
      lnum = lnum,
      project_root = opts.project_root,
      mode = opts.mode,
      now = opts.now,
    })
  end

  local ep = ladder.find_episode_at(bufnr, lnum, 0)
  if ep then
    return ui.open_card(ep)
  end

  if is_csharp_buffer(bufnr) then
    local manual = detectors.inspect_manual(bufnr, lnum, { coach_ns = ui.ns })
    if manual and manual.findings and #manual.findings > 0 then
      local f = manual.findings[1]
      local eps = ladder.process_findings(bufnr, { f }, {
        file_hash = file_hash_for(bufnr),
        project_root = project_root_for(bufnr),
        origin = "manual",
        cued = true,
        ignore_cooldown = true,
        max_per_save = 1,
        reconcile = false,
      })
      ep = ladder.find_episode_at(bufnr, lnum, 0) or (eps and eps[1]) or nil
      if ep then
        return ui.open_card(ep)
      end
    end
  end

  -- Clean line: never jump to an unrelated distant episode; offer tiny practice chooser.
  return ui.open_practice_chooser({
    bufnr = bufnr,
    lnum = lnum,
    project_root = opts.project_root or project_root_for(bufnr),
    file_hash = file_hash_for(bufnr),
    mode = opts.mode,
    on_select = function(ex_id)
      M.open_practice_exercise(ex_id, {
        bufnr = bufnr,
        lnum = lnum,
        project_root = opts.project_root,
        mode = opts.mode,
        now = opts.now,
      })
    end,
  })
end

function M.open_ledger()
  ui.open_ledger()
end

function M.toggle_quiet()
  local quiet = ladder.toggle_quiet()
  vim.notify("Coach quiet mode: " .. (quiet and "ON (muted for session)" or "OFF"), vim.log.levels.INFO)
  if quiet then
    cancel_all_timers()
    ui.clear_all_hints()
  end
end

function M._get_generation(bufnr)
  return state.generations[bufnr] or 0
end

function M._cancel_all_timers()
  cancel_all_timers()
end

function M.escape_hatch_explain(_opts)
  -- Unchecked bypass flags are intentionally ignored.
  local bufnr = vim.api.nvim_get_current_buf()
  local lnum = vim.api.nvim_win_get_cursor(0)[1] - 1

  -- Bind origin & context synchronously BEFORE confirmation prompt or any async callback.
  local origin = policy.capture_origin({ bufnr = bufnr })
  local auth = policy.authorize_entrypoint({
    origin = origin,
    action = "direct_escape",
    model = "deep",
  })
  if not auth.allowed then
    if auth.redirect_to_card then
      local ep = ladder.find_episode_at(bufnr, lnum, 1)
      if ep then
        ui.open_card(ep)
      else
        vim.notify(policy.STUDY_REFUSAL_MSG, vim.log.levels.WARN, { title = "Coach" })
      end
    else
      vim.notify(
        "Direct work escape blocked by policy: " .. policy.format_denial_reason(auth.reason),
        vim.log.levels.WARN,
        { title = "Coach" }
      )
    end
    return false, auth.reason
  end

  local ui_helpers = require("utils.ui-helpers")
  local apply = require("utils.ai-apply")
  local code, errors = ui_helpers.get_context_data()
  local pre_ctx = {
    code = code,
    errors = errors,
    filetype = vim.bo[bufnr].filetype,
    target = apply.get_target(),
  }

  local ep = ladder.find_episode_at(bufnr, lnum, 1)
  if not ep then
    ep = ladder.new_episode({
      rule_id = "DIRECT_ESCAPE",
      origin = "ai",
      cued = false,
      bufnr = bufnr,
      file_hash = file_hash_for(bufnr),
      project_root = origin.canonical_root or project_root_for(bufnr),
      canonical_root = origin.canonical_root,
      lnum = lnum,
      end_lnum = lnum,
      mode = "work",
    })
  end

  -- Work escape ALWAYS requires affirmative confirmation (cancel is default).
  vim.ui.select(
    { "No — cancel", "Yes — confirm direct work escape (logged)" },
    { prompt = "Confirm direct work escape to AI Explain/Fix (" .. tostring(ep.rule_id) .. ")?" },
    function(choice)
      if not choice or choice:sub(1, 3) ~= "Yes" then
        return
      end

      -- Re-verify origin, mode, and active root after confirmation!
      local live = policy.authorize_reopen(origin, { check_current_root = true })
      if not live.allowed then
        vim.notify(
          "Direct work escape cancelled by policy: " .. tostring(live.reason),
          vim.log.levels.WARN,
          { title = "Coach" }
        )
        return
      end

      local post_auth = policy.authorize_entrypoint({
        origin = origin,
        action = "direct_escape",
        model = "deep",
      })
      if not post_auth.allowed then
        vim.notify(
          "Direct work escape cancelled by policy: " .. tostring(post_auth.reason),
          vim.log.levels.WARN,
          { title = "Coach" }
        )
        return
      end

      -- Route through the single reducer: logs bypassed_ladder ONCE (idempotent per episode).
      local byp = ladder.reduce(ep, {
        type = "bypass",
        confirmed = true,
        mode = "work",
        origin = origin,
        llm_tier = "deep",
      })
      if byp.denied then
        vim.notify(tostring(byp.message or byp.reason), vim.log.levels.WARN, { title = "Coach" })
        return
      end

      require("ai-tools").ask("explain", {
        origin = origin,
        captured_ctx = pre_ctx,
        episode = ep,
        model = "deep",
      })
    end
  )
  return true, nil
end

function M.capture_concept(opts)
  require("coach.capture").capture_at_cursor(opts)
end

function M.diff_coach(opts)
  require("coach.diff_coach").review_staged(opts)
end

function M.weekly_review(opts)
  return ui.open_weekly_review(opts)
end

function M.sync_tutor(opts)
  local ok_b, bridge = pcall(require, "coach.bridge")
  if not ok_b then
    vim.notify("Coach: failed to load coach.bridge: " .. tostring(bridge), vim.log.levels.WARN)
    return
  end
  opts = opts or {}
  bridge.sync_all({
    notify = opts.notify ~= false,
    force_context = opts.force_context ~= false,
  }, opts.on_done)
end

-- ==================== COMMANDS & SETUP ====================

local function register_commands()
  vim.api.nvim_create_user_command("CoachMode", function(cmd)
    local cur_buf = vim.api.nvim_get_current_buf()
    local arg = vim.trim(cmd.args or "")
    if arg == "" then
      vim.notify("Coach mode: " .. ladder.get_mode({ bufnr = cur_buf }), vim.log.levels.INFO)
      return
    end
    local mode, err = ladder.set_mode(arg, { bufnr = cur_buf })
    if err then
      vim.notify("CoachMode: " .. err, vim.log.levels.ERROR)
    else
      if mode == "study" and ui.close_card then
        pcall(ui.close_card)
      end
      vim.notify("Coach mode set to: " .. mode, vim.log.levels.INFO)
    end
  end, {
    nargs = "?",
    complete = function()
      return { "study", "work", "auto" }
    end,
    desc = "Get or set Coach mode (study|work|auto)",
  })

  vim.api.nvim_create_user_command("CoachQuiet", function(cmd)
    local arg = vim.trim(cmd.args or "")
    if arg == "" or arg == "session" then
      ladder.set_quiet("session")
      cancel_all_timers()
      ui.clear_all_hints()
      vim.notify("Coach quiet mode: ON (session)", vim.log.levels.INFO)
    elseif arg == "off" or arg == "0" then
      ladder.set_quiet(false)
      vim.notify("Coach quiet mode: OFF", vim.log.levels.INFO)
    else
      local mins = tonumber(arg:match("^(%d+)m?$")) or 30
      ladder.set_quiet(mins * 60)
      cancel_all_timers()
      ui.clear_all_hints()
      vim.notify(string.format("Coach quiet mode: ON (%d min)", mins), vim.log.levels.INFO)
    end
  end, {
    nargs = "?",
    complete = function()
      return { "30m", "60m", "session", "off" }
    end,
    desc = "Mute Coach nudges (30m|session|off)",
  })

  vim.api.nvim_create_user_command("CoachCard", function(cmd)
    local arg = vim.trim(cmd.args or "")
    if arg ~= "" then
      M.open_card_at_cursor({ exercise_id = arg })
    else
      M.open_card_at_cursor()
    end
  end, {
    nargs = "?",
    complete = function()
      local out = {}
      for _, ex in ipairs(rules.predictive_exercises()) do
        table.insert(out, ex.id)
        for _, alias in ipairs(ex.aliases or {}) do
          table.insert(out, alias)
        end
      end
      return out
    end,
    desc = "Open Coach card or practice exercise at cursor",
  })

  vim.api.nvim_create_user_command("CoachLedger", function()
    M.open_ledger()
  end, { desc = "Open Coach Mistake Ledger" })

  vim.api.nvim_create_user_command("CoachDiff", function()
    M.diff_coach()
  end, { desc = "Run commit-time Socratic diff review on staged *.cs" })

  vim.api.nvim_create_user_command("CoachCapture", function()
    M.capture_concept()
  end, { desc = "Capture C# concept at cursor into local inbox" })

  vim.api.nvim_create_user_command("CoachSync", function()
    M.sync_tutor()
  end, { desc = "Sync Coach telemetry & context with C# Study Studio" })

  policy.register_commands()
end

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})

  local ok_b, bridge = pcall(require, "coach.bridge")
  if ok_b and opts and opts.tutor_url and bridge.set_url then
    bridge.set_url(opts.tutor_url)
  end

  if state.initialized then
    return M
  end
  state.initialized = true

  register_commands()
  keymaps.apply()

  -- Note: `coach.test_coach` is registered ONCE via `plugins/csharp.lua`
  -- extending LazyVim's test.core extra `opts.consumers.coach`.

  local group = vim.api.nvim_create_augroup("CoachCore", { clear = true })

  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    pattern = "*.cs",
    callback = function(ev)
      schedule_save_scan(ev.buf)
    end,
  })

  -- Note: DiagnosticChanged trigger intentionally removed in v4 P07.
  -- Neovim 0.10.4 sends data.diagnostics without top-level data.namespace, causing feedback loops.
  -- No TextChanged/TextChangedI scans either.

  vim.api.nvim_create_autocmd("BufUnload", {
    group = group,
    callback = function(ev)
      cancel_timer(state.timers, ev.buf)
      state.generations[ev.buf] = nil
      state.root_cache[ev.buf] = nil
      state.hash_cache[ev.buf] = nil
      ladder.clear_buffer(ev.buf)
      ui.clear_hints(ev.buf)
    end,
  })

  -- Lazily refresh tutor-snapshot.json (15-min TTL) on first C# buffer enter (silent offline)
  vim.api.nvim_create_autocmd("BufEnter", {
    group = group,
    pattern = "*.cs",
    callback = function()
      local b = package.loaded["coach.bridge"]
      if type(b) == "table" and b.fetch_context then
        pcall(b.fetch_context, { force = false })
      end
    end,
  })

  -- v4 P12: No exit-time HTTP flush or exit wait. Durable spool segments remain safe on disk
  -- and drain on startup of the next eligible session, quiet retry timer, or <leader>ms.

  return M
end

return M
