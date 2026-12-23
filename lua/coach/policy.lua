-- coach/policy.lua
-- Central privacy, root-authority, settings, destination, and metadata validation policy (v4 P02).
-- Design invariants:
--   * Fresh-machine default: when no policy.json exists (or has no personal_roots), the user's
--     runtime home directory is the single default personal root. Anything outside personal roots
--     (unknown / unresolved) is denied for models, telemetry export, remote searches, and
--     background network (even in work mode).
--   * Shell environment variables always win over <stdpath("config")>/secrets.env.
--   * secrets.env is parsed into an isolated internal table (never dumped into vim.env).
--   * Only the exact cloud destination (https://openrouter.ai/api/v1/chat/completions) receives
--     OPENROUTER_API_KEY; only the exact configured Studio origin receives COACH_TUTOR_TOKEN.
--   * Loopback AI overrides force AI_LOCAL_MODEL (default "local"), strip bearer tokens, and
--     never bill paid OpenRouter spend.
--   * Strict value + nested-field validation for events, concepts, diff handoffs, and context
--     snapshots so zero source code, visual selections, signatures, notes, or nested free text
--     can be written to new records or exported.
--   * Neovim 0.10.4 API floor only (vim.uv, vim.fs.joinpath, vim.fn.stdpath, vim.json).

local M = {}

local EXACT_OPENROUTER_HOST = "openrouter.ai"
local EXACT_OPENROUTER_BASE_PATH = "/api/v1"
local EXACT_OPENROUTER_CHAT_PATH = "/api/v1/chat/completions"

local DEFAULT_STUDY_MARKERS = { ".coach-study", ".study-mode", "CURRICULUM.md" }

local ALLOWED_SETTING_KEYS = {
  OPENROUTER_API_KEY = true,
  AI_API_BASE = true,
  AI_LOCAL_MODEL = true,
  AI_TRUSTED_BASES = true,
  COACH_TUTOR_URL = true,
  COACH_TUTOR_TOKEN = true,
  COACH_PLANE_MODE = true,
  COACH_POLICY_PATH = true,
}

local STUDIO_ALLOWED_ENDPOINTS = {
  ["/api/ide/context"] = { GET = true },
  ["/api/ide/events"] = { POST = true },
  ["/api/ide/concepts"] = { POST = true },
  ["/api/ide/diff-handoff"] = { POST = true },
  ["/api/ide/practice"] = { GET = true },
}

local STUDIO_FORBIDDEN_PREFIXES = {
  "/api/prove",
  "/api/review/grade",
  "/api/mistakes",
  "/api/progress",
  "/api/state",
}

local ALLOWED_EVENT_TYPES = {
  nudge_shown = true,
  hint_shown = true,
  hint_escalated = true,
  answer_viewed = true,
  self_explanation = true,
  resolved_self = true,
  resolved_guided = true,
  episode_resolved = true,
  dismissed_fp = true,
  episode_dismissed = true,
  concept_captured = true,
  diff_review = true,
  test_failure = true,
  bypassed_ladder = true,
  budget_blocked = true,
}

local ALLOWED_HABITS = {
  disposal = true,
  async = true,
  exceptions = true,
  nullability = true,
  types_oop = true,
  linq = true,
  naming = true,
  runtime = true,
  testing = true,
  style = true,
  general = true,
}

local ALLOWED_OUTCOMES = {
  open = true,
  resolved_self = true,
  resolved_guided = true,
  needed_answer = true,
  dismissed_fp = true,
  dismissed_known = true,
  dismissed = true,
  pending_handoff = true,
  flagged = true,
  clean = true,
  cleared = true,
  unknown = true,
  matched = true,
  contradicted = true,
  not_run = true,
}

local ALLOWED_LLM_TIERS = {
  none = true,
  micro = true,
  flash = true,
  deep = true,
  ["local"] = true,
}

local ALLOWED_HOSTS = {
  linux = true,
  macos = true,
  windows = true,
}

local ALLOWED_MODES = {
  study = true,
  work = true,
}

local ALLOWED_CONCEPT_STATUSES = {
  pending = true,
  synced = true,
  mapped = true,
}

local ALLOWED_SYSTEM_RULE_IDS = {
  CONCEPT = true,
  DIFF_REVIEW = true,
  DIRECT_ESCAPE = true,
  TEST_FAILURE = true,
  UNKNOWN = true,
}

local ALLOWED_RULE_IDS = {
  CA2000 = true,
  IDE0063 = true,
  CA1001 = true,
  CA1063 = true,
  VSTHRD100 = true,
  RCS1229 = true,
  CA1849 = true,
  VSTHRD002 = true,
  CA2016 = true,
  CS4014 = true,
  CA1031 = true,
  RCS1075 = true,
  CA2200 = true,
  CS8600 = true,
  CS8601 = true,
  CS8602 = true,
  CS8603 = true,
  CS8604 = true,
  COACH_NULL_FORGIVING = true,
  CS0108 = true,
  CS0114 = true,
  COACH_MUTABLE_STRUCT = true,
  COACH_REF_BY_VALUE = true,
  COACH_RESOURCE_OWNERSHIP = true,
  COACH_DISPATCH_CONTRAST = true,
  COACH_BOUNDS_CHECKS = true,
  CA1826 = true,
  CA1827 = true,
  CA1860 = true,
  CA1851 = true,
  CA1502 = true,
  CA1505 = true,
  IDE1006 = true,
  CA1707 = true,
}

local ALLOWED_BLIND_SPOT_IDS = {
  ["gc-non-determinism"] = true,
  ["jit-bounds-check"] = true,
  ["ref-by-value"] = true,
  ["type-sizes"] = true,
  ["class-vs-struct"] = true,
  ["new-vs-override"] = true,
  ["verify-not-guess"] = true,
  ["null-vs-bounds"] = true,
}

local STUDY_REFUSAL_MSG =
  "Study-lab guard active (SOUL.md): full code solutions are disabled in study mode. Use [d] for the official Microsoft Learn doc, run <leader>md for staged diff review, or run :CoachMode work if this is non-study code."

local ALLOWED_PRACTICE_ORIGINS = {
  save = true,
  manual = true,
  review = true,
  test = true,
  mentor = true,
  docs = true,
  ai = true,
}

local ALLOWED_ATTEMPT_STATES = {
  none = true,
  before_help = true,
  after_help = true,
  skipped = true,
}

local ASSISTANCE_RANK = {
  unobserved = 0,
  unknown = 1,
  hint = 2,
  assisted = 3,
}

local ALLOWED_ASSISTANCE_LEVELS = {
  unobserved = true,
  unknown = true,
  hint = true,
  assisted = true,
}

local ALLOWED_CHECK_KINDS = {
  none = true,
  test = true,
  debugger = true,
  docs = true,
  self_report = true,
}

local ALLOWED_CHECK_RESULTS = {
  not_run = true,
  matched = true,
  contradicted = true,
  unknown = true,
}

local ALLOWED_EXECUTION_STATES = {
  not_run = true,
  passed = true,
  failed = true,
  error = true,
  unknown = true,
}

local ALLOWED_TERMINAL_STATES = {
  open = true,
  cleared = true,
  dismissed_fp = true,
  dismissed_known = true,
  closed_practice = true,
  expired = true,
  unloaded = true,
  unknown = true,
}

local ALLOWED_V1_OUTCOMES = {
  open = true,
  resolved_guided = true,
  needed_answer = true,
  dismissed_fp = true,
  dismissed_known = true,
  dismissed = true,
  pending_handoff = true,
  flagged = true,
  clean = true,
}

local ALLOWED_TOPIC_IDS = {
  ["gc-non-determinism"] = true,
  ["jit-bounds-check"] = true,
  ["ref-by-value"] = true,
  ["type-sizes"] = true,
  ["class-vs-struct"] = true,
  ["new-vs-override"] = true,
  ["verify-not-guess"] = true,
  ["null-vs-bounds"] = true,
  ["resource-ownership"] = true,
  ["disposal"] = true,
  ["async-void"] = true,
  ["sync-over-async"] = true,
  ["cancellation-token"] = true,
  ["task-observation"] = true,
  ["exception-handling"] = true,
  ["rethrow-stack"] = true,
  ["nullability"] = true,
  ["mutable-struct"] = true,
  ["linq-enumeration"] = true,
  ["linq-performance"] = true,
  ["complexity"] = true,
  ["naming"] = true,
  ["runtime-bounds"] = true,
  ["copies-and-identity"] = true,
  ["dispatch"] = true,
  ["general"] = true,
}

local RULE_DEFAULT_TOPICS = {
  CA2000 = "gc-non-determinism",
  IDE0063 = "gc-non-determinism",
  CA1001 = "resource-ownership",
  CA1063 = "resource-ownership",
  VSTHRD100 = "async-void",
  RCS1229 = "async-void",
  CA1849 = "sync-over-async",
  VSTHRD002 = "sync-over-async",
  CA2016 = "cancellation-token",
  CS4014 = "task-observation",
  CA1031 = "exception-handling",
  RCS1075 = "exception-handling",
  CA2200 = "rethrow-stack",
  CS8600 = "nullability",
  CS8601 = "nullability",
  CS8602 = "nullability",
  CS8603 = "nullability",
  CS8604 = "nullability",
  COACH_NULL_FORGIVING = "nullability",
  CS0108 = "new-vs-override",
  CS0114 = "new-vs-override",
  COACH_MUTABLE_STRUCT = "class-vs-struct",
  COACH_REF_BY_VALUE = "ref-by-value",
  COACH_RESOURCE_OWNERSHIP = "resource-ownership",
  COACH_DISPATCH_CONTRAST = "new-vs-override",
  COACH_BOUNDS_CHECKS = "null-vs-bounds",
  CA1826 = "linq-performance",
  CA1827 = "linq-performance",
  CA1860 = "linq-performance",
  CA1851 = "linq-enumeration",
  CA1502 = "complexity",
  CA1505 = "complexity",
  IDE1006 = "naming",
  CA1707 = "naming",
}

local ALLOWED_UNIT_IDS = {}
for i = 1, 10 do
  ALLOWED_UNIT_IDS[string.format("w%02d", i)] = true
end
for i = 1, 9 do
  ALLOWED_UNIT_IDS[string.format("i%02d", i)] = true
end
for i = 1, 8 do
  ALLOWED_UNIT_IDS[string.format("d%02d", i)] = true
end

-- Canonical public catalog concept labels (lowercased lookup key -> { symbol, book, chapter, label }).
-- ONLY these exact static labels (plus allowlisted rule IDs) may be persisted or exported as concept.symbol.
local CATALOG_CONCEPTS = {
  -- Ch 1
  clr = { symbol = "CLR", book = 1, chapter = 1, label = "Introducing C# and .NET" },
  bcl = { symbol = "BCL", book = 1, chapter = 1, label = "Introducing C# and .NET" },
  jit = { symbol = "JIT", book = 1, chapter = 1, label = "Introducing C# and .NET" },
  cts = { symbol = "CTS", book = 1, chapter = 1, label = "Introducing C# and .NET" },
  cls = { symbol = "CLS", book = 1, chapter = 1, label = "Introducing C# and .NET" },
  -- Ch 2
  array = { symbol = "Array", book = 1, chapter = 2, label = "C# Language Basics" },
  ref = { symbol = "ref", book = 1, chapter = 2, label = "C# Language Basics" },
  out = { symbol = "out", book = 1, chapter = 2, label = "C# Language Basics" },
  params = { symbol = "params", book = 1, chapter = 2, label = "C# Language Basics" },
  checked = { symbol = "checked", book = 1, chapter = 2, label = "C# Language Basics" },
  unchecked = { symbol = "unchecked", book = 1, chapter = 2, label = "C# Language Basics" },
  decimal = { symbol = "decimal", book = 1, chapter = 2, label = "C# Language Basics" },
  nint = { symbol = "nint", book = 1, chapter = 2, label = "C# Language Basics" },
  nuint = { symbol = "nuint", book = 1, chapter = 2, label = "C# Language Basics" },
  -- Ch 3
  struct = { symbol = "struct", book = 1, chapter = 3, label = "Creating Types in C#" },
  readonly = { symbol = "readonly", book = 1, chapter = 3, label = "Creating Types in C#" },
  virtual = { symbol = "virtual", book = 1, chapter = 3, label = "Creating Types in C#" },
  override = { symbol = "override", book = 1, chapter = 3, label = "Creating Types in C#" },
  sealed = { symbol = "sealed", book = 1, chapter = 3, label = "Creating Types in C#" },
  abstract = { symbol = "abstract", book = 1, chapter = 3, label = "Creating Types in C#" },
  interface = { symbol = "interface", book = 1, chapter = 3, label = "Creating Types in C#" },
  enum = { symbol = "enum", book = 1, chapter = 3, label = "Creating Types in C#" },
  object = { symbol = "object", book = 1, chapter = 3, label = "Creating Types in C#" },
  init = { symbol = "init", book = 1, chapter = 3, label = "Creating Types in C#" },
  required = { symbol = "required", book = 1, chapter = 3, label = "Creating Types in C#" },
  -- Ch 4
  delegate = { symbol = "delegate", book = 1, chapter = 4, label = "Advanced C#" },
  event = { symbol = "event", book = 1, chapter = 4, label = "Advanced C#" },
  action = { symbol = "Action", book = 1, chapter = 4, label = "Advanced C#" },
  func = { symbol = "Func", book = 1, chapter = 4, label = "Advanced C#" },
  predicate = { symbol = "Predicate", book = 1, chapter = 4, label = "Advanced C#" },
  yield = { symbol = "yield", book = 1, chapter = 4, label = "Advanced C#" },
  record = { symbol = "record", book = 1, chapter = 4, label = "Advanced C#" },
  nullable = { symbol = "Nullable", book = 1, chapter = 4, label = "Advanced C#" },
  tuple = { symbol = "Tuple", book = 1, chapter = 4, label = "Advanced C#" },
  valuetuple = { symbol = "ValueTuple", book = 1, chapter = 4, label = "Advanced C#" },
  exception = { symbol = "Exception", book = 1, chapter = 4, label = "Advanced C#" },
  argumentnullexception = { symbol = "ArgumentNullException", book = 1, chapter = 4, label = "Advanced C#" },
  -- Ch 6
  stringcomparison = { symbol = "StringComparison", book = 1, chapter = 6, label = ".NET Fundamentals" },
  stringbuilder = { symbol = "StringBuilder", book = 1, chapter = 6, label = ".NET Fundamentals" },
  formattablestring = { symbol = "FormattableString", book = 1, chapter = 6, label = ".NET Fundamentals" },
  datetime = { symbol = "DateTime", book = 1, chapter = 6, label = ".NET Fundamentals" },
  datetimeoffset = { symbol = "DateTimeOffset", book = 1, chapter = 6, label = ".NET Fundamentals" },
  timespan = { symbol = "TimeSpan", book = 1, chapter = 6, label = ".NET Fundamentals" },
  guid = { symbol = "Guid", book = 1, chapter = 6, label = ".NET Fundamentals" },
  icomparable = { symbol = "IComparable", book = 1, chapter = 6, label = ".NET Fundamentals" },
  iequatable = { symbol = "IEquatable", book = 1, chapter = 6, label = ".NET Fundamentals" },
  cultureinfo = { symbol = "CultureInfo", book = 1, chapter = 6, label = ".NET Fundamentals" },
  -- Ch 7
  list = { symbol = "List", book = 1, chapter = 7, label = "Collections" },
  dictionary = { symbol = "Dictionary", book = 1, chapter = 7, label = "Collections" },
  hashset = { symbol = "HashSet", book = 1, chapter = 7, label = "Collections" },
  queue = { symbol = "Queue", book = 1, chapter = 7, label = "Collections" },
  stack = { symbol = "Stack", book = 1, chapter = 7, label = "Collections" },
  icollection = { symbol = "ICollection", book = 1, chapter = 7, label = "Collections" },
  ilist = { symbol = "IList", book = 1, chapter = 7, label = "Collections" },
  ireadonlylist = { symbol = "IReadOnlyList", book = 1, chapter = 7, label = "Collections" },
  ireadonlydictionary = { symbol = "IReadOnlyDictionary", book = 1, chapter = 7, label = "Collections" },
  immutablearray = { symbol = "ImmutableArray", book = 1, chapter = 7, label = "Collections" },
  immutablelist = { symbol = "ImmutableList", book = 1, chapter = 7, label = "Collections" },
  frozendictionary = { symbol = "FrozenDictionary", book = 1, chapter = 7, label = "Collections" },
  frozenset = { symbol = "FrozenSet", book = 1, chapter = 7, label = "Collections" },
  -- Ch 8 & 9
  ienumerable = { symbol = "IEnumerable", book = 1, chapter = 8, label = "LINQ Queries" },
  ienumerator = { symbol = "IEnumerator", book = 1, chapter = 8, label = "LINQ Queries" },
  iqueryable = { symbol = "IQueryable", book = 1, chapter = 8, label = "LINQ Queries" },
  enumerable = { symbol = "Enumerable", book = 1, chapter = 8, label = "LINQ Queries" },
  select = { symbol = "Select", book = 1, chapter = 9, label = "LINQ Operators" },
  selectmany = { symbol = "SelectMany", book = 1, chapter = 9, label = "LINQ Operators" },
  groupby = { symbol = "GroupBy", book = 1, chapter = 9, label = "LINQ Operators" },
  aggregate = { symbol = "Aggregate", book = 1, chapter = 9, label = "LINQ Operators" },
  -- Ch 10 & 11
  xdocument = { symbol = "XDocument", book = 1, chapter = 10, label = "LINQ to XML" },
  xelement = { symbol = "XElement", book = 1, chapter = 10, label = "LINQ to XML" },
  jsonserializer = { symbol = "JsonSerializer", book = 1, chapter = 11, label = "XML and JSON Technologies" },
  jsondocument = { symbol = "JsonDocument", book = 1, chapter = 11, label = "XML and JSON Technologies" },
  utf8jsonreader = { symbol = "Utf8JsonReader", book = 1, chapter = 11, label = "XML and JSON Technologies" },
  utf8jsonwriter = { symbol = "Utf8JsonWriter", book = 1, chapter = 11, label = "XML and JSON Technologies" },
  xmlreader = { symbol = "XmlReader", book = 1, chapter = 11, label = "XML and JSON Technologies" },
  -- Ch 12
  idisposable = { symbol = "IDisposable", book = 1, chapter = 12, label = "Disposal and Garbage Collection" },
  iasyncdisposable = { symbol = "IAsyncDisposable", book = 1, chapter = 12, label = "Disposal and Garbage Collection" },
  using = { symbol = "using", book = 1, chapter = 12, label = "Disposal and Garbage Collection" },
  gc = { symbol = "GC", book = 1, chapter = 12, label = "Disposal and Garbage Collection" },
  weakreference = { symbol = "WeakReference", book = 1, chapter = 12, label = "Disposal and Garbage Collection" },
  safehandle = { symbol = "SafeHandle", book = 1, chapter = 12, label = "Disposal and Garbage Collection" },
  -- Ch 13
  stopwatch = { symbol = "Stopwatch", book = 1, chapter = 13, label = "Diagnostics" },
  stacktrace = { symbol = "StackTrace", book = 1, chapter = 13, label = "Diagnostics" },
  debug = { symbol = "Debug", book = 1, chapter = 13, label = "Diagnostics" },
  trace = { symbol = "Trace", book = 1, chapter = 13, label = "Diagnostics" },
  process = { symbol = "Process", book = 1, chapter = 13, label = "Diagnostics" },
  -- Ch 14
  async = { symbol = "async", book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  await = { symbol = "await", book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  task = { symbol = "Task", book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  valuetask = { symbol = "ValueTask", book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  taskcompletionsource = { symbol = "TaskCompletionSource", book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  cancellationtoken = { symbol = "CancellationToken", book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  cancellationtokensource = { symbol = "CancellationTokenSource", book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  iasyncenumerable = { symbol = "IAsyncEnumerable", book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  synchronizationcontext = { symbol = "SynchronizationContext", book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  configureawait = { symbol = "ConfigureAwait", book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  thread = { symbol = "Thread", book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  threadpool = { symbol = "ThreadPool", book = 1, chapter = 14, label = "Concurrency and Asynchrony" },
  -- Ch 15
  stream = { symbol = "Stream", book = 1, chapter = 15, label = "Streams and I/O" },
  filestream = { symbol = "FileStream", book = 1, chapter = 15, label = "Streams and I/O" },
  memorystream = { symbol = "MemoryStream", book = 1, chapter = 15, label = "Streams and I/O" },
  streamreader = { symbol = "StreamReader", book = 1, chapter = 15, label = "Streams and I/O" },
  streamwriter = { symbol = "StreamWriter", book = 1, chapter = 15, label = "Streams and I/O" },
  binaryreader = { symbol = "BinaryReader", book = 1, chapter = 15, label = "Streams and I/O" },
  gzipstream = { symbol = "GZipStream", book = 1, chapter = 15, label = "Streams and I/O" },
  memorymappedfile = { symbol = "MemoryMappedFile", book = 1, chapter = 15, label = "Streams and I/O" },
  -- Ch 16
  httpclient = { symbol = "HttpClient", book = 1, chapter = 16, label = "Networking" },
  httpmessagehandler = { symbol = "HttpMessageHandler", book = 1, chapter = 16, label = "Networking" },
  httpresponsemessage = { symbol = "HttpResponseMessage", book = 1, chapter = 16, label = "Networking" },
  socket = { symbol = "Socket", book = 1, chapter = 16, label = "Networking" },
  tcpclient = { symbol = "TcpClient", book = 1, chapter = 16, label = "Networking" },
  uri = { symbol = "Uri", book = 1, chapter = 16, label = "Networking" },
  -- Ch 17 & 18
  assembly = { symbol = "Assembly", book = 1, chapter = 17, label = "Assemblies" },
  assemblyloadcontext = { symbol = "AssemblyLoadContext", book = 1, chapter = 17, label = "Assemblies" },
  type = { symbol = "Type", book = 1, chapter = 18, label = "Reflection and Metadata" },
  methodinfo = { symbol = "MethodInfo", book = 1, chapter = 18, label = "Reflection and Metadata" },
  propertyinfo = { symbol = "PropertyInfo", book = 1, chapter = 18, label = "Reflection and Metadata" },
  attribute = { symbol = "Attribute", book = 1, chapter = 18, label = "Reflection and Metadata" },
  expression = { symbol = "Expression", book = 1, chapter = 18, label = "Reflection and Metadata" },
  -- Ch 19 & 20
  dynamic = { symbol = "dynamic", book = 1, chapter = 19, label = "Dynamic Programming" },
  expandoobject = { symbol = "ExpandoObject", book = 1, chapter = 19, label = "Dynamic Programming" },
  sha256 = { symbol = "SHA256", book = 1, chapter = 20, label = "Cryptography" },
  aes = { symbol = "Aes", book = 1, chapter = 20, label = "Cryptography" },
  rsa = { symbol = "RSA", book = 1, chapter = 20, label = "Cryptography" },
  -- Ch 21 & 22
  lock = { symbol = "lock", book = 1, chapter = 21, label = "Advanced Threading" },
  monitor = { symbol = "Monitor", book = 1, chapter = 21, label = "Advanced Threading" },
  semaphoreslim = { symbol = "SemaphoreSlim", book = 1, chapter = 21, label = "Advanced Threading" },
  mutex = { symbol = "Mutex", book = 1, chapter = 21, label = "Advanced Threading" },
  readerwriterlockslim = { symbol = "ReaderWriterLockSlim", book = 1, chapter = 21, label = "Advanced Threading" },
  interlocked = { symbol = "Interlocked", book = 1, chapter = 21, label = "Advanced Threading" },
  volatile = { symbol = "volatile", book = 1, chapter = 21, label = "Advanced Threading" },
  eventwaithandle = { symbol = "EventWaitHandle", book = 1, chapter = 21, label = "Advanced Threading" },
  barrier = { symbol = "Barrier", book = 1, chapter = 21, label = "Advanced Threading" },
  lazy = { symbol = "Lazy", book = 1, chapter = 21, label = "Advanced Threading" },
  asynclocal = { symbol = "AsyncLocal", book = 1, chapter = 21, label = "Advanced Threading" },
  parallel = { symbol = "Parallel", book = 1, chapter = 22, label = "Parallel Programming" },
  plinq = { symbol = "PLINQ", book = 1, chapter = 22, label = "Parallel Programming" },
  aggregateexception = { symbol = "AggregateException", book = 1, chapter = 22, label = "Parallel Programming" },
  concurrentdictionary = { symbol = "ConcurrentDictionary", book = 1, chapter = 22, label = "Parallel Programming" },
  concurrentqueue = { symbol = "ConcurrentQueue", book = 1, chapter = 22, label = "Parallel Programming" },
  blockingcollection = { symbol = "BlockingCollection", book = 1, chapter = 22, label = "Parallel Programming" },
  channel = { symbol = "Channel", book = 1, chapter = 22, label = "Parallel Programming" },
  -- Ch 23
  span = { symbol = "Span", book = 1, chapter = 23, label = "Span<T> and Memory<T>" },
  readonlyspan = { symbol = "ReadOnlySpan", book = 1, chapter = 23, label = "Span<T> and Memory<T>" },
  memory = { symbol = "Memory", book = 1, chapter = 23, label = "Span<T> and Memory<T>" },
  readonlymemory = { symbol = "ReadOnlyMemory", book = 1, chapter = 23, label = "Span<T> and Memory<T>" },
  stackalloc = { symbol = "stackalloc", book = 1, chapter = 23, label = "Span<T> and Memory<T>" },
  arraypool = { symbol = "ArrayPool", book = 1, chapter = 23, label = "Span<T> and Memory<T>" },
  -- Ch 24 & 25
  dllimport = { symbol = "DllImport", book = 1, chapter = 24, label = "Native and COM Interoperability" },
  libraryimport = { symbol = "LibraryImport", book = 1, chapter = 24, label = "Native and COM Interoperability" },
  marshal = { symbol = "Marshal", book = 1, chapter = 24, label = "Native and COM Interoperability" },
  structlayout = { symbol = "StructLayout", book = 1, chapter = 24, label = "Native and COM Interoperability" },
  regex = { symbol = "Regex", book = 1, chapter = 25, label = "Regular Expressions" },
}

local VALID_CANONICAL_SYMBOLS = {}
for _, entry in pairs(CATALOG_CONCEPTS) do
  VALID_CANONICAL_SYMBOLS[entry.symbol] = true
end
for rid, _ in pairs(ALLOWED_RULE_IDS) do
  VALID_CANONICAL_SYMBOLS[rid] = true
end

-- Verified official Microsoft Learn URLs ONLY (no guessed API slugs, no search URLs).
local CATALOG_DOC_URLS = {
  -- Rules
  ca2000 = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2000",
  ca1001 = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1001",
  ca1031 = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1031",
  ca1502 = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1502",
  ca1827 = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1827",
  ca1849 = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1849",
  ca1851 = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1851",
  ca2016 = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2016",
  ca2200 = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2200",
  cs0108 = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/cs0108",
  cs0114 = "https://learn.microsoft.com/en-us/dotnet/csharp/misc/cs0114",
  cs4014 = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/async-await-errors",
  cs8602 = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/nullable-warnings",
  ide1006 = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/style-rules/naming-rules",
  -- Core C# mechanisms & BCL types
  ref = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/keywords/method-parameters",
  out = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/keywords/method-parameters",
  params = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/keywords/method-parameters",
  struct = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/builtin-types/struct",
  using = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/statements/using",
  idisposable = "https://learn.microsoft.com/en-us/dotnet/standard/garbage-collection/using-objects",
  iasyncdisposable = "https://learn.microsoft.com/en-us/dotnet/standard/garbage-collection/implementing-disposeasync",
  override = "https://learn.microsoft.com/en-us/dotnet/csharp/programming-guide/classes-and-structs/versioning-with-the-override-and-new-keywords",
  virtual = "https://learn.microsoft.com/en-us/dotnet/csharp/programming-guide/classes-and-structs/versioning-with-the-override-and-new-keywords",
  nullreferenceexception = "https://learn.microsoft.com/en-us/dotnet/api/system.nullreferenceexception",
  indexoutofrangeexception = "https://learn.microsoft.com/en-us/dotnet/api/system.indexoutofrangeexception",
  async = "https://learn.microsoft.com/en-us/dotnet/csharp/asynchronous-programming/",
  await = "https://learn.microsoft.com/en-us/dotnet/csharp/asynchronous-programming/",
  task = "https://learn.microsoft.com/en-us/dotnet/api/system.threading.tasks.task",
  cancellationtoken = "https://learn.microsoft.com/en-us/dotnet/api/system.threading.cancellationtoken",
  ienumerable = "https://learn.microsoft.com/en-us/dotnet/api/system.collections.generic.ienumerable-1",
  enumerable = "https://learn.microsoft.com/en-us/dotnet/api/system.linq.enumerable",
  list = "https://learn.microsoft.com/en-us/dotnet/api/system.collections.generic.list-1",
  dictionary = "https://learn.microsoft.com/en-us/dotnet/api/system.collections.generic.dictionary-2",
  span = "https://learn.microsoft.com/en-us/dotnet/api/system.span-1",
  readonlyspan = "https://learn.microsoft.com/en-us/dotnet/api/system.readonlyspan-1",
  stream = "https://learn.microsoft.com/en-us/dotnet/api/system.io.stream",
  filestream = "https://learn.microsoft.com/en-us/dotnet/api/system.io.filestream",
  streamwriter = "https://learn.microsoft.com/en-us/dotnet/api/system.io.streamwriter",
  streamreader = "https://learn.microsoft.com/en-us/dotnet/api/system.io.streamreader",
  httpclient = "https://learn.microsoft.com/en-us/dotnet/api/system.net.http.httpclient",
  stringbuilder = "https://learn.microsoft.com/en-us/dotnet/api/system.text.stringbuilder",
  where = "https://learn.microsoft.com/en-us/dotnet/api/system.linq.enumerable.where",
  select = "https://learn.microsoft.com/en-us/dotnet/api/system.linq.enumerable.select",
  selectmany = "https://learn.microsoft.com/en-us/dotnet/api/system.linq.enumerable.selectmany",
  any = "https://learn.microsoft.com/en-us/dotnet/api/system.linq.enumerable.any",
  firstordefault = "https://learn.microsoft.com/en-us/dotnet/api/system.linq.enumerable.firstordefault",
  orderby = "https://learn.microsoft.com/en-us/dotnet/api/system.linq.enumerable.orderby",
  groupby = "https://learn.microsoft.com/en-us/dotnet/api/system.linq.enumerable.groupby",
  tolist = "https://learn.microsoft.com/en-us/dotnet/api/system.linq.enumerable.tolist",
}

local ALLOWED_EXACT_DOC_URLS = {
  ["https://learn.microsoft.com/en-us/dotnet/standard/design-guidelines/choosing-between-class-and-struct"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/operators/null-forgiving"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/csharp/fundamentals/coding-style/coding-conventions"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/standard/unsafe-code/best-practices"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/core/testing/unit-testing-best-practices"] = true,
}
for _, u in pairs(CATALOG_DOC_URLS) do
  ALLOWED_EXACT_DOC_URLS[u] = true
end

-- ==================== INTERNAL STATE ====================

local state = {
  policy_version = 1,
  settings_loaded = false,
  secrets_path_override = nil,
  file_settings = {},
  policy_file_loaded = false,
  policy_file_override = nil,
  personal_roots = {}, -- list of raw configured paths
  personal_roots_explicit = false, -- true when policy.json or set_personal_roots explicitly sets personal_roots
  default_home_resolved = false,
  default_home_root = nil,
  trusted_ai_bases = {}, -- [normalized_base] = true
  root_mode_overrides = {}, -- [canonical_root] = "study" | "work"
  session_mode_override = nil, -- fallback override only when no root is active; never grants transport/export
  plane_mode_override = nil, -- boolean | nil (falls back to COACH_PLANE_MODE)
  pending_paths = {}, -- [normalized_path] = true (unresolved async realpath)
  realpath_cache = {}, -- [normalized_path] = canonical_path
  project_hash_cache = {}, -- [installation_id .. "::" .. canonical_or_norm_root] = hex12
  installation_id_cache = nil,
  installation_id_dir = nil,
  session_id = nil,
  id_seq = 0,
}

local function bump_version()
  state.policy_version = state.policy_version + 1
end

local function join_path(...)
  if vim and vim.fs and vim.fs.joinpath then
    return vim.fs.joinpath(...)
  end
  return table.concat({ ... }, "/")
end

local function is_windows_host()
  return vim and vim.fn and vim.fn.has and vim.fn.has("win32") == 1
end

local function json_encode(tbl)
  if vim and vim.json and vim.json.encode then
    return pcall(vim.json.encode, tbl)
  end
  if vim and vim.fn and vim.fn.json_encode then
    return pcall(vim.fn.json_encode, tbl)
  end
  return false, "no json encoder"
end

local function json_decode(str)
  if type(str) ~= "string" or str == "" then
    return false, "empty"
  end
  if vim and vim.json and vim.json.decode then
    return pcall(vim.json.decode, str)
  end
  if vim and vim.fn and vim.fn.json_decode then
    return pcall(vim.fn.json_decode, str)
  end
  return false, "no json decoder"
end

local function trim(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- ==================== SETTINGS ISOLATION ====================

local function default_secrets_path()
  if state.secrets_path_override then
    return state.secrets_path_override
  end
  local cfg = (vim and vim.fn and vim.fn.stdpath and vim.fn.stdpath("config")) or "."
  return join_path(cfg, "secrets.env")
end

--- Parse <stdpath("config")>/secrets.env into an isolated internal table.
--- Never writes to vim.env; shell env vars always take precedence via get_setting().
function M.load_settings(opts)
  opts = opts or {}
  if state.settings_loaded and not opts.force then
    return state.file_settings
  end
  state.file_settings = {}
  state.settings_loaded = true

  local path = opts.secrets_path or default_secrets_path()
  if type(path) ~= "string" or path == "" then
    return state.file_settings
  end
  local f = io.open(path, "r")
  if not f then
    return state.file_settings
  end
  for line in f:lines() do
    local stripped = line:gsub("\r$", "")
    if not stripped:match("^%s*#") and not stripped:match("^%s*$") then
      local key, value = stripped:match("^%s*export%s+([%w_]+)%s*=%s*(.-)%s*$")
      if not key then
        key, value = stripped:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
      end
      if key and ALLOWED_SETTING_KEYS[key] and value then
        value = value:gsub('^"(.*)"$', "%1"):gsub("^'(.*)'$", "%1")
        if value ~= "" then
          state.file_settings[key] = value
        end
      end
    end
  end
  f:close()
  return state.file_settings
end

function M.reload_settings(opts)
  opts = opts or {}
  opts.force = true
  bump_version()
  return M.load_settings(opts)
end

function M.set_secrets_path(path)
  state.secrets_path_override = path
  state.settings_loaded = false
  bump_version()
end

--- Shell environment variable always wins over secrets.env.
function M.get_setting(key)
  if type(key) ~= "string" or not ALLOWED_SETTING_KEYS[key] then
    return nil
  end
  local env_val = vim and vim.env and vim.env[key]
  if type(env_val) == "string" and env_val ~= "" then
    return env_val
  end
  if not state.settings_loaded then
    M.load_settings()
  end
  local file_val = state.file_settings[key]
  if type(file_val) == "string" and file_val ~= "" then
    return file_val
  end
  return nil
end

function M.is_plane_mode()
  if state.plane_mode_override ~= nil then
    return state.plane_mode_override == true
  end
  local val = M.get_setting("COACH_PLANE_MODE")
  if not val then
    return false
  end
  local low = val:lower()
  return low == "1" or low == "true" or low == "yes" or low == "on"
end

function M.set_plane_mode(enabled)
  if enabled == nil then
    state.plane_mode_override = nil
  else
    state.plane_mode_override = enabled == true
  end
  bump_version()
end

-- ==================== INSTALLATION ID & SALTED HASH ====================

local function random_hex(nbytes)
  local uv = vim and vim.uv
  if uv and uv.random then
    local ok, bytes = pcall(uv.random, nbytes)
    if ok and type(bytes) == "string" and #bytes == nbytes then
      local out = {}
      for i = 1, #bytes do
        out[i] = string.format("%02x", bytes:byte(i))
      end
      return table.concat(out)
    end
  end
  local out = {}
  for i = 1, nbytes do
    out[i] = string.format("%02x", math.random(0, 255))
  end
  return table.concat(out)
end

local function coach_data_dir()
  local base = (vim and vim.fn and vim.fn.stdpath and vim.fn.stdpath("data")) or "."
  return join_path(base, "coach")
end

--- Random installation ID persisted in stdpath("data")/coach/installation-id (never machine hostname).
function M.installation_id(data_dir)
  local dir = data_dir or coach_data_dir()
  if state.installation_id_cache and state.installation_id_dir == dir then
    return state.installation_id_cache
  end

  local id_path = join_path(dir, "installation-id")
  local f = io.open(id_path, "r")
  if f then
    local raw = trim(f:read("*a") or "")
    f:close()
    if raw:match("^nvim%-[0-9a-f]+$") and #raw >= 11 and #raw <= 32 then
      state.installation_id_cache = raw
      state.installation_id_dir = dir
      return raw
    end
  end

  local id = "nvim-" .. random_hex(6)
  if vim and vim.fn and vim.fn.mkdir then
    pcall(vim.fn.mkdir, dir, "p")
  end
  local fw = io.open(id_path, "w")
  if fw then
    fw:write(id .. "\n")
    fw:close()
  end
  state.installation_id_cache = id
  state.installation_id_dir = dir
  return id
end

--- Per-process random session token (never hostname, never timestamp).
function M.session_id()
  if not state.session_id then
    state.session_id = random_hex(3)
  end
  return state.session_id
end

--- Short opaque 6-hex prefix from the installation ID (e.g. "92d6f8").
function M.install_short_id(data_dir)
  local full = M.installation_id(data_dir)
  local hex = full:match("^nvim%-([0-9a-f]+)$") or "000000"
  return hex:sub(1, 6)
end

--- Generate an opaque episode ID: "<install_hex6>-<session_hex6>-<seq>".
--- Contains zero file paths, rule IDs, symbols, line numbers, hostnames, or timestamps.
function M.new_episode_id(seq, data_dir)
  local n = tonumber(seq)
  if not n or n < 1 then
    state.id_seq = state.id_seq + 1
    n = state.id_seq
  else
    n = math.floor(n)
  end
  return string.format("%s-%s-%d", M.install_short_id(data_dir), M.session_id(), n)
end

--- Generate an opaque event ID: "<install_hex6>-<session_hex6>-e<seq>".
function M.new_event_id(seq, data_dir)
  local n = tonumber(seq)
  if not n or n < 1 then
    state.id_seq = state.id_seq + 1
    n = state.id_seq
  else
    n = math.floor(n)
  end
  return string.format("%s-%s-e%d", M.install_short_id(data_dir), M.session_id(), n)
end

-- ==================== PATH NORMALIZATION & CANONICALIZATION ====================

local function is_windows_style_path(p)
  if type(p) ~= "string" then
    return false
  end
  return p:match("^[A-Za-z]:[/\\]") ~= nil or p:match("^[A-Za-z]:$") ~= nil or p:match("^//") ~= nil
end

--- Normalize path separators, Windows drive case, and UNC prefixes without resolving symlinks.
function M.normalize_path(path)
  if type(path) ~= "string" then
    return nil
  end
  if path == "" or path:find("\0", 1, true) then
    return nil
  end
  local p = path:gsub("\\", "/")
  local is_unc = p:sub(1, 2) == "//" and p:sub(3, 3) ~= "/"
  if is_unc then
    local rest = p:sub(3):gsub("/+", "/")
    local server, share, tail = rest:match("^([^/]+)/([^/]+)(.*)$")
    if not server or not share then
      return nil
    end
    tail = tail:gsub("/+$", "")
    return "//" .. server:lower() .. "/" .. share:lower() .. tail
  end

  -- Collapse duplicate slashes for standard POSIX / Windows drive paths.
  p = p:gsub("/+", "/")

  -- Normalize Windows drive letter to lowercase (C:/Foo -> c:/Foo).
  local drive, rest = p:match("^([A-Za-z]):(.*)$")
  if drive then
    if rest == "" or rest == "/" then
      return drive:lower() .. ":/"
    end
    rest = rest:gsub("/+$", "")
    return drive:lower() .. ":" .. rest
  end

  if #p > 1 then
    p = p:gsub("/+$", "")
  end
  return p
end

local function has_dotdot_segment(norm)
  if type(norm) ~= "string" then
    return true
  end
  if norm == ".." or norm:match("^%.%./") or norm:match("/%.%./") or norm:match("/%.%.$") then
    return true
  end
  return false
end

local function split_parent(norm)
  if not norm or norm == "" or norm == "/" then
    return nil, nil
  end
  if norm:match("^[a-z]:/$") then
    return nil, nil
  end
  if norm:match("^//[^/]+/[^/]+$") then
    return nil, nil
  end
  local parent, leaf = norm:match("^(.*)/([^/]+)$")
  if not parent then
    return nil, norm
  end
  if parent == "" then
    parent = "/"
  elseif parent:match("^[a-z]:$") then
    parent = parent .. "/"
  end
  return parent, leaf
end

--- Synchronously resolve canonical realpath via vim.uv.fs_realpath.
--- Walks up existing ancestors when the leaf file does not exist yet; rejects '..' traversal
--- and returns nil, "unresolved" when no realpath can be established.
function M.canonicalize_path(path, opts)
  opts = opts or {}
  local norm = M.normalize_path(path)
  if not norm then
    return nil, "invalid_path"
  end

  local uv = vim and vim.uv
  if not (uv and uv.fs_realpath) then
    if has_dotdot_segment(norm) then
      return nil, "unresolved_traversal"
    end
    return norm, nil
  end

  -- First try resolving the full path directly (handles symlinks/junctions and .. cleanly).
  local direct = uv.fs_realpath(norm)
  if direct then
    local c = M.normalize_path(direct)
    if c then
      state.realpath_cache[norm] = c
      return c, nil
    end
  end

  -- If the path itself doesn't exist yet (e.g., unsaved file in an existing dir),
  -- reject any raw '..' segments and walk up to the deepest existing ancestor.
  if has_dotdot_segment(norm) then
    return nil, "unresolved_traversal"
  end

  local tails = {}
  local cursor = norm
  local depth = 0
  while cursor and depth < 64 do
    depth = depth + 1
    local parent, leaf = split_parent(cursor)
    if not parent or not leaf then
      break
    end
    if leaf == "." or leaf == ".." then
      return nil, "unresolved_traversal"
    end
    -- If this intermediate segment exists as a broken symlink (lstat succeeds but realpath fails),
    -- reject it rather than pretending it is a harmless missing file.
    if uv.fs_lstat then
      local lst = uv.fs_lstat(cursor)
      if lst and lst.type == "link" then
        return nil, "broken_symlink"
      end
    end
    table.insert(tails, 1, leaf)
    local resolved_parent = uv.fs_realpath(parent)
    if resolved_parent then
      local base = M.normalize_path(resolved_parent)
      if not base then
        return nil, "unresolved_path"
      end
      local joined = base
      for _, seg in ipairs(tails) do
        if joined:sub(-1) == "/" then
          joined = joined .. seg
        else
          joined = joined .. "/" .. seg
        end
      end
      state.realpath_cache[norm] = joined
      return joined, nil
    end
    cursor = parent
  end

  if opts.allow_virtual_windows and is_windows_style_path(norm) and not has_dotdot_segment(norm) then
    return norm, nil
  end

  return nil, "unresolved_path"
end

--- Async realpath resolver: marks path pending while unresolved so policy denies in-flight lookups.
function M.resolve_realpath_async(path, cb)
  cb = cb or function() end
  local norm = M.normalize_path(path)
  if not norm then
    cb(nil, "invalid_path")
    return
  end
  local uv = vim and vim.uv
  if not (uv and uv.fs_realpath) then
    local c, err = M.canonicalize_path(norm)
    cb(c, err)
    return
  end

  state.pending_paths[norm] = true
  uv.fs_realpath(norm, function(err, resolved)
    vim.schedule(function()
      state.pending_paths[norm] = nil
      if not err and resolved then
        local c = M.normalize_path(resolved)
        if c then
          state.realpath_cache[norm] = c
          cb(c, nil)
          return
        end
      end
      local fallback, ferr = M.canonicalize_path(norm)
      cb(fallback, ferr)
    end)
  end)
end

function M.mark_path_pending(path, is_pending)
  local norm = M.normalize_path(path)
  if not norm then
    return
  end
  if is_pending then
    state.pending_paths[norm] = true
  else
    state.pending_paths[norm] = nil
  end
  bump_version()
end

--- Strict directory-boundary containment check (sibling paths like /a/app-work NEVER match /a/app).
function M.is_path_within(candidate, root)
  local nc = M.normalize_path(candidate)
  local nr = M.normalize_path(root)
  if not nc or not nr then
    return false
  end
  if is_windows_host() or is_windows_style_path(nc) or is_windows_style_path(nr) then
    nc = nc:lower()
    nr = nr:lower()
  end
  if nc == nr then
    return true
  end
  if nr:sub(-1) == "/" then
    return nc:sub(1, #nr) == nr
  end
  return nc:sub(1, #nr + 1) == (nr .. "/")
end

--- Salted per-installation hash of a normalized root (zero raw path disclosure).
function M.project_hash(root)
  local input = ""
  if type(root) == "string" and root ~= "" then
    local canon = M.canonicalize_path(root)
    input = canon or M.normalize_path(root) or "unknown"
  else
    input = "unknown"
  end
  local salted = M.installation_id() .. "::" .. input
  local cached = state.project_hash_cache[salted]
  if cached then
    return cached
  end
  local out
  if vim and vim.fn and vim.fn.sha256 then
    local ok, h = pcall(vim.fn.sha256, salted)
    if ok and type(h) == "string" and #h >= 12 then
      out = h:sub(1, 12):lower()
    end
  end
  if not out then
    local hash = 5381
    for i = 1, #salted do
      hash = ((hash * 33) + salted:byte(i)) % 4294967296
    end
    out = string.format("%012x", hash)
  end
  state.project_hash_cache[salted] = out
  return out
end

-- ==================== USER-OWNED PERSONAL ROOTS & ORIGIN AUTHORITY ====================

local function default_policy_file()
  if state.policy_file_override then
    return state.policy_file_override
  end
  local env_path = M.get_setting("COACH_POLICY_PATH")
  if env_path then
    return env_path
  end
  return join_path(coach_data_dir(), "policy.json")
end

local function resolve_default_home_root()
  if state.default_home_resolved then
    return state.default_home_root
  end
  state.default_home_resolved = true
  local raw = nil
  if vim and vim.uv and vim.uv.os_homedir then
    local ok, h = pcall(vim.uv.os_homedir)
    if ok and type(h) == "string" and h ~= "" then
      raw = h
    end
  end
  if (not raw or raw == "") and vim and vim.fn and vim.fn.expand then
    local ok, h = pcall(vim.fn.expand, "~")
    if ok and type(h) == "string" and h ~= "" and h ~= "~" then
      raw = h
    end
  end
  if not raw or raw == "" then
    state.default_home_root = nil
    return nil
  end
  local canon = M.canonicalize_path(raw, { allow_virtual_windows = true })
  state.default_home_root = canon or M.normalize_path(raw)
  return state.default_home_root
end

local function effective_personal_roots()
  if state.personal_roots_explicit then
    return state.personal_roots
  end
  local home = resolve_default_home_root()
  if home then
    return { home }
  end
  return {}
end

local function same_root_path(a, b)
  local ca = M.canonicalize_path(a, { allow_virtual_windows = true }) or M.normalize_path(a)
  local cb = M.canonicalize_path(b, { allow_virtual_windows = true }) or M.normalize_path(b)
  if not ca or not cb then
    return false
  end
  if is_windows_host() or is_windows_style_path(ca) or is_windows_style_path(cb) then
    return ca:lower() == cb:lower()
  end
  return ca == cb
end

function M.get_policy_file()
  return default_policy_file()
end

function M.load_policy_file(opts)
  opts = opts or {}
  if state.policy_file_loaded and not opts.force then
    return
  end
  state.policy_file_loaded = true
  local path = opts.path or default_policy_file()
  local f = io.open(path, "r")
  if not f then
    return
  end
  local content = f:read("*a")
  f:close()
  local ok, data = json_decode(content)
  if not ok or type(data) ~= "table" then
    return
  end
  if type(data.personal_roots) == "table" then
    state.personal_roots_explicit = true
    state.personal_roots = {}
    for _, r in ipairs(data.personal_roots) do
      if type(r) == "string" and r ~= "" then
        table.insert(state.personal_roots, r)
      end
    end
  end
  -- Legacy employer_roots key is intentionally ignored (never read as personal, never errors).
  if type(data.trusted_ai_bases) == "table" then
    state.trusted_ai_bases = {}
    for _, b in ipairs(data.trusted_ai_bases) do
      if type(b) == "string" and b ~= "" then
        state.trusted_ai_bases[(b:gsub("/+$", ""))] = true
      end
    end
  end
end

function M.set_policy_file(path)
  state.policy_file_override = path
  state.policy_file_loaded = false
  state.personal_roots = {}
  state.personal_roots_explicit = false
  state.trusted_ai_bases = {}
  bump_version()
end

function M.get_personal_roots()
  M.load_policy_file()
  local src = effective_personal_roots()
  local out = {}
  for _, r in ipairs(src) do
    table.insert(out, r)
  end
  return out
end

function M.set_personal_roots(roots)
  state.policy_file_loaded = true
  state.personal_roots_explicit = true
  state.personal_roots = {}
  for _, r in ipairs(roots or {}) do
    if type(r) == "string" and r ~= "" then
      table.insert(state.personal_roots, r)
    end
  end
  bump_version()
end

local function materialize_personal_roots()
  M.load_policy_file()
  if not state.personal_roots_explicit then
    local eff = effective_personal_roots()
    state.personal_roots = {}
    for _, r in ipairs(eff) do
      table.insert(state.personal_roots, r)
    end
    state.personal_roots_explicit = true
  end
end

function M.add_personal_root(root)
  materialize_personal_roots()
  if type(root) ~= "string" or root == "" then
    return false, "invalid_root"
  end
  local canon = M.canonicalize_path(root, { allow_virtual_windows = true })
  local stored = canon or M.normalize_path(root)
  if not stored then
    return false, "invalid_root"
  end
  for _, existing in ipairs(state.personal_roots) do
    if same_root_path(existing, stored) then
      return true, stored
    end
  end
  table.insert(state.personal_roots, stored)
  bump_version()
  return true, stored
end

function M.remove_personal_root(root)
  materialize_personal_roots()
  if type(root) ~= "string" or root == "" then
    return false, "invalid_root"
  end
  local removed = false
  local kept = {}
  for _, existing in ipairs(state.personal_roots) do
    if same_root_path(existing, root) then
      removed = true
    else
      table.insert(kept, existing)
    end
  end
  if removed then
    state.personal_roots = kept
    bump_version()
  end
  return removed, nil
end

local function encode_json_string_array(arr)
  if not arr or #arr == 0 then
    return "[]"
  end
  local ok, enc = json_encode(arr)
  if not ok then
    return nil
  end
  return enc
end

function M.save_policy_file(opts)
  opts = opts or {}
  materialize_personal_roots()
  local path = opts.path or default_policy_file()
  local parent = split_parent(M.normalize_path(path) or path)
  if parent and parent ~= "" and vim and vim.fn and vim.fn.mkdir then
    pcall(vim.fn.mkdir, parent, "p")
  end

  local bases = {}
  for b, ok in pairs(state.trusted_ai_bases) do
    if ok == true and type(b) == "string" and b ~= "" then
      table.insert(bases, b)
    end
  end
  table.sort(bases)

  local pr_json = encode_json_string_array(state.personal_roots)
  local tb_json = encode_json_string_array(bases)
  if not pr_json or not tb_json then
    return false, "policy_encode_failed"
  end
  local payload = string.format('{\n  "personal_roots": %s,\n  "trusted_ai_bases": %s\n}\n', pr_json, tb_json)

  local pid = (vim and vim.uv and vim.uv.os_getpid and vim.uv.os_getpid()) or 0
  local tmp = path .. "." .. tostring(pid) .. "." .. random_hex(4) .. ".tmp"
  local f = io.open(tmp, "w")
  if not f then
    return false, "policy_write_failed"
  end
  local ok_w = f:write(payload)
  local ok_fl = f:flush()
  local ok_cl = f:close()
  if not ok_w or not ok_fl or not ok_cl then
    pcall(os.remove, tmp)
    return false, "policy_write_failed"
  end

  local ok_ren = os.rename(tmp, path)
  if not ok_ren then
    pcall(os.remove, path)
    ok_ren = os.rename(tmp, path)
  end
  if not ok_ren then
    pcall(os.remove, tmp)
    return false, "policy_rename_failed"
  end
  return true, path
end

local function expand_user_path(raw_path)
  if type(raw_path) ~= "string" then
    return nil
  end
  local trimmed = trim(raw_path)
  if trimmed == "" then
    return nil
  end
  if vim and vim.fn and vim.fn.expand and trimmed:sub(1, 1) == "~" then
    trimmed = vim.fn.expand(trimmed)
  end
  if vim and vim.fn and vim.fn.fnamemodify and not is_windows_style_path(trimmed) and trimmed:sub(1, 1) ~= "/" then
    trimmed = vim.fn.fnamemodify(trimmed, ":p")
  end
  return trimmed
end

function M.trust_root(raw_path, opts)
  opts = opts or {}
  local expanded = expand_user_path(raw_path)
  if not expanded then
    return false, "invalid_path", nil
  end
  local canon, cerr = M.canonicalize_path(expanded, { allow_virtual_windows = true })
  if not canon then
    return false, cerr or "unresolved_path", nil
  end
  local ok_add, added_or_err = M.add_personal_root(canon)
  if not ok_add then
    return false, added_or_err, nil
  end
  local ok_save, path_or_err = M.save_policy_file(opts)
  if not ok_save then
    return false, path_or_err, nil
  end
  return true, canon, path_or_err
end

function M.untrust_root(raw_path, opts)
  opts = opts or {}
  local target = raw_path
  if not target or trim(target) == "" then
    local cur = M.classify_origin({ bufnr = vim and vim.api and vim.api.nvim_get_current_buf() or nil })
    target = cur.canonical_root or (vim and vim.fn and vim.fn.getcwd and vim.fn.getcwd())
  end
  local expanded = expand_user_path(target)
  if not expanded then
    return false, "invalid_path", nil
  end
  local canon = M.canonicalize_path(expanded, { allow_virtual_windows = true }) or M.normalize_path(expanded)
  local removed = M.remove_personal_root(canon)
  if not removed then
    return false, "root_not_found", M.get_policy_file()
  end
  local ok_save, path_or_err = M.save_policy_file(opts)
  if not ok_save then
    return false, path_or_err, nil
  end
  return true, canon, path_or_err
end

function M.format_denial_reason(reason)
  local r = tostring(reason or "denied")
  if r == "denied_origin:unknown" then
    return r .. " (path is outside your personal roots; run :CoachRoot <dir> to trust it)"
  end
  return r
end

function M.coach_root_status(opts)
  opts = opts or {}
  M.load_policy_file()
  local bufnr = opts.bufnr or (vim and vim.api and vim.api.nvim_get_current_buf() or nil)
  local cls = M.classify_origin({ bufnr = bufnr, path = opts.path })
  local roots = M.get_personal_roots()
  local pfile = M.get_policy_file()
  local file_exists = (io.open(pfile, "r") ~= nil)
  local source_lbl = state.personal_roots_explicit and "explicit" or "default (home directory)"
  local lines = {
    "Coach Personal Roots (" .. source_lbl .. ")",
    "Policy file: " .. tostring(pfile) .. (file_exists and "" or " (not created yet)"),
    "Trusted roots (" .. tostring(#roots) .. "):",
  }
  if #roots == 0 then
    table.insert(lines, "  (none)")
  else
    for _, r in ipairs(roots) do
      table.insert(lines, "  - " .. tostring(r))
    end
  end
  local buf_lbl = cls.canonical_path or "(unnamed buffer)"
  table.insert(
    lines,
    string.format(
      "Current buffer: %s -> %s (mode: %s%s)",
      buf_lbl,
      tostring(cls.root_class),
      tostring(cls.mode),
      cls.reason and (", " .. tostring(cls.reason)) or ""
    )
  )
  return table.concat(lines, "\n"), {
    policy_file = pfile,
    explicit = state.personal_roots_explicit,
    personal_roots = roots,
    classification = cls,
  }
end

function M.register_commands()
  if not (vim and vim.api and vim.api.nvim_create_user_command) then
    return
  end

  vim.api.nvim_create_user_command("CoachRoot", function(cmd)
    local arg = trim(cmd.args or "")
    if arg == "" then
      local report = M.coach_root_status()
      vim.notify(report, vim.log.levels.INFO, { title = "Coach Policy" })
      return
    end
    local remove_arg = arg:match("^remove%s+(.+)$")
    if remove_arg then
      local ok, res, pfile = M.untrust_root(remove_arg)
      if not ok then
        vim.notify("CoachRoot remove: " .. tostring(res), vim.log.levels.WARN, { title = "Coach Policy" })
      else
        vim.notify(
          "CoachRoot: removed " .. tostring(res) .. " (saved to " .. tostring(pfile) .. ")",
          vim.log.levels.INFO,
          { title = "Coach Policy" }
        )
      end
      return
    end
    local ok, res, pfile = M.trust_root(arg)
    if not ok then
      vim.notify("CoachRoot: failed to trust path (" .. tostring(res) .. ")", vim.log.levels.ERROR, { title = "Coach Policy" })
    else
      vim.notify(
        "CoachRoot: trusted " .. tostring(res) .. " (saved to " .. tostring(pfile) .. ")",
        vim.log.levels.INFO,
        { title = "Coach Policy" }
      )
    end
  end, {
    nargs = "?",
    complete = "dir",
    desc = "Show personal roots or trust a directory (or :CoachRoot remove <dir>)",
  })

  vim.api.nvim_create_user_command("CoachRootUntrust", function(cmd)
    local arg = trim(cmd.args or "")
    local ok, res, pfile = M.untrust_root(arg ~= "" and arg or nil)
    if not ok then
      vim.notify("CoachRootUntrust: " .. tostring(res), vim.log.levels.WARN, { title = "Coach Policy" })
    else
      vim.notify(
        "CoachRootUntrust: removed " .. tostring(res) .. " (saved to " .. tostring(pfile) .. ")",
        vim.log.levels.INFO,
        { title = "Coach Policy" }
      )
    end
  end, {
    nargs = "?",
    complete = "dir",
    desc = "Remove a personal root and persist policy.json",
  })
end

function M.trust_ai_base(base)
  if type(base) == "string" and base ~= "" then
    state.trusted_ai_bases[(base:gsub("/+$", ""))] = true
    bump_version()
  end
end

function M.set_root_mode_override(root, mode)
  local canon = M.canonicalize_path(root)
  if not canon then
    return false, "unresolved_root"
  end
  if mode == nil or mode == "auto" then
    state.root_mode_overrides[canon] = nil
    bump_version()
    return true, nil
  end
  if mode ~= "study" and mode ~= "work" then
    return false, "invalid_mode"
  end
  state.root_mode_overrides[canon] = mode
  bump_version()
  return true, nil
end

function M.get_policy_version()
  return state.policy_version
end

function M.reset()
  state.policy_version = state.policy_version + 1
  state.settings_loaded = false
  state.secrets_path_override = nil
  state.file_settings = {}
  state.policy_file_loaded = false
  state.policy_file_override = nil
  state.personal_roots = {}
  state.personal_roots_explicit = false
  state.default_home_resolved = false
  state.default_home_root = nil
  state.trusted_ai_bases = {}
  state.root_mode_overrides = {}
  state.session_mode_override = nil
  state.plane_mode_override = nil
  state.pending_paths = {}
  state.realpath_cache = {}
  state.project_hash_cache = {}
  state.installation_id_cache = nil
  state.installation_id_dir = nil
  state.session_id = nil
  state.id_seq = 0
end

function M.set_session_mode_override(mode)
  if mode == nil or mode == "auto" then
    state.session_mode_override = nil
    bump_version()
    return true, nil
  end
  if mode ~= "study" and mode ~= "work" then
    return false, "Mode must be 'study', 'work', or 'auto'"
  end
  state.session_mode_override = mode
  bump_version()
  return true, nil
end

function M.get_session_mode_override()
  return state.session_mode_override
end

local function dir_exists_marker(dir, markers)
  local uv = vim and vim.uv
  for _, m in ipairs(markers or DEFAULT_STUDY_MARKERS) do
    local p = join_path(dir, m)
    if uv and uv.fs_stat then
      if uv.fs_stat(p) ~= nil then
        return true
      end
    elseif vim and vim.fn and vim.fn.filereadable and vim.fn.filereadable(p) == 1 then
      return true
    end
  end
  return false
end

--- Walk upward from target_dir to stop_root (inclusive) looking for study markers.
--- A repository marker can only tighten policy to "study", never expand permissions.
local function has_study_marker(canonical_path, stop_root, markers)
  if not canonical_path then
    return false
  end
  local uv = vim and vim.uv
  local cur = canonical_path
  if uv and uv.fs_stat then
    local st = uv.fs_stat(cur)
    if st and st.type ~= "directory" then
      local parent = split_parent(cur)
      cur = parent or cur
    end
  end

  local depth = 0
  while cur and depth < 64 do
    depth = depth + 1
    if dir_exists_marker(cur, markers) then
      return true
    end
    if stop_root and M.normalize_path(cur) == M.normalize_path(stop_root) then
      break
    end
    local parent = split_parent(cur)
    if not parent or parent == cur then
      break
    end
    if stop_root and not M.is_path_within(parent, stop_root) then
      break
    end
    cur = parent
  end
  return false
end

local function resolve_buf_path(bufnr)
  if type(bufnr) ~= "number" or not (vim and vim.api and vim.api.nvim_buf_is_valid) then
    return nil
  end
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if type(name) == "string" and name ~= "" then
    return name
  end
  return nil
end

local function match_configured_roots(canonical_target, root_list)
  local best = nil
  for _, raw_root in ipairs(root_list or {}) do
    local c_root = M.canonicalize_path(raw_root)
    if c_root and M.is_path_within(canonical_target, c_root) then
      if not best or #c_root > #best then
        best = c_root
      end
    end
  end
  return best
end

--- Classify a path/buffer/project_root into root_class and effective mode.
--- root_class: "personal" | "unknown" | "unresolved"
function M.classify_origin(opts)
  M.load_policy_file()
  opts = opts or {}

  local raw_path = opts.path or opts.project_root
  local bufnr = opts.bufnr
  if (not raw_path or raw_path == "") and type(bufnr) == "number" then
    raw_path = resolve_buf_path(bufnr)
  end

  if type(raw_path) ~= "string" or raw_path == "" then
    return {
      root_class = "unknown",
      mode = "study",
      canonical_path = nil,
      canonical_root = nil,
      reason = "missing_origin",
    }
  end

  local norm = M.normalize_path(raw_path)
  if not norm then
    return {
      root_class = "unresolved",
      mode = "study",
      canonical_path = nil,
      canonical_root = nil,
      reason = "invalid_path",
    }
  end

  if state.pending_paths[norm] then
    return {
      root_class = "unresolved",
      mode = "study",
      canonical_path = nil,
      canonical_root = nil,
      reason = "pending_realpath",
    }
  end

  local canon_path, cerr = M.canonicalize_path(norm)
  if not canon_path then
    return {
      root_class = "unresolved",
      mode = "study",
      canonical_path = nil,
      canonical_root = nil,
      reason = cerr or "unresolved_path",
    }
  end

  local personal_match = match_configured_roots(canon_path, effective_personal_roots())
  if not personal_match then
    return {
      root_class = "unknown",
      mode = "study",
      canonical_path = canon_path,
      canonical_root = nil,
      reason = "unknown_root",
    }
  end

  -- Personal root matched! Determine effective mode (study markers tighten policy only).
  local effective_mode = "work"
  if has_study_marker(canon_path, personal_match, opts.study_markers) then
    effective_mode = "study"
  end

  local root_override = state.root_mode_overrides[personal_match]
  if root_override == "study" then
    effective_mode = "study"
  elseif root_override == "work" then
    -- Explicit per-root session override on an already-authorized personal root.
    effective_mode = "work"
  elseif state.session_mode_override == "study" then
    -- Session-wide study override tightens policy (never expands unknown/study-marked roots).
    effective_mode = "study"
  end

  -- Explicit per-call study tightening (never inherit stale global detected_mode from another root).
  if opts.mode == "study" then
    effective_mode = "study"
  end

  return {
    root_class = "personal",
    mode = effective_mode,
    canonical_path = canon_path,
    canonical_root = personal_match,
    reason = nil,
  }
end

--- Derive effective coach mode ("study" | "work") from an already-computed origin/classification
--- table without re-running `classify_origin()` or redundant filesystem walks.
function M.resolve_mode_from_origin(cls, opts)
  opts = opts or {}
  if opts.mode == "study" then
    return "study"
  end
  if type(cls) ~= "table" then
    return M.resolve_mode(opts)
  end

  if cls.root_class == "personal" then
    if not opts.ignore_session_override and state.session_mode_override == "study" then
      return "study"
    end
    if not opts.ignore_session_override and state.session_mode_override == "work" and not state.root_mode_overrides[cls.canonical_root] then
      -- classify_origin already set cls.mode = "study" iff a study marker was present (or opts.mode == "study").
      if cls.mode ~= "study" then
        return "work"
      end
    end
    return cls.mode
  end

  if cls.canonical_path and has_study_marker(cls.canonical_path, nil, opts.study_markers) then
    return "study"
  end

  if cls.canonical_path then
    local direct_override = state.root_mode_overrides[cls.canonical_path]
    if direct_override == "study" or direct_override == "work" then
      return direct_override
    end
  end

  if not opts.ignore_session_override and (state.session_mode_override == "study" or state.session_mode_override == "work") then
    return state.session_mode_override
  end

  if opts.mode == "work" then
    return "work"
  end

  return "study"
end

--- Resolve effective coach mode ("study" | "work") for a buffer/path/root without
--- relying on any sticky global detected_mode.
--- NOTE: A session/local mode override NEVER grants AI/network/export permission on
--- unknown/unresolved roots (those gates check classify_origin().root_class == "personal").
function M.resolve_mode(opts)
  opts = opts or {}
  if type(opts) == "number" then
    opts = { bufnr = opts }
  end

  -- Explicit per-call study tightening always wins.
  if opts.mode == "study" then
    return "study"
  end

  local raw_path = opts.path or opts.project_root
  local bufnr = opts.bufnr
  if (not raw_path or raw_path == "") and type(bufnr) == "number" then
    raw_path = resolve_buf_path(bufnr)
  end
  if (not raw_path or raw_path == "") and bufnr == nil and vim and vim.api then
    local cur = vim.api.nvim_get_current_buf()
    local name = vim.api.nvim_buf_get_name(cur)
    if name ~= "" then
      bufnr = cur
      raw_path = name
    end
  end

  local cls = M.classify_origin({
    bufnr = bufnr,
    path = raw_path,
    mode = opts.mode,
    study_markers = opts.study_markers,
  })

  return M.resolve_mode_from_origin(cls, opts)
end

-- ==================== ASSISTANCE & DISCLOSURE POLICY (P05) ====================

M.ASSISTANCE_RANK = ASSISTANCE_RANK
M.STUDY_REFUSAL_MSG = STUDY_REFUSAL_MSG

--- Monotonic join of two assistance states (unobserved < unknown < hint < assisted).
--- Never lowers assistance.
function M.max_assistance(a, b)
  local ra = ASSISTANCE_RANK[a]
  local rb = ASSISTANCE_RANK[b]
  if ra == nil and rb == nil then
    return "unobserved"
  end
  if ra == nil then
    return b
  end
  if rb == nil then
    return a
  end
  return (rb > ra) and b or a
end

--- Map a disclosure/event kind to its minimum assistance floor.
function M.assistance_for_disclosure(kind, opts)
  opts = opts or {}
  if kind == "l0" or kind == "surface" or kind == "unassisted_l1" then
    return "unobserved"
  end
  if kind == "cued_l1" or kind == "diagnostic_l1" then
    return "hint"
  end
  if kind == "l1" then
    return opts.cued and "hint" or "unobserved"
  end
  if
    kind == "l2"
    or kind == "l3"
    or kind == "l4"
    or kind == "l5"
    or kind == "docs"
    or kind == "passage"
    or kind == "code_action_fix"
    or kind == "supplied_solution"
    or kind == "bypass"
  then
    return "assisted"
  end
  if kind == "record_lost" or kind == "pending_write" then
    return "unknown"
  end
  return "unknown"
end

--- Neovim practice traces NEVER confer independent Prove credit (Studio owns Prove).
function M.independent_credit_allowed()
  return false
end

--- Centralized disclosure authorization for L0..L5, docs, passages, bypasses, and cache hits.
function M.authorize_disclosure(ep, target_level, opts)
  opts = opts or {}
  if type(ep) ~= "table" then
    return {
      allowed = false,
      status = "invalid_episode",
      reason = "invalid_episode",
      message = "Episode table required",
    }
  end

  local lvl = tonumber(target_level)
  if not lvl or math.floor(lvl) ~= lvl or lvl < 0 or lvl > 5 then
    return {
      allowed = false,
      status = "invalid_level",
      reason = "invalid_level",
      message = "Target level must be 0..5",
    }
  end

  if opts.origin ~= nil then
    local ok_o, oerr = M.verify_origin(opts.origin, { check_tick = opts.check_tick })
    if not ok_o then
      return {
        allowed = false,
        status = "origin_drift",
        reason = oerr or "origin_drift",
        message = "Disclosure cancelled due to origin/policy drift (" .. tostring(oerr) .. ").",
      }
    end
  end

  local mode = opts.mode
  if mode ~= "study" and mode ~= "work" then
    if type(opts.origin) == "table" and (opts.origin.mode == "study" or opts.origin.mode == "work") then
      mode = opts.origin.mode
    else
      local has_real_location = (type(ep.project_root) == "string" and ep.project_root ~= "")
        or (type(ep.canonical_root) == "string" and ep.canonical_root ~= "")
        or (type(ep.bufnr) == "number" and resolve_buf_path(ep.bufnr) ~= nil)
      if has_real_location then
        local live_mode = M.resolve_mode({
          bufnr = ep.bufnr,
          path = ep.project_root or ep.canonical_root,
        })
        -- Live policy can always tighten a cached work episode to study; never trust stale ep.mode="work".
        if live_mode == "study" or ep.mode == "study" then
          mode = "study"
        else
          mode = live_mode
        end
      elseif state.session_mode_override == "study" then
        mode = "study"
      elseif ep.mode == "study" or ep.mode == "work" then
        mode = ep.mode
      else
        mode = M.resolve_mode({ bufnr = ep.bufnr, path = ep.project_root })
      end
    end
  end

  -- Study mode enforcement (even on cache hit).
  if mode == "study" then
    if opts.bypass == true or lvl >= 5 then
      return {
        allowed = false,
        status = "refused_study_mode",
        reason = "refused_study_mode",
        mode = mode,
        message = STUDY_REFUSAL_MSG,
      }
    end
    if lvl == 4 then
      local rule = opts.rule
      if not rule then
        local ok_r, rules_mod = pcall(require, "coach.rules")
        if ok_r and rules_mod and rules_mod.get then
          rule = rules_mod.get(ep.rule_id)
        end
      end
      if not (rule and rule.allow_skeleton == true) then
        return {
          allowed = false,
          status = "refused_study_mode",
          reason = "refused_study_mode",
          mode = mode,
          message = STUDY_REFUSAL_MSG,
        }
      end
    end
  end

  -- L4 requires a committed attempt or explicit skip when attempt gate is enforced.
  if lvl == 4 and opts.enforce_attempt_gate == true then
    local has_attempt = ep.first_attempt ~= nil or (ep.attempt_count or ep.attempts or 0) > 0
    local has_skip = ep.skipped == true or ep.attempt_state == "skipped"
    if not has_attempt and not has_skip then
      return {
        allowed = false,
        status = "requires_attempt_or_skip",
        reason = "requires_attempt_or_skip",
        mode = mode,
        message = "Commit a prediction or explicitly skip before requesting an L4 sketch.",
      }
    end
  end

  -- L5 / bypass requires affirmative confirmation (even on cache hit) when enforced.
  if (lvl == 5 or opts.bypass == true) and opts.require_confirmation == true and opts.confirmed ~= true then
    return {
      allowed = false,
      status = "requires_confirmation",
      reason = "requires_confirmation",
      mode = mode,
      message = "L5 worked answer / direct escape requires affirmative confirmation (even on cache hit).",
    }
  end

  return {
    allowed = true,
    status = "allowed",
    reason = nil,
    mode = mode,
    level = lvl,
    message = nil,
  }
end

function M.is_valid_topic_id(tid)
  return type(tid) == "string" and ALLOWED_TOPIC_IDS[tid] == true
end

function M.is_valid_unit_id(uid)
  return type(uid) == "string" and ALLOWED_UNIT_IDS[uid] == true
end

function M.topic_id_for_rule(rule_id, rule)
  if type(rule) == "table" and type(rule.blind_spot_tags) == "table" then
    for _, tag in ipairs(rule.blind_spot_tags) do
      if ALLOWED_TOPIC_IDS[tag] then
        return tag
      end
    end
  end
  if type(rule_id) == "string" and RULE_DEFAULT_TOPICS[rule_id] then
    return RULE_DEFAULT_TOPICS[rule_id]
  end
  return "general"
end

--- Capture origin snapshot BEFORE any async lookup (LSP hover, definition, HTTP, etc.).
function M.capture_origin(opts)
  opts = opts or {}
  local bufnr = opts.bufnr
  if bufnr == nil and opts.path == nil and opts.project_root == nil and vim and vim.api then
    bufnr = vim.api.nvim_get_current_buf()
  end

  local buf_name = nil
  local changedtick = nil
  if type(bufnr) == "number" and vim and vim.api and vim.api.nvim_buf_is_valid(bufnr) then
    buf_name = vim.api.nvim_buf_get_name(bufnr)
    changedtick = vim.api.nvim_buf_get_changedtick(bufnr)
  end

  local raw_path = opts.path or opts.project_root or (buf_name ~= "" and buf_name or nil)
  local cls = M.classify_origin({
    bufnr = bufnr,
    path = raw_path,
    mode = opts.mode,
    study_markers = opts.study_markers,
  })

  local selection_hash = nil
  if type(opts.selection) == "string" and vim and vim.fn and vim.fn.sha256 then
    selection_hash = vim.fn.sha256(opts.selection)
  end

  return {
    bufnr = bufnr,
    buf_name = buf_name,
    raw_path = raw_path,
    canonical_path = cls.canonical_path,
    canonical_root = cls.canonical_root,
    root_class = cls.root_class,
    mode = cls.mode,
    reason = cls.reason,
    changedtick = changedtick,
    selection_hash = selection_hash,
    policy_version = state.policy_version,
  }
end

--- Re-verify a previously captured origin before dispatch, persistence, or reveal.
--- Catches buffer renames, root changes, repointed symlinks/junctions, policy/mode flips, and tick drift.
function M.verify_origin(origin, opts)
  opts = opts or {}
  if type(origin) ~= "table" then
    return false, "missing_origin"
  end
  if origin.policy_version ~= state.policy_version then
    return false, "policy_changed"
  end

  local cur_path = origin.raw_path
  if type(origin.bufnr) == "number" and vim and vim.api then
    if not vim.api.nvim_buf_is_valid(origin.bufnr) then
      return false, "origin_buffer_unloaded"
    end
    local now_name = vim.api.nvim_buf_get_name(origin.bufnr)
    if origin.buf_name ~= nil and now_name ~= origin.buf_name then
      return false, "origin_root_drift"
    end
    if opts.check_tick and origin.changedtick ~= nil then
      if vim.api.nvim_buf_get_changedtick(origin.bufnr) ~= origin.changedtick then
        return false, "origin_selection_drift"
      end
    end
    if not cur_path or cur_path == "" then
      cur_path = now_name
    end
  end

  -- Re-resolve realpath from scratch (catches repointed symlinks/junctions).
  local now_cls = M.classify_origin({
    bufnr = origin.bufnr,
    path = cur_path,
    mode = opts.mode,
  })

  if now_cls.root_class ~= origin.root_class then
    return false, "origin_root_drift"
  end
  if now_cls.canonical_path ~= origin.canonical_path then
    return false, "origin_root_drift"
  end
  if now_cls.canonical_root ~= origin.canonical_root then
    return false, "origin_root_drift"
  end
  if now_cls.mode ~= origin.mode then
    return false, "origin_mode_drift"
  end
  return true, nil
end

-- ==================== STRICT URL PARSING & DESTINATION CLASSIFICATION ====================

local function is_valid_ipv4_127(host)
  local a, b, c, d = host:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then
    return false
  end
  a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
  return a == 127 and b >= 0 and b <= 255 and c >= 0 and c <= 255 and d >= 0 and d <= 255
end

function M.is_loopback_host(host)
  if type(host) ~= "string" or host == "" then
    return false
  end
  local h = host:lower()
  if h == "localhost" or h == "::1" or h == "0:0:0:0:0:0:0:1" then
    return true
  end
  return is_valid_ipv4_127(h)
end

--- Strict RFC-safe HTTP(S) URL parser that rejects userinfo (@), backslashes, percent-encoded
--- hosts, control chars, whitespace, bad ports, and '..' path traversal.
function M.parse_url(raw_url)
  if type(raw_url) ~= "string" or raw_url == "" then
    return nil, "empty_url"
  end
  if raw_url:find("[%s%c\\]") then
    return nil, "invalid_url_chars"
  end

  local scheme, rest = raw_url:match("^([A-Za-z][A-Za-z0-9+%.%-]*)://(.+)$")
  if not scheme or not rest then
    return nil, "missing_scheme"
  end
  scheme = scheme:lower()
  if scheme ~= "http" and scheme ~= "https" then
    return nil, "unsupported_scheme"
  end

  local authority, path_and_more = rest:match("^([^/%?#]+)(.*)$")
  if not authority or authority == "" then
    return nil, "missing_authority"
  end

  -- Reject userinfo (@), encoded host (%), or invalid authority characters.
  if authority:find("@", 1, true) or authority:find("%", 1, true) then
    return nil, "forbidden_authority"
  end

  local host, port_str
  if authority:sub(1, 1) == "[" then
    host, port_str = authority:match("^%[([0-9a-fA-F:]+)%](.*)$")
    if not host then
      return nil, "invalid_ipv6_host"
    end
    if port_str ~= "" then
      port_str = port_str:match("^:(%d+)$")
      if not port_str then
        return nil, "invalid_port"
      end
    else
      port_str = nil
    end
  else
    host, port_str = authority:match("^([A-Za-z0-9%.%-]+):(%d+)$")
    if not host then
      host = authority:match("^([A-Za-z0-9%.%-]+)$")
      port_str = nil
    end
    if not host then
      return nil, "invalid_host"
    end
    if host:sub(1, 1) == "." or host:sub(-1) == "." or host:find("..", 1, true) then
      return nil, "invalid_host"
    end
  end

  host = host:lower()
  local port = nil
  if port_str then
    port = tonumber(port_str)
    if not port or port < 1 or port > 65535 then
      return nil, "invalid_port"
    end
  end

  local fragment = nil
  local before_frag = path_and_more
  local hash_idx = before_frag:find("#", 1, true)
  if hash_idx then
    fragment = before_frag:sub(hash_idx + 1)
    before_frag = before_frag:sub(1, hash_idx - 1)
  end

  local query = nil
  local path = before_frag
  local q_idx = before_frag:find("?", 1, true)
  if q_idx then
    query = before_frag:sub(q_idx + 1)
    path = before_frag:sub(1, q_idx - 1)
  end

  if path == "" then
    path = "/"
  end

  -- Reject path traversal segments (including percent-encoded %2e).
  local low_path = path:lower()
  if
    low_path:find("/../", 1, true)
    or low_path:match("/%.%.$")
    or low_path:find("/./", 1, true)
    or low_path:match("/%.$")
    or low_path:find("%2e", 1, true)
  then
    return nil, "path_traversal"
  end

  local default_port = (scheme == "https") and 443 or 80
  local effective_port = port or default_port
  local origin_host = host:find(":", 1, true) and ("[" .. host .. "]") or host
  local origin = scheme .. "://" .. origin_host .. ((port and port ~= default_port) and (":" .. tostring(port)) or "")

  return {
    scheme = scheme,
    host = host,
    port = port,
    effective_port = effective_port,
    path = path,
    query = query,
    fragment = fragment,
    origin = origin,
    raw = raw_url,
  }, nil
end

local function is_trusted_custom_ai_base(raw_base)
  local norm_base = tostring(raw_base or ""):gsub("/+$", "")
  if state.trusted_ai_bases[norm_base] then
    return true
  end
  local env_trusted = M.get_setting("AI_TRUSTED_BASES")
  if env_trusted then
    for item in env_trusted:gmatch("[^,]+") do
      if trim(item):gsub("/+$", "") == norm_base then
        return true
      end
    end
  end
  return false
end

--- Classify an AI API base + endpoint path.
--- ONLY exact https://openrouter.ai/api/v1/chat/completions receives OPENROUTER_API_KEY.
function M.classify_ai_destination(api_base, endpoint_path)
  endpoint_path = endpoint_path or "/chat/completions"
  local clean_base = tostring(api_base or ""):gsub("/+$", "")
  local parsed_base, berr = M.parse_url(clean_base)
  if not parsed_base then
    return {
      kind = "untrusted",
      allowed = false,
      send_openrouter_key = false,
      force_local_model = false,
      bill_paid = false,
      reason = "invalid_ai_base:" .. tostring(berr),
    }
  end

  if parsed_base.query ~= nil or parsed_base.fragment ~= nil then
    return {
      kind = "untrusted",
      allowed = false,
      send_openrouter_key = false,
      force_local_model = false,
      bill_paid = false,
      reason = "ai_base_query_or_fragment_forbidden",
    }
  end

  local full_url = clean_base .. endpoint_path
  local parsed_full, ferr = M.parse_url(full_url)
  if not parsed_full or parsed_full.query ~= nil or parsed_full.fragment ~= nil then
    return {
      kind = "untrusted",
      allowed = false,
      send_openrouter_key = false,
      force_local_model = false,
      bill_paid = false,
      reason = "invalid_ai_url:" .. tostring(ferr),
    }
  end

  -- 1. Exact OpenRouter cloud destination (strict scheme, host, port, and exact path).
  local base_path_norm = parsed_base.path:gsub("/+$", "")
  if
    parsed_full.scheme == "https"
    and parsed_full.host == EXACT_OPENROUTER_HOST
    and parsed_full.effective_port == 443
    and base_path_norm == EXACT_OPENROUTER_BASE_PATH
    and parsed_full.path == EXACT_OPENROUTER_CHAT_PATH
  then
    return {
      kind = "openrouter_cloud",
      allowed = true,
      send_openrouter_key = true,
      force_local_model = false,
      bill_paid = true,
      url = full_url,
      parsed = parsed_full,
      reason = nil,
    }
  end

  -- 2. Approved loopback base (127.0.0.1, localhost, [::1]) — never sends cloud credentials,
  --    forces AI_LOCAL_MODEL, never bills paid spend.
  if M.is_loopback_host(parsed_full.host) then
    return {
      kind = "loopback",
      allowed = true,
      send_openrouter_key = false,
      force_local_model = true,
      bill_paid = false,
      url = full_url,
      parsed = parsed_full,
      reason = nil,
    }
  end

  -- 3. Custom non-loopback base: requires https + explicit trust, NEVER sends OpenRouter key.
  if parsed_full.scheme == "https" and is_trusted_custom_ai_base(clean_base) then
    return {
      kind = "trusted_custom",
      allowed = true,
      send_openrouter_key = false,
      force_local_model = false,
      bill_paid = false,
      url = full_url,
      parsed = parsed_full,
      reason = nil,
    }
  end

  return {
    kind = "untrusted",
    allowed = false,
    send_openrouter_key = false,
    force_local_model = false,
    bill_paid = false,
    url = full_url,
    parsed = parsed_full,
    reason = "untrusted_ai_destination",
  }
end

--- Classify a Study Studio URL + endpoint path.
function M.classify_studio_destination(base_url, endpoint_path, method)
  method = tostring(method or "GET"):upper()
  endpoint_path = tostring(endpoint_path or "")
  local clean_base = tostring(base_url or ""):gsub("/+$", "")

  for _, forbidden in ipairs(STUDIO_FORBIDDEN_PREFIXES) do
    if endpoint_path:sub(1, #forbidden) == forbidden then
      return {
        allowed = false,
        send_tutor_token = false,
        reason = "forbidden_studio_endpoint",
      }
    end
  end

  local ep_spec = STUDIO_ALLOWED_ENDPOINTS[endpoint_path]
  if not ep_spec or not ep_spec[method] then
    return {
      allowed = false,
      send_tutor_token = false,
      reason = "disallowed_studio_endpoint",
    }
  end

  local parsed_base, berr = M.parse_url(clean_base)
  if not parsed_base or parsed_base.query ~= nil or parsed_base.fragment ~= nil then
    return {
      allowed = false,
      send_tutor_token = false,
      reason = "invalid_studio_base:" .. tostring(berr),
    }
  end

  local is_loop = M.is_loopback_host(parsed_base.host)
  if not is_loop and parsed_base.scheme ~= "https" then
    return {
      allowed = false,
      send_tutor_token = false,
      reason = "studio_requires_https",
    }
  end

  local full_url = clean_base .. endpoint_path
  local parsed_full, ferr = M.parse_url(full_url)
  if not parsed_full then
    return {
      allowed = false,
      send_tutor_token = false,
      reason = "invalid_studio_url:" .. tostring(ferr),
    }
  end

  -- Only attach COACH_TUTOR_TOKEN on POSTs to the exact validated Studio destination.
  return {
    allowed = true,
    is_loopback = is_loop,
    send_tutor_token = (method == "POST"),
    url = full_url,
    parsed = parsed_full,
    reason = nil,
  }
end

-- ==================== AUTHORIZATION GATES ====================

local function resolve_or_verify_origin(opts)
  opts = opts or {}
  if type(opts.origin) == "table" then
    local ok, reason = M.verify_origin(opts.origin, { check_tick = opts.check_tick })
    if not ok then
      return nil, reason
    end
    return opts.origin, nil
  end
  if opts.path or opts.project_root or opts.bufnr ~= nil then
    return M.capture_origin({
      bufnr = opts.bufnr,
      path = opts.path,
      project_root = opts.project_root,
      mode = opts.mode,
    }), nil
  end
  -- Fallback to active buffer only if it has a real file path; otherwise unknown.
  if vim and vim.api then
    local buf = vim.api.nvim_get_current_buf()
    local name = vim.api.nvim_buf_get_name(buf)
    if name ~= "" then
      return M.capture_origin({ bufnr = buf, mode = opts.mode }), nil
    end
  end
  return {
    root_class = "unknown",
    mode = "study",
    reason = "missing_origin",
  }, nil
end

--- Gate any AI request in config/ai.lua before spinner, budget, or HTTP.
function M.authorize_ai_request(opts)
  M.load_settings()
  M.load_policy_file()
  opts = opts or {}

  local origin, oerr = resolve_or_verify_origin(opts)
  if not origin then
    return { allowed = false, reason = oerr or "origin_drift" }
  end

  if origin.root_class ~= "personal" then
    return { allowed = false, reason = "denied_origin:" .. tostring(origin.root_class or "unknown") }
  end

  if origin.mode == "study" then
    return { allowed = false, reason = "denied_study_mode" }
  end

  local api_base = opts.api_base or M.get_setting("AI_API_BASE") or "https://openrouter.ai/api/v1"
  local dest = M.classify_ai_destination(api_base, opts.endpoint_path or "/chat/completions")
  if not dest.allowed then
    return { allowed = false, reason = dest.reason or "untrusted_destination", dest = dest }
  end

  if M.is_plane_mode() and dest.kind ~= "loopback" then
    return { allowed = false, reason = "plane_mode_blocked", dest = dest }
  end

  local headers = { ["Content-Type"] = "application/json" }
  if dest.send_openrouter_key then
    local key = M.get_setting("OPENROUTER_API_KEY")
    if not key or key == "" then
      return { allowed = false, reason = "missing_openrouter_key", dest = dest }
    end
    headers["Authorization"] = "Bearer " .. key
  end

  local effective_model = opts.model
  if dest.force_local_model then
    effective_model = M.get_setting("AI_LOCAL_MODEL") or "local"
  end

  return {
    allowed = true,
    origin = origin,
    dest = dest,
    url = dest.url,
    headers = headers,
    effective_model = effective_model,
    bill_paid = dest.bill_paid,
    force_local_model = dest.force_local_model,
  }
end

local function is_floating_win(win)
  if not (vim and vim.api and vim.api.nvim_win_is_valid and vim.api.nvim_win_is_valid(win)) then
    return false
  end
  local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
  return ok and type(cfg) == "table" and type(cfg.relative) == "string" and cfg.relative ~= ""
end

local function resolve_active_editor_bufnr(float_buf)
  if not (vim and vim.api) then
    return nil
  end
  local cur_win = vim.api.nvim_get_current_win()
  local cur_buf = vim.api.nvim_get_current_buf()
  local cur_is_float = is_floating_win(cur_win) or (float_buf ~= nil and cur_buf == float_buf)
  if not cur_is_float then
    return cur_buf
  end
  -- When focused inside a floating output/card window, inspect the underlying non-floating editor window.
  if vim.fn and vim.fn.winnr and vim.fn.win_getid then
    local ok_p, prev_nr = pcall(vim.fn.winnr, "#")
    if ok_p and type(prev_nr) == "number" and prev_nr > 0 then
      local prev_win = vim.fn.win_getid(prev_nr)
      if prev_win and prev_win > 0 and vim.api.nvim_win_is_valid(prev_win) and not is_floating_win(prev_win) then
        local b = vim.api.nvim_win_get_buf(prev_win)
        if b ~= float_buf then
          return b
        end
      end
    end
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if not is_floating_win(win) then
      local b = vim.api.nvim_win_get_buf(win)
      if b ~= float_buf then
        return b
      end
    end
  end
  return cur_buf
end

--- Unified entrypoint gate for AI tools, mentor actions, docs expansion, follow-ups, and direct L5 escape.
--- Binds/verifies origin, denies unknown/unresolved roots, and blocks study mode (even without findings).
function M.authorize_entrypoint(opts)
  M.load_settings()
  M.load_policy_file()
  opts = opts or {}

  local origin, oerr = resolve_or_verify_origin(opts)
  if not origin then
    return {
      allowed = false,
      reason = oerr or "origin_drift",
      message = "Action cancelled: origin or policy drifted (" .. tostring(oerr or "origin_drift") .. ").",
      origin = nil,
    }
  end

  if origin.root_class ~= "personal" then
    local reason = "denied_origin:" .. tostring(origin.root_class or "unknown")
    return {
      allowed = false,
      reason = reason,
      message = "Action blocked by policy (" .. M.format_denial_reason(reason) .. ").",
      origin = origin,
    }
  end

  if origin.mode == "study" then
    return {
      allowed = false,
      reason = "denied_study_mode",
      redirect_to_card = true,
      message = STUDY_REFUSAL_MSG,
      origin = origin,
    }
  end

  if opts.require_ai == false then
    return {
      allowed = true,
      origin = origin,
    }
  end

  return M.authorize_ai_request({
    origin = origin,
    api_base = opts.api_base,
    model = opts.model,
    endpoint_path = opts.endpoint_path or "/chat/completions",
    check_tick = opts.check_tick,
  })
end

--- Unified display / stream / reopen / follow-up / apply gate.
--- Re-verifies the bound origin AND ensures the active editor root has not switched or entered study mode.
function M.authorize_reopen(cached_origin, opts)
  M.load_policy_file()
  opts = opts or {}

  if type(cached_origin) ~= "table" then
    return { allowed = false, reason = "missing_origin", message = "No bound origin for cached output." }
  end

  local ok_orig, oerr = M.verify_origin(cached_origin, { check_tick = opts.check_tick })
  if not ok_orig then
    return {
      allowed = false,
      reason = oerr or "origin_drift",
      message = "Cached output invalidated (" .. tostring(oerr or "origin_drift") .. ").",
    }
  end

  if cached_origin.root_class ~= "personal" then
    return {
      allowed = false,
      reason = "denied_origin:" .. tostring(cached_origin.root_class or "unknown"),
      message = "Cached output blocked for non-personal origin.",
    }
  end

  if not opts.allow_study and cached_origin.mode == "study" then
    return {
      allowed = false,
      reason = "denied_study_mode",
      message = STUDY_REFUSAL_MSG,
    }
  end

  if opts.check_current_root ~= false then
    local cur_origin = opts.current_origin
    if not cur_origin then
      local active_buf = opts.current_bufnr
      if active_buf == nil then
        active_buf = resolve_active_editor_bufnr(opts.float_buf)
      end
      if type(active_buf) == "number" and vim and vim.api and vim.api.nvim_buf_is_valid(active_buf) then
        local active_name = vim.api.nvim_buf_get_name(active_buf)
        if active_name ~= "" or cached_origin.bufnr ~= nil then
          cur_origin = M.capture_origin({ bufnr = active_buf })
        end
      end
    end

    if type(cur_origin) == "table" then
      if cur_origin.root_class ~= "personal" then
        return {
          allowed = false,
          reason = "denied_origin:" .. tostring(cur_origin.root_class or "unknown"),
          message = "Active buffer root is not an authorized personal root.",
        }
      end
      if not opts.allow_study and cur_origin.mode == "study" then
        return {
          allowed = false,
          reason = "denied_study_mode",
          message = STUDY_REFUSAL_MSG,
        }
      end
      if cached_origin.canonical_root and cur_origin.canonical_root ~= cached_origin.canonical_root then
        return {
          allowed = false,
          reason = "origin_root_switched",
          message = "Active project root changed; cached output from another root is unavailable.",
        }
      end
    end
  end

  return { allowed = true, origin = cached_origin }
end

--- Gate any Study Studio bridge HTTP request in coach/bridge.lua before HTTP.
function M.authorize_bridge_request(opts)
  M.load_settings()
  M.load_policy_file()
  opts = opts or {}

  if M.is_plane_mode() then
    return { allowed = false, reason = "plane_mode_blocked" }
  end

  local origin, oerr = resolve_or_verify_origin(opts)
  if not origin then
    return { allowed = false, reason = oerr or "origin_drift" }
  end

  if origin.root_class ~= "personal" then
    return { allowed = false, reason = "denied_origin:" .. tostring(origin.root_class or "unknown") }
  end

  local base_url = opts.base_url or M.get_setting("COACH_TUTOR_URL") or "http://127.0.0.1:8850"
  local dest = M.classify_studio_destination(base_url, opts.endpoint_path, opts.method)
  if not dest.allowed then
    return { allowed = false, reason = dest.reason or "disallowed_studio_destination", dest = dest }
  end

  local headers = {}
  if tostring(opts.method or "GET"):upper() == "POST" then
    headers["Content-Type"] = "application/json"
  end
  if dest.send_tutor_token then
    local tok = M.get_setting("COACH_TUTOR_TOKEN")
    if tok and tok ~= "" then
      headers["Authorization"] = "Bearer " .. tok
    end
  end

  return {
    allowed = true,
    origin = origin,
    dest = dest,
    url = dest.url,
    headers = headers,
  }
end

--- Gate concept capture persistence in coach/capture.lua.
function M.authorize_capture(opts)
  M.load_policy_file()
  opts = opts or {}
  local origin, oerr = resolve_or_verify_origin(opts)
  if not origin then
    return { allowed = false, reason = oerr or "origin_drift" }
  end
  if origin.root_class ~= "personal" then
    return { allowed = false, reason = "denied_origin:" .. tostring(origin.root_class or "unknown") }
  end
  return { allowed = true, origin = origin }
end

-- ==================== DOC URL CATALOG & OPEN GATE ====================

local function normalize_lookup_token(raw)
  if type(raw) ~= "string" then
    return ""
  end
  local s = trim(raw)
  s = s:gsub("<.*$", ""):gsub("%?$", ""):gsub("%(.*$", "")
  s = s:match("([%w_]+)$") or s
  return s:lower()
end

--- Resolve a verified official Microsoft Learn URL from the static catalog ONLY.
--- NEVER guesses API slugs or builds search URLs containing user/project symbols.
function M.resolve_doc_url(type_name, symbol)
  local sym_key = normalize_lookup_token(symbol)
  if sym_key ~= "" and CATALOG_DOC_URLS[sym_key] then
    return CATALOG_DOC_URLS[sym_key]
  end
  local type_key = normalize_lookup_token(type_name)
  if type_key ~= "" and CATALOG_DOC_URLS[type_key] then
    return CATALOG_DOC_URLS[type_key]
  end
  return nil
end

--- Gate vim.ui.open calls: only verified catalog URLs, never in plane mode, never search URLs.
function M.authorize_open_url(url, opts)
  opts = opts or {}
  if M.is_plane_mode() then
    return { allowed = false, reason = "plane_mode_blocked" }
  end
  if type(url) ~= "string" or url == "" then
    return { allowed = false, reason = "empty_url" }
  end
  local parsed, perr = M.parse_url(url)
  if not parsed then
    return { allowed = false, reason = "invalid_url:" .. tostring(perr) }
  end
  if parsed.query ~= nil or parsed.fragment ~= nil then
    return { allowed = false, reason = "url_query_forbidden" }
  end
  if not ALLOWED_EXACT_DOC_URLS[url] then
    return { allowed = false, reason = "unapproved_doc_url" }
  end
  if opts.origin ~= nil then
    local ok, reason = M.verify_origin(opts.origin)
    if not ok then
      return { allowed = false, reason = reason or "origin_drift" }
    end
  end
  return { allowed = true, url = url }
end

-- ==================== CATALOG CONCEPT RESOLUTION ====================

--- Resolve raw input (symbol or hover text) to a FIXED public catalog concept entry ONLY.
--- Never returns raw user input text.
function M.resolve_catalog_symbol(raw_symbol, hover_sig)
  if type(raw_symbol) == "string" then
    local trimmed = trim(raw_symbol)
    -- Direct allowlisted rule ID (e.g., "CA2000")
    if ALLOWED_RULE_IDS[trimmed] then
      return { symbol = trimmed, is_rule = true }
    end
    -- Reject multi-token source selections unless exact single identifier/generic/qualified BCL token
    if trimmed ~= "" and not trimmed:find("[%s;={}%[%]\"']") then
      local key = normalize_lookup_token(trimmed)
      if key ~= "" and CATALOG_CONCEPTS[key] then
        local c = CATALOG_CONCEPTS[key]
        return {
          symbol = c.symbol,
          book = c.book,
          chapter = c.chapter,
          label = c.label,
        }
      end
    end
  end

  -- Only check hover_sig if raw_symbol itself wasn't arbitrary multi-word source code (prevent
  -- mapping an arbitrary secret visual selection to a random catalog keyword).
  if type(hover_sig) == "string" and hover_sig ~= "" then
    if type(raw_symbol) ~= "string" or not trim(raw_symbol):find("[%s;={}%[%]\"']") then
      for word in hover_sig:gmatch("[%w_]+") do
        local c = CATALOG_CONCEPTS[word:lower()]
        if c then
          return {
            symbol = c.symbol,
            book = c.book,
            chapter = c.chapter,
            label = c.label,
          }
        end
      end
    end
  end

  return nil
end

function M.is_valid_catalog_symbol(sym)
  return type(sym) == "string" and VALID_CANONICAL_SYMBOLS[sym] == true
end

function M.is_valid_rule_id(rid)
  return type(rid) == "string" and (ALLOWED_RULE_IDS[rid] == true or ALLOWED_SYSTEM_RULE_IDS[rid] == true)
end

-- ==================== STRICT METADATA VALIDATORS (VALUES + NESTED FIELDS) ====================

local function is_finite_number(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function is_int_in_range(v, lo, hi)
  return is_finite_number(v) and math.floor(v) == v and v >= lo and v <= hi
end

local function is_safe_opaque_id(v)
  if type(v) ~= "string" or #v == 0 or #v > 128 then
    return false
  end
  return v:match("^[A-Za-z0-9_%-]+$") ~= nil
end

local function is_iso_utc(v)
  if type(v) ~= "string" then
    return false
  end
  return v:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$") ~= nil
end

local function is_hex_hash(v)
  if type(v) ~= "string" or #v < 8 or #v > 64 then
    return false
  end
  return v:match("^[0-9a-fA-F]+$") ~= nil
end

local function validate_curriculum_ref(ref, strict)
  if ref == nil then
    return true, nil
  end
  if type(ref) ~= "table" then
    return false, "invalid_curriculum_ref"
  end
  for k, _ in pairs(ref) do
    if k ~= "book" and k ~= "chapter" then
      if strict then
        return false, "extra_curriculum_ref_field:" .. tostring(k)
      end
    end
  end
  if not is_int_in_range(ref.book, 1, 10) or not is_int_in_range(ref.chapter, 1, 60) then
    return false, "invalid_curriculum_ref_coords"
  end
  return true, { book = ref.book, chapter = ref.chapter }
end

local ALLOWED_PRACTICE_FIELDS = {
  episode_id = true,
  seq = true,
  topic_id = true,
  unit_id = true,
  origin = true,
  attempt = true,
  assistance = true,
  check = true,
  result = true,
  execution = true,
  terminal_state = true,
  first_attempt_verdict = true,
  first_attempt_before_help = true,
  first_attempt_has_prediction = true,
  first_attempt_has_mechanism = true,
  bypass_confirmed = true,
  answer_disclosed = true,
  legacy = true,
}

--- Strict validation of the additive `practice` sub-object on event records.
--- Rejects any unknown field, free text, code, or non-allowlisted enum value.
function M.validate_practice_object(p)
  if p == nil then
    return true, nil, nil
  end
  if type(p) ~= "table" then
    return false, "invalid_practice_object", nil
  end
  for k, _ in pairs(p) do
    if not ALLOWED_PRACTICE_FIELDS[k] then
      return false, "forbidden_practice_field:" .. tostring(k), nil
    end
  end
  if not is_safe_opaque_id(p.episode_id) then
    return false, "invalid_practice_episode_id", nil
  end
  if p.seq ~= nil and not is_int_in_range(p.seq, 0, 1000000) then
    return false, "invalid_practice_seq", nil
  end
  if p.topic_id ~= nil and not ALLOWED_TOPIC_IDS[p.topic_id] then
    return false, "invalid_practice_topic_id", nil
  end
  if p.unit_id ~= nil and not ALLOWED_UNIT_IDS[p.unit_id] then
    return false, "invalid_practice_unit_id", nil
  end
  if p.origin ~= nil and not ALLOWED_PRACTICE_ORIGINS[p.origin] then
    return false, "invalid_practice_origin", nil
  end
  if p.attempt ~= nil and not ALLOWED_ATTEMPT_STATES[p.attempt] then
    return false, "invalid_practice_attempt", nil
  end
  if p.assistance ~= nil and not ALLOWED_ASSISTANCE_LEVELS[p.assistance] then
    return false, "invalid_practice_assistance", nil
  end
  if p.check ~= nil and not ALLOWED_CHECK_KINDS[p.check] then
    return false, "invalid_practice_check", nil
  end
  if p.result ~= nil and not ALLOWED_CHECK_RESULTS[p.result] then
    return false, "invalid_practice_result", nil
  end
  if p.execution ~= nil and not ALLOWED_EXECUTION_STATES[p.execution] then
    return false, "invalid_practice_execution", nil
  end
  if p.terminal_state ~= nil and not ALLOWED_TERMINAL_STATES[p.terminal_state] then
    return false, "invalid_practice_terminal_state", nil
  end
  if p.first_attempt_verdict ~= nil and not ALLOWED_CHECK_RESULTS[p.first_attempt_verdict] then
    return false, "invalid_practice_first_attempt_verdict", nil
  end
  for _, bkey in ipairs({
    "first_attempt_before_help",
    "first_attempt_has_prediction",
    "first_attempt_has_mechanism",
    "bypass_confirmed",
    "answer_disclosed",
    "legacy",
  }) do
    if p[bkey] ~= nil and type(p[bkey]) ~= "boolean" then
      return false, "invalid_practice_bool:" .. bkey, nil
    end
  end

  local clean = {}
  for k, v in pairs(p) do
    clean[k] = v
  end
  return true, nil, clean
end

--- Build-time sanitizer for `practice` sub-objects: strips unknown keys & non-allowlisted values.
function M.sanitize_practice_object(p)
  if type(p) ~= "table" then
    return nil
  end
  if not is_safe_opaque_id(p.episode_id) then
    return nil
  end
  local check_val = p.check
  if check_val == "self-report" then
    check_val = "self_report"
  end
  local out = {
    episode_id = p.episode_id,
    seq = is_int_in_range(p.seq, 0, 1000000) and p.seq or 0,
    topic_id = ALLOWED_TOPIC_IDS[p.topic_id] and p.topic_id or "general",
    origin = ALLOWED_PRACTICE_ORIGINS[p.origin] and p.origin or "manual",
    attempt = ALLOWED_ATTEMPT_STATES[p.attempt] and p.attempt or "none",
    assistance = ALLOWED_ASSISTANCE_LEVELS[p.assistance] and p.assistance or "unobserved",
    check = ALLOWED_CHECK_KINDS[check_val] and check_val or "none",
    result = ALLOWED_CHECK_RESULTS[p.result] and p.result or "not_run",
    terminal_state = ALLOWED_TERMINAL_STATES[p.terminal_state] and p.terminal_state or "open",
  }
  if ALLOWED_UNIT_IDS[p.unit_id] then
    out.unit_id = p.unit_id
  end
  if ALLOWED_EXECUTION_STATES[p.execution] then
    out.execution = p.execution
  end
  if ALLOWED_CHECK_RESULTS[p.first_attempt_verdict] then
    out.first_attempt_verdict = p.first_attempt_verdict
  end
  if p.first_attempt_before_help ~= nil then
    out.first_attempt_before_help = p.first_attempt_before_help == true
  end
  if p.first_attempt_has_prediction ~= nil then
    out.first_attempt_has_prediction = p.first_attempt_has_prediction == true
  end
  if p.first_attempt_has_mechanism ~= nil then
    out.first_attempt_has_mechanism = p.first_attempt_has_mechanism == true
  end
  if p.bypass_confirmed ~= nil then
    out.bypass_confirmed = p.bypass_confirmed == true
  end
  if p.answer_disclosed ~= nil then
    out.answer_disclosed = p.answer_disclosed == true
  end
  if p.legacy ~= nil then
    out.legacy = p.legacy == true
  end
  return out
end

local ALLOWED_EVENT_FIELDS = {
  schema_version = true,
  event_id = true,
  ts = true,
  ts_epoch = true,
  host = true,
  project_hash = true,
  mode = true,
  event_type = true,
  rule_id = true,
  habit_category = true,
  curriculum_ref = true,
  blind_spot_match = true,
  level = true,
  max_level_viewed = true,
  outcome = true,
  self_explained = true,
  time_to_fix_sec = true,
  bypassed_ladder = true,
  llm_tier = true,
  cost_usd = true,
  cached = true,
  hunk_count = true,
  finding_count = true,
  failure_streak = true,
  unlocked = true,
  practice = true,
}

--- Strict validation of an event record (for export/quarantine). Any unknown key, nested free text,
--- or non-allowlisted value causes rejection (ok = false, reason).
function M.validate_event_record(rec)
  if type(rec) ~= "table" then
    return false, "not_table", nil
  end
  for k, _ in pairs(rec) do
    if not ALLOWED_EVENT_FIELDS[k] then
      return false, "forbidden_field:" .. tostring(k), nil
    end
  end

  if rec.schema_version ~= 1 then
    return false, "invalid_schema_version", nil
  end
  if not is_safe_opaque_id(rec.event_id) then
    return false, "invalid_event_id", nil
  end
  if not is_iso_utc(rec.ts) then
    return false, "invalid_ts", nil
  end
  if rec.ts_epoch ~= nil and not is_int_in_range(rec.ts_epoch, 0, 9999999999) then
    return false, "invalid_ts_epoch", nil
  end
  if rec.host ~= nil and not ALLOWED_HOSTS[rec.host] then
    return false, "invalid_host", nil
  end
  if not is_hex_hash(rec.project_hash) then
    return false, "invalid_project_hash", nil
  end
  if not ALLOWED_MODES[rec.mode] then
    return false, "invalid_mode", nil
  end
  if not ALLOWED_EVENT_TYPES[rec.event_type] then
    return false, "invalid_event_type", nil
  end
  if not M.is_valid_rule_id(rec.rule_id) then
    return false, "invalid_rule_id", nil
  end
  if rec.habit_category ~= nil and not ALLOWED_HABITS[rec.habit_category] then
    return false, "invalid_habit_category", nil
  end
  local ok_ref, clean_ref = validate_curriculum_ref(rec.curriculum_ref, true)
  if not ok_ref then
    return false, clean_ref, nil
  end
  local ok_pr, pr_err, clean_pr = M.validate_practice_object(rec.practice)
  if not ok_pr then
    return false, pr_err, nil
  end
  if not is_int_in_range(rec.level, 0, 5) then
    return false, "invalid_level", nil
  end
  if not is_int_in_range(rec.max_level_viewed, 0, 5) then
    return false, "invalid_max_level_viewed", nil
  end
  if rec.outcome ~= nil and not ALLOWED_OUTCOMES[rec.outcome] then
    return false, "invalid_outcome", nil
  end
  if rec.llm_tier ~= nil and not ALLOWED_LLM_TIERS[rec.llm_tier] then
    return false, "invalid_llm_tier", nil
  end
  for _, bkey in ipairs({ "blind_spot_match", "self_explained", "bypassed_ladder", "cached", "unlocked" }) do
    if rec[bkey] ~= nil and type(rec[bkey]) ~= "boolean" then
      return false, "invalid_bool:" .. bkey, nil
    end
  end
  for _, nkey in ipairs({ "time_to_fix_sec", "cost_usd", "hunk_count", "finding_count", "failure_streak" }) do
    if rec[nkey] ~= nil and (not is_finite_number(rec[nkey]) or rec[nkey] < 0) then
      return false, "invalid_number:" .. nkey, nil
    end
  end

  local clean = {}
  for k, v in pairs(rec) do
    if k == "curriculum_ref" then
      clean.curriculum_ref = clean_ref
    elseif k == "practice" then
      clean.practice = clean_pr
    else
      clean[k] = v
    end
  end
  return true, nil, clean
end

--- Project a validated event for Studio export based on advertised server capabilities.
--- Strips `practice` and non-v1 outcome values when the server does not advertise `practice_v1`.
function M.project_event_v1(rec, capabilities)
  local ok, err, clean = M.validate_event_record(rec)
  if not ok then
    return false, err, nil
  end

  local has_practice_v1 = false
  if type(capabilities) == "table" then
    for _, c in ipairs(capabilities) do
      if c == "practice_v1" then
        has_practice_v1 = true
        break
      end
    end
  end

  if not has_practice_v1 then
    clean.practice = nil
    if clean.outcome ~= nil and not ALLOWED_V1_OUTCOMES[clean.outcome] then
      clean.outcome = "open"
    end
  end

  return true, nil, clean
end

--- Build-time sanitizer for new local ledger records: coerces/strips unknown fields & free text
--- so zero canaries can ever land in new records on disk. Never emits new `resolved_self` claims.
function M.sanitize_new_event(fields, defaults)
  fields = fields or {}
  defaults = defaults or {}
  local raw_ref = fields.curriculum_ref
  local clean_ref = nil
  if type(raw_ref) == "table" then
    local b = tonumber(raw_ref.book)
    local c = tonumber(raw_ref.chapter)
    if b and c and is_int_in_range(b, 1, 10) and is_int_in_range(c, 1, 60) then
      clean_ref = { book = b, chapter = c }
    end
  end

  local event_id = is_safe_opaque_id(fields.event_id) and fields.event_id or defaults.event_id
  local ts = is_iso_utc(fields.ts) and fields.ts or defaults.ts
  local host = ALLOWED_HOSTS[fields.host] and fields.host or defaults.host
  local project_hash = is_hex_hash(fields.project_hash) and fields.project_hash or defaults.project_hash
  local mode = ALLOWED_MODES[fields.mode] and fields.mode or "study"
  local raw_et = fields.event_type
  -- Never emit new `resolved_self` claims (Strategy §6).
  if raw_et == "resolved_self" then
    raw_et = "episode_resolved"
  end
  local event_type = ALLOWED_EVENT_TYPES[raw_et] and raw_et or "nudge_shown"
  local rule_id = M.is_valid_rule_id(fields.rule_id) and fields.rule_id or "UNKNOWN"
  local habit_category = ALLOWED_HABITS[fields.habit_category] and fields.habit_category or "general"
  local level = tonumber(fields.level) or 0
  level = math.max(0, math.min(5, math.floor(level)))
  local max_level = tonumber(fields.max_level_viewed) or level
  max_level = math.max(level, math.max(0, math.min(5, math.floor(max_level))))
  local raw_outcome = fields.outcome
  if raw_outcome == "resolved_self" then
    raw_outcome = "open"
  end
  local outcome = ALLOWED_OUTCOMES[raw_outcome] and raw_outcome or nil
  local llm_tier = ALLOWED_LLM_TIERS[fields.llm_tier] and fields.llm_tier or "none"

  local rec = {
    schema_version = 1,
    event_id = event_id,
    ts = ts,
    ts_epoch = is_int_in_range(fields.ts_epoch, 0, 9999999999) and fields.ts_epoch or defaults.ts_epoch,
    host = host,
    project_hash = project_hash,
    mode = mode,
    event_type = event_type,
    rule_id = rule_id,
    habit_category = habit_category,
    curriculum_ref = clean_ref,
    blind_spot_match = fields.blind_spot_match == true,
    level = level,
    max_level_viewed = max_level,
    outcome = outcome,
    self_explained = fields.self_explained == true,
    bypassed_ladder = fields.bypassed_ladder == true or event_type == "bypassed_ladder",
    llm_tier = llm_tier,
    cost_usd = (is_finite_number(fields.cost_usd) and fields.cost_usd >= 0) and fields.cost_usd or 0.0,
  }
  if fields.practice ~= nil then
    local clean_pr = M.sanitize_practice_object(fields.practice)
    if clean_pr then
      rec.practice = clean_pr
    end
  end
  if is_finite_number(fields.time_to_fix_sec) and fields.time_to_fix_sec >= 0 then
    rec.time_to_fix_sec = fields.time_to_fix_sec
  end
  if fields.cached ~= nil then
    rec.cached = fields.cached == true
  end
  if is_finite_number(fields.hunk_count) and fields.hunk_count >= 0 then
    rec.hunk_count = math.floor(fields.hunk_count)
  end
  if is_finite_number(fields.finding_count) and fields.finding_count >= 0 then
    rec.finding_count = math.floor(fields.finding_count)
  end
  if is_finite_number(fields.failure_streak) and fields.failure_streak >= 0 then
    rec.failure_streak = math.floor(fields.failure_streak)
  end
  if fields.unlocked ~= nil then
    rec.unlocked = fields.unlocked == true
  end
  return rec
end

local ALLOWED_CONCEPT_FIELDS = {
  schema_version = true,
  event_id = true,
  ts = true,
  project_hash = true,
  mode = true,
  symbol = true,
  has_definition = true,
  curriculum_ref = true,
  unlocked = true,
  spoiler_guarded = true,
  status = true,
}

--- Strict validation of a concept record. Rejects signature, note, non-catalog symbols,
--- extra top-level fields, and nested extra fields inside curriculum_ref.
function M.validate_concept_record(rec)
  if type(rec) ~= "table" then
    return false, "not_table", nil
  end
  for k, _ in pairs(rec) do
    if not ALLOWED_CONCEPT_FIELDS[k] then
      return false, "forbidden_field:" .. tostring(k), nil
    end
  end
  if rec.schema_version ~= 1 then
    return false, "invalid_schema_version", nil
  end
  if not is_safe_opaque_id(rec.event_id) then
    return false, "invalid_event_id", nil
  end
  if not is_iso_utc(rec.ts) then
    return false, "invalid_ts", nil
  end
  if not is_hex_hash(rec.project_hash) then
    return false, "invalid_project_hash", nil
  end
  if not ALLOWED_MODES[rec.mode] then
    return false, "invalid_mode", nil
  end
  if not M.is_valid_catalog_symbol(rec.symbol) then
    return false, "non_catalog_symbol", nil
  end
  local ok_ref, clean_ref = validate_curriculum_ref(rec.curriculum_ref, true)
  if not ok_ref then
    return false, clean_ref, nil
  end
  for _, bkey in ipairs({ "has_definition", "unlocked", "spoiler_guarded" }) do
    if rec[bkey] ~= nil and type(rec[bkey]) ~= "boolean" then
      return false, "invalid_bool:" .. bkey, nil
    end
  end
  if rec.status ~= nil and not ALLOWED_CONCEPT_STATUSES[rec.status] then
    return false, "invalid_status", nil
  end

  local clean = {}
  for k, v in pairs(rec) do
    if k == "curriculum_ref" then
      clean.curriculum_ref = clean_ref
    else
      clean[k] = v
    end
  end
  return true, nil, clean
end

local ALLOWED_HANDOFF_FIELDS = {
  schema_version = true,
  event_id = true,
  ts = true,
  project_hash = true,
  mode = true,
  hunk_count = true,
  finding_count = true,
  rule_ids = true,
  status = true,
}

--- Strict validation of a diff-handoff record. Rejects free-form `request`, non-catalog rule_ids,
--- and any unknown or nested fields.
function M.validate_handoff_record(rec)
  if type(rec) ~= "table" then
    return false, "not_table", nil
  end
  for k, _ in pairs(rec) do
    if not ALLOWED_HANDOFF_FIELDS[k] then
      return false, "forbidden_field:" .. tostring(k), nil
    end
  end
  if rec.schema_version ~= 1 then
    return false, "invalid_schema_version", nil
  end
  if not is_safe_opaque_id(rec.event_id) then
    return false, "invalid_event_id", nil
  end
  if not is_iso_utc(rec.ts) then
    return false, "invalid_ts", nil
  end
  if not is_hex_hash(rec.project_hash) then
    return false, "invalid_project_hash", nil
  end
  if not ALLOWED_MODES[rec.mode] then
    return false, "invalid_mode", nil
  end
  if not is_int_in_range(rec.hunk_count, 0, 100000) then
    return false, "invalid_hunk_count", nil
  end
  if not is_int_in_range(rec.finding_count, 0, 100000) then
    return false, "invalid_finding_count", nil
  end
  if type(rec.rule_ids) ~= "table" then
    return false, "invalid_rule_ids", nil
  end
  local clean_rules = {}
  for k, v in pairs(rec.rule_ids) do
    if type(k) ~= "number" or not M.is_valid_rule_id(v) then
      return false, "invalid_rule_id_entry", nil
    end
    table.insert(clean_rules, v)
  end
  if rec.status ~= nil and rec.status ~= "pending_sync" and rec.status ~= "queued" then
    return false, "invalid_status", nil
  end

  return true, nil, {
    schema_version = 1,
    event_id = rec.event_id,
    ts = rec.ts,
    project_hash = rec.project_hash,
    mode = rec.mode,
    hunk_count = rec.hunk_count,
    finding_count = rec.finding_count,
    rule_ids = clean_rules,
  }
end

--- Strip free text and untrusted permission hints from GET /api/ide/context responses on receipt.
function M.sanitize_context_snapshot(data)
  if type(data) ~= "table" or not is_int_in_range(data.schema_version, 1, 10) then
    return nil
  end
  local out = {
    schema_version = data.schema_version,
  }

  if type(data.capabilities) == "table" then
    local caps = {}
    for _, c in ipairs(data.capabilities) do
      if type(c) == "string" and c:match("^[a-z0-9_%-]+$") and #c <= 32 then
        table.insert(caps, c)
      end
    end
    if #caps > 0 then
      out.capabilities = caps
    end
  end

  if type(data.curriculum) == "table" then
    local cur = {}
    if type(data.curriculum.active) == "table" then
      local b = tonumber(data.curriculum.active.book)
      local c = tonumber(data.curriculum.active.chapter)
      if b and c and is_int_in_range(b, 1, 10) and is_int_in_range(c, 1, 60) then
        cur.active = { book = b, chapter = c }
      end
    end
    if type(data.curriculum.unlocked) == "table" then
      local unl = {}
      for _, item in ipairs(data.curriculum.unlocked) do
        if type(item) == "table" then
          local b = tonumber(item.book)
          local c = tonumber(item.chapter)
          if b and c and is_int_in_range(b, 1, 10) and is_int_in_range(c, 1, 60) then
            table.insert(unl, { book = b, chapter = c })
          end
        end
      end
      cur.unlocked = unl
    end
    out.curriculum = cur
  end

  if type(data.ide_focus_rules) == "table" then
    local focus = {}
    for _, rid in ipairs(data.ide_focus_rules) do
      if M.is_valid_rule_id(rid) then
        table.insert(focus, rid)
      end
    end
    out.ide_focus_rules = focus
  end

  if type(data.blind_spots) == "table" then
    local spots = {}
    for _, bs in ipairs(data.blind_spots) do
      if type(bs) == "table" and type(bs.id) == "string" and ALLOWED_BLIND_SPOT_IDS[bs.id] then
        local clean_bs = { id = bs.id }
        if type(bs.rule_ids) == "table" then
          local rids = {}
          for _, rid in ipairs(bs.rule_ids) do
            if M.is_valid_rule_id(rid) then
              table.insert(rids, rid)
            end
          end
          clean_bs.rule_ids = rids
        end
        table.insert(spots, clean_bs)
      end
    end
    out.blind_spots = spots
  end

  -- P15 contract: optional sanitized `learning` scope projection (zero free text or Prove bank data).
  if type(data.learning) == "table" then
    local l = data.learning
    local clean_l = {}
    local tracks = { work = true, interview = true, depth = true }
    local stages = { prime = true, build = true, review = true, prove = true }
    if type(l.track) == "string" and tracks[l.track] then
      clean_l.track = l.track
    end
    if type(l.unit_id) == "string" and M.is_valid_unit_id(l.unit_id) then
      clean_l.unit_id = l.unit_id
    end
    if type(l.stage) == "string" and stages[l.stage] then
      clean_l.stage = l.stage
    end
    if type(l.suggested_topic) == "string" and M.is_valid_topic_id(l.suggested_topic) then
      clean_l.suggested_topic = l.suggested_topic
    end
    if type(l.topics) == "table" then
      local topics = {}
      for _, tid in ipairs(l.topics) do
        if M.is_valid_topic_id(tid) then
          table.insert(topics, tid)
        end
      end
      clean_l.topics = topics
    end
    if type(l.prerequisites) == "table" then
      local prereqs = {}
      for _, uid in ipairs(l.prerequisites) do
        if M.is_valid_unit_id(uid) then
          table.insert(prereqs, uid)
        end
      end
      if #prereqs > 0 then
        clean_l.prerequisites = prereqs
      end
    end
    if type(l.allowed_resource_ids) == "table" then
      local res = {}
      for _, rid in ipairs(l.allowed_resource_ids) do
        if type(rid) == "string" and #rid <= 64 and rid:match("^[a-zA-Z0-9_%-%.]+$") then
          table.insert(res, rid)
        end
      end
      clean_l.allowed_resource_ids = res
    end
    if type(l.allowed_section_ids) == "table" then
      local secs = {}
      for _, sid in ipairs(l.allowed_section_ids) do
        if type(sid) == "string" and #sid <= 64 and sid:match("^[a-zA-Z0-9_%-%.]+$") then
          table.insert(secs, sid)
        end
      end
      clean_l.allowed_section_ids = secs
    end
    local due = tonumber(l.due)
    if due and is_int_in_range(due, 0, 999) then
      clean_l.due = due
    end
    if type(l.revision) == "string" and #l.revision <= 32 and l.revision:match("^[a-zA-Z0-9_%-]+$") then
      clean_l.revision = l.revision
    end
    if next(clean_l) ~= nil then
      out.learning = clean_l
    end
  end

  -- Explicitly NEVER copy coach_mode_hint or free-text fields from Studio context.
  return out
end

-- Expose static maps for callers (e.g. coach/capture.lua) without duplication.
M.CATALOG_CONCEPTS = CATALOG_CONCEPTS
M.CATALOG_DOC_URLS = CATALOG_DOC_URLS

pcall(M.register_commands)

return M
