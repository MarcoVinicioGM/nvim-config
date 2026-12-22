-- coach/rules.lua
-- Authoritative, reviewed C#/.NET mechanism catalog (v4 P10).
-- Design invariants:
--   * Automatic save surface is restricted strictly to four reviewed analyzer codes:
--     CA2000 (local ownership), CA1001 (owned disposable fields), CS0108 and CS0114 (member hiding).
--   * Style warnings (IDE0063, IDE1006, CA1707), complexity/LINQ micro-style (CA1502, CA1827),
--     and unproven Roslynator aliases (RCS*) are NEVER aliased into active rules.
--   * Syntax-only topics and the four mechanism contrasts (copying, disposal, dispatch, bounds)
--     stay manual-only and never manufacture CA or CS codes.
--   * Zero interface-extraction dogma: prefer concrete business collaborators; mention only
--     required BCL contracts in context (IDisposable, IEnumerable<T>, IComparable<T>).
--   * Every active card is curated against an exact verified learn.microsoft.com URL,
--     a cited technical claim, an explicit negative case, and a spoiler boundary.
--   * Zero disk/snapshot I/O inside rules.lua; historical rule IDs are preserved for reading.

local M = {}

M.DEFAULT_BLIND_SPOTS = {
  ["gc-non-determinism"] = true,
  ["jit-bounds-check"] = true,
  ["ref-by-value"] = true,
  ["type-sizes"] = true,
  ["class-vs-struct"] = true,
  ["new-vs-override"] = true,
  ["verify-not-guess"] = true,
  ["null-vs-bounds"] = true,
  ["resource-ownership"] = true,
}

-- Exact allowlist of automatic analyzer codes permitted on save.
M.AUTOMATIC_CODES = {
  CA2000 = true,
  CA1001 = true,
  CS0108 = true,
  CS0114 = true,
}

-- Aliased style / Roslynator / retired codes that MUST NOT appear on active rules.
M.FORBIDDEN_ACTIVE_CODES = {
  IDE0063 = true,
  IDE1006 = true,
  CA1707 = true,
  CA1502 = true,
  CA1505 = true,
  CA1826 = true,
  CA1827 = true,
  CA1860 = true,
  CA1063 = true,
  CA1031 = true,
  CA1849 = true,
  VSTHRD002 = true,
  VSTHRD100 = true,
  RCS1075 = true,
  RCS1229 = true,
}

-- Verified official Microsoft Learn URLs curated for the v4 catalog.
-- Unknown URLs, query strings, guessed API slugs, and third-party sites are rejected.
M.VERIFIED_DOC_URLS = {
  ["https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2000"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1001"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/statements/using"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/standard/garbage-collection/using-objects"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/cs0108"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/csharp/misc/cs0114"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/csharp/programming-guide/classes-and-structs/versioning-with-the-override-and-new-keywords"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/keywords/method-parameters"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/builtin-types/struct"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/standard/design-guidelines/choosing-between-class-and-struct"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/api/system.nullreferenceexception"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/api/system.indexoutofrangeexception"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/standard/unsafe-code/best-practices"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/core/testing/unit-testing-best-practices"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2200"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/nullable-warnings"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2016"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/async-await-errors"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1851"] = true,
  ["https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/operators/null-forgiving"] = true,
}

-- Exact official documentation URL per exact analyzer code.
local CODE_DOC_URLS = {
  CA2000 = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2000",
  CA1001 = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1001",
  CS0108 = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/cs0108",
  CS0114 = "https://learn.microsoft.com/en-us/dotnet/csharp/misc/cs0114",
  CA2200 = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2200",
  CS8600 = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/nullable-warnings",
  CS8601 = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/nullable-warnings",
  CS8602 = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/nullable-warnings",
  CS8603 = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/nullable-warnings",
  CS8604 = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/nullable-warnings",
  CA2016 = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2016",
  CS4014 = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/async-await-errors",
  CA1851 = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1851",
}

-- Active curated rules and manual predictive exercises.
local RULES = {
  -- ==================== 1. AUTOMATIC ANALYZER RULES (EXACT 4 CODES ONLY) ====================
  {
    id = "CA2000",
    habit = "disposal",
    topic_id = "gc-non-determinism",
    unit_id = "w04",
    unit_ids = { "w04" },
    automatic = true,
    manual_only = false,
    review_status = "pending_human_review",
    title = "Dispose locally owned objects on all paths",
    roslyn_codes = { "CA2000" },
    doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2000",
    doc_title = "CA2000: Dispose objects before losing scope",
    extra_docs = {
      {
        title = "using statement (C# reference)",
        url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/statements/using",
      },
      {
        title = "Using objects that implement IDisposable",
        url = "https://learn.microsoft.com/en-us/dotnet/standard/garbage-collection/using-objects",
      },
    },
    exact_code_docs = {
      CA2000 = {
        title = "CA2000: Dispose objects before losing scope",
        url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2000",
      },
    },
    cited_claim = "CA2000 flags a locally created IDisposable object whose ownership is not transferred and that can exit scope (including on an exception) without Dispose() running; a `using` statement or declaration lowers to try/finally so disposal runs deterministically rather than waiting on non-deterministic GC timing.",
    negative_case = "Does NOT trigger on IDE0063 (style preference on an already-disposed `using` block), borrowed IDisposable parameters owned by the caller, or factory methods that transfer ownership to the caller.",
    spoiler_boundary = "L0 shows only a neutral prompt; L1 asks who closes the writer and when on a row-two throw without naming CA2000, `using`, or GC; L2 gives one ownership clue; L3 names CA2000, the mechanism, and official docs.",
    fixture_dir = "tests/fixtures/Disposal",
    positive_fixture = "OwnedExportWriter.cs",
    negative_fixture = "BorrowedAndFactoryWriters.cs",
    curriculum_ref = { book = 1, chapter = 12, topic = "IDisposable & deterministic local disposal" },
    blind_spot_tags = { "gc-non-determinism", "resource-ownership" },
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 3,
    mechanism_rubric = "When a method creates and owns an IDisposable locally, GC timing cannot guarantee cleanup when leaving scope or throwing on row two. `using` lowers to try/finally so BCL IDisposable.Dispose() runs deterministically on both normal and throwing exits; borrowed writers and transferred factory returns remain the caller's responsibility.",
    levels = {
      [0] = "Question available (<leader>mc)",
      [1] = "The export throws on row two. Who closes this locally created writer, and when?",
      [2] = "Separate who allocated the writer from what runs when row two throws. Leaving scope does not run cleanup deterministically — trace both the normal return and the exception exit.",
      [3] = "Mechanism (`CA2000` — local resource ownership): A locally created `IDisposable` whose ownership stays inside this method is not closed deterministically by the GC when scope exits or an exception is thrown. A `using` block or declaration lowers to `try { ... } finally { writer?.Dispose(); }`.\n\nKeep local ownership distinct from owned fields (`CA1001`), borrowed parameters (owned by the caller), and factory methods that transfer ownership to the caller.",
    },
  },
  {
    id = "CA1001",
    habit = "disposal",
    topic_id = "resource-ownership",
    unit_id = "w04",
    unit_ids = { "w04" },
    automatic = true,
    manual_only = false,
    review_status = "pending_human_review",
    title = "Concrete types owning disposable fields must dispose them",
    roslyn_codes = { "CA1001" },
    doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1001",
    doc_title = "CA1001: Types that own disposable fields should be disposable",
    extra_docs = {
      {
        title = "Using objects that implement IDisposable",
        url = "https://learn.microsoft.com/en-us/dotnet/standard/garbage-collection/using-objects",
      },
      {
        title = "using statement (C# reference)",
        url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/statements/using",
      },
    },
    exact_code_docs = {
      CA1001 = {
        title = "CA1001: Types that own disposable fields should be disposable",
        url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1001",
      },
    },
    cited_claim = "CA1001 flags a type that allocates and owns an IDisposable field without implementing BCL IDisposable itself, leaving callers unable to release that owned field deterministically.",
    negative_case = "Separate from local ownership (CA2000). Does NOT apply when a concrete type only borrows a caller-owned IDisposable passed into its constructor, or when the owning concrete type already implements BCL IDisposable and disposes the owned field.",
    spoiler_boundary = "L0 is neutral; L1 asks how a caller closes a resource field owned by this concrete type without naming CA1001 or IDisposable; L2 distinguishes owned fields from borrowed collaborators; L3 names CA1001 and BCL IDisposable.",
    fixture_dir = "tests/fixtures/Disposal",
    positive_fixture = "OwnedFieldBatchExporter.cs",
    negative_fixture = "BorrowedFieldBatchExporter.cs",
    curriculum_ref = { book = 1, chapter = 12, topic = "Owning IDisposable fields" },
    blind_spot_tags = { "gc-non-determinism", "resource-ownership" },
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 3,
    mechanism_rubric = "When a concrete class allocates and owns an IDisposable field, callers have no deterministic hook to close that resource on normal or throwing exits unless the owning concrete class implements BCL IDisposable and disposes its owned field. Borrowed collaborators passed in by a caller remain owned by the caller.",
    levels = {
      [0] = "Question available (<leader>mc)",
      [1] = "This concrete class creates and holds a writer in a field, and an export fails on row two. How can the caller close that owned field deterministically?",
      [2] = "Separate a field created and owned by this class from a borrowed writer passed in by the caller. Without a disposal contract on the owning type, callers cannot release the field at scope exit.",
      [3] = "Mechanism (`CA1001` — owned disposable fields): When a concrete class creates and owns an `IDisposable` field, implement the required BCL `IDisposable` contract on that concrete class and dispose the owned field in `Dispose()` so callers can wrap it in `using`.\n\nDo not dispose a borrowed writer passed in by the caller, and keep owned fields distinct from local variables (`CA2000`).",
    },
  },
  {
    id = "CS0108",
    habit = "types_oop",
    topic_id = "new-vs-override",
    unit_id = "w03",
    unit_ids = { "w03" },
    automatic = true,
    manual_only = false,
    method_drill_only = true,
    review_status = "pending_human_review",
    title = "Unintentional method hiding (CS0108 / CS0114) vs virtual override",
    roslyn_codes = { "CS0108", "CS0114" },
    doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/cs0108",
    doc_title = "CS0108: Member hides inherited member; missing new keyword",
    extra_docs = {
      {
        title = "CS0114: Member hides inherited member; missing override keyword",
        url = "https://learn.microsoft.com/en-us/dotnet/csharp/misc/cs0114",
      },
      {
        title = "Versioning with the Override and New Keywords (C#)",
        url = "https://learn.microsoft.com/en-us/dotnet/csharp/programming-guide/classes-and-structs/versioning-with-the-override-and-new-keywords",
      },
    },
    exact_code_docs = {
      CS0108 = {
        title = "CS0108: Member hides inherited member; missing new keyword",
        url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/cs0108",
      },
      CS0114 = {
        title = "CS0114: Member hides inherited member; missing override keyword",
        url = "https://learn.microsoft.com/en-us/dotnet/csharp/misc/cs0114",
      },
    },
    cited_claim = "CS0108 (hiding a non-virtual inherited member) and CS0114 (hiding an inherited virtual member without override or new) bind calls statically to the variable's declared compile-time type; overriding a virtual method dispatches dynamically to the runtime object's implementation.",
    negative_case = "Does NOT trigger on intentional hiding marked with `new` (which compiles cleanly and is a legal manual comparison only) or on `virtual`/`override` methods. The two-call dispatch drill is restricted strictly to methods (not fields, properties, or nested types).",
    spoiler_boundary = "L0 is neutral; L1 asks which body runs when the same fee schedule is called through two declared types without naming CS0108, CS0114, `override`, or `new`; L2 separates declared variable type from runtime type; L3 names CS0108/CS0114 and exact docs.",
    fixture_dir = "tests/fixtures/Dispatch",
    positive_fixture = "AccidentalHidingFeeSchedule.cs",
    negative_fixture = "IntentionalNewAndOverrideFeeSchedule.cs",
    curriculum_ref = { book = 1, chapter = 3, topic = "Virtual dispatch (override) vs hiding (new)" },
    blind_spot_tags = { "new-vs-override" },
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 3,
    mechanism_rubric = "Hiding a method (CS0108 on a non-virtual base method, CS0114 on a virtual base method, or explicit `new`) binds the call to the variable's declared compile-time type. Marking the base method `virtual` and derived method `override` replaces the virtual dispatch slot so calls through a base-typed variable execute the derived method body.",
    levels = {
      [0] = "Question available (<leader>mc)",
      [1] = "The same fee schedule is called through two declared types (a base variable and a derived variable). Which method body runs on each call?",
      [2] = "Compare the declared compile-time type of each variable with the actual runtime type of the instance. Break in each method body to observe which one executes.",
      [3] = "Mechanism (`CS0108` / `CS0114` — method hiding vs virtual override): Without `virtual` + `override`, a derived method hides the base method and resolves statically by the variable's declared type (`Base` calls base; `Derived` calls derived). With `virtual` + `override`, both calls dispatch dynamically to the runtime type.\n\nExplicit `new` acknowledges intentional hiding (legal, manual-only comparison); the two-call dispatch drill applies to methods only.",
    },
  },

  -- ==================== 2. ON-REQUEST / MANUAL ANALYZER RULES ====================
  {
    id = "CA2200",
    habit = "exceptions",
    topic_id = "rethrow-stack",
    unit_id = "w04",
    unit_ids = { "w04" },
    automatic = false,
    manual_only = true,
    review_status = "pending_human_review",
    title = "Rethrow with `throw;` to preserve stack trace",
    roslyn_codes = { "CA2200" },
    doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2200",
    doc_title = "CA2200: Rethrow to preserve stack details",
    exact_code_docs = {
      CA2200 = {
        title = "CA2200: Rethrow to preserve stack details",
        url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2200",
      },
    },
    cited_claim = "CA2200 flags `throw ex;` inside a catch block because explicitly throwing the caught variable resets the exception's stack trace origin to the catch line, whereas bare `throw;` emits IL `rethrow` and preserves the original failing frames.",
    negative_case = "Manual on-request only (never surfaced automatically on save). Bare `throw;` preserves original frames; never manufactured from catch-block syntax without an attributable Roslyn CA2200 diagnostic.",
    spoiler_boundary = "L0 is neutral; L1 asks what changes in the exception's StackTrace without naming `throw;` or IL `rethrow`; L2 contrasts resetting the origin frame vs preserving it; L3 names CA2200 and the official doc.",
    curriculum_ref = { book = 1, chapter = 4, topic = "Stack trace preservation (IL rethrow vs throw)" },
    blind_spot_tags = { "verify-not-guess" },
    respects_no_interfaces = true,
    hunk_scoped = false,
    severity_rank = 3,
    mechanism_rubric = "`throw ex;` emits the IL `throw` instruction which overwrites the exception's StackTrace starting at the catch line; bare `throw;` emits IL `rethrow`, preserving the original throw site.",
    levels = {
      [0] = "Question available (<leader>mc)",
      [1] = "This `catch` block rethrows the caught variable explicitly. When an outer caller inspects `StackTrace`, which frame appears as the failure origin?",
      [2] = "Explicitly rethrowing the caught variable overwrites the recorded throw location with this `catch` line, discarding inner frames. What rethrow form preserves the original stack frames?",
      [3] = "Mechanism (`CA2200` — stack trace preservation): Use bare `throw;` (IL `rethrow`) to preserve original stack frames, or wrap in a new exception passing the caught exception as `innerException`.",
    },
  },
  {
    id = "CS8602",
    habit = "nullability",
    topic_id = "nullability",
    unit_id = "w02",
    unit_ids = { "w02" },
    automatic = false,
    manual_only = true,
    review_status = "pending_human_review",
    title = "Nullable reference flow warnings (CS8600–CS8604)",
    roslyn_codes = { "CS8600", "CS8601", "CS8602", "CS8603", "CS8604" },
    doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/nullable-warnings",
    doc_title = "Resolve nullable warnings (CS8600–CS8604)",
    extra_docs = {
      {
        title = "NullReferenceException Class",
        url = "https://learn.microsoft.com/en-us/dotnet/api/system.nullreferenceexception",
      },
    },
    exact_code_docs = {
      CS8600 = { title = "Resolve nullable warnings (CS8600)", url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/nullable-warnings" },
      CS8601 = { title = "Resolve nullable warnings (CS8601)", url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/nullable-warnings" },
      CS8602 = { title = "Resolve nullable warnings (CS8602)", url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/nullable-warnings" },
      CS8603 = { title = "Resolve nullable warnings (CS8603)", url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/nullable-warnings" },
      CS8604 = { title = "Resolve nullable warnings (CS8604)", url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/nullable-warnings" },
    },
    cited_claim = "Nullable reference type diagnostics (CS8600–CS8604) reflect compile-time null-state flow analysis only; enabling nullable annotations does not automatically emit runtime null checks, so a null value still throws NullReferenceException at dereference.",
    negative_case = "Manual on-request only (never surfaced automatically on save). Never manufactured from `!` or syntax without an attributable Roslyn CS8600–CS8604 diagnostic.",
    spoiler_boundary = "L0 is neutral; L1 asks whether enabling nullable reference types inserts a runtime guard without naming NullReferenceException or CS8602; L2 contrasts compile-time flow analysis with runtime checks; L3 names CS8600–CS8604 and official docs.",
    curriculum_ref = { book = 1, chapter = 4, topic = "Nullable reference types & flow analysis" },
    blind_spot_tags = { "null-vs-bounds" },
    respects_no_interfaces = true,
    hunk_scoped = false,
    severity_rank = 2,
    mechanism_rubric = "C# nullable reference types use compile-time flow analysis and insert no automatic runtime guard. Dereferencing a maybe-null value without an explicit runtime check still throws NullReferenceException if null arrives.",
    levels = {
      [0] = "Question available (<leader>mc)",
      [1] = "Static null-state flow analysis flags that this reference may be `null`. Does enabling `<Nullable>enable</Nullable>` emit a runtime guard here before dereferencing?",
      [2] = "Nullable annotations are compile-time metadata only — the runtime still faults if `null` reaches the dereference. What explicit guard (`is null`, `??`, or `ArgumentNullException.ThrowIfNull`) establishes the runtime invariant?",
      [3] = "Mechanism (`CS8600`–`CS8604` — nullable flow analysis): Narrow null state with explicit runtime guards (`is not null`, `??`, or `ArgumentNullException.ThrowIfNull`) instead of assuming compile-time annotations prevent `NullReferenceException`.",
    },
  },
  {
    id = "CA2016",
    habit = "async",
    topic_id = "cancellation-token",
    unit_id = "w05",
    unit_ids = { "w05" },
    automatic = false,
    manual_only = true,
    review_status = "pending_human_review",
    title = "Forward CancellationToken parameters",
    roslyn_codes = { "CA2016" },
    doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2016",
    doc_title = "CA2016: Forward the CancellationToken parameter to methods",
    exact_code_docs = {
      CA2016 = {
        title = "CA2016: Forward the CancellationToken parameter to methods",
        url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2016",
      },
    },
    cited_claim = "CA2016 flags an async call that omits an in-scope CancellationToken when a matching overload accepts one; because .NET cancellation is cooperative, dropping the token leaves the inner operation unaware of caller cancellation.",
    negative_case = "Manual on-request only (never surfaced automatically on save). Only applies when an attributable Roslyn CA2016 diagnostic confirms a downstream overload accepts CancellationToken.",
    spoiler_boundary = "L0 is neutral; L1 asks what happens to the downstream operation when the caller cancels; L2 contrasts cooperative vs preemptive cancellation; L3 names CA2016 and the official doc.",
    curriculum_ref = { book = 1, chapter = 14, topic = "Cooperative cancellation" },
    blind_spot_tags = {},
    respects_no_interfaces = true,
    hunk_scoped = false,
    severity_rank = 2,
    mechanism_rubric = ".NET cancellation is cooperative: an inner async operation cannot observe cancellation unless the CancellationToken is forwarded down the call chain.",
    levels = {
      [0] = "Question available (<leader>mc)",
      [1] = "An async method here receives a cancellation token, yet a downstream async call omits it. What happens to that inner operation if the caller cancels?",
      [2] = ".NET cancellation is cooperative, not preemptive: if you drop the token at an intermediate call, the inner work continues until completion or timeout. What parameter should be forwarded?",
      [3] = "Mechanism (`CA2016` — cooperative cancellation): Forward the `CancellationToken` to inner async overloads that accept one so cancellation propagates cleanly down the call chain.",
    },
  },
  {
    id = "CS4014",
    habit = "async",
    topic_id = "task-observation",
    unit_id = "w05",
    unit_ids = { "w05" },
    automatic = false,
    manual_only = true,
    review_status = "pending_human_review",
    title = "Observe returned Task (CS4014)",
    roslyn_codes = { "CS4014" },
    doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/async-await-errors",
    doc_title = "CS4014: Because this call is not awaited, execution continues",
    exact_code_docs = {
      CS4014 = {
        title = "CS4014: Because this call is not awaited, execution continues",
        url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/async-await-errors",
      },
    },
    cited_claim = "CS4014 flags an async call returning a Task inside an async method where the returned Task is neither awaited nor stored, so the caller continues immediately and exceptions inside the Task go unobserved at the call site.",
    negative_case = "Manual on-request only (never surfaced automatically on save). Never manufactured from custom domain types or non-Task calls without an attributable Roslyn CS4014 diagnostic.",
    spoiler_boundary = "L0 is neutral; L1 asks when execution resumes and what happens if the call faults; L2 highlights concurrent continuation and unobserved faults; L3 names CS4014 and official doc.",
    curriculum_ref = { book = 1, chapter = 14, topic = "Unobserved Task exceptions" },
    blind_spot_tags = {},
    respects_no_interfaces = true,
    hunk_scoped = false,
    severity_rank = 3,
    mechanism_rubric = "Discarding a returned Task lets the caller continue immediately before the operation completes and leaves any faulted Task exception unobserved at the call site.",
    levels = {
      [0] = "Question available (<leader>mc)",
      [1] = "An asynchronous call here is invoked without `await` or storing its returned `Task`. When does the next line run, and what happens if the operation throws?",
      [2] = "Execution continues immediately while the work runs concurrently, and faults on the discarded `Task` never surface in the caller's `try/catch`. How do you observe completion and exceptions?",
      [3] = "Mechanism (`CS4014` — Task observation): `await` the returned `Task` (or store and `await Task.WhenAll(...)`) so completion order and exceptions are observed.",
    },
  },
  {
    id = "CA1851",
    habit = "linq",
    topic_id = "linq-enumeration",
    unit_id = "w06",
    unit_ids = { "w06" },
    automatic = false,
    manual_only = true,
    review_status = "pending_human_review",
    title = "Repeated enumeration of deferred IEnumerable<T> (CA1851)",
    roslyn_codes = { "CA1851" },
    doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1851",
    doc_title = "CA1851: Possible multiple enumerations of IEnumerable collection",
    exact_code_docs = {
      CA1851 = {
        title = "CA1851: Possible multiple enumerations of IEnumerable collection",
        url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1851",
      },
    },
    cited_claim = "CA1851 flags traversing an IEnumerable<T> sequence more than once because deferred iterators re-execute upstream predicates/projections on every traversal unless materialized once into a concrete collection.",
    negative_case = "Manual on-request only (never surfaced automatically on save). Already materialized concrete collections such as `List<T>` or arrays do not re-run deferred iterator pipelines.",
    spoiler_boundary = "L0 is neutral; L1 asks how many times upstream work runs across two traversals; L2 highlights deferred execution vs single materialization; L3 names CA1851 and official doc.",
    curriculum_ref = { book = 1, chapter = 8, topic = "LINQ deferred execution" },
    blind_spot_tags = {},
    respects_no_interfaces = true,
    hunk_scoped = false,
    severity_rank = 2,
    mechanism_rubric = "Deferred queries on BCL `IEnumerable<T>` re-run the entire upstream pipeline on each traversal unless materialized once into a concrete collection such as `List<T>` or an array.",
    levels = {
      [0] = "Question available (<leader>mc)",
      [1] = "This `IEnumerable<T>` sequence is traversed more than once. If the source is a deferred iterator, how many times do the upstream steps execute?",
      [2] = "Deferred `IEnumerable<T>` pipelines re-execute on every traversal (and single-pass streams can yield different results or fail on the second pass). How do you evaluate the sequence once?",
      [3] = "Mechanism (`CA1851` — repeated enumeration): Materialize once with `.ToList()` or `.ToArray()` (or accept a concrete `List<T>` / `T[]`) when a sequence must be inspected multiple times.",
    },
  },

  -- ==================== 3. SYNTAX-ONLY MANUAL TOPICS (NEVER AUTOMATIC) ====================
  {
    id = "COACH_NULL_FORGIVING",
    habit = "nullability",
    topic_id = "nullability",
    unit_id = "w02",
    unit_ids = { "w02" },
    automatic = false,
    manual_only = true,
    syntax_only = true,
    review_status = "pending_human_review",
    title = "Null-forgiving `!` operator has zero runtime effect",
    roslyn_codes = {},
    doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/operators/null-forgiving",
    doc_title = "! (null-forgiving) operator (C# reference)",
    extra_docs = {
      {
        title = "NullReferenceException Class",
        url = "https://learn.microsoft.com/en-us/dotnet/api/system.nullreferenceexception",
      },
    },
    cited_claim = "The postfix null-forgiving operator `!` only tells the compiler's static flow analysis to treat an expression as not-null; it emits zero runtime null checks, so an actually null value still throws NullReferenceException.",
    negative_case = "Syntax-only manual topic: NEVER automatic on save and NEVER manufactures CS/CA diagnostic codes from `!`.",
    spoiler_boundary = "L0 is neutral; L1 asks what runtime instruction `!` emits if the reference is actually null; L2 clarifies static suppression vs runtime guard; L3 names the operator and official doc.",
    curriculum_ref = { book = 1, chapter = 4, topic = "Null-forgiving operator vs runtime checks" },
    blind_spot_tags = { "verify-not-guess", "null-vs-bounds" },
    respects_no_interfaces = true,
    hunk_scoped = false,
    severity_rank = 2,
    mechanism_rubric = "The postfix `!` operator has zero runtime effect — it only silences the compiler's static flow warning. If the value is actually null at runtime, a NullReferenceException still occurs.",
    levels = {
      [0] = "Question available (<leader>mc)",
      [1] = "This expression uses postfix `!`. If the reference is actually `null` at runtime, what runtime check does `!` perform?",
      [2] = "`!` emits zero runtime instructions — it only suppresses a static compiler warning. What runtime guard verifies the reference before dereferencing?",
      [3] = "Mechanism (null-forgiving `!` operator): `!` has zero effect at runtime; if the reference is `null`, dereferencing still throws `NullReferenceException`. Use explicit runtime guards (`is not null`, `?? throw`, or `ArgumentNullException.ThrowIfNull`) when null is possible.",
    },
  },
  {
    id = "COACH_MUTABLE_STRUCT",
    habit = "types_oop",
    topic_id = "class-vs-struct",
    unit_id = "w03",
    unit_ids = { "w01", "w03" },
    automatic = false,
    manual_only = true,
    syntax_only = true,
    review_status = "pending_human_review",
    title = "Value-copy semantics and mutable struct state",
    roslyn_codes = {},
    doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/builtin-types/struct",
    doc_title = "Structure types (C# reference)",
    extra_docs = {
      {
        title = "Choosing Between Class and Struct",
        url = "https://learn.microsoft.com/en-us/dotnet/standard/design-guidelines/choosing-between-class-and-struct",
      },
    },
    cited_claim = "Structure types have value semantics: assigning, returning, or passing a struct copies its field values, so mutating a copy does not change the original variable (and readonly contexts force defensive copies on non-readonly members).",
    negative_case = "Syntax-only manual topic: NEVER automatic on save, NEVER manufactures CA/CS codes from a struct setter, and NEVER teaches 'struct means stack' or a byte-size cutoff as a language law.",
    spoiler_boundary = "L0 is neutral; L1 asks whether mutating a copy read from a property or list changes the stored value; L2 distinguishes copying a value from sharing a reference; L3 explains value-copy semantics and cites official struct docs.",
    curriculum_ref = { book = 1, chapter = 3, topic = "Value types (struct) vs reference types (class)" },
    blind_spot_tags = { "class-vs-struct", "ref-by-value" },
    respects_no_interfaces = true,
    hunk_scoped = false,
    severity_rank = 3,
    mechanism_rubric = "Structs are copied by value on assignment, property/indexer reads, and ordinary parameter passing. Mutating a copied struct leaves the stored value untouched (and readonly fields trigger defensive copies on non-readonly members); prefer immutable `readonly struct` for value semantics or a concrete `class` for shared mutable identity.",
    levels = {
      [0] = "Question available (<leader>mc)",
      [1] = "If a caller reads a `struct` value into a local variable (or passes it by value) and mutates one of its fields, does the original stored value change?",
      [2] = "Assigning or passing a `struct` copies each field value into the new variable slot rather than creating an alias to the original storage. Trace which storage slot received the mutation.",
      [3] = "Mechanism (value-copy semantics): `struct` values are copied on assignment, property reads, and by-value calls — mutating a copy leaves the original unchanged, and `readonly` storage triggers defensive copies when calling non-`readonly` members. Prefer `readonly struct` for immutable values and a concrete `class` for mutable shared entities.",
    },
  },

  -- ==================== 4. PREDICTIVE MECHANISM CONTRASTS (MANUAL ONLY) ====================
  -- NOTE: COACH_REF_BY_VALUE MUST stay first in predictive_exercises() for clean-line chooser stability.
  {
    id = "COACH_REF_BY_VALUE",
    aliases = { "shipment", "ref-by-value", "copies", "copying", "w01" },
    kind = "predictive",
    manual_only = true,
    automatic = false,
    review_status = "pending_human_review",
    studio_formal_item = false,
    habit = "types_oop",
    topic_id = "ref-by-value",
    unit_id = "w01",
    unit_ids = { "w01", "w03" },
    -- Never displayed before L3 (or before commitment at L1):
    title = "Reference parameters passed by value vs by ref, and struct copies with reference fields",
    -- Spoiler-free label for the clean-line <leader>mc practice chooser:
    chooser_label = "Shipment batch adjustment (predict caller state)",
    roslyn_codes = {},
    doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/keywords/method-parameters",
    doc_title = "Method parameters (C# reference)",
    extra_docs = {
      {
        title = "Structure types (C# reference)",
        url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/builtin-types/struct",
      },
      {
        title = "Unit testing best practices (.NET)",
        url = "https://learn.microsoft.com/en-us/dotnet/core/testing/unit-testing-best-practices",
      },
    },
    cited_claim = "Passing a reference-type variable by value copies the reference into a separate parameter variable (mutation affects the shared object; reassignment only rebinds the parameter), passing by `ref` aliases the caller's variable directly, and copying a struct copies each field value without deep-cloning referenced collections.",
    negative_case = "Manual-only predictive contrast (never automatic on save, never manufactures CA/CS codes). Never teaches 'struct means stack' or a size threshold as language law, and keeps concrete types without interface extraction.",
    spoiler_boundary = "Chooser label, L0, and L1 omit the title, rule ID, citations, rubric, oracle numbers (5/5, 20/5), Check instructions, and later ref/struct variants until the learner commits a prediction for the current case.",
    fixture_dir = "tests/fixtures/Shipment",
    positive_fixture = "ShipmentBatch.cs",
    negative_fixture = "ShipmentTests.cs",
    curriculum_ref = { book = 1, chapter = 2, topic = "Parameters, value copies, and reference identity" },
    blind_spot_tags = { "ref-by-value", "class-vs-struct", "verify-not-guess" },
    respects_no_interfaces = true,
    allow_skeleton = true,
    hunk_scoped = false,
    severity_rank = 3,
    -- Never displayed before commitment (or before L3):
    mechanism_rubric = "Passing a class variable without `ref` copies the reference into the parameter's own variable slot: mutating through that copy updates the shared Shipment (both caller variables see 5), while reassigning the parameter only rebinds the callee's slot (both caller variables still see 5). Passing the first variable by `ref` aliases that caller variable directly, so reassigning the parameter rebinds only the first caller variable to the count-20 Shipment while the second alias still sees 5. Copying a struct copies its field values — for a mutable List field, both copies hold references to the same list until one struct's field is reassigned.",
    stages = {
      {
        id = "by_value",
        label = "Case 1 of 3",
        setup = "Two caller variables (`first` and `alias`) point to the same `Shipment` with `Count = 4`. A method takes an ordinary `Shipment` parameter, increments its `Count`, and then assigns a different `Shipment` with `Count = 20` to that parameter.",
        before_running = "What count does each caller variable see on return? Which line could change your answer? What single observation would make you change your mind?",
        check = "Break after the increment and again after the assignment. Compare both caller variables with the parameter.",
        doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/keywords/method-parameters",
        doc_title = "Method parameters (C# reference)",
      },
      {
        id = "by_ref",
        label = "Case 2 of 3",
        change_one_thing = "Pass the first variable by `ref` (with a fresh `Count = 4` setup). Predict both counts again.",
        before_running = "With `first` passed by `ref` and a fresh `Count = 4` setup, what count does each caller variable see on return? Which line changes the outcome?",
        check = "Break after the increment and again after the assignment. Compare `first`, `alias`, and the `ref` parameter.",
        doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/keywords/method-parameters",
        doc_title = "Method parameters (C# reference)",
      },
      {
        id = "struct_mutable_list",
        label = "Case 3 of 3",
        change_one_thing = "Repeat with a `struct` holding a mutable `List<int>` field. Copy the struct to a second variable, add an entry to the list, then replace the list field on one variable.",
        before_running = "After adding an entry and then replacing the list field on one copy, what entries does each struct variable observe? What was copied and what was not?",
        check = "Break after adding an entry and again after reassigning the list field. Compare the list references held by both struct variables.",
        doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/builtin-types/struct",
        doc_title = "Structure types (C# reference)",
      },
    },
    levels = {
      [0] = "Question available (<leader>mc)",
      [1] = "Two caller variables (`first` and `alias`) point to the same `Shipment` with `Count = 4`. A method takes an ordinary `Shipment` parameter, increments its `Count`, and then assigns a different `Shipment` with `Count = 20` to that parameter.\n\n**Before running** · What count does each caller variable see on return? Which line could change your answer?",
      [2] = "Track the caller's variable and the callee's variable separately. Ask two distinct questions: which object's state was mutated, and which variable's storage slot was reassigned?",
      [3] = "Mechanism: Passing a reference-type argument without `ref` copies the reference into a separate parameter variable. Mutating through that reference changes the shared object; reassigning the parameter only updates the callee's local slot.\n\nPassing by `ref` aliases the caller's variable itself, so reassigning the parameter updates that caller variable without affecting other aliases.\n\nCopying a `struct` copies each field value — when a field holds a mutable `List<T>` reference, both struct values point to the same list rather than cloning it until one field is reassigned.",
      [4] = "Trace sketch (fill in each blank before checking):\n\n- Before call: caller `first` -> ___ | caller `alias` -> ___ | callee param -> ___\n- After mutation (`shipment.Count += 1`): `first.Count` = ___ | `alias.Count` = ___\n- After rebinding (`shipment = new Shipment(20)`): `first.Count` = ___ | `alias.Count` = ___\n- Which variable slot changed on each line: ___",
    },
  },
  {
    id = "COACH_RESOURCE_OWNERSHIP",
    aliases = { "disposal", "ownership", "export-writer", "w04" },
    kind = "predictive",
    manual_only = true,
    automatic = false,
    review_status = "pending_human_review",
    studio_formal_item = false,
    habit = "disposal",
    topic_id = "resource-ownership",
    unit_id = "w04",
    unit_ids = { "w04" },
    title = "Owned vs borrowed resource disposal across normal and throwing exits",
    chooser_label = "Order export cleanup (predict who closes the writer)",
    roslyn_codes = {},
    doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/statements/using",
    doc_title = "using statement (C# reference)",
    extra_docs = {
      {
        title = "Using objects that implement IDisposable",
        url = "https://learn.microsoft.com/en-us/dotnet/standard/garbage-collection/using-objects",
      },
      {
        title = "CA2000: Dispose objects before losing scope",
        url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2000",
      },
      {
        title = "CA1001: Types that own disposable fields should be disposable",
        url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1001",
      },
      {
        title = "Unit testing best practices (.NET)",
        url = "https://learn.microsoft.com/en-us/dotnet/core/testing/unit-testing-best-practices",
      },
    },
    cited_claim = "A `using` statement or declaration lowers to try/finally and calls BCL IDisposable.Dispose() deterministically on both normal return and exception unwind, whereas leaving scope without `using` relies on non-deterministic GC timing; borrowed writers and factory-transferred writers belong to the caller, not the callee.",
    negative_case = "Manual-only contrast (automatic surface uses real CA2000/CA1001 only). Distinguishes owned local writers (CA2000), owned fields (CA1001), borrowed parameters (callee must not dispose), transferred factory returns (caller owns), and IDE0063 block-using style (already disposes).",
    spoiler_boundary = "Chooser label, L0, and L1 omit CA2000/CA1001, `using`, `IDisposable`, GC timing, disposal counter oracle values, Check steps, and borrowed/field variants until commitment.",
    fixture_dir = "tests/fixtures/Disposal",
    positive_fixture = "OwnedExportWriter.cs",
    negative_fixture = "BorrowedAndFactoryWriters.cs",
    curriculum_ref = { book = 1, chapter = 12, topic = "Deterministic disposal & ownership boundaries" },
    blind_spot_tags = { "gc-non-determinism", "resource-ownership", "verify-not-guess" },
    respects_no_interfaces = true,
    allow_skeleton = true,
    hunk_scoped = false,
    severity_rank = 3,
    mechanism_rubric = "When an export creates its own writer without `using` and throws on row two, DisposeCount stays 0 because leaving scope does not run cleanup deterministically and GC timing cannot guarantee cleanup. Wrapping the owned writer in `using` runs Dispose() in finally on both normal and throwing exits (DisposeCount == 1). When the caller passes a borrowed writer (or receives one from a factory), the caller owns lifetime so the callee leaves DisposeCount at 0 until the caller exits its own `using`.",
    stages = {
      {
        id = "owned_local_throw",
        label = "Case 1 of 3",
        setup = "An `OrderExport` creates its own `CountingReportWriter`, writes row one, and throws on row two. Compare an unwrapped local variable against a scoped cleanup block.",
        before_running = "The export throws on row two. Who closes the writer, and when? What single observation would make you change your mind?",
        check = "Catch the row-two exception in a focused test and inspect `writer.DisposeCount` on both the normal return and the throwing exit.",
        doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/statements/using",
        doc_title = "using statement (C# reference)",
      },
      {
        id = "borrowed_writer",
        label = "Case 2 of 3",
        change_one_thing = "Pass a caller-created `CountingReportWriter` into the exporter, then write a footer row after the exporter returns.",
        before_running = "With the writer passed in from the caller, what should `DisposeCount` be right after the exporter returns — and what happens to the caller's footer row if the callee closes it?",
        check = "Inspect `writer.DisposeCount` immediately after the exporter returns, write the footer row, and inspect `DisposeCount` again after the caller exits its scope.",
        doc_url = "https://learn.microsoft.com/en-us/dotnet/standard/garbage-collection/using-objects",
        doc_title = "Using objects that implement IDisposable",
      },
      {
        id = "owned_field_vs_factory",
        label = "Case 3 of 3",
        change_one_thing = "Compare a concrete `BatchExporter` holding an owned writer field against a factory method that creates and returns a writer to the caller.",
        before_running = "Who owns cleanup for the factory's returned writer vs the class's owned field? Can GC timing guarantee when either writer closes?",
        check = "Verify `DisposeCount` is 0 immediately after the factory returns (and 1 after caller cleanup), and compare an owning class with and without BCL `IDisposable`.",
        doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1001",
        doc_title = "CA1001: Types that own disposable fields should be disposable",
      },
    },
    levels = {
      [0] = "Question available (<leader>mc)",
      [1] = "An `OrderExport` creates its own `CountingReportWriter`, writes row one, and throws on row two.\n\n**Before running** · The export throws on row two. Who closes the writer, and when?",
      [2] = "Separate who allocated the writer from who merely borrowed it. Trace both the normal return path and the row-two exception path — leaving scope does not trigger deterministic cleanup on its own.",
      [3] = "Mechanism (resource ownership & deterministic disposal): `using` lowers to `try/finally` so BCL `IDisposable.Dispose()` runs deterministically on both normal and throwing exits; GC timing cannot guarantee cleanup.\n\nKeep four cases distinct: owned local (`CA2000`), owned field on a concrete class (`CA1001`), borrowed collaborator (caller disposes), and transferred factory return (caller disposes).",
      [4] = "Ownership trace sketch (fill in each blank before checking):\n\n- Owned local without `using`, throws on row two: `DisposeCount` = ___\n- Owned local with `using`, throws on row two: `DisposeCount` = ___\n- Borrowed parameter right after callee returns: `DisposeCount` = ___ | owner = ___\n- Owned field vs factory return — who disposes each: ___",
    },
  },
  {
    id = "COACH_DISPATCH_CONTRAST",
    aliases = { "dispatch", "fee-schedule", "new-vs-override", "w03" },
    kind = "predictive",
    manual_only = true,
    automatic = false,
    method_drill_only = true,
    review_status = "pending_human_review",
    studio_formal_item = false,
    habit = "types_oop",
    topic_id = "new-vs-override",
    unit_id = "w03",
    unit_ids = { "w03" },
    title = "Hidden method (`new`) vs polymorphic `virtual`/`override` dispatch",
    chooser_label = "Fee schedule call sites (predict which body runs)",
    roslyn_codes = {},
    doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/programming-guide/classes-and-structs/versioning-with-the-override-and-new-keywords",
    doc_title = "Versioning with the Override and New Keywords (C#)",
    extra_docs = {
      {
        title = "CS0108: Member hides inherited member; missing new keyword",
        url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/cs0108",
      },
      {
        title = "CS0114: Member hides inherited member; missing override keyword",
        url = "https://learn.microsoft.com/en-us/dotnet/csharp/misc/cs0114",
      },
      {
        title = "Unit testing best practices (.NET)",
        url = "https://learn.microsoft.com/en-us/dotnet/core/testing/unit-testing-best-practices",
      },
    },
    cited_claim = "Overriding a `virtual` method replaces the inherited virtual dispatch entry so calls through a base-typed variable invoke the derived method at runtime, whereas hiding a method (unintentionally as CS0108/CS0114 or explicitly with `new`) resolves statically according to the variable's declared compile-time type.",
    negative_case = "Manual-only comparison (explicit `new` hiding compiles cleanly with zero warnings and never triggers automatic CS0108/CS0114). Restricted strictly to methods; uses concrete fee-schedule classes with zero interface extraction.",
    spoiler_boundary = "Chooser label, L0, and L1 omit `override`, `new`, `virtual`, CS0108, CS0114, vtable/static-dispatch terminology, Check instructions, and later variants until the learner commits a prediction.",
    fixture_dir = "tests/fixtures/Dispatch",
    positive_fixture = "AccidentalHidingFeeSchedule.cs",
    negative_fixture = "IntentionalNewAndOverrideFeeSchedule.cs",
    curriculum_ref = { book = 1, chapter = 3, topic = "Virtual dispatch (override) vs hiding (new)" },
    blind_spot_tags = { "new-vs-override", "verify-not-guess" },
    respects_no_interfaces = true,
    allow_skeleton = true,
    hunk_scoped = false,
    severity_rank = 3,
    mechanism_rubric = "Calling a hidden method through a base-declared variable invokes the base method body because hiding creates a separate non-polymorphic slot bound to the variable's compile-time type. Calling an `override` of a `virtual` method through either declared type dispatches dynamically to the derived body. Explicit `new` silences CS0108/CS0114 without making the call polymorphic.",
    stages = {
      {
        id = "hidden_method",
        label = "Case 1 of 3",
        setup = "One concrete derived fee schedule instance is held in a base-typed variable (`BaseFeeSchedule`) and also in a derived-typed variable (`BulkFeeSchedule`), where the derived class declares the same `CalculateFee(decimal)` method without replacing the base slot.",
        before_running = "The same fee schedule is called through two declared types. Which body runs on each call? What single observation would make you change your mind?",
        check = "Break inside both `CalculateFee` method bodies and compare the returned fee from the base variable vs the derived variable.",
        doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/programming-guide/classes-and-structs/versioning-with-the-override-and-new-keywords",
        doc_title = "Versioning with the Override and New Keywords (C#)",
      },
      {
        id = "virtual_override",
        label = "Case 2 of 3",
        change_one_thing = "Mark the base method `virtual` and the derived method `override`, using a fresh instance held through both declared types.",
        before_running = "With `virtual` and `override` in place, which method body runs through the base variable and which runs through the derived variable?",
        check = "Break in both method bodies again and compare both return values.",
        doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/programming-guide/classes-and-structs/versioning-with-the-override-and-new-keywords",
        doc_title = "Versioning with the Override and New Keywords (C#)",
      },
      {
        id = "intentional_new",
        label = "Case 3 of 3",
        change_one_thing = "Use explicit `new` on the derived method (which compiles cleanly with zero warnings) and call the same instance through both declared types.",
        before_running = "Does adding explicit `new` change which method body runs through the base variable, or only acknowledge hiding to the compiler?",
        check = "Run the focused dispatch test and compare the base-typed call result with the derived-typed call result.",
        doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/cs0108",
        doc_title = "CS0108: Member hides inherited member; missing new keyword",
      },
    },
    levels = {
      [0] = "Question available (<leader>mc)",
      [1] = "One concrete derived fee schedule instance is held in a base-typed variable and in a derived-typed variable.\n\n**Before running** · The same fee schedule is called through two declared types. Which body runs?",
      [2] = "Separate the declared compile-time type of the variable from the runtime type of the instance. Break in both method bodies and observe whether the call resolves statically or dynamically.",
      [3] = "Mechanism (method dispatch — `new` vs `override`): Hiding a method (`CS0108`, `CS0114`, or intentional `new`) binds calls statically to the variable's declared type (`Base` runs base; `Derived` runs derived). Marking the base method `virtual` and derived method `override` dispatches dynamically to the runtime object's implementation.\n\nKeep this two-call drill on concrete methods only — never extract an interface to solve concrete class dispatch.",
      [4] = "Dispatch trace sketch (fill in each blank before checking — methods only):\n\n- Hidden method (`new` / `CS0108` / `CS0114`): `baseVar.CalculateFee(...)` runs ___ | `derivedVar.CalculateFee(...)` runs ___\n- Virtual + `override`: `baseVar.CalculateFee(...)` runs ___ | `derivedVar.CalculateFee(...)` runs ___\n- Does explicit `new` change runtime dispatch? ___",
    },
  },
  {
    id = "COACH_BOUNDS_CHECKS",
    aliases = { "bounds", "runtime-checks", "null-vs-bounds", "w02" },
    kind = "predictive",
    manual_only = true,
    automatic = false,
    review_status = "pending_human_review",
    studio_formal_item = false,
    habit = "runtime",
    topic_id = "null-vs-bounds",
    unit_id = "w02",
    unit_ids = { "w02" },
    title = "Null dereference vs array bounds failure and JIT range-check semantics",
    chooser_label = "Batch order slot lookup (predict first failure)",
    roslyn_codes = {},
    doc_url = "https://learn.microsoft.com/en-us/dotnet/api/system.nullreferenceexception",
    doc_title = "NullReferenceException Class",
    extra_docs = {
      {
        title = "IndexOutOfRangeException Class",
        url = "https://learn.microsoft.com/en-us/dotnet/api/system.indexoutofrangeexception",
      },
      {
        title = "Unsafe code, pointer types, and function pointers (JIT bounds check notes)",
        url = "https://learn.microsoft.com/en-us/dotnet/standard/unsafe-code/best-practices",
      },
      {
        title = "Unit testing best practices (.NET)",
        url = "https://learn.microsoft.com/en-us/dotnet/core/testing/unit-testing-best-practices",
      },
    },
    cited_claim = "Array indexing verifies 0 <= index < array.Length before reading the element (throwing IndexOutOfRangeException when out of range), whereas dereferencing a null element read from a valid slot throws NullReferenceException. A clean build cannot establish a valid runtime index, and while the JIT can eliminate redundant bounds checks in recognized loops, observing an exception alone says nothing about a particular machine instruction.",
    negative_case = "Manual or matching test-failure drill only (never automatic on save, never manufactures CA/CS codes). Never conflates a successful build with index validity, and never claims an exception proves a specific JIT machine instruction.",
    spoiler_boundary = "Chooser label, L0, and L1 omit exception type names (`NullReferenceException`, `IndexOutOfRangeException`), JIT bounds-check notes, citations, Check instructions, and later index == Length variants until the learner commits a prediction.",
    fixture_dir = "tests/fixtures/Bounds",
    positive_fixture = "BatchOrderLookup.cs",
    negative_fixture = "BoundsTests.cs",
    curriculum_ref = { book = 1, chapter = 2, topic = "Runtime array bounds checks vs null dereference" },
    blind_spot_tags = { "jit-bounds-check", "null-vs-bounds", "verify-not-guess" },
    respects_no_interfaces = true,
    allow_skeleton = true,
    hunk_scoped = false,
    severity_rank = 3,
    mechanism_rubric = "In `orders[index]!.Total`, the CLR checks array bounds first (`0 <= index < orders.Length`): when `index == orders.Length`, indexing fails immediately with `IndexOutOfRangeException` before any member access runs. When `index` is in range (`1` of length `3`) and `orders[1]` is `null`, indexing succeeds and dereferencing `.Total` throws `NullReferenceException` (`!` emits no runtime check). A successful build proves syntax/types only, never a valid index; the JIT can eliminate redundant bounds checks in proven loops, and observing an exception alone says nothing about a particular machine instruction.",
    stages = {
      {
        id = "in_range_null",
        label = "Case 1 of 3",
        setup = "A `BatchOrder?[]` of length 3 has `orders[1] == null`, and the code compiles cleanly before evaluating `orders[1]!.Total`.",
        before_running = "Which operation fails first, and what runtime failure do you predict? What single observation would make you change your mind?",
        check = "Break on the lookup line (or run the focused test) and observe whether array indexing or member access fails, and record the exact exception type.",
        doc_url = "https://learn.microsoft.com/en-us/dotnet/api/system.nullreferenceexception",
        doc_title = "NullReferenceException Class",
      },
      {
        id = "index_equals_length",
        label = "Case 2 of 3",
        change_one_thing = "With a fresh length-3 array, evaluate `orders[orders.Length]!.Total` where `index == orders.Length`.",
        before_running = "Even though the project builds cleanly, which operation fails first now and what runtime failure occurs?",
        check = "Step in the debugger (or run the focused test) to verify the exact exception type before any member access executes.",
        doc_url = "https://learn.microsoft.com/en-us/dotnet/api/system.indexoutofrangeexception",
        doc_title = "IndexOutOfRangeException Class",
      },
      {
        id = "bounds_vs_jit",
        label = "Case 3 of 3",
        change_one_thing = "Compare the out-of-range lookup (`index == orders.Length`) with a valid loop `for (int i = 0; i < orders.Length; i++)` over non-null orders.",
        before_running = "If the out-of-range test throws an exception, does observing that exception alone tell you which machine instruction the JIT emitted or eliminated inside the in-range loop?",
        check = "Run both tests and compare the observed behavior with the official .NET JIT bounds-check guidance.",
        doc_url = "https://learn.microsoft.com/en-us/dotnet/standard/unsafe-code/best-practices",
        doc_title = "Unsafe code, pointer types, and function pointers (JIT bounds check notes)",
      },
    },
    levels = {
      [0] = "Question available (<leader>mc)",
      [1] = "A `BatchOrder?[]` of length 3 has `orders[1] == null`, and code evaluates `orders[1]!.Total`.\n\n**Before running** · Which operation fails first?",
      [2] = "Separate the expression into two runtime steps: (1) checking `0 <= index < orders.Length` to read the slot, and (2) reading `.Total` from the reference in that slot. Remember a clean build cannot verify a runtime index.",
      [3] = "Mechanism (runtime checks — null dereference vs array bounds): Array indexing checks `0 <= index < Length` first, throwing `IndexOutOfRangeException` when `index == Length` or `index < 0`. When the index is in range and the slot holds `null`, reading `.Total` throws `NullReferenceException` (`!` emits zero runtime check).\n\nThe JIT can eliminate redundant bounds checks in recognized in-range loops, and observing an exception alone says nothing about a particular machine instruction.",
      [4] = "Runtime order sketch (fill in each blank before checking):\n\n- `orders[1]!.Total` (length 3, `orders[1] == null`): step 1 (index check) = ___ | step 2 (`.Total` dereference) = ___ | exception = ___\n- `orders[orders.Length]!.Total`: step 1 (index check) = ___ | does `.Total` execute? ___ | exception = ___\n- Does observing an exception prove a specific JIT machine instruction? ___",
    },
  },
}

-- Historical / retired v3 rule IDs preserved ONLY for reading legacy ledgers and topic/unit lookup.
-- NEVER returned by `by_roslyn_code()` and NEVER surfaced automatically.
M.HISTORICAL_RULES = {
  IDE0063 = { id = "IDE0063", retired = true, reason = "style_preference_not_leak", habit = "style", topic_id = "gc-non-determinism", unit_id = "w04" },
  CA1063 = { id = "CA1063", retired = true, reason = "separate_from_ca1001", habit = "disposal", topic_id = "resource-ownership", unit_id = "w04" },
  VSTHRD100 = { id = "VSTHRD100", retired = true, reason = "deferred_for_review", habit = "async", topic_id = "async-void", unit_id = "w05" },
  RCS1229 = { id = "RCS1229", retired = true, reason = "unproven_roslynator_alias", habit = "async", topic_id = "async-void", unit_id = "w05" },
  CA1849 = { id = "CA1849", retired = true, reason = "never_manufacture_from_result", habit = "async", topic_id = "sync-over-async", unit_id = "w05" },
  VSTHRD002 = { id = "VSTHRD002", retired = true, reason = "deferred_for_review", habit = "async", topic_id = "sync-over-async", unit_id = "w05" },
  CA1031 = { id = "CA1031", retired = true, reason = "deferred_for_review", habit = "exceptions", topic_id = "exception-handling", unit_id = "w04" },
  RCS1075 = { id = "RCS1075", retired = true, reason = "unproven_roslynator_alias", habit = "exceptions", topic_id = "exception-handling", unit_id = "w04" },
  CA1826 = { id = "CA1826", retired = true, reason = "linq_micro_style", habit = "linq", topic_id = "linq-performance", unit_id = "w06" },
  CA1827 = { id = "CA1827", retired = true, reason = "linq_micro_style", habit = "linq", topic_id = "linq-performance", unit_id = "w06" },
  CA1860 = { id = "CA1860", retired = true, reason = "linq_micro_style", habit = "linq", topic_id = "linq-performance", unit_id = "w06" },
  CA1502 = { id = "CA1502", retired = true, reason = "editorconfig_and_analyzers", habit = "naming", topic_id = "complexity", unit_id = "w03" },
  CA1505 = { id = "CA1505", retired = true, reason = "editorconfig_and_analyzers", habit = "naming", topic_id = "complexity", unit_id = "w03" },
  IDE1006 = { id = "IDE1006", retired = true, reason = "editorconfig_naming_style", habit = "naming", topic_id = "naming", unit_id = "w01" },
  CA1707 = { id = "CA1707", retired = true, reason = "editorconfig_naming_style", habit = "naming", topic_id = "naming", unit_id = "w01" },
}

local BY_ID = {}
local BY_ROSLYN = {}
local EXERCISES = {}
local EXERCISE_BY_KEY = {}

for _, rule in ipairs(RULES) do
  BY_ID[rule.id] = rule
  for _, code in ipairs(rule.roslyn_codes or {}) do
    BY_ROSLYN[code] = rule
  end
  if rule.kind == "predictive" then
    table.insert(EXERCISES, rule)
    EXERCISE_BY_KEY[rule.id:lower()] = rule
    for _, alias in ipairs(rule.aliases or {}) do
      EXERCISE_BY_KEY[tostring(alias):lower()] = rule
    end
  end
end

-- ==================== CATALOG LOOKUP API ====================

function M.all()
  return RULES
end

function M.count()
  return #RULES
end

function M.get(id)
  return BY_ID[id]
end

function M.get_historical(id)
  return BY_ID[id] or M.HISTORICAL_RULES[id]
end

function M.automatic_rules()
  local out = {}
  for _, rule in ipairs(RULES) do
    if rule.automatic == true then
      table.insert(out, rule)
    end
  end
  return out
end

function M.predictive_exercises()
  return EXERCISES
end

function M.get_exercise(id_or_alias)
  if type(id_or_alias) ~= "string" or id_or_alias == "" then
    return nil
  end
  return BY_ID[id_or_alias] or EXERCISE_BY_KEY[id_or_alias:lower()]
end

function M.is_verified_url(url)
  if type(url) ~= "string" or url == "" then
    return false
  end
  if url:find("?", 1, true) or url:find("#", 1, true) or url:find("%s") then
    return false
  end
  return M.VERIFIED_DOC_URLS[url] == true
end

function M.doc_url_for_code(code)
  if type(code) == "table" then
    code = code.value or code[1]
  end
  if type(code) ~= "string" or code == "" then
    return nil
  end
  local url = CODE_DOC_URLS[code]
  if url and M.is_verified_url(url) then
    return url
  end
  local rule = BY_ROSLYN[code] or BY_ID[code]
  if rule and rule.exact_code_docs and rule.exact_code_docs[code] and M.is_verified_url(rule.exact_code_docs[code].url) then
    return rule.exact_code_docs[code].url
  end
  if rule and M.is_verified_url(rule.doc_url) then
    return rule.doc_url
  end
  return nil
end

function M.topic_for_rule(id)
  local rule = BY_ID[id] or M.HISTORICAL_RULES[id]
  if not rule then
    return nil
  end
  if type(rule.topic_id) == "string" and rule.topic_id ~= "" then
    return rule.topic_id
  end
  if type(rule.blind_spot_tags) == "table" and rule.blind_spot_tags[1] then
    return rule.blind_spot_tags[1]
  end
  return nil
end

function M.unit_for_rule(id)
  local rule = BY_ID[id] or M.HISTORICAL_RULES[id]
  if not rule then
    return nil
  end
  return rule.unit_id
end

function M.by_roslyn_code(code)
  if not code then
    return nil
  end
  if type(code) == "table" then
    code = code.value or code[1]
  end
  local key = tostring(code)
  if M.FORBIDDEN_ACTIVE_CODES[key] or key:match("^IDE%d+") or key:match("^RCS%d+") then
    return nil
  end
  return BY_ROSLYN[key]
end

-- ==================== IN-MEMORY BLIND-SPOT STATE (ZERO DISK I/O) ====================

local active_blind_spots = {
  tags = nil,
  rule_ids = nil,
}

--- Optional in-memory update pushed by coach/bridge.lua after validating a snapshot.
--- Zero disk I/O happens inside coach/rules.lua.
function M.set_active_blind_spots(tags, rule_ids)
  active_blind_spots.tags = (type(tags) == "table" and next(tags) ~= nil) and tags or nil
  active_blind_spots.rule_ids = (type(rule_ids) == "table" and next(rule_ids) ~= nil) and rule_ids or nil
end

function M.reload_snapshot(sanitized_snapshot)
  if type(sanitized_snapshot) ~= "table" then
    active_blind_spots.tags = nil
    active_blind_spots.rule_ids = nil
    return
  end
  local tags = {}
  local rids = {}
  if type(sanitized_snapshot.blind_spots) == "table" then
    for _, bs in ipairs(sanitized_snapshot.blind_spots) do
      if type(bs) == "table" then
        if type(bs.id) == "string" and bs.id ~= "" then
          tags[bs.id] = true
        end
        if type(bs.rule_ids) == "table" then
          for _, rid in ipairs(bs.rule_ids) do
            if type(rid) == "string" and rid ~= "" then
              rids[rid] = true
            end
          end
        end
      end
    end
  end
  if type(sanitized_snapshot.ide_focus_rules) == "table" then
    for _, rid in ipairs(sanitized_snapshot.ide_focus_rules) do
      if type(rid) == "string" and rid ~= "" then
        rids[rid] = true
      end
    end
  end
  M.set_active_blind_spots(tags, rids)
end

function M.has_blind_spot(rule, active_tags)
  if not rule then
    return false
  end
  if active_tags then
    for _, tag in ipairs(rule.blind_spot_tags or {}) do
      if active_tags[tag] then
        return true
      end
    end
    return false
  end

  if active_blind_spots.rule_ids and rule.id and active_blind_spots.rule_ids[rule.id] then
    return true
  end
  local lookup = active_blind_spots.tags or M.DEFAULT_BLIND_SPOTS
  for _, tag in ipairs(rule.blind_spot_tags or {}) do
    if lookup[tag] then
      return true
    end
  end
  return false
end

-- ==================== CATALOG CURATION & QUALITY VALIDATOR ====================

local INTERFACE_ADVICE_PATTERNS = {
  "extract an interface",
  "extract interface",
  "introduce an interface",
  "define an interface",
  "create an interface",
  "add an interface",
  "behind an interface",
  "use an interface instead",
  "program to an interface",
  "interface for testing",
  "mock interface",
  "wrap in an interface",
  "prefer interfaces over concrete",
  "replace with an interface",
}

local FORBIDDEN_MYTH_PATTERNS = {
  "struct means stack",
  "structs live on the stack",
  "structs are always on the stack",
  "allocated on the stack because it is a struct",
  "<=16 bytes",
  "<= 16 bytes",
  "16 bytes",
  "16%-byte",
}

local CHOOSER_SPOILER_PATTERNS = {
  "ref%-by%-value",
  "by ref",
  "struct",
  "ca2000",
  "ca1001",
  "cs0108",
  "cs0114",
  "idisposable",
  "override",
  "nullreferenceexception",
  "indexoutofrangeexception",
}

function M.has_interface_advice(text)
  if type(text) ~= "string" or text == "" then
    return false, nil
  end
  local lower = text:lower()
  for _, pat in ipairs(INTERFACE_ADVICE_PATTERNS) do
    if lower:find(pat, 1, true) then
      -- Allow explicit prohibitions like "never extract an interface" or "without interface extraction".
      local neg_ok = lower:find("never " .. pat, 1, true)
        or lower:find("do not " .. pat, 1, true)
        or lower:find("zero interface extraction", 1, true)
        or lower:find("without interface extraction", 1, true)
      if not neg_ok then
        return true, pat
      end
    end
  end
  return false, nil
end

function M.has_forbidden_myth(text)
  if type(text) ~= "string" or text == "" then
    return false, nil
  end
  local lower = text:lower()
  for _, pat in ipairs(FORBIDDEN_MYTH_PATTERNS) do
    local s = lower:find(pat)
    if s then
      local prefix = lower:sub(math.max(1, s - 20), s - 1)
      if not (prefix:find("never", 1, true) or prefix:find("not ", 1, true) or prefix:find("no ", 1, true)) then
        return true, pat
      end
    end
  end
  return false, nil
end

local function collect_rule_texts(rule)
  local texts = {}
  local function add(label, val)
    if type(val) == "string" and val ~= "" then
      table.insert(texts, { label = label, text = val })
    end
  end
  add("title", rule.title)
  add("chooser_label", rule.chooser_label)
  add("mechanism_rubric", rule.mechanism_rubric)
  add("cited_claim", rule.cited_claim)
  add("negative_case", rule.negative_case)
  add("spoiler_boundary", rule.spoiler_boundary)
  if type(rule.levels) == "table" then
    for k, v in pairs(rule.levels) do
      add("levels[" .. tostring(k) .. "]", v)
    end
  end
  if type(rule.stages) == "table" then
    for i, st in ipairs(rule.stages) do
      add("stages[" .. i .. "].setup", st.setup)
      add("stages[" .. i .. "].before_running", st.before_running)
      add("stages[" .. i .. "].change_one_thing", st.change_one_thing)
      add("stages[" .. i .. "].check", st.check)
    end
  end
  return texts
end

--- Validate a single rule entry against Strategy §5 & P10 catalog invariants.
--- Returns ok (boolean), errors (string[]).
function M.validate_rule(rule)
  local errs = {}
  local function fail(msg)
    table.insert(errs, msg)
  end

  if type(rule) ~= "table" or type(rule.id) ~= "string" or rule.id == "" then
    return false, { "missing_rule_id" }
  end

  -- 1. Verified exact official URL required on primary doc_url, extra_docs, exact_code_docs, and stages.
  if not M.is_verified_url(rule.doc_url) then
    fail("unverified_or_missing_doc_url:" .. tostring(rule.doc_url))
  end
  for i, doc in ipairs(rule.extra_docs or {}) do
    if type(doc) ~= "table" or not M.is_verified_url(doc.url) then
      fail("unverified_extra_doc_url[" .. i .. "]:" .. tostring(type(doc) == "table" and doc.url or doc))
    end
  end
  if type(rule.exact_code_docs) == "table" then
    for code, doc in pairs(rule.exact_code_docs) do
      if type(doc) ~= "table" or not M.is_verified_url(doc.url) then
        fail("unverified_exact_code_doc[" .. tostring(code) .. "]")
      end
    end
  end
  for i, st in ipairs(rule.stages or {}) do
    if st.doc_url ~= nil and not M.is_verified_url(st.doc_url) then
      fail("unverified_stage_doc_url[" .. i .. "]:" .. tostring(st.doc_url))
    end
  end

  -- 2. Cited claim, negative case, and spoiler boundary required before promotion.
  if type(rule.cited_claim) ~= "string" or #rule.cited_claim < 20 then
    fail("missing_cited_claim")
  end
  if type(rule.negative_case) ~= "string" or #rule.negative_case < 15 then
    fail("missing_negative_case")
  end
  if type(rule.spoiler_boundary) ~= "string" or #rule.spoiler_boundary < 15 then
    fail("missing_spoiler_boundary")
  end

  -- 3. No aliased style warnings or unproven Roslynator aliases.
  local codes = rule.roslyn_codes or {}
  for _, code in ipairs(codes) do
    local s = tostring(code)
    if M.FORBIDDEN_ACTIVE_CODES[s] or s:match("^IDE%d+") or s:match("^RCS%d+") then
      fail("forbidden_style_or_alias_code:" .. s)
    end
    if rule.automatic == true and not M.AUTOMATIC_CODES[s] then
      fail("non_automatic_code_on_automatic_rule:" .. s)
    end
  end

  -- 4. Automatic rules must use only the 4 exact codes and provide exact positive & negative fixtures.
  if rule.automatic == true then
    if #codes == 0 then
      fail("automatic_rule_missing_roslyn_codes")
    end
    if rule.syntax_only == true or rule.kind == "predictive" or rule.manual_only == true then
      fail("manual_or_syntax_rule_marked_automatic")
    end
    if type(rule.fixture_dir) ~= "string" or rule.fixture_dir == "" then
      fail("automatic_rule_missing_fixture_dir")
    end
    if type(rule.positive_fixture) ~= "string" or rule.positive_fixture == "" then
      fail("automatic_rule_missing_positive_fixture")
    end
    if type(rule.negative_fixture) ~= "string" or rule.negative_fixture == "" then
      fail("automatic_rule_missing_negative_fixture")
    end
  end

  -- 5. Syntax-only and predictive topics MUST stay manual-only.
  if rule.syntax_only == true or rule.kind == "predictive" then
    if rule.automatic == true or rule.manual_only ~= true then
      fail("syntax_or_predictive_must_be_manual_only")
    end
    if #codes > 0 then
      fail("syntax_or_predictive_must_not_bind_roslyn_codes")
    end
  end

  -- 6. Neutral L0 spoiler boundary (no rule ID, no star, no URL).
  local l0 = rule.levels and rule.levels[0] or ""
  if l0 == "" then
    fail("missing_level_0")
  else
    if l0:find(rule.id, 1, true) or l0:find("★", 1, true) or l0:lower():find("learn.microsoft.com", 1, true) then
      fail("l0_spoiler_leak")
    end
  end

  -- 7. Predictive exercise invariants (spoiler-free chooser & Stage 1, reviewed L4 sketch).
  if rule.kind == "predictive" then
    if rule.studio_formal_item ~= false then
      fail("predictive_must_set_studio_formal_item_false")
    end
    local cl = tostring(rule.chooser_label or ""):lower()
    if cl == "" then
      fail("predictive_missing_chooser_label")
    else
      for _, pat in ipairs(CHOOSER_SPOILER_PATTERNS) do
        if cl:find(pat) then
          fail("chooser_label_spoiler_leak:" .. pat)
        end
      end
    end
    if not (rule.allow_skeleton == true and type(rule.levels and rule.levels[4]) == "string" and rule.levels[4]:find("___", 1, true)) then
      fail("predictive_missing_reviewed_l4_sketch")
    end
    if type(rule.stages) ~= "table" or #rule.stages < 2 then
      fail("predictive_missing_contrast_stages")
    else
      local s1 = (tostring(rule.stages[1].setup or "") .. "\n" .. tostring(rule.stages[1].before_running or "")):lower()
      if s1:find("learn.microsoft.com", 1, true) or s1:find(rule.id:lower(), 1, true) then
        fail("stage1_spoiler_leak")
      end
    end
  end

  -- 8. Zero interface-extraction advice and zero C# myths across all rule texts.
  for _, entry in ipairs(collect_rule_texts(rule)) do
    local has_iface, pat = M.has_interface_advice(entry.text)
    if has_iface then
      fail("interface_advice_forbidden:" .. entry.label .. ":" .. tostring(pat))
    end
    local has_myth, mpat = M.has_forbidden_myth(entry.text)
    if has_myth then
      fail("forbidden_myth:" .. entry.label .. ":" .. tostring(mpat))
    end
  end

  return #errs == 0, errs
end

--- Validate the entire active catalog (or a custom rule list).
--- Returns ok (boolean), report ({ [rule_id] = errs }).
function M.validate_catalog(list)
  local target = list or RULES
  local report = {}
  local ok_all = true
  for idx, rule in ipairs(target) do
    local ok, errs = M.validate_rule(rule)
    if not ok then
      ok_all = false
      local key = (type(rule) == "table" and rule.id) or ("index_" .. tostring(idx))
      report[key] = errs
    end
  end
  return ok_all, report
end

return M
