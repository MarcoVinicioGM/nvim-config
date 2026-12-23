-- coach/capture.lua
-- "Concept I Just Met" capture (<leader>mk and [k] in Socratic float, PLAN §4 Rank 4):
--   * Extracts symbol under cursor (or visual selection)
--   * Queries LSP hover & definition via vim.lsp.buf_request_all (handles LocationLink, Location, Location[])
--   * Maps symbol to CURRICULUM.md Book/Chapter via static table
--   * Enforces spoiler guard (never reveals unchecked chapter content)
--   * Appends to local stdpath("data")/coach/concept_inbox.jsonl + records concept_captured in ledger
--   * Notifies cleanly WITHOUT opening a floating window

local M = {}

local ledger = require("coach.ledger")
local ladder = require("coach.ladder")
local policy = require("coach.policy")
local ui_helpers = require("utils.ui-helpers")

local LSP_TIMEOUT_MS = 800

local state = {
  inbox_path_override = nil,
}

-- Static symbol/keyword -> CURRICULUM.md (Book 1: C# 12 in a Nutshell) chapter mapping.
-- Strictly chapter coordinates + short label (never textbook prose or locked-chapter spoilers).
M.CURRICULUM_MAP = {
  -- Ch 1: Introducing C# and .NET
  clr = { book = 1, chapter = 1, label = "Introducing C# and .NET" },
  bcl = { book = 1, chapter = 1, label = "Introducing C# and .NET" },
  jit = { book = 1, chapter = 1, label = "Introducing C# and .NET" },
  cts = { book = 1, chapter = 1, label = "Introducing C# and .NET" },
  cls = { book = 1, chapter = 1, label = "Introducing C# and .NET" },

  -- Ch 2: C# Language Basics
  array = { book = 1, chapter = 2, label = "C# Language Basics" },
  ref = { book = 1, chapter = 2, label = "C# Language Basics" },
  out = { book = 1, chapter = 2, label = "C# Language Basics" },
  params = { book = 1, chapter = 2, label = "C# Language Basics" },
  checked = { book = 1, chapter = 2, label = "C# Language Basics" },
  unchecked = { book = 1, chapter = 2, label = "C# Language Basics" },
  decimal = { book = 1, chapter = 2, label = "C# Language Basics" },
  nint = { book = 1, chapter = 2, label = "C# Language Basics" },
  nuint = { book = 1, chapter = 2, label = "C# Language Basics" },

  -- Ch 3: Creating Types in C#
  struct = { book = 1, chapter = 3, label = "Creating Types in C#" },
  readonly = { book = 1, chapter = 3, label = "Creating Types in C#" },
  virtual = { book = 1, chapter = 3, label = "Creating Types in C#" },
  override = { book = 1, chapter = 3, label = "Creating Types in C#" },
  sealed = { book = 1, chapter = 3, label = "Creating Types in C#" },
  abstract = { book = 1, chapter = 3, label = "Creating Types in C#" },
  interface = { book = 1, chapter = 3, label = "Creating Types in C#" },
  enum = { book = 1, chapter = 3, label = "Creating Types in C#" },
  object = { book = 1, chapter = 3, label = "Creating Types in C#" },
  init = { book = 1, chapter = 3, label = "Creating Types in C#" },
  required = { book = 1, chapter = 3, label = "Creating Types in C#" },

  -- Ch 4: Advanced C#
  delegate = { book = 1, chapter = 4, label = "Advanced C#" },
  event = { book = 1, chapter = 4, label = "Advanced C#" },
  action = { book = 1, chapter = 4, label = "Advanced C#" },
  func = { book = 1, chapter = 4, label = "Advanced C#" },
  predicate = { book = 1, chapter = 4, label = "Advanced C#" },
  yield = { book = 1, chapter = 4, label = "Advanced C#" },
  record = { book = 1, chapter = 4, label = "Advanced C#" },
  nullable = { book = 1, chapter = 4, label = "Advanced C#" },
  tuple = { book = 1, chapter = 4, label = "Advanced C#" },
  valuetuple = { book = 1, chapter = 4, label = "Advanced C#" },
  exception = { book = 1, chapter = 4, label = "Advanced C#" },
  argumentnullexception = { book = 1, chapter = 4, label = "Advanced C#" },

  -- Ch 6: .NET Fundamentals
  stringcomparison = { book = 1, chapter = 6, label = ".NET Fundamentals" },
  stringbuilder = { book = 1, chapter = 6, label = ".NET Fundamentals" },
  formattablestring = { book = 1, chapter = 6, label = ".NET Fundamentals" },
  datetime = { book = 1, chapter = 6, label = ".NET Fundamentals" },
  datetimeoffset = { book = 1, chapter = 6, label = ".NET Fundamentals" },
  timespan = { book = 1, chapter = 6, label = ".NET Fundamentals" },
  guid = { book = 1, chapter = 6, label = ".NET Fundamentals" },
  icomparable = { book = 1, chapter = 6, label = ".NET Fundamentals" },
  iequatable = { book = 1, chapter = 6, label = ".NET Fundamentals" },
  cultureinfo = { book = 1, chapter = 6, label = ".NET Fundamentals" },

  -- Ch 7: Collections
  list = { book = 1, chapter = 7, label = "Collections" },
  dictionary = { book = 1, chapter = 7, label = "Collections" },
  hashset = { book = 1, chapter = 7, label = "Collections" },
  queue = { book = 1, chapter = 7, label = "Collections" },
  stack = { book = 1, chapter = 7, label = "Collections" },
  icollection = { book = 1, chapter = 7, label = "Collections" },
  ilist = { book = 1, chapter = 7, label = "Collections" },
  ireadonlylist = { book = 1, chapter = 7, label = "Collections" },
  ireadonlydictionary = { book = 1, chapter = 7, label = "Collections" },
  immutablearray = { book = 1, chapter = 7, label = "Collections" },
  immutablelist = { book = 1, chapter = 7, label = "Collections" },
  frozendictionary = { book = 1, chapter = 7, label = "Collections" },
  frozenset = { book = 1, chapter = 7, label = "Collections" },

  -- Ch 8 & 9: LINQ
  ienumerable = { book = 1, chapter = 8, label = "LINQ Queries" },
  ienumerator = { book = 1, chapter = 8, label = "LINQ Queries" },
  iqueryable = { book = 1, chapter = 8, label = "LINQ Queries" },
  enumerable = { book = 1, chapter = 8, label = "LINQ Queries" },
  select = { book = 1, chapter = 9, label = "LINQ Operators" },
  selectmany = { book = 1, chapter = 9, label = "LINQ Operators" },
  groupby = { book = 1, chapter = 9, label = "LINQ Operators" },
  aggregate = { book = 1, chapter = 9, label = "LINQ Operators" },

  -- Ch 10 & 11: XML / JSON
  xdocument = { book = 1, chapter = 10, label = "LINQ to XML" },
  xelement = { book = 1, chapter = 10, label = "LINQ to XML" },
  jsonserializer = { book = 1, chapter = 11, label = "XML and JSON Technologies" },
  jsondocument = { book = 1, chapter = 11, label = "XML and JSON Technologies" },
  utf8jsonreader = { book = 1, chapter = 11, label = "XML and JSON Technologies" },
  utf8jsonwriter = { book = 1, chapter = 11, label = "XML and JSON Technologies" },
  xmlreader = { book = 1, chapter = 11, label = "XML and JSON Technologies" },

  -- Ch 12: Disposal and Garbage Collection
  idisposable = { book = 1, chapter = 12, label = "Disposal and Garbage Collection" },
  iasyncdisposable = { book = 1, chapter = 12, label = "Disposal and Garbage Collection" },
  using = { book = 1, chapter = 12, label = "Disposal and Garbage Collection" },
  gc = { book = 1, chapter = 12, label = "Disposal and Garbage Collection" },
  weakreference = { book = 1, chapter = 12, label = "Disposal and Garbage Collection" },
  safehandle = { book = 1, chapter = 12, label = "Disposal and Garbage Collection" },

  -- Ch 13: Diagnostics
  stopwatch = { book = 1, chapter = 13, label = "Diagnostics" },
  stacktrace = { book = 1, chapter = 13, label = "Diagnostics" },
  debug = { book = 1, chapter = 13, label = "Diagnostics" },
  trace = { book = 1, chapter = 13, label = "Diagnostics" },
  process = { book = 1, chapter = 13, label = "Diagnostics" },

  -- Ch 14: Concurrency and Asynchrony
  async = { book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  await = { book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  task = { book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  valuetask = { book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  taskcompletionsource = { book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  cancellationtoken = { book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  cancellationtokensource = { book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  iasyncenumerable = { book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  synchronizationcontext = { book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  configureawait = { book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  thread = { book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  threadpool = { book = 1, chapter = 14, label = "Concurrency and Asynchrony" },

  -- Ch 15: Streams and I/O
  stream = { book = 1, chapter = 15, label = "Streams and I/O" },
  filestream = { book = 1, chapter = 15, label = "Streams and I/O" },
  memorystream = { book = 1, chapter = 15, label = "Streams and I/O" },
  streamreader = { book = 1, chapter = 15, label = "Streams and I/O" },
  streamwriter = { book = 1, chapter = 15, label = "Streams and I/O" },
  binaryreader = { book = 1, chapter = 15, label = "Streams and I/O" },
  gzipstream = { book = 1, chapter = 15, label = "Streams and I/O" },
  memorymappedfile = { book = 1, chapter = 15, label = "Streams and I/O" },

  -- Ch 16: Networking
  httpclient = { book = 1, chapter = 16, label = "Networking" },
  httpmessagehandler = { book = 1, chapter = 16, label = "Networking" },
  httpresponsemessage = { book = 1, chapter = 16, label = "Networking" },
  socket = { book = 1, chapter = 16, label = "Networking" },
  tcpclient = { book = 1, chapter = 16, label = "Networking" },
  uri = { book = 1, chapter = 16, label = "Networking" },

  -- Ch 17 & 18: Assemblies & Reflection
  assembly = { book = 1, chapter = 17, label = "Assemblies" },
  assemblyloadcontext = { book = 1, chapter = 17, label = "Assemblies" },
  type = { book = 1, chapter = 18, label = "Reflection and Metadata" },
  methodinfo = { book = 1, chapter = 18, label = "Reflection and Metadata" },
  propertyinfo = { book = 1, chapter = 18, label = "Reflection and Metadata" },
  attribute = { book = 1, chapter = 18, label = "Reflection and Metadata" },
  expression = { book = 1, chapter = 18, label = "Reflection and Metadata" },

  -- Ch 19 & 20: Dynamic & Cryptography
  dynamic = { book = 1, chapter = 19, label = "Dynamic Programming" },
  expandoobject = { book = 1, chapter = 19, label = "Dynamic Programming" },
  sha256 = { book = 1, chapter = 20, label = "Cryptography" },
  aes = { book = 1, chapter = 20, label = "Cryptography" },
  rsa = { book = 1, chapter = 20, label = "Cryptography" },

  -- Ch 21 & 22: Advanced Threading & Parallel
  lock = { book = 1, chapter = 21, label = "Advanced Threading" },
  monitor = { book = 1, chapter = 21, label = "Advanced Threading" },
  semaphoreslim = { book = 1, chapter = 21, label = "Advanced Threading" },
  mutex = { book = 1, chapter = 21, label = "Advanced Threading" },
  readerwriterlockslim = { book = 1, chapter = 21, label = "Advanced Threading" },
  interlocked = { book = 1, chapter = 21, label = "Advanced Threading" },
  volatile = { book = 1, chapter = 21, label = "Advanced Threading" },
  eventwaithandle = { book = 1, chapter = 21, label = "Advanced Threading" },
  barrier = { book = 1, chapter = 21, label = "Advanced Threading" },
  lazy = { book = 1, chapter = 21, label = "Advanced Threading" },
  asynclocal = { book = 1, chapter = 21, label = "Advanced Threading" },
  parallel = { book = 1, chapter = 22, label = "Parallel Programming" },
  plinq = { book = 1, chapter = 22, label = "Parallel Programming" },
  aggregateexception = { book = 1, chapter = 22, label = "Parallel Programming" },
  concurrentdictionary = { book = 1, chapter = 22, label = "Parallel Programming" },
  concurrentqueue = { book = 1, chapter = 22, label = "Parallel Programming" },
  blockingcollection = { book = 1, chapter = 22, label = "Parallel Programming" },
  channel = { book = 1, chapter = 22, label = "Parallel Programming" },

  -- Ch 23: Span<T> and Memory<T>
  span = { book = 1, chapter = 23, label = "Span<T> and Memory<T>" },
  readonlyspan = { book = 1, chapter = 23, label = "Span<T> and Memory<T>" },
  memory = { book = 1, chapter = 23, label = "Span<T> and Memory<T>" },
  readonlymemory = { book = 1, chapter = 23, label = "Span<T> and Memory<T>" },
  stackalloc = { book = 1, chapter = 23, label = "Span<T> and Memory<T>" },
  arraypool = { book = 1, chapter = 23, label = "Span<T> and Memory<T>" },

  -- Ch 24 & 25: Interop & Regex
  dllimport = { book = 1, chapter = 24, label = "Native and COM Interoperability" },
  libraryimport = { book = 1, chapter = 24, label = "Native and COM Interoperability" },
  marshal = { book = 1, chapter = 24, label = "Native and COM Interoperability" },
  structlayout = { book = 1, chapter = 24, label = "Native and COM Interoperability" },
  regex = { book = 1, chapter = 25, label = "Regular Expressions" },
}

local function join_path(...)
  if vim and vim.fs and vim.fs.joinpath then
    return vim.fs.joinpath(...)
  end
  return table.concat({ ... }, "/")
end

function M.get_inbox_path()
  if state.inbox_path_override then
    return state.inbox_path_override
  end
  return join_path(ledger.get_dir(), "concept_inbox.jsonl")
end

function M.set_inbox_path(path)
  state.inbox_path_override = path
end

local function json_encode(tbl)
  if vim and vim.json and vim.json.encode then
    return pcall(vim.json.encode, tbl)
  end
  return pcall(vim.fn.json_encode, tbl)
end

local function json_decode(str)
  if vim and vim.json and vim.json.decode then
    return pcall(vim.json.decode, str)
  end
  return pcall(vim.fn.json_decode, str)
end

-- ==================== CURRICULUM LOOKUP & SPOILER GUARD ====================

local function normalize_symbol_key(sym)
  if type(sym) ~= "string" then
    return ""
  end
  local s = vim.trim(sym)
  -- Strip generic parameters (`Span<T>` -> `Span`), nullable `?`, trailing parens
  s = s:gsub("<.*$", ""):gsub("%?$", ""):gsub("%(.*$", "")
  -- Take last segment of qualified names (`System.Buffers.ArrayPool` -> `ArrayPool`)
  s = s:match("([%w_]+)$") or s
  return s:lower()
end

function M.lookup_curriculum(symbol, hover_sig)
  local key = normalize_symbol_key(symbol)
  if key ~= "" and M.CURRICULUM_MAP[key] then
    local entry = M.CURRICULUM_MAP[key]
    return { book = entry.book, chapter = entry.chapter, label = entry.label }
  end
  if type(hover_sig) == "string" and hover_sig ~= "" then
    for word in hover_sig:gmatch("[%w_]+") do
      local lw = word:lower()
      if M.CURRICULUM_MAP[lw] then
        local entry = M.CURRICULUM_MAP[lw]
        return { book = entry.book, chapter = entry.chapter, label = entry.label }
      end
    end
  end
  return nil
end

--- Load unlocked chapters from tutor-snapshot.json (Phase 4 cache) or local CURRICULUM.md.
--- Default when neither exists: ONLY Book 1 Chapter 1 is active/unlocked (strict spoiler guard).
local function load_unlocked_chapters(project_root)
  -- 1. Check tutor-snapshot.json in stdpath("data")/coach/ first (Phase 4 bridge path),
  --    then fall back to stdpath("cache")/coach/ for backwards compatibility.
  local candidates = {}
  local loaded_bridge = package.loaded["coach.bridge"]
  if type(loaded_bridge) == "table" and loaded_bridge.get_snapshot_path then
    table.insert(candidates, loaded_bridge.get_snapshot_path())
  end
  table.insert(candidates, join_path(ledger.get_dir(), "tutor-snapshot.json"))
  local cache_base = (vim and vim.fn and vim.fn.stdpath and vim.fn.stdpath("cache")) or nil
  if cache_base then
    table.insert(candidates, join_path(cache_base, "coach", "tutor-snapshot.json"))
  end

  for _, snap_path in ipairs(candidates) do
    local f = io.open(snap_path, "r")
    if f then
      local content = f:read("*a")
      f:close()
      local ok, data = json_decode(content)
      if ok and type(data) == "table" and data.curriculum and type(data.curriculum.unlocked) == "table" then
        local set = {}
        for _, item in ipairs(data.curriculum.unlocked) do
          if item.book and item.chapter then
            set[tostring(item.book) .. ":" .. tostring(item.chapter)] = true
          end
        end
        if data.curriculum.active and data.curriculum.active.book and data.curriculum.active.chapter then
          set[tostring(data.curriculum.active.book) .. ":" .. tostring(data.curriculum.active.chapter)] = true
        end
        return set
      end
    end
  end

  -- 2. Check CURRICULUM.md in workspace root if present (checked `[x]` or `[IN PROGRESS]`)
  if project_root and project_root ~= "" then
    local cur_path = join_path(project_root, "CURRICULUM.md")
    local f = io.open(cur_path, "r")
    if f then
      local set = {}
      local cur_book = nil
      for line in f:lines() do
        local b = line:match("^##%s+Book%s+(%d+)")
        if b then
          cur_book = tonumber(b)
        elseif cur_book then
          local checked, ch = line:match("^%-%s*%[([xX ])%]%s*Chapter%s+(%d+)")
          if ch and (checked:lower() == "x" or line:find("%[IN PROGRESS%]")) then
            set[tostring(cur_book) .. ":" .. tostring(tonumber(ch))] = true
          end
        end
      end
      f:close()
      return set
    end
  end

  -- 3. Conservative default: only Book 1 Chapter 1 is unlocked (SOUL.md spoiler guard)
  return { ["1:1"] = true }
end

function M.is_chapter_unlocked(curriculum_ref, project_root)
  if type(curriculum_ref) ~= "table" or not curriculum_ref.book or not curriculum_ref.chapter then
    return false
  end
  local unlocked = load_unlocked_chapters(project_root)
  local key = tostring(curriculum_ref.book) .. ":" .. tostring(curriculum_ref.chapter)
  return unlocked[key] == true
end

-- ==================== LSP HOVER & DEFINITION PARSING ====================

--- Extract a compact 1-line signature from vim.lsp.buf_request_all hover results.
function M.extract_hover_signature(results)
  if type(results) ~= "table" then
    return nil
  end
  for _, res in pairs(results) do
    local contents = res and res.result and res.result.contents
    if contents then
      local raw = ""
      if type(contents) == "string" then
        raw = contents
      elseif type(contents) == "table" then
        if type(contents.value) == "string" then
          raw = contents.value
        else
          local parts = {}
          for _, item in ipairs(contents) do
            if type(item) == "string" then
              table.insert(parts, item)
            elseif type(item) == "table" and type(item.value) == "string" then
              table.insert(parts, item.value)
            end
          end
          raw = table.concat(parts, "\n")
        end
      end
      -- Extract first non-fence, non-empty line (signature only, never multi-line code dump)
      for line in (raw .. "\n"):gmatch("(.-)\n") do
        local t = vim.trim(line)
        if t ~= "" and not t:match("^```") then
          return t:sub(1, 140)
        end
      end
    end
  end
  return nil
end

--- Extract normalized definition metadata from vim.lsp.buf_request_all definition results.
--- Handles LocationLink (targetUri / targetSelectionRange / targetRange), single Location, and Location[].
function M.extract_definition_info(results)
  if type(results) ~= "table" then
    return nil
  end
  for _, res in pairs(results) do
    local loc = res and res.result
    if type(loc) == "table" then
      -- Location[] or LocationLink[]
      if loc[1] ~= nil then
        loc = loc[1]
      end
      if type(loc) == "table" then
        local uri = loc.targetUri or loc.uri
        local range = loc.targetSelectionRange or loc.targetRange or loc.range
        if type(uri) == "string" and uri ~= "" then
          local is_metadata = uri:lower():find("metadata", 1, true) ~= nil
            or uri:lower():find("decompiled", 1, true) ~= nil
          local lnum = range and range.start and range.start.line or nil
          return {
            kind = loc.targetUri and "LocationLink" or "Location",
            has_definition = true,
            external_metadata = is_metadata,
            line = lnum,
          }
        end
      end
    end
  end
  return nil
end

-- ==================== INBOX PERSISTENCE (VIA COACH.LEDGER / COACH.SPOOL) ====================

local function dirname(path)
  return (type(path) == "string" and (path:match("^(.*)[/\\][^/\\]+$") or ".")) or "."
end

local function append_inbox(entry)
  local inbox_path = M.get_inbox_path()
  local ok_sp, err, clean = ledger.record_concept(entry, {
    data_dir = dirname(inbox_path),
    mirror_path = inbox_path,
  })
  return ok_sp, err, clean
end

function M.inbox_count()
  local ok_sp, spool = pcall(require, "coach.spool")
  if ok_sp and spool.status then
    local st = spool.status(dirname(M.get_inbox_path()), "concepts")
    if (st.pending_count or 0) > 0 then
      return st.pending_count
    end
  end
  local f = io.open(M.get_inbox_path(), "r")
  if not f then
    return 0
  end
  local n = 0
  for line in f:lines() do
    if line ~= "" then
      n = n + 1
    end
  end
  f:close()
  return n
end

-- ==================== PUBLIC CAPTURE API ====================

local function finalize_capture(symbol, signature, def_info, opts)
  opts = opts or {}
  local auth = policy.authorize_capture({
    origin = opts.origin,
    bufnr = opts.bufnr,
    path = opts.path,
    project_root = opts.project_root,
  })
  if not auth.allowed then
    if opts.silent ~= true then
      vim.notify(
        "Coach Capture: blocked by policy (" .. policy.format_denial_reason(auth.reason) .. ")",
        vim.log.levels.INFO,
        { title = "Coach Capture" }
      )
    end
    if opts.on_done then
      opts.on_done(nil, auth.reason)
    end
    return nil, auth.reason
  end

  local project_root = (auth.origin and auth.origin.canonical_root) or opts.project_root
  local symbol_clean = type(symbol) == "string" and symbol:gsub("\r", "") or symbol
  local sig_clean = type(signature) == "string" and signature:gsub("\r", "") or signature
  local catalog = policy.resolve_catalog_symbol(symbol_clean, sig_clean)
  if not catalog and opts.rule_id then
    catalog = policy.resolve_catalog_symbol(opts.rule_id, nil)
  end
  if not catalog or not policy.is_valid_catalog_symbol(catalog.symbol) then
    local reason = "unmapped_concept"
    if opts.silent ~= true then
      vim.notify(
        "Coach Capture: unrecognized symbol — map to a catalog concept before recording (zero raw source persisted).",
        vim.log.levels.INFO,
        { title = "Coach Capture" }
      )
    end
    if opts.on_done then
      opts.on_done(nil, reason)
    end
    return nil, reason
  end

  local raw_ref = opts.curriculum_ref or (catalog.book and catalog.chapter and { book = catalog.book, chapter = catalog.chapter }) or M.lookup_curriculum(catalog.symbol, nil)
  local ref = nil
  if type(raw_ref) == "table" and tonumber(raw_ref.book) and tonumber(raw_ref.chapter) then
    ref = {
      book = math.floor(tonumber(raw_ref.book)),
      chapter = math.floor(tonumber(raw_ref.chapter)),
    }
  end
  local ref_label = (catalog and catalog.label) or (type(raw_ref) == "table" and raw_ref.label) or "curriculum"
  local unlocked = M.is_chapter_unlocked(ref, project_root)
  local mode = (auth.origin and auth.origin.mode) or ladder.get_mode()

  -- Record strictly metadata-only telemetry event in coach.ledger
  local rec = ledger.record({
    mode = mode,
    event_type = "concept_captured",
    rule_id = (opts.rule_id and policy.is_valid_rule_id(opts.rule_id)) and opts.rule_id or "CONCEPT",
    habit_category = opts.habit_category or "general",
    curriculum_ref = ref,
    level = 0,
    max_level_viewed = 0,
    unlocked = unlocked,
    project_root = project_root,
  })

  -- Strictly metadata-only catalog concept record: ZERO raw selection, ZERO signature, ZERO note, ZERO nested extras.
  local candidate = {
    schema_version = 1,
    event_id = rec and rec.event_id or ("cap-" .. tostring(os.time())),
    ts = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    project_hash = policy.project_hash(project_root),
    mode = mode,
    symbol = catalog.symbol,
    has_definition = (def_info and def_info.has_definition) == true,
    curriculum_ref = ref,
    unlocked = unlocked == true,
    spoiler_guarded = ref ~= nil and not unlocked,
    status = "pending",
  }

  local ok_val, val_err, entry = policy.validate_concept_record(candidate)
  if not ok_val or not entry then
    if opts.on_done then
      opts.on_done(nil, val_err or "invalid_concept_record")
    end
    return nil, val_err or "invalid_concept_record"
  end

  local ok_app, app_err = append_inbox(entry)
  local ok_b, bridge = pcall(require, "coach.bridge")
  if ok_app and ok_b and bridge.notify_concept_captured then
    pcall(bridge.notify_concept_captured, auth.origin)
  end

  if not ok_app then
    local fail_msg = string.format("Coach: captured '%s' locally — sync state UNKNOWN (disk write failed: %s)", entry.symbol, tostring(app_err or "unknown"))
    if opts.silent ~= true then
      vim.notify(fail_msg, vim.log.levels.WARN, { title = "Coach Capture" })
    end
    if opts.on_done then
      opts.on_done(nil, app_err or "disk_write_failed")
    end
    return nil, app_err or "disk_write_failed"
  end

  -- Notify cleanly WITHOUT opening a floating window; never spoil unchecked chapters!
  local msg
  if ref then
    if unlocked then
      msg = string.format(
        "Coach: captured '%s' -> Book %d Ch %d (%s) [unlocked] -> concept_inbox.jsonl",
        entry.symbol,
        ref.book,
        ref.chapter,
        ref_label
      )
    else
      msg = string.format(
        "Coach: captured '%s' -> queued for Book %d Ch %d (locked — spoiler guard active) -> concept_inbox.jsonl",
        entry.symbol,
        ref.book,
        ref.chapter
      )
    end
  else
    msg = string.format("Coach: captured '%s' -> concept_inbox.jsonl", entry.symbol)
  end

  if opts.silent ~= true then
    vim.notify(msg, vim.log.levels.INFO, { title = "Coach Capture" })
  end
  if opts.on_done then
    opts.on_done(entry, msg)
  end
  return entry, nil
end

--- Capture a known symbol directly (pure/offline-friendly entrypoint).
function M.capture_symbol(symbol, opts)
  opts = opts or {}
  symbol = vim.trim(tostring(symbol or ""))
  if symbol == "" then
    if opts.silent ~= true then
      vim.notify("Coach: place cursor on a symbol to capture.", vim.log.levels.INFO, { title = "Coach Capture" })
    end
    return nil, "empty_symbol"
  end
  return finalize_capture(symbol, opts.signature, opts.def_info, opts)
end

--- Capture a rule from an active Socratic card or staged review hunk (`[k]`) using the shared episode.
function M.capture_rule(rule, ep)
  if not rule then
    return nil, "missing_rule"
  end
  local bufnr = (ep and type(ep.bufnr) == "number" and ep.bufnr > 0 and vim.api.nvim_buf_is_valid(ep.bufnr))
    and ep.bufnr
    or nil
  local path = (ep and (ep.project_root or ep.canonical_root)) or nil
  local origin = (ep and type(ep.origin_snapshot) == "table") and ep.origin_snapshot or nil
  return finalize_capture(rule.id, nil, nil, {
    rule_id = rule.id,
    habit_category = rule.habit,
    curriculum_ref = rule.curriculum_ref,
    origin = origin,
    project_root = path,
    path = path,
    bufnr = bufnr,
    silent = true,
  })
end

--- Extract symbol under cursor or normalized visual selection (handles reverse selections,
--- UTF-8 multibyte chars, and trailing CRLF).
function M.extract_symbol_from_cursor(opts)
  opts = opts or {}
  local bufnr = (opts.bufnr and opts.bufnr ~= 0) and opts.bufnr or vim.api.nvim_get_current_buf()
  local mode = opts.mode or vim.fn.mode()
  if mode == "v" or mode == "V" or mode == "\22" then
    local txt = ui_helpers.get_visual_selection(bufnr, {
      mode = mode,
      start_pos = opts.start_pos,
      end_pos = opts.end_pos,
      exit_visual = opts.exit_visual,
    })
    txt = vim.trim((txt or ""):gsub("[\r\n]+", " "))
    if txt ~= "" then
      return txt:sub(1, 80)
    end
  end
  return (vim.fn.expand("<cword>") or ""):gsub("\r", "")
end

--- Capture symbol at cursor (<leader>mk): captures & validates origin before LSP,
--- resolves strictly to a fixed catalog symbol, never persists raw selection/signature/note.
function M.capture_at_cursor(opts)
  opts = opts or {}
  local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()

  -- Capture origin BEFORE any async LSP request.
  local origin = opts.origin or policy.capture_origin({
    bufnr = bufnr,
    path = opts.path,
    project_root = opts.project_root,
  })
  local pre_auth = policy.authorize_capture({ origin = origin })
  if not pre_auth.allowed then
    if opts.silent ~= true then
      vim.notify(
        "Coach Capture: blocked by policy (" .. policy.format_denial_reason(pre_auth.reason) .. ")",
        vim.log.levels.INFO,
        { title = "Coach Capture" }
      )
    end
    if opts.on_done then
      opts.on_done(nil, pre_auth.reason)
    end
    return nil, pre_auth.reason
  end

  local symbol = opts.symbol or M.extract_symbol_from_cursor({ bufnr = bufnr })
  if not symbol or vim.trim(symbol) == "" then
    if opts.silent ~= true then
      vim.notify("Coach: place cursor on a symbol to capture.", vim.log.levels.INFO, { title = "Coach Capture" })
    end
    if opts.on_done then
      opts.on_done(nil, "empty_symbol")
    end
    return nil, "empty_symbol"
  end

  local project_root = origin.canonical_root or opts.project_root

  local clients = (vim.lsp and vim.lsp.get_clients) and vim.lsp.get_clients({ bufnr = bufnr }) or {}
  if #clients == 0 or not (vim.lsp and vim.lsp.buf_request_all) then
    return finalize_capture(symbol, nil, nil, {
      origin = origin,
      project_root = project_root,
      on_done = opts.on_done,
      silent = opts.silent,
    })
  end

  local params = vim.lsp.util.make_position_params(0, clients[1].offset_encoding or "utf-16")
  local done = false
  local pending = 2
  local hover_sig = nil
  local def_info = nil

  local timer = vim.uv.new_timer()
  local function finish()
    if done then
      return
    end
    done = true
    if timer then
      pcall(function()
        timer:stop()
        timer:close()
      end)
      timer = nil
    end
    if not vim.api.nvim_buf_is_valid(bufnr) then
      if opts.on_done then
        opts.on_done(nil, "buffer_wiped")
      end
      return
    end
    -- Re-verify captured origin inside finalize_capture (cancels on root drift).
    finalize_capture(symbol, hover_sig, def_info, {
      origin = origin,
      project_root = project_root,
      on_done = opts.on_done,
      silent = opts.silent,
    })
  end

  timer:start(
    LSP_TIMEOUT_MS,
    0,
    vim.schedule_wrap(function()
      finish()
    end)
  )

  local function one_done()
    pending = pending - 1
    if pending <= 0 then
      finish()
    end
  end

  local ok_h = pcall(vim.lsp.buf_request_all, bufnr, "textDocument/hover", params, function(results)
    hover_sig = M.extract_hover_signature(results)
    one_done()
  end)
  if not ok_h then
    one_done()
  end

  local ok_d = pcall(vim.lsp.buf_request_all, bufnr, "textDocument/definition", params, function(results)
    def_info = M.extract_definition_info(results)
    one_done()
  end)
  if not ok_d then
    one_done()
  end
end

return M
