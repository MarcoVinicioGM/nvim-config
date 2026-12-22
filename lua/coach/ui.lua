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
local ui_helpers = require("utils.ui-helpers")

M.ns = vim.api.nvim_create_namespace("coach")

local card_buf_mgr = ui_helpers.create_buffer_manager("CoachCard")
local card_win_mgr = ui_helpers.create_window_manager(card_buf_mgr)

local ledger_buf_mgr = ui_helpers.create_buffer_manager("CoachLedger")
local ledger_win_mgr = ui_helpers.create_window_manager(ledger_buf_mgr)

local badge_state = {
  counts = {}, -- [bufnr] = N
  published_sigs = {}, -- [bufnr] = canonical signature string of last published diagnostic set
  pulsed_until = 0,
}

local card_state = {
  ep = nil,
  origin = nil,
  req_id = 0,
  active_reveal_id = nil,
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
  local count = badge_state.counts[bufnr] or 0
  if count <= 0 then
    return ""
  end
  return string.format("💡%d", count)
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

local function scrub_card(reason)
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
  card_win_mgr.close()
  if card_buf_mgr.buf_id and vim.api.nvim_buf_is_valid(card_buf_mgr.buf_id) then
    vim.bo[card_buf_mgr.buf_id].modifiable = true
    vim.api.nvim_buf_set_lines(card_buf_mgr.buf_id, 0, -1, false, {})
    vim.bo[card_buf_mgr.buf_id].modifiable = false
  end
end

function M.close_card()
  scrub_card("card_closed")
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
    local live = policy.resolve_mode({
      bufnr = (ep.bufnr and ep.bufnr > 0) and ep.bufnr or nil,
      path = ep.project_root or ep.canonical_root,
    })
    return live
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

render_card = function(ep, extra_notice)
  local rule = rules.get(ep.rule_id)
  if not rule then
    vim.notify("Coach: unknown rule " .. tostring(ep.rule_id), vim.log.levels.WARN)
    return false, "unknown_rule"
  end

  local ep_origin = resolve_episode_origin(ep)
  local mode = resolve_live_mode(ep, ep_origin)
  local root_switched = is_root_switched_for_episode(ep, ep_origin)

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

  local max_label = (mode == "study") and (rule.allow_skeleton and "4 (study skeleton)" or "3 (study cap)") or "5"
  local blind_badge = ep.blind_spot_match and " · ★ Blind Spot" or ""

  local title = string.format(" Coach [%s · L%d/%s · %s%s] ", rule.id, display_lvl, max_label, rule.habit, blind_badge)

  local lines = {
    string.format("# %s — %s", rule.id, rule.title),
    "",
    string.format(
      "**Mode:** `%s` | **Level:** `L%d` | **Max Viewed:** `L%d` | **Line:** `%d`%s",
      mode,
      display_lvl,
      ep.max_level_viewed or display_lvl,
      (ep.lnum or 0) + 1,
      ep.blind_spot_match and " | **★ Active Blind Spot**" or ""
    ),
    "",
    "---",
    "",
  }

  local body
  if display_lvl == 4 then
    if mode == "study" and not rule.allow_skeleton then
      body = rule.levels[3] or rule.levels[1] or ""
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
    table.insert(lines, l)
  end

  if display_lvl >= 3 then
    vim.list_extend(lines, {
      "",
      string.format("**Official Doc:** [%s](%s)", rule.doc_title or rule.id, rule.doc_url),
    })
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

  local key_hints = { "[a] Answer", "[n] Next hint" }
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
    "**Keys:** " .. table.concat(key_hints, " | "),
  })

  local buf = card_buf_mgr.get()
  vim.bo[buf].modifiable = true
  card_buf_mgr.set_lines(lines)
  card_buf_mgr.set_filetype("markdown")
  vim.bo[buf].modifiable = false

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

  local extra_keymaps = {
    {
      key = "q",
      desc = "Close Coach card",
      action = function()
        scrub_card("user_closed")
      end,
    },
    {
      key = "<Esc>",
      desc = "Close Coach card",
      action = function()
        scrub_card("user_closed")
      end,
    },
    {
      key = "a",
      desc = "Self-explain mechanism",
      action = function()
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
      end,
    },
    {
      key = "n",
      desc = "Next hint level",
      action = function()
        local cur_origin = resolve_episode_origin(ep)
        local cur_mode = resolve_live_mode(ep, cur_origin)
        local cur_lvl = display_lvl
        local next_lvl = cur_lvl + 1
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
          local needs_skip = (ep.first_attempt == nil and (ep.attempt_count or ep.attempts or 0) == 0 and not ep.skipped)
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
      end,
    },
    {
      key = "f",
      desc = "Logged work L5 shortcut (confirm)",
      action = function()
        request_confirmed_l5(true)
      end,
    },
    {
      key = "!",
      desc = "Reveal L5 worked answer (work mode, confirm)",
      action = function()
        request_confirmed_l5(true)
      end,
    },
    {
      key = "d",
      desc = "Open Microsoft Learn doc",
      action = function()
        local cur_origin = resolve_episode_origin(ep)
        local auth = policy.authorize_open_url(rule.doc_url, { origin = cur_origin })
        if not auth.allowed then
          render_card(ep, "**Doc Open Blocked:** " .. tostring(auth.reason))
          return
        end
        ladder.reduce(ep, { type = "disclose_docs", origin = cur_origin })
        vim.ui.open(auth.url)
      end,
    },
    {
      key = "k",
      desc = "Capture concept to inbox",
      action = function()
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
        render_card(ep, string.format("**Captured:** `%s` queued in local `concept_inbox.jsonl`.", rule.id))
      end,
    },
    {
      key = "x",
      desc = "Dismiss and memorize",
      action = function()
        vim.ui.select(
          {
            "1: This occurrence only",
            "2: This rule in this repo (local data)",
            "3: Mute rule globally for 30 days",
          },
          { prompt = "Dismiss scope for " .. rule.id .. ":" },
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
      end,
    },
  }

  if display_lvl == 5 and mode == "work" and ep.l5_text and ep.l5_text ~= "" then
    table.insert(extra_keymaps, {
      key = "r",
      desc = "Preview unified diff apply",
      action = function()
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
            vim.notify("Coach apply blocked by policy: " .. tostring(live.reason), vim.log.levels.WARN, { title = "Coach" })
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
        card_win_mgr.close()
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
      end,
    })
  end

  local footer_parts = { "[a] answer", "[n] next" }
  if mode == "work" then
    table.insert(footer_parts, "[f]/[!] L5")
  end
  if display_lvl == 5 and mode == "work" and ep.l5_text then
    table.insert(footer_parts, "[r] apply")
  end
  vim.list_extend(footer_parts, { "[d] doc", "[k] capture", "[x] dismiss", "[q] close" })

  card_win_mgr.show({
    title = title,
    footer = " " .. table.concat(footer_parts, " | ") .. " ",
    extra_keymaps = extra_keymaps,
  })
  return true, nil
end

function M.open_card(ep)
  if not ep then
    vim.notify("Coach: no active hint in this buffer.", vim.log.levels.INFO)
    return false, "no_episode"
  end

  local ep_origin = resolve_episode_origin(ep)
  local mode = resolve_live_mode(ep, ep_origin)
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

  ladder.reduce(ep, { type = "open", mode = mode })
  return render_card(ep)
end

-- ==================== MISTAKE LEDGER FLOAT (<leader>ml) ====================

function M.open_ledger()
  local summary = ledger.get_summary(true)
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

  local buf = ledger_buf_mgr.get()
  vim.bo[buf].modifiable = true
  ledger_buf_mgr.set_lines(lines)
  ledger_buf_mgr.set_filetype("markdown")
  vim.bo[buf].modifiable = false

  local extra = {}
  if top_rule_url then
    table.insert(extra, {
      key = "d",
      desc = "Open top rule Microsoft Learn doc",
      action = function()
        local auth = policy.authorize_open_url(top_rule_url)
        if not auth.allowed then
          vim.notify("Coach: cannot open URL (" .. tostring(auth.reason) .. ")", vim.log.levels.INFO, { title = "Coach" })
          return
        end
        vim.ui.open(auth.url)
      end,
    })
  end

  ledger_win_mgr.show({
    title = " Coach Ledger ",
    footer = top_rule_url and " [d] top rule doc | [q] close " or " [q] close ",
    extra_keymaps = extra,
  })
end

function M._get_card_lines()
  if not (card_buf_mgr.buf_id and vim.api.nvim_buf_is_valid(card_buf_mgr.buf_id)) then
    return {}
  end
  return vim.api.nvim_buf_get_lines(card_buf_mgr.buf_id, 0, -1, false)
end

function M._is_card_open()
  return card_win_mgr.get() ~= nil
end

function M._get_card_buf()
  return card_buf_mgr.buf_id
end

function M._get_badge_count(bufnr)
  return badge_state.counts[bufnr] or 0
end

function M._get_pulsed_until()
  return badge_state.pulsed_until
end

function M._reset_ui_state_for_tests()
  badge_state.counts = {}
  badge_state.published_sigs = {}
  badge_state.pulsed_until = 0
end

return M
