# Neovim v4 for Marco's C# practice

Decision record and implementation order · 21 December 2026 · `custom/ai-v3-local` at `1a32b85`

## 1. Vision and verdict

**Build the shortest path from a prediction to a check that could prove it wrong.** Spend the next wave on that path. Freeze the plugin list and the number of automatic rules.

Six months in, Marco opens a practice project after work. He changes how a batch of adjustments gets applied. Save is silent. He wants to know whether replacing a parameter changes what the caller sees. There is no compiler warning. He presses `<leader>mc` at the call, chooses a prediction about the caller, and writes down the result he expects and why. He runs the nearest test. He changes just the parameter passing convention and predicts again. When the result surprises him, the card offers one question, then one clue. The answer can wait.

On another day Roslyn sees a possible lifetime issue on a changed line. The existing warning stays intact. A small badge says a question is available. He can ignore it, mute it, or open the same card. He can review a staged practice change written in Visual Studio the same way. A flight without a model or network changes none of this.

At the end of ten minutes the card can say **"Prediction contradicted · L2 used · next time, change who owns the stream."** Studio gets the topic and the help used. Later it asks about a different resource in a fresh exercise. Only Studio decides whether the explanation passes. A successful week can have zero editor hints.

Four decisions make this worth keeping.

1. **Teach legal code.** Passing a reference by value, copying a struct and dispatching through a base variable can all compile cleanly. The highest-value command works on a line with no finding.
2. **Make the mechanism observable.** Every featured question has a counterexample, an observation to make in a test or debugger, and a checked source. "I don't know yet" is a useful prediction.
3. **Keep a truthful record.** Preserve the first prediction, any later help and what actually ran as separate facts. A change in diagnostics can never prove understanding.
4. **Earn the interruption.** One optional question, no background inference, no source in Studio, no compulsory reflection to get back to typing. If the coach cannot establish relevance, it stays quiet.

Ship the reference-copy exercise end to end first. If it cannot beat opening a browser and guessing the answer, more detectors will make the editor worse.

## 2. What v3 actually does

I compared the 11 commits in `git log --oneline origin/custom/ai-v2..HEAD` with the checkout, the v3 plan, questions and both implementation reports on the Study Studio host. The v2 ref exists here only under `origin`. The working tree already had a changed `lazy-lock.json`. Pin findings below use `git show HEAD:lazy-lock.json`, not the installed revisions. Recheck both before changing pins.

| Evidence at this revision | Consequence for v4 |
|---|---|
| `coach/detectors.lua:817–940` treats missing, empty and deletion-only hunks alike, returns whole-buffer results, pads by two lines and does the expensive scans first. `coach/init.lua:136` loses explicit `false` through Lua's `and/or` idiom. | Separate explicit inspection from save. Determine eligibility before detection. |
| `coach/init.lua:358–375` schedules on diagnostic changes. `coach/ui.lua:63` always calls `set`. [Neovim 0.10.4's implementation](https://github.com/neovim/neovim/blob/v0.10.4/runtime/lua/vim/diagnostic.lua#L1011-L1038) sends `data.diagnostics`, with no top-level `data.namespace`. | The namespace guard cannot prevent feedback on that runtime. Remove this trigger. |
| `coach/ladder.lua:937–1013` infers a fix from absence and awards `resolved_self` through L3. `coach/ui.lua:159–197` gives away the title at L1. `diff_coach.lua:499` advances its own private level. | A stopped analyzer, a staged hunk or a renamed method can look like learning. Use one episode for every entry point. |
| `ai-tools.lua:223–250,323–396` guards two intents only near a finding. `coach/ui.lua:515–607` offers direct AI in study. No catalog entry opts into `allow_skeleton`. | The study cap both leaks answers and blocks useful structure. Enforce it at dispatch **and display**. Ship vetted L4 templates. |
| `coach/init.lua:72–118` sends snippets to Laya after publication. `capture.lua:474–515,574–599` can persist a visual selection as `symbol`. `bridge.lua:60–74` permits it, signatures and notes. | A field called metadata can contain code. Stop those sends before replaying any backlog. |
| `config/ai.lua:43–95,374–406` changes the base and default, still attaches the OpenRouter key if set, honors explicit remote tiers and checks paid spend for local calls. | The endpoint override needs credential isolation and forced model routing. No evidence of an actual key disclosure was sought or found in this review. |
| `plugins/csharp.lua:149–188` replaces the LazyVim test extra's adapter conversion with direct setup of a keyed options table. Pinned neotest iterates adapters as a list. Pinned neotest-dotnet reads `dotnet_additional_args`, not the configured `dotnet_test_args`. | Treat test discovery as unproven until a real failing test runs. A loaded module is insufficient. |
| `ledger.lua:125–139,195–249` rotates without checking acknowledgements and signals before write completion. `bridge.lua:558–649,822–879` follows the active file by offset and checkpoints a group of handoffs together. | Offline events can be stranded. A lost handoff response can create a second Studio row. |

Paths beginning with `coach/`, `plugins/`, `config/` or `utils/` below and above are relative to `lua/`. The reports tested pure modules with plugins disabled and a disposable Studio instance. I verified a live read of `GET /api/ide/context` through the configured tailnet host. It returned schema 1, active Book 1 chapter 2 and eight blind-spot IDs. I did no live writes, editor bootstrap, model calls, debugger runs or benchmarks. Budgets below are acceptance targets.

## 3. Ideas worth stealing

These are design references. Only the official sources in the teaching catalog may appear as authorities on a card. Add no runtime dependency.

| Source | Take | Leave out |
|---|---|---|
| [CodeCompanion prompt library](https://codecompanion.olimorris.dev/configuration/prompt-library) | Name each action and declare its inputs, maximum reveal and output shape once. That makes every shortcut testable. | A second provider stack, persistent chat and implicit workspace context. |
| [Sidekick](https://github.com/folke/sidekick.nvim) and [Conform](https://github.com/stevearc/conform.nvim) | Inspect a proposed change in place. Show the smallest meaningful diff so Marco can predict its effect. | Speculative next edits, ghost text and applying model output on save. Leave formatting to Conform. |
| [Neovim diagnostics](https://neovim.io/doc/user/diagnostic.html), [LSP](https://neovim.io/doc/user/lsp.html) and [tiny-inline-diagnostic](https://github.com/rachartier/tiny-inline-diagnostic.nvim) | Keep the compiler's severity and put the question beside the action Marco can take. Reveal a fix only on request. | Another rendering layer or a second line explaining a warning the compiler already shows. |
| [Gitsigns](https://github.com/lewis6991/gitsigns.nvim) and [Tree-sitter queries](https://neovim.io/doc/user/treesitter.html) | Use the changed range and enclosing syntax to choose a question about this edit. | Whole-file audits and claims about ownership or runtime types from spelling. |
| [neotest](https://github.com/nvim-neotest/neotest) and [nvim-dap](https://github.com/mfussenegger/nvim-dap) | Run one example and stop at the first line where two predictions differ. Reuse its test identity for the rerun. | A second test browser, automatic reruns or opening a debugger on failure. |
| [Overseer](https://github.com/stevearc/overseer.nvim) | Keep build output and rerun controls with the task. Return only completion state to a waiting card. | A mandatory task graph or parsing terminal prose into grades. |
| [which-key](https://github.com/folke/which-key.nvim) | Show only actions that work at the present level. Generate help from the same bindings. | More global prefixes or required keyboard firmware. |
| [Anki study](https://docs.ankiweb.net/studying.html) and [FSRS](https://docs.ankiweb.net/deck-options.html) | Hide the back until a response. Let Studio decide when a delayed check is due. | A second scheduler, auto-ratings and drilling the same item immediately for credit. |
| [Exercism C#](https://exercism.org/tracks/csharp) | Isolate one concept in a small executable exercise. Change one assumption and use the failing assertion as feedback. | Uploads, a new curriculum and comparing solutions before the attempt. |

## 4. One learning loop

### Modes and authority

Keep `:CoachMode study|work|auto`. Ambient is how the coach gets attention. Review is an explicit action. Interview is a Studio track with the same study rules. None needs another persistent editor mode. **Studio's `work` track means work-first practice. It never authorizes editor work mode or network access.**

Resolve policy for the originating buffer and canonical root before any action. A session override applies to that root only. In auto, honor `.coach-study`, `.study-mode` and `CURRICULUM.md`, use study for practice and unknown C# roots, and allow work on user-designated personal projects. `auto` clears the override. Show mode in the card. Switching to work closes the study attempt as practice and cancels pending reveals. It cannot undo help or grant export rights. Preserve ordinary non-C# editing.

| Level | What Marco sees | Evidence |
|---|---|---|
| L0 | A quiet badge, optionally one neutral HINT. No topic, rule code, title, star or answer in coach text. | An opportunity. No attempt or claim of cold recall. |
| L1 | One outcome question. Ask for a prediction and a mechanism before any explanation. | Record whether both were committed before help. A directed question attached to a diagnostic is already cued. |
| L2 | One discriminating clue, for example "Track the caller's variable and the callee's variable separately." | Mark assisted immediately, even if the next edit works. |
| L3 | Name the mechanism, offer one checked link, then an optional relevant passage. | Assisted. Opening docs early takes this transition. |
| L4 | A reviewed sketch with meaningful blanks, such as "Before call ___ / after mutation ___ / after rebinding ___". | Assisted. Require an attempt or explicit skip. Only allow catalog-approved sketches in study. |
| L5 | A worked answer, then an optional diff preview. | Work only, affirmative confirmation even on cache hit. Log direct escape separately. Apply requires a second action. |

At L1, `a` commits private text and `n` without a prediction asks whether to skip. Keep the original immutable in memory. Let Marco record **matched**, **contradicted** or **not run**, and **test**, **debugger**, **docs** or **self-report** as the check. A documentation check alone leaves execution unrun. A passing test says what ran, never that the prediction matched. A failed prediction followed by a successful retry stays a failed first prediction. Ask what changed, then offer a fresh case later.

Use one reducer for card, staged review, test, mentor, docs, direct AI and cache hits. Its inputs are an opaque episode ID, origin, revision, topic, action and observed result. Keep the current view separate from the maximum help seen. Log once on first visible disclosure, including the first streamed answer token. Requests, denials, cancellations before display and redraws are not reveals. Mark a confirmed bypass as such even if transport fails. It disqualifies that practice attempt without claiming an answer was seen. A pending or lost record means **unknown**. Closing, moving lines, reopening, switching buffers or viewing a cached answer cannot lower assistance.

An unaided prediction in Neovim earns **attempted before help** at most. L1 tied to a clue maps conservatively to Studio's `hint`. L2 through L5, supplied solutions, an explanatory passage, a disclosed code action fix or a bypass map to `assisted`. Both disqualify independent credit. Ordinary editor operations outside coach control are unobserved. Never intercept every native mapping or infer `none` from an empty log.

### A reference-copy exercise that earns the feature

In a synthetic lab, two variables point to the same `Shipment` with a count of 4. A method takes an ordinary parameter, increments its count and then assigns a different shipment with count 20 to that parameter.

> **Before running** · What count does each caller variable see on return? Which line could change your answer?  
> **Check** · Break after the increment and again after the assignment. Compare both caller variables with the parameter.  
> **Change one thing** · Pass the first variable by `ref`. Predict both counts again.

Display each part only after committing the previous prediction. The fixture oracle is 5 and 5, then 20 and 5 with a fresh setup. The test should fail if it checks only the first variable. Repeat with a struct that contains a mutable list. The learner must distinguish copying the field from cloning the list. Use [method parameters](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/keywords/method-parameters) and [structure types](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/builtin-types/struct) at L3. Keep these prompts separate from Studio's formal items.

### The FoldKB interaction contract

Keep the seven lowercase coach sequences in `coach/keymaps.lua`. `mc` opens at the cursor, `md` reviews staged C#, `mk` captures a concept, `ml` shows history, `mw` offers one next exercise, `mz` mutes and `ms` syncs. Each follows `<leader>`. On a clean line, `mc` offers one relevant question or a tiny practice chooser. Never jump to an unrelated nearest episode. Keep `<leader>ch` for docs, `tr` and `td` under leader for run and debug, and `<leader>fk`, which-key and `:CoachKeys` for discovery.

One reusable, focusable coach window, opened only by Marco. Put the question first, then one status line and a short footer. `a` answers, `n` advances, `v` records a check, `d` requests docs, `k` captures, `x` dismisses, `q` closes and restores focus. In review, `j/k` would collide with capture, so use `j` next and `p` previous. Keep existing bracket aliases. `s` sends a staged summary, `r` previews a patch at L5. Use `n` then `y` for a full answer or `f` then `y` for the logged work shortcut. Cancel by default. Keep `!` and `<leader>aE` as optional legacy aliases only. No frequent path needs Shift, a chord, a macro or MO(1).

Move actual local actions and labels into the keymap table. Let lazy specs consume the relevant rows, with no double registration. Preserve mentor keys including `mI` and `mR`, with lowercase actions inside `mi` for rebuild and `mq` for retrieval. Keep existing AI mappings as policy-aware entry points. Render ledger, retrieval, diff and test views in the same window. Close it before native test, DAP or diff UI takes focus. A late callback cannot reopen it.

## 5. C# intelligence and editor architecture

### Teach fewer things with better evidence

Roslyn and enabled analyzers own semantic diagnostics and fixes. Verify the attached client and diagnostic namespace before accepting a code. Keep the original code distinct from the concept ID. Roslynator gets no automatic aliases until a real fixture proves the same meaning. Tree-sitter supplies a syntax range or a question on request. Static cards own the lesson. A model may propose a work edit. It never diagnoses on save, chooses a citation or decides correctness.

| Opportunity | Question and experiment | Authority and trigger |
|---|---|---|
| Resource ownership, `w04` | "The export throws on row two. Who closes the writer, and when?" Compare an owned writer with a borrowed one. Observe a disposal counter on both exits. GC timing cannot guarantee cleanup. | Automatic candidates only for actual [CA2000](https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2000) or [CA1001](https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca1001). Separate local ownership from owned fields. [Using](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/statements/using) and [disposal](https://learn.microsoft.com/en-us/dotnet/standard/garbage-collection/using-objects) explain the mechanism. |
| Dispatch, `w03` | "The same fee schedule is called through two declared types. Which body runs?" Compare a hidden method with an override of a virtual method. Break in each body. | Automatic [CS0108](https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/compiler-messages/cs0108) or [CS0114](https://learn.microsoft.com/en-us/dotnet/csharp/misc/cs0114). Restrict the two-call drill to methods. Explicit [`new` vs `override`](https://learn.microsoft.com/en-us/dotnet/csharp/programming-guide/classes-and-structs/versioning-with-the-override-and-new-keywords) is a legal, manual comparison. |
| Copies and identity, `w01` and `w03` | Use the shipment pair. Ask which storage changed. Compare two equal starting values with two aliases. | Manual at a call, assignment or declaration. Use the parameter and struct references above. Never teach "struct means stack" or a size threshold as a language law. |
| Runtime checks, debugger drill `w02` | "Which operation fails first?" Use an in-range null element, then an index equal to length. Predict the exception before stepping. A successful build cannot establish a valid index. | Manual or a matching test failure. Distinguish [null dereference](https://learn.microsoft.com/en-us/dotnet/api/system.nullreferenceexception) from [array range failure](https://learn.microsoft.com/en-us/dotnet/api/system.indexoutofrangeexception). The [JIT can eliminate redundant checks](https://learn.microsoft.com/en-us/dotnet/standard/unsafe-code/best-practices). Observing an exception alone says nothing about a particular machine instruction. |
| Guessing mechanisms, all exercises | "What single observation would make you change your mind?" Require an observable difference, then change one input. | Use [focused tests](https://learn.microsoft.com/en-us/dotnet/core/testing/unit-testing-best-practices), a breakpoint or a checked reference. Never classify writing style as guessing. |
 
Start with those four automatic codes. Offer [CA2200](https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2200), nullable flow, cancellation, task observation and repeated enumeration on request only, each with a reviewed exact-code reference before release. Leave naming, complexity, XML docs, LINQ micro-style and formatting to project analyzers and [EditorConfig](https://editorconfig.org/). Remove the [IDE0063](https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/style-rules/ide0063) to CA2000 alias. A style preference for an existing `using` is no evidence of a leak. Never manufacture CA or CS codes from `.Result`, a type name, a setter, `!`, a long method or a catch block.

Use fictional orders, corrections, batches and reports. Test exception paths, mutation and caller-visible results. Prefer concrete collaborators. Never suggest extracting an interface. Teach only a required BCL contract in context, such as `IDisposable`. Curate each card against a specific official URL and claim. If either is missing, retire the explanation until reviewed. Suppress guessed API slugs, symbol-bearing web searches and model-provided `sourceUrl`. Keep hover as local project information. Only open a catalog URL with `vim.ui.open`.

### The save path has a strict upper bound

1. On `BufWritePost` for a real C# file, capture buffer, root, generation and `nvim_buf_get_changedtick`. Coalesce for 400 ms. Cancel on a new generation or unload. No `TextChanged` scans or diagnostic-triggered publishes.
2. Reject insert, replace, visual, command-line, terminal, DAP, quiet, generated and rapid-save contexts before work and again before display. The fourth save in 30 seconds suppresses that buffer. Do not replay a burst later.
3. Restrict automatic eligibility to tracked, unstaged added or replaced lines against the index. Use async Git with the file as a literal path, for example `git diff --no-ext-diff --no-textconv --no-color --unified=0 -- ":(literal)Example.cs"` from the root. Read only new-side ranges. Gitsigns is useful for navigation and a fast rejection. Its pinned `get_hunks` returns cached data without a revision token. Never widen scope on stale, missing, empty, untracked, failed or deletion-only input. Zero padding.
4. Intersect with current, attributable analyzer diagnostics. Without reliable freshness use manual inspection. Do not wait for an LSP reply on save. Rank eligible candidates by active topic, then known blind spot, then line. Show at most one per buffer. Prefer badge only when native diagnostics already explain the line. Publish a neutral coach HINT only when it adds information and renders once. Compare before setting or resetting. Keep `gj/gk` on warnings and errors.
5. Count actual new displays. Allow one pulse per five minutes, one exposure per rule per 20 minutes across files, 12 per rolling hour across buffers. Preserve occurrence, repo and global 30-day mutes, with separate false-positive and already-known reasons. Store preferences locally under `stdpath("data")`, read old repo ignores without writing into projects. Quiet clears all coach decorations and never disables evidence or privacy checks.
6. Track a live anchor with an extmark and a bounded lifetime. Staging, analyzer loss, ambiguous movement, expiry and unload yield unknown or closed. If the same analyzer confirms absence on a comparable newer revision, record **cleared** only. A missing diagnostic cannot establish a fix or a grade.

For `md`, keep `git diff --cached --unified=3 -- "*.cs"` as a separate explicit path. Use the index version for context, preserve line mapping and present one question at a time. Do not parse concatenated added fragments as a program or navigate to a different working-tree line after partial staging. Offer a read-only staged view when uncertain. No commit hook. For tests, use one final C# leaf result per run, scoped by project, adapter and full local test identity. Ignore partial updates, parent duplicates and other languages. Reset on pass. A second failure or a recognized exception makes a question available. Only opening it records L1. Never toast, auto-advance or launch DAP.

### Keep the modules small enough to reason about

| Owner | Keep, merge or delete |
|---|---|
| `plugins/coach.lua`, `coach/init.lua`, `coach/keymaps.lua` | Keep the local lazy spec, commands, timers and registration. Match the local `dir = vim.fn.stdpath("config") .. "/lua"` convention used by AI and mentor, with a distinct name. Keep `VeryLazy` registration cheap. Load heavy modules on demand. |
| New `coach/policy.lua`, `coach/ladder.lua` | Extract root, disclosure and transport decisions. Keep episode transitions pure with an injected clock. Move the save governor to `init.lua` or a small pure helper. Delete global detected mode, embedded HTTP, Laya grading and disk answer caching from the ladder. |
| `coach/rules.lua`, `coach/detectors.lua`, `coach/capture.lua` | Keep reviewed data, narrow detection and local mapping. Merge duplicated topic and unit lookup into the catalog. Remove snapshot I/O from rules, the regex lint engine and ad hoc chapter inference. Preserve historical IDs for reading. |
| `coach/ui.lua`, `utils/ui-helpers.lua`, `coach/diff_coach.lua`, `coach/test_coach.lua` | Keep the window manager and badge. Delete the separate guard card and diff ladder. Diff, test and manual inspection supply candidates to the same controller. |
| `coach/ledger.lua`, `coach/bridge.lua`, `coach/health.lua` | Ledger owns durable records, cursors and aggregates. Bridge owns one network queue and one validated snapshot. Health reads cached status. Remove duplicate writers, blocking probes and exit-time scans. |
| `mentor-rag.lua`, `plugins/mentor.lua`, `plugins/csharp-docs.lua` | Keep retrieval, shortcuts and LSP hover. Remove default generation, unrestricted textbook chunks, duplicate windows and generated official links. |
| `config/ai.lua`, `ai-tools.lua`, `utils/ai-{apply,tracker,spinner}.lua`, `utils/lsp-context.lua` | Retain one model transport, streaming, typed intents, refcounted spinner, aggregated LSP results and preview. Retire `utils/system1.lua` and `sidecar/laya_server.py` after removing callers. The client uses `/decide`, the MLX sidecar exposes `/predict`, and the homelab service was retired. |

## 6. What crosses the Study Studio boundary

### The existing contract

The current authority is the Study Studio server (`server.py`), especially `build_ide_context`, `build_today_payload`, `extract_guide_checkpoints`, `_passing_attempt`, `submit_prove_evidence` and `handle_ide_*`. The tutor profile's `SOUL.md` sets track scope. Use `COACH_TUTOR_URL=https://studio.example.ts.net:8442` on Marco's clients. Loopback `http://127.0.0.1:8850` works only with a local server or deliberate forwarding. Keep TLS verification, Host and Origin protections, and optional `COACH_TUTOR_TOKEN` for IDE POSTs. Load settings before the first bridge action, independent of AI plugin load order. Shell settings win.

| Existing route | Use in v4 |
|---|---|
| `GET /api/ide/context` | Cache for 15 minutes. Schema 1 has chapter status, unlocked chapters, focus rules and blind spots. Strip free text on receipt. It lacks the active track unit and stage. Never let `coach_mode_hint` grant permission. |
| `POST /api/ide/events` | Send `{client_id, events:[…]}`. Schema 1 accepts study and work, levels 0–5, up to 500 records and 4096 bytes per record. Keep batches at 100 or fewer. Server deduplicates by `event_id`. |
| `POST /api/ide/concepts` | Same batch pattern with `concepts`. The required `symbol` must be a fixed public catalog label chosen by ID. Never fill it from selection or hover. Unknown concept stays local until Marco maps it. |
| `POST /api/ide/diff-handoff` | One explicit summary with event ID, timestamp, project hash, mode, rule IDs and counts. Omit free-form request text. The response means queued. No critique runs. Current handler generates a new handoff ID per POST. |
| `GET /api/ide/summary` | Studio's existing rollup uses legacy self-resolution and writes a summary on read. Replace its interpretation in Studio. Do not poll it from Neovim. |

This is a compatible **example v1 event**, with illustrative IDs. The ledger can retain richer practice state locally. Do not introduce new enum values into v1.

```json
{
  "client_id": "nvim-92d6f8",
  "events": [{
    "schema_version": 1, "event_id": "92d6f8-b38d91-17",
    "ts": "2026-12-21T20:30:00Z", "project_hash": "a32fab9076bd",
    "mode": "study", "event_type": "hint_shown",
    "rule_id": "CA2000", "level": 2, "max_level_viewed": 2,
    "outcome": "open"
  }]
}
```

Use a random installation ID instead of the machine name. Salt a normalized root hash per installation. Distinct clones can stay distinct. Aggregate learning across machines by Studio unit and concept. Use unique session randomness and a sequence for events. Validate **values and nested fields** before append and again before export. No paths, code, diagnostic prose, identifiers from source, git metadata, answer text, notes, test names, prompts or tokens. A hash of a snippet is unnecessary. Keep raw prediction and observation text in a private unsaved buffer only, with no history, swap, undo file or automatic clipboard write.

**Proposed additive extension.** Advertise `practice_v1` under `capabilities` in IDE context. Only then include a validated `practice` object on existing events. For example:

```json
{"episode_id":"92d6f8-b38d91-4","seq":3,"topic_id":"ref-by-value",
 "unit_id":"w01","origin":"manual","attempt":"before_help",
 "assistance":"assisted","check":"test","result":"contradicted"}
```

Allow only opaque IDs, catalog topics, known units and bounded enums. Omit uncertain unit links. For old servers send the v1 projection, using `hint_shown`, `answer_viewed`, `bypassed_ladder` or `episode_resolved` as appropriate. Use `resolved_guided` for a confirmed assisted clear, `needed_answer` for a revealed answer and `open` for ambiguous evidence. Never emit new `resolved_self` claims. Keep old data labeled legacy. Fold out-of-order events by episode and sequence with monotonic maximum help. Show the resulting next practice action in Studio's IDE panel. Do not convert a nudge into a mistake, a review rating or progress.

### Protect Prove by keeping the activities separate

Studio owns Prime, Build, Review and Prove, FSRS-6, mistake disposition, formal answers and overrides. Neovim never calls `/api/prove/prompt`, `/api/prove/submit`, `/api/review/grade`, `/api/mistakes/event` or `/api/progress/stage`. Never cache the Prove bank, including through review cards created from Prove. Opening Studio goes to the configured app root. No invented deep link.

Studio takes three fresh variations together, each with a prediction, mechanism, assistance and any required observation. Cold submission precedes rubric reveal. Self-assessment can then add verdicts only. All three must pass with `assistance=none`, a valid assessor and required observations. Failed or revealed items are spent. Prior stages and live blockers still govern completion. A forced skip is no pass.

**The handoff ends the practice attempt.** Studio shows the highest observed help and asks for a different case. It never preselects `none`. If Marco used help during a formal answer, he records at least `hint` for a directed question and `assisted` for L2+ on that answer, then retries fresh. For a linked practice review, enforce the help floor on the server and disallow mastery ratings 2 or 3. A later independent variation starts clean. Do not penalize an entire unit indefinitely.

Today's IDE API has no formal attempt association. Telemetry cannot verify what happened in another window or offline. Keep Prove Studio-only and explicitly self-attested. No automatic transfer of editor answers or positive credit, even after a successful sync. If a future product requires paired editor Prove, it needs server-issued per-variation binding and acknowledgement before grading. That protocol is outside v4.

### Return one relevant exercise, then a passage

The checked data has **27 units total** across work (10), interview (9) and depth (8). The guides directory has 54 Markdown files including supporting material, with 163 numbered self-checks. `w01` and `w02` both use Book 1 chapter 2. The checkpoint extractor picks the first matching unit. Conversely, `w04` intentionally pulls chapter 12 forward. Chapter order alone gives both wrong assignments and spoilers.

1. **Studio selects scope.** Add a small optional `learning` projection to context using the same choices as `GET /api/today`. Include track, unit, stage, allowed topic and resource IDs, revision, due count and one suggested topic. Example shape: `{"track":"work","unit_id":"w01","stage":"build","topics":["ref-by-value"],"due":2,"revision":"r7"}`. Derive weak-topic priority from mistakes and mastery inside Studio. Never mirror `/api/state`, raw mistakes, review answers or session history. On old context, keep verified static questions and suppress unit-specific returns.
2. **Choose by relevance before similarity.** Intersect the current question with the active unit or an explicitly approved prerequisite. Prefer a reviewed exact topic, then a recurring mistake in scope, then an unused self-check. Break ties by least recently shown and stable ID. A due review gets an invitation to Studio, never a preview of the due question. Prime offers a self-check, Build a prediction, Review a changed assumption. During Prove return only "Continue in Studio" for that unit.
3. **Return the front only.** Proposed `GET /api/ide/practice?unit_id=w01&topic_id=ref-by-value` accepts catalog IDs only. Studio rechecks scope and returns at most one reviewed practice question, resource ID, revision and permitted section locator. The existing `GET /api/guides/checkpoints?name=book1-ch02-guide.md` supplies candidates server-side. Exclude `in_srs`, Prove-derived and overlapping formal questions, answer keys, future sections and leading prompts. A reviewed allowlist beats an automatic scrape.
4. **After a committed try and explicit request**, reveal one short relevant excerpt at L3 with guide, section and checked official link. Use a separately requested approved excerpt by resource ID or a matched local index section. Do not return hidden answers in the initial payload. Chapter 3's guide contains an interface recommendation and chapter 12 self-check 1 names the disposal mechanism. Neither is a safe cold front. A guide is a practice locator, never authority for a technical claim.
5. **Offline**, preserve optional TF-IDF over local `mentor-textbooks/` with UTF-8, heading boundaries and an explicit resource-to-unit manifest. Filter before scoring. Index on request in bounded chunks, version by resource revision, and discard stale results on scope change. No manifest, expired permission, inconsistent curriculum, missing source or weak match means static practice only. No automatic `micro` fallback. A plane without books still has the exercises.

### Durable delivery

Use one append path for events, concepts and handoffs. Store immutable newline-terminated JSONL segments per writer under `stdpath("data")/coach`. Flush and close before making a segment eligible. Claim a ready segment by atomic rename. Acknowledge a contiguous prefix only after a valid success response with `accepted + duplicates == sent`, or a matching handoff receipt. Persist the cursor by segment and offset. Recover abandoned claims after restart, preserve incomplete tails, isolate invalid complete records locally and report counts. Never rotate away unsent bytes.

Drain on startup of an eligible session, on a quiet retry timer and `ms`, until empty or backoff. Coalesce concurrent syncs. Use the current 1.5 s timeout, bounded backoff, no automatic retry on auth rejection until settings change or manual retry. No dependency on exit-time HTTP. Migrate valid old records without changing IDs. Quarantine ambiguous rotation offsets and raw legacy concept rows before any network operation. Never silently delete legacy files. Deduplicate handoffs by event ID under Studio's existing lock before enabling automatic retries for them. Until supported, retain uncertain deliveries for reconciliation. A failed disk write must leave the UI showing unknown sync state. No progress claim can depend on successful delivery.

## 7. Privacy, cost and machine parity

### One decision before every disclosure

Keep a user-owned list of personal roots outside the checkout (defaulting on a fresh machine to the user's home directory, configurable via `:CoachRoot` / `:CoachRootUntrust` or `policy.json`). Resolve real paths asynchronously, match directory boundaries, account for Windows drive case, junctions and UNC paths, and deny while unresolved. Unknown and unresolved roots get local deterministic tools only. No model, exports, remote searches or background network, even in work mode. A repository marker can tighten policy only. Enabling a personal root permits metadata sync, never blanket source export.

Capture origin, exact selection, revision and target **before** any asynchronous lookup, then validate again before dispatch, reveal and apply. The current AI flow gathers context after a definition callback. Do not silently add linked files, diagnostics, full buffers or staged diffs. Display destination and exact payload for an explicit source request, including local inference. Cancel on root or selection drift. The same decision covers generic chat, follow-ups, mentor review, docs expansion, commit messages and cached results. A request without an origin cannot carry code. Do not put secrets, prompts or bodies in process arguments, logs or errors. Keep untrusted model output inert.

- **Study** uses local questions and approved skeletons. Redirect answer-producing AI tools to the card, even without a diagnostic. No free-form generation in a study root. A model instruction to withhold code is unenforceable.
- **Personal work** keeps the cheap tiers through `config.ai.call_ai`. Use `flash` by default, `micro` for short requested transformations and `deep` by deliberate choice. Prefer a native code action. Label generated patches as proposals, never teaching authority. Accept only an unambiguous replacement matching the previewed range, unchanged bytes and tick. Reject stale or partial results. Preserve one-step undo.
- **Cost** keeps the existing $0.10 warning and $0.25 daily stop per installation. Centralize admission, reserve a conservative input and output allowance before sending, reconcile actual usage once and retain the reservation when unclear. Serialize paid admission across local sessions. Block unknown estimates. No automatic retry or day-long override. These are local guardrails, not a provider billing guarantee. Keep source-dependent responses in a bounded session cache keyed by exact request, root, policy version, endpoint, model and level. No comment stripping, cross-root reuse or old disk-answer fallback.
- **Plane mode** is a proposed explicit local setting separate from `AI_API_BASE`. Disable Studio traffic, remote links, update checks and missing-plugin downloads. With no preinstalled model, stay deterministic. For an approved loopback base such as `http://127.0.0.1:8080/v1`, force every tier to `AI_LOCAL_MODEL` (default `local`) on both streaming and JSON calls. Never forward either service's bearer to an override, follow redirects, bill locally or fall back to cloud. Treat a custom non-loopback base as remote and require explicit trust. Report provider and availability accurately. Keep both SSE and JSON, handle split frames, errors and cancellation, and release the spinner exactly once.

### Support 0.10.4 honestly

The committed [LazyVim README](https://github.com/LazyVim/LazyVim/blob/28db03f958d58dfff3c647ce28fdc1cb88ac158d/README.md#L59) requires 0.11.2. The pinned [easy-dotnet Roslyn path](https://github.com/GustavEikaas/easy-dotnet.nvim/blob/97871c4ac3b0c7d5e4b9420a6099e2f71632897f/lua/easy-dotnet/roslyn/lsp.lua#L196-L199) returns early below 0.11. Pinned nvim-treesitter `d19def4` documents 0.11+, and nvim-lspconfig `92ee7d4` documents 0.11.3+. The `8` in `lazyvim.json` is no compatibility guarantee.

Keep one implementation on the 0.10.4 API floor. Select a tested plugin profile **before imports** in `config/lazy.lua`. Keep the full LazyVim profile on supported versions. For older hosts use a separately pinned compatible LazyVim set if proven, otherwise a small lazy.nvim profile loading the same local specs with native fallbacks. Isolate plugin roots and lockfiles using lazy.nvim's `root` and `lockfile` options. Never rewrite the main lock to accommodate the older host. Both must deliver the complete practice path, including manual questions, staged review, documentation, test execution where the SDK exists, sync and offline use. Report unavailable integrations individually. Never pretend a parser is Roslyn.

Use `vim.uv`, `vim.system` with argument lists and callbacks, `vim.schedule_wrap`, `vim.fs.joinpath`, `vim.fn.stdpath`, `vim.lsp.get_clients`, `vim.lsp.buf_request_all` and `vim.diagnostic.goto_next/goto_prev`. Avoid `vim.diagnostic.jump`, `vim.lsp.config` and `vim.lsp.enable` in project code. Resolve executables through `vim.fn.exepath` and verify any Mason fallback exists. Use a user install, never root or sudo. Replace shell-concatenated project paths, guessed DLLs and the synchronous sparse-clone path. Verify spaced paths in neotest-dotnet too. Its pinned build helper concatenates a command string. Fall back to an explicit argv-based `dotnet test` run when needed. Never treat stale `noBuild` output as a check of current edits.

### Time budgets and release evidence

Budget **every coach-owned main-loop slice below 5 ms**, including callbacks. Target 0.5 ms for save scheduling, 2 ms for filtering and 1 ms for rendering. Cache badge state. Health must read the last async probe, never `proc:wait()`. Bound each read, parse, JSON decode, diff and redraw. Yield by 2 ms, coalesce streams and cap output. Moving a full parse into `vim.schedule` still blocks. Start by skipping automatic analysis above 5,000 lines or 100 changed lines. Skip oversized single lines and unbounded diagnostic sets. Tighten limits on the slower host. Keep manual practice available.

Test cold and warm paths with `vim.uv.hrtime()` around individual callbacks. Record p50, p95, maximum and skips separately from wall-clock I/O. Run 100 saves with a fake clock, a real rapid-save sequence, a large generated file, a long single line, a 10 MiB backlog, a stale response and a missing parser. A reproducible slice at or above 5 ms blocks that path. Do not average it away. Measure on Windows 11 and Apple Silicon on battery. A 16 GB Air needs no resident model, vector database or always-on indexing.

## 8. What to measure and what to cut

**Primary question:** On the first fresh Studio check at least seven days after assisted practice, can Marco predict and explain the mechanism without help? Report passing first checks over eligible first checks by topic, plus the number awaiting a check. Count unsuccessful or assisted submissions in the denominator. Use a reviewed topic match, a different case and actual timestamps. Exclude ambiguous links and overrides and show those counts separately. If Studio lacks a topic mapping, report unit-level results as such. Never estimate transfer from editor activity alone.

In `mw`, show one unresolved prediction, what evidence is missing and the next action. In Studio compare first predictions with observed results, separating assisted, contradicted and unrun cases. After two weeks inspect false positives per displayed rule and the raw denominator. Demote to manual at two false positives in the last ten displays, pending review. Watch stale callbacks, queue age, drops, blocked spend and worst callback time. A privacy leak or an assisted Prove pass blocks release immediately. No streaks, token savings, LOC, hint-depth targets, speed-to-fix scores or retirement by silence.

| Rank | Recommendation | Value | Risk | Effort |
|---|---|---|---|---|
| 1 | Close source and credential leaks, including old queues | Critical | High | M |
| 2 | Put all reveals through one assistance policy | Critical | High | L |
| 3 | Prove the minimum-version boot path | Critical | High | M |
| 4 | End whole-file save scans and diagnostic feedback | High | Medium | M |
| 5 | Ship the shipment exercise and one card on clean code | High | Low | M |
| 6 | Make a real failing test and debugger observation reliable | High | High | M |
| 7 | Guarantee durable replay and honest Studio reporting | High | High | L |
| 8 | Turn staged review into the same prediction workflow | High | Medium | M |
| 9 | Add the other mechanism drills and scoped return | High | Medium | M |
| 10 | Harden optional work AI, preview and local cost isolation | Medium | Medium | M |
| 11 | Replace the weekly ledger alias with one delayed check | Medium | Low | S |

**Cut explicitly.** Delete Laya and its sidecar, regex-as-analyzer linting, separate coach windows, automatic test messages, the study bypass, persisted code answers and the unrestricted budget override. Keep v3's static catalog as a migration source, not a promise to display every rule. Disable always-visible Precognition hints by default. Decline a project-audit wizard, generated XML nags, chat sidebar, vector store, plugin-driven flashcards, automated mistake retirement, weekly AI essays and any direct write to tutor memory. Do not replace Visual Studio, rebuild Study Studio or import its UI contract into this repo.

## 9. Implementation packets

Execute in dependency order. Each packet owns its tests. **Helium** means AGY Helium. **Neon** means AGY Neon (High). File names and suite arguments introduced here are proposed deliverables. No test runner exists in this checkout. P01 creates it. Run commands from the checkout root unless a packet says Studio. Use synthetic data, temporary user-owned directories and fake transports. No tests against live progress. Serialize edits to shared modules.

### First release gate: private and correct

**P01 · Establish a reproducible test runner** · S · Helium · no dependencies  
Create `tests/run.lua` and fixtures. Prepend the checkout to runtimepath, inject temporary storage, a deterministic clock and HTTP spies. Reject real network, bootstrap and unknown suites.  
Check `nvim -l tests/run.lua baseline` on 0.10.4 and 0.12.6. Require core modules without plugins, assert the 0.10 API set and exercise a study refusal. `nvim -l tests/run.lua unknown` must exit nonzero. Run all implemented suites with `nvim -l tests/run.lua`.

**P02 · Stop unsafe sends first** · M · Neon · P01  
Add `coach/policy.lua`. Gate `config/ai.lua`, `coach/bridge.lua`, `coach/capture.lua`, `plugins/csharp-docs.lua` and legacy classifier transport before any request. Deny unknown origins. Quarantine legacy free text. Isolate headers and settings.  
Check `nvim -l tests/run.lua privacy`. With a canary in a visual selection, signature, note, nested field and old queue, assert zero canaries on disk in new records, in URLs, argv or outbound payloads. Try sibling paths, junctions, changed roots, localhost and a lookalike host. Only the exact cloud destination gets the cloud credential.

**P03 · Retire background inference** · S · Helium · P02  
Remove Laya timers, probes, reranking, answer classification, hunk triage and smart routing calls from `coach/`, `ai-tools.lua` and `mentor-rag.lua`. Keep the manual intent picker and preserve typed prompts. Delete `utils/system1.lua` and `sidecar/laya_server.py`.  
Check `git grep -n -E 'utils[.]system1|COACH_LAYA_URL|/decide|/predict' -- lua` returns no matches. `nvim -l tests/run.lua no_inference` observes zero inference on save, answer, capture and staged review.

**P04 · Prove both boot paths** · M · Helium · P01  
Use `config/lazy.lua`, `plugins/coach.lua`, the proposed compatibility spec and its own lock. Choose by tested version before importing incompatible code. Isolate installations. Keep a no-download path if a provider is absent.  
Check `nvim -l tests/run.lua profiles` selects the expected graph. In each isolated, preinstalled profile run `nvim --headless -n -i NONE "+lua assert(vim.fn.exists(':CoachCard') == 2)" +qa` **after ensuring registration occurs before the assertion**. If registration uses `VeryLazy`, drive that event in the integration runner first. Test a real launch, `:CoachKeys` and `:checkhealth coach` too. Record exact revisions and failures. Do not overwrite Marco's dirty lock.

**P05 · Centralize attempt and assistance state** · M · Neon · P02, P03  
Refactor `coach/ladder.lua`, `coach/policy.lua` and `coach/ledger.lua`. Add opaque episode IDs, immutable first attempts, explicit skips, observed checks, monotone assistance and separate terminal states. Preserve historical reads.  
Check `nvim -l tests/run.lua evidence`. Replay L1, L2, L1, close, reopen, cache hit, stale analyzer, pass and duplicate callbacks. L2 remains assisted. No trace produces independent credit. A denied or cancelled response records no unseen answer. Two nearby findings stay distinct.

**P06 · Close every study escape** · M · Neon · P05  
Route `ai-tools.lua`, `config/ai.lua`, `plugins/csharp-docs.lua`, `mentor-rag.lua`, `coach/init.lua` and `coach/ui.lua` through the same policy. Bind requests to their source before any callback. Delete `open_guard_card` and unchecked bypass flags.  
Check `nvim -l tests/run.lua entrypoints` invokes all AI and mentor actions, docs expansion, follow-up, reopen and direct L5 with and without findings. Study returns only permitted content. Flip modes mid-stream, switch roots and reopen a cached work answer. No leaked text, edit or second request. Work escape requires confirmation and logs once.

### Second release gate: one useful practice session

**P07 · Make save quiet and bounded** · M · Helium · P04, P05  
Change `coach/init.lua`, `coach/detectors.lua`, `coach/ladder.lua`, `coach/ui.lua` and `config/keymaps.lua`. Separate manual inspection, eligible ranges and verification. Remove feedback and regex linting.  
Check `nvim -l tests/run.lua whisper` with no Git, clean, untracked, deletion, stale, generated and one changed line beside a legacy warning. Only the last eligible line can surface. Assert no toast, focus change, repeated publication or save-time model request. Simulate fourth save, insert, DAP, quiet, two buffers, cooldown boundaries and all dismissal scopes.

**P08 · Ship the first predictive card** · M · Neon · P05, P06  
Implement the shipment exercise in `coach/rules.lua`, `coach/ui.lua` and `coach/keymaps.lua`. Add a small synthetic C# fixture under proposed `tests/fixtures/Shipment` with fresh setup per case. Support `mc` without LSP, parser or Git.  
Check `nvim -l tests/run.lua shipment` for no title, citation, rubric or variant leak before commitment. In the fixture run `dotnet test`. Assert both variables in both cases. A deliberately wrong first prediction remains contradicted after green tests. Human review the wording before enabling it.

**P09 · Make the debugger a reliable check** · M · Helium · P04, P08  
In `plugins/csharp.lua` extend the LazyVim test extra via options, preserving its adapter conversion and consumers. Register `coach/test_coach.lua` once. Resolve the actual executable and target. Keep `coreclr` consistent. Remove automatic coach test notices.  
Check `nvim -l tests/run.lua test_results` covers mixed adapters, duplicate parents, same-named tests, partial updates and pass reset. In a fixture path containing a space, change an expected value, run `<leader>tr`, correct it and rerun. `<leader>td` must hit the expected breakpoint where supported. Missing debugger must leave tests usable. Verify the CLI fallback runs the edited build.

**P10 · Finish the mechanism catalog** · M · Neon · P07, P08  
In `coach/rules.lua`, `coach/detectors.lua` and C# fixtures implement disposal, dispatch, copying and bounds contrasts. Add exact source and negative fixtures for every automatic rule. Keep syntax-only topics manual.  
Check `nvim -l tests/run.lua catalog` rejects unknown URLs, aliased style warnings, custom `Result`, transferred ownership guesses, intentional hiding and interface advice. `dotnet test` in each fixture verifies observable differences. Human check the cited claim, negative case and spoiler boundary before promoting a rule.

**P11 · Use one window for review and capture** · M · Helium · P07, P08  
Change `coach/diff_coach.lua`, `coach/capture.lua`, `coach/ui.lua`, `coach/keymaps.lua`, `plugins/mentor.lua`, `plugins/wk-groups.lua` and `utils/ui-helpers.lua`. Bind local actions from the table, retain aliases and use the shared episode.  
Check `nvim -l tests/run.lua review` with CRLF, spaces, Unicode paths, renames, reverse selections and different index and worktree lines. Compare with `git diff --cached --unified=3 -- "*.cs"` in the fixture. A staged L2 is logged. `q` restores focus and stale callbacks stay closed. Inspect `:CoachKeys` and `:verbose nmap <leader>mc` for one owner.

### Third release gate: progress survives the trip

**P12 · Make the spool crash-safe** · L · Helium · P02, P05  
Move all durable writes into `coach/ledger.lua` and one proposed `coach/spool.lua`. Make `coach/bridge.lua` consume committed segments. Remove independent appenders from capture and diff. Support existing v1 receipts and hold uncertain handoffs.  
Check `nvim -l tests/run.lua replay` simulates two writers, 205 events, offline rotation, a partial tail, invalid middle row, restart after server commit, short acknowledgement, 401, timeout and disk failure. Drain all valid IDs exactly once at the fake receiver. Verify no cursor advances beyond durable acknowledgement and no exit wait.

**P13 · Make Studio understand practice** · M · Neon · P05, P12 · separate Studio change  
In a user-owned development copy of Studio, change `server.py`, `static/app.js` and related IDE panel markup. Validate the optional practice object, make handoff receipts idempotent across restarts, advertise capabilities and fold assistance into a practice summary. Preserve unlinked Studio flows.  
Check proposed `python tests/test_ide_practice.py`, existing `python tests/test_prove_cold_answer.py`, `python tests/test_prove_gate.py` and `python tests/test_fsrs6.py` against disposable data. Lost replies return the same receipt. Mixed-order hints cannot lower the floor. A linked assisted review cannot rate 2 or 3. IDE ingestion leaves progress, mistakes and FSRS files unchanged. A separate fresh Studio check can still pass.

**P14 · Send honest progress with older-server fallback** · M · Helium · P11, P12, P13 contract  
Change `coach/bridge.lua`, `coach/ledger.lua` and `coach/health.lua`. Negotiate capabilities, redact at export, retry on reconnect, expose cached queue status and migrate old IDs.  
Check `nvim -l tests/run.lua bridge` against v1 and extended fixtures. Replay a disconnected assisted session from two installations. Studio sees the same topic, distinct events and one handoff. Old servers accept only v1 fields. An expired snapshot, 404 or bad certificate never opens access or discards pending work.

**P15 · Publish a spoiler-safe practice selection** · M · Neon · P13 · separate Studio change  
In Studio's `server.py` and a proposed reviewed resource manifest, project the active unit and stage, due count, practice front and permitted excerpt locator. Define a separate, scope-checked excerpt request. Keep text and identifiers from the Prove bank out of responses.  
Check proposed `python tests/test_ide_return.py` and existing `python tests/test_guide_checkpoints.py`. Cover `w01` vs `w02`, early `w04`, locked and inconsistent state, duplicate due cards, a Prove-derived review card, a leading guide question and a track switch between requests. The first response contains no passage or rubric.

**P16 · Return one source in the card** · M · Helium · P10, P11, P14, P15 contract  
Refactor `mentor-rag.lua`, `plugins/mentor.lua`, `plugins/csharp-docs.lua` and `coach/ui.lua`. Filter by authorized section before TF-IDF, preserve Unicode and route disclosures through the ladder.  
Check `nvim -l tests/run.lua retrieval`. A locked paragraph with the highest score never appears. No free reveal via `mR`, stale cache or reopen. An explicit L3 after an attempt returns one eligible section and source. Missing manifest, zero matches, missing books and offline mode still permit the static exercise. Zero AI calls.

### Finish and calibrate

**P17 · Finish work AI and plane mode** · M · Helium · P02, P04, P06  
Change `config/ai.lua`, `config/lazy.lua`, `utils/ai-tracker.lua`, `utils/ai-spinner.lua` and `secrets.env.example`. Enforce provider isolation, bounded requests, shared reservations and offline behavior.  
Check `nvim -l tests/run.lua transport` with fake SSE and JSON servers. Explicit micro, flash and deep all use the local model under override. Split frames, cancellation, malformed responses and overlapping requests leave zero pending calls. Race the last paid allowance from two clients. Disconnect the local model. No cloud retry, paid debit or Studio probe in plane mode.

**P18 · Make proposals safe to apply** · S · Helium · P06, P17  
Change `ai-tools.lua`, `utils/lsp-context.lua` and `utils/ai-apply.lua`. Bind a preview to the original bytes and exact target. Preserve reverse selections and scratch test output.  
Check `nvim -l tests/run.lua apply` with two LSP clients, multibyte ranges, a changed line, a wiped buffer, multiple fences and a cancelled preview. Only the unchanged confirmed range changes, once. One undo restores it.

**P19 · Replace the weekly alias and prove the budgets** · M · Helium · P09–P18  
Update `coach/init.lua`, `coach/ledger.lua`, `coach/health.lua`, `coach/ui.lua`, `config/keymaps.lua` and `plugins/ui-enhancements.lua`. Use cached aggregates for `mw`, health and lualine. Finish path portability and timing checks.  
Run `nvim -l tests/run.lua` and `nvim -l tests/run.lua perf` on both platforms. Report cold and warm maxima with counts. Confirm a quiet week shows insufficient evidence, a missing provider has a specific reason, and one old assisted prediction yields a fresh next action. No release while a measured coach path reproducibly exceeds the budget.

**Human only** · Marco designates personal roots on each machine, checks the physical FoldKB sequence and reviews the first exercises for spoilers. A Studio owner approves and deploys companion changes separately. Verify one synthetic offline-to-online session after deployment. No implementation packet authorizes a service restart, secret change, root access or personal data migration by hand.

## 10. Spikes that block release

1. **Which dependency revisions actually boot the older host?** P04 must demonstrate a real isolated launch and a practice session on 0.10.4. The reports establish only the plugin-free baseline. If full LazyVim cannot pass, ship the smaller profile and publish the missing integrations. This blocks a claim of full plugin parity.
2. **Can the selected C# stack identify a fresh diagnostic and run the selected test on both machines?** P07 and P09 must capture a synthetic save, a stale diagnostic, a red-to-green rerun and a breakpoint in a spaced project path. Verify analyzer provenance, test adapter argument handling and the available native debugger on Apple Silicon and Windows. Until each passes, keep that automatic source off and use the manual card or CLI check.

No model selection, plugin shopping or curriculum redesign blocks the first exercise.


