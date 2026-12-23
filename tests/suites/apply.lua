-- tests/suites/apply.lua
-- P18: make AI proposals safe to apply.
-- Offline. Fake LSP clients, synthetic buffers in temp storage, mocked HTTP only.
--   1. Two LSP clients with different offset encodings: per-client positions, one callback,
--      deterministic winner, stale/timeout handling.
--   2. Multibyte ranges (utf-8 / utf-16 / utf-32) map to exact byte spans and apply exactly.
--   3. Reverse (and forward / blockwise) selections give the same exact target.
--   4. A changed line (before preview, after preview, outside the range) never gets overwritten.
--   5. A wiped buffer is a clean no-op (before and after the preview opens).
--   6. Multiple / partial / empty fences are refused; one eligible fence is accepted.
--   7. A cancelled / superseded / scrubbed preview can no longer apply.
--   8. Only the confirmed range changes, once; a single undo restores it.
--   9. Scratch test output keeps working (and never edits the source buffer).
--  10. ai-tools wiring: `r` -> preview -> `a`, no stale target fallback, scrub cancels.

local M = {}

local EMOJI = "\240\159\152\128" -- U+1F600, 4 bytes, 2 UTF-16 units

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
      if ok and type(cfg.relative) == "string" and cfg.relative ~= "" then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
  end
end

local function reset_ui()
  close_all_floats()
  pcall(vim.cmd, "silent! only")
  require("utils.ai-apply").cancel_previews("test_reset")
end

local seq = 0
local function make_buf(ctx, lines, ft, label)
  seq = seq + 1
  local path = ctx.storage.path("apply_" .. (label or "buf") .. "_" .. seq .. "/Sample.cs")
  write_file(path, table.concat(lines, "\n") .. "\n")
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, path)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].filetype = ft or "cs"
  vim.api.nvim_set_current_buf(buf)
  return buf, path
end

local function lines_of(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function capture_notify(fn)
  local orig = vim.notify
  local msgs = {}
  vim.notify = function(msg, level)
    table.insert(msgs, { msg = tostring(msg), level = level })
  end
  local ok, err = pcall(fn, msgs)
  vim.notify = orig
  if not ok then
    error(err, 0)
  end
  return msgs
end

local function find_buf_keymap_cb(bufnr, lhs)
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "n")) do
    if m.lhs == lhs and type(m.callback) == "function" then
      return m.callback
    end
  end
  return nil
end

local function undo_in(buf)
  vim.api.nvim_buf_call(buf, function()
    vim.cmd("silent undo")
  end)
end

local function fence(lang, body)
  return "```" .. (lang or "") .. "\n" .. body .. "\n```"
end

local ORIG = {
  "class Sample",
  "{",
  "    int Add(int a, int b)",
  "    {",
  '        var label = "caf\195\169 ' .. EMOJI .. '";',
  "        return a + b;",
  "    }",
  "}",
}

-- ----------------------------------------------------------------------------
-- fake LSP clients
-- ----------------------------------------------------------------------------
local function fake_client(id, encoding, log)
  local c = { id = id, offset_encoding = encoding, pending = {}, cancelled = {} }
  c.request = function(method, params, handler, bufnr)
    local rid = #c.pending + 1
    c.pending[rid] = { method = method, params = params, handler = handler, bufnr = bufnr }
    if log then
      table.insert(log, { client = id, params = params })
    end
    return true, rid
  end
  c.cancel_request = function(rid)
    table.insert(c.cancelled, rid)
  end
  c.respond = function(result, err, rid)
    local p = c.pending[rid or 1]
    p.handler(err, result, { client_id = id, method = p.method })
  end
  return c
end

local function with_clients(clients, fn)
  local orig = vim.lsp.get_clients
  vim.lsp.get_clients = function()
    return vim.list_slice(clients, 1, #clients)
  end
  local ok, err = pcall(fn)
  vim.lsp.get_clients = orig
  if not ok then
    error(err, 0)
  end
end

M.tests = {
  -- 1 -------------------------------------------------------------------
  {
    name = "two_lsp_clients_use_own_encoding_one_callback_deterministic_winner",
    fn = function(ctx)
      local A = ctx.assert
      reset_ui()
      local lsp_ctx = require("utils.lsp-context")
      local lines = { "var s = \"a" .. EMOJI .. "b\"; // marker", "int other = 1;" }
      local buf, path = make_buf(ctx, lines, "cs", "lsp")
      -- cursor on `b` after the emoji: byte col = #'var s = "a' + 4
      local cur_byte = #('var s = "a') + 4
      vim.api.nvim_win_set_cursor(0, { 1, cur_byte })
      local uri = vim.uri_from_fname(path)

      -- ids deliberately unsorted: client 2 first in the list, client 1 second.
      local log = {}
      local c16 = fake_client(2, "utf-16", log)
      local c8 = fake_client(1, "utf-8", log)

      -- the same symbol `b";` expressed in each client's own encoding
      local start_byte = cur_byte
      local start_u16 = vim.str_utfindex(lines[1], start_byte, nil) -- fallback below
      start_u16 = select(2, vim.str_utfindex(lines[1], start_byte))
      local function loc16()
        return { uri = uri, range = { start = { line = 0, character = start_u16 }, ["end"] = { line = 0, character = start_u16 + 1 } } }
      end
      local function loc8()
        return { uri = uri, range = { start = { line = 0, character = start_byte }, ["end"] = { line = 0, character = start_byte + 1 } } }
      end

      with_clients({ c16, c8 }, function()
        local calls = {}
        lsp_ctx.get_implementation_context(function(code, label, info)
          table.insert(calls, { code = code, label = label, info = info })
        end)
        A.eq(#log, 2, "both capable clients are asked")
        local by_client = {}
        for _, e in ipairs(log) do
          by_client[e.client] = e.params.position.character
        end
        A.eq(by_client[1], cur_byte, "utf-8 client receives a byte offset")
        A.eq(by_client[2], start_u16, "utf-16 client receives a UTF-16 offset")
        A.neq(by_client[1], by_client[2], "multibyte text makes the encodings differ")

        -- higher id (client 2) answers first; nothing is delivered until both answered
        c16.respond(loc16())
        A.eq(#calls, 0, "callback waits for every client")
        c8.respond(loc8())
        A.eq(#calls, 1, "callback fires exactly once")
        A.eq(calls[1].info.client_id, 1, "lowest client id wins regardless of arrival order")
        A.eq(calls[1].info.encoding, "utf-8")
        A.eq(calls[1].info.span, { srow = 0, scol = start_byte, erow = 0, ecol = start_byte + 1 })
        A.truthy(calls[1].code and calls[1].code:find("marker", 1, true), "linked code returned")
        -- late/duplicate responses do nothing
        pcall(c8.respond, loc8())
        A.eq(#calls, 1)
      end)

      -- winner client errors -> next client (utf-16) is used with ITS encoding
      do
        local c16b = fake_client(2, "utf-16")
        local c8b = fake_client(1, "utf-8")
        with_clients({ c8b, c16b }, function()
          local calls = {}
          lsp_ctx.get_implementation_context(function(code, label, info)
            table.insert(calls, { code = code, info = info })
          end)
          c8b.respond(nil, { code = -32603, message = "boom" })
          c16b.respond(loc16())
          A.eq(#calls, 1)
          A.eq(calls[1].info.client_id, 2)
          A.eq(calls[1].info.span.scol, start_byte, "UTF-16 character offset converted to the right byte column")
        end)
      end

      -- buffer edited while servers were thinking -> no linked context, still once
      do
        local a = fake_client(1, "utf-16")
        with_clients({ a }, function()
          local calls = {}
          lsp_ctx.get_implementation_context(function(code, label)
            table.insert(calls, { code = code, label = label })
          end)
          vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "int other = 2;" })
          a.respond(loc16())
          A.eq(#calls, 1)
          A.eq(calls[1].code, nil, "stale result dropped")
        end)
      end

      -- one client never answers -> timeout resolves once and cancels the straggler
      do
        local fast = fake_client(1, "utf-16")
        local slow = fake_client(2, "utf-8")
        with_clients({ fast, slow }, function()
          local calls = {}
          lsp_ctx.get_implementation_context(function(code, label, info)
            table.insert(calls, { code = code, info = info })
          end, { timeout_ms = 20 })
          fast.respond(loc16())
          A.eq(#calls, 0)
          A.truthy(ctx.wait_until(function()
            return #calls > 0
          end, 1000), "timeout delivers")
          A.eq(#calls, 1)
          A.eq(calls[1].info.client_id, 1)
          A.eq(slow.cancelled, { 1 }, "straggler request cancelled")
          pcall(slow.respond, loc8())
          A.eq(#calls, 1, "late answer ignored")
        end)
      end

      -- no capable client -> immediate nil
      with_clients({}, function()
        local n, got = 0, "x"
        lsp_ctx.get_implementation_context(function(code)
          n = n + 1
          got = code
        end)
        A.eq(n, 1)
        A.eq(got, nil)
      end)
    end,
  },

  -- 2 -------------------------------------------------------------------
  {
    name = "multibyte_lsp_ranges_become_exact_byte_spans_and_apply_exactly_once_with_one_undo",
    fn = function(ctx)
      local A = ctx.assert
      reset_ui()
      local lsp_ctx = require("utils.lsp-context")
      local apply = require("utils.ai-apply")

      local s = "a" .. EMOJI .. "b"
      A.eq(lsp_ctx.position_to_byte(s, 3, "utf-16"), 5)
      A.eq(lsp_ctx.position_to_byte(s, 5, "utf-8"), 5)
      A.eq(lsp_ctx.position_to_byte(s, 2, "utf-32"), 5)
      A.eq(lsp_ctx.position_to_byte(s, 2, "utf-16"), 1, "inside a surrogate pair rounds down")
      A.eq(lsp_ctx.position_to_byte(s, 99, "utf-16"), #s, "past the end clamps")

      local line = 'string s = "h\195\169llo ' .. EMOJI .. " w\195\182rld\"; // tail"
      local buf = make_buf(ctx, { "first", line, "last" }, "cs", "mb")
      local want = EMOJI .. " w\195\182rld"
      local sb = line:find(want, 1, true) - 1
      local eb = sb + #want
      local function u16(byte)
        return select(2, vim.str_utfindex(line, byte))
      end
      local function u32(byte)
        return (select(1, vim.str_utfindex(line, byte)))
      end
      local ranges = {
        ["utf-16"] = { start = { line = 1, character = u16(sb) }, ["end"] = { line = 1, character = u16(eb) } },
        ["utf-8"] = { start = { line = 1, character = sb }, ["end"] = { line = 1, character = eb } },
        ["utf-32"] = { start = { line = 1, character = u32(sb) }, ["end"] = { line = 1, character = u32(eb) } },
      }

      for enc, range in pairs(ranges) do
        local target = lsp_ctx.range_to_target(buf, range, enc)
        A.truthy(target, enc .. " target built")
        A.eq(target.original, { want }, enc .. " captures exactly the multibyte slice")
        A.eq({ target.start_col, target.end_col }, { sb, eb }, enc .. " byte columns")
      end

      local target = lsp_ctx.range_to_target(buf, ranges["utf-16"], "utf-16")
      local before = lines_of(buf)
      capture_notify(function()
        local ok, _, session = apply.offer(target, fence("csharp", "REPLACED"), { filetype = "cs" })
        A.truthy(ok, "exact-range proposal previews")
        session.confirm()
        local ok2 = session.confirm()
        A.falsy(ok2, "second confirm is a no-op")
      end)
      local after = lines_of(buf)
      A.eq(after[1], "first")
      A.eq(after[3], "last")
      A.eq(after[2], line:sub(1, sb) .. "REPLACED" .. line:sub(eb + 1), "only the exact span changed; bytes around it intact")
      undo_in(buf)
      A.eq(lines_of(buf), before, "one undo restores the original bytes")

      -- range through the end of buffer clamps; reversed/garbage ranges are refused
      local t2 = lsp_ctx.range_to_target(buf, { start = { line = 2, character = 1 }, ["end"] = { line = 50, character = 0 } }, "utf-16")
      A.eq(t2.original, { "ast" })
      A.eq(lsp_ctx.range_to_target(buf, { start = { line = 1, character = 5 }, ["end"] = { line = 1, character = 2 } }, "utf-16"), nil)
      A.eq(lsp_ctx.range_to_target(buf, { start = { line = 9, character = 0 }, ["end"] = { line = 9, character = 1 } }, "utf-16"), nil)
    end,
  },

  -- 3 -------------------------------------------------------------------
  {
    name = "reverse_forward_and_block_selections_give_the_same_exact_target",
    fn = function(ctx)
      local A = ctx.assert
      reset_ui()
      local apply = require("utils.ai-apply")
      local buf = make_buf(ctx, vim.deepcopy(ORIG), "cs", "sel")

      local fwd = apply.get_target({ mode = "V", anchor = 3, cursor = 7 })
      local rev = apply.get_target({ mode = "V", anchor = 7, cursor = 3 })
      local blk = apply.get_target({ mode = "\22", anchor = 7, cursor = 3 })
      local chr = apply.get_target({ mode = "v", anchor = 7, cursor = 3 })
      for _, t in ipairs({ fwd, rev, blk, chr }) do
        A.eq({ t.start, t.stop, t.kind }, { 3, 7, "replace" })
        A.eq(t.original, vim.list_slice(ORIG, 3, 7), "captures whole lines including multibyte text")
        A.eq(t.bufnr, buf)
        A.truthy(t.original_sha and t.name ~= nil, "binding fields captured")
      end
      A.eq(fwd.original_sha, rev.original_sha)
      A.eq(fwd.selection.reversed, false)
      A.eq(rev.selection.reversed, true)
      A.eq(apply.get_target({ mode = "V", anchor = 99, cursor = 7 }).stop, #ORIG, "clamped to the buffer")

      -- the live visual path: a real reverse selection (cursor above anchor)
      vim.api.nvim_win_set_cursor(0, { 6, 0 })
      vim.api.nvim_feedkeys("Vkk", "x", false)
      A.eq(vim.fn.mode(), "V")
      local live = apply.get_target()
      vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "x", false)
      A.eq({ live.start, live.stop }, { 4, 6 }, "live reverse selection normalised")
      A.eq(live.selection.reversed, true)

      -- apply replaces only the selected lines
      local before = lines_of(buf)
      capture_notify(function()
        local ok, _, session = apply.offer(rev, fence("csharp", "    // new body"), { filetype = "cs" })
        A.truthy(ok)
        A.truthy(session.confirm())
      end)
      local want = vim.list_extend(vim.list_slice(before, 1, 2), { "    // new body" })
      vim.list_extend(want, vim.list_slice(before, 8, 8))
      A.eq(lines_of(buf), want)

      -- insert target keeps its anchor line
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      local ins = apply.get_target({ mode = "n" })
      A.eq({ ins.kind, ins.start, ins.stop }, { "insert", 2, 1 })
      A.eq(ins.anchor_line, vim.api.nvim_buf_get_lines(buf, 1, 2, false)[1])
    end,
  },

  -- 4 -------------------------------------------------------------------
  {
    name = "changed_line_is_never_overwritten_before_or_after_the_preview",
    fn = function(ctx)
      local A = ctx.assert
      reset_ui()
      local apply = require("utils.ai-apply")
      local buf = make_buf(ctx, vim.deepcopy(ORIG), "cs", "chg")
      local reply = fence("csharp", "    int Add(int a, int b) => a + b;")

      -- (a) a line inside the range changes between request and preview
      local t = apply.selection_target(buf, 3, 7)
      vim.api.nvim_buf_set_lines(buf, 5, 6, false, { "        return a - b; // user edit" })
      local snapshot = lines_of(buf)
      local ok, reason
      capture_notify(function()
        ok, reason = apply.offer(t, reply, { filetype = "cs" })
      end)
      A.falsy(ok)
      A.truthy(reason == "buffer_changed" or reason == "target_changed", "rejected: " .. tostring(reason))
      A.eq(apply.open_previews(), 0, "no preview opened for a stale target")
      A.eq(lines_of(buf), snapshot, "buffer untouched")

      -- (b) the range line changes AFTER the preview opened
      local t2 = apply.selection_target(buf, 3, 7)
      local msgs = capture_notify(function()
        local ok2, _, session = apply.offer(t2, reply, { filetype = "cs" })
        A.truthy(ok2)
        vim.api.nvim_buf_set_lines(buf, 5, 6, false, { "        return 42;" })
        snapshot = lines_of(buf)
        local applied, why = session.confirm()
        A.falsy(applied)
        A.eq(why, "target_changed")
        A.eq(apply.open_previews(), 0, "rejected preview is closed")
        A.falsy(session.confirm(), "cannot be retried")
      end)
      A.eq(lines_of(buf), snapshot, "edited buffer untouched")
      A.truthy(#msgs > 0, "user is told why")

      -- (c) a line OUTSIDE the range changes after the preview opened (tick moved)
      local t3 = apply.selection_target(buf, 3, 7)
      capture_notify(function()
        local _, _, session = apply.offer(t3, reply, { filetype = "cs" })
        vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "class Sample // edited" })
        snapshot = lines_of(buf)
        local applied, why = session.confirm()
        A.falsy(applied)
        A.eq(why, "buffer_changed")
      end)
      A.eq(lines_of(buf), snapshot)

      -- (d) a stale request tick (edit elsewhere between request and preview) is refused too
      local t4 = apply.selection_target(buf, 3, 7)
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "class Sample // edited again" })
      snapshot = lines_of(buf)
      capture_notify(function()
        local ok4, why4 = apply.offer(t4, reply, { filetype = "cs" })
        A.falsy(ok4)
        A.eq(why4, "buffer_changed")
      end)
      A.eq(lines_of(buf), snapshot)

      -- (e) a renamed buffer is a different file
      local t5 = apply.selection_target(buf, 3, 7)
      vim.api.nvim_buf_set_name(buf, vim.api.nvim_buf_get_name(buf) .. ".renamed")
      capture_notify(function()
        local ok5, why5 = apply.offer(t5, reply, { filetype = "cs" })
        A.falsy(ok5)
        A.eq(why5, "buffer_renamed")
      end)

      -- (f) read-only buffer
      local buf2 = make_buf(ctx, vim.deepcopy(ORIG), "cs", "ro")
      local t6 = apply.selection_target(buf2, 3, 7)
      vim.bo[buf2].modifiable = false
      capture_notify(function()
        local ok6, why6 = apply.offer(t6, reply, { filetype = "cs" })
        A.falsy(ok6)
        A.eq(why6, "not_modifiable")
      end)
      A.eq(lines_of(buf2), ORIG)
    end,
  },

  -- 5 -------------------------------------------------------------------
  {
    name = "wiped_buffer_is_a_clean_no_op_before_and_after_preview",
    fn = function(ctx)
      local A = ctx.assert
      reset_ui()
      local apply = require("utils.ai-apply")
      local reply = fence("csharp", "    // gone")

      local victim = make_buf(ctx, vim.deepcopy(ORIG), "cs", "wipe1")
      local bystander = make_buf(ctx, vim.deepcopy(ORIG), "cs", "wipe_by")
      local t = apply.selection_target(victim, 3, 7)
      vim.api.nvim_buf_delete(victim, { force = true })
      capture_notify(function()
        local ok, why = apply.offer(t, reply, { filetype = "cs" })
        A.falsy(ok)
        A.eq(why, "buffer_gone")
      end)
      A.eq(apply.open_previews(), 0)
      A.eq(lines_of(bystander), ORIG, "other buffers never receive the proposal")

      -- wiped after the preview opened
      local victim2 = make_buf(ctx, vim.deepcopy(ORIG), "cs", "wipe2")
      local t2 = apply.selection_target(victim2, 3, 7)
      local session
      capture_notify(function()
        local ok, _, s = apply.offer(t2, reply, { filetype = "cs" })
        A.truthy(ok)
        session = s
      end)
      local a_cb = find_buf_keymap_cb(session.buf, "a")
      A.truthy(a_cb)
      vim.api.nvim_buf_delete(victim2, { force = true })
      capture_notify(function()
        local applied, why
        A.truthy(pcall(function()
          a_cb()
          applied, why = session.confirm()
        end), "no error is thrown")
        A.falsy(applied)
      end)
      A.eq(apply.open_previews(), 0)
      A.eq(lines_of(bystander), ORIG)

      -- the wiped target's float cleanup: nothing left open
      local floats = 0
      for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(w).relative ~= "" then
          floats = floats + 1
        end
      end
      A.eq(floats, 0, "preview float closed")

      -- unloaded (not wiped) buffer
      local b3 = make_buf(ctx, vim.deepcopy(ORIG), "cs", "unload")
      local t3 = apply.selection_target(b3, 3, 7)
      vim.cmd("enew")
      vim.api.nvim_buf_delete(b3, { unload = true, force = true })
      capture_notify(function()
        local ok, why = apply.offer(t3, reply, { filetype = "cs" })
        A.falsy(ok)
        A.truthy(why == "buffer_unloaded" or why == "buffer_gone", tostring(why))
      end)
    end,
  },

  -- 6 -------------------------------------------------------------------
  {
    name = "multiple_partial_and_empty_fences_are_refused_one_eligible_fence_is_accepted",
    fn = function(ctx)
      local A = ctx.assert
      reset_ui()
      local apply = require("utils.ai-apply")

      -- extraction
      local blocks, partial = apply.code_blocks("x\n```csharp\nA\n```\ny\n```c#\nB\n```\n")
      A.eq(#blocks, 2)
      A.eq(blocks[2].lang, "c#", "c# label recognised")
      A.eq(partial, nil)
      local b2, p2 = apply.code_blocks("```cs\nA\n```\n```cs\nB(")
      A.eq(#b2, 1)
      A.truthy(p2 and p2.code == "B(", "unterminated fence reported as partial")
      local b3 = apply.code_blocks("```cs\nA\n```lua\nstill code\n```\n")
      A.eq(b3[1].code, "A\n```lua\nstill code", "info-string fence inside a block is content")
      A.eq(apply.code_blocks("a\r\n```cs\r\nx\r\n```\r\n")[1].code, "x", "CRLF replies handled")
      A.eq(#apply.code_blocks("inline ```code``` here"), 0, "inline backticks are not fences")

      local function try(reply, ft)
        local buf = make_buf(ctx, vim.deepcopy(ORIG), ft or "cs", "fence")
        local t = apply.selection_target(buf, 3, 7)
        local ok, why, session
        capture_notify(function()
          ok, why, session = apply.offer(t, reply, { filetype = ft or "cs" })
        end)
        return buf, ok, why, session
      end

      -- two competing C# fences
      local buf, ok, why = try(fence("csharp", "int A() => 1;") .. "\nor\n" .. fence("csharp", "int A() => 2;"))
      A.falsy(ok)
      A.eq(why, "ambiguous_blocks")
      A.eq(lines_of(buf), ORIG, "nothing changed")
      A.eq(apply.open_previews(), 0)

      -- two unlabelled fences
      buf, ok, why = try(fence(nil, "one") .. "\n" .. fence(nil, "two"))
      A.falsy(ok)
      A.eq(why, "ambiguous_blocks")
      A.eq(lines_of(buf), ORIG)

      -- partial (truncated) reply
      buf, ok, why = try("Here:\n```csharp\nint A() =>")
      A.falsy(ok)
      A.eq(why, "incomplete_response")
      A.eq(lines_of(buf), ORIG)
      buf, ok, why = try(fence("csharp", "int A() => 1;") .. "\nand also\n```csharp\nint B(")
      A.falsy(ok)
      A.eq(why, "incomplete_response", "a complete fence followed by a cut-off one is still partial")

      -- empty fence
      buf, ok, why = try("```csharp\n\n```")
      A.falsy(ok)
      A.eq(why, "empty_proposal")
      A.eq(lines_of(buf), ORIG)

      -- a lone diff fence is not code to splice in
      buf, ok, why = try(fence("diff", "-a\n+b"))
      A.falsy(ok)
      A.eq(why, "ambiguous_blocks")

      -- identical proposal
      buf, ok, why = try(fence("csharp", table.concat(vim.list_slice(ORIG, 3, 7), "\n")))
      A.falsy(ok)
      A.eq(why, "no_change")

      -- no fence at all (replace) stays a raw-text view, never an edit
      buf, ok, why = try("Sorry, I cannot do that.")
      A.falsy(ok)
      A.eq(why, "no_code_block")
      A.eq(lines_of(buf), ORIG)
      reset_ui()

      -- exactly one eligible block among explanatory non-code fences
      buf, ok, why = try(
        "Changes:\n" .. fence("diff", "-a\n+b") .. "\nFull code:\n" .. fence("csharp", "    int Add(int a, int b) => a + b;")
      )
      A.truthy(ok, tostring(why))
      A.eq(apply.open_previews(), 1)
      reset_ui()

      -- a single fence with an odd-but-code label is accepted
      buf, ok, why = try(fence("c-sharp", "    int Add(int a, int b) => a + b;"))
      A.truthy(ok, tostring(why))
      reset_ui()

      -- CRLF in the reply never leaks "\r" into the buffer
      local buf5, _, _, session = try("```cs\r\n    int Add(int a, int b) => a + b;\r\n```\r\n")
      capture_notify(function()
        A.truthy(session.confirm())
      end)
      A.eq(lines_of(buf5)[3], "    int Add(int a, int b) => a + b;")
      A.falsy(table.concat(lines_of(buf5), "\n"):find("\r", 1, true))
    end,
  },

  -- 7 -------------------------------------------------------------------
  {
    name = "cancelled_superseded_and_scrubbed_previews_cannot_apply",
    fn = function(ctx)
      local A = ctx.assert
      reset_ui()
      local apply = require("utils.ai-apply")
      local buf = make_buf(ctx, vim.deepcopy(ORIG), "cs", "cancel")
      local reply = fence("csharp", "    // proposal")

      -- user closes the float with q, then a stale `a` callback is invoked
      local t = apply.selection_target(buf, 3, 7)
      local session
      capture_notify(function()
        local ok, _, s = apply.offer(t, reply, { filetype = "cs" })
        A.truthy(ok)
        session = s
      end)
      local a_cb = find_buf_keymap_cb(session.buf, "a")
      local q_cb = find_buf_keymap_cb(session.buf, "q")
      A.truthy(a_cb and q_cb)
      q_cb()
      A.eq(session.state, "cancelled")
      A.eq(apply.open_previews(), 0)
      capture_notify(function()
        a_cb()
        A.falsy(session.confirm())
      end)
      A.eq(lines_of(buf), ORIG, "cancelled preview changed nothing")

      -- :close / wipe also cancels
      local s2
      capture_notify(function()
        local _, _, s = apply.offer(apply.selection_target(buf, 3, 7), reply, { filetype = "cs" })
        s2 = s
      end)
      vim.api.nvim_win_close(s2.win, true)
      A.eq(s2.state, "cancelled")
      capture_notify(function()
        A.falsy(s2.confirm())
      end)
      A.eq(lines_of(buf), ORIG)

      -- superseded: only the newest preview is live
      local first, second
      capture_notify(function()
        local _, _, s1 = apply.offer(apply.selection_target(buf, 3, 7), reply, { filetype = "cs" })
        first = s1
        local _, _, s = apply.offer(apply.selection_target(buf, 3, 7), fence("csharp", "    // newer"), { filetype = "cs" })
        second = s
      end)
      A.eq(first.state, "cancelled")
      A.eq(apply.open_previews(), 1)
      capture_notify(function()
        A.falsy(first.confirm())
        A.truthy(second.confirm())
      end)
      A.eq(lines_of(buf)[3], "    // newer")
      A.eq(#lines_of(buf), 3 + 1, "only the newest, once")

      -- programmatic scrub
      local buf2 = make_buf(ctx, vim.deepcopy(ORIG), "cs", "scrub")
      local s3
      capture_notify(function()
        local _, _, s = apply.offer(apply.selection_target(buf2, 3, 7), reply, { filetype = "cs" })
        s3 = s
      end)
      A.eq(apply.cancel_previews("scrubbed"), 1)
      capture_notify(function()
        A.falsy(s3.confirm())
      end)
      A.eq(lines_of(buf2), ORIG)
    end,
  },

  -- 8 -------------------------------------------------------------------
  {
    name = "confirmed_range_changes_once_and_a_single_undo_restores_it",
    fn = function(ctx)
      local A = ctx.assert
      reset_ui()
      local apply = require("utils.ai-apply")
      local buf = make_buf(ctx, vim.deepcopy(ORIG), "cs", "undo")

      -- an earlier edit in the same buffer must stay separate from the apply
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "class Sample // earlier edit" })
      local before = lines_of(buf)
      local seq_before = vim.api.nvim_buf_call(buf, function()
        return vim.fn.undotree().seq_cur
      end)

      local t = apply.selection_target(buf, 7, 3) -- reverse
      local session
      capture_notify(function()
        local ok, _, s = apply.offer(t, fence("csharp", "    int Add(int a, int b) => a + b;"), { filetype = "cs" })
        A.truthy(ok)
        session = s
      end)
      local a_cb = find_buf_keymap_cb(session.buf, "a")
      local msgs = capture_notify(function()
        a_cb()
        -- a second `a` press (keymap gone / session consumed) and a direct confirm must not re-apply
        pcall(a_cb)
        A.falsy(session.confirm())
      end)
      local after = lines_of(buf)
      A.eq(after, { before[1], before[2], "    int Add(int a, int b) => a + b;", before[8] }, "only the confirmed range changed")
      local applied_msgs = 0
      for _, m in ipairs(msgs) do
        if m.msg:find("^Applied") then
          applied_msgs = applied_msgs + 1
        end
      end
      A.eq(applied_msgs, 1, "applied exactly once")
      local seq_after = vim.api.nvim_buf_call(buf, function()
        return vim.fn.undotree().seq_cur
      end)
      A.eq(seq_after, seq_before + 1, "exactly one undo step")
      undo_in(buf)
      A.eq(lines_of(buf), before, "one undo restores the range and keeps the earlier edit")
      vim.api.nvim_buf_call(buf, function()
        vim.cmd("silent redo")
      end)
      A.eq(lines_of(buf), after, "redo re-applies the same single change")

      -- insert flow: single, undoable
      vim.api.nvim_win_set_cursor(0, { 3, 0 })
      local ins = apply.get_target({ mode = "n" })
      local pre = lines_of(buf)
      capture_notify(function()
        local ok, _, s = apply.offer(ins, fence("csharp", "    /// <summary>Adds.</summary>"), { filetype = "cs" })
        A.truthy(ok)
        A.truthy(s.confirm())
        A.falsy(s.confirm())
      end)
      local now = lines_of(buf)
      A.eq(#now, #pre + 1)
      A.eq(now[3], "    /// <summary>Adds.</summary>")
      undo_in(buf)
      A.eq(lines_of(buf), pre)
    end,
  },

  -- 9 -------------------------------------------------------------------
  {
    name = "scratch_test_output_preserved_and_never_edits_the_source",
    fn = function(ctx)
      local A = ctx.assert
      reset_ui()
      local apply = require("utils.ai-apply")
      local buf = make_buf(ctx, vim.deepcopy(ORIG), "cs", "scratch")
      local tick = vim.api.nvim_buf_get_changedtick(buf)
      local target = apply.selection_target(buf, 3, 7)
      local test_src = "using Xunit;\npublic class SampleTests { [Fact] public void Adds() {} }"
      local reply = "Tests:\n" .. fence("csharp", test_src) .. "\nand a note:\n" .. fence("text", "ignored")

      local wins_before = #vim.api.nvim_list_wins()
      local ok, scratch
      capture_notify(function()
        -- invoked from a floating window, like the ai-tools `r` key
        local fbuf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_open_win(fbuf, true, { relative = "editor", row = 1, col = 1, width = 20, height = 5 })
        local _
        ok, _, scratch = apply.offer(target, reply, { open_buffer = true, filetype = "cs" })
        close_all_floats()
      end)
      A.truthy(ok)
      A.truthy(type(scratch) == "number" and vim.api.nvim_buf_is_valid(scratch))
      A.eq(lines_of(scratch), vim.split(test_src, "\n"), "first block opened in the scratch buffer")
      A.eq(vim.bo[scratch].filetype, "cs")
      A.eq(vim.bo[scratch].bufhidden, "hide")
      A.eq(#vim.api.nvim_list_wins(), wins_before + 1, "one new split")
      A.eq(vim.api.nvim_win_get_buf(0), scratch, "shown in the new split")
      A.eq(lines_of(buf), ORIG, "source untouched")
      A.eq(vim.api.nvim_buf_get_changedtick(buf), tick)
      A.eq(apply.open_previews(), 0, "no apply preview for scratch output")

      -- works even when the source changed or was wiped (scratch needs no binding)
      vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "class Sample // moved on" })
      vim.api.nvim_buf_delete(buf, { force = true })
      local ok2, scratch2
      capture_notify(function()
        local _
        ok2, _, scratch2 = apply.offer(target, fence("csharp", "// t"), { open_buffer = true })
      end)
      A.truthy(ok2)
      A.eq(lines_of(scratch2), { "// t" })

      -- kind "new" and a truncated reply: partial output still opens (not silently dropped)
      local ok3, scratch3
      capture_notify(function()
        local _
        ok3, _, scratch3 = apply.offer({ kind = "new" }, "```csharp\nvar partial = 1;", {})
      end)
      A.truthy(ok3)
      A.eq(lines_of(scratch3), { "var partial = 1;" })
      reset_ui()
    end,
  },

  -- 10 ------------------------------------------------------------------
  {
    name = "ai_tools_r_key_previews_bound_target_scrub_cancels_and_no_stale_target_fallback",
    fn = function(ctx)
      local A = ctx.assert
      reset_ui()
      local policy = require("coach.policy")
      local ai_cfg = require("config.ai")
      local ai_tools = require("ai-tools")
      local apply = require("utils.ai-apply")
      local lsp_ctx = require("utils.lsp-context")

      pcall(vim.uv.run, "nowait")
      ctx.http.reset()
      policy.reset()
      ai_tools.reset_state_for_tests()
      local work = ctx.storage.path("apply_aitools/work")
      vim.fn.mkdir(work, "p")
      policy.set_personal_roots({ work })
      vim.env.OPENROUTER_API_KEY = "sk-or-p18-test-key"
      vim.env.AI_API_BASE = nil
      ai_cfg.set_api_base(nil)
      ai_cfg.refresh_config()

      local path = vim.fs.joinpath(work, "Sample.cs")
      write_file(path, table.concat(ORIG, "\n") .. "\n")
      local function open_work_buf()
        local b = vim.api.nvim_create_buf(true, false)
        vim.api.nvim_buf_set_name(b, path .. "." .. tostring(b))
        vim.api.nvim_buf_set_lines(b, 0, -1, false, vim.deepcopy(ORIG))
        vim.bo[b].filetype = "cs"
        vim.api.nvim_set_current_buf(b)
        return b
      end

      local PROPOSAL = "    int Add(int a, int b) => a + b; // P18"
      local reply = "Refactored:\n" .. fence("csharp", PROPOSAL) .. "\nDone."
      ctx.http.mock_http(function(call)
        if call.opts and call.opts.stream then
          call.opts.stream(nil, "data: " .. vim.json.encode({ choices = { { delta = { content = reply } } } }))
          call.opts.stream(nil, "data: [DONE]")
        end
        if call.opts and call.opts.callback then
          call.opts.callback({
            status = 200,
            body = vim.json.encode({ choices = { { message = { content = reply } } } }),
          })
        end
        return { status = 200 }
      end)

      local orig_input, orig_impl = vim.ui.input, lsp_ctx.get_implementation_context
      lsp_ctx.get_implementation_context = function(cb)
        cb(nil, nil)
      end
      local function run(fn)
        local ok, err = pcall(function()
          capture_notify(fn)
        end)
        vim.ui.input = orig_input
        lsp_ctx.get_implementation_context = orig_impl
        close_all_floats()
        if not ok then
          error(err, 0)
        end
      end

      local function result_float_buf()
        return vim.api.nvim_get_current_buf()
      end
      local function ask_refactor(buf, target)
        vim.api.nvim_set_current_buf(buf)
        ai_tools.ask("refactor", {
          captured_ctx = {
            code = table.concat(target.original, "\n"),
            errors = "",
            filetype = "cs",
            target = target,
          },
        })
        A.truthy(ctx.wait_until(function()
          return table.concat(ai_tools._get_buffer_lines(), "\n"):find("P18", 1, true) ~= nil
        end, 1000), "reply rendered")
      end

      run(function()
        -- happy path with a reverse selection target
        local buf = open_work_buf()
        local target = apply.selection_target(buf, 7, 3)
        ask_refactor(buf, target)
        local r_cb = find_buf_keymap_cb(result_float_buf(), "r")
        A.truthy(r_cb, "r keymap bound")
        r_cb()
        A.eq(apply.open_previews(), 1, "r opens exactly one bound preview")
        local a_cb = find_buf_keymap_cb(vim.api.nvim_get_current_buf(), "a")
        A.truthy(a_cb)
        a_cb()
        a_cb()
        A.eq(lines_of(buf), { ORIG[1], ORIG[2], PROPOSAL, ORIG[8] }, "only the selected range changed, once")
        undo_in(buf)
        A.eq(lines_of(buf), ORIG, "one undo")
        close_all_floats()

        -- buffer edited between the answer and `r` -> nothing applied
        ai_tools.reset_state_for_tests()
        local buf2 = open_work_buf()
        local target2 = apply.selection_target(buf2, 3, 7)
        ask_refactor(buf2, target2)
        local r2 = find_buf_keymap_cb(result_float_buf(), "r")
        vim.api.nvim_buf_set_lines(buf2, 5, 6, false, { "        return 0; // user was here" })
        local snap = lines_of(buf2)
        r2()
        A.eq(apply.open_previews(), 0)
        A.eq(lines_of(buf2), snap, "changed buffer is never overwritten")
        close_all_floats()

        -- scrubbing the output cancels an open preview
        ai_tools.reset_state_for_tests()
        local buf3 = open_work_buf()
        ask_refactor(buf3, apply.selection_target(buf3, 3, 7))
        find_buf_keymap_cb(result_float_buf(), "r")()
        A.eq(apply.open_previews(), 1)
        ai_tools.clear_cached_output("test_scrub")
        A.eq(apply.open_previews(), 0, "scrub cancels the preview")
        A.eq(lines_of(buf3), ORIG)
        close_all_floats()

        -- a general question has no target: `r` must NOT fall back to the previous request's target
        ai_tools.reset_state_for_tests()
        local buf4 = open_work_buf()
        ask_refactor(buf4, apply.selection_target(buf4, 3, 7)) -- seeds state.last_context
        close_all_floats()
        ai_tools.ask("ask_general", { user_prompt = "what is a span?" })
        A.truthy(ctx.wait_until(function()
          return table.concat(ai_tools._get_buffer_lines(), "\n"):find("P18", 1, true) ~= nil and ai_tools._is_window_open()
        end, 1000))
        local r4 = find_buf_keymap_cb(result_float_buf(), "r")
        A.truthy(r4)
        r4()
        A.eq(apply.open_previews(), 0, "no stale-target preview")
        A.eq(lines_of(buf4), ORIG)
      end)
    end,
  },
}

return M
