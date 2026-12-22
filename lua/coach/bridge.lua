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
  last_probe = nil,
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

local function copy_list(tbl)
  local out = {}
  if type(tbl) == "table" then
    for _, v in ipairs(tbl) do
      if type(v) == "string" then
        table.insert(out, v)
      end
    end
  end
  return out
end

local function is_cert_error(err)
  if type(err) ~= "string" or err == "" then
    return false
  end
  local low = err:lower()
  if
    low:find("ssl certificate", 1, true)
    or low:find("certificate verify failed", 1, true)
    or low:find("certificate problem", 1, true)
    or low:find("certificate has expired", 1, true)
    or low:find("bad certificate", 1, true)
    or low:find("self signed certificate", 1, true)
    or low:find("self-signed certificate", 1, true)
    or low:find("unable to get local issuer", 1, true)
    or low:find("tls", 1, true)
    or low:find("x509", 1, true)
    or low:find("ssl_error", 1, true)
    or low:find("sec_e_untrusted_root", 1, true)
    or low:find("peer certificate", 1, true)
    or low:find("problem with the ssl", 1, true)
    or low:find("curl: (60)", 1, true)
    or low:find("curl: (51)", 1, true)
    or low:find("curl: (58)", 1, true)
    or low:find("curl: (77)", 1, true)
    or low:find("curl: (83)", 1, true)
    or low:find("curl: (35)", 1, true)
  then
    return true
  end
  return false
end

--- Return validated capabilities ONLY from a fresh (non-expired) snapshot.
--- An expired or missing snapshot returns {} (conservative v1 fallback).
function M.get_capabilities()
  local snap, _, fresh = M.read_snapshot()
  if not fresh or not snap or type(snap.capabilities) ~= "table" then
    return {}
  end
  return copy_list(snap.capabilities)
end

local function snapshot_has_capability(cap_name)
  local caps = M.get_capabilities()
  for _, c in ipairs(caps) do
    if c == cap_name then
      return true
    end
  end
  return false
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

local function sanitize_probe(info)
  if type(info) ~= "table" then
    return nil
  end
  local err_str = nil
  if type(info.error) == "string" and info.error ~= "" then
    err_str = redact_transport_error(info.error):sub(1, 128)
  end
  return {
    ts = type(info.ts) == "string" and info.ts or os.date("!%Y-%m-%dT%H:%M:%SZ"),
    ts_epoch = tonumber(info.ts_epoch) or os.time(),
    ok = info.ok == true,
    http_status = (type(info.http_status) == "number") and info.http_status or nil,
    cert_error = info.cert_error == true,
    not_found = info.not_found == true,
    blocked = info.blocked == true,
    error = err_str,
    capabilities = copy_list(info.capabilities),
    snapshot_status = type(info.snapshot_status) == "string" and info.snapshot_status or "missing",
  }
end

local function record_probe(info)
  state.last_probe = sanitize_probe(info)
  return state.last_probe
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
  if state.data_dir_override ~= dir then
    state.last_probe = nil
    state.events_since_flush = 0
  end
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
    cert_error = false,
    not_found = false,
    sync_state = "synced",
    last_sync_ts = nil,
    last_sync_epoch = 0,
    last_error = nil,
    consecutive_failures = 0,
    capabilities = {},
    snapshot_status = "missing",
    snapshot_fresh = false,
    snapshot_expired = false,
    last_probe = nil,
    migrated_events = 0,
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
      st.cert_error = data.cert_error == true
      st.not_found = data.not_found == true
      st.sync_state = type(data.sync_state) == "string" and data.sync_state or st.sync_state
      st.last_sync_ts = type(data.last_sync_ts) == "string" and data.last_sync_ts or nil
      st.last_sync_epoch = tonumber(data.last_sync_epoch) or 0
      st.last_error = type(data.last_error) == "string" and data.last_error or nil
      st.consecutive_failures = math.max(0, tonumber(data.consecutive_failures) or 0)
      st.capabilities = copy_list(data.capabilities)
      st.snapshot_status = type(data.snapshot_status) == "string" and data.snapshot_status or st.snapshot_status
      st.snapshot_fresh = data.snapshot_fresh == true
      st.snapshot_expired = data.snapshot_expired == true
      if type(data.last_probe) == "table" then
        st.last_probe = sanitize_probe(data.last_probe)
      end
      st.migrated_events = math.max(0, tonumber(data.migrated_events) or 0)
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
  local snap, _, snap_fresh = M.read_snapshot()
  local snap_expired = (snap ~= nil and not snap_fresh)
  local snap_status = snap_fresh and "fresh" or (snap_expired and "expired" or "missing")
  local caps = snap_fresh and copy_list(snap and snap.capabilities) or {}
  local probe = state.last_probe
  local mig = ledger.get_last_migration and ledger.get_last_migration() or nil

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
    cert_error = probe and probe.cert_error == true or false,
    not_found = probe and probe.not_found == true or false,
    sync_state = overall,
    last_sync_ts = latest_ts,
    last_sync_epoch = latest_ep,
    last_error = (probe and not probe.ok and probe.error) or ev.last_error or co.last_error or ho.last_error,
    consecutive_failures = math.max(ev.consecutive_failures or 0, co.consecutive_failures or 0, ho.consecutive_failures or 0),
    capabilities = caps,
    snapshot_status = snap_status,
    snapshot_fresh = snap_fresh == true,
    snapshot_expired = snap_expired,
    last_probe = probe,
    migrated_events = mig and mig.migrated_events or 0,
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
--- An expired snapshot, HTTP 404, or TLS certificate error NEVER opens access, advertises
--- stale capabilities, or discards pending work.
function M.fetch_context(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end

  local cached, _, fresh = M.read_snapshot()
  local expired = (cached ~= nil and not fresh)
  if cached and fresh and not opts.force then
    cb(cached, nil, true, {
      status = 200,
      from_cache = true,
      cert_error = false,
      not_found = false,
      snapshot_status = "fresh",
      capabilities = copy_list(cached.capabilities),
    })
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
    record_probe({
      ok = false,
      blocked = true,
      error = "bridge_blocked:" .. tostring(auth.reason),
      capabilities = {},
      snapshot_status = expired and "expired" or "missing",
    })
    refresh_sync_state_mirror()
    cb(nil, "bridge_blocked:" .. tostring(auth.reason), false, {
      blocked = true,
      cert_error = false,
      not_found = false,
      snapshot_status = expired and "expired" or "missing",
      capabilities = {},
    })
    return
  end

  http_request("GET", auth.url, {
    headers = auth.headers,
    timeout = opts.timeout_ms or M.config.timeout_ms,
  }, function(status, body, err)
    if err or status ~= 200 then
      local cert_err = is_cert_error(err)
      local not_found = (not err and status == 404)
      local msg = cert_err and "tls_certificate_error" or (err or ("HTTP " .. tostring(status)))
      record_probe({
        ok = false,
        http_status = (not err) and status or nil,
        cert_error = cert_err,
        not_found = not_found,
        error = msg,
        capabilities = {},
        snapshot_status = expired and "expired" or "missing",
      })
      refresh_sync_state_mirror()
      cb(nil, msg, false, {
        status = (not err) and status or nil,
        cert_error = cert_err,
        not_found = not_found,
        blocked = false,
        snapshot_status = expired and "expired" or "missing",
        capabilities = {},
      })
      return
    end
    local ok_dec, data = json_decode(body)
    if not ok_dec or type(data) ~= "table" or data.schema_version == nil then
      record_probe({
        ok = false,
        http_status = 200,
        error = "invalid /api/ide/context payload",
        capabilities = {},
        snapshot_status = "invalid",
      })
      refresh_sync_state_mirror()
      cb(nil, "invalid /api/ide/context payload", false, {
        status = 200,
        cert_error = false,
        not_found = false,
        snapshot_status = "invalid",
        capabilities = {},
      })
      return
    end
    local ok_w, clean = write_snapshot(data)
    if not ok_w or not clean then
      record_probe({
        ok = false,
        http_status = 200,
        error = "invalid /api/ide/context payload",
        capabilities = {},
        snapshot_status = "invalid",
      })
      refresh_sync_state_mirror()
      cb(nil, "invalid /api/ide/context payload", false, {
        status = 200,
        cert_error = false,
        not_found = false,
        snapshot_status = "invalid",
        capabilities = {},
      })
      return
    end
    local caps = copy_list(clean.capabilities)
    record_probe({
      ok = true,
      http_status = 200,
      cert_error = false,
      not_found = false,
      error = nil,
      capabilities = caps,
      snapshot_status = "fresh",
    })
    refresh_sync_state_mirror()
    cb(clean, nil, false, {
      status = 200,
      cert_error = false,
      not_found = false,
      snapshot_status = "fresh",
      capabilities = caps,
    })
  end)
end

--- Negotiate server capabilities via fresh snapshot or GET /api/ide/context.
--- Always falls back to empty capabilities ({}, v1 only) on missing, expired, 404, or error.
function M.negotiate_capabilities(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end

  local snap, _, fresh = M.read_snapshot()
  if snap and fresh and not opts.force then
    cb({
      ok = true,
      fresh = true,
      fallback_v1 = false,
      cert_error = false,
      not_found = false,
      blocked = false,
      capabilities = copy_list(snap.capabilities),
      snapshot_status = "fresh",
    })
    return
  end

  if opts.skip_fetch then
    local expired = (snap ~= nil and not fresh)
    cb({
      ok = false,
      fresh = false,
      fallback_v1 = true,
      cert_error = false,
      not_found = false,
      blocked = false,
      capabilities = {},
      snapshot_status = expired and "expired" or "missing",
    })
    return
  end

  M.fetch_context(opts, function(clean, err, _, meta)
    meta = meta or {}
    if clean and not err then
      cb({
        ok = true,
        fresh = true,
        fallback_v1 = false,
        cert_error = false,
        not_found = false,
        blocked = false,
        status = meta.status or 200,
        capabilities = copy_list(clean.capabilities),
        snapshot_status = "fresh",
      })
    else
      cb({
        ok = false,
        fresh = false,
        fallback_v1 = (not meta.cert_error and not meta.blocked),
        cert_error = meta.cert_error == true,
        not_found = meta.not_found == true,
        blocked = meta.blocked == true,
        status = meta.status,
        error = err,
        capabilities = {},
        snapshot_status = meta.snapshot_status or "missing",
      })
    end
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

    -- Export-time redaction & capability-based v1 projection for events.
    local outbound_items = batch.items
    if spec.stream == "events" then
      local caps = M.get_capabilities()
      outbound_items = {}
      for _, raw_item in ipairs(batch.items) do
        local ok_proj, proj_err, projected = ledger.project_for_export(raw_item, caps)
        if ok_proj and projected then
          table.insert(outbound_items, projected)
        else
          local ok_raw, raw_line = json_encode(raw_item or {})
          quarantine_raw_line(spec.quarantine_name, ok_raw and raw_line or tostring(raw_item), proj_err or "export_redacted")
          total_quarantined = total_quarantined + 1
        end
      end
      if #outbound_items == 0 then
        local ok_ack, ack_err = spool.ack_claim(dir, claim, batch, 0)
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
            error = ack_err,
          }, ack_err)
          return
        end
        drain_next()
        return
      end
    end

    local payload_tbl = { client_id = client_id() }
    payload_tbl[spec.body_key] = outbound_items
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

    local sent_count = #outbound_items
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

      -- Network error / TLS cert error / timeout / non-200 HTTP status
      if err or status ~= 200 then
        local cert_err = is_cert_error(err)
        local not_found = (not err and status == 404)
        local fail_err = cert_err and "tls_certificate_error" or (err or ("HTTP " .. tostring(status)))
        if cert_err then
          record_probe({
            ok = false,
            cert_error = true,
            not_found = false,
            error = fail_err,
            capabilities = {},
            snapshot_status = "missing",
          })
        end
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
          cert_error = cert_err,
          not_found = not_found,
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

    local cert_err = is_cert_error(err)
    local is_uncertain = (kind == "uncertain")
    local server_idempotent = snapshot_has_capability("handoff_idempotent_v1")
    local held = false
    local queued = false

    if opts.queue_on_fail ~= false then
      if is_uncertain and not server_idempotent and not cert_err then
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
      cert_error = cert_err,
      auth_blocked = (kind == "auth_blocked"),
      status = status,
      handoff_id = nil,
      event_id = payload.event_id,
      error = cert_err and "tls_certificate_error" or val,
    }, cert_err and "tls_certificate_error" or val)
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

      -- TLS certificate failure: never hold as delivered or drop; keep pending for safe retry.
      if is_cert_error(err) then
        record_probe({
          ok = false,
          cert_error = true,
          error = "tls_certificate_error",
          capabilities = {},
          snapshot_status = "missing",
        })
        spool.release_claim(dir, claim, {
          last_error = "tls_certificate_error",
          increment_failure = true,
          backoff_base_sec = M.config.backoff_base_sec,
          backoff_max_sec = M.config.backoff_max_sec,
        })
        local st = spool.status(dir, "handoffs")
        finish({
          ok = false,
          queued = true,
          cert_error = true,
          sent = sent,
          held_uncertain = st.held_uncertain or 0,
          handoff_ids = handoff_ids,
          quarantined = quarantined,
          unsent = st.pending_count or 0,
          sync_state = st.sync_state,
          error = "tls_certificate_error",
        }, "tls_certificate_error")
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

--- Negotiate server capabilities FIRST, then drain events, concepts, and handoffs.
---   * Bad TLS certificate or policy block aborts drain safely without discarding pending work.
---   * HTTP 404 or non-cert context failure falls back conservatively to v1-only fields.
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
    capabilities = {},
    fallback_v1 = false,
    cert_error = false,
    not_found = false,
    blocked = false,
    ok = false,
  }

  local function finish_notify()
    refresh_sync_state_mirror()
    if opts.notify then
      local st = M.status()
      if results.ok then
        vim.notify(
          string.format(
            "Coach sync: OK — events +%d (%d dup), concepts +%d, handoffs +%d | unsent: %d",
            (results.events and results.events.accepted) or 0,
            (results.events and results.events.duplicates) or 0,
            (results.concepts and results.concepts.accepted) or 0,
            (results.handoffs and results.handoffs.sent) or 0,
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
  end

  M.negotiate_capabilities({
    force = opts.force_context,
    timeout_ms = opts.timeout_ms,
    origin = opts.origin,
    bufnr = opts.bufnr,
    path = opts.path,
    project_root = opts.project_root,
  }, function(neg)
    results.context_ok = neg.ok == true
    results.capabilities = copy_list(neg.capabilities)
    results.fallback_v1 = neg.fallback_v1 == true
    results.cert_error = neg.cert_error == true
    results.not_found = neg.not_found == true
    results.blocked = neg.blocked == true

    -- Never send telemetry over an untrusted TLS endpoint or denied policy origin.
    if neg.cert_error or neg.blocked then
      results.ok = false
      results.error = neg.error or (neg.cert_error and "tls_certificate_error" or "bridge_blocked")
      finish_notify()
      return
    end

    M.flush_events(opts, function(ev_res)
      results.events = ev_res
      M.flush_concepts(opts, function(c_res)
        results.concepts = c_res
        -- Only attempt handoff delivery when context negotiation succeeded or returned HTTP 404
        -- (reachable old v1 server). When offline/unreachable, keep handoffs safely queued in
        -- ready/ rather than prematurely stranding them in held/.
        if not neg.ok and not neg.not_found then
          local h_st = spool.status(M.get_data_dir(), "handoffs")
          results.handoffs = {
            ok = false,
            skipped = "context_unreachable",
            queued = (h_st.pending_count or 0) > 0,
            sent = 0,
            held_uncertain = h_st.held_uncertain or 0,
            unsent = h_st.pending_count or 0,
            sync_state = h_st.sync_state,
            error = neg.error or "context_unreachable",
          }
          results.cert_error = (ev_res and ev_res.cert_error == true)
            or (c_res and c_res.cert_error == true)
          results.ok = false
          finish_notify()
          return
        end
        M.flush_handoffs(opts, function(h_res)
          results.handoffs = h_res
          results.cert_error = (ev_res and ev_res.cert_error == true)
            or (c_res and c_res.cert_error == true)
            or (h_res and h_res.cert_error == true)
          results.ok = (ev_res and ev_res.ok)
            and (c_res and c_res.ok)
            and (h_res and h_res.ok)
            and results.context_ok
          finish_notify()
        end)
      end)
    end)
  end)
end

--- Called on reconnect or startup of an eligible session: clears transient backoff
--- (NEVER clears HTTP 401/403 auth_blocked unless opts.manual == true or settings changed),
--- negotiates capabilities first, and drains pending events, concepts, and handoffs.
function M.on_reconnect(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end

  local dir = M.get_data_dir()
  for _, stream in ipairs({ "events", "concepts", "handoffs" }) do
    local cur = spool.read_cursor(dir, stream)
    if (cur.backoff_until_epoch or 0) > 0 and not cur.auth_blocked then
      cur.backoff_until_epoch = 0
      spool.write_cursor(dir, stream, cur)
    end
  end

  local sync_opts = {}
  for k, v in pairs(opts) do
    sync_opts[k] = v
  end
  if sync_opts.force_context == nil then
    sync_opts.force_context = true
  end
  M.sync_all(sync_opts, cb)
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
      local has_pending = st.unsent_events > 0
        or st.ready_segments > 0
        or st.unsent_concepts > 0
        or st.unsent_handoffs > 0
      if not has_pending then
        return
      end
      if not st.snapshot_fresh then
        M.negotiate_capabilities({ origin = opts.origin }, function(neg)
          if neg.cert_error or neg.blocked then
            return
          end
          if st.unsent_events > 0 or st.ready_segments > 0 then
            pcall(M.flush_events, { notify = false, origin = opts.origin })
          end
          if st.unsent_concepts > 0 then
            pcall(M.flush_concepts, { notify = false, origin = opts.origin })
          end
          if st.unsent_handoffs > 0 then
            pcall(M.flush_handoffs, { notify = false, origin = opts.origin })
          end
        end)
        return
      end
      if st.unsent_events > 0 or st.ready_segments > 0 then
        pcall(M.flush_events, { notify = false, origin = opts.origin })
      end
      if st.unsent_concepts > 0 then
        pcall(M.flush_concepts, { notify = false, origin = opts.origin })
      end
      if st.unsent_handoffs > 0 then
        pcall(M.flush_handoffs, { notify = false, origin = opts.origin })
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
  local snap, snap_age, snap_fresh = M.read_snapshot()
  local snap_expired = (snap ~= nil and not snap_fresh)
  local snap_status = snap_fresh and "fresh" or (snap_expired and "expired" or "missing")
  local caps = snap_fresh and copy_list(snap and snap.capabilities) or {}
  local probe = state.last_probe
  if not probe then
    local persisted = M.read_sync_state()
    probe = persisted.last_probe
  end
  local mig = ledger.get_last_migration and ledger.get_last_migration() or nil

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
    cert_error = probe and probe.cert_error == true or false,
    not_found = probe and probe.not_found == true or false,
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
    last_error = (probe and not probe.ok and probe.error) or ev.last_error or co.last_error or ho.last_error,
    capabilities = caps,
    last_probe = probe,
    legacy_migration = mig,
    migrated_events = mig and mig.migrated_events or 0,
    snapshot_path = M.get_snapshot_path(),
    snapshot_status = snap_status,
    snapshot_age_sec = snap_age,
    snapshot_fresh = snap_fresh,
    snapshot_expired = snap_expired,
    snapshot_ttl_sec = M.config.snapshot_ttl_sec,
  }
end

return M
