-- coach/test_coach.lua
-- Soft, pcall-guarded Neotest failure coach (PLAN §4 Rank 8):
--   * Zero hard dependency on neotest or nvim-dap being installed
--   * Tolerates adapter result shape differences (neotest-dotnet, xunit, nunit, tunit, mstest, unknown)
--   * Emits an L1/L2 Socratic debugging question on test failure (hypothesis-first, anti-guessing)
--   * On 2nd+ consecutive failure of the same test, offers a DAP drill (<leader>td / <leader>dB) hint
--   * Records metadata-only `test_failure` events in coach.ledger (zero test code/paths)

local M = {}

local ledger = require("coach.ledger")
local ladder = require("coach.ladder")

M.EXCEPTION_QUESTIONS = {
  NullReferenceException = {
    rule_id = "TEST_NRE",
    l1 = "NullReferenceException: before editing code, name the exact reference on the failing line you expect to be non-null and trace where it came from.",
    l2 = "NullReferenceException (repeat): verify which object in the call chain is null instead of guessing — inspect locals at the throw site.",
  },
  IndexOutOfRangeException = {
    rule_id = "TEST_INDEX_BOUNDS",
    l1 = "IndexOutOfRangeException: the CLR JIT bounds check caught an out-of-range index. What are the expected length and index bounds on the failing iteration?",
    l2 = "IndexOutOfRangeException (repeat): inspect the exact array/collection length vs loop counter right before the failing access.",
  },
  ArgumentOutOfRangeException = {
    rule_id = "TEST_ARG_RANGE",
    l1 = "ArgumentOutOfRangeException: which argument boundary or slice offset violated the callee's precondition?",
    l2 = "ArgumentOutOfRangeException (repeat): inspect the argument value and collection count at the call site before changing the loop.",
  },
  InvalidOperationException = {
    rule_id = "TEST_INVALID_OP",
    l1 = "InvalidOperationException: which state invariant was violated (e.g. empty sequence on .First()/.Single(), or mutating a collection during foreach)?",
    l2 = "InvalidOperationException (repeat): verify the receiver's runtime state right before the throwing call.",
  },
  ObjectDisposedException = {
    rule_id = "TEST_DISPOSED",
    l1 = "ObjectDisposedException: an IDisposable resource was already disposed before this access. Where did its `using` block or `Dispose()` run?",
    l2 = "ObjectDisposedException (repeat): trace ownership lifetime of the disposed resource across method boundaries.",
  },
  AggregateException = {
    rule_id = "TEST_AGGREGATE",
    l1 = "AggregateException: a Task faulted (often surfaced by .Result/.Wait() or Task.WhenAll). What is the concrete InnerException type and stack frame?",
    l2 = "AggregateException (repeat): unwrap `.InnerExceptions` in the debugger to see the real root failure.",
  },
  InvalidCastException = {
    rule_id = "TEST_INVALID_CAST",
    l1 = "InvalidCastException: what is the object's actual runtime type (or boxed value type) vs the target cast type?",
    l2 = "InvalidCastException (repeat): inspect `obj.GetType()` in the debugger before changing the cast.",
  },
  AssertionFailure = {
    rule_id = "TEST_ASSERT",
    l1 = "Assertion failed: state the expected value, the actual value, and the single intermediate step where your mental model diverged from execution.",
    l2 = "Assertion failed (repeat): step through the Act phase and verify each intermediate state instead of tweaking the assertion.",
  },
  Unknown = {
    rule_id = "TEST_FAILED",
    l1 = "Test failed: before editing, state one falsifiable hypothesis for why the test failed and verify it against the actual runtime values.",
    l2 = "Test failed (repeat): stop guessing and observe live state in the debugger at the failing step.",
  },
}

local DAP_DRILL_HINT =
  "DAP drill (2nd+ consecutive failure): run <leader>td (Debug Nearest) or set a conditional breakpoint with <leader>dB (Visual Studio: Ctrl+Alt+E first-chance exceptions)."

local state = {
  streaks = {}, -- [test_key] = consecutive_failure_count
  attached = false,
}

--- Classify a CLR exception or assertion failure from raw adapter text.
function M.classify_exception(text)
  if type(text) ~= "string" or text == "" then
    return "Unknown"
  end
  local ordered = {
    "NullReferenceException",
    "IndexOutOfRangeException",
    "ArgumentOutOfRangeException",
    "ObjectDisposedException",
    "InvalidOperationException",
    "AggregateException",
    "InvalidCastException",
  }
  for _, name in ipairs(ordered) do
    if text:find(name, 1, true) then
      return name
    end
  end
  if
    text:find("Assert%.", 1, false)
    or text:find("EqualException", 1, true)
    or text:find("TrueException", 1, true)
    or text:find("FalseException", 1, true)
    or text:find("AssertionException", 1, true)
    or text:find("AssertFailedException", 1, true)
    or text:find("Expected:", 1, true)
  then
    return "AssertionFailure"
  end
  return "Unknown"
end

local function normalize_test_name(raw_id)
  local s = tostring(raw_id or "test")
  -- Strip file paths before :: if neotest pos_id format ("/path/FooTests.cs::Namespace.FooTests::MyTest")
  local tail = s:match("::([^:]+)$") or s:match("[^/\\]+$") or s
  return tail:sub(1, 100)
end

local function extract_error_text(res)
  if type(res) ~= "table" then
    return "test failed"
  end
  local parts = {}
  if type(res.short) == "string" and res.short ~= "" then
    table.insert(parts, res.short)
  end
  if type(res.message) == "string" and res.message ~= "" then
    table.insert(parts, res.message)
  end
  if type(res.error) == "string" and res.error ~= "" then
    table.insert(parts, res.error)
  end
  if type(res.errors) == "table" then
    for _, e in ipairs(res.errors) do
      if type(e) == "table" and type(e.message) == "string" and e.message ~= "" then
        table.insert(parts, e.message)
      elseif type(e) == "string" and e ~= "" then
        table.insert(parts, e)
      end
    end
  end
  if #parts == 0 then
    return "test failed"
  end
  return table.concat(parts, "\n")
end

--- Tolerantly normalize neotest adapter results into { passed = {...}, failed = {...} }.
--- Supports map shape `{ [pos_id] = { status, short, errors, ... } }` and list shape.
function M.extract_failures(results)
  local passed = {}
  local failed = {}
  if type(results) ~= "table" then
    return passed, failed
  end

  for key, val in pairs(results) do
    if type(val) == "table" then
      local status = tostring(val.status or val.outcome or ""):lower()
      local raw_id = val.id or val.name or key
      local test_key = tostring(raw_id)
      if status == "passed" or status == "pass" or status == "ok" then
        table.insert(passed, test_key)
      elseif status == "failed" or status == "fail" or status == "error" then
        local err_text = extract_error_text(val)
        local exc = M.classify_exception(err_text)
        table.insert(failed, {
          key = test_key,
          display_name = normalize_test_name(raw_id),
          exception = exc,
          summary = err_text ~= "" and err_text or "test failed",
        })
      end
    end
  end

  table.sort(failed, function(a, b)
    return a.key < b.key
  end)
  return passed, failed
end

--- Process a neotest results update; returns emitted coaching messages (pure-testable).
function M.handle_results(adapter_id, results, partial, opts)
  opts = opts or {}
  if partial then
    return {}
  end

  local passed, failed = M.extract_failures(results)
  for _, k in ipairs(passed) do
    state.streaks[k] = 0
  end

  local emitted = {}
  if #failed == 0 then
    return emitted
  end

  local project_root = opts.project_root or (vim and vim.fn and vim.fn.getcwd and vim.fn.getcwd()) or nil
  local mode = ladder.get_mode()

  for _, item in ipairs(failed) do
    local streak = (state.streaks[item.key] or 0) + 1
    state.streaks[item.key] = streak

    local spec = M.EXCEPTION_QUESTIONS[item.exception] or M.EXCEPTION_QUESTIONS.Unknown
    local level = (streak >= 2) and 2 or 1
    local question = (level == 2) and spec.l2 or spec.l1
    local dap_hint = (streak >= 2) and DAP_DRILL_HINT or nil

    local msg = string.format(
      "Coach Test [%s · L%d · fail #%d]: %s%s",
      item.display_name,
      level,
      streak,
      question,
      dap_hint and ("\n" .. dap_hint) or ""
    )

    pcall(ledger.record, {
      mode = mode,
      event_type = "test_failure",
      rule_id = spec.rule_id,
      habit_category = "testing",
      level = level,
      max_level_viewed = level,
      failure_streak = streak,
      project_root = project_root,
    })

    table.insert(emitted, {
      test_name = item.display_name,
      exception = item.exception,
      rule_id = spec.rule_id,
      level = level,
      streak = streak,
      question = question,
      dap_hint = dap_hint,
      message = msg,
    })
  end

  -- Emit at most one concise notification per test run (avoid flooding on bulk test failures)
  if opts.silent ~= true and not ladder.is_quiet() and #emitted > 0 then
    local top = emitted[1]
    local suffix = (#emitted > 1) and string.format("\n(+%d more failing test(s))", #emitted - 1) or ""
    vim.notify(top.message .. suffix, vim.log.levels.INFO, { title = "Coach Test" })
  end

  return emitted
end

--- Neotest consumer factory (pass in neotest opts.consumers.coach = require("coach.test_coach").consumer).
--- Safe when neotest or nvim-dap is absent.
function M.consumer(client)
  if type(client) ~= "table" or type(client.listeners) ~= "table" then
    return {}
  end
  state.attached = true
  client.listeners.results = function(adapter_id, results, partial)
    vim.schedule(function()
      pcall(M.handle_results, adapter_id, results, partial)
    end)
  end
  return {}
end

--- Soft-attach check (never forces neotest or nvim-dap to load).
function M.attach()
  if state.attached then
    return true
  end
  if not package.loaded["neotest"] then
    return false
  end
  local ok, nt = pcall(require, "neotest")
  if ok and type(nt) == "table" and type(nt.consumers) == "table" and not nt.consumers.coach then
    nt.consumers.coach = M.consumer
    state.attached = true
    return true
  end
  return false
end

function M.get_streak(test_key)
  return state.streaks[test_key] or 0
end

function M.reset_state_for_tests()
  state.streaks = {}
  state.attached = false
end

return M
