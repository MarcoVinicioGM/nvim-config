-- coach/policy.lua
-- Central privacy, root-authority, settings, destination, and metadata validation policy (v4 P02).
-- Design invariants:
--   * Starts closed on a new machine: unknown, employer, mixed, and unresolved roots are denied
--     for models, telemetry export, remote searches, and background network (even in work mode).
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
  COACH_LAYA_URL = true,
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
  employer_roots = {}, -- list of raw configured blocked paths
  trusted_ai_bases = {}, -- [normalized_base] = true
  root_mode_overrides = {}, -- [canonical_root] = "study" | "work"
  plane_mode_override = nil, -- boolean | nil (falls back to COACH_PLANE_MODE)
  pending_paths = {}, -- [normalized_path] = true (unresolved async realpath)
  realpath_cache = {}, -- [normalized_path] = canonical_path
  installation_id_cache = nil,
  installation_id_dir = nil,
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
  if vim and vim.fn and vim.fn.sha256 then
    local ok, h = pcall(vim.fn.sha256, salted)
    if ok and type(h) == "string" and #h >= 12 then
      return h:sub(1, 12):lower()
    end
  end
  local hash = 5381
  for i = 1, #salted do
    hash = ((hash * 33) + salted:byte(i)) % 4294967296
  end
  return string.format("%012x", hash)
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
    state.personal_roots = {}
    for _, r in ipairs(data.personal_roots) do
      if type(r) == "string" and r ~= "" then
        table.insert(state.personal_roots, r)
      end
    end
  end
  if type(data.employer_roots) == "table" then
    state.employer_roots = {}
    for _, r in ipairs(data.employer_roots) do
      if type(r) == "string" and r ~= "" then
        table.insert(state.employer_roots, r)
      end
    end
  end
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
  bump_version()
end

function M.set_personal_roots(roots)
  state.policy_file_loaded = true
  state.personal_roots = {}
  for _, r in ipairs(roots or {}) do
    if type(r) == "string" and r ~= "" then
      table.insert(state.personal_roots, r)
    end
  end
  bump_version()
end

function M.add_personal_root(root)
  M.load_policy_file()
  if type(root) == "string" and root ~= "" then
    table.insert(state.personal_roots, root)
    bump_version()
  end
end

function M.set_employer_roots(roots)
  state.policy_file_loaded = true
  state.employer_roots = {}
  for _, r in ipairs(roots or {}) do
    if type(r) == "string" and r ~= "" then
      table.insert(state.employer_roots, r)
    end
  end
  bump_version()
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
  state.employer_roots = {}
  state.trusted_ai_bases = {}
  state.root_mode_overrides = {}
  state.plane_mode_override = nil
  state.pending_paths = {}
  state.realpath_cache = {}
  state.installation_id_cache = nil
  state.installation_id_dir = nil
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
--- root_class: "personal" | "employer" | "unknown" | "unresolved"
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

  -- Explicit employer/blocked root always wins (including nested/mixed roots).
  local employer_match = match_configured_roots(canon_path, state.employer_roots)
  if employer_match then
    return {
      root_class = "employer",
      mode = "study",
      canonical_path = canon_path,
      canonical_root = employer_match,
      reason = "employer_root",
    }
  end

  local personal_match = match_configured_roots(canon_path, state.personal_roots)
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

--- Classify legacy classifier (Laya) destination: loopback ONLY, zero bearer credentials.
function M.classify_classifier_destination(base_url, endpoint_path)
  local clean_base = tostring(base_url or ""):gsub("/+$", "")
  local parsed_base, berr = M.parse_url(clean_base)
  if not parsed_base or parsed_base.query ~= nil or parsed_base.fragment ~= nil then
    return {
      allowed = false,
      reason = "invalid_classifier_url:" .. tostring(berr),
    }
  end
  if not M.is_loopback_host(parsed_base.host) then
    return {
      allowed = false,
      reason = "classifier_must_be_loopback",
    }
  end
  local full_url = clean_base .. tostring(endpoint_path or "")
  local parsed_full, ferr = M.parse_url(full_url)
  if not parsed_full then
    return {
      allowed = false,
      reason = "invalid_classifier_endpoint:" .. tostring(ferr),
    }
  end
  return {
    allowed = true,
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

--- Gate legacy classifier (Laya) transport in utils/system1.lua before any request.
function M.authorize_classifier_request(opts)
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

  if opts.carries_source ~= false and origin.mode == "study" then
    return { allowed = false, reason = "denied_study_mode" }
  end

  local base_url = opts.base_url or M.get_setting("COACH_LAYA_URL") or "http://127.0.0.1:8720"
  local dest = M.classify_classifier_destination(base_url, opts.endpoint_path or "/decide")
  if not dest.allowed then
    return { allowed = false, reason = dest.reason or "classifier_destination_denied", dest = dest }
  end

  return {
    allowed = true,
    origin = origin,
    dest = dest,
    url = dest.url,
    headers = { ["Content-Type"] = "application/json" },
  }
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
    else
      clean[k] = v
    end
  end
  return true, nil, clean
end

--- Build-time sanitizer for new local ledger records: coerces/strips unknown fields & free text
--- so zero canaries can ever land in new records on disk.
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
  local mode = ALLOWED_MODES[fields.mode] and fields.mode or "work"
  local event_type = ALLOWED_EVENT_TYPES[fields.event_type] and fields.event_type or "nudge_shown"
  local rule_id = M.is_valid_rule_id(fields.rule_id) and fields.rule_id or "UNKNOWN"
  local habit_category = ALLOWED_HABITS[fields.habit_category] and fields.habit_category or "general"
  local level = tonumber(fields.level) or 0
  level = math.max(0, math.min(5, math.floor(level)))
  local max_level = tonumber(fields.max_level_viewed) or level
  max_level = math.max(0, math.min(5, math.floor(max_level)))
  local outcome = ALLOWED_OUTCOMES[fields.outcome] and fields.outcome or nil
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

  -- Explicitly NEVER copy coach_mode_hint or free-text fields from Studio context.
  return out
end

-- Expose static maps for callers (e.g. coach/capture.lua) without duplication.
M.CATALOG_CONCEPTS = CATALOG_CONCEPTS
M.CATALOG_DOC_URLS = CATALOG_DOC_URLS

return M
