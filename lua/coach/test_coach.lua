-- coach/test_coach.lua
-- Soft, pcall-guarded Neotest failure coach (v4 P09):
--   * Zero hard dependency on neotest or nvim-dap being installed
--   * Processes ONLY final C# leaf test results, scoped by project, adapter, and full local test ID
--   * Ignores partial updates, duplicate/parent container nodes, and non-C# adapters/languages
--   * Resets failure streak and clears available question on pass (scoped to that exact leaf)
--   * Makes at most ONE question available per final run (on 2nd+ failure or recognized exception)
--   * Only explicitly opening an available question records L1 (metadata-only, zero test code/names/paths)
--   * Zero automatic vim.notify toasts, zero auto-advance, zero DAP launches
--   * Consumer registration is idempotent per client (registered once via plugins/csharp.lua)

local M = {}

local ledger = require("coach.ledger")
local ladder = require("coach.ladder")
local policy = require("coach.policy")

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

local PARENT_NODE_TYPES = {
  dir = true,
  directory = true,
  file = true,
  namespace = true,
  suite = true,
  class = true,
  parent = true,
  container = true,
}

local NON_CS_EXTENSIONS = {
  ".py",
  ".js",
  ".jsx",
  ".ts",
  ".tsx",
  ".go",
  ".rs",
  ".lua",
  ".rb",
  ".java",
  ".kt",
  ".c",
  ".cpp",
  ".cc",
  ".h",
  ".hpp",
}

local state = {
  streaks = {}, -- [scope_key] = consecutive_failure_count
  available = {}, -- [scope_key] = pending question metadata (not yet opened/logged)
  last_available_key = nil,
  attached = false,
  attached_clients = setmetatable({}, { __mode = "k" }),
  register_count = 0,
}

local function normalize_project(root)
  local s = tostring(root or "")
  if s == "" then
    s = (vim and vim.fn and vim.fn.getcwd and vim.fn.getcwd()) or ""
  end
  s = s:gsub("\\", "/")
  if #s > 1 then
    s = s:gsub("/+$", "")
  end
  if vim and vim.fn and vim.fn.has and vim.fn.has("win32") == 1 then
    s = s:lower()
  end
  return s
end

local function normalize_adapter(adapter_id)
  return tostring(adapter_id or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
end

--- Build the in-memory scoped test identity key (never persisted to disk/ledger).
function M.make_scope_key(project_root, adapter_id, full_local_id)
  return normalize_project(project_root) .. "\0" .. normalize_adapter(adapter_id) .. "\0" .. tostring(full_local_id or "")
end

--- Return true only for C# / .NET test adapters (or `.cs` entries when adapter_id is omitted).
function M.is_csharp_adapter(adapter_id, raw_id)
  local norm = normalize_adapter(adapter_id)
  if norm ~= "" then
    if norm:find("neotest%-dotnet") or norm:find("dotnet") or norm:find("csharp") then
      return true
    end
    if norm == "xunit" or norm == "nunit" or norm == "tunit" or norm == "mstest" then
      return true
    end
    return false
  end

  local id_lower = tostring(raw_id or ""):lower()
  if id_lower:find("%.cs::", 1, false) or id_lower:find("%.cs$", 1, false) then
    return true
  end
  for _, ext in ipairs(NON_CS_EXTENSIONS) do
    if id_lower:find(ext .. "::", 1, true) or id_lower:sub(-#ext) == ext then
      return false
    end
  end
  return false
end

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

local function is_parent_prefix(candidate, other)
  if type(candidate) ~= "string" or type(other) ~= "string" then
    return false
  end
  if #other <= #candidate then
    return false
  end
  if other:sub(1, #candidate) ~= candidate then
    return false
  end
  local rest = other:sub(#candidate + 1)
  if rest:sub(1, 2) == "::" then
    return true
  end
  local ch = rest:sub(1, 1)
  return ch == "/" or ch == "\\" or ch == "." or ch == "("
end

local function is_bare_container_id(raw_id)
  local s = tostring(raw_id or "")
  if s == "" then
    return true
  end
  local tail = s:sub(-1)
  if tail == "/" or tail == "\\" then
    return true
  end
  local lower = s:lower()
  if not lower:find("::", 1, true) then
    if lower:sub(-3) == ".cs" or lower:sub(-7) == ".csproj" or lower:sub(-4) == ".sln" then
      return true
    end
  end
  return false
end

local function lookup_node_type(raw_id, val, opts)
  if type(val) == "table" then
    local t = val.type or val.node_type
    if type(t) == "string" and t ~= "" then
      return t:lower()
    end
  end
  if opts and type(opts.positions) == "table" then
    local p = opts.positions[raw_id]
    if type(p) == "table" then
      local t = p.type or (type(p.data) == "table" and p.data.type)
      if type(t) == "string" and t ~= "" then
        return t:lower()
      end
    end
  end
  if opts and type(opts.client) == "table" and type(opts.client.get_position) == "function" then
    local ok, pos = pcall(opts.client.get_position, opts.client, raw_id)
    if ok and type(pos) == "table" and type(pos.data) == "function" then
      local ok_d, data = pcall(pos.data, pos)
      if ok_d and type(data) == "table" and type(data.type) == "string" then
        return data.type:lower()
      end
    end
  end
  return nil
end

--- Collect normalized `(raw_id, val)` entries from map-shaped or list-shaped results.
local function collect_entries(results)
  local entries = {}
  local all_ids = {}
  local id_seen = {}

  local function add_id(id)
    if type(id) == "string" and id ~= "" and not id_seen[id] then
      id_seen[id] = true
      table.insert(all_ids, id)
    end
  end

  for key, val in pairs(results) do
    if type(val) == "table" then
      local raw_id = tostring(val.id or val.name or key)
      add_id(raw_id)
      table.insert(entries, {
        raw_id = raw_id,
        val = val,
      })
    end
  end

  table.sort(all_ids)
  return entries, all_ids
end

--- Normalize neotest adapter results into leaf-only `{ passed = {...}, failed = {...} }`.
--- Filters out non-C# entries, parent/file/dir/namespace/class/theory-container nodes,
--- and deduplicates identical leaf identities within the batch.
function M.extract_failures(results, opts)
  opts = opts or {}
  local passed = {}
  local failed = {}
  if type(results) ~= "table" then
    return passed, failed
  end

  local adapter_id = opts.adapter_id
  local entries, all_ids = collect_entries(results)

  if type(opts.positions) == "table" then
    for pos_id, _ in pairs(opts.positions) do
      if type(pos_id) == "string" and pos_id ~= "" then
        local exists = false
        for _, id in ipairs(all_ids) do
          if id == pos_id then
            exists = true
            break
          end
        end
        if not exists then
          table.insert(all_ids, pos_id)
        end
      end
    end
  end

  local function is_parent_node(raw_id, val)
    local node_type = lookup_node_type(raw_id, val, opts)
    if node_type and PARENT_NODE_TYPES[node_type] then
      return true
    end
    if type(val) == "table" and type(val.children) == "table" and next(val.children) ~= nil then
      return true
    end
    if node_type ~= "test" and is_bare_container_id(raw_id) then
      return true
    end
    for _, other in ipairs(all_ids) do
      if is_parent_prefix(raw_id, other) then
        return true
      end
    end
    return false
  end

  local leaf_by_id = {}
  local status_rank = { failed = 3, error = 3, fail = 3, passed = 2, pass = 2, ok = 2 }

  for _, entry in ipairs(entries) do
    local raw_id = entry.raw_id
    local val = entry.val

    if M.is_csharp_adapter(adapter_id, raw_id) and not is_parent_node(raw_id, val) then
      local status = tostring(val.status or val.outcome or ""):lower()
      local rank = status_rank[status]
      if rank then
        local prev = leaf_by_id[raw_id]
        if not prev or rank > prev.rank then
          leaf_by_id[raw_id] = {
            raw_id = raw_id,
            val = val,
            status = status,
            rank = rank,
          }
        end
      end
    end
  end

  for raw_id, leaf in pairs(leaf_by_id) do
    if leaf.status == "passed" or leaf.status == "pass" or leaf.status == "ok" then
      table.insert(passed, raw_id)
    else
      local err_text = extract_error_text(leaf.val)
      local exc = M.classify_exception(err_text)
      table.insert(failed, {
        key = raw_id,
        display_name = normalize_test_name(raw_id),
        exception = exc,
        recognized = (exc ~= "Unknown"),
        summary = err_text ~= "" and err_text or "test failed",
      })
    end
  end

  table.sort(passed)
  table.sort(failed, function(a, b)
    return a.key < b.key
  end)
  return passed, failed
end

--- Process a neotest results update.
---   * Ignores partial updates and non-C# adapters completely.
---   * Ignores parent/container duplicates and scopes leaves by (project, adapter, full local id).
---   * Resets streak and clears available question on pass.
---   * Makes at most ONE question available per final run (2nd+ failure or recognized exception).
---   * NEVER calls vim.notify, NEVER auto-records L1, NEVER auto-advances, NEVER launches DAP.
--- Returns `{ candidate }` (at most 1 item) when a question becomes available, else `{}`.
function M.handle_results(adapter_id, results, partial, opts)
  opts = opts or {}
  if partial then
    return {}
  end
  if type(results) ~= "table" or next(results) == nil then
    return {}
  end
  if type(adapter_id) == "string" and adapter_id ~= "" and not M.is_csharp_adapter(adapter_id) then
    return {}
  end

  local project_root = opts.project_root or (vim and vim.fn and vim.fn.getcwd and vim.fn.getcwd()) or ""
  local passed, failed = M.extract_failures(results, {
    adapter_id = adapter_id,
    positions = opts.positions,
    client = opts.client,
  })

  for _, raw_id in ipairs(passed) do
    local scope_key = M.make_scope_key(project_root, adapter_id, raw_id)
    state.streaks[scope_key] = 0
    state.available[scope_key] = nil
    if state.last_available_key == scope_key then
      state.last_available_key = nil
    end
  end

  if #failed == 0 then
    return {}
  end

  local eligible = {}
  for _, item in ipairs(failed) do
    local scope_key = M.make_scope_key(project_root, adapter_id, item.key)
    local streak = (state.streaks[scope_key] or 0) + 1
    state.streaks[scope_key] = streak

    -- A second failure OR a recognized exception makes a question available.
    if streak >= 2 or item.recognized then
      local spec = M.EXCEPTION_QUESTIONS[item.exception] or M.EXCEPTION_QUESTIONS.Unknown
      local candidate = {
        scope_key = scope_key,
        adapter_id = normalize_adapter(adapter_id),
        project_root = project_root,
        test_name = item.display_name,
        exception = item.exception,
        recognized = item.recognized,
        rule_id = spec.rule_id,
        streak = streak,
        question_available = true,
        level_recorded = 0, -- L1 is recorded ONLY on explicit open_available()
        opened = false,
      }
      state.available[scope_key] = candidate
      table.insert(eligible, candidate)
    end
  end

  if #eligible == 0 then
    return {}
  end

  -- Pick at most ONE final C# leaf candidate per run:
  -- highest failure streak, then recognized exception, then stable scope_key order.
  table.sort(eligible, function(a, b)
    if a.streak ~= b.streak then
      return a.streak > b.streak
    end
    if a.recognized ~= b.recognized then
      return a.recognized and not b.recognized
    end
    return a.scope_key < b.scope_key
  end)

  local top = eligible[1]
  state.last_available_key = top.scope_key
  return { top }
end

--- Peek at an available test question without recording L1 or modifying state.
function M.get_available(scope_key)
  local key = scope_key or state.last_available_key
  if not key then
    return nil
  end
  local item = state.available[key]
  if not item then
    return nil
  end
  return vim.deepcopy(item)
end

--- Explicitly open an available test question.
--- THIS is the only place L1 is recorded (metadata-only: zero test names, paths, or error prose).
function M.open_available(scope_key, opts)
  opts = opts or {}
  local key = scope_key or state.last_available_key
  if not key then
    return nil, "no_available_question"
  end
  local item = state.available[key]
  if not item then
    return nil, "no_available_question"
  end

  local spec = M.EXCEPTION_QUESTIONS[item.exception] or M.EXCEPTION_QUESTIONS.Unknown
  local mode = opts.mode or ladder.get_mode()

  if not item.opened then
    item.opened = true
    item.level_recorded = 1
    local ledger_rule_id = policy.is_valid_rule_id(spec.rule_id) and spec.rule_id or "TEST_FAILURE"
    pcall(ledger.record, {
      mode = mode,
      event_type = "test_failure",
      rule_id = ledger_rule_id,
      habit_category = "testing",
      level = 1,
      max_level_viewed = 1,
      failure_streak = item.streak,
      project_root = item.project_root,
    })
  end

  return {
    scope_key = item.scope_key,
    rule_id = spec.rule_id,
    exception = item.exception,
    streak = item.streak,
    level = 1,
    question = spec.l1,
    opened = true,
  }, nil
end

--- Neotest consumer factory (registered once in plugins/csharp.lua via opts.consumers.coach).
--- Idempotent per client; safe when neotest or nvim-dap is absent.
function M.consumer(client)
  if type(client) ~= "table" or type(client.listeners) ~= "table" then
    return {}
  end
  if state.attached_clients[client] then
    return {}
  end
  state.attached_clients[client] = true
  state.attached = true
  state.register_count = state.register_count + 1

  client.listeners.results = function(adapter_id, results, partial)
    vim.schedule(function()
      pcall(M.handle_results, adapter_id, results, partial, { client = client })
    end)
  end
  return {}
end

--- Soft-attach check (never forces neotest or nvim-dap to load; never overwrites an existing consumer).
function M.attach()
  if state.attached then
    return true
  end
  if not package.loaded["neotest"] then
    return false
  end
  local ok, nt = pcall(require, "neotest")
  if ok and type(nt) == "table" and type(nt.consumers) == "table" then
    if nt.consumers.coach then
      state.attached = true
      return true
    end
    nt.consumers.coach = M.consumer
    state.attached = true
    return true
  end
  return false
end

--- Return failure streak for a scoped `(project_root, adapter_id, full_local_id)` tuple
--- or a pre-built `scope_key`.
function M.get_streak(project_root_or_key, adapter_id, full_local_id)
  if adapter_id ~= nil or full_local_id ~= nil then
    local key = M.make_scope_key(project_root_or_key, adapter_id, full_local_id)
    return state.streaks[key] or 0
  end
  return state.streaks[project_root_or_key] or 0
end

function M.get_register_count()
  return state.register_count
end

function M.reset_state_for_tests()
  state.streaks = {}
  state.available = {}
  state.last_available_key = nil
  state.attached = false
  state.attached_clients = setmetatable({}, { __mode = "k" })
  state.register_count = 0
end

return M
