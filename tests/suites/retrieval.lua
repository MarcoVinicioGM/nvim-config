-- tests/suites/retrieval.lua
-- P16 retrieval suite: Return one source in the card.
-- Verifies:
--   * Filter by authorized section BEFORE TF-IDF (locked paragraph with highest score never appears)
--   * Shared-guide w01 vs w02 isolation and fail-closed unlisted sections
--   * Unicode (UTF-8) preserved in clean_text, chunking, tokenization, truncation, and card rendering
--   * Zero free reveal via mR, stale cache, revision/scope change, root switch, or reopen
--   * Explicit L3 after an attempt returns ONE eligible section and source, routed through ladder
--   * Missing manifest, zero matches, missing books, offline/plane mode, Prove stage, and v1 context
--     all still permit the static exercise with ZERO AI/HTTP calls
--   * Single reusable Coach window for mentor/retrieval/docs; csharp-docs routes disclosures via ladder
--   * P15 optional `learning` context sanitization strips free text and coach_mode_hint

local M = {}

local function write_file(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "wb"))
  fd:write(content)
  fd:close()
end

local function close_all_floats()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) then
      local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
      if ok and type(cfg) == "table" and type(cfg.relative) == "string" and cfg.relative ~= "" then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
  end
end

local function make_buf(path, lines, ft)
  write_file(path, table.concat(lines, "\n") .. "\n")
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, path)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  if ft then
    vim.bo[buf].filetype = ft
  end
  return buf
end

local function count_occurrences(haystack, needle)
  local count = 0
  local pos = 1
  while true do
    local s, e = haystack:find(needle, pos, true)
    if not s then
      break
    end
    count = count + 1
    pos = e + 1
  end
  return count
end

local function setup_env(ctx, tag)
  local policy = require("coach.policy")
  local ladder = require("coach.ladder")
  local ledger = require("coach.ledger")
  local mentor = require("mentor-rag")
  local coach_ui = require("coach.ui")
  local ai_cfg = require("config.ai")

  close_all_floats()
  ctx.http.reset()
  policy.reset()
  policy.set_plane_mode(false)
  ladder.reset_state_for_tests()
  mentor.reset_state_for_tests()
  coach_ui.close_card()
  package.loaded["coach.bridge"] = nil

  local base = ctx.storage.path("p16_" .. tag)
  local study = vim.fs.joinpath(base, "study_lab")
  local work = vim.fs.joinpath(base, "work_proj")
  local books = vim.fs.joinpath(base, "mentor-textbooks")
  local data_dir = vim.fs.joinpath(base, "data")
  vim.fn.mkdir(study, "p")
  vim.fn.mkdir(work, "p")
  vim.fn.mkdir(books, "p")
  vim.fn.mkdir(data_dir, "p")
  write_file(vim.fs.joinpath(study, ".coach-study"), "study\n")

  policy.set_personal_roots({ study, work })
  ledger.set_path(vim.fs.joinpath(data_dir, "events.jsonl"))
  mentor.set_textbook_dir(books)
  mentor.set_index_path(vim.fs.joinpath(data_dir, "mentor-rag-index.json"))
  mentor.set_manifest_path(vim.fs.joinpath(books, "manifest.json"))

  -- Guard zero AI calls inside call_ai too.
  local ai_calls = {}
  local orig_call_ai = ai_cfg.call_ai
  ai_cfg.call_ai = function(opts)
    table.insert(ai_calls, opts)
    error("Unexpected AI call during P16 retrieval test: " .. tostring(opts and opts.operation))
  end

  local orig_notify = vim.notify
  local notifications = {}
  vim.notify = function(msg, level, opts)
    table.insert(notifications, { msg = tostring(msg), level = level, opts = opts })
  end

  local function cleanup()
    ai_cfg.call_ai = orig_call_ai
    vim.notify = orig_notify
    policy.set_plane_mode(false)
    coach_ui.close_card()
    mentor.reset_state_for_tests()
    close_all_floats()
  end

  return {
    base = base,
    study = study,
    work = work,
    books = books,
    data_dir = data_dir,
    manifest_path = vim.fs.joinpath(books, "manifest.json"),
    index_path = vim.fs.joinpath(data_dir, "mentor-rag-index.json"),
    ai_calls = ai_calls,
    notifications = notifications,
    cleanup = cleanup,
  }
end

local function write_book_and_manifest(env, book_name, content, manifest)
  write_file(vim.fs.joinpath(env.books, book_name), content)
  write_file(env.manifest_path, vim.json.encode(manifest))
end

M.tests = {
  {
    name = "locked_paragraph_highest_score_never_appears",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "locked_top")
      local mentor = require("mentor-rag")

      local LOCKED_CANARY = "LOCKED_SECRET_ANSWER_KEY_999"
      local UNLISTED_CANARY = "UNLISTED_SECTION_LEAK_777"
      local W02_CANARY = "W02_BOUNDS_SECTION_ONLY_555"

      local book = table.concat({
        "# Reference Parameter Copying",
        "",
        "Passing a reference parameter by value copies the reference slot while both variables still point to the same Shipment object.",
        "",
        "# Answer Key Spoiler",
        "",
        "reference parameter value Shipment Shipment Shipment Shipment Shipment " .. LOCKED_CANARY,
        "",
        "# Array Bounds Check",
        "",
        "Array bounds checking verifies index versus length for w02 runtime exceptions. " .. W02_CANARY,
        "",
        "# Unlisted Draft Section",
        "",
        "reference parameter Shipment draft " .. UNLISTED_CANARY,
      }, "\n")

      local manifest = {
        schema_version = 1,
        revision = "r7",
        resources = {
          ["book1-ch02-guide.md"] = {
            resource_id = "res-book1-ch02",
            revision = "r7",
            unit_ids = { "w01", "w02" },
            sections = {
              {
                section_id = "sec-params",
                heading = "Reference Parameter Copying",
                unit_ids = { "w01" },
                topic_ids = { "ref-by-value" },
                locked = false,
                spoiler_safe = true,
                doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/keywords/method-parameters",
              },
              {
                section_id = "sec-answer-key",
                heading = "Answer Key Spoiler",
                unit_ids = { "w01" },
                topic_ids = { "ref-by-value" },
                locked = true,
                spoiler_safe = false,
              },
              {
                section_id = "sec-bounds",
                heading = "Array Bounds Check",
                unit_ids = { "w02" },
                topic_ids = { "null-vs-bounds" },
                locked = false,
                spoiler_safe = true,
              },
            },
          },
        },
      }

      write_book_and_manifest(env, "book1-ch02-guide.md", book, manifest)
      local idx, idx_err = mentor.index_textbooks()
      A.truthy(idx ~= nil and idx_err == nil, "index_textbooks succeeded")

      local res = mentor.retrieve_authorized(
        "reference parameter value Shipment",
        { unit_id = "w01", topic_id = "ref-by-value", revision = "r7", stage = "build" },
        { top_k = 5 }
      )
      A.truthy(res.ok, "authorized w01 section returned")
      A.eq(#res.chunks, 1, "only the single authorized w01 section entered scoring")
      A.eq(res.chunk.section_id, "sec-params", "returned eligible section_id")
      A.eq(res.chunk.source, "book1-ch02-guide.md", "returned eligible source")
      A.falsy(res.chunk.text:find(LOCKED_CANARY, 1, true), "locked highest-score paragraph never appears")
      A.falsy(res.chunk.text:find(UNLISTED_CANARY, 1, true), "unlisted section fails closed")
      A.falsy(res.chunk.text:find(W02_CANARY, 1, true), "w02 section excluded from w01 query")
      A.eq(res.filtered_out_count, 3, "locked, unlisted, and w02 chunks filtered BEFORE TF-IDF")
      A.eq(#env.ai_calls, 0, "zero AI calls")
      A.eq(#ctx.http.http_calls, 0, "zero HTTP calls")

      env.cleanup()
    end,
  },

  {
    name = "unicode_preserved_in_chunking_tokenization_and_excerpt",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "unicode")
      local mentor = require("mentor-rag")

      local raw = "Café — naïve résumé über Straße → 参照渡し\007"
      local cleaned = mentor._clean_text(raw)
      A.match(cleaned, "Café", "accented Latin preserved")
      A.match(cleaned, "—", "em-dash preserved")
      A.match(cleaned, "→", "arrow preserved")
      A.match(cleaned, "参照渡し", "CJK preserved")
      A.falsy(cleaned:find("\007", 1, true), "control byte stripped")

      local tokens = mentor._tokenize("Café résumé 参照渡し ok")
      local tok_set = {}
      for _, t in ipairs(tokens) do
        tok_set[t] = true
      end
      A.truthy(tok_set["café"], "Unicode token café preserved")
      A.truthy(tok_set["résumé"], "Unicode token résumé preserved")
      A.truthy(tok_set["参照渡し"], "CJK token preserved")
      A.falsy(tok_set["ok"], "short 2-char ASCII token filtered as before")

      local book = table.concat({
        "# Café und 参照渡し",
        "",
        "Bei Café-Bestellungen zeigt die naïve Prüfung — über Straße → 参照渡し — ob dieselbe Instanz verändert wird. Café und 参照渡し erklären résumé Details sauber und eindeutig über mehrere Zeilen ohne Verlust von Sonderzeichen.",
      }, "\n")
      local manifest = {
        schema_version = 1,
        revision = "r1",
        resources = {
          ["unicode-guide.md"] = {
            resource_id = "res-unicode",
            revision = "r1",
            unit_ids = { "w01" },
            sections = {
              {
                section_id = "sec-unicode",
                heading = "Café und 参照渡し",
                unit_ids = { "w01" },
                topic_ids = { "ref-by-value" },
                locked = false,
                spoiler_safe = true,
              },
            },
          },
        },
      }
      write_book_and_manifest(env, "unicode-guide.md", book, manifest)
      mentor.index_textbooks()

      local res = mentor.retrieve_authorized(
        "café 参照渡し",
        { unit_id = "w01", topic_id = "ref-by-value", revision = "r1" },
        { max_excerpt_chars = 95 }
      )
      A.truthy(res.ok, "Unicode query matches UTF-8 section")
      A.match(res.chunk.heading, "Café", "heading preserves UTF-8")
      A.match(res.chunk.heading, "参照渡し", "heading preserves CJK")
      A.match(res.chunk.text, "Café", "excerpt preserves accented text")
      A.match(res.chunk.text, "—", "excerpt preserves em-dash")
      -- Verify truncation left valid UTF-8 (vim.str_utfindex succeeds without error).
      local ok_utf, utf_pos = pcall(vim.str_utfindex, res.chunk.text)
      A.truthy(ok_utf and type(utf_pos) == "number", "truncated excerpt stays valid UTF-8")
      A.eq(#env.ai_calls, 0, "zero AI calls")

      env.cleanup()
    end,
  },

  {
    name = "no_free_reveal_via_mR_stale_cache_or_reopen",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "no_free_reveal")
      local policy = require("coach.policy")
      local ladder = require("coach.ladder")
      local mentor = require("mentor-rag")
      local coach_ui = require("coach.ui")

      local SECRET = "EXCERPT_SENTINEL_R7"
      local book = table.concat({
        "# Passing References",
        "",
        "Shipment reference parameter copy mechanism explained cleanly. " .. SECRET,
      }, "\n")
      local manifest_r7 = {
        schema_version = 1,
        revision = "r7",
        resources = {
          ["guide.md"] = {
            resource_id = "res-guide",
            revision = "r7",
            unit_ids = { "w01" },
            sections = {
              {
                section_id = "sec-params",
                heading = "Passing References",
                unit_ids = { "w01" },
                topic_ids = { "ref-by-value" },
                locked = false,
                spoiler_safe = true,
              },
            },
          },
        },
      }
      write_book_and_manifest(env, "guide.md", book, manifest_r7)
      mentor.index_textbooks()

      local study_buf = make_buf(vim.fs.joinpath(env.study, "Lab.cs"), {
        "class Lab { void Run() {} }",
      }, "cs")
      local other_buf = make_buf(vim.fs.joinpath(env.work, "Other.cs"), {
        "class Other { void Run() {} }",
      }, "cs")
      vim.api.nvim_set_current_buf(study_buf)
      local origin = policy.capture_origin({ bufnr = study_buf })

      local ep = ladder.new_episode({
        rule_id = "COACH_REF_BY_VALUE",
        bufnr = study_buf,
        project_root = env.study,
        canonical_root = env.study,
        mode = "study",
        lnum = 0,
        end_lnum = 0,
      })
      ep._retrieval_scope = { unit_id = "w01", topic_id = "ref-by-value", revision = "r7", stage = "build" }
      ladder.register_episode(study_buf, ep)

      -- 1. mR BEFORE any retrieval -> refused
      local ok0, err0 = mentor.show_retrieved({ episode = ep })
      A.falsy(ok0)
      A.eq(err0, "nothing_retrieved")

      -- 2. retrieve_for_card BEFORE attempt -> refused
      local r_no_try = mentor.retrieve_for_card({
        episode = ep,
        rule = require("coach.rules").get("COACH_REF_BY_VALUE"),
        origin = origin,
        explicit_l3 = true,
      })
      A.falsy(r_no_try.ok)
      A.eq(r_no_try.reason, "requires_attempt_or_skip")

      -- 3. Commit attempt, but still at L1 (no explicit L3) -> refused
      ladder.reduce(ep, { type = "attempt", has_prediction = true, has_mechanism = true, mode = "study", origin = origin })
      local r_l1 = mentor.retrieve_for_card({
        episode = ep,
        rule = require("coach.rules").get("COACH_REF_BY_VALUE"),
        origin = origin,
      })
      A.falsy(r_l1.ok)
      A.eq(r_l1.reason, "requires_explicit_l3")

      -- 4. Explicit L3 after attempt -> succeeds once
      ladder.reduce(ep, { type = "escalate", level = 3, mode = "study", origin = origin })
      local r_ok = mentor.retrieve_for_card({
        episode = ep,
        rule = require("coach.rules").get("COACH_REF_BY_VALUE"),
        origin = origin,
        explicit_l3 = true,
        scope = ep._retrieval_scope,
      })
      A.truthy(r_ok.ok, "L3 after attempt returns one eligible source")

      -- mR works ONLY while scope/revision/origin match and episode passed L3+attempt
      local mr_ok = mentor.show_retrieved({ episode = ep, scope = ep._retrieval_scope })
      A.truthy(mr_ok, "mR renders authorized single source inside Coach window")
      A.truthy(coach_ui.is_window_open("retrieval"), "mR uses single shared Coach window")

      -- 5. Bump manifest revision r7 -> r8: stale mR and toggle_window reopen MUST refuse & scrub!
      local manifest_r8 = vim.deepcopy(manifest_r7)
      manifest_r8.revision = "r8"
      manifest_r8.resources["guide.md"].revision = "r8"
      manifest_r8.resources["guide.md"].sections[1].revision = "r8"
      write_file(env.manifest_path, vim.json.encode(manifest_r8))

      local mr_stale, mr_stale_err = mentor.show_retrieved({ episode = ep, scope = ep._retrieval_scope })
      A.falsy(mr_stale, "mR refuses stale cache after manifest revision bump")
      A.eq(mr_stale_err, "stale_cache")
      local tog_stale = mentor.toggle_window()
      A.falsy(tog_stale, "toggle_window refuses stale retrieval reopen")
      A.falsy(table.concat(mentor._get_buffer_lines(), "\n"):find(SECRET, 1, true), "stale excerpt scrubbed")

      -- 6. Reopen card after section becomes locked -> zero SECRET leak!
      local manifest_locked = vim.deepcopy(manifest_r7)
      manifest_locked.resources["guide.md"].sections[1].locked = true
      manifest_locked.resources["guide.md"].sections[1].spoiler_safe = false
      write_file(env.manifest_path, vim.json.encode(manifest_locked))

      coach_ui.open_card(ep)
      local card_text = table.concat(coach_ui._get_card_lines(), "\n")
      A.falsy(card_text:find(SECRET, 1, true), "reopening card after lock never leaks cached excerpt")

      -- 7. Restore unlocked manifest r7, re-retrieve, then switch root -> mR refused!
      coach_ui.close_card()
      vim.api.nvim_set_current_buf(study_buf)
      write_file(env.manifest_path, vim.json.encode(manifest_r7))
      local r_ok2 = mentor.retrieve_for_card({
        episode = ep,
        rule = require("coach.rules").get("COACH_REF_BY_VALUE"),
        origin = origin,
        explicit_l3 = true,
        scope = ep._retrieval_scope,
      })
      A.truthy(r_ok2.ok)
      vim.api.nvim_set_current_buf(other_buf)
      local mr_other = mentor.show_retrieved({ episode = ep, scope = ep._retrieval_scope })
      A.falsy(mr_other, "mR refuses across switched project root")
      A.falsy(table.concat(mentor._get_buffer_lines(), "\n"):find(SECRET, 1, true), "cross-root excerpt scrubbed")

      -- 8. Unverified raw episode at L1 calling mR directly cannot bypass ladder
      vim.api.nvim_set_current_buf(study_buf)
      local r_ok3 = mentor.retrieve_for_card({
        episode = ep,
        rule = require("coach.rules").get("COACH_REF_BY_VALUE"),
        origin = origin,
        explicit_l3 = true,
        scope = ep._retrieval_scope,
      })
      A.truthy(r_ok3.ok)
      local fresh_ep = ladder.new_episode({
        rule_id = "COACH_REF_BY_VALUE",
        bufnr = study_buf,
        project_root = env.study,
        canonical_root = env.study,
        mode = "study",
        lnum = 0,
        end_lnum = 0,
      })
      local mr_fresh, mr_fresh_err = mentor.show_retrieved({ episode = fresh_ep, scope = ep._retrieval_scope })
      A.falsy(mr_fresh, "mR refuses free reveal on fresh episode without attempt")
      A.eq(mr_fresh_err, "requires_attempt_or_skip")

      A.eq(#env.ai_calls, 0, "zero AI calls")
      A.eq(#ctx.http.http_calls, 0, "zero HTTP calls")
      vim.api.nvim_buf_delete(study_buf, { force = true })
      vim.api.nvim_buf_delete(other_buf, { force = true })
      env.cleanup()
    end,
  },

  {
    name = "explicit_l3_after_attempt_returns_one_source_and_section",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "l3_one_source")
      local policy = require("coach.policy")
      local ladder = require("coach.ladder")
      local ledger = require("coach.ledger")
      local mentor = require("mentor-rag")
      local coach_ui = require("coach.ui")

      local book = table.concat({
        "# Reference Copy Basics",
        "",
        "Passing a reference by value copies the reference to the same Shipment object. Both caller variables see the mutation.",
        "",
        "# Reassignment Detail",
        "",
        "Assigning a new Shipment inside the method rebinds only the callee reference parameter when ref is omitted.",
      }, "\n")
      local manifest = {
        schema_version = 1,
        revision = "r7",
        resources = {
          ["book1-ch02-guide.md"] = {
            resource_id = "res-book1-ch02",
            revision = "r7",
            unit_ids = { "w01" },
            sections = {
              {
                section_id = "sec-ref-copy",
                heading = "Reference Copy Basics",
                unit_ids = { "w01" },
                topic_ids = { "ref-by-value" },
                locked = false,
                spoiler_safe = true,
                doc_url = "https://learn.microsoft.com/en-us/dotnet/csharp/language-reference/keywords/method-parameters",
              },
              {
                section_id = "sec-rebind",
                heading = "Reassignment Detail",
                unit_ids = { "w01" },
                topic_ids = { "ref-by-value" },
                locked = false,
                spoiler_safe = true,
              },
            },
          },
        },
      }
      write_book_and_manifest(env, "book1-ch02-guide.md", book, manifest)
      mentor.index_textbooks()

      local study_buf = make_buf(vim.fs.joinpath(env.study, "ShipmentLab.cs"), {
        "class ShipmentLab { void Apply(Shipment s) {} }",
      }, "cs")
      vim.api.nvim_set_current_buf(study_buf)
      local origin = policy.capture_origin({ bufnr = study_buf })

      local ep = ladder.new_episode({
        rule_id = "COACH_REF_BY_VALUE",
        bufnr = study_buf,
        project_root = env.study,
        canonical_root = env.study,
        mode = "study",
        lnum = 0,
        end_lnum = 0,
      })
      ep._retrieval_scope = { unit_id = "w01", topic_id = "ref-by-value", revision = "r7", stage = "build" }

      -- L1 open: zero source excerpt
      coach_ui.open_card(ep)
      local l1_text = table.concat(coach_ui._get_card_lines(), "\n")
      A.falsy(l1_text:find("### Source Excerpt", 1, true), "no source excerpt at L1")
      A.falsy(ep.disclosed_docs, "no docs/passage disclosure at L1")

      -- Commit attempt & open L2: still zero source excerpt
      ladder.reduce(ep, { type = "attempt", has_prediction = true, has_mechanism = true, mode = "study", origin = origin })
      ladder.reduce(ep, { type = "escalate", level = 2, mode = "study", origin = origin })
      coach_ui.open_card(ep)
      local l2_text = table.concat(coach_ui._get_card_lines(), "\n")
      A.falsy(l2_text:find("### Source Excerpt", 1, true), "no source excerpt at L2")
      A.falsy(ep.disclosed_docs, "no docs/passage disclosure at L2")

      -- Explicit L3 request after attempt -> ONE eligible section and source, routed through ladder!
      local res = coach_ui.request_card_source(ep, {
        origin = origin,
        scope = ep._retrieval_scope,
        explicit_l3 = true,
      })
      A.truthy(res.ok, "explicit L3 returns source")
      A.eq(#res.chunks, 1, "strictly ONE chunk returned")
      A.eq(res.chunk.source, "book1-ch02-guide.md")
      A.eq(res.chunk.resource_id, "res-book1-ch02")
      A.truthy(res.chunk.section_id == "sec-ref-copy" or res.chunk.section_id == "sec-rebind")

      local l3_text = table.concat(coach_ui._get_card_lines(), "\n")
      A.eq(count_occurrences(l3_text, "### Source Excerpt"), 1, "card displays exactly ONE source excerpt block")
      A.match(l3_text, "book1%-ch02%-guide%.md", "card shows source filename")
      A.match(l3_text, "https://learn%.microsoft%.com/en%-us/dotnet/csharp/language%-reference/keywords/method%-parameters", "card shows checked official link")
      A.eq(ep.assistance, "assisted", "ladder marks assistance=assisted after passage disclosure")
      A.eq(ep.disclosed_docs, true, "ladder records disclosed_docs=true")
      A.truthy((ep.max_level_viewed or 0) >= 3, "max_level_viewed >= 3")

      local events = ledger.read_events()
      A.truthy(#events >= 1, "disclosure event persisted in ledger")
      A.eq(#env.ai_calls, 0, "zero AI calls")
      A.eq(#ctx.http.http_calls, 0, "zero HTTP calls")

      vim.api.nvim_buf_delete(study_buf, { force = true })
      env.cleanup()
    end,
  },

  {
    name = "missing_manifest_zero_matches_missing_books_offline_allow_static_exercise",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "fallbacks")
      local policy = require("coach.policy")
      local ladder = require("coach.ladder")
      local mentor = require("mentor-rag")
      local coach_ui = require("coach.ui")
      local rules = require("coach.rules")

      local study_buf = make_buf(vim.fs.joinpath(env.study, "Static.cs"), {
        "class Static { void Run() {} }",
      }, "cs")
      vim.api.nvim_set_current_buf(study_buf)
      local origin = policy.capture_origin({ bufnr = study_buf })

      local function make_l3_ep()
        local ep = ladder.new_episode({
          rule_id = "COACH_REF_BY_VALUE",
          bufnr = study_buf,
          project_root = env.study,
          canonical_root = env.study,
          mode = "study",
          lnum = 0,
          end_lnum = 0,
        })
        ladder.reduce(ep, { type = "attempt", has_prediction = true, has_mechanism = true, mode = "study", origin = origin })
        ladder.reduce(ep, { type = "escalate", level = 3, mode = "study", origin = origin })
        return ep
      end

      local rule = rules.get("COACH_REF_BY_VALUE")
      local scope = { unit_id = "w01", topic_id = "ref-by-value", revision = "r7", stage = "build" }

      -- 1. Missing manifest -> static exercise still opens cleanly
      local r_man = mentor.retrieve_for_card({ episode = make_l3_ep(), rule = rule, origin = origin, scope = scope, explicit_l3 = true })
      A.falsy(r_man.ok)
      A.eq(r_man.static_only, true)
      A.eq(r_man.reason, "missing_manifest")
      A.truthy(coach_ui.open_card(make_l3_ep()), "card opens with missing manifest")
      A.match(table.concat(coach_ui._get_card_lines(), "\n"), "method%-parameters", "static official link still shown")

      -- 2. Missing books / index (manifest exists, no books/index)
      write_file(env.manifest_path, vim.json.encode({ schema_version = 1, revision = "r7", resources = {} }))
      local r_books = mentor.retrieve_for_card({ episode = make_l3_ep(), rule = rule, origin = origin, scope = scope, explicit_l3 = true })
      A.falsy(r_books.ok)
      A.eq(r_books.static_only, true)
      A.truthy(r_books.reason == "missing_books" or r_books.reason == "missing_index")
      A.truthy(coach_ui.open_card(make_l3_ep()), "card opens with missing books")

      -- 3. Zero matches (manifest + index exist, unrelated text)
      write_book_and_manifest(
        env,
        "unrelated.md",
        "# Cooking Recipes\n\nSourdough starter fermentation requires warm flour and water.",
        {
          schema_version = 1,
          revision = "r7",
          resources = {
            ["unrelated.md"] = {
              resource_id = "res-unrelated",
              revision = "r7",
              unit_ids = { "w01" },
              sections = {
                { section_id = "sec-cook", heading = "Cooking Recipes", unit_ids = { "w01" }, locked = false, spoiler_safe = true },
              },
            },
          },
        }
      )
      mentor.index_textbooks()
      local r_zero = mentor.retrieve_for_card({
        episode = make_l3_ep(),
        rule = rule,
        origin = origin,
        scope = scope,
        explicit_l3 = true,
      })
      A.falsy(r_zero.ok)
      A.eq(r_zero.static_only, true)
      A.eq(r_zero.reason, "zero_matches")
      A.truthy(coach_ui.open_card(make_l3_ep()), "card opens with zero matches")

      -- 4. Offline / plane mode with no books -> static exercise still works, zero AI/HTTP
      policy.set_plane_mode(true)
      -- Re-capture origin after policy_version bump triggered by plane mode toggle.
      local plane_origin = policy.capture_origin({ bufnr = study_buf })
      mentor.set_textbook_dir(vim.fs.joinpath(env.base, "no-such-books"))
      mentor.set_index_path(vim.fs.joinpath(env.base, "no-such-index.json"))
      mentor.set_manifest_path(vim.fs.joinpath(env.base, "no-such-manifest.json"))
      local function make_plane_l3_ep()
        local ep = ladder.new_episode({
          rule_id = "COACH_REF_BY_VALUE",
          bufnr = study_buf,
          project_root = env.study,
          canonical_root = env.study,
          mode = "study",
          lnum = 0,
          end_lnum = 0,
        })
        ladder.reduce(ep, { type = "attempt", has_prediction = true, has_mechanism = true, mode = "study", origin = plane_origin })
        ladder.reduce(ep, { type = "escalate", level = 3, mode = "study", origin = plane_origin })
        return ep
      end
      local r_plane = mentor.retrieve_for_card({
        episode = make_plane_l3_ep(),
        rule = rule,
        origin = plane_origin,
        scope = scope,
        explicit_l3 = true,
      })
      A.falsy(r_plane.ok)
      A.eq(r_plane.static_only, true)
      local ep_plane = make_plane_l3_ep()
      A.truthy(coach_ui.open_card(ep_plane), "card opens offline in plane mode without books")
      A.match(table.concat(coach_ui._get_card_lines(), "\n"), "method%-parameters", "static official link available offline")

      -- 5. Prove stage returns static_only with prove_stage_studio_only
      local prove_ep = make_plane_l3_ep()
      prove_ep._retrieval_scope = { unit_id = "w01", topic_id = "ref-by-value", revision = "r7", stage = "prove" }
      coach_ui.open_card(prove_ep)
      A.match(table.concat(coach_ui._get_card_lines(), "\n"), "Continue in Studio", "Prove stage directs to Studio")

      -- 6. AI mentor entrypoints refused in plane mode (zero AI fallback)
      local m_ok, m_err = mentor.ask_question({ origin = plane_origin })
      A.falsy(m_ok)
      A.eq(m_err, "plane_mode_blocked")

      A.eq(#env.ai_calls, 0, "zero AI calls across all fallbacks")
      A.eq(#ctx.http.http_calls, 0, "zero HTTP calls across all fallbacks")

      vim.api.nvim_buf_delete(study_buf, { force = true })
      env.cleanup()
    end,
  },

  {
    name = "single_window_csharp_docs_disclosure_and_p15_learning_sanitization",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "docs_and_p15")
      local policy = require("coach.policy")
      local ladder = require("coach.ladder")
      local coach_ui = require("coach.ui")

      -- 1. P15 learning projection sanitization strips free text, coach_mode_hint, and invalid IDs
      local clean = policy.sanitize_context_snapshot({
        schema_version = 1,
        capabilities = { "practice_v1" },
        coach_mode_hint = "work",
        learning = {
          track = "work",
          unit_id = "w01",
          stage = "build",
          topics = { "ref-by-value", "bad topic with spaces!" },
          suggested_topic = "ref-by-value",
          prerequisites = { "w01", "invalid_unit" },
          allowed_resource_ids = { "res-book1-ch02", "../escape/bad" },
          due = 2,
          revision = "r7",
          answer_key = "LEAK_ME_NOT",
          sourceUrl = "https://evil.example/leak",
        },
      })
      A.truthy(clean ~= nil and clean.learning ~= nil, "sanitized learning projection preserved")
      A.eq(clean.coach_mode_hint, nil, "coach_mode_hint stripped")
      A.eq(clean.learning.unit_id, "w01")
      A.eq(clean.learning.stage, "build")
      A.eq(clean.learning.revision, "r7")
      A.eq(clean.learning.due, 2)
      A.eq(clean.learning.topics, { "ref-by-value" }, "invalid topic stripped")
      A.eq(clean.learning.allowed_resource_ids, { "res-book1-ch02" }, "unsafe resource ID stripped")
      A.eq(clean.learning.answer_key, nil, "free-text answer_key stripped")
      A.eq(clean.learning.sourceUrl, nil, "sourceUrl stripped")

      -- 2. csharp-docs uses the single Coach window and routes disclosures through ladder
      local spec = dofile(vim.fs.joinpath(ctx.root, "lua", "plugins", "csharp-docs.lua"))
      spec[1].config()
      local docs = package.loaded["coach.csharp_docs_internal"]
      docs.clear_cache()
      docs.clear_cached_output("p16_init")

      local study_buf = make_buf(vim.fs.joinpath(env.study, "DocsSingle.cs"), {
        "class DocsSingle { var sw = new StreamWriter(\"x.txt\"); }",
      }, "cs")
      vim.api.nvim_set_current_buf(study_buf)
      local origin = policy.capture_origin({ bufnr = study_buf })

      local ep = ladder.new_episode({
        rule_id = "CA2000",
        bufnr = study_buf,
        project_root = env.study,
        canonical_root = env.study,
        mode = "study",
        lnum = 0,
        end_lnum = 0,
      })

      -- Before attempt: open_episode_source refuses passage disclosure
      local s_pre, s_pre_err = docs.open_episode_source(ep, { text = "excerpt" }, { origin = origin })
      A.falsy(s_pre)
      A.eq(s_pre_err, "requires_attempt_or_skip")

      -- After attempt: open_episode_source routes through ladder
      ladder.reduce(ep, { type = "attempt", has_prediction = true, has_mechanism = true, mode = "study", origin = origin })
      local s_ok = docs.open_episode_source(ep, {
        text = "Dispose releases unmanaged resources.",
        doc_url = "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2000",
      }, { origin = origin })
      A.truthy(s_ok, "open_episode_source succeeds after attempt")
      A.eq(ep.assistance, "assisted", "csharp-docs routes disclosure through ladder")
      A.eq(ep.disclosed_docs, true)

      -- Single reusable Coach window check
      docs.show_lsp_first_docs("StreamWriter", "System.IO.StreamWriter", "Local summary", 1, origin)
      A.truthy(docs.is_window_open(), "csharp-docs reports open")
      A.truthy(coach_ui.is_window_open("docs"), "csharp-docs rendered inside single shared Coach window")
      A.eq(#env.ai_calls, 0, "zero AI calls")
      A.eq(#ctx.http.http_calls, 0, "zero HTTP calls")

      -- Plane mode blocks external URL open
      policy.set_plane_mode(true)
      local u_ok, u_err = docs.open_verified_url(
        "https://learn.microsoft.com/en-us/dotnet/fundamentals/code-analysis/quality-rules/ca2000",
        origin,
        { episode = ep }
      )
      A.falsy(u_ok)
      A.eq(u_err, "plane_mode_blocked")

      -- 3. plugins/mentor.lua preserves all 7 keys including mI and mR with zero mc duplication
      local mentor_spec = dofile(vim.fs.joinpath(ctx.root, "lua", "plugins", "mentor.lua"))
      A.eq(#mentor_spec[1].keys, 7, "plugins/mentor.lua exposes 7 mentor bindings")
      local lhs_set = {}
      for _, k in ipairs(mentor_spec[1].keys) do
        lhs_set[k[1]] = true
      end
      A.truthy(lhs_set["<leader>mI"] and lhs_set["<leader>mR"], "mI and mR preserved")
      A.falsy(lhs_set["<leader>mc"], "no duplicate <leader>mc")

      docs.clear_cached_output("p16_done")
      vim.api.nvim_buf_delete(study_buf, { force = true })
      env.cleanup()
    end,
  },

  {
    name = "precomputed_v3_vectors_never_read_unauthorized_or_locked_chunks",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "v3_vectors_auth")
      local mentor = require("mentor-rag")

      local LOCKED_CANARY = "LOCKED_TOP_SCORE_V3_SENTINEL"
      local NARROWED_CANARY = "SCOPE_NARROWED_PRECOMPUTED_SENTINEL"

      local book = table.concat({
        "# Reference Copy Basics",
        "",
        "Passing a reference parameter by value copies the reference slot pointing to the Shipment instance.",
        "",
        "# Narrowed Scope Section",
        "",
        "Shipment reference parameter value Shipment Shipment Shipment " .. NARROWED_CANARY,
        "",
        "# Locked Spoiler Section",
        "",
        "Shipment reference parameter value Shipment Shipment Shipment " .. LOCKED_CANARY,
      }, "\n")

      local manifest = {
        schema_version = 1,
        revision = "r9",
        resources = {
          ["guide.md"] = {
            resource_id = "res-guide",
            revision = "r9",
            unit_ids = { "w01", "w02" },
            sections = {
              {
                section_id = "sec-w01",
                heading = "Reference Copy Basics",
                unit_ids = { "w01" },
                topic_ids = { "ref-by-value" },
                locked = false,
                spoiler_safe = true,
              },
              {
                section_id = "sec-w02",
                heading = "Narrowed Scope Section",
                unit_ids = { "w02" },
                topic_ids = { "ref-by-value" },
                locked = false,
                spoiler_safe = true,
              },
              {
                section_id = "sec-locked",
                heading = "Locked Spoiler Section",
                unit_ids = { "w01" },
                topic_ids = { "ref-by-value" },
                locked = true,
                spoiler_safe = false,
              },
            },
          },
        },
      }

      write_book_and_manifest(env, "guide.md", book, manifest)
      local idx, idx_err = mentor.index_textbooks()
      A.truthy(idx ~= nil and idx_err == nil, "index_textbooks succeeded")
      A.eq(idx.schema_version, 3, "index persists schema_version 3")

      -- Verify unlocked chunks have precomputed sparse vectors + norm, while locked chunk has none.
      local vec_by_sec = {}
      for _, c in ipairs(idx.chunks) do
        vec_by_sec[c.section_id] = c
      end
      A.truthy(type(vec_by_sec["sec-w01"].vec) == "table" and (vec_by_sec["sec-w01"].norm or 0) > 0, "unlocked sec-w01 has precomputed vec + norm")
      A.truthy(type(vec_by_sec["sec-w02"].vec) == "table" and (vec_by_sec["sec-w02"].norm or 0) > 0, "unlocked sec-w02 has precomputed vec + norm")
      A.eq(vec_by_sec["sec-locked"].vec, nil, "locked chunk has no precomputed vector")

      -- Attach a trap to sec-w02's precomputed vector AND a synthetic vector on sec-locked:
      -- filtering MUST exclude both BEFORE scoring so their vectors are NEVER read!
      local read_unauthorized = false
      local trap_mt = {
        __index = function()
          read_unauthorized = true
          error("unauthorized chunk vector was read!")
        end,
        __pairs = function()
          read_unauthorized = true
          error("unauthorized chunk vector was iterated!")
        end,
      }
      local trapped_w02 = setmetatable({}, trap_mt)
      local trapped_locked = setmetatable({}, trap_mt)
      vec_by_sec["sec-w02"].vec = trapped_w02
      vec_by_sec["sec-locked"].vec = trapped_locked

      local res = mentor.retrieve_authorized(
        "Shipment reference parameter value",
        { unit_id = "w01", topic_id = "ref-by-value", revision = "r9", stage = "build" },
        { index = idx, top_k = 5 }
      )
      A.eq(read_unauthorized, false, "unauthorized and locked chunk vectors must NEVER be read")
      A.truthy(res.ok, "authorized w01 section returned")
      A.eq(#res.chunks, 1, "only the single authorized section scored")
      A.eq(res.chunk.section_id, "sec-w01")
      A.falsy(res.chunk.text:find(LOCKED_CANARY, 1, true), "locked chunk never appears")
      A.falsy(res.chunk.text:find(NARROWED_CANARY, 1, true), "narrowed-out chunk never appears")
      A.eq(res.chunk.vec, nil, "returned chunk does not expose internal vec")

      env.cleanup()
    end,
  },

  {
    name = "legacy_v2_index_lazy_vector_build_query_normalization_and_mentor_index_cmd",
    fn = function(ctx)
      local A = ctx.assert
      local env = setup_env(ctx, "v2_compat_and_cmd")
      local mentor = require("mentor-rag")

      local manifest = {
        schema_version = 1,
        revision = "r3",
        resources = {
          ["io-guide.md"] = {
            resource_id = "res-io",
            revision = "r3",
            unit_ids = { "w01" },
            sections = {
              {
                section_id = "sec-stream",
                heading = "Stream Disposal",
                unit_ids = { "w01" },
                topic_ids = { "disposal" },
                locked = false,
                spoiler_safe = true,
              },
            },
          },
        },
      }
      write_file(env.manifest_path, vim.json.encode(manifest))

      -- Write a legacy v2 index JSON file WITHOUT precomputed chunk vectors.
      local v2_index = {
        schema_version = 2,
        manifest_revision = "r3",
        has_manifest = true,
        chunks = {
          {
            source = "io-guide.md",
            heading = "Stream Disposal",
            section_id = "sec-stream",
            resource_id = "res-io",
            revision = "r3",
            unit_ids = { "w01" },
            topic_ids = { "disposal" },
            locked = false,
            spoiler_safe = true,
            text = "Always dispose a stream writer deterministically with a using statement so file handles flush cleanly.",
          },
        },
        vocab = { dispose = 1, stream = 2, writer = 3, deterministically = 4, using = 5, statement = 6, file = 7, handles = 8, flush = 9, cleanly = 10 },
        df = { dispose = 1, stream = 1, writer = 1, deterministically = 1, using = 1, statement = 1, file = 1, handles = 1, flush = 1, cleanly = 1 },
        n = 1,
      }
      write_file(env.index_path, vim.json.encode(v2_index))

      -- CamelCase query "StreamWriter" normalizes to match "stream" + "writer" on a v2 index.
      local res = mentor.retrieve_authorized(
        "StreamWriter",
        { unit_id = "w01", topic_id = "disposal", revision = "r3" },
        { top_k = 1 }
      )
      A.truthy(res.ok, "legacy v2 index works via lazy vector build + query normalization")
      A.eq(res.chunk.section_id, "sec-stream")

      -- Register :MentorIndex via lua/plugins/mentor.lua and test both valid and missing dirs.
      local mentor_spec = dofile(vim.fs.joinpath(ctx.root, "lua", "plugins", "mentor.lua"))
      mentor_spec[1].config(nil, mentor_spec[1].opts)
      A.truthy(vim.fn.exists(":MentorIndex") == 2, ":MentorIndex user command must be registered")

      write_file(vim.fs.joinpath(env.books, "io-guide.md"), "# Stream Disposal\n\nDispose stream writer with using statement cleanly.\n")
      local start_idx = #env.notifications + 1
      vim.cmd("MentorIndex")
      local indexed_ok = false
      for i = start_idx, #env.notifications do
        if env.notifications[i].msg:match("Indexed %d+ chunks") then
          indexed_ok = true
        end
      end
      A.truthy(indexed_ok, ":MentorIndex rebuilds index and prints chunk count")

      -- Missing textbook dir: clean INFO message, no crash, no ERROR toast.
      mentor.set_textbook_dir(vim.fs.joinpath(env.base, "does-not-exist"))
      local miss_start = #env.notifications + 1
      vim.cmd("MentorIndex")
      for i = miss_start, #env.notifications do
        A.neq(env.notifications[i].level, vim.log.levels.ERROR, "missing textbook dir must not emit ERROR toast")
      end

      env.cleanup()
    end,
  },
}

return M
