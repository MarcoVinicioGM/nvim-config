-- coach/health.lua
-- :checkhealth coach — verifies Neovim 0.10.4 APIs, Treesitter c_sharp parser,
-- Roslyn client, rules catalog, Laya/Tutor endpoints, ledger, and AI budget.

local M = {}

function M.check()
  local health = vim.health
  health.start("C# Continuous-Learning Coach")

  -- 1. Neovim 0.10.4 baseline APIs
  local v = vim.version()
  local ver_str = string.format("%d.%d.%d", v.major, v.minor, v.patch)
  if v.major == 0 and v.minor >= 10 or v.major > 0 then
    health.ok("Neovim version: " .. ver_str)
  else
    health.error("Neovim >= 0.10 required (found " .. ver_str .. ")")
  end

  local required_apis = {
    { "vim.uv", vim.uv },
    { "vim.system", vim.system },
    { "vim.json", vim.json },
    { "vim.ui.open", vim.ui and vim.ui.open },
    { "vim.fs.root", vim.fs and vim.fs.root },
    { "vim.lsp.buf_request_all", vim.lsp and vim.lsp.buf_request_all },
    { "vim.lsp.get_clients", vim.lsp and vim.lsp.get_clients },
    { "vim.treesitter.query.parse", vim.treesitter and vim.treesitter.query and vim.treesitter.query.parse },
  }
  for _, item in ipairs(required_apis) do
    if item[2] ~= nil then
      health.ok("API available: " .. item[1])
    else
      health.error("Missing required Neovim API: " .. item[1])
    end
  end

  -- 2. Rules catalog & mode
  local ok_rules, rules = pcall(require, "coach.rules")
  if ok_rules then
    health.ok(string.format("Rules catalog loaded: %d curated C# rules", rules.count()))
  else
    health.error("Failed to load coach.rules: " .. tostring(rules))
  end

  local ok_ladder, ladder = pcall(require, "coach.ladder")
  if ok_ladder then
    health.info(string.format("Coach mode: %s | Quiet: %s", ladder.get_mode(), ladder.is_quiet() and "on" or "off"))
  end

  -- 3. Treesitter c_sharp parser
  local ok_det, detectors = pcall(require, "coach.detectors")
  if ok_det and detectors.has_treesitter_csharp() then
    health.ok("Treesitter c_sharp parser installed")
  else
    health.warn("Treesitter c_sharp parser not installed (pure-Lua fallback active; run :TSInstall c_sharp for AST detection)")
  end

  -- 4. Roslyn LSP
  local clients = vim.lsp.get_clients()
  local roslyn_found = false
  for _, c in ipairs(clients or {}) do
    if (c.name or ""):lower():find("roslyn") or (c.name or ""):lower():find("omnisharp") or (c.name or ""):lower():find("csharp") then
      roslyn_found = true
      health.ok("C# LSP client attached: " .. c.name)
    end
  end
  if not roslyn_found then
    health.info("No C# LSP client currently attached (normal when no .cs buffer is open)")
  end

  -- 5. System 1 (Laya) — non-blocking cached status only
  local ok_s1, s1 = pcall(require, "utils.system1")
  if ok_s1 then
    local st = s1.status()
    local status_str = st.healthy == true and "healthy"
      or (st.healthy == false and ("offline: " .. tostring(st.last_error or "unreachable")) or "unprobed (lazy)")
    health.info(string.format("System 1 (Laya): %s [%s]", st.url, status_str))
  else
    health.warn("utils.system1 unavailable: " .. tostring(s1))
  end

  -- 6. Study Studio endpoint config (Phase 4 ready)
  local tutor_url = vim.env.COACH_TUTOR_URL or "http://127.0.0.1:8850"
  local has_token = (vim.env.COACH_TUTOR_TOKEN and vim.env.COACH_TUTOR_TOKEN ~= "") and "set" or "unset"
  health.info(string.format("Study Studio URL: %s (COACH_TUTOR_TOKEN: %s)", tutor_url, has_token))

  -- 7. Ledger status
  local ok_led, ledger = pcall(require, "coach.ledger")
  if ok_led then
    local summary = ledger.get_summary(true)
    health.ok(
      string.format(
        "Ledger: %s (%d bytes, %d events total, %d nudges / 7d)",
        ledger.get_path(),
        ledger.file_size_bytes(),
        summary.totals.total_events,
        summary.totals.nudges_7d
      )
    )
  else
    health.error("Failed to load coach.ledger: " .. tostring(ledger))
  end

  -- 8. Daily OpenRouter budget
  local ok_tr, tracker = pcall(require, "utils.ai-tracker")
  if ok_tr then
    local daily = tracker.get_daily_spend()
    local soft = tracker.budget.soft_daily_usd
    local hard = tracker.budget.hard_daily_usd
    local msg = string.format("OpenRouter daily spend: $%.4f (soft $%.2f / hard $%.2f)", daily, soft, hard)
    if daily >= hard and not tracker.is_budget_overridden() then
      health.warn(msg .. " — HARD CAP ACTIVE (:CoachBudgetOverride to allow)")
    elseif daily >= soft then
      health.warn(msg .. " — above soft limit")
    else
      health.ok(msg)
    end
  end
end

return M
