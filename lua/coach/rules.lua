-- coach/rules.lua
-- Authoritative C#/.NET coaching rule catalog (16 curated v1 rules).
-- Design invariants:
--   * Zero interface-extraction dogma: concrete business objects are preferred.
--     Interfaces are mentioned ONLY where the BCL requires them (IDisposable,
--     IEnumerable<T>, IComparable<T>).
--   * Direct, technical, mechanism-first copy with zero patronizing filler.
--   * Every doc_url is a real learn.microsoft.com page verified HTTP 200.

local M = {}

M.DEFAULT_BLIND_SPOTS = {
  ["gc-non-determinism"] = true,
  ["jit-bounds-check"] = true,
  ["ref-by-value"] = true,
  ["type-sizes"] = true,
  ["class-vs-struct"] = true,
  ["new-vs-override"] = true,
  ["verify-not-guess"] = true,
}

local RULES = {
  -- ==================== 1. DISPOSAL ====================
  {
    id = "CA2000",
    habit = "disposal",
    title = "Dispose objects before losing scope",
    roslyn_codes = { "CA2000", "IDE0063" },
    ts_query_id = "undisposed_local",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2000",
    doc_title = "CA2000: Dispose objects before losing scope",
    curriculum_ref = { book = 1, chapter = 12, topic = "IDisposable & deterministic disposal" },
    blind_spot_tags = { "gc-non-determinism" },
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 3,
    mechanism_rubric = "The CLR garbage collector is non-deterministic: leaving scope does not release OS handles, and exceptions skip manual Dispose(). `using` lowers to try/finally calling IDisposable.Dispose() deterministically.",
    levels = {
      [0] = "Resource lifetime question (<leader>mc)",
      [1] = "An IDisposable object is allocated here and leaves scope without explicit cleanup. Under the CLR, when is the underlying OS handle or unmanaged resource actually guaranteed to be released?",
      [2] = "The CLR GC is non-deterministic: an unreachable object is not collected when a method returns, and an exception skips trailing cleanup lines. What C# construct guarantees deterministic release at block exit even on throw?",
      [3] = "Pattern: Deterministic disposal via BCL `IDisposable` + `using` declaration (`CA2000` / `IDE0063`). The compiler lowers `using var x = ...;` into `try { ... } finally { x?.Dispose(); }`.\nDoc: CA2000 (press [d] to open)\nCurriculum: Book 1 Ch 1 (GC non-determinism) & Ch 12 (Disposal).",
    },
  },
  {
    id = "CA1001",
    habit = "disposal",
    title = "Types owning disposable fields should be disposable",
    roslyn_codes = { "CA1001", "CA1063" },
    ts_query_id = "disposable_field_owner",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1001",
    doc_title = "CA1001: Types that own disposable fields should be disposable",
    curriculum_ref = { book = 1, chapter = 12, topic = "Owning IDisposable fields" },
    blind_spot_tags = { "gc-non-determinism" },
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 3,
    mechanism_rubric = "When a class stores an owned IDisposable field (e.g. FileStream, SemaphoreSlim, Timer), callers have no deterministic hook to free that resource unless the owning class implements BCL IDisposable and forwards Dispose().",
    levels = {
      [0] = "Owned disposable field lifetime (<leader>mc)",
      [1] = "This concrete class holds a field that implements `IDisposable`, yet the class itself exposes no disposal contract. How can a caller release that field's unmanaged resources before finalization?",
      [2] = "Without implementing the BCL `IDisposable` contract on the owning class, callers cannot wrap instances in `using` and resource lifetime leaks until a non-deterministic finalizer pass. What contract must the owner implement?",
      [3] = "Pattern: Implement BCL `IDisposable` on any concrete type that owns disposable fields (`CA1001` / `CA1063`) and dispose each owned field in `Dispose()`.\nDoc: CA1001 (press [d] to open)\nCurriculum: Book 1 Ch 12 (Disposal patterns).",
    },
  },

  -- ==================== 2. ASYNC / AWAIT ====================
  {
    id = "VSTHRD100",
    habit = "async",
    title = "Avoid async void methods",
    roslyn_codes = { "VSTHRD100", "RCS1229" },
    ts_query_id = "async_void",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/asynchronous-programming/",
    doc_title = "Asynchronous programming with async and await",
    curriculum_ref = { book = 1, chapter = 14, topic = "Async/await & Task state machines" },
    blind_spot_tags = { "verify-not-guess" },
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 3,
    mechanism_rubric = "`async void` has no Task to capture exceptions or completion; thrown exceptions are posted directly to the SynchronizationContext or ThreadPool and crash the process instead of propagating to callers.",
    levels = {
      [0] = "async void exception propagation (<leader>mc)",
      [1] = "This method is declared `async void`. If an exception is thrown after the first `await`, can a caller catch it with `try/catch` around the call site — and where does the exception actually go?",
      [2] = "An `async void` method returns no `Task` handle, so callers cannot `await` completion and unhandled exceptions escape straight to the `SynchronizationContext`/ThreadPool, crashing the process. What return type fixes this outside UI event handlers?",
      [3] = "Pattern: Return `Task` (or `Task<T>`) instead of `async void` (`VSTHRD100`), reserving `async void` strictly for event handler delegates.\nDoc: Asynchronous programming (press [d] to open)\nCurriculum: Book 1 Ch 14 (Concurrency & Asynchrony).",
    },
  },
  {
    id = "CA1849",
    habit = "async",
    title = "Avoid sync-over-async blocking (.Result / .Wait)",
    roslyn_codes = { "CA1849", "VSTHRD002" },
    ts_query_id = "sync_over_async",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1849",
    doc_title = "CA1849: Call async methods when in an async method",
    curriculum_ref = { book = 1, chapter = 14, topic = "Sync-over-async deadlocks & thread starvation" },
    blind_spot_tags = { "verify-not-guess" },
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 3,
    mechanism_rubric = "Calling .Result or .Wait() blocks the current thread while waiting for a continuation that may need the same SynchronizationContext (deadlock) or ThreadPool thread (starvation), and wraps exceptions in AggregateException.",
    levels = {
      [0] = "Blocking on Task (.Result/.Wait) (<leader>mc)",
      [1] = "This code blocks synchronously on a `Task` via `.Result`/`.Wait()`/`.GetResult()`. What happens to the calling thread and any captured `SynchronizationContext` while that call waits?",
      [2] = "Blocking a thread on an incomplete `Task` risks classic SynchronizationContext deadlocks, starves the ThreadPool under load, and wraps failures in `AggregateException`. How do you yield the thread instead?",
      [3] = "Pattern: Async all the way — `await` the `Task` inside an `async` method instead of blocking with `.Result`/`.Wait()` (`CA1849` / `VSTHRD002`).\nDoc: CA1849 (press [d] to open)\nCurriculum: Book 1 Ch 14 (TAP & Deadlocks).",
    },
  },
  {
    id = "CA2016",
    habit = "async",
    title = "Forward CancellationToken parameters",
    roslyn_codes = { "CA2016" },
    ts_query_id = "unforwarded_ct",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2016",
    doc_title = "CA2016: Forward the CancellationToken parameter to methods",
    curriculum_ref = { book = 1, chapter = 14, topic = "Cooperative cancellation" },
    blind_spot_tags = {},
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 2,
    mechanism_rubric = ".NET cancellation is cooperative: an async I/O call cannot abort when the caller cancels unless the CancellationToken is forwarded down the call chain.",
    levels = {
      [0] = "CancellationToken forwarding (<leader>mc)",
      [1] = "An async method here accepts a `CancellationToken` (or is in scope), yet a downstream async call omits it. What happens to that I/O operation if the caller cancels the request?",
      [2] = ".NET cancellation is cooperative, not preemptive: if you drop the token at an intermediate call, the inner operation keeps running until completion or timeout. What parameter should be passed through?",
      [3] = "Pattern: Forward the `CancellationToken` to every inner async call that provides an overload accepting one (`CA2016`).\nDoc: CA2016 (press [d] to open)\nCurriculum: Book 1 Ch 14 (Cancellation).",
    },
  },
  {
    id = "CS4014",
    habit = "async",
    title = "Await returned Task (no fire-and-forget)",
    roslyn_codes = { "CS4014" },
    ts_query_id = "unawaited_task",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/async-await-errors",
    doc_title = "CS4014: Because this call is not awaited, execution continues",
    curriculum_ref = { book = 1, chapter = 14, topic = "Unobserved Task exceptions" },
    blind_spot_tags = {},
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 3,
    mechanism_rubric = "Ignoring a returned Task lets the caller return before work finishes and turns faults into unobserved Task exceptions that are silently lost (or trigger UnobservedTaskException).",
    levels = {
      [0] = "Unawaited Task call (<leader>mc)",
      [1] = "A `Task`-returning async call is invoked without `await` or storing the returned `Task`. When does execution resume after this line, and what happens if the task faults?",
      [2] = "Execution continues immediately while the work runs concurrently, and any exception inside the `Task` is never observed at the call site. How should the caller synchronize with it?",
      [3] = "Pattern: Always `await` returned `Task` instances (or capture and `await Task.WhenAll(...)`) so ordering and exceptions are observed (`CS4014`).\nDoc: Async/await compiler messages (press [d] to open)\nCurriculum: Book 1 Ch 14 (Task lifetime).",
    },
  },

  -- ==================== 3. EXCEPTIONS ====================
  {
    id = "CA1031",
    habit = "exceptions",
    title = "Do not catch and swallow general Exception",
    roslyn_codes = { "CA1031", "RCS1075" },
    ts_query_id = "broad_empty_catch",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1031",
    doc_title = "CA1031: Do not catch general exception types",
    curriculum_ref = { book = 1, chapter = 4, topic = "Exception handling discipline" },
    blind_spot_tags = {},
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 2,
    mechanism_rubric = "Catching bare `Exception` (especially with an empty or silent handler) masks bugs like NullReferenceException or OutOfMemoryException and leaves application state corrupted.",
    levels = {
      [0] = "Broad/empty catch block (<leader>mc)",
      [1] = "This `catch` block catches general `Exception` (or leaves the handler empty). If a programming bug like `NullReferenceException` or `InvalidOperationException` fires inside the `try`, what will the caller observe?",
      [2] = "Swallowing general `Exception` hides root causes and continues execution with corrupted invariants. Which specific recoverable exception types can this block actually handle, or should it log and rethrow?",
      [3] = "Pattern: Catch only specific, recoverable exception types (`IOException`, `FormatException`, etc.); at top-level boundaries log with context and rethrow (`CA1031`).\nDoc: CA1031 (press [d] to open)\nCurriculum: Book 1 Ch 4 (Exceptions).",
    },
  },
  {
    id = "CA2200",
    habit = "exceptions",
    title = "Rethrow with `throw;` to preserve stack trace",
    roslyn_codes = { "CA2200" },
    ts_query_id = "rethrow_ex",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2200",
    doc_title = "CA2200: Rethrow to preserve stack details",
    curriculum_ref = { book = 1, chapter = 4, topic = "Stack trace preservation (IL rethrow vs throw)" },
    blind_spot_tags = { "verify-not-guess" },
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 3,
    mechanism_rubric = "`throw ex;` emits the IL `throw` instruction which overwrites the exception's StackTrace starting at the catch line; bare `throw;` emits IL `rethrow`, preserving the original throw site.",
    levels = {
      [0] = "Stack trace reset on `throw ex;` (<leader>mc)",
      [1] = "This `catch` block rethrows using `throw ex;` instead of bare `throw;`. At the IL/CLR level, what changes in the exception's `StackTrace` property?",
      [2] = "`throw ex;` emits the IL `throw` opcode, resetting the stack trace origin to this `catch` block and erasing the inner failing frames. What keyword form emits IL `rethrow` to preserve the original frames?",
      [3] = "Pattern: Use bare `throw;` (IL `rethrow`) to preserve original stack frames, or wrap in a new exception passing `ex` as `innerException` (`CA2200`).\nDoc: CA2200 (press [d] to open)\nCurriculum: Book 1 Ch 4 (Exception mechanics).",
    },
  },

  -- ==================== 4. NULLABILITY & TYPE SAFETY ====================
  {
    id = "CS8602",
    habit = "nullability",
    title = "Resolve nullable reference flow warnings",
    roslyn_codes = { "CS8600", "CS8601", "CS8602", "CS8603", "CS8604" },
    ts_query_id = "nullable_warning",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/nullable-warnings",
    doc_title = "Resolve nullable warnings (CS8600-CS8604)",
    curriculum_ref = { book = 1, chapter = 4, topic = "Nullable reference types & flow analysis" },
    blind_spot_tags = {},
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 2,
    mechanism_rubric = "C# nullable reference types use compile-time flow analysis (no runtime check emitted automatically). Dereferencing a maybe-null value without a guard risks NullReferenceException at runtime.",
    levels = {
      [0] = "Nullable reference flow warning (<leader>mc)",
      [1] = "Roslyn's null-state flow analysis determined this reference may be `null` at runtime. Does enabling `<Nullable>enable</Nullable>` insert an automatic runtime null check here?",
      [2] = "Nullable annotations are compile-time metadata only — the JIT still throws `NullReferenceException` if `null` arrives. What explicit precondition (`is null`, `??`, or `ArgumentNullException.ThrowIfNull`) establishes the invariant?",
      [3] = "Pattern: Narrow null-state with explicit guards (`is not null`, pattern matching, `??`, or `ArgumentNullException.ThrowIfNull`) rather than ignoring `CS8600`–`CS8604`.\nDoc: Nullable warnings (press [d] to open)\nCurriculum: Book 1 Ch 4 (Nullable Reference Types).",
    },
  },
  {
    id = "COACH_NULL_FORGIVING",
    habit = "nullability",
    title = "Avoid silencing flow analysis with `!`",
    roslyn_codes = {},
    ts_query_id = "null_forgiving_op",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/operators/null-forgiving",
    doc_title = "! (null-forgiving) operator",
    curriculum_ref = { book = 1, chapter = 4, topic = "Null-forgiving operator vs runtime checks" },
    blind_spot_tags = { "verify-not-guess" },
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 2,
    mechanism_rubric = "The postfix `!` operator has zero runtime effect — it only silences the compiler's static flow warning. If the value is actually null at runtime, a NullReferenceException still occurs.",
    levels = {
      [0] = "Null-forgiving `!` check (<leader>mc)",
      [1] = "This expression uses the null-forgiving `!` operator. What runtime instruction does `!` emit if the reference turns out to be `null`?",
      [2] = "`!` emits zero runtime instructions — it merely tells the compiler to trust you. If the invariant can be violated by callers or data, what runtime guard replaces `!`?",
      [3] = "Pattern: Reserve `!` for proven compiler blind spots (e.g. unit test fixtures); in production paths use `ArgumentNullException.ThrowIfNull`, `?? throw`, or `is not null`.\nDoc: Null-forgiving operator (press [d] to open)\nCurriculum: Book 1 Ch 4 (Null Safety).",
    },
  },
  {
    id = "CS0108",
    habit = "types_oop",
    title = "Member hiding (`new`) vs polymorphic dispatch (`override`)",
    roslyn_codes = { "CS0108", "CS0114" },
    ts_query_id = "member_hiding_new",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/cs0108",
    doc_title = "CS0108: Member hides inherited member; missing new keyword",
    curriculum_ref = { book = 1, chapter = 3, topic = "Virtual dispatch (override) vs hiding (new)" },
    blind_spot_tags = { "new-vs-override" },
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 3,
    mechanism_rubric = "`override` replaces the base vtable slot so calls through a base-type reference dispatch dynamically to the derived type; `new` creates a separate non-polymorphic slot bound statically to the variable's compile-time type.",
    levels = {
      [0] = "Virtual dispatch (`override` vs `new`) (<leader>mc)",
      [1] = "This member hides an inherited member instead of overriding it. If you hold an instance of the derived class in a base-class variable (`Base b = new Derived();`), which method body does `b.Method()` execute?",
      [2] = "With `new` (hiding), method resolution binds statically to the variable's compile-time type (`Base`), bypassing the vtable slot; with `virtual`/`override`, the CLR dispatches via the runtime object's vtable (`Derived`). Which behavior did you intend?",
      [3] = "Pattern: Prefer `virtual` + `override` for polymorphic concrete class hierarchies (`CS0108` / `CS0114`); use `new` only when intentionally shadowing a non-virtual base member with full awareness of static dispatch.\nDoc: CS0108 (press [d] to open)\nCurriculum: Book 1 Ch 3 (Inheritance & Polymorphism).",
    },
  },
  {
    id = "COACH_MUTABLE_STRUCT",
    habit = "types_oop",
    title = "Avoid mutable structs (copy-by-value hazards)",
    roslyn_codes = {},
    ts_query_id = "mutable_struct",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/standard/design-guidelines/choosing-between-class-and-struct",
    doc_title = "Choosing Between Class and Struct",
    curriculum_ref = { book = 1, chapter = 3, topic = "Value types (struct) vs reference types (class)" },
    blind_spot_tags = { "class-vs-struct", "ref-by-value" },
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 3,
    mechanism_rubric = "Structs are copied by value on assignment, property access, and parameter passing. Mutating a property or calling a mutating method on a copy silently discards changes and forces defensive copies on readonly fields.",
    levels = {
      [0] = "Mutable struct copy-by-value hazard (<leader>mc)",
      [1] = "This `struct` exposes mutable state (non-`readonly` fields or setters). If a caller reads this struct from a property or `List<T>` and mutates a field on it, does the stored copy change?",
      [2] = "Structs are value types copied bitwise on every read/pass. Mutating a copy leaves the original untouched (and `readonly` fields trigger hidden defensive copies). Should this be a `readonly struct` or a concrete `class`?",
      [3] = "Pattern: Make value types small, immutable `readonly struct`s (<=16 bytes, `init`-only or `readonly` fields); use a concrete `class` for mutable business objects.\nDoc: Choosing Between Class and Struct (press [d] to open)\nCurriculum: Book 1 Ch 2 & Ch 3 (Value vs Reference Types).",
    },
  },

  -- ==================== 5. LINQ READABILITY & PERFORMANCE ====================
  {
    id = "CA1827",
    habit = "linq",
    title = "Use .Any() or .Count property instead of .Count() > 0",
    roslyn_codes = { "CA1826", "CA1827", "CA1860" },
    ts_query_id = "linq_count_zero",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1827",
    doc_title = "CA1827: Do not use Count/LongCount when Any can be used",
    curriculum_ref = { book = 1, chapter = 8, topic = "LINQ enumeration & complexity" },
    blind_spot_tags = {},
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 2,
    mechanism_rubric = "LINQ `.Count()` must walk every element of an arbitrary `IEnumerable<T>` (O(n)), whereas `.Any()` stops at the first element (O(1)) and `.Count`/`.Length` properties read a field directly in O(1).",
    levels = {
      [0] = "LINQ `.Count()` existence check (<leader>mc)",
      [1] = "This check uses LINQ `.Count()` to test emptiness or size. On a deferred `IEnumerable<T>` (like a `Where` iterator), how many elements must `.Count()` traverse?",
      [2] = "`.Count()` enumerates the entire sequence (O(n)) when the source isn't `ICollection<T>`. What O(1) alternative stops on the first element — or reads the collection's count directly?",
      [3] = "Pattern: Use `.Any()` for existence checks on `IEnumerable<T>` (`CA1827`), and `.Count` / `.Length` property directly on `List<T>` / arrays (`CA1826` / `CA1860`).\nDoc: CA1827 (press [d] to open)\nCurriculum: Book 1 Ch 8 (LINQ Queries).",
    },
  },
  {
    id = "CA1851",
    habit = "linq",
    title = "Avoid multiple enumeration of deferred IEnumerable<T>",
    roslyn_codes = { "CA1851" },
    ts_query_id = "multiple_enumeration",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1851",
    doc_title = "CA1851: Possible multiple enumerations of IEnumerable collection",
    curriculum_ref = { book = 1, chapter = 8, topic = "LINQ deferred execution" },
    blind_spot_tags = {},
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 2,
    mechanism_rubric = "LINQ queries on BCL `IEnumerable<T>` use deferred execution: each `foreach`/`.Any()`/`.Count()` re-runs the entire upstream pipeline (or database/file iterator) from scratch unless materialized once.",
    levels = {
      [0] = "Multiple enumeration of IEnumerable<T> (<leader>mc)",
      [1] = "This `IEnumerable<T>` sequence is enumerated more than once. If the underlying source is a deferred LINQ query or iterator block, how many times do the upstream predicates and projections run?",
      [2] = "Deferred `IEnumerable<T>` pipelines re-execute on every traversal (and streaming sources can fail or return empty on the second pass). How do you materialize the sequence once before inspecting it multiple times?",
      [3] = "Pattern: Materialize once with `.ToList()` or `.ToArray()` (or accept a concrete `List<T>` / `IReadOnlyList<T>`) when a sequence must be traversed multiple times (`CA1851`).\nDoc: CA1851 (press [d] to open)\nCurriculum: Book 1 Ch 8 (Deferred Execution).",
    },
  },

  -- ==================== 6. COMPLEXITY & NAMING ====================
  {
    id = "CA1502",
    habit = "naming",
    title = "Keep methods focused (length / nesting depth)",
    roslyn_codes = { "CA1502", "CA1505" },
    ts_query_id = "complex_method",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1502",
    doc_title = "CA1502: Avoid excessive complexity",
    curriculum_ref = { book = 1, chapter = 3, topic = "Method decomposition & guard clauses" },
    blind_spot_tags = {},
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 1,
    mechanism_rubric = "Deep nesting (>3 levels) and long methods (>50 lines) multiply branch paths and obscure invariants. Early-return guard clauses and private helper methods on the same concrete class flatten control flow without adding abstraction layers.",
    levels = {
      [0] = "Method length / nesting depth (<leader>mc)",
      [1] = "This method exceeds 50 lines or 3 levels of control-flow nesting. Which cohesive sub-step or precondition inside it could stand as a guard clause or a private helper method on this same class?",
      [2] = "Inverting nested `if` checks into early-return guard clauses immediately cuts indentation, and extracting one named private helper method keeps the concrete business class readable without introducing extra types.",
      [3] = "Pattern: Flatten with early-return guard clauses and small private helper methods on the same concrete class (`CA1502`).\nDoc: CA1502 (press [d] to open)\nCurriculum: Book 1 Ch 3 (Clean Method Design).",
    },
  },
  {
    id = "IDE1006",
    habit = "naming",
    title = "Follow C# naming conventions",
    roslyn_codes = { "IDE1006", "CA1707" },
    ts_query_id = "naming_violation",
    doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/style-rules/naming-rules",
    doc_title = "Code-style naming rules (IDE1006)",
    curriculum_ref = { book = 1, chapter = 2, topic = "C# naming conventions" },
    blind_spot_tags = {},
    respects_no_interfaces = true,
    hunk_scoped = true,
    severity_rank = 1,
    mechanism_rubric = "Standard .NET naming uses PascalCase for public types/methods/properties, camelCase for parameters/locals, and `_camelCase` for private instance fields — making visibility immediately legible at call sites.",
    levels = {
      [0] = "C# naming convention (<leader>mc)",
      [1] = "This member identifier diverges from standard .NET casing (`PascalCase` public members, `_camelCase` private fields). What visibility cue does .NET casing communicate to readers at a call site?",
      [2] = "In idiomatic C#, `PascalCase` signals a public/protected type, method, or property, while `_camelCase` signals a private instance field and `camelCase` signals a local or parameter.",
      [3] = "Pattern: Enforce standard .NET naming (`IDE1006` / `CA1707`) — PascalCase for public members without underscores (except test methods), `_camelCase` for private fields, and back it with `.editorconfig`.\nDoc: Naming rules (press [d] to open)\nCurriculum: Book 1 Ch 2 (C# Syntax & Conventions).",
    },
  },

  -- ==================== 7. PREDICTIVE EXERCISES (MANUAL ONLY) ====================
  {
    id = "COACH_REF_BY_VALUE",
    aliases = { "shipment", "ref-by-value", "copies" },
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
    },
    curriculum_ref = { book = 1, chapter = 2, topic = "Parameters, value copies, and reference identity" },
    blind_spot_tags = { "ref-by-value", "class-vs-struct" },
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
        before_running = "What count does each caller variable see on return? Which line could change your answer?",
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

function M.all()
  return RULES
end

function M.count()
  return #RULES
end

function M.get(id)
  return BY_ID[id]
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

function M.topic_for_rule(id)
  local rule = BY_ID[id]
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
  local rule = BY_ID[id]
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
  return BY_ROSLYN[tostring(code)]
end

local snapshot_cache = {
  loaded = false,
  mtime = nil,
  tags = nil,
  rule_ids = nil,
}

local function snapshot_path()
  local ok_b, bridge = pcall(function()
    return package.loaded["coach.bridge"]
  end)
  if ok_b and type(bridge) == "table" and bridge.get_snapshot_path then
    return bridge.get_snapshot_path()
  end
  local base = (vim and vim.fn and vim.fn.stdpath and vim.fn.stdpath("data")) or "."
  if vim and vim.fs and vim.fs.joinpath then
    return vim.fs.joinpath(base, "coach", "tutor-snapshot.json")
  end
  return base .. "/coach/tutor-snapshot.json"
end

function M.reload_snapshot()
  snapshot_cache.loaded = false
  snapshot_cache.mtime = nil
  snapshot_cache.tags = nil
  snapshot_cache.rule_ids = nil
end

local function load_snapshot_blind_spots()
  local path = snapshot_path()
  local uv = vim and vim.uv
  local mtime = nil
  if uv and uv.fs_stat then
    local st = uv.fs_stat(path)
    if not st then
      snapshot_cache.loaded = true
      snapshot_cache.mtime = nil
      snapshot_cache.tags = nil
      snapshot_cache.rule_ids = nil
      return nil, nil
    end
    mtime = st.mtime and st.mtime.sec or st.size
    if snapshot_cache.loaded and snapshot_cache.mtime == mtime then
      return snapshot_cache.tags, snapshot_cache.rule_ids
    end
  end

  local f = io.open(path, "r")
  if not f then
    snapshot_cache.loaded = true
    snapshot_cache.tags = nil
    snapshot_cache.rule_ids = nil
    return nil, nil
  end
  local content = f:read("*a")
  f:close()

  local ok_dec, data = pcall(function()
    if vim and vim.json and vim.json.decode then
      return vim.json.decode(content)
    end
    return vim.fn.json_decode(content)
  end)
  if not ok_dec or type(data) ~= "table" then
    snapshot_cache.loaded = true
    snapshot_cache.mtime = mtime
    snapshot_cache.tags = nil
    snapshot_cache.rule_ids = nil
    return nil, nil
  end

  local tags = {}
  local rids = {}
  if type(data.blind_spots) == "table" then
    for _, bs in ipairs(data.blind_spots) do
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
  if type(data.ide_focus_rules) == "table" then
    for _, rid in ipairs(data.ide_focus_rules) do
      if type(rid) == "string" and rid ~= "" then
        rids[rid] = true
      end
    end
  end

  snapshot_cache.loaded = true
  snapshot_cache.mtime = mtime
  snapshot_cache.tags = next(tags) ~= nil and tags or nil
  snapshot_cache.rule_ids = next(rids) ~= nil and rids or nil
  return snapshot_cache.tags, snapshot_cache.rule_ids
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

  local snap_tags, snap_rules = load_snapshot_blind_spots()
  if snap_rules and rule.id and snap_rules[rule.id] then
    return true
  end
  local lookup = snap_tags or M.DEFAULT_BLIND_SPOTS
  for _, tag in ipairs(rule.blind_spot_tags or {}) do
    if lookup[tag] then
      return true
    end
  end
  return false
end

return M
