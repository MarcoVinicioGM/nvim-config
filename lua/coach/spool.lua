-- coach/spool.lua
-- Crash-safe, single-writer-segment JSONL spool (v4 P12).
-- Owns durable writes for events, concepts, and diff handoffs under <data_dir>/spool/<stream>/:
--   * active/   — per-writer in-progress segment (never eligible for bridge delivery)
--   * ready/    — immutable, fsync'd, closed, newline-terminated committed segments
--   * claimed/  — segment atomically renamed while in flight
--   * done/     — fully acknowledged segments (only moved after durable cursor update)
--   * held/     — uncertain handoff deliveries retained for reconciliation
--   * cursor.json — durable acknowledgement cursor, migration offset, quarantine & auth state
--
-- Design invariants:
--   * All durable queue appends (events, concepts, handoffs, quarantine) go through this module.
--   * Flush (fsync) and close before making a segment eligible in ready/.
--   * Claim ready segments by atomic rename.
--   * Advance ack cursor ONLY after durable acknowledgement; never beyond ack_offset.
--   * Preserve incomplete tails (lines without trailing '\n'); never quarantine or skip them.
--   * Isolate invalid complete ('\n'-terminated) lines locally in quarantine/ without duplicates.
--   * Recover abandoned claimed/ segments on startup/drain.
--   * Never rotate away unsent bytes. Never silently delete legacy files.
--   * Disk write/fsync/rename failures surface sync_state = "unknown" and never advance cursors.
--   * Neovim 0.10.4 API floor only (vim.uv, vim.fs.joinpath, vim.json).

local M = {}

local STREAMS = {
  events = { legacy_name = "events.jsonl", quarantine_name = "events" },
  concepts = { legacy_name = "concept_inbox.jsonl", quarantine_name = "concept_inbox" },
  handoffs = { legacy_name = "pending_diff_reviews.jsonl", quarantine_name = "pending_diff_reviews" },
}

local DEFAULT_MAX_SEGMENT_BYTES = 64 * 1024 -- 64 KiB
local DEFAULT_MAX_SEGMENT_RECORDS = 100
local DEFAULT_BACKOFF_BASE_SEC = 5
local DEFAULT_BACKOFF_MAX_SEC = 300

local state = {
  fs_override = nil,
  writer_seq = 0,
  order_seq = 0,
  process_writer_id = nil,
  -- Track in-memory disk error per (base_dir .. ":" .. stream) so even if cursor.json
  -- cannot be written, status accurately reports sync_state = "unknown".
  disk_errors = {},
  -- Track mirror byte bounds per (legacy_path) written by this process so migrate_legacy
  -- never re-ingests lines that spool.append already committed to ready/.
  mirror_written_ranges = {},
  -- Keep in-memory legacy read cache? No — keep simple and deterministic.
}

local function join_path(...)
  if vim and vim.fs and vim.fs.joinpath then
    return vim.fs.joinpath(...)
  end
  return table.concat({ ... }, "/")
end

local function dirname(path)
  if type(path) ~= "string" then
    return "."
  end
  return (path:match("^(.*)[/\\][^/\\]+$") or ".")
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

local function get_process_writer_id()
  if not state.process_writer_id then
    state.process_writer_id = "w" .. random_hex(4)
  end
  return state.process_writer_id
end

local function next_order_key()
  state.order_seq = state.order_seq + 1
  return string.format("%010d-%06d", os.time(), state.order_seq % 1000000)
end

local function stream_meta(stream)
  local meta = STREAMS[stream]
  if not meta then
    error("unknown spool stream: " .. tostring(stream))
  end
  return meta
end

local function error_key(base_dir, stream)
  return tostring(base_dir or "") .. "::" .. tostring(stream or "")
end

-- ==================== INJECTABLE FS PRIMITIVES (FOR DISK-FAILURE TESTS) ====================

local function call_fs_hook(op, ...)
  if state.fs_override and state.fs_override[op] then
    return state.fs_override[op](...)
  end
  return nil, nil, false -- not handled
end

--- Override low-level filesystem operations (for deterministic disk failure simulation in tests).
--- Pass nil to restore normal vim.uv / Lua I/O operations.
--- Supported hooks: mkdir(dir), write_file(path, data, mode), append_file(path, data, mode),
--- rename(src, dst), fsync(fd), read_file(path), unlink(path).
function M.set_fs_hooks(hooks)
  state.fs_override = hooks
end

local function ensure_dir(dir)
  if not dir or dir == "" then
    return false, "empty_dir"
  end
  local r1, e1, handled = call_fs_hook("mkdir", dir)
  if handled then
    return r1, e1
  end
  if vim and vim.fn and vim.fn.mkdir then
    local ok, res = pcall(vim.fn.mkdir, dir, "p")
    if ok and res ~= 0 then
      return true, nil
    end
    return false, "mkdir_failed"
  end
  return true, nil
end

local function fs_stat(path)
  local uv = vim and vim.uv
  if uv and uv.fs_stat then
    local ok, st = pcall(uv.fs_stat, path)
    if ok and st then
      return st
    end
    return nil
  end
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local sz = f:seek("end") or 0
  f:close()
  return { size = sz, type = "file" }
end

local function fs_unlink(path)
  local r1, e1, handled = call_fs_hook("unlink", path)
  if handled then
    return r1, e1
  end
  local uv = vim and vim.uv
  if uv and uv.fs_unlink then
    local ok, err = uv.fs_unlink(path)
    return ok ~= nil and ok ~= false, err
  end
  local ok, err = os.remove(path)
  return ok ~= nil and ok ~= false, err
end

local function fs_rename(src, dst)
  local r1, e1, handled = call_fs_hook("rename", src, dst)
  if handled then
    return r1, e1
  end
  local uv = vim and vim.uv
  if uv and uv.fs_rename then
    local ok, err = uv.fs_rename(src, dst)
    if ok then
      return true, nil
    end
    return false, err or "rename_failed"
  end
  local ok, err = os.rename(src, dst)
  if ok then
    return true, nil
  end
  return false, err or "rename_failed"
end

local function fs_read_all(path)
  local r1, e1, handled = call_fs_hook("read_file", path)
  if handled then
    return r1, e1
  end
  local f, err = io.open(path, "rb")
  if not f then
    return nil, err or "open_failed"
  end
  local data = f:read("*a")
  f:close()
  return data or "", nil
end

--- Synchronously write, fsync, and close a file (for atomic segments, cursors, and quarantine).
local function fs_write_sync(path, data, flags, mode)
  flags = flags or "w"
  mode = mode or 384 -- 0600
  local hook_name = (flags == "a") and "append_file" or "write_file"
  local r1, e1, handled = call_fs_hook(hook_name, path, data, mode)
  if handled then
    return r1, e1
  end

  local uv = vim and vim.uv
  if uv and uv.fs_open and uv.fs_write and uv.fs_close then
    local fd, open_err = uv.fs_open(path, flags, mode)
    if not fd then
      return false, open_err or "open_failed"
    end
    local pos = (flags == "a") and -1 or 0
    local wrote, write_err = uv.fs_write(fd, data, pos)
    if write_err or wrote == nil then
      pcall(uv.fs_close, fd)
      return false, write_err or "write_failed"
    end
    if uv.fs_fsync then
      local sync_hook, sync_err, sync_handled = call_fs_hook("fsync", fd, path)
      if sync_handled then
        if not sync_hook then
          pcall(uv.fs_close, fd)
          return false, sync_err or "fsync_failed"
        end
      else
        local ok_sync, err_sync = uv.fs_fsync(fd)
        if not ok_sync then
          -- Some pseudo-filesystems report EINVAL on fsync; ignore only EINVAL.
          if err_sync and not tostring(err_sync):find("EINVAL", 1, true) then
            pcall(uv.fs_close, fd)
            return false, err_sync
          end
        end
      end
    end
    local ok_close, close_err = uv.fs_close(fd)
    if not ok_close then
      return false, close_err or "close_failed"
    end
    return true, nil
  end

  local f, f_err = io.open(path, flags == "a" and "ab" or "wb")
  if not f then
    return false, f_err or "io_open_failed"
  end
  local ok_w, w_err = f:write(data)
  if not ok_w then
    f:close()
    return false, w_err or "io_write_failed"
  end
  pcall(function()
    f:flush()
  end)
  local ok_c, c_err = f:close()
  if not ok_c then
    return false, c_err or "io_close_failed"
  end
  return true, nil
end

--- Atomic replace: write temp file, fsync, close, rename over target.
local function fs_write_atomic(path, data, mode)
  local ok_dir, dir_err = ensure_dir(dirname(path))
  if not ok_dir then
    return false, dir_err
  end
  local tmp = path .. ".tmp." .. get_process_writer_id() .. "." .. random_hex(3)
  local ok_w, w_err = fs_write_sync(tmp, data, "w", mode or 384)
  if not ok_w then
    pcall(fs_unlink, tmp)
    return false, w_err
  end
  local ok_r, r_err = fs_rename(tmp, path)
  if not ok_r then
    pcall(fs_unlink, tmp)
    return false, r_err
  end
  return true, nil
end

local function list_dir_files(dir)
  local uv = vim and vim.uv
  if uv and uv.fs_scandir and uv.fs_scandir_next then
    local req = uv.fs_scandir(dir)
    if not req then
      return {}
    end
    local out = {}
    while true do
      local name, typ = uv.fs_scandir_next(req)
      if not name then
        break
      end
      if typ == "file" or typ == nil then
        table.insert(out, name)
      end
    end
    table.sort(out)
    return out
  end
  return {}
end

-- ==================== DIRECTORY LAYOUT ====================

function M.stream_dirs(base_dir, stream)
  stream_meta(stream)
  local root = join_path(base_dir, "spool", stream)
  return {
    root = root,
    active = join_path(root, "active"),
    ready = join_path(root, "ready"),
    claimed = join_path(root, "claimed"),
    done = join_path(root, "done"),
    held = join_path(root, "held"),
    cursor = join_path(root, "cursor.json"),
    quarantine_dir = join_path(base_dir, "quarantine"),
    legacy = join_path(base_dir, STREAMS[stream].legacy_name),
  }
end

function M.ensure_dirs(base_dir, stream)
  local d = M.stream_dirs(base_dir, stream)
  for _, p in ipairs({ d.active, d.ready, d.claimed, d.done, d.held, d.quarantine_dir }) do
    local ok, err = ensure_dir(p)
    if not ok then
      return false, err, d
    end
  end
  return true, nil, d
end

local function record_disk_error(base_dir, stream, err)
  state.disk_errors[error_key(base_dir, stream)] = tostring(err or "disk_error")
end

local function clear_disk_error(base_dir, stream)
  state.disk_errors[error_key(base_dir, stream)] = nil
end

function M.get_disk_error(base_dir, stream)
  return state.disk_errors[error_key(base_dir, stream)]
end

function M.clear_disk_errors(base_dir)
  if not base_dir then
    state.disk_errors = {}
    return
  end
  local prefix = tostring(base_dir) .. "::"
  for k, _ in pairs(state.disk_errors) do
    if k:sub(1, #prefix) == prefix then
      state.disk_errors[k] = nil
    end
  end
end

-- ==================== CURSOR PERSISTENCE ====================

local function default_cursor()
  return {
    version = 2,
    active_segment = nil,
    ack_offset = 0,
    ack_count = 0,
    claimed_segment = nil,
    claim_id = nil,
    claim_started_epoch = 0,
    quarantined_offsets = {}, -- [offset_str] = true for active_segment only
    quarantined_count = 0,
    held_uncertain = 0,
    partial_tail_count = 0,
    stalled_partials = {}, -- [segment_name] = byte_offset of preserved incomplete tail
    legacy_migrated_bytes = 0,
    legacy_quarantined_offsets = {}, -- [offset_str] = true
    legacy_done_once = false,
    auth_blocked = false,
    auth_settings_sig = nil,
    consecutive_failures = 0,
    backoff_until_epoch = 0,
    last_sync_ts = nil,
    last_sync_epoch = 0,
    last_error = nil,
    disk_error = false,
  }
end

function M.read_cursor(base_dir, stream)
  local d = M.stream_dirs(base_dir, stream)
  local c = default_cursor()
  local content = fs_read_all(d.cursor)
  if content and content ~= "" then
    local ok, data = json_decode(content)
    if ok and type(data) == "table" then
      c.version = 2
      c.active_segment = type(data.active_segment) == "string" and data.active_segment or nil
      c.ack_offset = math.max(0, math.floor(tonumber(data.ack_offset) or 0))
      c.ack_count = math.max(0, math.floor(tonumber(data.ack_count) or 0))
      c.claimed_segment = type(data.claimed_segment) == "string" and data.claimed_segment or nil
      c.claim_id = type(data.claim_id) == "string" and data.claim_id or nil
      c.claim_started_epoch = math.max(0, math.floor(tonumber(data.claim_started_epoch) or 0))
      c.quarantined_offsets = type(data.quarantined_offsets) == "table" and data.quarantined_offsets or {}
      c.quarantined_count = math.max(0, math.floor(tonumber(data.quarantined_count) or 0))
      c.held_uncertain = math.max(0, math.floor(tonumber(data.held_uncertain) or 0))
      c.partial_tail_count = math.max(0, math.floor(tonumber(data.partial_tail_count) or 0))
      c.stalled_partials = type(data.stalled_partials) == "table" and data.stalled_partials or {}
      c.legacy_migrated_bytes = math.max(0, math.floor(tonumber(data.legacy_migrated_bytes) or 0))
      c.legacy_quarantined_offsets = type(data.legacy_quarantined_offsets) == "table" and data.legacy_quarantined_offsets
        or {}
      c.legacy_done_once = data.legacy_done_once == true
      c.auth_blocked = data.auth_blocked == true
      c.auth_settings_sig = type(data.auth_settings_sig) == "string" and data.auth_settings_sig or nil
      c.consecutive_failures = math.max(0, math.floor(tonumber(data.consecutive_failures) or 0))
      c.backoff_until_epoch = math.max(0, math.floor(tonumber(data.backoff_until_epoch) or 0))
      c.last_sync_ts = type(data.last_sync_ts) == "string" and data.last_sync_ts or nil
      c.last_sync_epoch = math.max(0, math.floor(tonumber(data.last_sync_epoch) or 0))
      c.last_error = type(data.last_error) == "string" and data.last_error or nil
      c.disk_error = data.disk_error == true
    end
  end
  if M.get_disk_error(base_dir, stream) then
    c.disk_error = true
  end
  return c
end

function M.write_cursor(base_dir, stream, cursor)
  local ok_dir, dir_err, d = M.ensure_dirs(base_dir, stream)
  if not ok_dir then
    record_disk_error(base_dir, stream, dir_err)
    return false, dir_err
  end
  local ok_enc, encoded = json_encode(cursor)
  if not ok_enc then
    record_disk_error(base_dir, stream, encoded)
    return false, encoded
  end
  local ok_w, w_err = fs_write_atomic(d.cursor, encoded .. "\n", 384)
  if not ok_w then
    record_disk_error(base_dir, stream, w_err)
    return false, w_err
  end
  if not cursor.disk_error then
    clear_disk_error(base_dir, stream)
  end
  return true, nil
end

-- ==================== QUARANTINE ====================

--- Append a raw invalid/legacy line to <base_dir>/quarantine/<queue_name>.quarantine.jsonl.
function M.quarantine_line(base_dir, queue_name, raw_line, reason)
  local qdir = join_path(base_dir, "quarantine")
  local ok_dir, dir_err = ensure_dir(qdir)
  if not ok_dir then
    return false, dir_err
  end
  local qpath = join_path(qdir, tostring(queue_name or "legacy") .. ".quarantine.jsonl")
  local wrapper = {
    quarantined_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    reason = tostring(reason or "invalid_record"):sub(1, 64),
    raw = raw_line,
  }
  local ok_enc, encoded = json_encode(wrapper)
  local payload = (ok_enc and encoded or tostring(raw_line)) .. "\n"
  return fs_write_sync(qpath, payload, "a", 384)
end

-- ==================== SEGMENT COMMIT & PER-WRITER API ====================

local function sanitize_writer_id(wid)
  if type(wid) ~= "string" or wid == "" then
    return get_process_writer_id()
  end
  local clean = wid:gsub("[^%w_%-]", ""):sub(1, 24)
  return clean ~= "" and clean or get_process_writer_id()
end

--- Commit an active segment by atomically renaming it into ready/.
--- Only call after the segment is flushed (fsync'd) and closed.
function M.commit_active_segment(base_dir, stream, active_filename, opts)
  opts = opts or {}
  local d = opts._dirs
  if not (opts._dirs_ensured and d) then
    local ok_dir, dir_err
    ok_dir, dir_err, d = M.ensure_dirs(base_dir, stream)
    if not ok_dir then
      record_disk_error(base_dir, stream, dir_err)
      return nil, dir_err
    end
  end
  local src = join_path(d.active, active_filename)
  local st = fs_stat(src)
  if not st or (st.size or 0) == 0 then
    pcall(fs_unlink, src)
    return nil, nil
  end
  local ready_name = opts.ready_name or (next_order_key() .. "-" .. active_filename:gsub("%.active%.jsonl$", ".jsonl"))
  if not ready_name:match("%.jsonl$") then
    ready_name = ready_name .. ".jsonl"
  end
  local dst = join_path(d.ready, ready_name)
  local ok_ren, ren_err = fs_rename(src, dst)
  if not ok_ren then
    record_disk_error(base_dir, stream, ren_err)
    return nil, ren_err
  end
  clear_disk_error(base_dir, stream)
  return ready_name, nil
end

--- Write a raw pre-formatted JSONL chunk directly as an immutable committed segment in ready/.
--- Useful for tests (partial tail, invalid middle row) and legacy migration.
function M.write_raw_segment(base_dir, stream, raw_content, opts)
  opts = opts or {}
  local ok_dir, dir_err, d = M.ensure_dirs(base_dir, stream)
  if not ok_dir then
    record_disk_error(base_dir, stream, dir_err)
    return nil, dir_err
  end
  local wid = sanitize_writer_id(opts.writer_id)
  state.writer_seq = state.writer_seq + 1
  local active_name = string.format("%s-%06d.active.jsonl", wid, state.writer_seq)
  local active_path = join_path(d.active, active_name)
  local ok_w, w_err = fs_write_sync(active_path, raw_content, "w", 384)
  if not ok_w then
    pcall(fs_unlink, active_path)
    record_disk_error(base_dir, stream, w_err)
    return nil, w_err
  end
  return M.commit_active_segment(base_dir, stream, active_name, {
    ready_name = opts.ready_name,
    _dirs_ensured = true,
    _dirs = d,
  })
end

local function append_mirror_if_enabled(mirror_path, payload, base_dir, stream)
  if type(mirror_path) ~= "string" or mirror_path == "" then
    return true, nil
  end
  -- Before mirroring the first time, if a legacy file already exists with content,
  -- snapshot its current size as legacy_migrated_bytes? No: do NOT overwrite or skip real
  -- legacy files. Only append when requested by ledger/compat callers.
  local ok_dir = ensure_dir(dirname(mirror_path))
  if not ok_dir then
    return false, "mirror_mkdir_failed"
  end
  local before = fs_stat(mirror_path)
  local start_off = before and (before.size or 0) or 0
  local ok_w, w_err = fs_write_sync(mirror_path, payload, "a", 420)
  if ok_w then
    local key = mirror_path
    state.mirror_written_ranges[key] = state.mirror_written_ranges[key] or {}
    table.insert(state.mirror_written_ranges[key], { start = start_off, stop = start_off + #payload })
    -- Record the spool-written mirror offset in cursor when the file matches strictly.
    if base_dir and stream then
      local cur = M.read_cursor(base_dir, stream)
      if start_off == cur.legacy_migrated_bytes then
        cur.legacy_migrated_bytes = start_off + #payload
        cur.legacy_done_once = true
        pcall(M.write_cursor, base_dir, stream, cur)
      end
    end
  end
  return ok_w, w_err
end

--- Append a single validated record durably via the spool.
--- Writes -> fsync -> closes -> commits immutable newline-terminated segment in ready/.
--- Returns (ok, err, info) where info = { segment = ready_name, sync_state = "queued"|"unknown" }.
function M.append(base_dir, stream, record_or_line, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}

  local payload
  if type(record_or_line) == "string" then
    payload = record_or_line
    if payload:sub(-1) ~= "\n" then
      payload = payload .. "\n"
    end
  else
    local ok_enc, encoded = json_encode(record_or_line)
    if not ok_enc then
      local err = tostring(encoded or "json_encode_failed")
      if cb then
        cb(false, err, { sync_state = "unknown" })
      end
      return false, err, { sync_state = "unknown" }
    end
    payload = encoded .. "\n"
  end

  local ready_name, err = M.write_raw_segment(base_dir, stream, payload, {
    writer_id = opts.writer_id,
    ready_name = opts.ready_name,
  })
  if not ready_name then
    local info = { sync_state = "unknown", disk_error = true, error = err }
    if cb then
      cb(false, err, info)
    end
    return false, err, info
  end

  -- Optional local read-view mirror (e.g., events.jsonl) AFTER durable segment commit.
  -- Failure to mirror does NOT lose the committed spool segment, though we surface disk state.
  local mirror_ok = true
  local mirror_err = nil
  if opts.mirror_path and opts.mirror_path ~= "" then
    mirror_ok, mirror_err = append_mirror_if_enabled(opts.mirror_path, payload, base_dir, stream)
    if not mirror_ok then
      record_disk_error(base_dir, stream, mirror_err)
    end
  end

  local info = {
    segment = ready_name,
    bytes = #payload,
    sync_state = mirror_ok and "queued" or "unknown",
    disk_error = not mirror_ok,
    mirror_error = mirror_err,
  }
  if cb then
    cb(true, nil, info)
  end
  return true, nil, info
end

--- Create a stateful per-writer segment handle (for multi-writer batching & offline rotation).
--- Each writer appends exclusively to its own active/<writer_id>-<seq>.active.jsonl file,
--- flushes & closes on every write, auto-rotates to ready/ at max_records or max_bytes,
--- and commits on :commit() / :close(). Never rotates away unsent bytes.
function M.new_writer(base_dir, stream, opts)
  opts = opts or {}
  local wid = sanitize_writer_id(opts.writer_id)
  local max_bytes = math.max(1, tonumber(opts.max_segment_bytes) or DEFAULT_MAX_SEGMENT_BYTES)
  local max_records = math.max(1, tonumber(opts.max_segment_records) or DEFAULT_MAX_SEGMENT_RECORDS)
  local mirror_path = opts.mirror_path

  local writer = {
    base_dir = base_dir,
    stream = stream,
    writer_id = wid,
    max_segment_bytes = max_bytes,
    max_segment_records = max_records,
    mirror_path = mirror_path,
    seg_seq = 0,
    active_name = nil,
    active_bytes = 0,
    active_records = 0,
    rotated_segments = {},
  }

  function writer:commit()
    if not self.active_name or self.active_records == 0 then
      return nil, nil
    end
    local name = self.active_name
    local ready_name, err = M.commit_active_segment(self.base_dir, self.stream, name)
    if not ready_name then
      return nil, err
    end
    self.active_name = nil
    self.active_bytes = 0
    self.active_records = 0
    table.insert(self.rotated_segments, ready_name)
    return ready_name, nil
  end

  function writer:append(record_or_line, append_opts)
    append_opts = append_opts or {}
    local ok_dir, dir_err, d = M.ensure_dirs(self.base_dir, self.stream)
    if not ok_dir then
      record_disk_error(self.base_dir, self.stream, dir_err)
      return false, dir_err, { sync_state = "unknown", disk_error = true }
    end

    local payload
    if type(record_or_line) == "string" then
      payload = record_or_line
      if payload:sub(-1) ~= "\n" then
        payload = payload .. "\n"
      end
    else
      local ok_enc, encoded = json_encode(record_or_line)
      if not ok_enc then
        return false, tostring(encoded), { sync_state = "unknown" }
      end
      payload = encoded .. "\n"
    end

    -- Rotate before append if adding this record would exceed segment limit.
    if
      self.active_name
      and self.active_records > 0
      and (self.active_records >= self.max_segment_records or (self.active_bytes + #payload) > self.max_segment_bytes)
    then
      local _, rot_err = self:commit()
      if rot_err then
        return false, rot_err, { sync_state = "unknown", disk_error = true }
      end
    end

    if not self.active_name then
      self.seg_seq = self.seg_seq + 1
      state.writer_seq = state.writer_seq + 1
      self.active_name = string.format("%s-%06d-%06d.active.jsonl", self.writer_id, state.writer_seq, self.seg_seq)
      self.active_bytes = 0
      self.active_records = 0
    end

    local active_path = join_path(d.active, self.active_name)
    local ok_w, w_err = fs_write_sync(active_path, payload, "a", 384)
    if not ok_w then
      record_disk_error(self.base_dir, self.stream, w_err)
      return false, w_err, { sync_state = "unknown", disk_error = true }
    end

    self.active_bytes = self.active_bytes + #payload
    self.active_records = self.active_records + 1

    if self.mirror_path and self.mirror_path ~= "" then
      local ok_m, m_err = append_mirror_if_enabled(self.mirror_path, payload, self.base_dir, self.stream)
      if not ok_m then
        record_disk_error(self.base_dir, self.stream, m_err)
      end
    end

    local committed_seg = nil
    if
      append_opts.commit
      or self.active_records >= self.max_segment_records
      or self.active_bytes >= self.max_segment_bytes
    then
      local rname, rerr = self:commit()
      if rerr then
        return false, rerr, { sync_state = "unknown", disk_error = true }
      end
      committed_seg = rname
    end

    clear_disk_error(self.base_dir, self.stream)
    return true, nil, {
      active_segment = self.active_name,
      committed_segment = committed_seg,
      bytes = #payload,
      sync_state = "queued",
    }
  end

  function writer:close()
    return self:commit()
  end

  return writer
end

-- ==================== LEGACY MIGRATION (NON-DESTRUCTIVE) ====================

local function is_offset_in_ranges(offset, ranges)
  if type(ranges) ~= "table" then
    return false
  end
  for _, r in ipairs(ranges) do
    if offset >= r.start and offset < r.stop then
      return true
    end
  end
  return false
end

--- Parse complete '\n'-terminated lines from raw content starting at `start_offset`.
--- Preserves any incomplete trailing line lacking '\n' without advancing past it.
local function iter_complete_lines(content, start_offset)
  local total = #content
  local off = math.max(0, math.floor(tonumber(start_offset) or 0))
  if off > total then
    off = 0
  end
  local lines = {}
  local pos = off + 1
  while pos <= total do
    local nl = content:find("\n", pos, true)
    if not nl then
      -- Incomplete tail without trailing newline: stop and preserve it!
      return lines, pos - 1, true, total - (pos - 1)
    end
    local raw = content:sub(pos, nl - 1)
    local line_start = pos - 1
    local line_end = nl
    table.insert(lines, {
      start_offset = line_start,
      end_offset = line_end,
      raw = raw,
      trimmed = raw:gsub("\r$", ""),
    })
    pos = nl + 1
  end
  return lines, total, false, 0
end

--- Migrate valid complete rows from legacy JSONL file into an immutable committed segment in ready/.
--- Preserves original event IDs, isolates tainted/malformed complete rows locally in quarantine/,
--- preserves incomplete trailing lines, and NEVER deletes or mutates the legacy file.
function M.migrate_legacy(base_dir, stream, opts)
  opts = opts or {}
  local meta = stream_meta(stream)
  local d = M.stream_dirs(base_dir, stream)
  local legacy_path = opts.legacy_path or d.legacy
  local validator = opts.validator
  local qname = opts.quarantine_name or meta.quarantine_name

  local content = fs_read_all(legacy_path)
  if not content or content == "" then
    return { migrated = 0, quarantined = 0, partial_tail = false }
  end

  local cur = M.read_cursor(base_dir, stream)
  local start_off = cur.legacy_migrated_bytes or 0
  if start_off > #content then
    -- Legacy file shrank unexpectedly; do not silently discard — start from 0 cleanly.
    start_off = 0
    cur.legacy_quarantined_offsets = {}
  end
  if start_off >= #content then
    return { migrated = 0, quarantined = 0, partial_tail = false }
  end

  local ranges = state.mirror_written_ranges[legacy_path]
  local complete, end_off, has_partial_tail, tail_bytes = iter_complete_lines(content, start_off)
  local valid_lines = {}
  local quarantined = 0

  for _, item in ipairs(complete) do
    if item.trimmed ~= "" and not is_offset_in_ranges(item.start_offset, ranges) then
      local ok_dec, obj = json_decode(item.trimmed)
      if ok_dec and type(obj) == "table" then
        if validator then
          local ok_val, reason, clean = validator(obj)
          if ok_val and clean then
            local ok_enc, enc = json_encode(clean)
            if ok_enc then
              table.insert(valid_lines, enc .. "\n")
            end
          else
            local ok_key = tostring(item.start_offset)
            if not cur.legacy_quarantined_offsets[ok_key] then
              M.quarantine_line(base_dir, qname, item.trimmed, reason)
              cur.legacy_quarantined_offsets[ok_key] = true
              cur.quarantined_count = (cur.quarantined_count or 0) + 1
              quarantined = quarantined + 1
            end
          end
        else
          table.insert(valid_lines, item.trimmed .. "\n")
        end
      else
        local ok_key = tostring(item.start_offset)
        if not cur.legacy_quarantined_offsets[ok_key] then
          M.quarantine_line(base_dir, qname, item.trimmed, "malformed_json")
          cur.legacy_quarantined_offsets[ok_key] = true
          cur.quarantined_count = (cur.quarantined_count or 0) + 1
          quarantined = quarantined + 1
        end
      end
    end
  end

  if #valid_lines > 0 then
    local seg_name, seg_err = M.write_raw_segment(base_dir, stream, table.concat(valid_lines), {
      writer_id = "legacy",
    })
    if not seg_name then
      return { migrated = 0, quarantined = quarantined, partial_tail = has_partial_tail, error = seg_err }
    end
  end

  cur.legacy_migrated_bytes = end_off
  cur.legacy_done_once = true
  if has_partial_tail then
    cur.partial_tail_count = math.max(cur.partial_tail_count or 0, 1)
  end
  local ok_cur, cur_err = M.write_cursor(base_dir, stream, cur)
  if not ok_cur then
    return {
      migrated = #valid_lines,
      quarantined = quarantined,
      partial_tail = has_partial_tail,
      tail_bytes = tail_bytes,
      error = cur_err,
    }
  end

  return {
    migrated = #valid_lines,
    quarantined = quarantined,
    partial_tail = has_partial_tail,
    tail_bytes = tail_bytes,
  }
end

-- ==================== CLAIM, RECOVERY, READ, ACK, HOLD ====================

--- Recover any abandoned segments left in claimed/ after a crash or restart.
--- Atomically renames them back to ready/ while keeping cursor.ack_offset untouched.
function M.recover_claims(base_dir, stream)
  local ok_dir, dir_err, d = M.ensure_dirs(base_dir, stream)
  if not ok_dir then
    return 0, dir_err
  end
  local files = list_dir_files(d.claimed)
  local recovered = 0
  local cur = M.read_cursor(base_dir, stream)

  for _, fname in ipairs(files) do
    local orig = fname:gsub("%.claimed%..*$", "")
    if orig == "" or orig == fname then
      orig = fname
    end
    local src = join_path(d.claimed, fname)
    local dst = join_path(d.ready, orig)
    local ok_ren = fs_rename(src, dst)
    if ok_ren then
      recovered = recovered + 1
      if cur.claimed_segment == orig then
        cur.claimed_segment = nil
        cur.claim_id = nil
        cur.claim_started_epoch = 0
      end
    end
  end

  if recovered > 0 then
    pcall(M.write_cursor, base_dir, stream, cur)
  end
  return recovered, nil
end

--- Atomically claim the next eligible ready segment (oldest first).
--- If `cursor.active_segment` is still set (partially drained / retried), claim that exact segment first.
--- Returns claim = { segment, claim_name, claimed_path, ack_offset } or nil.
function M.claim_next(base_dir, stream)
  local ok_dir, dir_err, d = M.ensure_dirs(base_dir, stream)
  if not ok_dir then
    record_disk_error(base_dir, stream, dir_err)
    return nil, dir_err
  end

  M.recover_claims(base_dir, stream)

  local ready_files = list_dir_files(d.ready)
  if #ready_files == 0 then
    return nil, nil
  end

  local cur = M.read_cursor(base_dir, stream)
  local chosen = nil
  if cur.active_segment then
    for _, f in ipairs(ready_files) do
      if f == cur.active_segment then
        chosen = f
        break
      end
    end
  end
  if not chosen then
    -- Active segment is gone or nil; pick earliest ready segment that is not purely a preserved partial tail.
    for _, f in ipairs(ready_files) do
      local stall = cur.stalled_partials and cur.stalled_partials[f] or nil
      if not stall then
        chosen = f
        cur.active_segment = chosen
        cur.ack_offset = 0
        cur.quarantined_offsets = {}
        break
      else
        local stalled_off = type(stall) == "table" and (tonumber(stall.offset) or 0) or (tonumber(stall) or 0)
        local stalled_size = type(stall) == "table" and (tonumber(stall.size) or stalled_off) or stalled_off
        -- Only resume if the file actually grew beyond the preserved incomplete tail bytes.
        local st = fs_stat(join_path(d.ready, f))
        if st and (st.size or 0) > stalled_size then
          chosen = f
          cur.active_segment = chosen
          cur.ack_offset = stalled_off
          cur.quarantined_offsets = {}
          cur.stalled_partials[f] = nil
          break
        end
      end
    end
    if not chosen then
      return nil, nil
    end
  end

  local claim_id = random_hex(4)
  local claim_name = chosen .. ".claimed." .. claim_id
  local src = join_path(d.ready, chosen)
  local dst = join_path(d.claimed, claim_name)

  local ok_ren, ren_err = fs_rename(src, dst)
  if not ok_ren then
    record_disk_error(base_dir, stream, ren_err)
    return nil, ren_err
  end

  cur.claimed_segment = chosen
  cur.claim_id = claim_id
  cur.claim_started_epoch = os.time()
  local ok_cur, cur_err = M.write_cursor(base_dir, stream, cur)
  if not ok_cur then
    -- Release claim back to ready/ if cursor cannot be persisted.
    pcall(fs_rename, dst, src)
    return nil, cur_err
  end

  return {
    stream = stream,
    segment = chosen,
    claim_name = claim_name,
    ready_path = src,
    claimed_path = dst,
    ack_offset = cur.ack_offset or 0,
  }, nil
end

--- Read up to `max_items` validated complete ('\n'-terminated) records from a claimed segment
--- starting at `claim.ack_offset`. Isolates invalid complete rows locally in quarantine/
--- (deduplicated by byte offset). Preserves incomplete trailing lines (no '\n').
function M.read_claim_batch(base_dir, claim, max_items, validator)
  local meta = stream_meta(claim.stream)
  local content, read_err = fs_read_all(claim.claimed_path)
  if not content then
    return nil, read_err or "read_failed"
  end

  local cur = M.read_cursor(base_dir, claim.stream)
  local total_bytes = #content
  local start_off = math.max(0, math.min(claim.ack_offset or 0, total_bytes))
  local complete, end_off, has_partial_tail, tail_bytes = iter_complete_lines(content, start_off)

  local items = {}
  local quarantined_now = 0
  local next_offset = start_off
  local q_offsets = cur.quarantined_offsets or {}
  local q_dirty = false

  for _, line_info in ipairs(complete) do
    if #items >= max_items then
      break
    end
    local trimmed = line_info.trimmed
    if trimmed == "" then
      next_offset = line_info.end_offset
    else
      local ok_dec, obj = json_decode(trimmed)
      if ok_dec and type(obj) == "table" then
        if validator then
          local ok_val, reason, clean = validator(obj)
          if ok_val and clean then
            table.insert(items, clean)
            next_offset = line_info.end_offset
          else
            local ok_key = tostring(line_info.start_offset)
            if not q_offsets[ok_key] then
              local ok_q = M.quarantine_line(base_dir, meta.quarantine_name, trimmed, reason)
              if ok_q then
                q_offsets[ok_key] = true
                cur.quarantined_count = (cur.quarantined_count or 0) + 1
                quarantined_now = quarantined_now + 1
                q_dirty = true
              end
            end
            next_offset = line_info.end_offset
          end
        else
          table.insert(items, obj)
          next_offset = line_info.end_offset
        end
      else
        local ok_key = tostring(line_info.start_offset)
        if not q_offsets[ok_key] then
          local ok_q = M.quarantine_line(base_dir, meta.quarantine_name, trimmed, "malformed_json")
          if ok_q then
            q_offsets[ok_key] = true
            cur.quarantined_count = (cur.quarantined_count or 0) + 1
            quarantined_now = quarantined_now + 1
            q_dirty = true
          end
        end
        next_offset = line_info.end_offset
      end
    end
  end

  -- Check if we reached EOF with no remaining complete lines (only possibly an incomplete tail).
  local remaining_complete_bytes = math.max(0, end_off - next_offset)
  local segment_eof = (remaining_complete_bytes == 0) and not has_partial_tail

  if q_dirty then
    cur.quarantined_offsets = q_offsets
    M.write_cursor(base_dir, claim.stream, cur)
  end

  return {
    items = items,
    quarantined = quarantined_now,
    next_offset = next_offset,
    total_bytes = total_bytes,
    remaining_complete_bytes = remaining_complete_bytes,
    has_partial_tail = has_partial_tail,
    tail_bytes = tail_bytes,
    segment_eof = segment_eof,
  }, nil
end

--- Release a claimed segment back to ready/ WITHOUT advancing ack_offset.
function M.release_claim(base_dir, claim, opts)
  opts = opts or {}
  local ok_ren, ren_err = fs_rename(claim.claimed_path, claim.ready_path)
  local cur = M.read_cursor(base_dir, claim.stream)
  cur.claimed_segment = nil
  cur.claim_id = nil
  cur.claim_started_epoch = 0
  if opts.last_error ~= nil then
    cur.last_error = tostring(opts.last_error)
  end
  if opts.increment_failure then
    cur.consecutive_failures = (cur.consecutive_failures or 0) + 1
    local base_s = tonumber(opts.backoff_base_sec) or DEFAULT_BACKOFF_BASE_SEC
    local max_s = tonumber(opts.backoff_max_sec) or DEFAULT_BACKOFF_MAX_SEC
    local delay = math.min(max_s, base_s * (2 ^ math.max(0, cur.consecutive_failures - 1)))
    cur.backoff_until_epoch = (opts.now_epoch or os.time()) + math.floor(delay)
  end
  if opts.auth_blocked ~= nil then
    cur.auth_blocked = opts.auth_blocked == true
    cur.auth_settings_sig = opts.auth_settings_sig
  end
  if opts.has_partial_tail then
    cur.partial_tail_count = math.max(cur.partial_tail_count or 0, 1)
    if opts.stall_offset ~= nil then
      cur.stalled_partials = cur.stalled_partials or {}
      local st_size = tonumber(opts.stall_size)
      if not st_size then
        local st = fs_stat(claim.ready_path)
        st_size = st and (st.size or 0) or tonumber(opts.stall_offset) or 0
      end
      cur.stalled_partials[claim.segment] = {
        offset = math.max(0, math.floor(tonumber(opts.stall_offset) or 0)),
        size = math.max(0, math.floor(st_size)),
      }
      if cur.active_segment == claim.segment then
        cur.active_segment = nil
        cur.ack_offset = 0
        cur.quarantined_offsets = {}
      end
    end
  end
  M.write_cursor(base_dir, claim.stream, cur)
  return ok_ren, ren_err
end

--- Durably acknowledge a contiguous prefix of the claimed segment.
--- Advances cursor ONLY if cursor.json is persisted successfully.
--- Moves the segment to done/ ONLY when all bytes are complete and acknowledged (no partial tail).
function M.ack_claim(base_dir, claim, batch, ack_count, opts)
  opts = opts or {}
  local d = M.stream_dirs(base_dir, claim.stream)
  local cur = M.read_cursor(base_dir, claim.stream)

  local prev_offset = cur.ack_offset or 0
  local new_offset = math.max(prev_offset, batch.next_offset or prev_offset)
  cur.ack_offset = new_offset
  cur.ack_count = (cur.ack_count or 0) + math.max(0, math.floor(tonumber(ack_count) or 0))
  cur.last_sync_ts = opts.ts or os.date("!%Y-%m-%dT%H:%M:%SZ")
  cur.last_sync_epoch = opts.now_epoch or os.time()
  cur.consecutive_failures = 0
  cur.backoff_until_epoch = 0
  cur.auth_blocked = false
  cur.last_error = nil
  cur.disk_error = false

  local complete_done = batch.segment_eof == true
  local stalled_tail_only = (batch.remaining_complete_bytes == 0) and (batch.has_partial_tail == true)
  if complete_done then
    cur.active_segment = nil
    cur.ack_offset = 0
    cur.quarantined_offsets = {}
    cur.claimed_segment = nil
    cur.claim_id = nil
    cur.claim_started_epoch = 0
    if cur.stalled_partials then
      cur.stalled_partials[claim.segment] = nil
    end
  elseif stalled_tail_only then
    -- All complete lines are acknowledged; preserve the trailing incomplete bytes in ready/
    -- without starving subsequent committed segments.
    cur.stalled_partials = cur.stalled_partials or {}
    cur.stalled_partials[claim.segment] = {
      offset = new_offset,
      size = tonumber(batch.total_bytes) or new_offset,
    }
    cur.active_segment = nil
    cur.ack_offset = 0
    cur.quarantined_offsets = {}
    cur.claimed_segment = nil
    cur.claim_id = nil
    cur.claim_started_epoch = 0
  else
    cur.active_segment = claim.segment
    cur.claimed_segment = nil
    cur.claim_id = nil
    cur.claim_started_epoch = 0
  end

  if batch.has_partial_tail then
    cur.partial_tail_count = math.max(cur.partial_tail_count or 0, 1)
  end

  -- Persist cursor FIRST. If cursor write fails, do NOT move segment to done/ and do NOT report success!
  local ok_cur, cur_err = M.write_cursor(base_dir, claim.stream, cur)
  if not ok_cur then
    record_disk_error(base_dir, claim.stream, cur_err)
    -- Leave segment recoverable (back to ready/) with OLD cursor intact.
    pcall(fs_rename, claim.claimed_path, claim.ready_path)
    return false, cur_err, { sync_state = "unknown", disk_error = true }
  end

  if complete_done then
    local done_path = join_path(d.done, claim.segment)
    local ok_mv, mv_err = fs_rename(claim.claimed_path, done_path)
    if not ok_mv then
      return false, mv_err, { sync_state = "unknown", disk_error = true }
    end
  else
    -- More complete lines OR an incomplete tail remain: return to ready/ with updated ack_offset!
    local ok_mv, mv_err = fs_rename(claim.claimed_path, claim.ready_path)
    if not ok_mv then
      return false, mv_err, { sync_state = "unknown", disk_error = true }
    end
  end

  clear_disk_error(base_dir, claim.stream)
  return true, nil, {
    segment_done = complete_done,
    has_partial_tail = batch.has_partial_tail == true,
    sync_state = "acked",
  }
end

--- Hold an uncertain handoff delivery locally under spool/handoffs/held/ for reconciliation.
--- Does NOT silently drop it or automatically retry it against non-idempotent v1 servers.
function M.hold_uncertain(base_dir, stream, record, reason)
  local ok_dir, dir_err, d = M.ensure_dirs(base_dir, stream)
  if not ok_dir then
    record_disk_error(base_dir, stream, dir_err)
    return false, dir_err
  end
  local eid = (type(record) == "table" and type(record.event_id) == "string") and record.event_id or random_hex(4)
  eid = eid:gsub("[^%w_%-]", "")
  local fname = string.format("%s-%s.held.json", next_order_key(), eid)
  local held_path = join_path(d.held, fname)
  local wrapper = {
    held_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    reason = tostring(reason or "uncertain_delivery"):sub(1, 96),
    event_id = eid,
    record = record,
  }
  local ok_enc, encoded = json_encode(wrapper)
  if not ok_enc then
    return false, encoded
  end
  local ok_w, w_err = fs_write_atomic(held_path, encoded .. "\n", 384)
  if not ok_w then
    record_disk_error(base_dir, stream, w_err)
    return false, w_err
  end
  local cur = M.read_cursor(base_dir, stream)
  cur.held_uncertain = (cur.held_uncertain or 0) + 1
  cur.last_error = "held_uncertain:" .. tostring(reason or "unknown")
  M.write_cursor(base_dir, stream, cur)
  return true, nil, held_path
end

function M.list_held(base_dir, stream)
  local d = M.stream_dirs(base_dir, stream)
  local files = list_dir_files(d.held)
  local out = {}
  for _, f in ipairs(files) do
    local content = fs_read_all(join_path(d.held, f))
    if content then
      local ok, obj = json_decode(content)
      if ok and type(obj) == "table" then
        obj._file = f
        table.insert(out, obj)
      end
    end
  end
  return out
end

-- ==================== INSPECTION & READING ====================

--- Read all decoded records from ready/, claimed/, and done/ segments (optionally active/).
--- Deduplicates by `event_id` when present.
function M.read_all_records(base_dir, stream, opts)
  opts = opts or {}
  local d = M.stream_dirs(base_dir, stream)
  local dirs = {}
  if opts.include_done ~= false then
    table.insert(dirs, d.done)
  end
  table.insert(dirs, d.claimed)
  table.insert(dirs, d.ready)
  if opts.include_active then
    table.insert(dirs, d.active)
  end

  local out = {}
  local seen = {}
  for _, dir in ipairs(dirs) do
    for _, fname in ipairs(list_dir_files(dir)) do
      local content = fs_read_all(join_path(dir, fname))
      if content and content ~= "" then
        local complete = iter_complete_lines(content, 0)
        for _, li in ipairs(complete) do
          if li.trimmed ~= "" then
            local ok, obj = json_decode(li.trimmed)
            if ok and type(obj) == "table" then
              local eid = obj.event_id
              if type(eid) == "string" and eid ~= "" then
                if not seen[eid] then
                  seen[eid] = true
                  table.insert(out, obj)
                end
              else
                table.insert(out, obj)
              end
            end
          end
        end
      end
    end
  end
  return out
end

--- Compute cached/quick queue stats for a stream (no network, bounded local inspection).
function M.status(base_dir, stream)
  local d = M.stream_dirs(base_dir, stream)
  local cur = M.read_cursor(base_dir, stream)
  local ready_files = list_dir_files(d.ready)
  local claimed_files = list_dir_files(d.claimed)
  local held_files = list_dir_files(d.held)

  local pending_count = 0
  local pending_bytes = 0
  local has_partial_tail = false

  local function count_segment(path, offset)
    local content = fs_read_all(path)
    if not content or content == "" then
      return
    end
    local start_off = math.max(0, math.min(offset or 0, #content))
    local complete, _, partial = iter_complete_lines(content, start_off)
    if partial then
      has_partial_tail = true
    end
    for _, li in ipairs(complete) do
      if li.trimmed ~= "" then
        pending_count = pending_count + 1
      end
    end
    pending_bytes = pending_bytes + math.max(0, #content - start_off)
  end

  for _, f in ipairs(ready_files) do
    local off
    if cur.active_segment == f then
      off = cur.ack_offset or 0
    elseif cur.stalled_partials and cur.stalled_partials[f] ~= nil then
      local stall = cur.stalled_partials[f]
      off = type(stall) == "table" and (tonumber(stall.offset) or 0) or (tonumber(stall) or 0)
    else
      off = 0
    end
    count_segment(join_path(d.ready, f), off)
  end
  for _, f in ipairs(claimed_files) do
    local orig = f:gsub("%.claimed%..*$", "")
    local off = (cur.active_segment == orig) and (cur.ack_offset or 0) or 0
    count_segment(join_path(d.claimed, f), off)
  end

  local disk_err = M.get_disk_error(base_dir, stream) or (cur.disk_error and cur.last_error or nil)
  local sync_state
  if disk_err then
    sync_state = "unknown"
  elseif cur.auth_blocked then
    sync_state = "auth_blocked"
  elseif #held_files > 0 then
    sync_state = "held_uncertain"
  elseif pending_count > 0 or #claimed_files > 0 then
    sync_state = "queued"
  else
    sync_state = "synced"
  end

  return {
    stream = stream,
    sync_state = sync_state,
    pending_count = pending_count,
    pending_bytes = pending_bytes,
    ready_segments = #ready_files,
    claimed_segments = #claimed_files,
    held_uncertain = #held_files,
    quarantined_count = cur.quarantined_count or 0,
    partial_tail = has_partial_tail,
    partial_tail_count = cur.partial_tail_count or 0,
    auth_blocked = cur.auth_blocked == true,
    auth_settings_sig = cur.auth_settings_sig,
    consecutive_failures = cur.consecutive_failures or 0,
    backoff_until_epoch = cur.backoff_until_epoch or 0,
    ack_count = cur.ack_count or 0,
    active_segment = cur.active_segment,
    ack_offset = cur.ack_offset or 0,
    last_sync_ts = cur.last_sync_ts,
    last_sync_epoch = cur.last_sync_epoch or 0,
    last_error = disk_err or cur.last_error,
    disk_error = disk_err ~= nil,
  }
end

return M
