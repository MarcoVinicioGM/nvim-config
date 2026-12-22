-- tests/suites/catalog.lua
-- P10 catalog suite: verifies the finished mechanism catalog (disposal, dispatch,
-- copying, bounds contrasts), exact source + negative fixtures for every automatic
-- rule (CA2000, CA1001, CS0108, CS0114), manual-only syntax topics, rejection of
-- unknown URLs, aliased style warnings, custom `Result`, transferred ownership guesses,
-- intentional hiding, non-method dispatch drills, interface advice, C# myths, human
-- review metadata gates (cited claim, negative case, spoiler boundary), and `dotnet test`
-- across all four C# fixtures (or honest PEND when dotnet SDK is absent).

local M = {}

local function read_file(path)
  local fd = io.open(path, "rb")
  if not fd then
    return nil
  end
  local data = fd:read("*a")
  fd:close()
  return data
end

local function write_file(path, content)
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

local function make_buf(path, lines, ft)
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

  local root = vim.fs.joinpath(ctx.storage.dirs.root, "catalog_" .. tag)
  vim.fn.mkdir(root, "p")
  write_file(vim.fs.joinpath(root, ".coach-study"), "study\n")
  local data_dir = vim.fs.joinpath(ctx.storage.dirs.data, "coach")
  vim.fn.mkdir(data_dir, "p")
  local events_path = vim.fs.joinpath(data_dir, "events_catalog_" .. tag .. ".jsonl")
  ledger.set_path(events_path)
  policy.set_personal_roots({ root })

  return {
    root = root,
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

  local state = { notifications = {}, opens = {} }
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
    name = "catalog_validation_human_review_gates_and_zero_snapshot_io",
    fn = function(ctx)
      local A = ctx.assert
      local rules = require("coach.rules")
      local policy = require("coach.policy")

      -- 1. Entire active catalog passes strict validator.
      local ok_all, report = rules.validate_catalog()
      A.eq(ok_all, true, "active catalog must pass validate_catalog: " .. vim.inspect(report))

      -- 2. Automatic rules cover ONLY the 4 reviewed codes: CA2000, CA1001, CS0108, CS0114.
      local auto_rules = rules.automatic_rules()
      A.eq(#auto_rules, 3, "three automatic rule cards cover the 4 automatic codes (CA2000, CA1001, CS0108/CS0114)")
      local auto_codes_seen = {}
      for _, r in ipairs(auto_rules) do
        A.eq(r.review_status, "pending_human_review", r.id .. " requires human review before promotion")
        A.truthy(r.cited_claim and #r.cited_claim >= 20, r.id .. " has cited_claim")
        A.truthy(r.negative_case and #r.negative_case >= 15, r.id .. " has negative_case")
        A.truthy(r.spoiler_boundary and #r.spoiler_boundary >= 15, r.id .. " has spoiler_boundary")
        local pos_path = vim.fs.joinpath(ctx.root, r.fixture_dir, r.positive_fixture)
        local neg_path = vim.fs.joinpath(ctx.root, r.fixture_dir, r.negative_fixture)
        A.truthy(read_file(pos_path) ~= nil, r.id .. " positive fixture exists: " .. pos_path)
        A.truthy(read_file(neg_path) ~= nil, r.id .. " negative fixture exists: " .. neg_path)
        for _, c in ipairs(r.roslyn_codes or {}) do
          auto_codes_seen[c] = true
        end
      end
      A.eq(auto_codes_seen, { CA2000 = true, CA1001 = true, CS0108 = true, CS0114 = true }, "exact 4 automatic codes")

      -- 3. All 4 mechanism contrasts are registered as manual predictive exercises.
      local exercises = rules.predictive_exercises()
      A.eq(#exercises, 4, "all 4 mechanism contrasts registered (copying, disposal, dispatch, bounds)")
      A.eq(exercises[1].id, "COACH_REF_BY_VALUE", "Shipment stays first for chooser stability")
      local expected_ids = {
        COACH_REF_BY_VALUE = "w01",
        COACH_RESOURCE_OWNERSHIP = "w04",
        COACH_DISPATCH_CONTRAST = "w03",
        COACH_BOUNDS_CHECKS = "w02",
      }
      for id, expected_unit in pairs(expected_ids) do
        local ex = rules.get(id)
        A.truthy(ex ~= nil, "missing predictive exercise " .. id)
        A.eq(ex.kind, "predictive")
        A.eq(ex.manual_only, true)
        A.eq(ex.automatic, false)
        A.eq(ex.unit_id, expected_unit, id .. " mapped to unit " .. expected_unit)
        A.eq(rules.unit_for_rule(id), expected_unit)
        A.truthy(rules.topic_for_rule(id) ~= nil, id .. " has catalog topic_id")
        A.eq(policy.is_valid_rule_id(id), true, id .. " allowlisted in coach.policy")
        -- Guessing mechanism check embedded in Stage 1.
        A.truthy(
          ex.stages[1].before_running:find("What single observation would make you change your mind?", 1, true) ~= nil,
          id .. " asks for a falsifiable observation"
        )
      end

      -- 4. Missing cited_claim / negative_case / spoiler_boundary fails validation.
      local base = vim.deepcopy(rules.get("CA2000"))
      local no_claim = vim.deepcopy(base)
      no_claim.cited_claim = nil
      local ok_nc, errs_nc = rules.validate_rule(no_claim)
      A.eq(ok_nc, false, "rule missing cited_claim must be rejected")
      A.truthy(vim.tbl_contains(errs_nc, "missing_cited_claim"))

      local no_neg = vim.deepcopy(base)
      no_neg.negative_case = ""
      local ok_nn, errs_nn = rules.validate_rule(no_neg)
      A.eq(ok_nn, false, "rule missing negative_case must be rejected")
      A.truthy(vim.tbl_contains(errs_nn, "missing_negative_case"))

      local no_sb = vim.deepcopy(base)
      no_sb.spoiler_boundary = nil
      local ok_ns, errs_ns = rules.validate_rule(no_sb)
      A.eq(ok_ns, false, "rule missing spoiler_boundary must be rejected")
      A.truthy(vim.tbl_contains(errs_ns, "missing_spoiler_boundary"))

      -- 5. Zero snapshot disk I/O inside lua/coach/rules.lua.
      local rules_src = read_file(vim.fs.joinpath(ctx.root, "lua", "coach", "rules.lua")) or ""
      A.falsy(rules_src:find("io%.open"), "coach/rules.lua must perform zero disk I/O (io.open removed)")
      A.falsy(rules_src:find("fs_stat"), "coach/rules.lua must perform zero fs_stat snapshot I/O")

      -- 6. Historical IDs remain readable for legacy ledgers & topic/unit lookup.
      A.truthy(rules.get_historical("IDE0063") ~= nil, "historical IDE0063 readable")
      A.eq(rules.get_historical("IDE0063").retired, true)
      A.eq(rules.topic_for_rule("IDE0063"), "gc-non-determinism")
      A.eq(rules.unit_for_rule("IDE0063"), "w04")
    end,
  },

  {
    name = "rejects_unknown_urls_and_enforces_exact_code_urls",
    fn = function(ctx)
      local A = ctx.assert
      local rules = require("coach.rules")
      local policy = require("coach.policy")

      local bad_urls = {
        "https://example.com/dotnet/ca2000",
        "https://learn.microsoft.com/en-us/search/?terms=CA2000",
        "https://learn.microsoft.com/en-us/dotnet/api/system.madeup.fakeclass",
        "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2000?view=net-8.0",
        "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2000#remarks",
        "http://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2000",
        "https://evil-learn.microsoft.com.attacker.test/ca2000",
        "",
      }

      for _, url in ipairs(bad_urls) do
        A.eq(rules.is_verified_url(url), false, "rules.is_verified_url must reject: " .. tostring(url))
        local auth = policy.authorize_open_url(url)
        A.eq(auth.allowed, false, "policy.authorize_open_url must reject: " .. tostring(url))

        local candidate = vim.deepcopy(rules.get("CA2000"))
        candidate.doc_url = url
        local ok_r = rules.validate_rule(candidate)
        A.eq(ok_r, false, "validate_rule must reject unknown doc_url: " .. tostring(url))
      end

      -- Unknown URL in extra_docs, exact_code_docs, and stage.doc_url is also rejected.
      local bad_extra = vim.deepcopy(rules.get("CA2000"))
      table.insert(bad_extra.extra_docs, { title = "Bad", url = "https://blog.example.org/disposal" })
      A.eq(rules.validate_rule(bad_extra), false, "validate_rule rejects unknown extra_docs URL")

      local bad_stage = vim.deepcopy(rules.get("COACH_RESOURCE_OWNERSHIP"))
      bad_stage.stages[1].doc_url = "https://learn.microsoft.com/en-us/dotnet/api/guessed.slug"
      A.eq(rules.validate_rule(bad_stage), false, "validate_rule rejects unknown stage doc_url")

      -- Every active catalog URL is approved by BOTH rules.is_verified_url and policy.authorize_open_url.
      for _, rule in ipairs(rules.all()) do
        A.eq(rules.is_verified_url(rule.doc_url), true, rule.id .. " doc_url verified")
        A.eq(policy.authorize_open_url(rule.doc_url).allowed, true, rule.id .. " doc_url allowed by policy")
        for _, d in ipairs(rule.extra_docs or {}) do
          A.eq(rules.is_verified_url(d.url), true, rule.id .. " extra_doc verified")
          A.eq(policy.authorize_open_url(d.url).allowed, true, rule.id .. " extra_doc allowed by policy")
        end
      end

      -- Exact code URLs distinguish CS0108 vs CS0114 and open exact URL via [d].
      A.eq(
        rules.doc_url_for_code("CS0108"),
        "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/cs0108"
      )
      A.eq(
        rules.doc_url_for_code("CS0114"),
        "https://learn.microsoft.com/en-us/dotnet/csharp/misc/cs0114"
      )
      A.eq(
        rules.doc_url_for_code("CA2000"),
        "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2000"
      )
      A.eq(
        rules.doc_url_for_code("CA1001"),
        "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1001"
      )

      local env = reset_env(ctx, "exact_code_url")
      local buf = make_buf(vim.fs.joinpath(env.root, "Schedule.cs"), {
        "public sealed class Derived : Base {",
        "    public decimal CalculateFee(decimal amount) => amount * 0.04m;",
        "}",
      })
      vim.api.nvim_set_current_buf(buf)
      with_ui_stubs(function(ui_state)
        local ep = env.ladder.new_episode({
          rule_id = "CS0108",
          original_code = "CS0114",
          bufnr = buf,
          project_root = env.root,
          lnum = 1,
        })
        env.ui.open_card(ep)
        local card_buf = env.ui._get_card_buf()
        find_buf_keymap_cb(card_buf, "d")()
        A.eq(#ui_state.opens, 1, "[d] opened exact CS0114 URL")
        A.eq(ui_state.opens[1], "https://learn.microsoft.com/en-us/dotnet/csharp/misc/cs0114")
      end)
      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "rejects_aliased_style_warnings_and_roslynator_aliases",
    fn = function(ctx)
      local A = ctx.assert
      local rules = require("coach.rules")
      local detectors = require("coach.detectors")
      local env = reset_env(ctx, "aliased_style")

      -- 1. None of these style/Roslynator/retired codes map through rules.by_roslyn_code.
      local rejected_codes = {
        "IDE0063",
        "IDE1006",
        "IDE0055",
        "CA1707",
        "CA1502",
        "CA1505",
        "CA1826",
        "CA1827",
        "CA1860",
        "CA1063",
        "CA1031",
        "CA1849",
        "VSTHRD100",
        "VSTHRD002",
        "RCS1229",
        "RCS1075",
        "RCS1001",
      }
      for _, code in ipairs(rejected_codes) do
        A.eq(rules.by_roslyn_code(code), nil, "rules.by_roslyn_code must reject " .. code)
        A.eq(detectors.is_rejected_style_or_alias_code(code), true, "detectors rejects " .. code)
      end

      -- 2. CA2000 rule explicitly does NOT alias IDE0063; CA1001 does NOT alias CA1063.
      A.eq(rules.get("CA2000").roslyn_codes, { "CA2000" }, "CA2000 has exact code only (IDE0063 removed)")
      A.eq(rules.get("CA1001").roslyn_codes, { "CA1001" }, "CA1001 has exact code only (CA1063 removed)")

      -- 3. Validator rejects re-introducing IDE0063 or RCS1229 aliases.
      local bad_alias = vim.deepcopy(rules.get("CA2000"))
      bad_alias.roslyn_codes = { "CA2000", "IDE0063" }
      local ok_ba = rules.validate_rule(bad_alias)
      A.eq(ok_ba, false, "validate_rule rejects IDE0063 alias on CA2000")

      local bad_rcs = vim.deepcopy(rules.get("CA2200"))
      bad_rcs.roslyn_codes = { "CA2200", "RCS1075" }
      A.eq(rules.validate_rule(bad_rcs), false, "validate_rule rejects unproven Roslynator RCS* alias")

      -- 4. Detectors reject all aliased style/Roslynator diagnostics in BOTH automatic and manual scans.
      local buf = make_buf(vim.fs.joinpath(env.root, "StyleOnly.cs"), {
        "using System.IO;",
        "class StyleOnly {",
        "  void Run() {",
        "    using (var s = new MemoryStream()) { }",
        "  }",
        "}",
      })
      local roslyn_ns = vim.api.nvim_create_namespace("test_catalog_style")
      local diags = {}
      for _, code in ipairs(rejected_codes) do
        table.insert(diags, {
          lnum = 3,
          col = 4,
          severity = vim.diagnostic.severity.INFO,
          source = "roslyn",
          code = code,
          message = "Style or Roslynator warning " .. code,
        })
      end
      vim.diagnostic.set(roslyn_ns, buf, diags)

      local auto_f = detectors.scan_eligible(buf, { { start_l = 0, end_l = 5 } }, { automatic = true })
      A.eq(#auto_f, 0, "zero automatic findings from style/Roslynator/retired codes")

      local manual_res = detectors.inspect_manual(buf, 3, {})
      A.eq(#manual_res.findings, 0, "zero manual findings from aliased style/Roslynator codes")

      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "rejects_custom_result_and_transferred_ownership_guesses",
    fn = function(ctx)
      local A = ctx.assert
      local detectors = require("coach.detectors")

      local files = {
        vim.fs.joinpath(ctx.fixtures_dir, "Disposal", "BorrowedAndFactoryWriters.cs"),
        vim.fs.joinpath(ctx.fixtures_dir, "Disposal", "BorrowedFieldBatchExporter.cs"),
        vim.fs.joinpath(ctx.fixtures_dir, "Bounds", "BatchOrderLookup.cs"),
      }

      for _, path in ipairs(files) do
        local src = assert(read_file(path), "fixture missing: " .. path)
        -- 1. Never manufacture codes from text/syntax.
        A.eq(detectors.scan_text(src), {}, "scan_text must never manufacture codes on " .. path)

        local lines = vim.split(src, "\n", { plain = true })
        local buf = make_buf(path, lines)
        local all_ranges = { { start_l = 0, end_l = #lines - 1 } }

        -- 2. Without attributable Roslyn diagnostics, zero findings for custom .Result,
        --    borrowed writers, transferred factory ownership, block using, `!`, or setters.
        A.eq(#detectors.scan_eligible(buf, all_ranges, { automatic = true }), 0, "zero automatic guesses on " .. path)
        A.eq(#detectors.scan_buffer(buf, { hunk_scoped = false }), 0, "zero manual manufactured codes on " .. path)
        for idx = 0, #lines - 1 do
          local res = detectors.inspect_manual(buf, idx, {})
          A.eq(#res.findings, 0, "inspect_manual manufactures zero codes at line " .. tostring(idx) .. " of " .. path)
        end

        vim.api.nvim_buf_delete(buf, { force = true })
      end

      -- 3. Explicit synthetic snippet combining custom `.Result`, factory transfer, setter, `!`, and catch block.
      local synthetic = {
        "public sealed class OrderCheck { public string Result { get; set; } = \"ok\"; }",
        "public sealed class Factory {",
        "  public CountingReportWriter CreateWriter() => new CountingReportWriter();",
        "  public string Inspect(OrderCheck? c, CountingReportWriter borrowed) {",
        "    borrowed.WriteRow(c!.Result);",
        "    try { return c.Result; } catch (Exception ex) { throw ex; }",
        "  }",
        "}",
      }
      local sbuf = make_buf(vim.fs.joinpath(ctx.storage.dirs.root, "NoGuesses.cs"), synthetic)
      A.eq(#detectors.scan_eligible(sbuf, { { start_l = 0, end_l = #synthetic - 1 } }, { automatic = true }), 0)
      A.eq(#detectors.scan_buffer(sbuf, { hunk_scoped = false }), 0)
      vim.api.nvim_buf_delete(sbuf, { force = true })
    end,
  },

  {
    name = "rejects_intentional_hiding_and_restricts_dispatch_drill_to_methods",
    fn = function(ctx)
      local A = ctx.assert
      local detectors = require("coach.detectors")

      -- 1. Intentional `new` method modifier detection vs normal object creation (`new Foo()`).
      A.eq(detectors.is_intentional_new_hiding_line("    public new decimal CalculateFee(decimal amount)"), true)
      A.eq(detectors.is_intentional_new_hiding_line("    protected internal new string Describe()"), true)
      A.eq(detectors.is_intentional_new_hiding_line("    var writer = new CountingReportWriter();"), false)
      A.eq(detectors.is_intentional_new_hiding_line("    return new CountingReportWriter();"), false)
      A.eq(detectors.is_intentional_new_hiding_line("    public decimal CalculateFee(decimal amount)"), false)

      -- 2. Intentional `new` and `override` fixture produces zero automatic findings
      --    (even if a stale CS0108/CS0114 diagnostic sits on the `public new` line!).
      local neg_path = vim.fs.joinpath(ctx.fixtures_dir, "Dispatch", "IntentionalNewAndOverrideFeeSchedule.cs")
      local neg_src = assert(read_file(neg_path))
      local neg_lines = vim.split(neg_src, "\n", { plain = true })
      local new_line_idx = nil
      for i, l in ipairs(neg_lines) do
        if l:find("public new decimal CalculateFee", 1, true) then
          new_line_idx = i - 1
          break
        end
      end
      A.truthy(new_line_idx ~= nil, "found intentional `new` method line in negative fixture")

      local neg_buf = make_buf(neg_path, neg_lines)
      local roslyn_ns = vim.api.nvim_create_namespace("test_catalog_dispatch_neg")
      vim.diagnostic.set(roslyn_ns, neg_buf, {
        {
          lnum = new_line_idx,
          col = 4,
          severity = vim.diagnostic.severity.WARN,
          source = "roslyn",
          code = "CS0108",
          message = "Stale hiding warning on intentional new",
        },
        {
          lnum = new_line_idx,
          col = 4,
          severity = vim.diagnostic.severity.WARN,
          source = "roslyn",
          code = "CS0114",
          message = "Stale virtual hiding warning on intentional new",
        },
      })
      local neg_findings = detectors.scan_eligible(neg_buf, { { start_l = 0, end_l = #neg_lines - 1 } }, { automatic = true })
      A.eq(#neg_findings, 0, "intentional `new` hiding must NEVER trigger automatic CS0108/CS0114")

      -- Intentional `new` on a method IS still eligible as a legal manual contrast suggestion.
      local manual_neg = detectors.inspect_manual(neg_buf, new_line_idx, {})
      A.eq(#manual_neg.findings, 0, "intentional `new` produces zero diagnostic findings")
      A.truthy(
        vim.tbl_contains(manual_neg.suggested_exercises, "COACH_DISPATCH_CONTRAST"),
        "intentional `new` method offers manual dispatch comparison"
      )
      vim.api.nvim_buf_delete(neg_buf, { force = true })

      -- 3. Positive CS0108 & CS0114 on methods surface cleanly, while non-method field hiding is rejected!
      local pos_path = vim.fs.joinpath(ctx.fixtures_dir, "Dispatch", "AccidentalHidingFeeSchedule.cs")
      local pos_src = assert(read_file(pos_path))
      local pos_lines = vim.split(pos_src, "\n", { plain = true })
      local cs0108_method_line, cs0114_method_line, field_hide_line
      for i, l in ipairs(pos_lines) do
        if l:find("AccidentalNonVirtualHidingFeeSchedule", 1, true) then
          -- Find method inside this class
          for j = i + 1, math.min(i + 6, #pos_lines) do
            if pos_lines[j]:find("public decimal CalculateFee", 1, true) then
              cs0108_method_line = j - 1
              break
            end
          end
        elseif l:find("AccidentalVirtualHidingFeeSchedule", 1, true) then
          for j = i + 1, math.min(i + 6, #pos_lines) do
            if pos_lines[j]:find("public decimal CalculateFee", 1, true) then
              cs0114_method_line = j - 1
              break
            end
          end
        elseif l:find("public decimal Rate = 0.05m;", 1, true) then
          field_hide_line = i - 1
        end
      end
      A.truthy(cs0108_method_line and cs0114_method_line and field_hide_line, "located CS0108/CS0114 method lines and field hiding line")

      local pos_buf = make_buf(pos_path, pos_lines)
      local pos_ns = vim.api.nvim_create_namespace("test_catalog_dispatch_pos")
      vim.diagnostic.set(pos_ns, pos_buf, {
        { lnum = cs0108_method_line, col = 4, severity = vim.diagnostic.severity.WARN, source = "roslyn", code = "CS0108", message = "Hides non-virtual method" },
        { lnum = cs0114_method_line, col = 4, severity = vim.diagnostic.severity.WARN, source = "roslyn", code = "CS0114", message = "Hides virtual method" },
        { lnum = field_hide_line, col = 4, severity = vim.diagnostic.severity.WARN, source = "roslyn", code = "CS0108", message = "Field hides inherited field" },
      })

      local pos_findings = detectors.scan_eligible(pos_buf, { { start_l = 0, end_l = #pos_lines - 1 } }, { automatic = true })
      A.eq(#pos_findings, 2, "only the 2 method-hiding diagnostics surface automatically (field hiding excluded)")
      A.eq(pos_findings[1].original_code, "CS0108")
      A.eq(pos_findings[1].method_drill_eligible, true)
      A.eq(pos_findings[1].doc_url, "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/cs0108")
      A.eq(pos_findings[2].original_code, "CS0114")
      A.eq(pos_findings[2].method_drill_eligible, true)
      A.eq(pos_findings[2].doc_url, "https://learn.microsoft.com/en-us/dotnet/csharp/misc/cs0114")

      -- Non-method line (`public new decimal Rate = 0.05m;` or property) must NOT offer two-call dispatch drill.
      local prop_buf = make_buf(vim.fs.joinpath(ctx.storage.dirs.root, "PropHide.cs"), {
        "public new decimal Rate { get; set; }",
        "public new decimal RateField = 0.05m;",
      })
      A.eq(detectors.is_method_hiding_member(nil, "public new decimal Rate { get; set; }"), false)
      A.eq(detectors.is_method_hiding_member(nil, "public new decimal RateField = 0.05m;"), false)
      A.falsy(
        vim.tbl_contains(detectors.suggest_manual_exercises(prop_buf, 0), "COACH_DISPATCH_CONTRAST"),
        "property hiding must not suggest two-call method dispatch drill"
      )
      A.falsy(
        vim.tbl_contains(detectors.suggest_manual_exercises(prop_buf, 1), "COACH_DISPATCH_CONTRAST"),
        "field hiding must not suggest two-call method dispatch drill"
      )

      vim.api.nvim_buf_delete(pos_buf, { force = true })
      vim.api.nvim_buf_delete(prop_buf, { force = true })
    end,
  },

  {
    name = "rejects_interface_advice_and_csharp_myths_across_catalog_and_fixtures",
    fn = function(ctx)
      local A = ctx.assert
      local rules = require("coach.rules")

      -- 1. Validator actively catches interface-extraction advice and C# myths.
      local iface_samples = {
        "Extract an interface IOrderWriter so you can mock it in unit tests.",
        "Introduce an interface behind FeeSchedule for polymorphism.",
        "Define an interface instead of using a concrete class.",
        "Program to an interface to simplify testing.",
      }
      for _, sample in ipairs(iface_samples) do
        local has_i = rules.has_interface_advice(sample)
        A.eq(has_i, true, "has_interface_advice must reject: " .. sample)
        local cand = vim.deepcopy(rules.get("CA1001"))
        cand.levels[3] = sample
        local ok_r = rules.validate_rule(cand)
        A.eq(ok_r, false, "validate_rule must reject interface advice: " .. sample)
      end

      -- Required BCL contracts (IDisposable, IEnumerable<T>) are explicitly permitted in context.
      A.eq(rules.has_interface_advice("Implement BCL IDisposable on the owning concrete class."), false)

      -- C# myths ("struct means stack", "<=16 bytes" size law) are actively caught.
      local myth_samples = {
        "Use a struct because struct means stack allocation.",
        "Keep structs <=16 bytes as a language rule.",
        "Structs are always on the stack in C#.",
      }
      for _, sample in ipairs(myth_samples) do
        local has_m = rules.has_forbidden_myth(sample)
        A.eq(has_m, true, "has_forbidden_myth must reject: " .. sample)
        local cand = vim.deepcopy(rules.get("COACH_MUTABLE_STRUCT"))
        cand.levels[3] = sample
        A.eq(rules.validate_rule(cand), false, "validate_rule must reject myth: " .. sample)
      end

      -- 2. Scan every C# file in all 4 mechanism fixtures: ZERO custom `interface` declarations!
      local fixture_dirs = { "Disposal", "Dispatch", "Shipment", "Bounds" }
      for _, dir_name in ipairs(fixture_dirs) do
        local dir = vim.fs.joinpath(ctx.fixtures_dir, dir_name)
        local cs_files = vim.fn.globpath(dir, "*.cs", false, true)
        A.truthy(#cs_files >= 2, dir_name .. " has at least 2 C# files")
        for _, path in ipairs(cs_files) do
          local src = assert(read_file(path))
          A.falsy(src:match("%f[%w]interface%f[%W]"), "fixture must declare zero custom interfaces: " .. path)
        end
      end
    end,
  },

  {
    name = "syntax_only_topics_manual_and_predictive_contrasts_respect_spoiler_boundary",
    fn = function(ctx)
      local A = ctx.assert
      local rules = require("coach.rules")
      local detectors = require("coach.detectors")
      local env = reset_env(ctx, "predictive_cards")

      -- 1. Syntax-only and manual-only rules stay strictly manual.
      for _, id in ipairs({
        "COACH_NULL_FORGIVING",
        "COACH_MUTABLE_STRUCT",
        "CA2200",
        "CS8602",
        "CA2016",
        "CS4014",
        "CA1851",
        "COACH_REF_BY_VALUE",
        "COACH_RESOURCE_OWNERSHIP",
        "COACH_DISPATCH_CONTRAST",
        "COACH_BOUNDS_CHECKS",
      }) do
        local r = rules.get(id)
        A.truthy(r ~= nil, "rule exists: " .. id)
        A.eq(r.automatic, false, id .. " must not be automatic")
        A.eq(r.manual_only, true, id .. " must be manual_only")
        A.eq(detectors.AUTOMATIC_CODES[id], nil, id .. " not in detectors.AUTOMATIC_CODES")
      end

      -- 2. Exercise disposal, dispatch, and bounds predictive cards end-to-end in study mode.
      local cases = {
        {
          alias = "disposal",
          id = "COACH_RESOURCE_OWNERSHIP",
          must_show_l1 = "The export throws on row two. Who closes the writer, and when?",
          forbidden_before_commit = { "ca2000", "ca1001", "learn.microsoft.com", "disposecount", "borrowed", "using statement" },
          stage1_check_cue = "DisposeCount",
          stage2_cue = "footer row",
        },
        {
          alias = "dispatch",
          id = "COACH_DISPATCH_CONTRAST",
          must_show_l1 = "The same fee schedule is called through two declared types",
          forbidden_before_commit = { "cs0108", "cs0114", "learn.microsoft.com", "override", "virtual", "vtable" },
          stage1_check_cue = "CalculateFee",
          stage2_cue = "`virtual`",
        },
        {
          alias = "bounds",
          id = "COACH_BOUNDS_CHECKS",
          must_show_l1 = "Which operation fails first",
          forbidden_before_commit = { "nullreferenceexception", "indexoutofrangeexception", "learn.microsoft.com", "jit", "orders.length" },
          stage1_check_cue = "exception type",
          stage2_cue = "orders.Length",
        },
      }

      local buf = make_buf(vim.fs.joinpath(env.root, "Practice.cs"), {
        "class Practice {",
        "  void Case1() {}",
        "  void Case2() {}",
        "  void Case3() {}",
        "}",
      })
      vim.api.nvim_set_current_buf(buf)

      with_ui_stubs(function()
        local harness = require("harness")
        for idx, tc in ipairs(cases) do
          local ok_open = false
          local stats = harness.measure_ms(ctx.clock, function()
            ok_open = env.coach.open_card_at_cursor({ exercise_id = tc.alias })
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
              vim.api.nvim_win_set_cursor(0, { idx + 1, 0 })
            end,
          })
          A.eq(ok_open, true, "opened predictive exercise " .. tc.alias)
          local budget_msg = string.format(
            "%s open/render must stay <5.0ms median (median %.2fms, max %.2fms, n=%d, cold %.2fms discarded)",
            tc.alias,
            stats.median_ms,
            stats.max_ms,
            #stats.samples,
            stats.cold_ms
          )
          print("  INFO  " .. budget_msg)
          A.truthy(stats.median_ms < 5.0, budget_msg)

          local l1_text = table.concat(env.ui._get_card_lines(), "\n")
          local l1_lower = l1_text:lower()
          A.truthy(l1_text:find(tc.must_show_l1, 1, true) ~= nil, tc.alias .. " shows L1 question")
          A.falsy(l1_text:find(tc.id, 1, true), tc.alias .. " must not leak rule ID at L1")
          A.falsy(l1_text:find("**Check**", 1, true), tc.alias .. " must hide Check before commitment")
          for _, bad in ipairs(tc.forbidden_before_commit) do
            A.falsy(l1_lower:find(bad, 1, true), tc.alias .. " must not leak '" .. bad .. "' before commitment")
          end

          -- Commit prediction -> reveals Stage 1 Check only, keeps Stage 2 hidden.
          local card_buf = env.ui._get_card_buf()
          local inputs = { "my prediction", "my mechanism" }
          local i = 0
          vim.ui.input = function(_, cb)
            i = i + 1
            cb(inputs[i])
          end
          find_buf_keymap_cb(card_buf, "a")()
          local post_a = table.concat(env.ui._get_card_lines(), "\n")
          A.truthy(post_a:find("**Check**", 1, true) ~= nil, tc.alias .. " reveals Check after commitment")
          A.truthy(post_a:find(tc.stage1_check_cue, 1, true) ~= nil, tc.alias .. " shows Stage 1 observation")

          -- Advance to Stage 2 via [c] -> reveals Change one thing.
          find_buf_keymap_cb(card_buf, "c")()
          local s2 = table.concat(env.ui._get_card_lines(), "\n")
          A.truthy(s2:find("**Change one thing**", 1, true) ~= nil, tc.alias .. " reveals Stage 2")
          A.truthy(s2:find(tc.stage2_cue, 1, true) ~= nil, tc.alias .. " Stage 2 shows expected contrast")

          -- Escalate L1 -> L2 -> L3 -> L4 static sketch in study mode, L5 refused, zero HTTP!
          find_buf_keymap_cb(card_buf, "n")()
          find_buf_keymap_cb(card_buf, "n")()
          find_buf_keymap_cb(card_buf, "n")()
          local ep = env.ui._get_active_episode()
          A.eq(ep.view_level, 4, tc.alias .. " allows reviewed static L4 sketch in study mode")
          local l4_text = table.concat(env.ui._get_card_lines(), "\n")
          A.truthy(l4_text:find("___", 1, true) ~= nil, tc.alias .. " L4 has meaningful blanks")

          find_buf_keymap_cb(card_buf, "n")()
          A.eq(ep.view_level, 4, tc.alias .. " blocks L5 in study mode")
          A.eq(#ctx.http.http_calls, 0, tc.alias .. " makes zero HTTP/AI calls")
          env.ui.close_card()
        end
      end)

      vim.api.nvim_buf_delete(buf, { force = true })
    end,
  },

  {
    name = "exact_source_and_negative_fixtures_structure_for_all_contrasts",
    fn = function(ctx)
      local A = ctx.assert

      -- 1. Disposal fixture: CA2000 + CA1001 positive & negative + observable DisposeCount assertions.
      local disp_dir = vim.fs.joinpath(ctx.fixtures_dir, "Disposal")
      local disp_tests = assert(read_file(vim.fs.joinpath(disp_dir, "DisposalTests.cs")))
      A.truthy(read_file(vim.fs.joinpath(disp_dir, "Disposal.csproj")):find("xunit", 1, true) ~= nil)
      A.truthy(disp_tests:find("OwnedLocalWithoutUsing_ThrowsOnRowTwo_LeavesWriterUndisposed", 1, true) ~= nil)
      A.truthy(disp_tests:find("OwnedLocalWithUsing_DisposesDeterministicallyOnBothNormalAndThrowingExits", 1, true) ~= nil)
      A.truthy(disp_tests:find("BorrowedWriter_StaysOpenForCallerFooter_ThenDisposesAtCallerScopeExit", 1, true) ~= nil)
      A.truthy(disp_tests:find("FactoryTransferredOwnership_ReturnsOpenWriterOwnedByCaller", 1, true) ~= nil)
      A.truthy(disp_tests:find("ClassicBlockUsing_StyleOnlyCase_AlreadyDisposesOnThrow", 1, true) ~= nil)
      A.truthy(disp_tests:find("OwnedFieldExporter_ContrastBetweenMissingAndImplementedIDisposable", 1, true) ~= nil)
      A.truthy(disp_tests:find("BorrowedFieldExporter_LeavesLifetimeToCallerEvenOnThrow", 1, true) ~= nil)
      A.truthy(disp_tests:find("CustomResultProperty_IsPlainDomainValueNotTaskBlocking", 1, true) ~= nil)

      -- 2. Dispatch fixture: CS0108 + CS0114 positive & negative (override + intentional new).
      local dsp_dir = vim.fs.joinpath(ctx.fixtures_dir, "Dispatch")
      local dsp_tests = assert(read_file(vim.fs.joinpath(dsp_dir, "DispatchTests.cs")))
      A.truthy(read_file(vim.fs.joinpath(dsp_dir, "Dispatch.csproj")):find("xunit", 1, true) ~= nil)
      A.truthy(dsp_tests:find("Cs0108AccidentalHiding_DispatchesByDeclaredVariableType", 1, true) ~= nil)
      A.truthy(dsp_tests:find("Cs0114AccidentalHidingOfVirtual_DispatchesByDeclaredVariableType", 1, true) ~= nil)
      A.truthy(dsp_tests:find("VirtualOverride_BothDeclaredTypesDispatchToDerivedBody", 1, true) ~= nil)
      A.truthy(dsp_tests:find("IntentionalNewHiding_CompilesCleanlyAndStillBindsToDeclaredType", 1, true) ~= nil)

      -- 3. Copying fixture (Shipment): by-value, by-ref, struct with mutable List, equal values vs aliases.
      local ship_dir = vim.fs.joinpath(ctx.fixtures_dir, "Shipment")
      local ship_tests = assert(read_file(vim.fs.joinpath(ship_dir, "ShipmentTests.cs")))
      A.truthy(ship_tests:find("ByValueParameter_BothCallerVariablesSeeIncrementedCount_RebindingIsLocalOnly", 1, true) ~= nil)
      A.truthy(ship_tests:find("ByRefParameter_FirstCallerVariableRebinds_SecondAliasKeepsIncrementedShipment", 1, true) ~= nil)
      A.truthy(ship_tests:find("StructCopyWithMutableList_CopiesReferenceField_NotClonedList", 1, true) ~= nil)
      A.truthy(ship_tests:find("EqualStartingValuesVsTwoAliases_ValueCopyIsIndependentWhileAliasesShareStorage", 1, true) ~= nil)

      -- 4. Bounds fixture: in-range null (NRE) vs index == Length (IndexOutOfRangeException) vs valid loop.
      local bnd_dir = vim.fs.joinpath(ctx.fixtures_dir, "Bounds")
      local bnd_tests = assert(read_file(vim.fs.joinpath(bnd_dir, "BoundsTests.cs")))
      A.truthy(read_file(vim.fs.joinpath(bnd_dir, "Bounds.csproj")):find("xunit", 1, true) ~= nil)
      A.truthy(bnd_tests:find("Assert.Throws<NullReferenceException>", 1, true) ~= nil)
      A.truthy(bnd_tests:find("Assert.Throws<IndexOutOfRangeException>", 1, true) ~= nil)
      A.truthy(bnd_tests:find("ValidInRangeLoop_ComputesExactSumWithoutThrowing", 1, true) ~= nil)
    end,
  },

  {
    name = "dotnet_test_in_each_fixture_verifies_observable_differences",
    fn = function(ctx)
      local dotnet = vim.fn.exepath("dotnet")
      local fixtures = { "Disposal", "Dispatch", "Shipment", "Bounds" }
      if not dotnet or dotnet == "" then
        ctx.pending(
          "dotnet SDK not installed on this host; run `dotnet test` in each of tests/fixtures/{"
            .. table.concat(fixtures, ",")
            .. "} on a .NET 8+ host"
        )
        return
      end

      local pending_restore = {}
      for _, name in ipairs(fixtures) do
        local fix_dir = vim.fs.joinpath(ctx.fixtures_dir, name)
        local res = vim.system({ dotnet, "test", "--no-restore", "--verbosity", "minimal" }, {
          cwd = fix_dir,
          text = true,
        }):wait()
        if res.code ~= 0 then
          local out = tostring(res.stdout or "") .. "\n" .. tostring(res.stderr or "")
          if out:find("NETSDK1004", 1, true) or out:find("project.assets.json", 1, true) then
            table.insert(pending_restore, name)
          else
            error("dotnet test failed in " .. name .. " (exit " .. tostring(res.code) .. "):\n" .. out)
          end
        end
      end

      if #pending_restore > 0 then
        ctx.pending(
          "NuGet packages not restored offline for fixtures: "
            .. table.concat(pending_restore, ", ")
            .. "; run `dotnet test` in each fixture on an online .NET 8+ host"
        )
      end
    end,
  },
}

return M
