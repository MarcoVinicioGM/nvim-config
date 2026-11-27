-- coach/init.lua
-- Entry point for the local-first C# Coach (Phase 2 + Phase 3).
-- Zero external dependencies required; degrades cleanly offline without
-- Roslyn, dotnet, git, neotest, nvim-dap, or Laya.

local M = {}

local detectors = require("coach.detectors")
local ladder = require("coach.ladder")
local ledger = require("coach.ledger")
local ui = require("coach.ui")
local keymaps = require("coach.keymaps")

M.config = {
  laya_url = vim.env.COACH_LAYA_URL or "http://127.0.0.1:8720",
  tutor_url = vim.env.COACH_TUTOR_URL or "http://127.0.0.1:8850",
  study_markers = { ".coach-study", "CURRICULUM.md", ".study-mode" },
  debounce_ms = 400, -- Tier 0/1 scan debounce on save/DiagnosticChanged
  tier2_debounce_ms = 900, -- C4: >=800ms debounce for async CPU Laya (~340ms/call)
  tier2_noise_gate = true,
  hunk_scoped = true,
  whisper_mode = true,
}

local state = {
  initialized = false,
  timers = {}, -- [bufnr] = uv_timer (Tier 0/1)
  tier2_timers = {}, -- [bufnr] = uv_timer (Tier 2 Laya noise gate)
}

local function project_root_for(bufnr)
  if vim.fs and vim.fs.root then
    local ok, root = pcall(vim.fs.root, bufnr, { ".git", ".sln", ".csproj", ".editorconfig" })
    if ok and root then
      return root
    end
  end
  return vim.fn.getcwd()
end

local function file_hash_for(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return "buf" .. tostring(bufnr)
  end
  return vim.fn.sha256(name):sub(1, 16)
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

local function snippet_for_episode(bufnr, ep)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return ep.message or ""
  end
  local total = vim.api.nvim_buf_line_count(bufnr)
  local s = math.max(0, (ep.lnum or 0) - 3)
  local e = math.min(total, (ep.end_lnum or ep.lnum or 0) + 5)
  return table.concat(vim.api.nvim_buf_get_lines(bufnr, s, e, false), "\n")
end

--- Schedule debounced (>=800ms per C4) async Tier 2 Laya noise-gate pass for newly surfaced L0 episodes.
--- Runs sequentially (max 1-3 episodes), 1500ms hard timeout; degrades to Tier 0/1 when offline.
local function schedule_tier2_noise_gate(bufnr, episodes)
  if not M.config.tier2_noise_gate or not episodes or #episodes == 0 then
    return
  end
  cancel_timer(state.tier2_timers, bufnr)

  local candidates = {}
  for _, ep in ipairs(episodes) do
    if (ep.max_level_viewed or 0) == 0 and not ep.tier2_checked then
      table.insert(candidates, ep)
    end
  end
  if #candidates == 0 then
    return
  end

  local delay = math.max(800, tonumber(M.config.tier2_debounce_ms) or 900)
  local timer = vim.uv.new_timer()
  state.tier2_timers[bufnr] = timer
  timer:start(
    delay,
    0,
    vim.schedule_wrap(function()
      cancel_timer(state.tier2_timers, bufnr)
      if not vim.api.nvim_buf_is_valid(bufnr) then
        return
      end
      local idx = 1
      local function check_next()
        if idx > #candidates or not vim.api.nvim_buf_is_valid(bufnr) then
          return
        end
        local ep = candidates[idx]
        idx = idx + 1
        ep.tier2_checked = true
        local snippet = snippet_for_episode(bufnr, ep)
        ladder.triage_finding_laya(ep, snippet, function(res)
          if res and res.decision == "stay_silent" and vim.api.nvim_buf_is_valid(bufnr) then
            if ladder.suppress_episode(bufnr, ep.id) then
              ui.publish_hints(bufnr, ladder.get_episodes(bufnr))
            end
          end
          check_next()
        end)
      end
      check_next()
    end)
  )
end

function M.scan_buffer(bufnr, opts)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return {}
  end
  if vim.bo[bufnr].buftype ~= "" then
    return {}
  end

  local root = project_root_for(bufnr)
  ladder.detect_mode(bufnr, M.config.study_markers)

  local findings = detectors.scan_buffer(bufnr, {
    coach_ns = ui.ns,
    hunk_scoped = (opts and opts.hunk_scoped ~= nil) and opts.hunk_scoped or M.config.hunk_scoped,
  })

  local episodes = ladder.process_findings(bufnr, findings, {
    file_hash = file_hash_for(bufnr),
    project_root = root,
  })

  ui.publish_hints(bufnr, episodes)

  if opts and opts.run_tier2 then
    schedule_tier2_noise_gate(bufnr, episodes)
  end

  return episodes
end

local function schedule_scan(bufnr, is_save)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  if is_save then
    ladder.record_save(bufnr)
  end
  cancel_timer(state.timers, bufnr)

  local timer = vim.uv.new_timer()
  state.timers[bufnr] = timer
  timer:start(
    M.config.debounce_ms,
    0,
    vim.schedule_wrap(function()
      cancel_timer(state.timers, bufnr)
      if vim.api.nvim_buf_is_valid(bufnr) then
        M.scan_buffer(bufnr, { run_tier2 = is_save })
      end
    end)
  )
end

-- ==================== KEYMAP ACTIONS ====================

function M.open_card_at_cursor()
  local bufnr = vim.api.nvim_get_current_buf()
  local lnum = vim.api.nvim_win_get_cursor(0)[1] - 1
  local ep = ladder.find_episode_near(bufnr, lnum)
  if not ep and vim.bo[bufnr].filetype == "cs" then
    M.scan_buffer(bufnr, { hunk_scoped = false })
    ep = ladder.find_episode_near(bufnr, lnum)
  end
  ui.open_card(ep)
end

function M.open_ledger()
  ui.open_ledger()
end

function M.toggle_quiet()
  local quiet = ladder.toggle_quiet()
  vim.notify("Coach quiet mode: " .. (quiet and "ON (muted for session)" or "OFF"), vim.log.levels.INFO)
  if quiet then
    ui.clear_hints(vim.api.nvim_get_current_buf())
  end
end

function M.escape_hatch_explain()
  local bufnr = vim.api.nvim_get_current_buf()
  ladder.detect_mode(bufnr, M.config.study_markers)
  local mode = ladder.get_mode()
  if mode == "study" then
    vim.notify(
      "Study-lab guard active (SOUL.md): <leader>aE direct escape hatch is disabled in study mode. Run :CoachMode work for non-study code.",
      vim.log.levels.WARN,
      { title = "Coach" }
    )
    return
  end

  local lnum = vim.api.nvim_win_get_cursor(0)[1] - 1
  local ep = ladder.find_episode_near(bufnr, lnum)
  if ep then
    ep.bypassed_ladder = true
    ladder.escalate(ep, 5, { mode = "work", record_ledger = false })
  end

  pcall(ledger.record, {
    mode = "work",
    event_type = "bypassed_ladder",
    rule_id = ep and ep.rule_id or "DIRECT_ESCAPE",
    habit_category = ep and ep.habit_category or "general",
    blind_spot_match = ep and ep.blind_spot_match or false,
    level = 5,
    max_level_viewed = 5,
    bypassed_ladder = true,
    llm_tier = "deep",
    project_root = project_root_for(bufnr),
  })

  require("ai-tools").ask("explain", { skip_socratic_guard = true })
end

function M.capture_concept(opts)
  require("coach.capture").capture_at_cursor(opts)
end

function M.diff_coach(opts)
  require("coach.diff_coach").review_staged(opts)
end

function M.weekly_review()
  -- Phase 5 ships coach/review.lua; until then surface the rolling 7-day ledger view.
  ui.open_ledger()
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
    local arg = vim.trim(cmd.args or "")
    if arg == "" then
      vim.notify("Coach mode: " .. ladder.get_mode(), vim.log.levels.INFO)
      return
    end
    local mode, err = ladder.set_mode(arg)
    if err then
      vim.notify("CoachMode: " .. err, vim.log.levels.ERROR)
    else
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
      vim.notify("Coach quiet mode: ON (session)", vim.log.levels.INFO)
    elseif arg == "off" or arg == "0" then
      ladder.set_quiet(false)
      vim.notify("Coach quiet mode: OFF", vim.log.levels.INFO)
    else
      local mins = tonumber(arg:match("^(%d+)m?$")) or 30
      ladder.set_quiet(mins * 60)
      vim.notify(string.format("Coach quiet mode: ON (%d min)", mins), vim.log.levels.INFO)
    end
  end, {
    nargs = "?",
    complete = function()
      return { "30m", "60m", "session", "off" }
    end,
    desc = "Mute Coach nudges (30m|session|off)",
  })

  vim.api.nvim_create_user_command("CoachCard", function()
    M.open_card_at_cursor()
  end, { desc = "Open Coach Socratic card at cursor" })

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
end

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})

  if M.config.laya_url then
    local ok_s1, s1 = pcall(require, "utils.system1")
    if ok_s1 and s1.set_url then
      s1.set_url(M.config.laya_url)
    end
  end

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

  -- Softly attach neotest failure coach if neotest is already loaded (no hard dep)
  pcall(function()
    require("coach.test_coach").attach()
  end)

  local group = vim.api.nvim_create_augroup("CoachCore", { clear = true })

  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    pattern = "*.cs",
    callback = function(ev)
      schedule_scan(ev.buf, true)
    end,
  })

  vim.api.nvim_create_autocmd("DiagnosticChanged", {
    group = group,
    pattern = "*.cs",
    callback = function(ev)
      if ev.data and ev.data.namespace == ui.ns then
        return
      end
      schedule_scan(ev.buf, false)
    end,
  })

  vim.api.nvim_create_autocmd("BufUnload", {
    group = group,
    callback = function(ev)
      cancel_timer(state.timers, ev.buf)
      cancel_timer(state.tier2_timers, ev.buf)
      ladder.clear_buffer(ev.buf)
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

  -- Flush unsent telemetry events & concepts asynchronously on VimLeavePre (silent offline)
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      local b = package.loaded["coach.bridge"]
      if type(b) == "table" and b.flush_on_leave then
        pcall(b.flush_on_leave)
      end
    end,
  })

  return M
end

return M
