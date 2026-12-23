-- tests/run.lua
-- Reproducible, plugin-free, offline test runner for nvim-config (Neovim 0.10.4+).
-- Usage:
--   nvim -l tests/run.lua             -- run all registered suites
--   nvim -l tests/run.lua baseline    -- run one or more named suites
--   nvim -l tests/run.lua --list      -- list registered suites

local function script_path()
  local info = debug.getinfo(1, "S")
  local src = info and info.source or ""
  return src:gsub("^@", "")
end

local function detect_root()
  local abs = vim.fn.fnamemodify(script_path(), ":p")
  local dir = vim.fn.fnamemodify(abs, ":h")
  local root = vim.fn.fnamemodify(dir, ":h")
  root = root:gsub("\\", "/")
  if #root > 1 then
    root = root:gsub("/+$", "")
  end
  return root
end

local ROOT = detect_root()

-- Allow requiring tests/harness.lua and tests/suites/*.lua cleanly.
package.path = ROOT .. "/tests/?.lua;" .. ROOT .. "/tests/?/init.lua;" .. package.path

local harness = require("harness")

-- Ordered suite registry. Add later packets (P02 privacy, P03 no_inference, ...) here.
local SUITES = {
  {
    name = "baseline",
    module = "suites.baseline",
    desc = "P01: rtp, temp storage, deterministic clock, network/bootstrap guard, core requires, 0.10 API floor, study refusal",
  },
  {
    name = "privacy",
    module = "suites.privacy",
    desc = "P02: policy gating, unknown origin denial, canaries, legacy quarantine, sibling/junction/drift, credential & header isolation",
  },
  {
    name = "no_inference",
    module = "suites.no_inference",
    desc = "P03: zero background inference on save, answer, capture, staged review; manual intent picker & TF-IDF preserved; Laya retired",
  },
  {
    name = "profiles",
    module = "suites.profiles",
    desc = "P04: version profile selection, isolated root/lockfile, compat spec graph, no-download fallback, VeryLazy handoff, offline health",
  },
  {
    name = "evidence",
    module = "suites.evidence",
    desc = "P05: opaque episode IDs, immutable first attempts, explicit skips, observed checks, monotone assistance, separate terminal states, historical reads",
  },
  {
    name = "entrypoints",
    module = "suites.entrypoints",
    desc = "P06: close every study escape across AI, mentor, docs, coach; bind before callbacks; mid-stream flips, root switches, reopen, confirmed single-log work escape",
  },
  {
    name = "whisper",
    module = "suites.whisper",
    desc = "P07: quiet bounded save path; no feedback or regex linting; eligible ranges; suppression, cooldown boundaries, two buffers, local dismissals, gj/gk",
  },
  {
    name = "shipment",
    module = "suites.shipment",
    desc = "P08: first predictive card (Shipment); zero title/citation/rubric/variant leak before commitment; mc without LSP/parser/Git; contradicted first prediction stays contradicted; C# fixture",
  },
  {
    name = "test_results",
    module = "suites.test_results",
    desc = "P09: LazyVim test.core extension, single test_coach registration, leaf-only C# filtering (mixed adapters, duplicate parents, same-named tests, partial updates, pass reset), no auto toasts, coreclr & spaced-path CLI fallback",
  },
  {
    name = "catalog",
    module = "suites.catalog",
    desc = "P10: mechanism catalog (disposal, dispatch, copying, bounds contrasts), exact source & negative fixtures for CA2000/CA1001/CS0108/CS0114, rejects unknown URLs, aliased style warnings, custom Result, transferred ownership guesses, intentional hiding, interface advice",
  },
  {
    name = "review",
    module = "suites.review",
    desc = "P11: one reusable window for card/review/ledger/keys, keymaps table & aliases, shared episode with staged L2 logged, CRLF/spaces/Unicode/renames vs git diff --cached, reverse selections, partial staging readonly view, focus restore, stale callbacks, :CoachKeys & single-owner <leader>mc",
  },
  {
    name = "replay",
    module = "suites.replay",
    desc = "P12: crash-safe spool, single durable write path, two writers, 205 events, offline rotation, partial tail, invalid middle row, restart after server commit, short ack, 401, timeout, held uncertain handoffs, v1 receipts, disk failure & unknown sync state, no exit wait",
  },
  {
    name = "bridge",
    module = "suites.bridge",
    desc = "P14: capability negotiation (v1 vs extended), export redaction, two-installation disconnected replay, strict v1 fields, expired snapshot/404/bad cert safety, reconnect retry, legacy ID migration, cached health status with zero blocking probes",
  },
  {
    name = "retrieval",
    module = "suites.retrieval",
    desc = "P16: pre-TF-IDF authorized section filtering (locked highest score never appears), Unicode preservation, no free reveal via mR/stale cache/reopen, explicit L3 single source via ladder, static fallback on missing manifest/books/zero matches/offline, single Coach window, P15 learning sanitization",
  },
  {
    name = "transport",
    module = "suites.transport",
    desc = "P17: fake SSE/JSON servers, forced local model across micro/flash/deep, split frames, cancellation, malformed responses, overlapping requests, token spinner, shared budget race across two processes, disconnected local model, plane mode isolation",
  },
  {
    name = "apply",
    module = "suites.apply",
    desc = "P18: two LSP clients, multibyte ranges, reverse selections, changed line, wiped buffer, multiple/partial fences, cancelled preview; only the unchanged confirmed range changes, once, one undo; scratch test output preserved",
  },
  {
    name = "perf",
    module = "suites.perf",
    desc = "P19: mw delayed-check replaces weekly alias, quiet week insufficient evidence, old assisted prediction next action, cached aggregates for mw/health/lualine, missing provider specific reasons, path portability, precognition default off, cold/warm <5ms budgets",
  },
  {
    name = "routing",
    module = "suites.routing",
    desc = "Model slugs, deterministic automatic tier selection (pick_tier/resolve_tier), loopback local forcing, and caller auto-routing",
  },
}

local function suite_index()
  local idx = {}
  for _, entry in ipairs(SUITES) do
    idx[entry.name] = entry
  end
  return idx
end

local function known_names()
  local names = {}
  for _, entry in ipairs(SUITES) do
    table.insert(names, entry.name)
  end
  return names
end

local function parse_args()
  local args = {}
  if type(arg) == "table" then
    for i = 1, #arg do
      table.insert(args, arg[i])
    end
  end
  return args
end

local function print_usage()
  print("Registered suites:")
  for _, entry in ipairs(SUITES) do
    print(string.format("  %-14s %s", entry.name, entry.desc or ""))
  end
end

local function run_suite(entry, env)
  print(string.format("\n==> suite: %s", entry.name))
  local ok_load, suite = pcall(require, entry.module)
  if not ok_load then
    print(string.format("  FAIL  [load] %s", tostring(suite)))
    return { name = entry.name, passed = 0, failed = 1, pending = 0 }
  end
  if type(suite) ~= "table" or type(suite.tests) ~= "table" then
    print(string.format("  FAIL  [load] suite '%s' must return { tests = { { name, fn }, ... } }", entry.name))
    return { name = entry.name, passed = 0, failed = 1, pending = 0 }
  end

  local counts = { name = entry.name, passed = 0, failed = 0, pending = 0 }

  for _, case in ipairs(suite.tests) do
    local t0 = env.clock.real_hrtime()
    local pending_reason = nil
    local ctx = {
      root = env.root,
      storage = env.storage,
      clock = env.clock,
      http = env.http,
      assert = env.assert,
      wait_until = env.wait_until,
      fixtures_dir = env.fixtures_dir,
      pending = function(reason)
        pending_reason = reason or "not implemented yet"
      end,
    }

    local ok, err = pcall(case.fn, ctx)
    local elapsed_ms = (env.clock.real_hrtime() - t0) / 1e6

    if not ok then
      counts.failed = counts.failed + 1
      print(string.format("  FAIL  %s\n        %s", case.name, tostring(err):gsub("\n", "\n        ")))
    elseif pending_reason then
      counts.pending = counts.pending + 1
      print(string.format("  PEND  %s (%s)", case.name, pending_reason))
    else
      counts.passed = counts.passed + 1
      print(string.format("  PASS  %s (%.2fms)", case.name, elapsed_ms))
    end
  end

  return counts
end

local function main()
  local args = parse_args()

  if #args == 1 and (args[1] == "--list" or args[1] == "-l") then
    print_usage()
    return 0
  end

  local by_name = suite_index()
  local selected = {}

  if #args == 0 then
    selected = SUITES
  else
    local unknown = {}
    for _, name in ipairs(args) do
      local entry = by_name[name]
      if not entry then
        table.insert(unknown, name)
      else
        table.insert(selected, entry)
      end
    end
    if #unknown > 0 then
      io.stderr:write(
        string.format(
          "ERROR: unknown test suite(s): %s\nKnown suites: %s\n",
          table.concat(unknown, ", "),
          table.concat(known_names(), ", ")
        )
      )
      return 1
    end
  end

  local env = harness.create_env(ROOT)
  local ok_run, exit_code = pcall(function()
    local v = vim.version()
    print(string.format("nvim-config test runner | nvim %d.%d.%d | root: %s", v.major, v.minor, v.patch, ROOT))
    print(string.format("temp storage: %s", env.storage.dirs.root))

    local total_passed = 0
    local total_failed = 0
    local total_pending = 0

    for _, entry in ipairs(selected) do
      local counts = run_suite(entry, env)
      total_passed = total_passed + counts.passed
      total_failed = total_failed + counts.failed
      total_pending = total_pending + counts.pending
    end

    print(
      string.format(
        "\nSummary: %d suite(s), %d passed, %d failed, %d pending",
        #selected,
        total_passed,
        total_failed,
        total_pending
      )
    )
    return (total_failed == 0) and 0 or 1
  end)

  env.cleanup()
  io.stdout:flush()
  io.stderr:flush()

  if not ok_run then
    io.stderr:write("ERROR: test runner crashed: " .. tostring(exit_code) .. "\n")
    io.stderr:flush()
    return 1
  end
  return exit_code
end

local code = main()
io.stdout:flush()
io.stderr:flush()
os.exit(code)
