-- coach/init.lua
-- Entry point for the local-first C# Coach core (Phase 2).
-- Zero external dependencies required; degrades cleanly offline without
-- Roslyn, dotnet, git, or Laya.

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
  debounce_ms = 400,
  hunk_scoped = true,
  whisper_mode = true,
}

local state = {
  initialized = false,
  timers = {}, -- [bufnr] = uv_timer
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

local function cancel_timer(bufnr)
  local t = state.timers[bufnr]
  if t then
    pcall(function()
      t:stop()
      t:close()
    end)
    state.timers[bufnr] = nil
  end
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
  return episodes
end

local function schedule_scan(bufnr, is_save)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  if is_save then
    ladder.record_save(bufnr)
  end
  cancel_timer(bufnr)

  local timer = vim.uv.new_timer()
  state.timers[bufnr] = timer
  timer:start(
    M.config.debounce_ms,
    0,
    vim.schedule_wrap(function()
      cancel_timer(bufnr)
      if vim.api.nvim_buf_is_valid(bufnr) then
        M.scan_buffer(bufnr)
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
    -- Run an explicit on-demand full-buffer scan if user asks for <leader>mc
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
    event_type = "hint_escalated",
    rule_id = ep and ep.rule_id or "DIRECT_ESCAPE",
    habit_category = ep and ep.habit_category or "general",
    blind_spot_match = ep and ep.blind_spot_match or false,
    level = 5,
    max_level_viewed = 5,
    bypassed_ladder = true,
    llm_tier = "deep",
    project_root = project_root_for(bufnr),
  })

  require("ai-tools").ask("explain")
end

function M.capture_concept()
  local word = vim.fn.expand("<cword>")
  if not word or word == "" then
    vim.notify("Coach: place cursor on a symbol to capture.", vim.log.levels.INFO)
    return
  end
  local bufnr = vim.api.nvim_get_current_buf()
  pcall(ledger.record, {
    mode = ladder.get_mode(),
    event_type = "concept_captured",
    rule_id = "CONCEPT",
    habit_category = "general",
    level = 0,
    max_level_viewed = 0,
    project_root = project_root_for(bufnr),
  })
  vim.notify("Coach: captured concept '" .. word .. "' to local ledger (Study Studio sync arrives in Phase 3/4).", vim.log.levels.INFO)
end

function M.diff_coach()
  vim.notify("Coach: commit-time diff coach (<leader>md) arrives in Phase 3.", vim.log.levels.INFO)
end

function M.weekly_review()
  -- In Phase 2, surface the 7-day rolling ledger summary directly.
  ui.open_ledger()
end

function M.sync_tutor()
  vim.notify(
    string.format("Coach: Study Studio sync (%s) arrives in Phase 4. Local events are safely spooled in %s.", M.config.tutor_url, ledger.get_path()),
    vim.log.levels.INFO
  )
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
end

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})

  if M.config.laya_url then
    local ok_s1, s1 = pcall(require, "utils.system1")
    if ok_s1 and s1.set_url then
      s1.set_url(M.config.laya_url)
    end
  end

  if state.initialized then
    return M
  end
  state.initialized = true

  register_commands()
  keymaps.apply()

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
      -- Skip events caused by our own coach namespace
      if ev.data and ev.data.namespace == ui.ns then
        return
      end
      schedule_scan(ev.buf, false)
    end,
  })

  vim.api.nvim_create_autocmd("BufUnload", {
    group = group,
    callback = function(ev)
      cancel_timer(ev.buf)
      ladder.clear_buffer(ev.buf)
    end,
  })

  return M
end

return M
