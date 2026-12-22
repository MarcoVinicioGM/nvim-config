-- coach/bridge.lua
-- Async Neovim <-> C# Study Studio HTTP bridge (v4 P02 policy-gated + P12 crash-safe spool).
-- Design invariants:
--   * Consumes immutable committed segments exclusively from coach/spool.lua (no direct offset
--     tracking of active appender files, no independent queue appenders).
--   * Loads isolated settings via coach/policy.lua independent of AI plugin load order; shell wins.
--   * Gates EVERY request through coach/policy.lua before HTTP (denies unknown/employer/unresolved
--     origins, plane mode, non-HTTPS remote URLs, and forbidden Prove/formal routes).
--   * Non-destructively migrates valid legacy rows (preserving original event IDs) and quarantines
--     legacy/invalid free-text rows locally under quarantine/ before any network operation.
--   * Advances ack cursor ONLY after durable acknowledgement with accepted + duplicates == sent
--     (or matching v1/extended handoff receipt). Holds uncertain handoffs for reconciliation.
--   * Bounded exponential backoff; stops auto-retry on HTTP 401/403 until settings change or
--     explicit manual retry (<leader>ms).
--   * Coalesces concurrent syncs. Zero dependency on exit-time HTTP (no exit wait).
--   * Isolates headers: only the exact validated Studio origin gets COACH_TUTOR_TOKEN on POST;
--     never forwards OPENROUTER_API_KEY; disables redirects; keeps headers & bodies out of argv.
--   * Strips free text and coach_mode_hint from GET /api/ide/context responses on receipt.
--   * Uses random per-installation client_id (never machine hostname).

local M = {}

local ledger = require("coach.ledger")
local policy = require("coach.policy")
local spool = require("coach.spool")

M.config = {
  default_url = "http://127.0.0.1:8850",
  timeout_ms = 1500,
  flush_every_n = 25,
  batch_size = 100,
  snapshot_ttl_sec = 15 * 60,
  backoff_base_sec = 5,
  backoff_max_sec = 300,
  retry_interval_ms = 60 * 1000,
}

local state = {
  url_override = nil,
  data_dir_override = nil,
  events_since_flush = 0,
  flushing_events = false,
  flushing_concepts = false,
  flushing_handoffs = false,
  rerun_events = false,
  rerun_concepts = false,
  rerun_handoffs = false,
  retry_timer = nil,
}

local function join_path(...)
  if vim and vim.fs and vim.fs.joinpath then
    return vim.fs.joinpath(...)
  end
  return table.concat({ ... }, "/")
end

local function normalize_url(url)
  if type(url) ~= "string" or url == "" then
    return M.config.default_url
  end
  return (url:gsub("/+$", ""))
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
    return false, "empty body"
  end
  if vim and vim.json and vim.json.decode then
    return pcall(vim.json.decode, str)
  end
  if vim and vim.fn and vim.fn.json_decode then
    return pcall(vim.fn.json_decode, str)
  end
  return false, "no json decoder"
end

local function ensure_dir(dir)
  if dir and dir ~= "" and vim and vim.fn and vim.fn.mkdir then
    pcall(vim.fn.mkdir, dir, "p")
  end
end

local function client_id()
  return policy.installation_id(M.get_data_dir())
end

local function get_bearer_token()
  return policy.get_setting("COACH_TUTOR_TOKEN")
end

--- Compute a non-reversible fingerprint of current auth-relevant settings (URL + token presence/digest)
--- without persisting raw credentials. Used to detect settings changes after HTTP 401/403.
local function settings_signature()
  local url = M.get_url()
  local tok = get_bearer_token() or ""
  local raw = url .. "\0" .. tok
  if vim and vim.fn and vim.fn.sha256 then
    local ok, h = pcall(vim.fn.sha256, raw)
    if ok and type(h) == "string" and #h >= 16 then
      return h:sub(1, 16)
    end
  end
  -- Deterministic pure-Lua rolling hash fallback (LuaJIT / Lua 5.1 compatible)
  local h = 5381
  for i = 1, #raw do
    h = (h * 33 + raw:byte(i)) % 4294967296
  end
  return string.format("djb-%08x", h)
end

local function is_non_negative_int(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge and v >= 0 and math.floor(v) == v
end

local function snapshot_has_capability(cap_name)
  local snap = M.read_snapshot()
  if not snap or type(snap.capabilities) ~= "table" then
    return false
  end
  for _, c in ipairs(snap.capabilities) do
    if c == cap_name then
      return true
    end
  end
  return false
end

-- ==================== PUBLIC CONFIG & PATHS ====================

function M.get_url()
  if state.url_override then
    return state.url_override
  end
  policy.load_settings()
  return normalize_url(policy.get_setting("COACH_TUTOR_URL"))
end

function M.set_url(url)
  if url == nil or url == "" then
    state.url_override = nil
  else
    state.url_override = normalize_url(url)
  end
end

function M.get_data_dir()
  if state.data_dir_override then
    return state.data_dir_override
  end
  return ledger.get_dir()
end

function M.set_data_dir(dir)
  state.data_dir_override = dir
end

function M.get_quarantine_dir()
  return join_path(M.get_data_dir(), "quarantine")
end

function M.get_sync_state_path()
  return join_path(M.get_data_dir(), "sync-state.json")
end

function M.get_snapshot_path()
  return join_path(M.get_data_dir(), "tutor-snapshot.json")
end

function M.get_events_path()
  if state.data_dir_override then
    return join_path(state.data_dir_override, "events.jsonl")
  end
  return ledger.get_path()
end

function M.get_concepts_path()
  if state.data_dir_override then
    return join_path(state.data_dir_override, "concept_inbox.jsonl")
  end
  local ok, cap = pcall(require, "coach.capture")
  if ok and cap.get_inbox_path then
    return cap.get_inbox_path()
  end
  return join_path(M.get_data_dir(), "concept_inbox.jsonl")
end

function M.get_handoffs_path()
  if state.data_dir_override then
    return join_path(state.data_dir_override, "pending_diff_reviews.jsonl")
  end
  local ok, dc = pcall(require, "coach.diff_coach")
  if ok and dc.pending_queue_path then
    return dc.pending_queue_path()
  end
  return join_path(M.get_data_dir(), "pending_diff_reviews.jsonl")
end

-- ==================== QUARANTINE (DELEGATED TO COACH.SPOOL) ====================

local function quarantine_raw_line(queue_name, raw_line, reason)
  local ok = spool.quarantine_line(M.get_data_dir(), queue_name, raw_line, reason)
  return ok == true
end

-- ==================== ASYNC HTTP TRANSPORT (1500ms TIMEOUT, ZERO ARGV SECRETS) ====================

local function write_private_header_file(headers)
  if type(headers) ~= "table" or next(headers) == nil then
    return nil
  end
  local lines = {}
  for k, v in pairs(headers) do
    local sk = tostring(k):gsub("[\r\n]", "")
    local sv = tostring(v):gsub("[\r\n]", "")
    table.insert(lines, sk .. ": " .. sv)
  end
  table.sort(lines)
  local content = table.concat(lines, "\n") .. "\n"

  local path = vim.fn.tempname() .. ".hdr"
  local uv = vim and vim.uv
  if uv and uv.fs_open and uv.fs_write and uv.fs_close then
    local fd = uv.fs_open(path, "w", 384) -- 0600 owner read/write only
    if not fd then
      return nil
    end
    uv.fs_write(fd, content, 0)
    uv.fs_close(fd)
    return path
  end

  local f = io.open(path, "w")
  if not f then
    return nil
  end
  f:write(content)
  f:close()
  return path
end

local function cleanup_temp_file(path)
  if path and path ~= "" then
    pcall(os.remove, path)
  end
end

local function redact_transport_error(err)
  local s = tostring(err or "unreachable")
  local tok = get_bearer_token()
  if tok and tok ~= "" then
    s = s:gsub(vim.pesc(tok), "[REDACTED]")
  end
  local okey = policy.get_setting("OPENROUTER_API_KEY")
  if okey and okey ~= "" then
    s = s:gsub(vim.pesc(okey), "[REDACTED]")
  end
  return s
end

local function http_request(method, url, opts, on_done)
  opts = opts or {}
  local timeout_ms = opts.timeout or M.config.timeout_ms

  local ok_curl, curl = pcall(require, "plenary.curl")
  if ok_curl and curl then
    local done = false
    local function finish(status, body, err)
      if done then
        return
      end
      done = true
      on_done(status, body, err and redact_transport_error(err) or nil)
    end

    local fn = (method == "POST") and curl.post or curl.get
    local req_opts = {
      timeout = timeout_ms,
      headers = opts.headers,
      body = opts.body,
      raw = { "--max-redirs", "0" },
      callback = vim.schedule_wrap(function(response)
        if not response then
          finish(nil, nil, "no response")
          return
        end
        finish(response.status, response.body or "", nil)
      end),
      on_error = vim.schedule_wrap(function(err)
        local msg = type(err) == "table" and (err.message or err.stderr) or tostring(err or "connection error")
        finish(nil, nil, msg)
      end),
    }

    local req_ok, req_err = pcall(fn, url, req_opts)
    if not req_ok then
      finish(nil, nil, tostring(req_err))
    end
    return
  end

  if not (vim and vim.system) then
    vim.schedule(function()
      on_done(nil, nil, "neither plenary.curl nor vim.system available")
    end)
    return
  end

  local marker = "\n__COACH_BRIDGE_STATUS__:"
  local timeout_sec = string.format("%.3f", math.max(0.2, timeout_ms / 1000))
  local cmd = {
    "curl",
    "-sS",
    "--max-redirs",
    "0",
    "--max-time",
    timeout_sec,
    "--connect-timeout",
    timeout_sec,
    "-X",
    method,
    "-w",
    marker .. "%{http_code}",
  }

  -- NEVER put Authorization headers or request bodies into argv.
  local hdr_file = write_private_header_file(opts.headers)
  if hdr_file then
    table.insert(cmd, "-H")
    table.insert(cmd, "@" .. hdr_file)
  end

  local sys_opts = { text = true }
  if opts.body then
    table.insert(cmd, "--data-binary")
    table.insert(cmd, "@-")
    sys_opts.stdin = opts.body
  end
  table.insert(cmd, url)

  local ok_sys, sys_err = pcall(
    vim.system,
    cmd,
    sys_opts,
    vim.schedule_wrap(function(obj)
      cleanup_temp_file(hdr_file)
      if not obj or obj.code ~= 0 then
        local msg = (obj and obj.stderr and obj.stderr ~= "") and vim.trim(obj.stderr) or "unreachable"
        on_done(nil, nil, redact_transport_error(msg))
        return
      end
      local out = obj.stdout or ""
      local idx = out:find(marker, 1, true)
      if not idx then
        on_done(nil, out, "missing status marker")
        return
      end
      local body = out:sub(1, idx - 1)
      local code = tonumber(out:sub(idx + #marker))
      on_done(code, body, nil)
    end)
  )
  if not ok_sys then
    cleanup_temp_file(hdr_file)
    vim.schedule(function()
      on_done(nil, nil, redact_transport_error(sys_err))
    end)
  end
end

-- ==================== SYNC STATE COMPATIBILITY MIRROR ====================

local function default_sync_state()
  return {
    byte_offset = 0,
    concepts_byte_offset = 0,
    handoffs_byte_offset = 0,
    quarantined_events = 0,
    quarantined_concepts = 0,
    quarantined_handoffs = 0,
    held_uncertain = 0,
    auth_blocked = false,
    disk_error = false,
    sync_state = "synced",
    last_sync_ts = nil,
    last_sync_epoch = 0,
    last_error = nil,
    consecutive_failures = 0,
  }
end

function M.read_sync_state()
  local st = default_sync_state()
  local f = io.open(M.get_sync_state_path(), "r")
  if f then
    local content = f:read("*a")
    f:close()
    local ok, data = json_decode(content)
    if ok and type(data) == "table" then
      st.byte_offset = math.max(0, tonumber(data.byte_offset) or 0)
      st.concepts_byte_offset = math.max(0, tonumber(data.concepts_byte_offset) or 0)
      st.handoffs_byte_offset = math.max(0, tonumber(data.handoffs_byte_offset) or 0)
      st.quarantined_events = math.max(0, tonumber(data.quarantined_events) or 0)
      st.quarantined_concepts = math.max(0, tonumber(data.quarantined_concepts) or 0)
      st.quarantined_handoffs = math.max(0, tonumber(data.quarantined_handoffs) or 0)
      st.held_uncertain = math.max(0, tonumber(data.held_uncertain) or 0)
      st.auth_blocked = data.auth_blocked == true
      st.disk_error = data.disk_error == true
      st.sync_state = type(data.sync_state) == "string" and data.sync_state or st.sync_state
      st.last_sync_ts = type(data.last_sync_ts) == "string" and data.last_sync_ts or nil
      st.last_sync_epoch = tonumber(data.last_sync_epoch) or 0
      st.last_error = type(data.last_error) == "string" and data.last_error or nil
      st.consecutive_failures = math.max(0, tonumber(data.consecutive_failures) or 0)
    end
  end
  return st
end

function M.write_sync_state(st)
  local path = M.get_sync_state_path()
  ensure_dir(M.get_data_dir())
  local ok_enc, encoded = json_encode(st)
  if not ok_enc then
    return false
  end
  local tmp = path .. ".tmp"
  local f = io.open(tmp, "w")
  if not f then
    return false
  end
  f:write(encoded .. "\n")
  f:close()
  local ok_ren = os.rename(tmp, path)
  if not ok_ren then
    local fw = io.open(path, "w")
    if fw then
      fw:write(encoded .. "\n")
      fw:close()
    end
    pcall(os.remove, tmp)
  end
  return true
end

local function refresh_sync_state_mirror()
  local dir = M.get_data_dir()
  local ev = spool.status(dir, "events")
  local co = spool.status(dir, "concepts")
  local ho = spool.status(dir, "handoffs")
  local latest_ts = ev.last_sync_ts or co.last_sync_ts or ho.last_sync_ts
  local latest_ep = math.max(ev.last_sync_epoch or 0, co.last_sync_epoch or 0, ho.last_sync_epoch or 0)
  local any_disk_err = ev.disk_error or co.disk_error or ho.disk_error
  local any_auth = ev.auth_blocked or co.auth_blocked or ho.auth_blocked
  local overall = "synced"
  if any_disk_err then
    overall = "unknown"
  elseif any_auth then
    overall = "auth_blocked"
  elseif (ho.held_uncertain or 0) > 0 then
    overall = "held_uncertain"
  elseif (ev.pending_count or 0) > 0 or (co.pending_count or 0) > 0 or (ho.pending_count or 0) > 0 then
    overall = "queued"
  end

  local st = {
    byte_offset = ev.ack_offset or 0,
    concepts_byte_offset = co.ack_offset or 0,
    handoffs_byte_offset = ho.ack_offset or 0,
    quarantined_events = ev.quarantined_count or 0,
    quarantined_concepts = co.quarantined_count or 0,
    quarantined_handoffs = ho.quarantined_count or 0,
    held_uncertain = ho.held_uncertain or 0,
    auth_blocked = any_auth,
    disk_error = any_disk_err,
    sync_state = overall,
    last_sync_ts = latest_ts,
    last_sync_epoch = latest_ep,
    last_error = ev.last_error or co.last_error or ho.last_error,
    consecutive_failures = math.max(ev.consecutive_failures or 0, co.consecutive_failures or 0, ho.consecutive_failures or 0),
  }
  pcall(M.write_sync_state, st)
  return st
end

-- ==================== AUTH & BACKOFF GUARDS ====================

local function check_retry_gate(dir, stream, opts)
  local cur = spool.read_cursor(dir, stream)
  local now = os.time()
  local sig = settings_signature()

  if cur.auth_blocked then
    if opts.manual then
      cur.auth_blocked = false
      cur.auth_settings_sig = nil
      cur.backoff_until_epoch = 0
      spool.write_cursor(dir, stream, cur)
    elseif cur.auth_settings_sig and cur.auth_settings_sig ~= sig then
      -- Settings changed (e.g., new token or URL): lift auth block!
      cur.auth_blocked = false
      cur.auth_settings_sig = nil
      cur.backoff_until_epoch = 0
      cur.consecutive_failures = 0
      spool.write_cursor(dir, stream, cur)
    else
      return false, "auth_blocked"
    end
  end

  if not opts.manual and (cur.backoff_until_epoch or 0) > now then
    return false, "backoff"
  end

  return true, nil
end

-- ==================== CONTEXT SNAPSHOT (15-MIN TTL) ====================

function M.read_snapshot()
  local path = M.get_snapshot_path()
  local f = io.open(path, "r")
  if not f then
    return nil, nil, false
  end
  local content = f:read("*a")
  f:close()
  local ok, data = json_decode(content)
  if not ok or type(data) ~= "table" then
    return nil, nil, false
  end
  local fetched = tonumber(data._fetched_at_epoch) or 0
  local age_sec = fetched > 0 and math.max(0, os.time() - fetched) or nil
  local fresh = age_sec ~= nil and age_sec < (M.config.snapshot_ttl_sec or 900)
  return data, age_sec, fresh
end

local function write_snapshot(data)
  local sanitized = policy.sanitize_context_snapshot(data)
  if not sanitized then
    return false
  end
  local path = M.get_snapshot_path()
  ensure_dir(M.get_data_dir())
  sanitized._fetched_at_epoch = os.time()
  local ok_enc, encoded = json_encode(sanitized)
  if not ok_enc then
    return false
  end
  local tmp = path .. ".tmp"
  local f = io.open(tmp, "w")
  if not f then
    return false
  end
  f:write(encoded .. "\n")
  f:close()
  local ok_ren = os.rename(tmp, path)
  if not ok_ren then
    local fw = io.open(path, "w")
    if fw then
      fw:write(encoded .. "\n")
      fw:close()
    end
    pcall(os.remove, tmp)
  end
  local ok_r, rules = pcall(require, "coach.rules")
  if ok_r and rules.reload_snapshot then
    pcall(rules.reload_snapshot, sanitized)
  end
  return true, sanitized
end

--- Async GET /api/ide/context with 15-minute TTL cache in stdpath("data")/coach/tutor-snapshot.json.
--- Policy-gated before any network request; strips free text & coach_mode_hint on receipt.
function M.fetch_context(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end

  local cached, _, fresh = M.read_snapshot()
  if cached and fresh and not opts.force then
    cb(cached, nil, true)
    return
  end

  local auth = policy.authorize_bridge_request({
    base_url = M.get_url(),
    endpoint_path = "/api/ide/context",
    method = "GET",
    origin = opts.origin,
    bufnr = opts.bufnr,
    path = opts.path,
    project_root = opts.project_root,
  })
  if not auth.allowed then
    cb(cached, "bridge_blocked:" .. tostring(auth.reason), cached ~= nil)
    return
  end

  http_request("GET", auth.url, {
    headers = auth.headers,
    timeout = opts.timeout_ms or M.config.timeout_ms,
  }, function(status, body, err)
    if err or status ~= 200 then
      cb(cached, err or ("HTTP " .. tostring(status)), cached ~= nil)
      return
    end
    local ok_dec, data = json_decode(body)
    if not ok_dec or type(data) ~= "table" or data.schema_version == nil then
      cb(cached, "invalid /api/ide/context payload", cached ~= nil)
      return
    end
    local ok_w, clean = write_snapshot(data)
    if not ok_w then
      cb(cached, "invalid /api/ide/context payload", cached ~= nil)
      return
    end
    cb(clean, nil, false)
  end)
end

-- ==================== SPOOL-BASED BATCH DRAIN (EVENTS & CONCEPTS) ====================

local function flush_batch_stream(spec, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end

  if state[spec.in_flight_key] then
    state[spec.rerun_key] = true
    cb({ ok = true, skipped = "in_flight", sent = 0, accepted = 0, duplicates = 0 }, nil)
    return
  end

  local auth = policy.authorize_bridge_request({
    base_url = M.get_url(),
    endpoint_path = spec.endpoint,
    method = "POST",
    origin = opts.origin,
    bufnr = opts.bufnr,
    path = opts.path,
    project_root = opts.project_root,
  })
  if not auth.allowed then
    cb({ ok = false, blocked = true, sent = 0, accepted = 0, duplicates = 0, error = auth.reason }, auth.reason)
    return
  end

  local dir = M.get_data_dir()
  local gate_ok, gate_reason = check_retry_gate(dir, spec.stream, opts)
  if not gate_ok then
    local st = spool.status(dir, spec.stream)
    cb({
      ok = false,
      skipped = gate_reason,
      auth_blocked = gate_reason == "auth_blocked",
      backoff = gate_reason == "backoff",
      sent = 0,
      accepted = 0,
      duplicates = 0,
      quarantined = 0,
      unsent = st.pending_count or 0,
      sync_state = st.sync_state,
      error = gate_reason,
    }, gate_reason)
    return
  end

  -- Non-destructively migrate any legacy JSONL rows & recover abandoned claims before sending.
  local mig = spool.migrate_legacy(dir, spec.stream, {
    legacy_path = spec.legacy_path_fn(),
    validator = spec.validator,
    quarantine_name = spec.quarantine_name,
  })
  spool.recover_claims(dir, spec.stream)

  state[spec.in_flight_key] = true
  state[spec.rerun_key] = false

  local total_sent = 0
  local total_accepted = 0
  local total_duplicates = 0
  local total_quarantined = mig.quarantined or 0
  local total_batches = 0
  local batch_size = math.min(100, math.max(1, tonumber(opts.batch_size) or M.config.batch_size))

  local function finish(result, err)
    state[spec.in_flight_key] = false
    if spec.on_finish then
      spec.on_finish(result, err)
    end
    refresh_sync_state_mirror()
    local should_rerun = state[spec.rerun_key] and result.ok == true
    state[spec.rerun_key] = false
    if should_rerun then
      vim.schedule(function()
        pcall(flush_batch_stream, spec, { origin = opts.origin, timeout_ms = opts.timeout_ms })
      end)
    end
    cb(result, err)
  end

  local function drain_next()
    local claim, claim_err = spool.claim_next(dir, spec.stream)
    if claim_err then
      local st = spool.status(dir, spec.stream)
      finish({
        ok = false,
        queued = true,
        disk_error = true,
        sync_state = "unknown",
        sent = total_sent,
        accepted = total_accepted,
        duplicates = total_duplicates,
        quarantined = total_quarantined,
        batches = total_batches,
        unsent = st.pending_count or 0,
        error = claim_err,
      }, claim_err)
      return
    end
    if not claim then
      local st = spool.status(dir, spec.stream)
      finish({
        ok = true,
        sent = total_sent,
        accepted = total_accepted,
        duplicates = total_duplicates,
        quarantined = total_quarantined,
        batches = total_batches,
        unsent = st.pending_count or 0,
        partial_tail = st.partial_tail == true,
        sync_state = st.sync_state,
      }, nil)
      return
    end

    local batch, read_err = spool.read_claim_batch(dir, claim, batch_size, spec.validator)
    if not batch then
      spool.release_claim(dir, claim, { last_error = read_err })
      local st = spool.status(dir, spec.stream)
      finish({
        ok = false,
        queued = true,
        disk_error = true,
        sync_state = "unknown",
        sent = total_sent,
        accepted = total_accepted,
        duplicates = total_duplicates,
        quarantined = total_quarantined,
        batches = total_batches,
        unsent = st.pending_count or 0,
        error = read_err,
      }, read_err)
      return
    end

    total_quarantined = total_quarantined + (batch.quarantined or 0)

    if #batch.items == 0 then
      if batch.segment_eof then
        spool.ack_claim(dir, claim, batch, 0)
        drain_next()
      elseif batch.has_partial_tail then
        -- Only incomplete trailing bytes remain; preserve them and stall this segment so
        -- subsequent committed segments can still drain.
        spool.release_claim(dir, claim, {
          has_partial_tail = true,
          stall_offset = batch.next_offset,
          stall_size = batch.total_bytes,
        })
        drain_next()
      else
        spool.release_claim(dir, claim)
        drain_next()
      end
      return
    end

    local payload_tbl = { client_id = client_id() }
    payload_tbl[spec.body_key] = batch.items
    local ok_enc, body = json_encode(payload_tbl)
    if not ok_enc then
      spool.release_claim(dir, claim, { last_error = "json_encode_error" })
      local st = spool.status(dir, spec.stream)
      finish({
        ok = false,
        queued = true,
        sent = total_sent,
        accepted = total_accepted,
        duplicates = total_duplicates,
        quarantined = total_quarantined,
        batches = total_batches,
        unsent = st.pending_count or 0,
        sync_state = st.sync_state,
        error = "json encode error",
      }, "json encode error")
      return
    end

    local sent_count = #batch.items
    http_request("POST", auth.url, {
      headers = auth.headers,
      body = body,
      timeout = opts.timeout_ms or M.config.timeout_ms,
    }, function(status, resp_body, err)
      -- HTTP 401/403: auth rejection — stop automatic retries until settings change or manual retry!
      if not err and (status == 401 or status == 403) then
        local auth_err = "HTTP " .. tostring(status)
        spool.release_claim(dir, claim, {
          last_error = auth_err,
          auth_blocked = true,
          auth_settings_sig = settings_signature(),
          increment_failure = false,
        })
        local st = spool.status(dir, spec.stream)
        finish({
          ok = false,
          queued = true,
          auth_blocked = true,
          status = status,
          sent = total_sent,
          accepted = total_accepted,
          duplicates = total_duplicates,
          quarantined = total_quarantined,
          batches = total_batches,
          unsent = st.pending_count or 0,
          sync_state = st.sync_state,
          error = auth_err,
        }, auth_err)
        return
      end

      -- Network error / timeout / non-200 HTTP status
      if err or status ~= 200 then
        local fail_err = err or ("HTTP " .. tostring(status))
        spool.release_claim(dir, claim, {
          last_error = fail_err,
          increment_failure = true,
          backoff_base_sec = M.config.backoff_base_sec,
          backoff_max_sec = M.config.backoff_max_sec,
        })
        local st = spool.status(dir, spec.stream)
        finish({
          ok = false,
          queued = true,
          timeout = type(fail_err) == "string" and fail_err:lower():find("time", 1, true) ~= nil,
          status = status,
          sent = total_sent,
          accepted = total_accepted,
          duplicates = total_duplicates,
          quarantined = total_quarantined,
          batches = total_batches,
          unsent = st.pending_count or 0,
          sync_state = st.sync_state,
          error = fail_err,
        }, fail_err)
        return
      end

      -- Validate acknowledgement: must be ok=true AND accepted + duplicates == sent!
      local ok_dec, data = json_decode(resp_body)
      if not ok_dec or type(data) ~= "table" or data.ok ~= true then
        local bad_err = "invalid " .. spec.endpoint .. " response"
        spool.release_claim(dir, claim, {
          last_error = bad_err,
          increment_failure = true,
          backoff_base_sec = M.config.backoff_base_sec,
          backoff_max_sec = M.config.backoff_max_sec,
        })
        local st = spool.status(dir, spec.stream)
        finish({
          ok = false,
          queued = true,
          sent = total_sent,
          accepted = total_accepted,
          duplicates = total_duplicates,
          quarantined = total_quarantined,
          batches = total_batches,
          unsent = st.pending_count or 0,
          sync_state = st.sync_state,
          error = bad_err,
        }, bad_err)
        return
      end

      local acc = data.accepted
      local dup = data.duplicates
      if not is_non_negative_int(acc) or not is_non_negative_int(dup) or (acc + dup) ~= sent_count then
        local short_err = string.format(
          "short_ack:accepted=%s,duplicates=%s,sent=%d",
          tostring(acc),
          tostring(dup),
          sent_count
        )
        spool.release_claim(dir, claim, {
          last_error = short_err,
          increment_failure = true,
          backoff_base_sec = M.config.backoff_base_sec,
          backoff_max_sec = M.config.backoff_max_sec,
        })
        local st = spool.status(dir, spec.stream)
        finish({
          ok = false,
          queued = true,
          short_ack = true,
          sent = total_sent,
          accepted = total_accepted,
          duplicates = total_duplicates,
          quarantined = total_quarantined,
          batches = total_batches,
          unsent = st.pending_count or 0,
          sync_state = st.sync_state,
          error = short_err,
        }, short_err)
        return
      end

      -- Durably persist cursor BEFORE marking segment complete or advancing!
      local ok_ack, ack_err, ack_info = spool.ack_claim(dir, claim, batch, sent_count)
      if not ok_ack then
        local st = spool.status(dir, spec.stream)
        finish({
          ok = false,
          queued = true,
          disk_error = true,
          sync_state = "unknown",
          sent = total_sent,
          accepted = total_accepted,
          duplicates = total_duplicates,
          quarantined = total_quarantined,
          batches = total_batches,
          unsent = st.pending_count or 0,
          error = ack_err or (ack_info and ack_info.error) or "cursor_persist_failed",
        }, ack_err or "cursor_persist_failed")
        return
      end

      total_sent = total_sent + sent_count
      total_accepted = total_accepted + acc
      total_duplicates = total_duplicates + dup
      total_batches = total_batches + 1

      -- Continue draining until queue is empty or partial tail / error stops us.
      drain_next()
    end)
  end

  drain_next()
end

function M.flush_events(opts, cb)
  return flush_batch_stream({
    stream = "events",
    endpoint = "/api/ide/events",
    body_key = "events",
    quarantine_name = "events",
    validator = policy.validate_event_record,
    legacy_path_fn = M.get_events_path,
    in_flight_key = "flushing_events",
    rerun_key = "rerun_events",
    on_finish = function(res)
      if res and res.ok then
        state.events_since_flush = 0
      end
    end,
  }, opts, cb)
end

function M.flush_concepts(opts, cb)
  return flush_batch_stream({
    stream = "concepts",
    endpoint = "/api/ide/concepts",
    body_key = "concepts",
    quarantine_name = "concept_inbox",
    validator = policy.validate_concept_record,
    legacy_path_fn = M.get_concepts_path,
    in_flight_key = "flushing_concepts",
    rerun_key = "rerun_concepts",
  }, opts, cb)
end

-- ==================== DIFF HANDOFF (METADATA-ONLY, HOLD UNCERTAIN) ====================

local function validate_handoff_receipt(status, resp_body, err, expected_event_id)
  if err then
    return false, "uncertain", err
  end
  if status == 401 or status == 403 then
    return false, "auth_blocked", "HTTP " .. tostring(status)
  end
  if status ~= 200 then
    if status and status >= 500 then
      return false, "uncertain", "HTTP " .. tostring(status)
    end
    return false, "rejected", "HTTP " .. tostring(status)
  end
  local ok_dec, data = json_decode(resp_body)
  if not ok_dec or type(data) ~= "table" or data.ok ~= true or type(data.handoff_id) ~= "string" or data.handoff_id == "" then
    return false, "uncertain", "invalid_handoff_receipt"
  end
  -- Extended receipt may echo event_id; if present, it MUST match!
  if data.event_id ~= nil and tostring(data.event_id) ~= tostring(expected_event_id) then
    return false, "uncertain", "handoff_event_id_mismatch"
  end
  return true, "ok", data.handoff_id
end

--- Post a metadata-only diff handoff request to POST /api/ide/diff-handoff.
--- Policy-gated before HTTP; rejects/quarantines free-form request text and invalid fields.
--- Supports v1 receipts ({ ok = true, handoff_id = ... }) and extended receipts with matching event_id.
function M.post_diff_handoff(entry, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end

  local ok_val, val_err, payload = policy.validate_handoff_record(entry)
  if not ok_val or not payload then
    local ok_raw, raw_line = json_encode(entry or {})
    quarantine_raw_line("pending_diff_reviews", ok_raw and raw_line or tostring(entry), val_err)
    cb({ ok = false, queued = false, online = false, quarantined = true, error = val_err }, val_err)
    return
  end

  local auth = policy.authorize_bridge_request({
    base_url = M.get_url(),
    endpoint_path = "/api/ide/diff-handoff",
    method = "POST",
    origin = opts.origin,
    bufnr = opts.bufnr,
    path = opts.path,
    project_root = opts.project_root,
  })
  if not auth.allowed then
    cb({ ok = false, blocked = true, online = false, queued = false, error = auth.reason }, auth.reason)
    return
  end

  local ok_enc, body = json_encode(payload)
  if not ok_enc then
    cb({ ok = false, queued = false, online = false }, "json encode error")
    return
  end

  http_request("POST", auth.url, {
    headers = auth.headers,
    body = body,
    timeout = opts.timeout_ms or M.config.timeout_ms,
  }, function(status, resp_body, err)
    local ok_rcpt, kind, val = validate_handoff_receipt(status, resp_body, err, payload.event_id)
    if ok_rcpt then
      cb({
        ok = true,
        online = true,
        queued = false,
        handoff_id = val,
        event_id = payload.event_id,
      }, nil)
      return
    end

    local is_uncertain = (kind == "uncertain")
    local server_idempotent = snapshot_has_capability("handoff_idempotent_v1")
    local held = false
    local queued = false

    if opts.queue_on_fail ~= false then
      if is_uncertain and not server_idempotent then
        local ok_hold = spool.hold_uncertain(M.get_data_dir(), "handoffs", payload, val)
        held = ok_hold == true
      else
        local ok_q = ledger.record_handoff(payload, {
          data_dir = M.get_data_dir(),
          mirror_path = M.get_handoffs_path(),
        })
        queued = ok_q == true
      end
      refresh_sync_state_mirror()
    end

    cb({
      ok = false,
      online = false,
      queued = queued,
      held_uncertain = held,
      uncertain = is_uncertain,
      auth_blocked = (kind == "auth_blocked"),
      status = status,
      handoff_id = nil,
      event_id = payload.event_id,
      error = val,
    }, val)
  end)
end

function M.flush_handoffs(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end

  if state.flushing_handoffs then
    state.rerun_handoffs = true
    cb({ ok = true, skipped = "in_flight", sent = 0 }, nil)
    return
  end

  local auth = policy.authorize_bridge_request({
    base_url = M.get_url(),
    endpoint_path = "/api/ide/diff-handoff",
    method = "POST",
    origin = opts.origin,
    bufnr = opts.bufnr,
    path = opts.path,
    project_root = opts.project_root,
  })
  if not auth.allowed then
    cb({ ok = false, blocked = true, sent = 0, error = auth.reason }, auth.reason)
    return
  end

  local dir = M.get_data_dir()
  local gate_ok, gate_reason = check_retry_gate(dir, "handoffs", opts)
  if not gate_ok then
    local st = spool.status(dir, "handoffs")
    cb({
      ok = false,
      skipped = gate_reason,
      auth_blocked = gate_reason == "auth_blocked",
      backoff = gate_reason == "backoff",
      sent = 0,
      held_uncertain = st.held_uncertain or 0,
      unsent = st.pending_count or 0,
      sync_state = st.sync_state,
      error = gate_reason,
    }, gate_reason)
    return
  end

  local mig = spool.migrate_legacy(dir, "handoffs", {
    legacy_path = M.get_handoffs_path(),
    validator = policy.validate_handoff_record,
    quarantine_name = "pending_diff_reviews",
  })
  spool.recover_claims(dir, "handoffs")

  state.flushing_handoffs = true
  state.rerun_handoffs = false

  local sent = 0
  local held_now = 0
  local handoff_ids = {}
  local quarantined = mig.quarantined or 0
  local server_idempotent = snapshot_has_capability("handoff_idempotent_v1")

  local function finish(result, err)
    state.flushing_handoffs = false
    refresh_sync_state_mirror()
    local should_rerun = state.rerun_handoffs and result.ok == true
    state.rerun_handoffs = false
    if should_rerun then
      vim.schedule(function()
        pcall(M.flush_handoffs, { origin = opts.origin, timeout_ms = opts.timeout_ms })
      end)
    end
    cb(result, err)
  end

  local function drain_next()
    local claim, claim_err = spool.claim_next(dir, "handoffs")
    if claim_err then
      local st = spool.status(dir, "handoffs")
      finish({
        ok = false,
        queued = true,
        disk_error = true,
        sync_state = "unknown",
        sent = sent,
        held_uncertain = st.held_uncertain or 0,
        handoff_ids = handoff_ids,
        quarantined = quarantined,
        unsent = st.pending_count or 0,
        error = claim_err,
      }, claim_err)
      return
    end
    if not claim then
      local st = spool.status(dir, "handoffs")
      finish({
        ok = (held_now == 0),
        sent = sent,
        held_now = held_now,
        held_uncertain = st.held_uncertain or 0,
        handoff_ids = handoff_ids,
        quarantined = quarantined,
        unsent = st.pending_count or 0,
        sync_state = st.sync_state,
      }, held_now > 0 and "held_uncertain" or nil)
      return
    end

    local batch, read_err = spool.read_claim_batch(dir, claim, 1, policy.validate_handoff_record)
    if not batch then
      spool.release_claim(dir, claim, { last_error = read_err })
      local st = spool.status(dir, "handoffs")
      finish({
        ok = false,
        queued = true,
        disk_error = true,
        sync_state = "unknown",
        sent = sent,
        held_uncertain = st.held_uncertain or 0,
        handoff_ids = handoff_ids,
        quarantined = quarantined,
        unsent = st.pending_count or 0,
        error = read_err,
      }, read_err)
      return
    end

    quarantined = quarantined + (batch.quarantined or 0)

    if #batch.items == 0 then
      if batch.segment_eof then
        spool.ack_claim(dir, claim, batch, 0)
        drain_next()
      elseif batch.has_partial_tail then
        spool.release_claim(dir, claim, {
          has_partial_tail = true,
          stall_offset = batch.next_offset,
          stall_size = batch.total_bytes,
        })
        drain_next()
      else
        spool.release_claim(dir, claim)
        drain_next()
      end
      return
    end

    local item = batch.items[1]
    local ok_enc, body = json_encode(item)
    if not ok_enc then
      spool.release_claim(dir, claim, { last_error = "json_encode_error" })
      local st = spool.status(dir, "handoffs")
      finish({
        ok = false,
        queued = true,
        sent = sent,
        held_uncertain = st.held_uncertain or 0,
        handoff_ids = handoff_ids,
        quarantined = quarantined,
        unsent = st.pending_count or 0,
        error = "json encode error",
      }, "json encode error")
      return
    end

    http_request("POST", auth.url, {
      headers = auth.headers,
      body = body,
      timeout = opts.timeout_ms or M.config.timeout_ms,
    }, function(status, resp_body, err)
      local ok_rcpt, kind, val = validate_handoff_receipt(status, resp_body, err, item.event_id)
      if ok_rcpt then
        local ok_ack, ack_err = spool.ack_claim(dir, claim, batch, 1)
        if not ok_ack then
          local st = spool.status(dir, "handoffs")
          finish({
            ok = false,
            queued = true,
            disk_error = true,
            sync_state = "unknown",
            sent = sent,
            held_uncertain = st.held_uncertain or 0,
            handoff_ids = handoff_ids,
            quarantined = quarantined,
            unsent = st.pending_count or 0,
            error = ack_err,
          }, ack_err)
          return
        end
        sent = sent + 1
        table.insert(handoff_ids, val)
        drain_next()
        return
      end

      if kind == "auth_blocked" then
        spool.release_claim(dir, claim, {
          last_error = val,
          auth_blocked = true,
          auth_settings_sig = settings_signature(),
          increment_failure = false,
        })
        local st = spool.status(dir, "handoffs")
        finish({
          ok = false,
          queued = true,
          auth_blocked = true,
          status = status,
          sent = sent,
          held_uncertain = st.held_uncertain or 0,
          handoff_ids = handoff_ids,
          quarantined = quarantined,
          unsent = st.pending_count or 0,
          sync_state = st.sync_state,
          error = val,
        }, val)
        return
      end

      -- Uncertain delivery on non-idempotent v1 server: hold locally for reconciliation
      -- and DO NOT automatically retry!
      if kind == "uncertain" and not server_idempotent then
        local ok_hold, hold_err = spool.hold_uncertain(dir, "handoffs", item, val)
        if not ok_hold then
          spool.release_claim(dir, claim, { last_error = hold_err or val })
          local st = spool.status(dir, "handoffs")
          finish({
            ok = false,
            queued = true,
            disk_error = true,
            sync_state = "unknown",
            sent = sent,
            held_uncertain = st.held_uncertain or 0,
            handoff_ids = handoff_ids,
            quarantined = quarantined,
            unsent = st.pending_count or 0,
            error = hold_err or val,
          }, hold_err or val)
          return
        end
        local ok_ack, ack_err = spool.ack_claim(dir, claim, batch, 0)
        if not ok_ack then
          local st = spool.status(dir, "handoffs")
          finish({
            ok = false,
            queued = true,
            disk_error = true,
            sync_state = "unknown",
            sent = sent,
            held_uncertain = st.held_uncertain or 0,
            handoff_ids = handoff_ids,
            quarantined = quarantined,
            unsent = st.pending_count or 0,
            error = ack_err,
          }, ack_err)
          return
        end
        held_now = held_now + 1
        local st = spool.status(dir, "handoffs")
        finish({
          ok = false,
          held_uncertain = st.held_uncertain or 0,
          held_now = held_now,
          uncertain = true,
          sent = sent,
          handoff_ids = handoff_ids,
          quarantined = quarantined,
          unsent = st.pending_count or 0,
          sync_state = st.sync_state,
          error = val,
        }, val)
        return
      end

      -- Server advertises idempotent handoffs OR explicit non-auth rejection: release for retry/backoff.
      spool.release_claim(dir, claim, {
        last_error = val,
        increment_failure = true,
        backoff_base_sec = M.config.backoff_base_sec,
        backoff_max_sec = M.config.backoff_max_sec,
      })
      local st = spool.status(dir, "handoffs")
      finish({
        ok = false,
        queued = true,
        sent = sent,
        held_uncertain = st.held_uncertain or 0,
        handoff_ids = handoff_ids,
        quarantined = quarantined,
        unsent = st.pending_count or 0,
        sync_state = st.sync_state,
        error = val,
      }, val)
    end)
  end

  drain_next()
end

-- ==================== ORCHESTRATION, RETRY TIMER & TRIGGERS ====================

function M.sync_all(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end

  local results = {
    events = nil,
    concepts = nil,
    handoffs = nil,
    context_ok = false,
  }

  M.flush_events(opts, function(ev_res)
    results.events = ev_res
    M.flush_concepts(opts, function(c_res)
      results.concepts = c_res
      M.flush_handoffs(opts, function(h_res)
        results.handoffs = h_res
        M.fetch_context({
          force = opts.force_context,
          timeout_ms = opts.timeout_ms,
          origin = opts.origin,
          bufnr = opts.bufnr,
          path = opts.path,
          project_root = opts.project_root,
        }, function(snap, ctx_err)
          results.context_ok = snap ~= nil and ctx_err == nil
          results.ok = (ev_res and ev_res.ok) and (c_res and c_res.ok) and (h_res and h_res.ok) and results.context_ok

          if opts.notify then
            local st = M.status()
            if results.ok then
              vim.notify(
                string.format(
                  "Coach sync: OK — events +%d (%d dup), concepts +%d, handoffs +%d | unsent: %d",
                  (ev_res and ev_res.accepted) or 0,
                  (ev_res and ev_res.duplicates) or 0,
                  (c_res and c_res.accepted) or 0,
                  (h_res and h_res.sent) or 0,
                  st.unsent_events
                ),
                vim.log.levels.INFO,
                { title = "Coach Bridge" }
              )
            else
              vim.notify(
                string.format(
                  "Coach sync: %s (%s) — unsent: %d event(s), %d concept(s), held: %d.",
                  st.sync_state or "offline",
                  M.get_url(),
                  st.unsent_events,
                  st.unsent_concepts,
                  st.held_uncertain or 0
                ),
                vim.log.levels.INFO,
                { title = "Coach Bridge" }
              )
            end
          end

          cb(results)
        end)
      end)
    end)
  end)
end

--- Called by coach.ledger on every recorded event; silently flushes every N events (default 25).
--- Respects auth_blocked and backoff via flush_events().
function M.notify_event_recorded(origin)
  state.events_since_flush = state.events_since_flush + 1
  local threshold = tonumber(M.config.flush_every_n) or 25
  if threshold > 0 and state.events_since_flush >= threshold then
    state.events_since_flush = 0
    vim.schedule(function()
      pcall(M.flush_events, { notify = false, origin = origin })
    end)
  end
end

--- Called by coach.capture after durable spool append; silently flushes asynchronously.
function M.notify_concept_captured(origin)
  vim.schedule(function()
    pcall(M.flush_concepts, { notify = false, origin = origin })
  end)
end

--- Start a quiet retry timer (unref'd so it NEVER keeps Neovim alive or delays exit).
function M.start_retry_timer(interval_ms, opts)
  M.stop_retry_timer()
  local uv = vim and vim.uv
  if not (uv and uv.new_timer) then
    return false
  end
  local ms = math.max(1000, tonumber(interval_ms) or M.config.retry_interval_ms)
  opts = opts or {}
  local timer = uv.new_timer()
  if not timer then
    return false
  end
  pcall(function()
    if timer.unref then
      timer:unref()
    end
  end)
  timer:start(
    ms,
    ms,
    vim.schedule_wrap(function()
      local st = M.status()
      if st.unsent_events > 0 or st.ready_segments > 0 then
        pcall(M.flush_events, { notify = false, origin = opts.origin })
      end
      if st.unsent_concepts > 0 then
        pcall(M.flush_concepts, { notify = false, origin = opts.origin })
      end
    end)
  )
  state.retry_timer = timer
  return true
end

function M.stop_retry_timer()
  if state.retry_timer then
    local t = state.retry_timer
    state.retry_timer = nil
    pcall(function()
      t:stop()
      t:close()
    end)
  end
end

--- v4 P12: Exit-time HTTP is removed (zero exit wait). Durable spool segments remain on disk
--- and drain on the next eligible session startup, quiet retry timer, or <leader>ms.
function M.flush_on_leave()
  return { ok = true, skipped = "no_exit_wait" }
end

function M.status()
  policy.load_settings()
  local dir = M.get_data_dir()
  local ev = spool.status(dir, "events")
  local co = spool.status(dir, "concepts")
  local ho = spool.status(dir, "handoffs")
  local _, snap_age, snap_fresh = M.read_snapshot()

  local any_disk_err = ev.disk_error or co.disk_error or ho.disk_error
  local any_auth = ev.auth_blocked or co.auth_blocked or ho.auth_blocked
  local overall = "synced"
  if any_disk_err then
    overall = "unknown"
  elseif any_auth then
    overall = "auth_blocked"
  elseif (ho.held_uncertain or 0) > 0 then
    overall = "held_uncertain"
  elseif (ev.pending_count or 0) > 0 or (co.pending_count or 0) > 0 or (ho.pending_count or 0) > 0 then
    overall = "queued"
  end

  return {
    tutor_url = M.get_url(),
    has_token = get_bearer_token() ~= nil,
    sync_state = overall,
    disk_error = any_disk_err,
    auth_blocked = any_auth,
    backoff_until_epoch = math.max(ev.backoff_until_epoch or 0, co.backoff_until_epoch or 0, ho.backoff_until_epoch or 0),
    last_sync_ts = ev.last_sync_ts or co.last_sync_ts or ho.last_sync_ts,
    last_sync_epoch = math.max(ev.last_sync_epoch or 0, co.last_sync_epoch or 0, ho.last_sync_epoch or 0),
    unsent_events = ev.pending_count or 0,
    unsent_concepts = co.pending_count or 0,
    unsent_handoffs = ho.pending_count or 0,
    unsynced_bytes = ev.pending_bytes or 0,
    ready_segments = ev.ready_segments or 0,
    claimed_segments = ev.claimed_segments or 0,
    held_uncertain = ho.held_uncertain or 0,
    partial_tail = ev.partial_tail == true or co.partial_tail == true or ho.partial_tail == true,
    quarantined_events = ev.quarantined_count or 0,
    quarantined_concepts = co.quarantined_count or 0,
    quarantined_handoffs = ho.quarantined_count or 0,
    consecutive_failures = math.max(ev.consecutive_failures or 0, co.consecutive_failures or 0, ho.consecutive_failures or 0),
    last_error = ev.last_error or co.last_error or ho.last_error,
    snapshot_path = M.get_snapshot_path(),
    snapshot_age_sec = snap_age,
    snapshot_fresh = snap_fresh,
    snapshot_ttl_sec = M.config.snapshot_ttl_sec,
  }
end

return M
