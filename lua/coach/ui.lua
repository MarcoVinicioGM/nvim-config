-- coach/ui.lua
-- Whisper-mode UI for the C# Coach (v4 P06 policy-gated):
--   * Dedicated `coach` diagnostic namespace (HINT severity only, zero popups/toasts on save)
--   * Lualine badge component (`💡N`, pulse-throttled to max 1 pulse / 5 min)
--   * Interactive Socratic Card float (`<leader>mc`) across L1-L5 routed through coach/policy.lua
--     and coach/ladder.lua's single reducer (legacy guard card deleted; zero unchecked bypass flags)
--   * Mistake Ledger float (`<leader>ml`)

local M = {}

local rules = require("coach.rules")
local ladder = require("coach.ladder")
local ledger = require("coach.ledger")
local policy = require("coach.policy")
local keymaps = require("coach.keymaps")
local ui_helpers = require("utils.ui-helpers")

local builtin_ui_select = vim.ui.select

M.ns = vim.api.nvim_create_namespace("coach")

-- Single reusable focusable Coach window shared across card, staged review, ledger, keys,
-- retrieval, and test views (Strategy §4 / P11).
local card_buf_mgr = ui_helpers.create_buffer_manager("Coach")
local card_win_mgr = ui_helpers.create_window_manager(card_buf_mgr)

local badge_state = {
  counts = {}, -- [bufnr] = N
  labels = {}, -- [bufnr] = cached formatted badge string ("💡N")
  published_sigs = {}, -- [bufnr] = canonical signature string of last published diagnostic set
  pulsed_until = 0,
}

local card_state = {
  ep = nil,
  origin = nil,
  req_id = 0,
  active_reveal_id = nil,
  prev_win = nil,
  active_view = nil, -- "card" | "review" | "ledger" | "keys" | "retrieval" | "test" | nil
  view_seq = 0,
  configured_buf = nil,
  configured_ft = nil,
}

-- ==================== PASSIVE WHISPER SURFACE (L0) ====================

local function repaint_lualine()
  pcall(function()
    if package.loaded.lualine then
      require("lualine").refresh({ place = { "statusline" } })
    end
  end)
end

local function diag_signature(bufnr, diags)
  if not diags or #diags == 0 then
    return ""
  end
  local parts = {}
  for _, d in ipairs(diags) do
    table.insert(
      parts,
      string.format(
        "%d:%d:%d:%d:%d:%s:%s",
        bufnr,
        d.lnum or 0,
        d.col or 0,
        d.end_lnum or 0,
        d.end_col or 0,
        tostring(d.severity or 0),
        tostring(d.message or "")
      )
    )
  end
  table.sort(parts)
  return table.concat(parts, "\n")
end

--- Publish neutral L0 HINT-severity diagnostics ONLY when they add information and changed
--- since the last publication. Never opens floats or toasts; never leaks rule code/topic/star.
--- Prefers badge-only when native analyzer diagnostics already explain the line.
--- Returns true if diagnostics or badge state actually changed, false if no-op.
function M.publish_hints(bufnr, episodes, opts)
  opts = opts or {}
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end

  local now = opts.now
  if ladder.is_quiet(now) then
    return M.clear_all_hints()
  end

  local diags = {}
  local badge_count = 0
  for _, ep in ipairs(episodes or {}) do
    badge_count = badge_count + 1
    -- §5 step 4: prefer badge only when native diagnostics already explain the line.
    if not (ep.has_native_diag == true or opts.badge_only == true) then
      table.insert(diags, {
        bufnr = bufnr,
        lnum = ep.lnum or 0,
        col = ep.col or 0,
        end_lnum = ep.end_lnum or ep.lnum or 0,
        end_col = ep.end_col or ep.col or 0,
        severity = vim.diagnostic.severity.HINT,
        source = "coach",
        code = "coach_hint",
        message = "Question available (<leader>mc)",
      })
    end
  end

  local new_sig = diag_signature(bufnr, diags)
  local prev_sig = badge_state.published_sigs[bufnr] or ""
  local prev_count = badge_state.counts[bufnr] or 0

  -- Compare before setting or resetting to avoid repeated publication.
  local diags_changed = (new_sig ~= prev_sig)
  local badge_changed = (badge_count ~= prev_count)

  if not diags_changed and not badge_changed then
    return false
  end

  if diags_changed then
    if #diags == 0 then
      vim.diagnostic.reset(M.ns, bufnr)
    else
      vim.diagnostic.set(M.ns, bufnr, diags, {})
    end
    badge_state.published_sigs[bufnr] = new_sig
  end

  badge_state.counts[bufnr] = badge_count
  badge_state.labels[bufnr] = (badge_count > 0) and string.format("💡%d", badge_count) or ""
  if badge_count > prev_count and ladder.can_pulse_badge(now) then
    local pulse_now = type(now) == "number" and now or os.time()
    badge_state.pulsed_until = pulse_now + 10
  end
  repaint_lualine()
  return true
end

function M.clear_hints(bufnr)
  if not bufnr then
    return false
  end
  local had_diag = (badge_state.published_sigs[bufnr] or "") ~= ""
  local had_badge = (badge_state.counts[bufnr] or 0) > 0
  if not had_diag and not had_badge then
    return false
  end
  if vim.api.nvim_buf_is_valid(bufnr) and had_diag then
    vim.diagnostic.reset(M.ns, bufnr)
  end
  badge_state.published_sigs[bufnr] = nil
  badge_state.counts[bufnr] = nil
  badge_state.labels[bufnr] = nil
  repaint_lualine()
  return true
end

function M.clear_all_hints()
  local changed = false
  local seen = {}
  for b, _ in pairs(badge_state.published_sigs) do
    seen[b] = true
  end
  for b, _ in pairs(badge_state.counts) do
    seen[b] = true
  end
  for b, _ in pairs(seen) do
    if M.clear_hints(b) then
      changed = true
    end
  end
  return changed
end

-- ==================== LUALINE BADGE ====================

function M.lualine_cond()
  if ladder.is_quiet() then
    return false
  end
  local bufnr = vim.api.nvim_get_current_buf()
  return (badge_state.counts[bufnr] or 0) > 0
end

function M.lualine_badge()
  if ladder.is_quiet() then
    return ""
  end
  local bufnr = vim.api.nvim_get_current_buf()
  local cached = badge_state.labels[bufnr]
  if cached ~= nil then
    return cached
  end
  local count = badge_state.counts[bufnr] or 0
  if count <= 0 then
    return ""
  end
  cached = string.format("💡%d", count)
  badge_state.labels[bufnr] = cached
  return cached
end

-- ==================== HELPERS ====================

local function extract_episode_snippet(ep)
  local bufnr = ep and ep.bufnr
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return ep and ep.message or ""
  end
  local total = vim.api.nvim_buf_line_count(bufnr)
  local start_l = math.max(0, (ep.lnum or 0) - 8)
  local end_l = math.min(total, (ep.end_lnum or ep.lnum or 0) + 12)
  local lines = vim.api.nvim_buf_get_lines(bufnr, start_l, end_l, false)
  return table.concat(lines, "\n")
end

local function cancel_active_card_state(reason)
  card_state.req_id = card_state.req_id + 1
  if card_state.ep and card_state.active_reveal_id then
    pcall(ladder.reduce, card_state.ep, {
      type = "cancel_reveal",
      request_id = card_state.active_reveal_id,
      reason = reason or "card_closed",
    })
  end
  if card_state.ep then
    pcall(ladder.reduce, card_state.ep, { type = "close" })
  end
  card_state.active_reveal_id = nil
  card_state.ep = nil
  card_state.origin = nil
end

local function remember_prev_win(existing_win)
  local cur_win = vim.api.nvim_get_current_win()
  if existing_win == nil then
    existing_win = card_win_mgr.get()
  end
  if vim.api.nvim_win_is_valid(cur_win) and cur_win ~= existing_win then
    card_state.prev_win = cur_win
  end
end

local function scrub_card(reason)
  local restore_win = card_state.prev_win or card_win_mgr.prev_win()
  local should_scrub = (
    card_state.active_view == "card"
    or card_state.active_view == "retrieval"
    or card_state.active_view == "mentor"
    or card_state.active_view == "docs"
  )
  card_state.view_seq = card_state.view_seq + 1
  cancel_active_card_state(reason)
  card_state.active_view = nil
  card_state.prev_win = nil
  card_win_mgr.close({ restore_focus = false })
  if should_scrub and card_buf_mgr.buf_id and vim.api.nvim_buf_is_valid(card_buf_mgr.buf_id) then
    vim.bo[card_buf_mgr.buf_id].modifiable = true
    vim.api.nvim_buf_set_lines(card_buf_mgr.buf_id, 0, -1, false, {})
    vim.bo[card_buf_mgr.buf_id].modifiable = false
  end
  if restore_win and vim.api.nvim_win_is_valid(restore_win) then
    pcall(vim.api.nvim_set_current_win, restore_win)
  end
end

function M.clear_surface_lines()
  if card_buf_mgr.buf_id and vim.api.nvim_buf_is_valid(card_buf_mgr.buf_id) then
    vim.bo[card_buf_mgr.buf_id].modifiable = true
    vim.api.nvim_buf_set_lines(card_buf_mgr.buf_id, 0, -1, false, {})
    vim.bo[card_buf_mgr.buf_id].modifiable = false
  end
end

function M.close_window(reason)
  scrub_card(reason or "window_closed")
end

function M.close_card()
  scrub_card("card_closed")
end

--- Close the shared Coach window before native test, DAP, or diff/jump UI takes focus.
--- Bumps view_seq so any late callback stays closed and cannot reopen the window.
function M.close_for_external_ui(reason)
  card_state.view_seq = card_state.view_seq + 1
  cancel_active_card_state(reason or "external_ui")
  local restore_win = card_state.prev_win or card_win_mgr.prev_win()
  card_state.active_view = nil
  card_state.prev_win = nil
  card_win_mgr.close({ restore_focus = false })
  if restore_win and vim.api.nvim_win_is_valid(restore_win) then
    pcall(vim.api.nvim_set_current_win, restore_win)
  end
end

--- Returns true ONLY when the shared Coach window is currently open (and optionally
--- matches the expected surface name and view_seq generation token).
function M.is_window_open(expected_surface, expected_seq)
  if not card_win_mgr.get() then
    return false
  end
  if expected_surface ~= nil and card_state.active_view ~= expected_surface then
    return false
  end
  if expected_seq ~= nil and card_state.view_seq ~= expected_seq then
    return false
  end
  return true
end

--- Render any Coach surface (card, review, ledger, keys, retrieval, test) inside the
--- single reusable focusable Coach window, binding local actions from `coach.keymaps`.
--- Returns { win = win, buf = buf, view_seq = seq }.
function M.show_view(opts)
  opts = opts or {}
  local surface = opts.surface or "card"
  local existing_win = card_win_mgr.get()
  local preserve_prev = (existing_win ~= nil)
  if opts.preserve_prev_win ~= nil then
    preserve_prev = opts.preserve_prev_win
  end

  if not preserve_prev then
    remember_prev_win(existing_win or false)
  end

  -- Switching away from an active card cancels pending card reveals without losing prev_win.
  if surface ~= "card" and card_state.active_view == "card" then
    cancel_active_card_state("switched_to_" .. surface)
  end

  card_state.view_seq = card_state.view_seq + 1
  card_state.active_view = surface

  local buf = card_buf_mgr.get()
  if card_state.configured_buf ~= buf then
    vim.api.nvim_set_option_value("buftype", "nofile", { buf = buf })
    vim.api.nvim_set_option_value("swapfile", false, { buf = buf })
    vim.api.nvim_set_option_value("undofile", false, { buf = buf })
    vim.api.nvim_set_option_value("bufhidden", "hide", { buf = buf })
    card_state.configured_buf = buf
    card_state.configured_ft = nil
  end
  vim.api.nvim_set_option_value("modifiable", true, { buf = buf })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, opts.lines or {})
  local target_ft = opts.filetype or "markdown"
  if card_state.configured_ft ~= target_ft then
    vim.bo[buf].filetype = target_ft
    card_state.configured_ft = target_ft
  end
  vim.api.nvim_set_option_value("modifiable", false, { buf = buf })

  local extra_keymaps = opts.extra_keymaps
  if not extra_keymaps then
    local handlers = vim.tbl_extend("force", {}, opts.handlers or {})
    if handlers.q == nil then
      handlers.q = function()
        M.close_window("user_closed")
      end
    end
    extra_keymaps = keymaps.build_local_keymaps(surface, handlers, {
      include_keys = opts.include_keys,
    })
  end

  local on_close = opts.on_close or function(reason)
    M.close_window(reason or "user_closed")
  end

  local win = card_win_mgr.show({
    title = opts.title or " Coach ",
    footer = opts.footer,
    extra_keymaps = extra_keymaps,
    on_close = on_close,
    preserve_prev_win = true,
    focus = opts.focus,
    scroll_to_top = opts.scroll_to_top,
  })

  return {
    win = win,
    buf = buf,
    view_seq = card_state.view_seq,
  }
end

local function resolve_episode_origin(ep)
  local has_buf = type(ep.bufnr) == "number"
    and ep.bufnr > 0
    and vim.api.nvim_buf_is_valid(ep.bufnr)
    and vim.api.nvim_buf_get_name(ep.bufnr) ~= ""
  if has_buf then
    return policy.capture_origin({ bufnr = ep.bufnr })
  end
  if type(ep.project_root) == "string" and ep.project_root ~= "" then
    return policy.capture_origin({ path = ep.project_root })
  end
  if type(ep.canonical_root) == "string" and ep.canonical_root ~= "" then
    return policy.capture_origin({ path = ep.canonical_root })
  end
  return nil
end

local function is_root_switched_for_episode(ep, ep_origin)
  local ep_root = (ep_origin and ep_origin.canonical_root) or ep.canonical_root
  if not ep_root then
    return false, nil
  end
  -- Inspect the active non-floating editor buffer.
  local cur_win = vim.api.nvim_get_current_win()
  local cur_buf = vim.api.nvim_get_current_buf()
  local ok_cfg, cfg = pcall(vim.api.nvim_win_get_config, cur_win)
  local cur_is_float = ok_cfg and type(cfg) == "table" and type(cfg.relative) == "string" and cfg.relative ~= ""
  local active_buf = cur_buf
  if cur_is_float or cur_buf == card_buf_mgr.buf_id then
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local ok_wc, wcfg = pcall(vim.api.nvim_win_get_config, w)
      if not (ok_wc and type(wcfg) == "table" and type(wcfg.relative) == "string" and wcfg.relative ~= "") then
        local b = vim.api.nvim_win_get_buf(w)
        if b ~= card_buf_mgr.buf_id then
          active_buf = b
          break
        end
      end
    end
  end
  if type(active_buf) == "number" and vim.api.nvim_buf_is_valid(active_buf) then
    local name = vim.api.nvim_buf_get_name(active_buf)
    if name ~= "" then
      -- Fast-path: active editor buffer IS the episode's own buffer we just captured.
      if ep_origin and ep_origin.bufnr == active_buf and ep_origin.buf_name == name then
        return false, ep_origin
      end
      local cur_origin = policy.capture_origin({ bufnr = active_buf })
      if cur_origin.canonical_root ~= ep_root then
        return true, cur_origin
      end
      if cur_origin.mode == "study" and ep_origin and ep_origin.mode == "work" then
        return true, cur_origin
      end
    end
  end
  return false, nil
end

local function resolve_live_mode(ep, ep_origin)
  if ep_origin then
    return policy.resolve_mode_from_origin(ep_origin, {})
  end
  return policy.resolve_mode({ bufnr = ep.bufnr, path = ep.project_root })
end

-- ==================== SOCRATIC CARD FLOAT (<leader>mc) ====================

local render_card

local function run_tier3_escalation(ep, target_level, esc_opts)
  esc_opts = esc_opts or {}
  local rule = rules.get(ep.rule_id)
  local origin = esc_opts.origin or resolve_episode_origin(ep)
  local live_mode = resolve_live_mode(ep, origin)

  -- Enforce disclosure policy BEFORE touching UI or transport.
  local auth = policy.authorize_disclosure(ep, target_level, {
    mode = live_mode,
    rule = rule,
    origin = origin,
    enforce_attempt_gate = (target_level == 4),
    require_confirmation = (target_level == 5),
    confirmed = esc_opts.confirmed == true,
  })
  if not auth.allowed then
    render_card(ep, "**Blocked:** " .. tostring(auth.message or auth.reason))
    return false, auth.status
  end

  if origin then
    local live_reopen = policy.authorize_reopen(origin, {
      check_current_root = true,
      float_buf = card_buf_mgr.buf_id,
      allow_study = (target_level == 4 and rule and rule.allow_skeleton == true),
    })
    if not live_reopen.allowed then
      scrub_card(live_reopen.reason)
      vim.notify("Coach escalation blocked: " .. tostring(live_reopen.reason), vim.log.levels.WARN, { title = "Coach" })
      return false, live_reopen.reason
    end
  end

  card_state.req_id = card_state.req_id + 1
  local rid = card_state.req_id
  card_state.ep = ep
  card_state.origin = origin

  local snippet = extract_episode_snippet(ep)
  render_card(
    ep,
    string.format(
      "_Requesting L%d (%s) via session cache / policy-gated model…_",
      target_level,
      target_level == 4 and "guided skeleton" or "worked answer"
    )
  )

  local req_id = ladder.fetch_escalation(ep, target_level, snippet, {
    origin = origin,
    mode = live_mode,
    confirmed = esc_opts.confirmed == true,
    enforce_attempt_gate = (target_level == 4),
    transport = esc_opts.transport,
    on_delta = function(_, full_text)
      -- Late or closed-card callbacks CANNOT reopen the card or leak tokens!
      if rid ~= card_state.req_id or not card_win_mgr.get() then
        return
      end
      if origin then
        local live = policy.authorize_reopen(origin, {
          check_current_root = true,
          float_buf = card_buf_mgr.buf_id,
          allow_study = (target_level == 4 and rule and rule.allow_skeleton == true),
        })
        if not live.allowed then
          -- Cancel mid-stream and wipe unpermitted work text from card.
          if target_level == 5 then
            ep.l5_text = nil
          elseif target_level == 4 and not (rule and rule.allow_skeleton) then
            ep.l4_text = nil
          end
          scrub_card(live.reason)
          return
        end
      end
      if target_level == 4 then
        ep.l4_text = full_text
      else
        ep.l5_text = full_text
      end
      render_card(ep, "_Streaming…_")
    end,
  }, function(res, err_code, err_msg)
    card_state.active_reveal_id = nil
    -- Never reopen a closed card or display after mode flip / root switch.
    if rid ~= card_state.req_id or not card_win_mgr.get() then
      return
    end
    if origin then
      local live = policy.authorize_reopen(origin, {
        check_current_root = true,
        float_buf = card_buf_mgr.buf_id,
        allow_study = (target_level == 4 and rule and rule.allow_skeleton == true),
      })
      if not live.allowed then
        if target_level == 5 then
          ep.l5_text = nil
        elseif target_level == 4 and not (rule and rule.allow_skeleton) then
          ep.l4_text = nil
        end
        scrub_card(live.reason)
        return
      end
    end

    if not res then
      if err_code == "refused_study_mode" then
        render_card(ep, "**Blocked (Study Mode):** " .. tostring(err_msg))
      elseif err_code == "budget_blocked" then
        render_card(ep, "**Budget Cap Reached:** " .. tostring(err_msg))
      elseif err_code == "policy_changed" or err_code == "origin_drift" or err_code == "stale_or_cancelled" then
        scrub_card(err_code)
      else
        render_card(ep, "**Escalation Error:** " .. tostring(err_msg or err_code))
      end
      return
    end

    local tag = res.cached and "_Served from bounded session cache ($0)._"
      or string.format("_Generated via policy-gated model ($%.5f)._", res.cost_usd or 0)
    render_card(ep, tag)
  end)

  card_state.active_reveal_id = req_id
  return true, nil
end

local function ensure_predictive_stage_state(ep, rule)
  if not (rule and rule.kind == "predictive" and type(rule.stages) == "table" and #rule.stages > 0) then
    return nil, nil, nil
  end
  local max_idx = #rule.stages
  local idx = tonumber(ep._stage_idx) or 1
  if idx < 1 then
    idx = 1
  elseif idx > max_idx then
    idx = max_idx
  end
  ep._stage_idx = idx
  ep._private_stages = ep._private_stages or {}
  if not ep._private_stages[idx] then
    ep._private_stages[idx] = {
      committed = false,
      first_prediction = nil,
      first_mechanism = nil,
      latest_prediction = nil,
      latest_mechanism = nil,
      check_kind = nil,
      execution = nil,
      verdict = nil,
    }
  end
  return idx, rule.stages[idx], ep._private_stages[idx]
end

local function action_desc(key, fallback)
  local row = keymaps.card_action and keymaps.card_action(key)
  return (row and row.desc) or fallback
end

render_card = function(ep, extra_notice, precomputed)
  local rule = rules.get(ep.rule_id)
  if not rule then
    vim.notify("Coach: unknown rule " .. tostring(ep.rule_id), vim.log.levels.WARN)
    return false, "unknown_rule"
  end

  local ep_origin = (precomputed and precomputed.origin ~= nil) and precomputed.origin or resolve_episode_origin(ep)
  local mode = (precomputed and precomputed.mode) or resolve_live_mode(ep, ep_origin)
  local root_switched
  if precomputed and precomputed.root_switched ~= nil then
    root_switched = precomputed.root_switched
  else
    root_switched = is_root_switched_for_episode(ep, ep_origin)
  end

  local raw_lvl = math.max(1, math.min(ep.view_level or ep.level or 1, 5))
  local has_cached_work_answer = (ep.l5_text ~= nil and ep.l5_text ~= "")
    or (ep.l4_text ~= nil and ep.l4_text ~= "" and not rule.allow_skeleton)

  -- Cross-root reopen of a cached work answer is strictly forbidden.
  if root_switched and (raw_lvl >= 4 or has_cached_work_answer) then
    scrub_card("origin_root_switched")
    vim.notify(
      "Coach: active project root changed; cached work answer cannot be reopened here.",
      vim.log.levels.WARN,
      { title = "Coach" }
    )
    return false, "origin_root_switched"
  end

  -- Enforce study cap at DISPLAY time (never leak cached L5 or unapproved L4 work answers in study mode!).
  -- Assistance and max_level_viewed remain strictly monotonic.
  local display_lvl = raw_lvl
  local policy_notice = extra_notice
  if mode == "study" then
    local max_study_lvl = rule.allow_skeleton and 4 or 3
    if display_lvl > max_study_lvl then
      display_lvl = max_study_lvl
      if not policy_notice or policy_notice == "" then
        policy_notice = "_Study mode active: cached work answer hidden; showing permitted study level only._"
      end
    end
  end

  local is_predictive = (rule.kind == "predictive")
  local stage_idx, stage, pstage = ensure_predictive_stage_state(ep, rule)
  local stage_committed = (pstage ~= nil and pstage.committed == true)
  local has_next_stage = (is_predictive and stage_idx ~= nil and type(rule.stages) == "table" and stage_idx < #rule.stages)

  local max_label = (mode == "study") and (rule.allow_skeleton and "4" or "3") or "5"
  -- Neutral window title before L3: zero rule code, title, topic, habit, or blind-spot star leak!
  local title
  if display_lvl < 3 then
    title = string.format(" Coach · L%d ", display_lvl)
  elseif is_predictive then
    title = string.format(" Coach · L%d/%s ", display_lvl, max_label)
  else
    title = string.format(" Coach · L%d/%s · %s ", display_lvl, max_label, rule.id)
  end

  -- Put the question FIRST, then one status line and a short footer (Strategy §4).
  -- Never leak title, citation, rubric, or later variants before commitment / L3.
  local lines = {}

  if display_lvl >= 3 then
    if is_predictive then
      table.insert(lines, "# " .. tostring(rule.title))
    else
      table.insert(lines, string.format("# %s — %s", rule.id, rule.title))
    end
    table.insert(lines, "")
  end

  local body_lines = {}
  if is_predictive and display_lvl == 1 and stage then
    if stage_idx == 1 then
      table.insert(body_lines, stage.setup)
      table.insert(body_lines, "")
      table.insert(body_lines, "**Before running** · " .. stage.before_running)
    else
      table.insert(body_lines, "**Change one thing** · " .. stage.change_one_thing)
      table.insert(body_lines, "")
      table.insert(body_lines, "**Before running** · " .. stage.before_running)
    end

    -- Reveal the Check observation prompt ONLY after committing a prediction for this stage.
    if stage_committed then
      table.insert(body_lines, "")
      table.insert(body_lines, "**Prediction committed** _(kept privately in memory only)_.")
      table.insert(body_lines, "")
      table.insert(body_lines, "**Check** · " .. stage.check)

      if ep.first_attempt and ep.first_attempt.verdict_locked then
        local first_verdict = ep.first_attempt.verdict
        local check_label = ep.last_check or "none"
        local exec_label = ep.execution_state or "not_run"
        table.insert(body_lines, "")
        if first_verdict == "contradicted" then
          table.insert(
            body_lines,
            string.format(
              "**First prediction:** `contradicted` (check: `%s`, execution: `%s`). What changed? Press `[n]` for one clue%s.",
              check_label,
              exec_label,
              has_next_stage and " or `[c]` to change one thing in a fresh setup" or ""
            )
          )
        elseif first_verdict == "matched" then
          table.insert(
            body_lines,
            string.format(
              "**First prediction:** `matched` (check: `%s`, execution: `%s`).%s",
              check_label,
              exec_label,
              has_next_stage and " Press `[c]` to change one thing in a fresh setup." or ""
            )
          )
        end
      end
    end
  else
    local body
    if display_lvl == 4 then
      if mode == "study" and not rule.allow_skeleton then
        body = rule.levels[3] or rule.levels[1] or ""
      elseif rule.allow_skeleton and type(rule.levels[4]) == "string" and rule.levels[4] ~= "" then
        body = rule.levels[4]
      else
        body = ep.l4_text or rule.levels[3] or ""
      end
    elseif display_lvl == 5 then
      if mode == "work" then
        body = ep.l5_text or ep.l4_text or rule.levels[3] or ""
      else
        body = rule.levels[3] or rule.levels[1] or ""
      end
    else
      body = rule.levels[display_lvl] or rule.levels[1] or ""
    end
    for _, l in ipairs(vim.split(body, "\n")) do
      table.insert(body_lines, l)
    end
  end

  vim.list_extend(lines, body_lines)

  -- Citations & curriculum refs appear ONLY at L3+ (never before commitment / L1-L2).
  if display_lvl >= 3 then
    vim.list_extend(lines, {
      "",
      string.format("**Official Doc:** [%s](%s)", rule.doc_title or rule.id, rule.doc_url),
    })
    if type(rule.extra_docs) == "table" then
      for _, doc in ipairs(rule.extra_docs) do
        if type(doc) == "table" and doc.url then
          table.insert(lines, string.format("**Official Doc:** [%s](%s)", doc.title or doc.url, doc.url))
        end
      end
    end
    if rule.curriculum_ref then
      table.insert(
        lines,
        string.format(
          "**Curriculum:** Book %d Ch %d — %s",
          rule.curriculum_ref.book,
          rule.curriculum_ref.chapter,
          rule.curriculum_ref.topic
        )
      )
    end

    -- P16: At explicit L3+ after a committed attempt or explicit skip, attach at most ONE
    -- authorized local source & section excerpt (never cached stale across scope/revision changes).
    -- Zero AI calls; missing manifest/books/zero matches/offline mode keep the static exercise intact.
    local has_attempt_or_skip = (ep.first_attempt ~= nil)
      or ((ep.attempt_count or ep.attempts or 0) > 0)
      or (ep.skipped == true)
      or (ep.attempt_state == "skipped")
    if has_attempt_or_skip then
      local ret_opts = (precomputed and type(precomputed.retrieval_opts) == "table") and precomputed.retrieval_opts or {}
      local ok_m, mentor = pcall(require, "mentor-rag")
      if ok_m and mentor and type(mentor.retrieve_for_card) == "function" then
        local src_res = mentor.retrieve_for_card({
          episode = ep,
          rule = rule,
          origin = ep_origin,
          scope = ret_opts.scope or ep._retrieval_scope,
          manifest = ret_opts.manifest,
          manifest_path = ret_opts.manifest_path,
          index = ret_opts.index,
          index_path = ret_opts.index_path,
          query = ret_opts.query,
          similarity_threshold = ret_opts.similarity_threshold,
          explicit_l3 = true,
          record_disclosure = true,
        })
        if src_res and src_res.ok and src_res.chunk then
          local c = src_res.chunk
          vim.list_extend(lines, {
            "",
            "### Source Excerpt",
            string.format(
              "**Source:** `%s` · **Section:** `%s` (`%s`%s)",
              tostring(c.source or c.resource_id or "unknown"),
              tostring(c.heading or c.section_id or "section"),
              tostring(c.section_id or "section"),
              c.revision and (", `" .. tostring(c.revision) .. "`") or ""
            ),
            "",
          })
          for _, l in ipairs(vim.split(c.text or "", "\n")) do
            table.insert(lines, "> " .. l)
          end
        elseif src_res and src_res.reason == "prove_stage_studio_only" then
          vim.list_extend(lines, {
            "",
            "_Prove stage: Continue in Studio for this unit._",
          })
        end
      end
    end
  end

  if display_lvl == 4 then
    table.insert(lines, "")
    if mode == "study" then
      table.insert(lines, "_Study mode: L5 full code answer is disabled (`SOUL.md`)._")
    else
      table.insert(lines, "_Next step `[n]` or `[f]`/`[!]` confirms and reveals full L5 worked answer (logged)._")
    end
  end

  if policy_notice and policy_notice ~= "" then
    vim.list_extend(lines, { "", "---", "" })
    for _, l in ipairs(vim.split(policy_notice, "\n")) do
      table.insert(lines, l)
    end
  end

  -- One concise status line (no title, rule_id, topic, blind-spot star, citation, rubric, or variant leak).
  local status_parts = {
    string.format("**Mode:** `%s`", mode),
    string.format("**Level:** `L%d`", display_lvl),
    string.format("**Max Viewed:** `L%d`", ep.max_level_viewed or display_lvl),
    string.format("**Assistance:** `%s`", ep.assistance or "unobserved"),
    string.format("**Check:** `%s`", ep.last_check or "none"),
  }
  if ep.prediction_result and ep.prediction_result ~= "not_run" then
    table.insert(status_parts, string.format("**First Prediction:** `%s`", ep.prediction_result))
  end

  local key_hints = { "[a] Answer/predict", "[v] Record check" }
  if is_predictive and stage_committed and has_next_stage then
    table.insert(key_hints, "[c] Change one thing")
  end
  table.insert(key_hints, "[n] Next hint")
  if mode == "work" then
    table.insert(key_hints, "[f]/[!] Reveal L5")
  end
  if display_lvl == 5 and mode == "work" and ep.l5_text then
    table.insert(key_hints, "[r] Diff apply")
  end
  vim.list_extend(key_hints, { "[d] Doc", "[k] Capture", "[x] Dismiss", "[q] Close" })

  vim.list_extend(lines, {
    "",
    "---",
    table.concat(status_parts, " | "),
    "**Keys:** " .. table.concat(key_hints, " | "),
  })

  card_state.ep = ep
  card_state.origin = ep_origin

  local function request_confirmed_l5(is_direct_shortcut)
    local cur_origin = resolve_episode_origin(ep)
    local cur_mode = resolve_live_mode(ep, cur_origin)
    local auth = policy.authorize_disclosure(ep, 5, {
      mode = cur_mode,
      origin = cur_origin,
      bypass = is_direct_shortcut == true,
      require_confirmation = false,
    })
    if not auth.allowed then
      render_card(ep, "**Blocked (Study Mode):** " .. tostring(auth.message or policy.STUDY_REFUSAL_MSG))
      return
    end
    if cur_origin then
      local live_check = policy.authorize_reopen(cur_origin, {
        check_current_root = true,
        float_buf = card_buf_mgr.buf_id,
      })
      if not live_check.allowed then
        scrub_card(live_check.reason)
        vim.notify("Coach L5 blocked: " .. tostring(live_check.reason), vim.log.levels.WARN, { title = "Coach" })
        return
      end
    end

    -- Cancel by default! Affirmative confirmation required even on cache hit.
    vim.ui.select(
      { "No — cancel", "Yes — reveal L5 worked answer (logged)" },
      { prompt = "Reveal L5 worked answer for " .. rule.id .. "?" },
      function(choice)
        if not choice or choice:sub(1, 3) ~= "Yes" then
          return
        end
        if cur_origin then
          local post_live = policy.authorize_reopen(cur_origin, {
            check_current_root = true,
            float_buf = card_buf_mgr.buf_id,
          })
          if not post_live.allowed then
            scrub_card(post_live.reason)
            vim.notify("Coach L5 cancelled: " .. tostring(post_live.reason), vim.log.levels.WARN, { title = "Coach" })
            return
          end
        end
        if is_direct_shortcut then
          local byp = ladder.reduce(ep, {
            type = "bypass",
            confirmed = true,
            mode = "work",
            origin = cur_origin,
            llm_tier = "flash",
          })
          if byp.denied then
            render_card(ep, "**Blocked:** " .. tostring(byp.message or byp.reason))
            return
          end
        end
        run_tier3_escalation(ep, 5, { confirmed = true, origin = cur_origin })
      end
    )
  end

  local handlers = {}
  local include_keys = {
    a = true,
    v = true,
    n = true,
    f = true,
    ["!"] = true,
    d = true,
    k = true,
    x = true,
    q = true,
    ["<Esc>"] = true,
  }

  handlers.q = function()
    scrub_card("user_closed")
  end

  handlers.a = function()
    if is_predictive then
      vim.ui.input({ prompt = "Prediction (expected values, or 'I don't know yet'): " }, function(pred)
        if not pred or vim.trim(pred) == "" then
          return
        end
        vim.ui.input({ prompt = "Mechanism (which line / why): " }, function(mech)
          local cur_origin = resolve_episode_origin(ep)
          local cur_mode = resolve_live_mode(ep, cur_origin)
          local clean_pred = vim.trim(pred)
          local clean_mech = (type(mech) == "string") and vim.trim(mech) or ""
          local _, _, ps = ensure_predictive_stage_state(ep, rule)
          if ps then
            if not ps.committed then
              ps.committed = true
              ps.first_prediction = clean_pred
              ps.first_mechanism = clean_mech
            end
            ps.latest_prediction = clean_pred
            ps.latest_mechanism = clean_mech
          end
          -- Record metadata-only attempt in reducer (zero raw prediction text persisted!).
          ladder.reduce(ep, {
            type = "attempt",
            has_prediction = true,
            has_mechanism = (clean_mech ~= ""),
            verdict = "not_run",
            mode = cur_mode,
            origin = cur_origin,
          })
          render_card(ep)
        end)
      end)
      return
    end

    vim.ui.input({ prompt = "Explain the mechanism (1-2 sentences): " }, function(answer)
      if not answer or vim.trim(answer) == "" then
        return
      end
      ladder.grade_explanation(ep, answer, function(res)
        local rubric = res.rubric or rule.mechanism_rubric or "Verify against the official Microsoft Learn doc."
        vim.ui.select(
          { "Yes — matched mechanism", "No — guessed / missed" },
          { prompt = "Canonical mechanism: " .. rubric .. " | Did your answer match?" },
          function(choice)
            if not choice then
              return
            end
            local passed = choice:sub(1, 3) == "Yes"
            ladder.record_self_explanation(ep, passed, "none")
            if passed then
              render_card(
                ep,
                "**Recorded:** Mechanism explanation committed. Verify with a test or debugger."
              )
            else
              render_card(
                ep,
                "**Verify, don't guess:** "
                  .. rubric
                  .. "\nPress `[d]` for official Microsoft Learn docs or `[n]` for the next hint."
              )
            end
          end
        )
      end)
    end)
  end

  handlers.v = function()
    local check_items = {
      { id = "test", label = "test — unit test run" },
      { id = "debugger", label = "debugger — stepped with breakpoint" },
      { id = "docs", label = "docs — checked official reference (leaves execution unrun)" },
      { id = "self_report", label = "self-report — reasoned without running" },
    }
    local check_labels = {}
    for _, item in ipairs(check_items) do
      table.insert(check_labels, item.label)
    end
    vim.ui.select(check_labels, { prompt = "How did you check?" }, function(check_choice, check_idx)
      if not check_choice then
        return
      end
      local check_kind = (check_items[check_idx] and check_items[check_idx].id)
        or (check_choice:match("^test") and "test")
        or (check_choice:match("^debugger") and "debugger")
        or (check_choice:match("^docs") and "docs")
        or "self_report"

      local function ask_verdict(exec_state)
        local verdict_items = {
          { id = "matched", label = "matched — observation matched prediction" },
          { id = "contradicted", label = "contradicted — observation contradicted prediction" },
          { id = "not_run", label = "not_run — not verified yet" },
        }
        local verdict_labels = {}
        for _, item in ipairs(verdict_items) do
          table.insert(verdict_labels, item.label)
        end
        vim.ui.select(verdict_labels, { prompt = "Did your prediction match what you observed?" }, function(v_choice, v_idx)
          if not v_choice then
            return
          end
          local verdict = (verdict_items[v_idx] and verdict_items[v_idx].id)
            or (v_choice:match("^matched") and "matched")
            or (v_choice:match("^contradicted") and "contradicted")
            or "not_run"

          local cur_origin = resolve_episode_origin(ep)
          local cur_mode = resolve_live_mode(ep, cur_origin)
          ladder.reduce(ep, {
            type = "observe_check",
            check = check_kind,
            execution = exec_state,
            verdict = verdict,
            mode = cur_mode,
            origin = cur_origin,
          })

          if is_predictive then
            local _, _, ps = ensure_predictive_stage_state(ep, rule)
            if ps then
              ps.check_kind = check_kind
              ps.execution = exec_state
              if ps.verdict == nil or ps.verdict == "not_run" then
                ps.verdict = verdict
              end
            end
          end

          local notice
          if ep.first_attempt and ep.first_attempt.verdict == "contradicted" then
            notice = string.format(
              "**Check recorded:** `%s` (`%s`). First prediction remains `contradicted`. What changed?",
              check_kind,
              ep.execution_state or "not_run"
            )
          elseif verdict == "matched" then
            notice = string.format(
              "**Check recorded:** `%s` (`%s`) — prediction `matched`.",
              check_kind,
              ep.execution_state or "not_run"
            )
          else
            notice = string.format(
              "**Check recorded:** `%s` (execution: `%s`, result: `%s`).",
              check_kind,
              ep.execution_state or "not_run",
              verdict
            )
          end
          render_card(ep, notice)
        end)
      end

      if check_kind == "test" or check_kind == "debugger" then
        local exec_items = {
          { id = "passed", label = "passed — test/check passed" },
          { id = "failed", label = "failed — test/check failed" },
          { id = "not_run", label = "not_run — did not finish running" },
        }
        local exec_labels = {}
        for _, item in ipairs(exec_items) do
          table.insert(exec_labels, item.label)
        end
        vim.ui.select(exec_labels, { prompt = "Execution result (separate from prediction match):" }, function(e_choice, e_idx)
          if not e_choice then
            return
          end
          local exec_state = (exec_items[e_idx] and exec_items[e_idx].id)
            or (e_choice:match("^passed") and "passed")
            or (e_choice:match("^failed") and "failed")
            or "not_run"
          ask_verdict(exec_state)
        end)
      else
        ask_verdict("not_run")
      end
    end)
  end

  handlers.n = function()
    local cur_origin = resolve_episode_origin(ep)
    local cur_mode = resolve_live_mode(ep, cur_origin)
    local cur_lvl = display_lvl
    local next_lvl = cur_lvl + 1

    -- Strategy §4: At L1, `n` without a committed prediction asks whether to skip (cancel by default).
    if cur_lvl == 1 then
      local has_attempt = (ep.first_attempt ~= nil) or ((ep.attempt_count or ep.attempts or 0) > 0)
      local has_skip = (ep.skipped == true) or (ep.attempt_state == "skipped")
      if not has_attempt and not has_skip then
        vim.ui.select(
          { "No — commit a prediction first", "Yes — skip prediction and show L2 clue (marks assisted)" },
          { prompt = "No prediction committed yet. Skip to L2 clue?" },
          function(choice)
            if not choice or choice:sub(1, 3) ~= "Yes" then
              return
            end
            ladder.reduce(ep, { type = "skip", reason = "l1_skip_to_l2" })
            ladder.reduce(ep, { type = "escalate", level = 2, mode = cur_mode, origin = cur_origin })
            render_card(ep)
          end
        )
        return
      end
    end

    if next_lvl <= 3 then
      ladder.reduce(ep, { type = "escalate", level = next_lvl, mode = cur_mode, origin = cur_origin })
      render_card(ep)
      return
    end

    if next_lvl == 4 then
      local auth4 = policy.authorize_disclosure(ep, 4, {
        mode = cur_mode,
        rule = rule,
        origin = cur_origin,
        enforce_attempt_gate = false,
      })
      if not auth4.allowed then
        render_card(ep, "**Blocked (Study Mode):** " .. tostring(auth4.message or policy.STUDY_REFUSAL_MSG))
        return
      end

      local has_static_skeleton = (rule.allow_skeleton == true and type(rule.levels[4]) == "string" and rule.levels[4] ~= "")
      local needs_skip = (ep.first_attempt == nil and (ep.attempt_count or ep.attempts or 0) == 0 and not ep.skipped)

      if has_static_skeleton then
        if needs_skip then
          vim.ui.select(
            { "No — stay at L3", "Yes — skip prediction and show reviewed L4 sketch" },
            { prompt = "Skip self-attempt and reveal reviewed L4 sketch?" },
            function(choice)
              if choice and choice:sub(1, 3) == "Yes" then
                ladder.reduce(ep, { type = "skip", reason = "l4_request_skip" })
                local res = ladder.reduce(ep, {
                  type = "escalate",
                  level = 4,
                  mode = cur_mode,
                  rule = rule,
                  origin = cur_origin,
                  enforce_attempt_gate = true,
                })
                if res.denied then
                  render_card(ep, "**Blocked:** " .. tostring(res.message or res.reason))
                else
                  render_card(ep)
                end
              end
            end
          )
        else
          local res = ladder.reduce(ep, {
            type = "escalate",
            level = 4,
            mode = cur_mode,
            rule = rule,
            origin = cur_origin,
            enforce_attempt_gate = true,
          })
          if res.denied then
            render_card(ep, "**Blocked:** " .. tostring(res.message or res.reason))
          else
            render_card(ep)
          end
        end
        return
      end

      local prompt_txt = needs_skip
          and "Skip self-attempt and request L4 guided skeleton?"
        or "Generate L4 guided skeleton?"
      vim.ui.select({ "No — stay at L3", "Yes — show L4 guided skeleton" }, { prompt = prompt_txt }, function(choice)
        if choice and choice:sub(1, 3) == "Yes" then
          if needs_skip then
            ladder.reduce(ep, { type = "skip", reason = "l4_request_skip" })
          end
          run_tier3_escalation(ep, 4, { origin = cur_origin })
        end
      end)
      return
    end

    if cur_lvl == 4 then
      request_confirmed_l5(false)
      return
    end

    render_card(ep, "Already at L5 (worked answer). Press `[r]` for unified diff preview or `[d]` for official docs.")
  end

  handlers.f = function()
    request_confirmed_l5(true)
  end

  handlers.d = function()
    local cur_origin = resolve_episode_origin(ep)
    local target_url = (stage and stage.doc_url)
      or (ep.original_code and rules.doc_url_for_code and rules.doc_url_for_code(ep.original_code))
      or rule.doc_url
    if rules.is_verified_url and not rules.is_verified_url(target_url) then
      render_card(ep, "**Doc Open Blocked:** unverified_catalog_url")
      return
    end
    local auth = policy.authorize_open_url(target_url, { origin = cur_origin })
    if not auth.allowed then
      render_card(ep, "**Doc Open Blocked:** " .. tostring(auth.reason))
      return
    end
    ladder.reduce(ep, { type = "disclose_docs", origin = cur_origin })
    vim.ui.open(auth.url)
    render_card(ep)
  end

  handlers.k = function()
    local ok_cap, capture = pcall(require, "coach.capture")
    if ok_cap and capture.capture_rule then
      capture.capture_rule(rule, ep)
    else
      pcall(ledger.record, {
        mode = mode,
        event_type = "concept_captured",
        rule_id = ep.rule_id,
        habit_category = ep.habit_category,
        curriculum_ref = ep.curriculum_ref,
        blind_spot_match = ep.blind_spot_match,
        level = display_lvl,
        max_level_viewed = ep.max_level_viewed,
        project_root = ep.project_root,
      })
    end
    if display_lvl >= 3 and not is_predictive then
      render_card(ep, string.format("**Captured:** `%s` queued in local `concept_inbox.jsonl`.", rule.id))
    else
      render_card(ep, "**Captured:** concept queued in local `concept_inbox.jsonl`.")
    end
  end

  handlers.x = function()
    vim.ui.select(
      {
        "1: This occurrence only",
        "2: This rule in this repo (local data)",
        "3: Mute rule globally for 30 days",
      },
      { prompt = "Dismiss scope:" },
      function(scope_choice)
        if not scope_choice then
          return
        end
        local scope = "occurrence"
        if scope_choice:sub(1, 1) == "2" then
          scope = "repo"
        elseif scope_choice:sub(1, 1) == "3" then
          scope = "global_30d"
        end
        vim.ui.select(
          { "f: False positive", "k: Already know this" },
          { prompt = "Reason:" },
          function(reason_choice)
            if not reason_choice then
              return
            end
            local reason = (reason_choice:sub(1, 1) == "f") and "fp" or "known"
            ladder.dismiss(ep, scope, reason)
            scrub_card("dismissed")
            M.publish_hints(ep.bufnr, ladder.get_episodes(ep.bufnr))
          end
        )
      end
    )
  end

  if display_lvl == 5 and mode == "work" and ep.l5_text and ep.l5_text ~= "" then
    include_keys.r = true
    handlers.r = function()
      local cur_origin = resolve_episode_origin(ep)
      local cur_mode = resolve_live_mode(ep, cur_origin)
      if cur_mode ~= "work" then
        scrub_card("denied_study_mode")
        vim.notify("Coach apply blocked in study mode.", vim.log.levels.WARN, { title = "Coach" })
        return
      end
      if cur_origin then
        local live = policy.authorize_reopen(cur_origin, {
          check_tick = false,
          check_current_root = true,
          float_buf = card_buf_mgr.buf_id,
        })
        if not live.allowed then
          scrub_card(live.reason)
          vim.notify(
            "Coach apply blocked by policy: " .. policy.format_denial_reason(live.reason),
            vim.log.levels.WARN,
            { title = "Coach" }
          )
          return
        end
      end

      local ok_apply, apply = pcall(require, "utils.ai-apply")
      if not ok_apply then
        vim.notify("Coach: utils.ai-apply unavailable", vim.log.levels.WARN)
        return
      end
      local src_buf = ep.bufnr
      if not src_buf or not vim.api.nvim_buf_is_valid(src_buf) then
        vim.notify("Coach: original buffer is no longer open", vim.log.levels.WARN)
        return
      end
      M.close_for_external_ui("diff_apply")
      local start_l = math.max(1, (ep.lnum or 0) + 1)
      local end_l = math.max(start_l, (ep.end_lnum or ep.lnum or 0) + 1)
      local orig = vim.api.nvim_buf_get_lines(src_buf, start_l - 1, end_l, false)
      apply.offer({
        bufnr = src_buf,
        changedtick = vim.api.nvim_buf_get_changedtick(src_buf),
        kind = "replace",
        start = start_l,
        stop = end_l,
        original = orig,
      }, ep.l5_text, { filetype = "cs", origin = cur_origin })
    end
  end

  if is_predictive and has_next_stage then
    include_keys.c = true
    handlers.c = function()
      local idx, _, ps = ensure_predictive_stage_state(ep, rule)
      if not (ps and ps.committed == true) then
        render_card(ep, "**Commit first:** Press `[a]` to commit a prediction before revealing the next variation.")
        return
      end
      if idx < #rule.stages then
        ep._stage_idx = idx + 1
        local cur_origin = resolve_episode_origin(ep)
        local cur_mode = resolve_live_mode(ep, cur_origin)
        -- View the fresh variation at L1 without lowering monotonic max_level_viewed or assistance.
        ladder.reduce(ep, { type = "view", level = 1, mode = cur_mode, origin = cur_origin })
        render_card(ep)
      end
    end
  end

  local extra_keymaps = keymaps.build_local_keymaps("card", handlers, { include_keys = include_keys })

  local footer_parts = { "[a] answer", "[v] check" }
  if is_predictive and stage_committed and has_next_stage then
    table.insert(footer_parts, "[c] next case")
  end
  table.insert(footer_parts, "[n] next")
  if mode == "work" then
    table.insert(footer_parts, "[f]/[!] L5")
  end
  if display_lvl == 5 and mode == "work" and ep.l5_text then
    table.insert(footer_parts, "[r] apply")
  end
  vim.list_extend(footer_parts, { "[d] doc", "[k] capture", "[x] dismiss", "[q] close" })

  card_state.ep = ep
  card_state.origin = ep_origin

  M.show_view({
    surface = "card",
    title = title,
    footer = " " .. table.concat(footer_parts, " | ") .. " ",
    lines = lines,
    filetype = "markdown",
    extra_keymaps = extra_keymaps,
    on_close = function(reason)
      scrub_card(reason or "user_closed")
    end,
  })
  return true, nil
end

--- Tiny spoiler-free practice chooser for clean lines when `<leader>mc` has no active finding.
--- Works without LSP, Tree-sitter parser, or Git. Never jumps to an unrelated distant episode.
function M.open_practice_chooser(opts)
  opts = opts or {}
  local exercises = rules.predictive_exercises and rules.predictive_exercises() or {}
  if #exercises == 0 then
    vim.notify("Coach: no active hint or practice exercise available.", vim.log.levels.INFO)
    return false, "no_exercises"
  end

  -- In headless mode with unstubbed vim.ui.select (e.g. non-interactive tests), avoid stdin prompts.
  if #vim.api.nvim_list_uis() == 0 and vim.ui.select == builtin_ui_select then
    return false, "headless_no_ui"
  end

  local labels = { "Cancel" }
  local by_idx = { [1] = nil }
  for _, ex in ipairs(exercises) do
    table.insert(labels, ex.chooser_label or "Practice exercise (predict before running)")
    by_idx[#labels] = ex
  end

  vim.ui.select(labels, { prompt = "Coach practice (no finding at cursor):" }, function(choice, idx)
    if not choice or choice == "Cancel" then
      return
    end
    local picked = by_idx[idx]
    if not picked then
      for _, ex in ipairs(exercises) do
        if choice == ex.chooser_label then
          picked = ex
          break
        end
      end
    end
    if picked and type(opts.on_select) == "function" then
      opts.on_select(picked.id)
    end
  end)
  return true, nil
end

function M.open_card(ep, opts)
  opts = opts or {}
  if not ep then
    vim.notify("Coach: no active hint in this buffer.", vim.log.levels.INFO)
    return false, "no_episode"
  end

  local ep_origin = (opts.origin ~= nil) and opts.origin or resolve_episode_origin(ep)
  local mode = opts.mode or resolve_live_mode(ep, ep_origin)
  local root_switched = is_root_switched_for_episode(ep, ep_origin)
  local rule = rules.get(ep.rule_id)
  local has_cached_work_answer = (ep.l5_text ~= nil and ep.l5_text ~= "")
    or (ep.l4_text ~= nil and ep.l4_text ~= "" and not (rule and rule.allow_skeleton))
  if root_switched and ((ep.view_level or ep.level or 0) >= 4 or has_cached_work_answer) then
    scrub_card("origin_root_switched")
    vim.notify(
      "Coach: active project root changed; cached work answer cannot be reopened here.",
      vim.log.levels.WARN,
      { title = "Coach" }
    )
    return false, "origin_root_switched"
  end

  -- Update episode state synchronously and defer non-visual durable disk flush until after render.
  ladder.reduce(ep, { type = "open", mode = mode }, { defer_ledger = true })
  return render_card(ep, nil, {
    origin = ep_origin,
    mode = mode,
    root_switched = root_switched,
    retrieval_opts = opts.retrieval_opts,
  })
end

--- Explicitly request ONE eligible local source & section excerpt for the card at L3+.
--- Requires a committed attempt or explicit skip, verifies live origin/scope/revision,
--- routes disclosure through coach/ladder.lua, and makes ZERO AI calls.
--- Missing manifest, zero matches, missing books, and offline mode still permit the static exercise.
function M.request_card_source(ep, opts)
  opts = opts or {}
  if not ep then
    return { ok = false, chunk = nil, static_only = true, reason = "no_episode" }
  end
  local rule = rules.get(ep.rule_id)
  if not rule then
    return { ok = false, chunk = nil, static_only = true, reason = "unknown_rule" }
  end

  local ep_origin = (opts.origin ~= nil) and opts.origin or resolve_episode_origin(ep)
  local mode = opts.mode or resolve_live_mode(ep, ep_origin)

  local has_attempt_or_skip = (ep.first_attempt ~= nil)
    or ((ep.attempt_count or ep.attempts or 0) > 0)
    or (ep.skipped == true)
    or (ep.attempt_state == "skipped")
  if not has_attempt_or_skip then
    return { ok = false, chunk = nil, static_only = true, reason = "requires_attempt_or_skip" }
  end

  local at_l3 = (opts.explicit_l3 == true)
    or ((tonumber(ep.view_level) or 0) >= 3)
    or ((tonumber(ep.max_level_viewed) or 0) >= 3)
  if not at_l3 then
    return { ok = false, chunk = nil, static_only = true, reason = "requires_explicit_l3" }
  end

  -- Ensure episode view reaches L3 explicitly via shared reducer if caller requested explicit_l3.
  if (tonumber(ep.view_level) or 0) < 3 then
    ladder.reduce(ep, { type = "escalate", level = 3, mode = mode, origin = ep_origin })
  end

  local ok_m, mentor = pcall(require, "mentor-rag")
  if not ok_m or not mentor or type(mentor.retrieve_for_card) ~= "function" then
    render_card(ep, nil, { origin = ep_origin, mode = mode })
    return { ok = false, chunk = nil, static_only = true, reason = "mentor_unavailable" }
  end

  local res = mentor.retrieve_for_card({
    episode = ep,
    rule = rule,
    origin = ep_origin,
    scope = opts.scope or ep._retrieval_scope,
    manifest = opts.manifest,
    manifest_path = opts.manifest_path,
    index = opts.index,
    index_path = opts.index_path,
    query = opts.query,
    similarity_threshold = opts.similarity_threshold,
    max_excerpt_chars = opts.max_excerpt_chars,
    explicit_l3 = true,
    record_disclosure = true,
  })

  if opts.render ~= false then
    render_card(ep, nil, {
      origin = ep_origin,
      mode = mode,
      retrieval_opts = {
        scope = opts.scope or ep._retrieval_scope,
        manifest = opts.manifest,
        manifest_path = opts.manifest_path,
        index = opts.index,
        index_path = opts.index_path,
        query = opts.query,
        similarity_threshold = opts.similarity_threshold,
      },
    })
  end
  return res
end

--- Render a single retrieved source inside the shared reusable Coach window.
function M.open_retrieval_view(result, opts)
  opts = opts or {}
  local c = type(result) == "table" and result.chunk or nil
  if not c or c.locked == true or c.spoiler_safe == false then
    return false, (type(result) == "table" and result.reason) or "no_source"
  end
  local lines = {
    "# Source Excerpt",
    "",
    string.format(
      "**Source:** `%s` · **Section:** `%s` (`%s`%s)",
      tostring(c.source or c.resource_id or "unknown"),
      tostring(c.heading or c.section_id or "section"),
      tostring(c.section_id or "section"),
      c.revision and (", `" .. tostring(c.revision) .. "`") or ""
    ),
    "",
  }
  for _, l in ipairs(vim.split(c.text or "", "\n")) do
    table.insert(lines, "> " .. l)
  end
  local doc_url = (type(result) == "table" and result.doc_url) or c.doc_url
  if doc_url and rules.is_verified_url and rules.is_verified_url(doc_url) then
    table.insert(lines, "")
    table.insert(lines, string.format("**Official Doc:** [%s](%s)", doc_url, doc_url))
  end
  M.show_view({
    surface = "retrieval",
    title = opts.title or " Retrieved Source ",
    footer = " [q] close ",
    filetype = "markdown",
    lines = lines,
    include_keys = { q = true, ["<Esc>"] = true },
  })
  return true, nil
end

-- ==================== WEEKLY DELAYED-CHECK VIEW (<leader>mw) ====================

--- Render the `mw` delayed-check view using cached ledger aggregates inside the
--- single reusable Coach window (replaces the weekly ledger alias, v4 P19).
function M.open_weekly_review(opts)
  opts = opts or {}
  local rev = ledger.get_weekly_review(opts)
  local unresolved = rev.unresolved_prediction
  local obs = rev.observability or {}

  local lines = {
    "# Coach Weekly Check",
    "",
  }

  local target_doc_url = nil
  if rev.status == "action_available" and unresolved then
    local scope_label = unresolved.topic_id and ("topic `" .. unresolved.topic_id .. "`")
      or ("unit `" .. tostring(unresolved.unit_id or "unknown") .. "` (unit-level)")
    vim.list_extend(lines, {
      "## One Unresolved Prediction",
      "",
      string.format("- **Scope:** %s", scope_label),
      string.format("- **Rule / Exercise:** `%s` (%dd since last assisted activity)", tostring(unresolved.rule_id), unresolved.age_days or 0),
      string.format(
        "- **Recorded evidence:** assistance=`%s` | max_level=`L%d` | check=`%s` | execution=`%s` | first_verdict=`%s`",
        tostring(unresolved.assistance or "unobserved"),
        unresolved.max_level_viewed or 0,
        tostring(unresolved.check or "none"),
        tostring(unresolved.execution or "not_run"),
        tostring(unresolved.first_attempt_verdict or "not_run")
      ),
      "",
      "## Missing Evidence",
      "",
    })
    for _, m in ipairs(rev.missing_evidence or {}) do
      table.insert(lines, "- " .. m)
    end
    vim.list_extend(lines, {
      "",
      "## Next Action",
      "",
      "- " .. tostring(rev.next_action),
    })
    local rule_obj = rules.get(unresolved.rule_id)
    if rule_obj and rule_obj.doc_url and (not rules.is_verified_url or rules.is_verified_url(rule_obj.doc_url)) then
      target_doc_url = rule_obj.doc_url
    end
  elseif rev.status == "awaiting_check" then
    vim.list_extend(lines, {
      "## Insufficient Evidence (Awaiting Delayed Check)",
      "",
      string.format("- **Awaiting %d-day window:** %d assisted prediction(s)", rev.window_days or 7, rev.awaiting_check_count or 0),
    })
    for _, m in ipairs(rev.missing_evidence or {}) do
      table.insert(lines, "- " .. m)
    end
    vim.list_extend(lines, {
      "",
      "## Next Action",
      "",
      "- " .. tostring(rev.next_action),
    })
  else
    vim.list_extend(lines, {
      "## Insufficient Evidence",
      "",
    })
    for _, m in ipairs(rev.missing_evidence or {}) do
      table.insert(lines, "- " .. m)
    end
    vim.list_extend(lines, {
      "",
      "## Next Action",
      "",
      "- " .. tostring(rev.next_action),
    })
  end

  -- Transfer summary (Studio checks only; never estimated from editor activity alone).
  vim.list_extend(lines, {
    "",
    "## Delayed Transfer Status",
    "",
    string.format(
      "- **Window:** >= %d days after assisted practice | **Reporting scope:** `%s` | **Awaiting check:** %d",
      rev.window_days or 7,
      tostring(rev.report_scope or "topic"),
      rev.awaiting_check_count or 0
    ),
    string.format(
      "- **Excluded separately:** ambiguous=`%d` | overrides=`%d` | legacy resolved_self=`%d` (historical only)",
      rev.excluded_ambiguous_count or 0,
      rev.override_count or 0,
      rev.legacy_resolved_self_7d or 0
    ),
  })
  if type(rev.transfer_rows) == "table" and #rev.transfer_rows > 0 then
    table.insert(lines, "")
    table.insert(lines, "| Scope | Key | Passing / Eligible |")
    table.insert(lines, "|-------|-----|-------------------:|")
    for _, row in ipairs(rev.transfer_rows) do
      table.insert(lines, string.format("| %s | `%s` | %d / %d |", row.scope, row.key, row.passing, row.eligible))
    end
  else
    table.insert(lines, "- _No Studio delayed check results available locally (Studio owns Prove & grading)._")
  end

  -- Rule false-positive calibration (raw denominator, >=2/10 flagged for manual review).
  if type(rev.fp_calibration) == "table" and #rev.fp_calibration > 0 then
    vim.list_extend(lines, {
      "",
      "## Rule Calibration (False Positives)",
      "",
      "| Rule | FP (last 10) | Raw FP / Displays | Age (d) | Status |",
      "|------|-------------:|------------------:|--------:|--------|",
    })
    for _, cal in ipairs(rev.fp_calibration) do
      table.insert(
        lines,
        string.format(
          "| `%s` | %d / %d | %d / %d | %d | %s |",
          cal.rule_id,
          cal.fp_last_10 or 0,
          cal.window_size or 0,
          cal.fp_total or 0,
          cal.displays_total or 0,
          cal.age_days or 0,
          cal.demote_to_manual and "demote to manual (pending review)" or "active"
        )
      )
    end
  end

  -- Cached queue / observability footer (zero disk rescans).
  vim.list_extend(lines, {
    "",
    "## Queue & Guardrails (Cached)",
    "",
    string.format(
      "- **Sync state:** `%s` | **Unsent:** %d (%d bytes) | **Quarantined:** %d | **Held:** %d | **Blocked spend (7d):** %d",
      tostring(obs.sync_state or "unknown"),
      obs.unsent_events or 0,
      obs.unsynced_bytes or 0,
      obs.quarantined_events or 0,
      obs.held_uncertain_handoffs or 0,
      obs.blocked_spend_7d or 0
    ),
  })
  if obs.truncated then
    table.insert(
      lines,
      string.format("- _Bounded cold read: skipped %d older bytes in ledger._", obs.skipped_bytes or 0)
    )
  end

  vim.list_extend(lines, {
    "",
    "---",
    target_doc_url and "**Keys:** `[d]` Open checked doc | `[q]` Close" or "**Keys:** `[q]` Close",
  })

  local handlers = {
    q = function()
      M.close_window("user_closed")
    end,
  }
  local include_keys = { q = true, ["<Esc>"] = true }
  if target_doc_url then
    include_keys.d = true
    handlers.d = function()
      local auth = policy.authorize_open_url(target_doc_url)
      if not auth.allowed then
        vim.notify("Coach: cannot open URL (" .. tostring(auth.reason) .. ")", vim.log.levels.INFO, { title = "Coach" })
        return
      end
      vim.ui.open(auth.url)
    end
  end

  local extra_keymaps = keymaps.build_local_keymaps("ledger", handlers, { include_keys = include_keys })
  for _, km in ipairs(extra_keymaps) do
    if km.key == "d" then
      km.desc = "Open checked Microsoft Learn doc for next action"
    end
  end

  M.show_view({
    surface = "weekly",
    title = " Coach · Weekly Check ",
    footer = target_doc_url and " [d] doc | [q] close " or " [q] close ",
    lines = lines,
    filetype = "markdown",
    extra_keymaps = extra_keymaps,
  })
  return rev
end

-- ==================== MISTAKE LEDGER FLOAT (<leader>ml) ====================

function M.open_ledger()
  local summary = ledger.get_summary(false)
  local t = summary.totals

  local lines = {
    "# Coach Mistake Ledger & Blind-Spot Radar",
    "",
    string.format(
      "**Mode:** `%s` | **Quiet:** `%s` | **Log:** `%s`",
      ladder.get_mode({ bufnr = vim.api.nvim_get_current_buf() }),
      ladder.is_quiet() and "on" or "off",
      ledger.get_path()
    ),
    "",
    "## Rolling 7-Day Summary",
    "",
    string.format("- **Proactive nudges:** %d (30d: %d)", t.nudges_7d, t.nudges_30d),
    string.format(
      "- **Self-solved (L0–L3):** %d | **Guided (L4):** %d | **Needed answer (L5/bypass):** %d (**%d%% self-solve**)",
      t.resolved_self_7d,
      t.resolved_guided_7d,
      t.needed_answer_7d,
      t.self_solve_pct_7d
    ),
    string.format(
      "- **False-positive dismissals:** %d | **Ladder bypasses:** %d | **Budget blocks:** %d",
      t.dismissed_fp_7d,
      t.bypasses_7d,
      t.budget_blocked_7d or 0
    ),
    string.format(
      "- **Diff reviews:** %d | **Concepts captured:** %d | **Test failures:** %d",
      t.diff_reviews_7d or 0,
      t.concepts_7d or 0,
      t.test_failures_7d or 0
    ),
    "",
    "## Recurring Rules",
    "",
  }

  local top_rule_url = nil
  if #summary.ranked == 0 then
    table.insert(lines, "_No events recorded yet. Save a `.cs` file to begin local tracking._")
  else
    table.insert(lines, "| Rule | Habit | 7d | 30d | Self-Solve | Blind Spot |")
    table.insert(lines, "|------|-------|---:|----:|-----------:|:----------:|")
    for idx, r in ipairs(summary.ranked) do
      if idx == 1 then
        local rule_obj = rules.get(r.rule_id)
        top_rule_url = rule_obj and rule_obj.doc_url or nil
      end
      table.insert(
        lines,
        string.format(
          "| `%s` | %s | %d | %d | %s | %s |",
          r.rule_id,
          r.habit_category,
          r.count_7d,
          r.count_30d,
          r.self_solve_pct and (tostring(r.self_solve_pct) .. "%") or "—",
          r.blind_spot and "★" or ""
        )
      )
    end
  end

  vim.list_extend(lines, {
    "",
    "---",
    "**Keys:** `[d]` Open top rule doc | `[q]` Close",
  })

  local handlers = {
    q = function()
      M.close_window("user_closed")
    end,
  }
  local include_keys = { q = true, ["<Esc>"] = true }
  if top_rule_url then
    include_keys.d = true
    handlers.d = function()
      local auth = policy.authorize_open_url(top_rule_url)
      if not auth.allowed then
        vim.notify("Coach: cannot open URL (" .. tostring(auth.reason) .. ")", vim.log.levels.INFO, { title = "Coach" })
        return
      end
      vim.ui.open(auth.url)
    end
  end

  M.show_view({
    surface = "ledger",
    title = " Coach Ledger ",
    footer = top_rule_url and " [d] top rule doc | [q] close " or " [q] close ",
    lines = lines,
    filetype = "markdown",
    handlers = handlers,
    include_keys = include_keys,
  })
end

function M._get_card_lines()
  if not (card_buf_mgr.buf_id and vim.api.nvim_buf_is_valid(card_buf_mgr.buf_id)) then
    return {}
  end
  return vim.api.nvim_buf_get_lines(card_buf_mgr.buf_id, 0, -1, false)
end

function M._is_window_open()
  return card_win_mgr.get() ~= nil
end

function M._is_card_open()
  return card_win_mgr.get() ~= nil and card_state.active_view == "card"
end

function M._get_view_kind()
  return card_state.active_view
end

function M._get_view_seq()
  return card_state.view_seq
end

function M._get_prev_win()
  return card_state.prev_win
end

function M._get_card_buf()
  return card_buf_mgr.buf_id
end

function M._get_card_win()
  return card_win_mgr.get()
end

function M._get_card_win_config()
  local win = card_win_mgr.get()
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return nil
  end
  local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
  return ok and cfg or nil
end

function M._get_active_episode()
  return card_state.ep
end

function M._get_badge_count(bufnr)
  return badge_state.counts[bufnr] or 0
end

function M._get_pulsed_until()
  return badge_state.pulsed_until
end

function M._reset_ui_state_for_tests()
  badge_state.counts = {}
  badge_state.labels = {}
  badge_state.published_sigs = {}
  badge_state.pulsed_until = 0
end

return M
