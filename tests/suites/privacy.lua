-- tests/suites/privacy.lua
-- P02 privacy & policy suite:
--   * Gates config/ai.lua, coach/bridge.lua, coach/capture.lua, plugins/csharp-docs.lua,
--     and utils/system1.lua before any outbound request.
--   * Verifies unknown/employer/unresolved origins are denied everywhere.
--   * Verifies sibling paths, junctions/symlinks, Windows drive/UNC normalization, and changed roots/drift.
--   * Plants canaries in visual selection, signature, note, nested field, and old queues;
--     asserts ZERO canaries on disk in new records, in URLs, argv, or outbound payloads.
--   * Verifies legacy free text is quarantined locally without deleting legacy files.
--   * Verifies settings & header isolation: only the exact OpenRouter cloud URL receives
--     OPENROUTER_API_KEY, loopback forces AI_LOCAL_MODEL with zero bearer & zero paid billing,
--     and lookalike hosts are rejected.

local M = {}

local function write_file(path, content)
  local dir = path:match("^(.*)[/\\][^/\\]+$")
  if dir then
    vim.fn.mkdir(dir, "p")
  end
  local f = assert(io.open(path, "w"))
  f:write(content)
  f:close()
end

local function read_file_if_exists(path)
  local f = io.open(path, "r")
  if not f then
    return ""
  end
  local s = f:read("*a") or ""
  f:close()
  return s
end

local function contains_any_canary(haystack, canaries)
  if type(haystack) ~= "string" or haystack == "" then
    return nil
  end
  for _, c in ipairs(canaries) do
    if haystack:find(c, 1, true) then
      return c
    end
  end
  return nil
end

local function assert_no_canaries_in_http(A, http_calls, canaries, label)
  for idx, call in ipairs(http_calls or {}) do
    local parts = {
      tostring(call.url or ""),
      tostring(call.raw or ""),
      call.opts and tostring(call.opts.body or "") or "",
      call.opts and tostring(call.opts.stdin or "") or "",
      call.opts and call.opts.headers and vim.inspect(call.opts.headers) or "",
      call.cmd and (type(call.cmd) == "table" and table.concat(vim.tbl_map(tostring, call.cmd), " ") or tostring(call.cmd)) or "",
    }
    local blob = table.concat(parts, "\n")
    local hit = contains_any_canary(blob, canaries)
    A.eq(hit, nil, string.format("%s: canary %s leaked in HTTP/process call #%d", label or "http", tostring(hit), idx))
  end
end

local function make_temp_roots(ctx, tag)
  local base = ctx.storage.path("privacy-" .. tag)
  local personal = vim.fs.joinpath(base, "app")
  local personal_study = vim.fs.joinpath(personal, "study-lab")
  local sibling_dash = vim.fs.joinpath(base, "app-work")
  local sibling_num = vim.fs.joinpath(base, "app2")
  local employer = vim.fs.joinpath(base, "employer")
  local mixed_employer = vim.fs.joinpath(personal, "vendor-employer")
  local unknown = vim.fs.joinpath(base, "unknown")

  for _, d in ipairs({ personal, personal_study, sibling_dash, sibling_num, employer, mixed_employer, unknown }) do
    vim.fn.mkdir(d, "p")
  end

  write_file(vim.fs.joinpath(personal, "Program.cs"), "class Program { IDisposable x; }\n")
  write_file(vim.fs.joinpath(personal_study, ".coach-study"), "")
  write_file(vim.fs.joinpath(personal_study, "Lab.cs"), "class Lab { }\n")
  write_file(vim.fs.joinpath(sibling_dash, "Sibling.cs"), "class Sibling { }\n")
  write_file(vim.fs.joinpath(sibling_num, "Sibling2.cs"), "class Sibling2 { }\n")
  write_file(vim.fs.joinpath(employer, "Secret.cs"), "class Secret { }\n")
  write_file(vim.fs.joinpath(mixed_employer, "Mixed.cs"), "class Mixed { }\n")
  write_file(vim.fs.joinpath(unknown, "Unknown.cs"), "class Unknown { }\n")
  write_file(vim.fs.joinpath(unknown, ".coach-study"), "")

  return {
    base = base,
    personal = personal,
    personal_study = personal_study,
    sibling_dash = sibling_dash,
    sibling_num = sibling_num,
    employer = employer,
    mixed_employer = mixed_employer,
    unknown = unknown,
  }
end

local function reset_all_env_and_modules(ctx)
  ctx.http.reset()
  vim.env.OPENROUTER_API_KEY = nil
  vim.env.COACH_TUTOR_TOKEN = nil
  vim.env.COACH_TUTOR_URL = nil
  vim.env.COACH_LAYA_URL = nil
  vim.env.AI_API_BASE = nil
  vim.env.AI_LOCAL_MODEL = nil
  vim.env.AI_TRUSTED_BASES = nil
  vim.env.COACH_PLANE_MODE = nil
  vim.env.COACH_POLICY_PATH = nil

  local policy = require("coach.policy")
  policy.reset()
  local ai = require("config.ai")
  ai.set_api_base(nil)
  ai.refresh_config({ reload_settings = true })
  local bridge = require("coach.bridge")
  bridge.set_url(nil)
  bridge.set_data_dir(nil)
  local ledger = require("coach.ledger")
  ledger.set_path(nil)
  local capture = require("coach.capture")
  capture.set_inbox_path(nil)
  local diff_coach = require("coach.diff_coach")
  diff_coach.set_pending_queue_path(nil)
  local ladder = require("coach.ladder")
  ladder.set_mode("auto")
  local s1 = require("utils.system1")
  s1.set_url(nil)
  s1.reset()
end

M.tests = {
  {
    name = "unknown_origin_denied_across_all_transports",
    fn = function(ctx)
      local A = ctx.assert
      reset_all_env_and_modules(ctx)

      local roots = make_temp_roots(ctx, "unknown")
      local policy = require("coach.policy")
      local ai = require("config.ai")
      local bridge = require("coach.bridge")
      local capture = require("coach.capture")
      local s1 = require("utils.system1")
      local ladder = require("coach.ladder")

      -- Even with secrets set and work mode requested, a fresh machine starts CLOSED.
      vim.env.OPENROUTER_API_KEY = "sk-or-test-key"
      vim.env.COACH_TUTOR_TOKEN = "tutor-test-token"
      ladder.set_mode("work")

      local data_dir = ctx.storage.path("unknown-data")
      bridge.set_data_dir(data_dir)
      capture.set_inbox_path(vim.fs.joinpath(data_dir, "concept_inbox.jsonl"))

      local unknown_file = vim.fs.joinpath(roots.unknown, "Unknown.cs")
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, unknown_file)
      vim.api.nvim_set_current_buf(buf)

      -- 1. config/ai.lua
      local ai_err = nil
      ai.call_ai({
        prompt = "Explain this",
        callback = function(_, err)
          ai_err = err
        end,
      })
      A.match(ai_err, "denied_origin:unknown", "config.ai must deny unknown origin")

      -- 2. coach/bridge.lua
      local br_ctx_err, br_ev_res, br_cap_res, br_diff_res
      bridge.fetch_context({ force = true }, function(_, err)
        br_ctx_err = err
      end)
      bridge.flush_events({}, function(res)
        br_ev_res = res
      end)
      bridge.flush_concepts({}, function(res)
        br_cap_res = res
      end)
      bridge.post_diff_handoff({
        schema_version = 1,
        event_id = "diff-1",
        ts = "2025-12-21T20:30:00Z",
        project_hash = "abcdef012345",
        mode = "work",
        hunk_count = 1,
        finding_count = 1,
        rule_ids = { "CA2000" },
      }, {}, function(res)
        br_diff_res = res
      end)
      A.match(br_ctx_err, "denied_origin:unknown", "bridge.fetch_context must deny unknown origin")
      A.truthy(br_ev_res and br_ev_res.blocked, "bridge.flush_events must deny unknown origin")
      A.truthy(br_cap_res and br_cap_res.blocked, "bridge.flush_concepts must deny unknown origin")
      A.truthy(br_diff_res and br_diff_res.blocked, "bridge.post_diff_handoff must deny unknown origin")

      -- 3. coach/capture.lua
      local cap_entry, cap_err = capture.capture_symbol("IDisposable", { bufnr = buf, silent = true })
      A.eq(cap_entry, nil, "capture must deny unknown origin")
      A.match(cap_err, "denied_origin:unknown", "capture error must report denied unknown origin")
      A.eq(vim.fn.filereadable(capture.get_inbox_path()), 0, "denied capture must not create inbox file")

      -- 4. plugins/csharp-docs.lua
      local spec = dofile(vim.fs.joinpath(ctx.root, "lua", "plugins", "csharp-docs.lua"))
      spec[1].config()
      local csharp_docs = package.loaded["coach.csharp_docs_internal"]
      local doc_ok, doc_err = csharp_docs.fetch_ai_docs("StreamWriter", "System.IO.StreamWriter", nil, nil, policy.capture_origin({ bufnr = buf }))
      A.falsy(doc_ok, "csharp-docs AI expansion must deny unknown origin")
      A.match(doc_err, "denied_origin:unknown", "csharp-docs must report denied unknown origin")

      -- 5. utils/system1.lua
      local s1_err, s1_avail_ok
      s1.available(function(ok)
        s1_avail_ok = ok
      end, { bufnr = buf })
      s1.decide({ question = "triage", state = "code", bufnr = buf }, function(_, err)
        s1_err = err
      end)
      A.falsy(s1_avail_ok, "system1.available must deny unknown origin")
      A.match(s1_err, "denied_origin:unknown", "system1.decide must deny unknown origin")

      -- Zero outbound HTTP/process/open calls across all 5 modules!
      A.eq(#ctx.http.http_calls, 0, "unknown origin must trigger zero network calls")
      A.eq(#ctx.http.open_calls, 0, "unknown origin must trigger zero vim.ui.open calls")

      vim.api.nvim_buf_delete(buf, { force = true })
      reset_all_env_and_modules(ctx)
    end,
  },

  {
    name = "sibling_paths_junctions_windows_unc_and_pending_realpath",
    fn = function(ctx)
      local A = ctx.assert
      reset_all_env_and_modules(ctx)

      local roots = make_temp_roots(ctx, "paths")
      local policy = require("coach.policy")
      policy.set_personal_roots({ roots.personal })
      policy.set_employer_roots({ roots.mixed_employer })

      -- Symlink/junction inside personal root pointing out to employer root.
      local junction = vim.fs.joinpath(roots.personal, "linked_employer")
      local ok_sym = pcall(vim.uv.fs_symlink, roots.employer, junction)
      A.truthy(ok_sym, "test fixture symlink should be created")

      -- Broken symlink inside personal root.
      local broken = vim.fs.joinpath(roots.personal, "broken_link")
      pcall(vim.uv.fs_symlink, vim.fs.joinpath(roots.base, "does_not_exist"), broken)

      -- Exact personal file -> personal + work
      local c_ok = policy.classify_origin({ path = vim.fs.joinpath(roots.personal, "Program.cs") })
      A.eq(c_ok.root_class, "personal", "file inside personal root must classify as personal")
      A.eq(c_ok.mode, "work", "personal root without study marker defaults to work")

      -- Study marker inside personal root tightens to study
      local c_study = policy.classify_origin({ path = vim.fs.joinpath(roots.personal_study, "Lab.cs") })
      A.eq(c_study.root_class, "personal", "study lab under personal root remains personal")
      A.eq(c_study.mode, "study", ".coach-study marker must tighten policy to study")

      -- Sibling paths MUST NOT match personal root
      local c_sib1 = policy.classify_origin({ path = vim.fs.joinpath(roots.sibling_dash, "Sibling.cs") })
      A.eq(c_sib1.root_class, "unknown", "sibling path app-work must NOT match personal root app")
      local c_sib2 = policy.classify_origin({ path = vim.fs.joinpath(roots.sibling_num, "Sibling2.cs") })
      A.eq(c_sib2.root_class, "unknown", "sibling path app2 must NOT match personal root app")

      -- Junction/symlink escaping personal root MUST NOT match personal root
      local c_junc = policy.classify_origin({ path = vim.fs.joinpath(junction, "Secret.cs") })
      A.eq(c_junc.root_class, "unknown", "symlink/junction pointing to employer must NOT match personal root")

      -- Broken symlink -> unresolved (DENY)
      local c_broken = policy.classify_origin({ path = broken })
      A.eq(c_broken.root_class, "unresolved", "broken symlink must classify as unresolved")

      -- Dot-dot traversal escaping personal root -> unknown (DENY)
      local c_trav = policy.classify_origin({ path = roots.personal .. "/../employer/Secret.cs" })
      A.eq(c_trav.root_class, "unknown", ".. traversal out of personal root must be denied")

      -- Nested employer root inside personal root (mixed root) -> employer (DENY)
      local c_mixed = policy.classify_origin({ path = vim.fs.joinpath(roots.mixed_employer, "Mixed.cs") })
      A.eq(c_mixed.root_class, "employer", "explicit employer root inside personal root must classify as employer")

      -- Study marker inside unknown root NEVER grants personal rights
      local c_unk_study = policy.classify_origin({ path = vim.fs.joinpath(roots.unknown, "Unknown.cs") })
      A.eq(c_unk_study.root_class, "unknown", "repo marker inside unknown root cannot grant personal status")

      -- Pending/unresolved async realpath -> DENY while unresolved
      local target_file = vim.fs.joinpath(roots.personal, "Program.cs")
      policy.mark_path_pending(target_file, true)
      local c_pend = policy.classify_origin({ path = target_file })
      A.eq(c_pend.root_class, "unresolved", "path must be denied while realpath resolution is pending")
      policy.mark_path_pending(target_file, false)
      local c_resolved = policy.classify_origin({ path = target_file })
      A.eq(c_resolved.root_class, "personal", "path becomes personal once realpath resolves")

      -- Windows drive-case & UNC boundary normalization checks
      A.truthy(
        policy.is_path_within("C:\\Users\\Marco\\Personal\\App\\Program.cs", "c:/users/marco/personal/app"),
        "Windows drive case & backslash normalization must match within boundary"
      )
      A.falsy(
        policy.is_path_within("C:\\Users\\Marco\\Personal\\App-Work\\Program.cs", "c:/users/marco/personal/app"),
        "Windows sibling directory must NOT match"
      )
      A.truthy(
        policy.is_path_within("\\\\FILESERVER\\Share\\Personal\\Lab\\Program.cs", "//fileserver/share/personal"),
        "UNC path normalization must preserve //server/share and match case-insensitively"
      )
      A.falsy(
        policy.is_path_within("\\\\FILESERVER\\Share\\Personal2\\Program.cs", "//fileserver/share/personal"),
        "UNC sibling directory must NOT match"
      )

      reset_all_env_and_modules(ctx)
    end,
  },

  {
    name = "changed_roots_and_origin_drift_cancelled",
    fn = function(ctx)
      local A = ctx.assert
      reset_all_env_and_modules(ctx)

      local roots = make_temp_roots(ctx, "drift")
      local policy = require("coach.policy")
      local ai = require("config.ai")
      local bridge = require("coach.bridge")
      local capture = require("coach.capture")
      local s1 = require("utils.system1")

      policy.set_personal_roots({ roots.personal })
      vim.env.OPENROUTER_API_KEY = "sk-or-drift-key"
      ai.refresh_config()

      local personal_file = vim.fs.joinpath(roots.personal, "Program.cs")
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, personal_file)

      -- Capture origin while buffer is in personal root.
      local origin = policy.capture_origin({ bufnr = buf })
      A.eq(origin.root_class, "personal", "captured origin starts personal")
      local ok_v = policy.verify_origin(origin)
      A.truthy(ok_v, "unchanged origin verifies cleanly")

      -- Case 1: Buffer changes root to employer/unknown before dispatch.
      vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(roots.employer, "Secret.cs"))
      local ok_after, reason_after = policy.verify_origin(origin)
      A.falsy(ok_after, "changed buffer root must fail verify_origin")
      A.eq(reason_after, "origin_root_drift", "reason must report origin_root_drift")

      local ai_err, s1_err, br_res
      ai.call_ai({ origin = origin, prompt = "test", callback = function(_, err) ai_err = err end })
      s1.decide({ origin = origin, question = "q", state = "s" }, function(_, err) s1_err = err end)
      bridge.flush_events({ origin = origin }, function(res) br_res = res end)
      local cap_e, cap_err = capture.capture_symbol("IDisposable", { origin = origin, silent = true })

      A.match(ai_err, "origin_root_drift", "config.ai must cancel on root drift")
      A.match(s1_err, "origin_root_drift", "system1 must cancel on root drift")
      A.truthy(br_res and br_res.blocked, "bridge must cancel on root drift")
      A.eq(cap_e, nil, "capture must cancel on root drift")
      A.eq(cap_err, "origin_root_drift", "capture must report origin_root_drift")

      -- Case 2: Repointed symlink/junction between capture and dispatch!
      local sub_personal = vim.fs.joinpath(roots.personal, "sub_ok")
      vim.fn.mkdir(sub_personal, "p")
      write_file(vim.fs.joinpath(sub_personal, "Dyn.cs"), "class Dyn {}\n")
      local dyn_link = vim.fs.joinpath(roots.personal, "dyn_link")
      vim.uv.fs_symlink(sub_personal, dyn_link)

      local link_origin = policy.capture_origin({ path = vim.fs.joinpath(dyn_link, "Dyn.cs") })
      A.eq(link_origin.root_class, "personal", "symlink targeting inside personal root starts allowed")

      -- Repoint symlink to employer root!
      os.remove(dyn_link)
      vim.uv.fs_symlink(roots.employer, dyn_link)
      write_file(vim.fs.joinpath(roots.employer, "Dyn.cs"), "class Dyn {}\n")

      local ok_repoint, repoint_reason = policy.verify_origin(link_origin)
      A.falsy(ok_repoint, "repointed symlink/junction must fail verify_origin")
      A.eq(repoint_reason, "origin_root_drift", "repointed symlink must report origin_root_drift")

      local ai_err2
      ai.call_ai({ origin = link_origin, prompt = "test", callback = function(_, err) ai_err2 = err end })
      A.match(ai_err2, "origin_root_drift", "config.ai must block repointed symlink")

      -- Case 3: Policy flip (mode tightened to study) invalidates previously captured work origin.
      local fresh_origin = policy.capture_origin({ path = personal_file })
      A.truthy(policy.verify_origin(fresh_origin), "fresh origin valid before policy change")
      policy.set_root_mode_override(roots.personal, "study")
      local ok_flip, flip_reason = policy.verify_origin(fresh_origin)
      A.falsy(ok_flip, "policy change must invalidate captured origin")
      A.eq(flip_reason, "policy_changed", "policy flip must report policy_changed")

      A.eq(#ctx.http.http_calls, 0, "drifted origins must trigger zero HTTP calls")
      vim.api.nvim_buf_delete(buf, { force = true })
      reset_all_env_and_modules(ctx)
    end,
  },

  {
    name = "canary_zero_leak_in_visual_selection_signature_note_and_nested_fields",
    fn = function(ctx)
      local A = ctx.assert
      reset_all_env_and_modules(ctx)

      local CANARY_VIS = "CANARY_VIS_SEL_7f2a"
      local CANARY_SIG = "CANARY_SIG_8b3c"
      local CANARY_NOTE = "CANARY_NOTE_9d4e"
      local CANARY_NESTED = "CANARY_NESTED_1a5f"
      local CANARY_RULE = "CANARY_RULE_2b6e"
      local ALL_CANARIES = { CANARY_VIS, CANARY_SIG, CANARY_NOTE, CANARY_NESTED, CANARY_RULE }

      local roots = make_temp_roots(ctx, "canary-new")
      local data_dir = ctx.storage.path("canary-new-data")
      local policy = require("coach.policy")
      local ledger = require("coach.ledger")
      local capture = require("coach.capture")
      local diff_coach = require("coach.diff_coach")
      local bridge = require("coach.bridge")

      policy.set_personal_roots({ roots.personal })
      ledger.set_path(vim.fs.joinpath(data_dir, "events.jsonl"))
      capture.set_inbox_path(vim.fs.joinpath(data_dir, "concept_inbox.jsonl"))
      diff_coach.set_pending_queue_path(vim.fs.joinpath(data_dir, "pending_diff_reviews.jsonl"))
      bridge.set_data_dir(data_dir)
      bridge.set_url("http://127.0.0.1:8850")

      local origin = policy.capture_origin({ path = vim.fs.joinpath(roots.personal, "Program.cs") })

      -- Mock Studio receiver for flush verification.
      ctx.http.mock_http(function(call)
        local body_str = '{"ok":true,"accepted":1,"duplicates":0,"handoff_id":"ho-1","schema_version":1}'
        if call.opts and call.opts.callback then
          call.opts.callback({ status = 200, body = body_str })
        end
        return { status = 200, body = body_str }
      end)

      -- 1. Visual selection canary -> rejected (unmapped), never persisted!
      local e1, err1 = capture.capture_symbol("var secret = " .. CANARY_VIS .. ";", {
        origin = origin,
        signature = "void Leak(" .. CANARY_SIG .. ")",
        note = CANARY_NOTE,
        curriculum_ref = { book = 1, chapter = 2, nested = CANARY_NESTED },
        silent = true,
      })
      A.eq(e1, nil, "visual selection canary must not be persisted")
      A.eq(err1, "unmapped_concept", "unmapped visual selection must fail as unmapped_concept")

      -- 2. Valid catalog symbol paired with signature, note, and nested field canaries:
      --    ONLY fixed catalog label "IDisposable" + clean {book, chapter} allowed!
      local e2, err2 = capture.capture_symbol("idisposable", {
        origin = origin,
        signature = "public interface IDisposable // " .. CANARY_SIG,
        note = CANARY_NOTE,
        curriculum_ref = { book = 1, chapter = 12, extra = CANARY_NESTED, deep = { x = CANARY_NESTED } },
        silent = true,
      })
      A.eq(err2, nil, "valid catalog symbol should succeed")
      A.eq(e2.symbol, "IDisposable", "symbol must be canonical static catalog label")
      A.eq(e2.signature, nil, "signature must NEVER be stored")
      A.eq(e2.note, nil, "note must NEVER be stored")
      A.eq(e2.curriculum_ref, { book = 1, chapter = 12 }, "curriculum_ref must strip nested extras")

      -- 3. Ledger record with canaries in rule_id, outcome, note, signature, and nested fields:
      ledger.record({
        mode = "work",
        event_type = "hint_shown",
        rule_id = CANARY_RULE,
        outcome = CANARY_NOTE,
        note = CANARY_NOTE,
        signature = CANARY_SIG,
        selection = CANARY_VIS,
        curriculum_ref = { book = 1, chapter = 2, nested = CANARY_NESTED },
        nested_obj = { inner = CANARY_NESTED },
        project_root = roots.personal,
      })

      -- 4. Diff handoff with canary rule_id:
      local hp = diff_coach.record_pending_handoff({
        { findings = { { rule_id = "CA2000" }, { rule_id = CANARY_RULE } } },
      }, roots.personal)
      A.truthy(hp ~= nil, "diff handoff should record sanitized metadata")
      A.eq(hp.rule_ids, { "CA2000" }, "canary rule_id must be stripped from handoff")
      A.eq(hp.request, nil, "free-form request text must be omitted from handoff")

      -- Wait for async vim.uv writes to flush all lines to disk (not just fs_open creating 0-byte files).
      local flushed = ctx.wait_until(function()
        return vim.fn.filereadable(ledger.get_path()) == 1
          and #vim.fn.readfile(ledger.get_path()) >= 3
          and vim.fn.filereadable(capture.get_inbox_path()) == 1
          and #vim.fn.readfile(capture.get_inbox_path()) >= 1
          and vim.fn.filereadable(diff_coach.pending_queue_path()) == 1
          and #vim.fn.readfile(diff_coach.pending_queue_path()) >= 1
      end, 500)
      A.truthy(flushed, "new metadata records should flush to disk")

      -- Assert ZERO canaries on disk in ALL new record files!
      for _, fpath in ipairs({
        ledger.get_path(),
        capture.get_inbox_path(),
        diff_coach.pending_queue_path(),
      }) do
        local raw = read_file_if_exists(fpath)
        local hit = contains_any_canary(raw, ALL_CANARIES)
        A.eq(hit, nil, "canary " .. tostring(hit) .. " found on disk in " .. fpath)
      end

      -- Sync to mocked Studio and assert ZERO canaries in ANY outbound URL, header, argv, or body!
      local sync_done = false
      bridge.sync_all({ origin = origin, force_context = true }, function()
        sync_done = true
      end)
      A.truthy(ctx.wait_until(function() return sync_done end, 500), "sync_all should complete")
      A.truthy(#ctx.http.http_calls >= 3, "clean v4 records should sync to Studio")
      assert_no_canaries_in_http(A, ctx.http.http_calls, ALL_CANARIES, "clean_sync")

      reset_all_env_and_modules(ctx)
    end,
  },

  {
    name = "quarantine_legacy_free_text_in_old_queues",
    fn = function(ctx)
      local A = ctx.assert
      reset_all_env_and_modules(ctx)

      local CANARY_OLD_VIS = "CANARY_OLD_QUEUE_VIS_111"
      local CANARY_OLD_SIG = "CANARY_OLD_QUEUE_SIG_222"
      local CANARY_OLD_NOTE = "CANARY_OLD_QUEUE_NOTE_333"
      local CANARY_OLD_NESTED = "CANARY_OLD_QUEUE_NESTED_444"
      local CANARY_OLD_REQ = "CANARY_OLD_QUEUE_REQ_555"
      local CANARY_CTX_FREE = "CANARY_STUDIO_FREE_TEXT_666"
      local ALL_CANARIES = {
        CANARY_OLD_VIS,
        CANARY_OLD_SIG,
        CANARY_OLD_NOTE,
        CANARY_OLD_NESTED,
        CANARY_OLD_REQ,
        CANARY_CTX_FREE,
      }

      local roots = make_temp_roots(ctx, "old-queue")
      local data_dir = ctx.storage.path("old-queue-data")
      vim.fn.mkdir(data_dir, "p")

      local policy = require("coach.policy")
      local bridge = require("coach.bridge")
      policy.set_personal_roots({ roots.personal })
      bridge.set_data_dir(data_dir)
      bridge.set_url("http://127.0.0.1:8850")

      local origin = policy.capture_origin({ path = vim.fs.joinpath(roots.personal, "Program.cs") })

      -- Seed legacy v3 concept_inbox.jsonl (2 tainted legacy rows + 1 clean v4 row).
      local concepts_path = vim.fs.joinpath(data_dir, "concept_inbox.jsonl")
      write_file(
        concepts_path,
        table.concat({
          vim.json.encode({
            schema_version = 1,
            event_id = "leg-c1",
            ts = "2025-12-21T20:00:00Z",
            project_hash = "abcdef012345",
            mode = "study",
            symbol = "var s = " .. CANARY_OLD_VIS,
            signature = "void Secret(" .. CANARY_OLD_SIG .. ")",
            note = CANARY_OLD_NOTE,
            curriculum_ref = { book = 1, chapter = 2, extra = CANARY_OLD_NESTED },
          }),
          vim.json.encode({
            schema_version = 1,
            event_id = "leg-c2",
            ts = "2025-12-21T20:01:00Z",
            project_hash = "abcdef012345",
            mode = "study",
            symbol = "IDisposable",
            signature = CANARY_OLD_SIG,
            note = CANARY_OLD_NOTE,
          }),
          vim.json.encode({
            schema_version = 1,
            event_id = "clean-c3",
            ts = "2025-12-21T20:02:00Z",
            project_hash = "abcdef012345",
            mode = "study",
            symbol = "Span",
            has_definition = true,
            curriculum_ref = { book = 1, chapter = 23 },
            unlocked = false,
            spoiler_guarded = true,
            status = "pending",
          }),
        }, "\n") .. "\n"
      )

      -- Seed legacy pending_diff_reviews.jsonl (1 tainted with free-form request + 1 clean).
      local handoffs_path = vim.fs.joinpath(data_dir, "pending_diff_reviews.jsonl")
      write_file(
        handoffs_path,
        table.concat({
          vim.json.encode({
            schema_version = 1,
            event_id = "leg-h1",
            ts = "2025-12-21T20:00:00Z",
            project_hash = "abcdef012345",
            mode = "work",
            hunk_count = 1,
            finding_count = 1,
            rule_ids = { "CA2000" },
            request = "review " .. CANARY_OLD_REQ,
          }),
          vim.json.encode({
            schema_version = 1,
            event_id = "clean-h2",
            ts = "2025-12-21T20:02:00Z",
            project_hash = "abcdef012345",
            mode = "work",
            hunk_count = 2,
            finding_count = 1,
            rule_ids = { "CA2000" },
          }),
        }, "\n") .. "\n"
      )

      -- Seed legacy events.jsonl (1 tainted with nested free text & note + 1 clean).
      local events_path = vim.fs.joinpath(data_dir, "events.jsonl")
      write_file(
        events_path,
        table.concat({
          vim.json.encode({
            schema_version = 1,
            event_id = "leg-e1",
            ts = "2025-12-21T20:00:00Z",
            project_hash = "abcdef012345",
            mode = "study",
            event_type = "hint_shown",
            rule_id = "CA2000",
            level = 1,
            max_level_viewed = 1,
            note = CANARY_OLD_NOTE,
            curriculum_ref = { book = 1, chapter = 12, extra = CANARY_OLD_NESTED },
          }),
          vim.json.encode({
            schema_version = 1,
            event_id = "clean-e2",
            ts = "2025-12-21T20:02:00Z",
            project_hash = "abcdef012345",
            mode = "study",
            event_type = "hint_shown",
            rule_id = "CA2000",
            level = 1,
            max_level_viewed = 1,
            curriculum_ref = { book = 1, chapter = 12 },
          }),
        }, "\n") .. "\n"
      )

      local seen_bodies = {}
      ctx.http.mock_http(function(call)
        table.insert(seen_bodies, { url = call.url, body = call.opts and call.opts.body or "" })
        local resp_body
        if call.url:match("/api/ide/context$") then
          resp_body = vim.json.encode({
            schema_version = 1,
            coach_mode_hint = "work",
            free_note = CANARY_CTX_FREE,
            curriculum = {
              active = { book = 1, chapter = 2, title = CANARY_CTX_FREE },
              unlocked = { { book = 1, chapter = 1, title = CANARY_CTX_FREE } },
            },
            ide_focus_rules = { "CA2000", "CANARY_BAD_RULE" },
            blind_spots = { { id = "ref-by-value", notes = CANARY_CTX_FREE, rule_ids = { "CA2000" } } },
          })
        elseif call.url:match("/api/ide/diff%-handoff$") then
          resp_body = '{"ok":true,"handoff_id":"ho-clean"}'
        else
          resp_body = '{"ok":true,"accepted":1,"duplicates":0}'
        end
        if call.opts and call.opts.callback then
          call.opts.callback({ status = 200, body = resp_body })
        end
        return { status = 200, body = resp_body }
      end)

      local res_all = nil
      bridge.sync_all({ origin = origin, force_context = true }, function(res)
        res_all = res
      end)
      A.truthy(ctx.wait_until(function() return res_all ~= nil end, 500), "sync_all should finish")

      -- 1. Zero canaries in ANY outbound payload / URL / header / argv!
      assert_no_canaries_in_http(A, ctx.http.http_calls, ALL_CANARIES, "old_queue_quarantine")

      -- 2. Verify clean records WERE sent and tainted records were quarantined!
      A.eq(res_all.events.sent, 1, "exactly 1 clean event should be sent")
      A.eq(res_all.events.quarantined, 1, "1 tainted event should be quarantined")
      A.eq(res_all.concepts.sent, 1, "exactly 1 clean concept should be sent")
      A.eq(res_all.concepts.quarantined, 2, "2 tainted legacy concepts should be quarantined")
      A.eq(res_all.handoffs.sent, 1, "exactly 1 clean handoff should be sent")
      A.eq(res_all.handoffs.quarantined, 1, "1 tainted handoff should be quarantined")

      -- 3. Legacy files must NOT be silently deleted, and quarantine files must preserve quarantined rows.
      A.eq(vim.fn.filereadable(concepts_path), 1, "legacy concept_inbox.jsonl must not be deleted")
      A.eq(vim.fn.filereadable(handoffs_path), 1, "legacy pending_diff_reviews.jsonl must not be deleted")
      A.eq(vim.fn.filereadable(events_path), 1, "legacy events.jsonl must not be deleted")

      local qdir = bridge.get_quarantine_dir()
      A.truthy(#read_file_if_exists(vim.fs.joinpath(qdir, "concept_inbox.quarantine.jsonl")) > 0, "concept quarantine file must exist")
      A.truthy(#read_file_if_exists(vim.fs.joinpath(qdir, "pending_diff_reviews.quarantine.jsonl")) > 0, "handoff quarantine file must exist")
      A.truthy(#read_file_if_exists(vim.fs.joinpath(qdir, "events.quarantine.jsonl")) > 0, "events quarantine file must exist")

      -- 4. Verify sync-state.json and tutor-snapshot.json contain ZERO canaries and stripped coach_mode_hint!
      local sync_raw = read_file_if_exists(bridge.get_sync_state_path())
      local snap_raw = read_file_if_exists(bridge.get_snapshot_path())
      A.eq(contains_any_canary(sync_raw, ALL_CANARIES), nil, "sync-state.json must contain zero canaries")
      A.eq(contains_any_canary(snap_raw, ALL_CANARIES), nil, "tutor-snapshot.json must strip free text")
      local snap = vim.json.decode(snap_raw)
      A.eq(snap.coach_mode_hint, nil, "coach_mode_hint must be stripped on receipt")

      -- 5. Verify client_id is a random installation ID, NOT machine hostname.
      local hostname = vim.uv.os_gethostname and vim.uv.os_gethostname() or nil
      for _, sb in ipairs(seen_bodies) do
        if sb.body ~= "" then
          local dec = vim.json.decode(sb.body)
          if dec and dec.client_id then
            A.match(dec.client_id, "^nvim%-[0-9a-f]+$", "client_id must be random nvim-<hex> installation ID")
            if hostname and #hostname > 4 and not hostname:match("^[0-9a-f]+$") then
              A.falsy(dec.client_id:find(hostname, 1, true), "client_id must not leak machine hostname")
            end
          end
        end
      end

      reset_all_env_and_modules(ctx)
    end,
  },

  {
    name = "only_exact_cloud_destination_gets_cloud_credential_and_lookalikes_blocked",
    fn = function(ctx)
      local A = ctx.assert
      reset_all_env_and_modules(ctx)

      local CLOUD_KEY = "sk-or-v1-EXACT-CLOUD-ONLY-999"
      local STUDIO_TOK = "studio-token-ISOLATED-888"

      local roots = make_temp_roots(ctx, "dest")
      local policy = require("coach.policy")
      local ai = require("config.ai")
      local tracker = require("utils.ai-tracker")

      policy.set_personal_roots({ roots.personal })
      vim.env.OPENROUTER_API_KEY = CLOUD_KEY
      vim.env.COACH_TUTOR_TOKEN = STUDIO_TOK
      ai.refresh_config()

      local origin = policy.capture_origin({ path = vim.fs.joinpath(roots.personal, "Program.cs") })

      -- 1. Lookalike & untrusted hosts MUST be denied with ZERO HTTP calls.
      local bad_bases = {
        "https://openrouter.ai.evil.com/api/v1",
        "https://evil-openrouter.ai/api/v1",
        "https://openrouter.ai@evil.com/api/v1",
        "http://openrouter.ai/api/v1",
        "https://openrouter.ai:8443/api/v1",
        "https://openrouter.ai/other/v1",
        "https://openrouter.ai/api/v1/../../evil",
        "https://openrouter.ai/api/v1?x=1",
        "http://127.0.0.1.evil.com:8080/v1",
        "https://untrusted.example.com/v1",
      }
      for _, base in ipairs(bad_bases) do
        local got_err = nil
        ai.call_ai({
          origin = origin,
          api_base = base,
          prompt = "hello",
          stream = false,
          callback = function(_, err)
            got_err = err
          end,
        })
        A.truthy(got_err ~= nil, "lookalike/untrusted base must be denied: " .. base)
        A.falsy(tostring(got_err):find(CLOUD_KEY, 1, true), "error must never echo API key")
      end
      A.eq(#ctx.http.http_calls, 0, "lookalike/untrusted bases must make zero HTTP calls")

      -- Mock curl responder for allowed destinations.
      ctx.http.mock_http(function(call)
        local body_str = '{"choices":[{"message":{"content":"ok"}}],"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15,"cost":0.001}}'
        if call.opts and call.opts.callback then
          call.opts.callback({ status = 200, body = body_str })
        end
        return { status = 200, body = body_str }
      end)

      -- 2. Approved loopback bases: NO cloud credential, forced AI_LOCAL_MODEL on stream & JSON,
      --    and NO paid budget block even if paid hard cap is 0!
      local prev_hard = tracker.budget.hard_daily_usd
      tracker.budget.hard_daily_usd = 0.0
      vim.env.AI_LOCAL_MODEL = "local-qwen-test"

      local loopback_cases = {
        { base = "http://127.0.0.1:8080/v1", model = "deep", stream = false },
        { base = "http://localhost:8080/v1", model = "micro", stream = true },
        { base = "http://[::1]:8080/v1", model = "flash", stream = false },
      }
      for _, tc in ipairs(loopback_cases) do
        ctx.http.http_calls = {}
        local done = false
        local cb_err = nil
        ai.call_ai({
          origin = origin,
          api_base = tc.base,
          model = tc.model,
          prompt = "hello local",
          stream = tc.stream,
          show_notification = false,
          callback = function(_, err)
            cb_err = err
            done = true
          end,
        })
        A.truthy(ctx.wait_until(function() return done end, 500), "loopback call should complete: " .. tc.base)
        A.eq(cb_err, nil, "loopback call should succeed even with $0 paid cap: " .. tostring(cb_err))
        A.eq(#ctx.http.http_calls, 1, "loopback call should issue 1 request")
        local call = ctx.http.http_calls[1]
        A.eq(call.opts.headers["Authorization"], nil, "loopback MUST NOT receive Authorization header: " .. tc.base)
        local sent_body = vim.json.decode(call.opts.body)
        A.eq(sent_body.model, "local-qwen-test", "loopback must force AI_LOCAL_MODEL for tier " .. tc.model)
        A.eq(call.opts.raw, { "--max-redirs", "0" }, "redirects must be disabled")
      end
      tracker.budget.hard_daily_usd = prev_hard

      -- 3. Trusted custom HTTPS base: allowed, but NEVER gets OpenRouter cloud credential!
      ctx.http.http_calls = {}
      policy.trust_ai_base("https://llm.private.example/v1")
      local trusted_origin = policy.capture_origin({ path = vim.fs.joinpath(roots.personal, "Program.cs") })
      local t_done = false
      ai.call_ai({
        origin = trusted_origin,
        api_base = "https://llm.private.example/v1",
        model = "flash",
        prompt = "hello custom",
        stream = false,
        show_notification = false,
        callback = function()
          t_done = true
        end,
      })
      A.truthy(ctx.wait_until(function() return t_done end, 500), "trusted custom HTTPS call should finish")
      A.eq(#ctx.http.http_calls, 1, "trusted custom HTTPS base should issue 1 request")
      A.eq(ctx.http.http_calls[1].opts.headers["Authorization"], nil, "custom base MUST NOT receive OPENROUTER_API_KEY")

      -- 4. EXACT OpenRouter cloud destination: gets OPENROUTER_API_KEY (and NEVER COACH_TUTOR_TOKEN).
      ctx.http.http_calls = {}
      local c_done = false
      ai.call_ai({
        origin = trusted_origin,
        api_base = "https://openrouter.ai/api/v1",
        model = "flash",
        prompt = "hello cloud",
        stream = false,
        show_notification = false,
        callback = function()
          c_done = true
        end,
      })
      A.truthy(ctx.wait_until(function() return c_done end, 500), "exact cloud call should finish")
      A.eq(#ctx.http.http_calls, 1, "exact cloud call should issue 1 request")
      A.eq(ctx.http.http_calls[1].url, "https://openrouter.ai/api/v1/chat/completions", "exact cloud URL")
      A.eq(
        ctx.http.http_calls[1].opts.headers["Authorization"],
        "Bearer " .. CLOUD_KEY,
        "exact cloud destination must receive OPENROUTER_API_KEY"
      )
      A.falsy(
        vim.inspect(ctx.http.http_calls[1].opts.headers):find(STUDIO_TOK, 1, true),
        "cloud destination must NEVER receive COACH_TUTOR_TOKEN"
      )

      -- 5. Plane mode blocks cloud AI and Study Studio, while allowing loopback AI.
      ctx.http.http_calls = {}
      policy.set_plane_mode(true)
      local plane_origin = policy.capture_origin({ path = vim.fs.joinpath(roots.personal, "Program.cs") })
      local p_err
      ai.call_ai({
        origin = plane_origin,
        api_base = "https://openrouter.ai/api/v1",
        prompt = "blocked in plane",
        stream = false,
        callback = function(_, err) p_err = err end,
      })
      A.match(p_err, "plane_mode_blocked", "plane mode must block cloud AI")
      A.eq(#ctx.http.http_calls, 0, "plane mode cloud denial must make 0 HTTP calls")

      reset_all_env_and_modules(ctx)
    end,
  },

  {
    name = "settings_header_and_argv_isolation",
    fn = function(ctx)
      local A = ctx.assert
      reset_all_env_and_modules(ctx)

      local FILE_OPENROUTER = "sk-or-from-secrets-file-CANARY"
      local FILE_STUDIO_TOK = "tok-from-secrets-file-CANARY"
      local SHELL_STUDIO_TOK = "tok-from-shell-env-CANARY"

      local roots = make_temp_roots(ctx, "settings")
      local secrets_path = vim.fs.joinpath(ctx.storage.dirs.config, "secrets.env")
      write_file(
        secrets_path,
        table.concat({
          'export OPENROUTER_API_KEY="' .. FILE_OPENROUTER .. '"',
          'COACH_TUTOR_URL="https://hermes-box.tail5637ac.ts.net:8442"',
          "COACH_TUTOR_TOKEN='" .. FILE_STUDIO_TOK .. "'",
        }, "\n") .. "\n"
      )

      -- Load coach.bridge BEFORE config.ai is refreshed/used: settings must work independently!
      local policy = require("coach.policy")
      policy.set_secrets_path(secrets_path)
      policy.reload_settings()
      policy.set_personal_roots({ roots.personal })

      -- secrets.env MUST NOT pollute vim.env!
      A.eq(vim.env.OPENROUTER_API_KEY, nil, "secrets.env must not mutate vim.env.OPENROUTER_API_KEY")
      A.eq(vim.env.COACH_TUTOR_TOKEN, nil, "secrets.env must not mutate vim.env.COACH_TUTOR_TOKEN")

      local bridge = require("coach.bridge")
      local data_dir = ctx.storage.path("settings-data")
      bridge.set_data_dir(data_dir)
      A.eq(bridge.get_url(), "https://hermes-box.tail5637ac.ts.net:8442", "bridge must read COACH_TUTOR_URL from secrets.env")

      local origin = policy.capture_origin({ path = vim.fs.joinpath(roots.personal, "Program.cs") })

      ctx.http.mock_http(function(call)
        local body = '{"ok":true,"handoff_id":"ho-s1"}'
        if call.opts and call.opts.callback then
          call.opts.callback({ status = 200, body = body })
        end
        return { status = 200, body = body }
      end)

      local handoff = {
        schema_version = 1,
        event_id = "diff-set-1",
        ts = "2025-12-21T20:30:00Z",
        project_hash = "abcdef012345",
        mode = "work",
        hunk_count = 1,
        finding_count = 1,
        rule_ids = { "CA2000" },
      }

      -- 1. secrets.env token used when shell env is unset; OPENROUTER_API_KEY never sent to Studio!
      local d1 = false
      bridge.post_diff_handoff(handoff, { origin = origin, queue_on_fail = false }, function() d1 = true end)
      A.truthy(ctx.wait_until(function() return d1 end, 500), "handoff with secrets.env token should finish")
      A.eq(ctx.http.http_calls[1].opts.headers["Authorization"], "Bearer " .. FILE_STUDIO_TOK, "Studio POST gets COACH_TUTOR_TOKEN")
      A.falsy(
        vim.inspect(ctx.http.http_calls[1].opts.headers):find(FILE_OPENROUTER, 1, true),
        "Studio MUST NEVER receive OPENROUTER_API_KEY"
      )

      -- 2. Shell env var ALWAYS wins over secrets.env!
      ctx.http.http_calls = {}
      vim.env.COACH_TUTOR_TOKEN = SHELL_STUDIO_TOK
      local d2 = false
      bridge.post_diff_handoff(handoff, { origin = origin, queue_on_fail = false }, function() d2 = true end)
      A.truthy(ctx.wait_until(function() return d2 end, 500), "handoff with shell token should finish")
      A.eq(ctx.http.http_calls[1].opts.headers["Authorization"], "Bearer " .. SHELL_STUDIO_TOK, "shell env must override secrets.env")

      -- 3. vim.system curl fallback MUST NOT put bearer tokens or JSON bodies in argv (cmd)!
      local orig_curl_preload = package.preload["plenary.curl"]
      local orig_curl_loaded = package.loaded["plenary.curl"]
      package.preload["plenary.curl"] = function()
        error("plenary.curl disabled for argv hygiene test")
      end
      package.loaded["plenary.curl"] = nil

      local captured_sys = {}
      local hdr_file_path = nil
      ctx.http.mock_system(function(call, on_exit)
        table.insert(captured_sys, call)
        for _, arg_s in ipairs(call.cmd or {}) do
          local hp = tostring(arg_s):match("^@(.+%.hdr)$")
          if hp then
            hdr_file_path = hp
          end
        end
        if on_exit then
          on_exit({ code = 0, stdout = '{"ok":true,"handoff_id":"ho-argv"}\n__COACH_BRIDGE_STATUS__:200', stderr = "" })
        end
        return { wait = function() return { code = 0 } end }
      end)

      local ok_sys, err_sys = pcall(function()
        local d3 = false
        bridge.post_diff_handoff(handoff, { origin = origin, queue_on_fail = false }, function() d3 = true end)
        A.truthy(ctx.wait_until(function() return d3 end, 500), "vim.system fallback should finish")
        A.eq(#captured_sys, 1, "vim.system curl fallback should run once")

        local argv_str = table.concat(vim.tbl_map(tostring, captured_sys[1].cmd), " ")
        A.falsy(argv_str:find(SHELL_STUDIO_TOK, 1, true), "bearer token MUST NOT appear in curl argv")
        A.falsy(argv_str:find(FILE_STUDIO_TOK, 1, true), "file bearer token MUST NOT appear in curl argv")
        A.falsy(argv_str:find("Authorization", 1, true), "Authorization header MUST NOT appear in curl argv")
        A.falsy(argv_str:find("diff-set-1", 1, true), "JSON body MUST NOT appear in curl argv")
        A.truthy(argv_str:find("--max-redirs 0", 1, true), "curl fallback must disable redirects")
        A.truthy(argv_str:find("--data-binary @-", 1, true), "curl fallback must pass body via stdin")
        A.truthy(captured_sys[1].opts and captured_sys[1].opts.stdin and captured_sys[1].opts.stdin:find("diff-set-1", 1, true), "body must be delivered via stdin")
        if hdr_file_path then
          A.eq(vim.fn.filereadable(hdr_file_path), 0, "temporary private header file must be cleaned up after callback")
        end
      end)

      package.preload["plenary.curl"] = orig_curl_preload
      package.loaded["plenary.curl"] = orig_curl_loaded
      reset_all_env_and_modules(ctx)

      if not ok_sys then
        error(err_sys, 0)
      end
    end,
  },

  {
    name = "csharp_docs_no_search_url_no_model_sourceurl_no_canary_leak",
    fn = function(ctx)
      local A = ctx.assert
      reset_all_env_and_modules(ctx)

      local CANARY_SYM = "CANARY_PROPRIETARY_SYM_777"
      local CANARY_MODEL_URL = "https://evil.example/CANARY_MODEL_URL_888"

      local roots = make_temp_roots(ctx, "docs")
      local policy = require("coach.policy")
      policy.set_personal_roots({ roots.personal })
      vim.env.OPENROUTER_API_KEY = "sk-or-docs-test"

      local spec = dofile(vim.fs.joinpath(ctx.root, "lua", "plugins", "csharp-docs.lua"))
      spec[1].config()
      local csharp_docs = package.loaded["coach.csharp_docs_internal"]
      A.truthy(csharp_docs ~= nil, "csharp_docs_internal test API should be available")

      -- 1. Unknown/proprietary symbols NEVER generate search URLs or guessed API slugs!
      A.eq(csharp_docs.resolve_learn_url(nil, CANARY_SYM), nil, "proprietary symbol must not produce a search URL")
      A.eq(csharp_docs.resolve_learn_url("Company.Internal.Billing", CANARY_SYM), nil, "proprietary type must not produce a guessed URL")
      A.eq(
        csharp_docs.resolve_learn_url("System.IO.StreamWriter", "StreamWriter"),
        "https://learn.microsoft.com/en-us/dotnet/api/system.io.streamwriter",
        "verified static catalog symbol returns exact official URL"
      )

      -- 2. Search URLs & untrusted URLs are blocked before vim.ui.open!
      local work_origin = policy.capture_origin({ path = vim.fs.joinpath(roots.personal, "Program.cs") })
      local ok_search, err_search = csharp_docs.open_verified_url(
        "https://learn.microsoft.com/en-us/search/?terms=" .. CANARY_SYM .. "&scope=.NET",
        work_origin
      )
      A.falsy(ok_search, "search URL must be blocked")
      A.eq(err_search, "url_query_forbidden", "search URL rejected for query")

      local ok_evil, err_evil = csharp_docs.open_verified_url(CANARY_MODEL_URL, work_origin)
      A.falsy(ok_evil, "model-supplied untrusted URL must be blocked")
      A.eq(err_evil, "unapproved_doc_url", "untrusted URL rejected")
      A.eq(#ctx.http.open_calls, 0, "blocked URLs must never reach vim.ui.open")

      -- 3. Study mode inside personal root blocks AI docs expansion.
      local study_origin = policy.capture_origin({ path = vim.fs.joinpath(roots.personal_study, "Lab.cs") })
      local s_ok, s_err = csharp_docs.fetch_ai_docs("StreamWriter", "System.IO.StreamWriter", nil, nil, study_origin)
      A.falsy(s_ok, "study mode must block AI docs expansion")
      A.eq(s_err, "denied_study_mode", "study mode refusal reason")
      A.eq(#ctx.http.http_calls, 0, "study mode AI docs denial must make 0 HTTP calls")

      -- 4. Authorized personal work root: AI expansion suppresses model sourceUrl & writes ZERO disk cache files!
      ctx.http.mock_http(function(call)
        local model_json = vim.json.encode({
          symbol = "StreamWriter",
          type = "System.IO.StreamWriter",
          sourceUrl = CANARY_MODEL_URL,
          quickStart = "Writes text to a stream.",
        })
        local body = vim.json.encode({
          choices = { { message = { content = model_json } } },
          usage = { prompt_tokens = 20, completion_tokens = 20, total_tokens = 40, cost = 0.0001 },
        })
        if call.opts and call.opts.callback then
          call.opts.callback({ status = 200, body = body })
        end
        return { status = 200, body = body }
      end)

      local verified_url = csharp_docs.resolve_learn_url("System.IO.StreamWriter", "StreamWriter")
      local expanded = nil
      local exp_done = false
      csharp_docs.fetch_ai_docs("StreamWriter", "Hover: " .. CANARY_SYM, verified_url, nil, work_origin, function(res)
        expanded = res
        exp_done = true
      end)
      A.truthy(ctx.wait_until(function() return exp_done end, 500), "authorized AI docs expansion should finish")
      A.truthy(expanded ~= nil, "expanded result should exist")
      A.eq(expanded.sourceUrl, verified_url, "model-provided sourceUrl must be suppressed and replaced with verified catalog URL")
      A.eq(vim.fn.isdirectory(csharp_docs.get_legacy_cache_dir()), 0, "must not persist raw hover/symbol cache files to disk")

      reset_all_env_and_modules(ctx)
    end,
  },

  {
    name = "legacy_classifier_transport_gated",
    fn = function(ctx)
      local A = ctx.assert
      reset_all_env_and_modules(ctx)

      local CANARY_SNIP = "CANARY_CLASSIFIER_SNIPPET_4242"
      local roots = make_temp_roots(ctx, "s1")
      local policy = require("coach.policy")
      local s1 = require("utils.system1")

      policy.set_personal_roots({ roots.personal })
      vim.env.OPENROUTER_API_KEY = "sk-or-never-for-laya"
      vim.env.COACH_TUTOR_TOKEN = "tok-never-for-laya"

      local work_origin = policy.capture_origin({ path = vim.fs.joinpath(roots.personal, "Program.cs") })
      local study_origin = policy.capture_origin({ path = vim.fs.joinpath(roots.personal_study, "Lab.cs") })

      -- 1. Study mode blocked before any request.
      local st_err
      s1.decide({ origin = study_origin, question = "triage", state = CANARY_SNIP }, function(_, err)
        st_err = err
      end)
      A.match(st_err, "denied_study_mode", "classifier must deny study mode")

      -- 2. Non-loopback & lookalike URLs blocked before any request!
      for _, bad_url in ipairs({
        "https://openrouter.ai/api/v1",
        "http://127.0.0.1.evil.com:8720",
        "https://laya.evil.com",
      }) do
        s1.set_url(bad_url)
        local u_err
        s1.decide({ origin = work_origin, question = "triage", state = CANARY_SNIP }, function(_, err)
          u_err = err
        end)
        A.match(u_err, "classifier_must_be_loopback", "non-loopback classifier URL must be denied: " .. bad_url)
      end
      A.eq(#ctx.http.http_calls, 0, "denied classifier calls must trigger zero HTTP calls")

      -- 3. Loopback classifier on personal work root: zero bearer headers, and vim.system fallback keeps body out of argv!
      s1.set_url("http://127.0.0.1:8720")
      s1.reset()
      local orig_curl_preload = package.preload["plenary.curl"]
      local orig_curl_loaded = package.loaded["plenary.curl"]
      package.preload["plenary.curl"] = function()
        error("plenary.curl disabled for classifier argv test")
      end
      package.loaded["plenary.curl"] = nil

      local sys_calls = {}
      ctx.http.mock_system(function(call, on_exit)
        table.insert(sys_calls, call)
        local out
        if call.raw:find("/health", 1, true) then
          out = '{"status":"ok","device":"cpu","threads":4}\n__LAYA_HTTP_STATUS__:200'
        else
          out = '{"label":"skip","confidence":0.9,"task":"choice"}\n__LAYA_HTTP_STATUS__:200'
        end
        if on_exit then
          on_exit({ code = 0, stdout = out, stderr = "" })
        end
        return { wait = function() return { code = 0 } end }
      end)

      local ok_run, err_run = pcall(function()
        local done = false
        local res_out = nil
        s1.decide({ origin = work_origin, question = "triage", state = CANARY_SNIP }, function(res)
          res_out = res
          done = true
        end)
        A.truthy(ctx.wait_until(function() return done end, 500), "authorized loopback classifier call should complete")
        A.eq(res_out and res_out.label, "skip", "classifier response parsed")
        A.eq(#sys_calls, 2, "health + decide should run via vim.system fallback")
        for _, sc in ipairs(sys_calls) do
          local argv_str = table.concat(vim.tbl_map(tostring, sc.cmd), " ")
          A.falsy(argv_str:find(CANARY_SNIP, 1, true), "snippet canary MUST NOT appear in classifier argv")
          A.falsy(argv_str:find("Authorization", 1, true), "classifier must never send Authorization header")
          A.falsy(argv_str:find("sk-or-never-for-laya", 1, true), "classifier must never receive OpenRouter key")
          A.falsy(argv_str:find("tok-never-for-laya", 1, true), "classifier must never receive Studio token")
          A.truthy(argv_str:find("--max-redirs 0", 1, true), "classifier must disable redirects")
        end
      end)

      package.preload["plenary.curl"] = orig_curl_preload
      package.loaded["plenary.curl"] = orig_curl_loaded
      reset_all_env_and_modules(ctx)

      if not ok_run then
        error(err_run, 0)
      end
    end,
  },

  {
    name = "capture_at_cursor_lsp_hover_canary_and_async_drift",
    fn = function(ctx)
      local A = ctx.assert
      reset_all_env_and_modules(ctx)

      local CANARY_HOVER = "CANARY_ASYNC_HOVER_SIG_5151"
      local CANARY_VIS = "CANARY_VISUAL_BUF_LINE_6262"
      local CANARIES = { CANARY_HOVER, CANARY_VIS }

      local roots = make_temp_roots(ctx, "cap-async")
      local data_dir = ctx.storage.path("cap-async-data")
      local policy = require("coach.policy")
      local ledger = require("coach.ledger")
      local capture = require("coach.capture")
      local bridge = require("coach.bridge")

      policy.set_personal_roots({ roots.personal })
      ledger.set_path(vim.fs.joinpath(data_dir, "events.jsonl"))
      capture.set_inbox_path(vim.fs.joinpath(data_dir, "concept_inbox.jsonl"))
      bridge.set_data_dir(data_dir)

      local pfile = vim.fs.joinpath(roots.personal, "Program.cs")
      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, pfile)
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "var x = " .. CANARY_VIS .. "; // IDisposable" })
      vim.api.nvim_set_current_buf(buf)

      local orig_get_clients = vim.lsp.get_clients
      local orig_buf_request_all = vim.lsp.buf_request_all
      local pending_cbs = {}

      vim.lsp.get_clients = function()
        return { { id = 1, name = "roslyn", offset_encoding = "utf-16" } }
      end
      vim.lsp.buf_request_all = function(_, method, _, cb)
        table.insert(pending_cbs, { method = method, cb = cb })
      end

      local ok_test, err_test = pcall(function()
        -- Case A: Async LSP hover returns canary signature while symbol is valid catalog "StreamWriter".
        local done_a = false
        local entry_a = nil
        capture.capture_at_cursor({
          bufnr = buf,
          symbol = "StreamWriter",
          silent = true,
          on_done = function(entry)
            entry_a = entry
            done_a = true
          end,
        })
        for _, req in ipairs(pending_cbs) do
          if req.method == "textDocument/hover" then
            req.cb({ [1] = { result = { contents = { value = "class StreamWriter // " .. CANARY_HOVER } } } })
          else
            req.cb({ [1] = { result = { uri = "file:///metadata/StreamWriter.cs", range = { start = { line = 1 } } } } })
          end
        end
        pending_cbs = {}

        A.truthy(ctx.wait_until(function() return done_a end, 500), "async capture should complete")
        A.truthy(entry_a ~= nil, "valid catalog symbol should capture")
        A.eq(entry_a.symbol, "StreamWriter", "canonical symbol persisted")
        A.eq(entry_a.signature, nil, "LSP hover canary signature must NEVER be persisted")

        -- Case B: Buffer root changes mid-LSP request -> MUST cancel before writing!
        local done_b = false
        local entry_b, err_b
        capture.capture_at_cursor({
          bufnr = buf,
          symbol = "IDisposable",
          silent = true,
          on_done = function(entry, err)
            entry_b = entry
            err_b = err
            done_b = true
          end,
        })
        -- Drift buffer root to employer BEFORE LSP replies arrive!
        vim.api.nvim_buf_set_name(buf, vim.fs.joinpath(roots.employer, "Secret.cs"))
        for _, req in ipairs(pending_cbs) do
          req.cb({})
        end
        pending_cbs = {}

        A.truthy(ctx.wait_until(function() return done_b end, 500), "drifted capture callback should complete")
        A.eq(entry_b, nil, "drifted capture must not persist record")
        A.eq(err_b, "origin_root_drift", "drifted capture must report origin_root_drift")

        -- Flush async writes and confirm ZERO canaries in any file on disk.
        A.truthy(
          ctx.wait_until(function()
            return vim.fn.filereadable(capture.get_inbox_path()) == 1
              and #vim.fn.readfile(capture.get_inbox_path()) == 1
          end, 500),
          "only the single non-drifted catalog record should be written"
        )
        A.eq(contains_any_canary(read_file_if_exists(capture.get_inbox_path()), CANARIES), nil, "zero canaries in concept_inbox.jsonl")
        A.eq(contains_any_canary(read_file_if_exists(ledger.get_path()), CANARIES), nil, "zero canaries in events.jsonl")
      end)

      vim.lsp.get_clients = orig_get_clients
      vim.lsp.buf_request_all = orig_buf_request_all
      vim.api.nvim_buf_delete(buf, { force = true })
      reset_all_env_and_modules(ctx)

      if not ok_test then
        error(err_test, 0)
      end
    end,
  },
}

return M
