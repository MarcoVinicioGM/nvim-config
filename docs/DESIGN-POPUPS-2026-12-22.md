# Neovim popup design for 22 December 2026

At 80×24, pressing `<leader>aw` on `orders.Any()` should leave the call
visible. A reply of "It stops at the first match." needs a 28×1 body.
Pressing `q` should put the cursor back on the call. The first screen of
a study card should make it just as easy to **make a prediction** without
giving away the answer.

This is the implementation specification for the terminal UI at `51720f4`.
All sizes and key counts below are acceptance targets. Use Neovim 0.10.4
APIs on Windows, macOS and Linux. Keep the current plugin profiles,
transports, policy, data stores and window owners.

Jump to [metrics](#geometry-and-acceptance-metrics),
[input](#free-text-and-waiting), [first screens](#first-screen-at-80-by-24),
[implementation](#implementation-map-for-the-next-pass) or
[tests](#acceptance-tests-for-the-implementation).

## Pass 1. Layout and tokens

I compared two layouts against the same C# call. The annotations at left
stand for Neovim's native border and buffer. They never render as text.

```text
Centered transcript                     Beside the call
top     AI response                     source  if (orders.Any())
body    Question                        top     Ask  Does Any scan all?
        Does Any scan all?              body    It stops at the first match.
        Answer                          bottom  a ask  q close
        It stops at the first match.
bottom  a ask  q close
```

Use the right-hand layout. Align the first text cell with the start of
the selected expression when space permits. Keep the question in the
top border as the answer grows. Align all other text left, including
titles, footer hints and continuation lines. Right-align only numeric
columns in the ledger. Use the entire interior for content.

| Token | Night reference | Role |
|---|---|---|
| Background | `#16161e` | Opaque `NormalFloat` |
| Text | `#c0caf5` | Normal body and code base |
| Edge | `#89ddff` | Existing `FloatBorder` from the Night palette |
| Action | `#7aa2f7` | Focused title and key names |
| Secondary | `#8b949e` | Comment, provenance, footer verbs, inactive title |
| Warning | `#e0af68` | A blocked action or incomplete output, with an explicit reason |

Use the terminal's configured monospace face at its current size and
line height. Give the whole first answer or question line bold weight.
Keep code at normal weight with existing syntax colors. Use regular
weight for subsequent prose. Keep diff signs, severity names and key
names legible without color. The caret marks input focus. Use one
window-local highlight namespace and buffer highlights for these roles.
Use `NormalFloat` for the background and body, `FloatBorder` for the
edge, `Title` for the focused title and `Special` for keys. Link secondary
text to `Comment` and warnings to `WarningMsg`. Use
`lua/plugins/theme.lua:7-22` as the authority for Night. The hex values
guide visual review. Leave global highlights, fonts and terminal settings
alone. Preserve the same hierarchy under habamax.

### Critique against the brief

The transcript could belong to any chat client. It spends three rows
before the answer and repeats the question. I removed the transcript,
the model badge and the duplicated key list. A second draft anchored
everything to the symbol. An 18-row review plus two border rows cannot
sit on either side of a cursor halfway down a 24-row terminal. Center
long reads and keep the source alignment for short ones. On a Coach
card the same prominent line carries the current question, clue or
permitted explanation. A universal summary there would spoil practice.

## Pass 2. Window contract

### What opens today

In the tables, `aw` means `<leader>aw` and likewise for other two-letter
global bindings. Single letters are buffer-local. "Typical" gives a
representative **new** body in cells × screen rows for the 80×24 test
grid. The examples assume the stated line lengths after formatting.
They illustrate the formula and do not measure usage. The last
column names the largest layout the route may use. Longer payloads
scroll within that layout.

| Entry and current payload | Interaction | Typical | Worst case |
|---|---|---:|---|
| `aw` instant context, `ae` Explain/Fix, optional logged `aE` | Direct read after context lookup. Diagnostics select the fix prompt. | 28×1 or 60×7 | Long linked explanation, complex |
| `aa` smart request, `aq` code question, internal `ask_general`, result `a` | Text input. Only `aa` also picks an intent. Follow-up uses the previous full response. | 64×1 then 48×3 | Multiline input then complex |
| `ad` comment, `at` test, `ar` refactor | Direct read of generated code, sometimes followed by prose | 60×4, 72×12, 76×18 | Hundreds of lines, complex |
| `am` staged commit message, `ao` close or reopen | Read the generated subject and body or the last permitted result | 48×1 or previous fit | Long commit body or cached answer, complex |
| Result `r` or permitted Coach L5 `r` | Review a unified diff or insertion. Tests open the existing scratch split. | 60×7 | Many hunks, complex |
| `mc`, `:CoachCard [exercise]`, or study redirect | Read one L1–L5 card. A clean line can open the practice chooser. `a` takes private input. | 72×8 | Long permitted reveal and references, complex |
| `md`, `:CoachDiff` | Review one staged C# hunk, currently up to 18 added lines plus status. `a` takes private input. | 60×11 | Many hunks, one complex view at a time |
| `mk`, `:CoachCapture`, card or review `k` | Capture the cursor symbol, selection or rule. Current feedback is a notification or inline notice. | No new float | One notice in parent, unchanged focus |
| `ml`, `:CoachLedger`, `mw` | Read rolling totals and ranked rules. Weekly review calls the ledger. | 64×10 | All ranked rules, complex |
| `:CoachKeys` | Read global bindings, modes, reach hints, local actions and aliases | 72×18 | Full inventory, complex |
| `mq`, `me`, `mr` | Ask Mentor via input, explain all diagnostics or review the whole buffer, including in Visual mode. One nonstreaming answer. | 64×1 then 60×6, or 72×12 | Long review, complex |
| `mR`, authorized card source, `mo` | Read one authorized passage or toggle permitted Mentor content | 64×9 | Passage with many newlines, medium. Reopened answers retain their class rules. |
| `mi`, local `b`, legacy `mI` | Read index state, rebuild locally, or build directly | 52×4 | Long directory and revision, simple |
| `ch` in C#, then `e` or permitted cache hit | Read Roslyn hover and catalog availability, then optional generated reference | 60×4 then 72×13 | Long hover up to medium, overload groups up to complex |
| Existing hover handler, normally `K` | Read converted Markdown, currently a focused, wipe-on-close helper float | 60×3 | Long API documentation, medium |
| `ld`, diagnostic `gj` and `gk`, signature help | Native diagnostic peek, warning/error navigation and plugin parameter hints | Typically 1–4 rows | External owners control overflow |
| Shared `show_markdown`, including raw apply fallback | One-off read, e.g. a response with no replaceable block | 42×3 | Full raw reply, complex |

The repo registers AI mappings in `lua/plugins/ai-tools.lua:7-94`.
The brief's Explain, Ask, Fix and CommitMessage are workflow names.
Do not add Ex commands or input steps for them. `am` reads
`git diff --cached` and returns early on failure or an empty diff.
`as` notifies and `al` opens a split (`lua/utils/ai-tracker.lua:809-848`).
Save-time hints, the badge and test availability stay passive.
`lua/coach/test_coach.lua:513-549` returns a question without opening a
test float. Keep `vim.ui.select` for choices and confirmations, including
the existing cancel-first defaults for skips and reveals.

### Geometry and acceptance metrics

Use the whole grid `C = vim.o.columns`, `L = vim.o.lines`. Coordinates
are zero-based. Width and height in this document exclude the border.
Every cap is a maximum. No reader has a minimum height above one row.

Reserve row 0 for the top of the editor and the bottom
`B = 1 + max(1, vim.o.cmdheight)` rows for status and command space.
Leave one column on each side. The usable outer rectangle is
`[1,C-1) × [1,L-B)`. A rounded border adds two columns and two rows.
Thus the largest body is `S = C-4` by `T = L-B-3`. If either is below
one, suppress the float and notify "Enlarge the terminal to read this."
Cancel any draft through its cancel path. Never send it on resize.

For each new cap, take at least one cell or row. In the table,
`75%/68` means `min(floor(75*C/100),68,S)` for width.
Use `L` and `T` for height. Compute with integer percentages before
division. The three size columns are maximum bodies with `cmdheight=1`.
Their heights are also the maximum **visible content rows** without any
scroll. Title and hints cost zero body rows.

| Class | Min W | W cap | H cap | 80×24 | 100×30 | 120×40 | Keys / scrolls to first action |
|---|---:|---|---|---:|---:|---:|---|
| Current helper default | fixed | 75% | 75% | 60×18 | 75×22 | 90×30 | Varies with preamble |
| Input | fixed at cap | 80%/72 | 20%/4 | 64×4 | 72×4 | 72×4 | 0 / 0 to type |
| Micro | 28 | 75%/68 | 25%/8 | 60×6 | 68×7 | 68×8 | 0 / 0 |
| Simple | 42 | 90%/76 | 45%/16 | 72×10 | 76×13 | 76×16 | 0 / 0 |
| Medium | 52 | 90%/84 | 60%/24 | 72×14 | 84×18 | 84×24 | 0 / 0 |
| Complex | 56 | 95%/92 | 75%/30 | 76×18 | 92×22 | 92×30 | 0 / 0 |

Count navigation from the first completed paint. The first action is
the answer, requested code, first change, current question, top finding
or relevant lookup entry. A question's first line counts on a study
card. Never count a forbidden solution as the goal. Count entry separately.
A leader plus two letters takes three presses. `aw`, `ae`, `am`, `ch` and a
matched `mc` need no further key. `aq` and `mq` add typing and one Enter.
`aa` also needs the existing selection. `a` then typing and Enter asks a
follow-up. `e` requests expansion. `r` reaches a proposal in one press,
and a separate `a` confirms it. Required choices and policy checks remain.

The old 75% rule applies to both helper constructors. Reuse currently
leaves geometry unchanged. The keys fallback explicitly requests
78%×65%. Current free text goes through `vim.ui.input` with Snacks where
enabled (`lua/plugins/ai-ui.lua:1-8`). Native diagnostic and signature
windows also have separate owners. Do not use the old helper numbers as
measurements of those paths.

### Compute the fit

1. Build the permitted display content first. Keep the underlying response,
   selected bytes, proposal, citations and episode state separate. Flatten
   embedded newlines, remove CR from CRLF and trim outer blank prose rows.
   Preserve indentation, blank code lines, diff markers and intentional
   paragraph breaks. Exclude title, footer and unavailable content.
2. Choose the starting class and last allowed class from the table below.
   Let `D` be the largest `vim.fn.strdisplaywidth(line)` at column zero,
   using the reader's tab settings. Measure cells after formatting. For
   prose cap the contribution of each line at 76. Let code, diff rows,
   signatures and aligned data use the entire class width. Use
   `W = min(Wcap, max(minW, D, codeMin))`. Set `codeMin=60` when code,
   a signature, or a diff is present, zero otherwise. Inline identifiers
   in prose do not qualify. The cap wins on narrow terminals.
3. Set that width with the final local options. Measure
   `R = nvim_win_text_height(win, {}).all` on the actual display buffer.
   Use `H = min(Hcap, max(1,R))`. For input use the fixed width and
   include the insertion cell at end of line when it wraps. Count a blank
   input line once. Keep the caret visible after four rows.
4. If `R > Hcap` and promotion is allowed, try the next class at its own
   width and measure again. Stop at the first fit or the last class.
   Recompute from the starting class on a fresh payload or resize.
   Do this synchronously before redraw. Open a new window once at the
   candidate width and a one-row provisional height, then configure it
   in place. Never flash the legacy size or open a measuring window.

| Payload | Start | Last |
|---|---|---|
| Waiting line, error notice | Micro | Micro |
| Here, general question, commit, short Explain without errors, raw Markdown | Micro | Complex |
| Ask about code, Explain/Fix with errors, comment, follow-up with target | Simple | Complex |
| Test, refactor, Mentor diagnostics or buffer review | Medium | Complex |
| Mentor question | Micro | Complex |
| Hover, C# local peek | Micro | Medium |
| Index | Simple | Simple |
| Standalone passage | Medium | Medium |
| Card L1–L2 | Simple | Medium |
| Card L3–L5, expanded docs | Medium | Complex |
| Staged review, ledger, keys, apply preview | Complex | Complex |

For the variable-size examples above, a 48×3 general reply has three
unwrapped lines, the longest 48 cells. A 60×7 fix has seven rows with
code at most 60 cells wide. A 72×8 card has eight rendered rows and at
least one long prose line. A 60×11 review has 11 rows including staged
code, each at most 60 cells. A 72×18 keys view has more than 18 entries
and a longest row of 72 cells. The fit formula controls all other data.

A general follow-up inherits the general question rule. A one-row
answer stays one row even for a complex route. Make input and waiting
states explicit. Never infer complexity from model name, elapsed time,
file length or a hidden source.

### Position and resize

Use `relative="editor"`, `anchor="NW"`, `style="minimal"`. Let
`w=W+2`, `h=H+2`. Center at `x=floor((C-w)/2)`,
`y=1+floor((L-B-1-h)/2)`. Clamp every final position to
`1..C-1-w` and `1..L-B-h`.

* For micro and simple reads, capture the source window, cursor or
  normalized selection endpoints before leaving Visual mode. Convert
  visible positions with `screenpos()` from one-based to zero-based.
  Set `x=startCol-1`. Try `y=lastRow+1` below, then `y=firstRow-h`
  above, accepting only a complete fit. Center if neither fits, either
  point is off screen, the source vanished, or there is no source.
  Count the last occupied screen row of a wrapped selection. If a
  selection is taller than the available space on both sides, center.
* Center medium and complex reads. Center the ledger, keys and index
  regardless of the source. Center input horizontally with its bottom
  edge at `L-B`, so it grows upward. Place a submitted question's
  one-row wait there too. A direct request waits beside its source.
* On `VimResized`, coalesce to one scheduled pass per editor tick.
  Re-read the grid and source screen coordinates. Reflow all live owned
  windows, including an input over a reader. Save the first visible
  logical block, byte offset, cursor and view before reflow. Restore the
  same text as close to the top as the new bounds allow. Keep a draft's
  insertion point. Never focus a background window.
* Set `relative`, `row`, `col`, `width` and `height` together with
  `nvim_win_set_config`. Validate window, buffer and view identity first.
  Remove resize state on `WinClosed` or wipe. A resize must never call
  a provider, record disclosure, advance the ladder or revive a window.

The [0.10.4 window API](https://github.com/neovim/neovim/blob/v0.10.4/runtime/doc/api.txt#L2847-L3065)
defines screen-height measurement, border text and position updates.

### Chrome and navigation

Keep one rounded native border, `winblend=0`, and left-align both
border strings. Give each string one surrounding space within `W`.
Put the workflow first, followed by two spaces and the user's question
or symbol, for example `Ask  Why is Count still 4?`. Collapse whitespace
and remove control characters. Ellipsize the right end at a display-cell
boundary. Never echo context, diagnostics, the assembled model prompt
or a private prediction there. Retain only the permitted question in
the existing result's memory and scrub it along with that result.

Use `wrap=true` and `linebreak=true` for prose, input and mixed Markdown.
Leave fenced lines intact. In mixed text Neovim also wraps code at break
characters. For pure code and diff set `linebreak=false` and wrap at the
edge. Never insert hard breaks into code or disable wrapping for the
whole reader to accommodate one long line. Use `breakindent=false`,
`showbreak=""`, `list=false`, `conceallevel=0`, `foldenable=false`,
`scrolloff=0` and `smoothscroll=true`. Disable cursorline, cursorcolumn,
colorcolumn, winbar, number, relativenumber, sign and fold columns.
Use the source tabstop for code and four otherwise. Use plain display
strings and highlights for generated labels. Never count on a Markdown
renderer hiding syntax. Keep user and model text literal except for the
explicit formatting rules below.

Start a new result or hunk at the first meaningful line with its top
at the top of the viewport. For overflow, keep the border fixed. Use
native PageDown for more, PageUp to return, Down and Up for individual
buffer lines and `gg` for the start. Show `PgDn more` in the footer on
overflow. Omit a position counter and extra split. Hunk numbers and
Coach levels in the title identify the current task. Do not change
`j`, `k`, `p`, `gj` or `gk` to scroll. The latter pair navigate diagnostics
in `lua/config/keymaps.lua:8-18`.

Render only active hints. Reserve the last hint for `q close` or
`q cancel`. Place the primary action first, then `PgDn more` on overflow,
then the remaining hints in the order below. Separate hints with two
spaces. Drop trailing optional hints until the line fits, then the
overflow hint, then the primary. Shorten close to `q` if necessary.
If the interior cannot fit the padded key, omit the footer. Never widen
a window to fit hints. On reuse explicitly clear obsolete border text,
highlights and local actions.

| View | Hints in priority order before close |
|---|---|
| AI | `a ask`, `r preview` or `r scratch` if applicable |
| Apply | `a apply`, `y yank`, end with `q cancel` |
| Card | `a predict` or `a answer`, `n hint`, `v check`, `c next case`, `d doc`, `k capture`, `x dismiss`, `f reveal` |
| Card after prediction | Promote `v check` to first. At work L5 promote valid `r preview` instead. |
| Staged review | `Enter open`, `a predict`, `j/p hunks`, `n hint`, `v check`, `d doc`, `k capture`, `s handoff`, `x dismiss` |
| Ledger, index | `d top doc` when available, or `b rebuild` on the index |
| Mentor answer | `r retrieve` only for an authorized retrieval |
| C# peek, expansion | `e expand` or `t table`, then `d doc` if available |
| Retrieval, keys, hover, raw Markdown, error | Close and overflow only |

Use `q` and `<Esc>` in Normal mode for every owned reader. Keep the
existing `on_close` handler and its cleanup on both paths. Save the
originating editor window on first open. Preserve it across internal
switches and focus the reader once. A nested prompt or preview returns
to its still-live parent, then closing the parent returns to the editor.
If the parent closed, use the saved editor if valid in this tab,
otherwise the current valid normal window. Never jump to another tab
or steal focus on a background close. Keep the editor's cursor and view.
An explicit file jump, staged view or generated test split takes focus
itself. Close Coach before handing off to external UI.

### Free text and waiting

Use a shared `ui.prompt(opts, callback)` only at the free-text call
sites below. Use a temporary unlisted `nofile` buffer, `bufhidden=wipe`,
no swap, no undo file, no completion and no history. Enter Insert mode
at once. Replace the current input provider only for these calls. Keep
other Snacks, native input and selection users unchanged. Show one
text-entry float at a time. A follow-up or prediction overlays its
existing reader so its context survives cancellation.

| Call | Top border | On submission |
|---|---|---|
| Smart, general, code, follow-up | `Ask`, `Ask AI`, `Ask about code`, `Follow-up` | Smart chooses explain, test, refactor, docstring or question. Preserve the typed request through routing. |
| Mentor | `Ask Mentor` | Retrieve privately, then request the answer. |
| Predictive card or staged hunk | `Prediction` then `Mechanism (optional)` | Keep both private. Commit the pair once, then redisplay the current task. |
| Other card | `Explain the mechanism` | Keep grading and the existing self-check choice. |

* Use `Enter send  Tab newline  Esc cancel` in the border. Use
  `Enter next` on the first prediction and `Enter save` on the second.
  At narrow widths reduce to `Enter  Tab  Esc`, then omit. Bind
  `<CR>` to submit, `<Tab>` to insert one real newline at the caret,
  and `<Esc>` to cancel. Typed `q` is text. If Normal mode is reached,
  `q` and `<Esc>` cancel, `i` resumes editing. Pasted newlines are data.
  Resize on `TextChangedI` and `TextChanged`, including deletes.
* Join draft lines with LF. An all-blank required answer cancels.
  Enter on a blank optional mechanism explicitly accepts an empty
  mechanism. Escape at either step discards the whole pending attempt.
  Today the second callback treats nil as empty. Distinguish these
  cases in both card and review. Wipe the draft and return focus before
  invoking the callback exactly once. A closed or replaced parent
  invalidates the draft. Never write prediction text into the title,
  history, ledger or response cache.
* Capture origin, source window, selection, target and tick before any
  input, picker, LSP or Git callback. Recheck on dispatch and display.
  On submit, remove input before showing progress. Reuse the owning
  result window for waiting and completion. Use one body line
  `… Generating` or `… Thinking`, then replace it with the first content.
  Use the current `vim.g.ai_spinner` glyph in place of the ellipsis when
  available on a paint. Keep the existing transport token and statusline
  timer. Do not start a second animation or render reasoning paragraphs.
  Keep the source peek or card readable during expansion or escalation.
  Replace its secondary status with the waiting line until data arrives.
* Coalesce stream paints to at most one per 80 ms, flush the first
  answer and final response immediately. Keep only the newest full text
  per pending paint. After first content, grow width and height only
  as needed up to the class caps. Keep the chosen side and nearest edge
  fixed while it fits. If it stops fitting, center once for the rest of
  the stream. Refit exactly on completion. Preserve a manually scrolled
  view across deltas and completion. Otherwise keep the answer at the
  top. Never chase the last token. Until completion offer close only.
* Check the request ID, window, owner, view generation and live policy
  on every deferred write. Closing or superseding a pending view
  invalidates queued paints and cancels its active handle where supported.
  Ignore late callbacks even if a different view reuses the same window.
  A policy change uses the existing scrub path, including cached text
  and previews. Never make a second request during layout or reopen.
* On empty success show `No answer returned. Run the request again.`
  On a transport error put the sanitized reason and retry instruction
  first. Clear apply and follow-up actions on this error view. Failed
  C# expansion keeps the local peek with `Expansion failed. Press e to retry.`
  only if retry remains permitted. Keep denial and offline reasons
  specific. Never show withheld content as an error detail.

### First screen at 80 by 24

The numbers below budget **wrapped rows**, including syntax, blank
lines and notices. They specify the order and typical maximum for each
part of the first screen. Omit absent parts without padding. Let short
parts release space to the next part. Keep the full authorized remainder
in reading order below the viewport. A long paragraph may continue
there. Move optional metadata after essential content when space runs
out. No summary request, extra inference or invented diagnosis.

| Read | First-screen allocation | First useful row |
|---|---|---:|
| Micro Here, question, commit | 1 direct answer or subject, 3 explanation or body, 2 caveat | 1 |
| Micro hover or local docs | 2 signature, 3 summary, 1 type or catalog status | 1 |
| Simple Ask, follow-up, Explain/Fix | 2 diagnosis or answer, 5 correction or example, 2 explanation, 1 reference | 1 |
| Simple L1–L2 card | 3 question or clue, 5 setup or current variation, 1 notice, 1 status | 1 |
| Simple index | 1 state and count, 1 manifest, 1 offline state, up to 7 path | 1 |
| Medium generated code or explanation | 2 lead, 8 code, 3 rationale, 1 citation | 1 |
| Medium Mentor | 2 finding and fix, 6 evidence, 4 next steps, 2 permitted references | 1 |
| Medium passage | 1 source and section, 11 excerpt, 2 revision and verified reference | 2 |
| Medium Coach L3–L5 | 2 clue or mechanism, 5 sketch, 1 status, 1 source, 4 excerpt, 1 reference | 1 |
| Medium expanded C# docs | 2 quick start, 2 signature, 5 example, 4 comparison, 1 type | 1 |
| Complex long answer or refactor | 2 lead, 12 implementation, 4 explanation or cautions | 1 |
| Complex staged review | 3 question, 1 location, 10 additions, 1 remaining count, 1 notice, 2 status | 1 |
| Complex apply preview | 1 hunk header, up to 17 diff rows. Insert starts with code. | 1 for range, first edit by 5 on ordinary unwrapped context |
| Complex ledger | 1 seven-day result, 1 column header, 12 ranked rows, 4 secondary totals | 1 |
| Complex keys | 8 Coach bindings, 7 Mentor bindings, 3 first local actions | 1 |

For micro through complex reads, the first 6, 10, 14 or 18 rows
respectively need zero scrolling.
In an oversized diff, position the first changed line at the top if
wrapped context would hide it. Preserve the header and earlier lines
above for PageUp. For an unstructured provider reply, the guarantee
covers the first substantive text. No renderer can guarantee the
semantic quality or location of a fix buried in arbitrary prose.
Use the following ordering rules and test with known payloads.

#### AI result and proposal

Ask for the answer or root cause in the first sentence, then the fix,
then prevention. For plain Explain put the goal before mechanics and
gotchas. Keep test and docstring code-only instructions, refactor's
one complete block first and commit's subject first. Never prepend a
recap. For free-form answers skip leading empty rows, a standalone
workflow heading and an exact echo of the typed question. Recognize
only the labels `Answer`, `Diagnosis`, `The Fix`, `Architecture` and the
current workflow name after trimming Markdown heading, numbering,
emphasis and trailing punctuation. Strip a label-only line when a
payload follows. Preserve unknown prose and section order except for
the labeled fix below. Display the contents of complete fences as code
without delimiter rows.
Mark an unmatched fence as incomplete and keep its text readable.

Never echo linked implementation, the surrounding context window or
a whole source file as a header. Treat a verbatim source echo as an
excerpt only when it matches the captured selection exactly and a
distinct answer follows.
Show the answer first. Allow up to three rows for this excerpt before
secondary details and keep the remaining selected text after them.
Use `PgDn more` on overflow. Preserve whole source lines. If the first
line alone exceeds three rows, put the entire excerpt after details.
Without a selection omit the source excerpt. Keep proposed code intact. The
first screen shows as much as fits. The same footer points to the
rest. In a fix, render the first complete corrective block immediately
after the diagnosis when the provider explicitly labels it `The Fix`.
Keep the remaining explanation below it. A 200-line proposal retains
all 200 logical code lines.

Keep raw response text for follow-up and `apply.offer`. Use the captured
target only. Advertise preview for a valid insert or a complete,
unambiguous replacement candidate. Use `r scratch` for generated tests.
Keep partial, ambiguous, stale and targetless requests subject to the
current refusal checks. Never advertise apply on a general question
or commit. Show the actual diff immediately, with no Markdown key row.
Keep `a` as explicit single-use confirmation, `y` as full proposal yank,
and close as cancellation. Recheck origin, tick, binding, policy and
preview state. Preserve one undo step and the existing scratch route.

#### Coach and staged review

Use `Coach L1` or `Review 2/5  L1` in the top border. At L3+ include
the allowed level ceiling and, for a nonpredictive rule, its ID if it
fits. Treat every field, including compact titles, notices and sizing
inputs, as subject to the same disclosure rules as the body.

```text
top     Coach L1
body    Before running  What count does each caller variable see on
        return? Which line could change your answer? What single
        observation would make you change your mind?
        Two caller variables (first and alias) point to the same
        Shipment with Count = 4. A method takes an ordinary Shipment
        parameter, increments its Count, and then assigns a different
        Shipment with Count = 20 to that parameter.
        Study  L1  Max L1  Unobserved  No check
bottom  a predict  n hint  v check  d doc  k capture  x dismiss  q close
```

This layout uses the first exercise in `lua/coach/rules.lua:559-561`.
Keep the complete current task. Lead a new stage with its prediction
prompt, followed by the change for that stage. After commitment lead
with the current check, then keep the prediction question and setup
for reference. After a
recorded observation lead with the locked first verdict and next task.
Keep execution separate from prediction match. At L2 lead with the clue.
At L3+ lead with the permitted mechanism or code. Put the rule title,
curriculum and verified references below it. Show the mode, level,
maximum viewed, assistance and last check in one compact status line.
Move extra detail below it. Place a blocking notice first and a success
notice just after the current task. Clear transient notices on the next
user action.

Before L3 omit rule identity, topic, rubric, citations, blind-spot marks
and later variants. Never disclose a stage check before commitment.
Keep private answers out of the rendered buffer. Respect study's L3
limit or approved L4 skeleton, the attempt or skip gates, work-only
confirmed L5 even on cache hits, and the monotonic history. Preserve
the existing actions including `!` as a legacy alias for `f`. Hint
`c` only after commitment with a next case, `f` only in work mode and
`r` only for an available work L5 response. Keep `d` policy-gated,
`x` scoped and `k` silent apart from a neutral result in the parent.
For capture, report success only after a successful write. Keep
locked concepts and pre-L3 notices free of revealing labels.

In staged review, show the question or current clue, then
`Exporter.cs  line 42  staged`. Put the primary added line first in
the preview when available. Start the contiguous slice there, otherwise
at the first addition. Include at most 10 display rows of additions,
never split a source line to meet that limit. If the first line alone
overflows, keep it complete and scroll. Prefix only these lines with
their staged line numbers. Count omitted additions on both sides.
Show `12 more added lines. Enter opens the file.` with the actual count.
Retain rename, CRLF, total hunks and extra findings after the excerpt.
Keep `j` and `p` for next and previous, `]` and `[` as aliases, `n` up to
L3, `a` and `v` for prediction and check, `k` capture, `d` docs, `x`
dismiss and `s` metadata handoff. Enter opens the matching worktree line
or the existing read-only staged view on mismatch. Never apply a hunk
from the review window.

#### Ledger and keys

Lead with real seven-day totals, for example
`7 days  6 self-solved  2 guided  1 needed an answer`. Then show
`Rule  Habit  7d  30d  Self  Blind spot` and the existing ranking.
Use one space between columns. Size numeric columns to their widest
value or label. Write `yes` for a blind spot and `-` for missing data.
If the row cannot fit, move the habit to an indented continuation,
then let the rule wrap. Format against the class cap before measuring
the widest row.
Keep the first rule adjacent to the summary.
Place remaining totals, mode, quiet state and full log path last.
Keep `d` bound to the top rule only when it has a doc. For an empty
ledger lead with `No events yet. Save a C# file to begin tracking.`

For `:CoachKeys`, generate one short binding and verb per line in
table order. Start with `<leader>mc  Open card or practice`. Show Coach
then Mentor, then local actions grouped by view. List modes, aliases,
layer hints and the single owner after the short list. Keep bindings
as searchable literal text. Preserve headless print and the one-off
fallback. Do not put a Markdown table or an edit instruction above
the first binding.

#### Mentor and C# reference

For Mentor questions lead with the answer. For diagnostics lead with
the affected line and correction. For a review lead with the first
finding and its remedy. Keep generated references in the answer as
text. The up-to-three chunks retrieved for a model prompt are private
context. They grant no passage display rights. Preserve the guarded
`r` handler even when its hint is suppressed.

A passage view starts with one compact source line, for example
`Parameters  § Passing references`, then the excerpt without a repeated
heading or quote prefix. If needed, ellipsize each half to fit half of
`W-3` cells, rounding down. Keep full source, section ID, revision and
a verified reference after the excerpt. Use the same order for the
single inline card citation. Keep the existing UTF-8-safe excerpt
limit of 400 bytes by default plus its truncation marker. Never expand
into the unfiltered chunk. Recheck origin, attempt or skip, explicit
L3, scope, expiry, stage, manifest revision and lock/spoiler flags
before display and reopen. Keep static practice when retrieval fails.
Preserve the Studio direction at prove stage. Index info starts with
status and chunk count, then manifest revision, offline state and path.
Keep `b` for rebuild, and the headless notification branch.

For C# use `C#  Any` in the title. Lead with Roslyn's signature and XML
summary, followed by the containing type and verified catalog label.
With no hover lead with `No local summary. Attach Roslyn and try again.`
Keep a verified doc available independently. Show the `d` hint only for a usable
verified URL. Offer `e` only for permitted personal work while online.
On a permitted cached expansion follow the existing direct render
path. On expansion use `C#  Any  Expanded` and render `quickStart`,
`mostCommon`, first example, comparison, remaining patterns, groups
with signatures, summaries, parameters and returns, then type metadata
and references. Omit missing fields. If no quick start exists use the
first available signature or summary. For comparison use one signature
per line and its use case and performance on the next line. Keep `t`
for a nonempty comparison. Toggle in place and preserve the current
item, falling back to the preceding example if the item disappears.

Display a short verified label once. Keep the complete approved URL
in the backing data for the existing open action. For references with
no open action print the verified URL once at the end. Never open
model URLs, guess a slug, search for a symbol remotely or persist
hover text. Keep `vim.ui.open` behind the existing checks.

#### LSP and diagnostics

Treat the configured `textDocument/hover` handler as a read-only
one-off. Trim empty lines and show the first signature or description
immediately. Ignore stale results for another source buffer. Keep the
current focusable hover behavior, wipe on close and restore the caller.
Apply this only where the handler runs. Do not replace other clients'
hover entry points or enable Noice.

Leave `ld` on `vim.diagnostic.open_float`. Keep `gj` and `gk` severity
filtering, centering and native cursor diagnostics. Native peeks leave
the editor focused on first display and dismiss on movement. Keep native
focus and dismissal if re-entered. No new global close keys. There is
no local size override for these peeks. Keep inline diagnostics inline
and leave signature position, active parameter, rounded border and
existing `<M-x>` toggle with `lsp_signature`. The helper caps and
close actions apply only to owned windows. See the
[0.10.4 diagnostic options](https://github.com/neovim/neovim/blob/v0.10.4/runtime/doc/diagnostic.txt#L345-L363).

### Implementation map for the next pass

Use `opts.class` and `opts.max_class` for the first and last reader
classes. Default unclassified reads to micro through complex.
Pass `opts.source` with window, buffer and captured endpoints,
`opts.kind` for prose, mixed, code or diff, `opts.question` for the
short user request and `opts.hints` as ordered key and verb pairs.
Keep existing title, focus, close, mapping and return contracts.
Treat an explicit legacy ratio without a class as an additional upper
bound. A supplied class takes precedence. Keep layout state per window
and raw data with its current owner.

| File and current lines | Change |
|---|---|
| `lua/utils/ui-helpers.lua:19-59,72-183,253-316` | Share one fit and placement function between `manager.open` and both branches of `manager.show`. Add `manager.reflow()` for pure layout updates without incrementing sequence, resetting focus or rebinding. Preserve `prev_win`, `preserve_prev_win`, `scroll_to_top` and `on_close`. |
| `lua/utils/ui-helpers.lua:185-250,332-440,509-595` | Keep stable dispatchers. Use the same geometry and focus restoration in `create_floating_window` and `show_markdown`. Preserve `buf, win` returns. Add the prompt helper and resize registry. Capture normalized bounds before visual exit. |
| `lua/ai-tools.lua:19-36,104-165,178-264,270-363` | Replace tail-follow and reasoning block with progress, coalesced fit and answer-first `show_result`. Pass the typed question, content kind, request ID and class through state. Handle close and error separately. |
| `lua/ai-tools.lua:367-445,460-538,553-648,652-769` | Apply response ordering to intent prompts, route free text through the helper, preserve smart selection, direct commit, study redirects, target capture and gated reopen. |
| `lua/utils/ai-apply.lua:323-335,401-410,439-589,629-713` | Fit a read-only diff, move hints to border, preserve `BufWipeout` cancellation, preview checks, scratch and raw fallback. Restore focus on programmatic closes too. |
| `lua/coach/ui.lua:215-293,313-383,456-581` | Forward layout fields through `show_view` to the single Coach manager. Keep shared window and buffer IDs, cancel reveals on switch, guard queued updates and preserve the external UI exit. |
| `lua/coach/ui.lua:617-887,954-1014,1290-1312,1349-1444,1450-1521` | Reorder allowed card content, remove duplicate keys, use private prompts and active hints. Keep practice, confirmations, reducer and study ceiling. |
| `lua/coach/ui.lua:1527-1635,1640-1740` | Share the passage formatter. Render compact totals before ranked rules. Preserve checked URLs. |
| `lua/coach/diff_coach.lua:720-844,846-905,951-1074` | Keep `review_seq` and `view_seq` checks. Fit staged additions around the finding, keep Enter behavior, use private prompts and compact review hints. |
| `lua/coach/init.lua:633-645,712-744`, `lua/coach/capture.lua:554-604,620-640,664-748` | Keep command routing, weekly ledger alias and local capture feedback. No capture form. |
| `lua/coach/keymaps.lua:23-33,36-245,247-313,345-454`, `lua/plugins/wk-groups.lua:4-28` | Keep current globals and aliases. Add Coach prompt actions as table rows with mode, key, label, footer and description. Use `build_local_keymaps` for those actions. Generate the short keys list and remove fallback ratios. Keep which-key group-only. |
| `lua/mentor-rag.lua:1098-1105,1253-1301,1324-1380,1383-1548,1550-1590,1593-1787` | Use shared Coach or existing fallback, including active handlers on fallback. Keep pending state separate from cached results. Pass display fields through `write_mentor_lines`. Reuse the authorization path on retrieval toggle. |
| `lua/plugins/csharp-docs.lua:278-325,328-460,464-597,601-702` | Forward class and hints through both `render_window` paths. Reorder `format_result` and `show_lsp_first_docs`. Keep opt-in, cache, stale-request and URL checks. |
| `lua/plugins/ui-fixes.lua:3-35`, `lua/plugins/ui-enhancements.lua:59-91`, `lua/config/keymaps.lua:5-18` | Pass hover class and `modifiable=false` to the helper. Leave native diagnostics, inline text and signature ownership unchanged. |

### Acceptance tests for the implementation

Register `tests/suites/popups.lua` in `tests/run.lua:32-38`. Use the
offline harness and fake transports. Exercise real windows in headless
Neovim. For index and keys test the formatting and shared display path
directly, plus the separate no-UI branches. Inject prompt answers at
the new helper boundary in suites that currently stub `vim.ui.input`.
Keep testing `vim.ui.select` independently. Run
`nvim -l tests/run.lua popups`, then `nvim -l tests/run.lua` on the API
floor and the full profile's Neovim version. The compatibility profile
omits some plugins. Test the local controllers directly without loading
a plugin manager (`lua/config/lazy_profiles.lua:12-25`).

1. Save and restore grid options in teardown. Set `cmdheight=1`.
   For all three grids assert the cap table, measured width and height,
   border-inclusive containment and position with
   `nvim_win_get_config`, `nvim_win_get_width` and `nvim_win_get_height`.
   Check both helper paths. At 80×24 the 28-cell example is 28×1,
   outer 30×3. With zero-based cursor (row 8, column 12) its top left
   is (9,11). At row 20 it flips to (17,11). A 200-line refactor
   with 90-cell code lines ends at 76×18, 90×22 and 90×30.
2. Verify exact width, one-cell overflow, multiple paragraphs, CRLF,
   tabs, combining marks, wide CJK text, a long URL, multiline JSON
   examples and a reversed visual selection. Compare height with
   `nvim_win_text_height`. For every typical fixture assert the final
   required line fits using the measured height through that line,
   `winsaveview().topline` and `skipcol` inside the target window.
   Check the actual answer or correction text, not just cursor row 1.
3. Exercise blank, one-line, three-line and ten-line questions at
   80×24 and 100×30. Expect heights 1, 1, 3 and 4 for short lines.
   Type a literal `q`, insert a newline with Tab, paste, delete, submit
   and cancel at both prediction steps. Assert one callback, no input
   left behind, correct origin, no history, no attempt on cancel and
   no extra request for smart routing.
4. Feed reasoning, first content, a long stream and a shorter final
   response. Verify progress occupies one row, manual scroll survives,
   and an untouched answer opens at the top. Resize 120×40 to 80×24
   and back using `VimResized`. Check prompt text, view, anchor, window
   and buffer IDs, no additional calls and no stale resize callbacks.
   Close midstream, supersede a request and switch roots before delivery.
   Assert no reopen, secret in chrome or stale apply.
5. Cycle card, review, ledger, keys, Mentor, retrieval and docs in one
   shared window. Check active mappings and hints after each transition,
   narrow footer fit, both close keys and exact focus return. Exercise
   fallback managers, partial staging, table toggle, missing hover,
   empty ledger, expired passage, stale manifest, offline mode and a
   denied L5. Verify the actual hover handler with a synthetic result.
6. Retain the behavior checks in `tests/suites/shipment.lua:188-230`,
   `entrypoints.lua:305-306`, `retrieval.lua:547-580` and
   `review.lua:473-538,705-716` in that directory. Replace assertions
   tied to old Markdown markers with checks for mode, question order,
   source count, verified destination and visible key meanings.
   Inspect title, body and footer for spoilers. Keep the existing
   privacy, no-inference, apply, transport and focus tests. A compact
   display must never change a byte of a confirmed proposal.
