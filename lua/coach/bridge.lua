-- coach/bridge.lua
-- Async Neovim <-> C# Study Studio HTTP bridge (v4 P02 policy-gated).
-- Design invariants:
--   * Loads isolated settings via coach/policy.lua independent of AI plugin load order; shell wins.
--   * Gates EVERY request through coach/policy.lua before HTTP (denies unknown/employer/unresolved
--     origins, plane mode, non-HTTPS remote URLs, and forbidden Prove/formal routes).
--   * Quarantines legacy free-text rows (signature, note, free-form request, non-catalog symbols,
--     nested extra fields) locally under quarantine/ before any network operation; never deletes
--     legacy files and never transmits quarantined records.
--   * Isolates headers: only the exact validated Studio origin gets COACH_TUTOR_TOKEN on POST;
--     never forwards OPENROUTER_API_KEY; disables redirects; keeps headers & bodies out of argv.
--   * Strips free text and coach_mode_hint from GET /api/ide/context responses on receipt.
--   * Uses random per-installation client_id (never machine hostname).

local M = {}

local ledger = require("coach.ledger")
local policy = require("coach.policy")

M.config = {
  default_url = "http://127.0.0.1:8850",
  timeout_ms = 1500,
  flush_every_n = 25,
  batch_size = 100,
  snapshot_ttl_sec = 15 * 60,
}

local state = {
  url_override = nil,
  data_dir_override = nil,
  events_since_flush = 0,
  flushing_events = false,
  flushing_concepts = false,
  flushing_handoffs = false,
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

-- ==================== QUARANTINE FOR LEGACY FREE TEXT ====================

local function quarantine_raw_line(queue_name, raw_line, reason)
  local qdir = M.get_quarantine_dir()
  ensure_dir(qdir)
  local qpath = join_path(qdir, tostring(queue_name or "legacy") .. ".quarantine.jsonl")
  local wrapper = {
    quarantined_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    reason = tostring(reason or "invalid_record"):sub(1, 64),
    raw = raw_line,
  }
  local ok_enc, encoded = json_encode(wrapper)
  local f = io.open(qpath, "a")
  if f then
    if ok_enc then
      f:write(encoded .. "\n")
    else
      f:write(tostring(raw_line) .. "\n")
    end
    f:close()
    return true
  end
  return false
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

-- ==================== SYNC STATE & SPOOL HELPERS ====================

local function default_sync_state()
  return {
    byte_offset = 0,
    concepts_byte_offset = 0,
    handoffs_byte_offset = 0,
    quarantined_events = 0,
    quarantined_concepts = 0,
    quarantined_handoffs = 0,
    last_sync_ts = nil,
    last_sync_epoch = 0,
    last_error = nil,
    consecutive_failures = 0,
  }
end

function M.read_sync_state()
  local st = default_sync_state()
  local f = io.open(M.get_sync_state_path(), "r")
  if not f then
    return st
  end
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
    st.last_sync_ts = type(data.last_sync_ts) == "string" and data.last_sync_ts or nil
    st.last_sync_epoch = tonumber(data.last_sync_epoch) or 0
    st.last_error = type(data.last_error) == "string" and data.last_error or nil
    st.consecutive_failures = math.max(0, tonumber(data.consecutive_failures) or 0)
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

--- Read up to max_items complete validated JSONL records starting at byte_offset.
--- Any record failing strict validation (legacy free text, forbidden keys, nested extras,
--- non-catalog symbols) is quarantined locally and NEVER included in outbound items.
local function read_jsonl_batch(path, byte_offset, max_items, validator, queue_name)
  local f = io.open(path, "rb")
  if not f then
    return { items = {}, quarantined = 0, next_offset = 0, total_bytes = 0, remaining_bytes = 0 }
  end
  local total_bytes = f:seek("end") or 0
  local offset = tonumber(byte_offset) or 0
  if offset < 0 or offset > total_bytes then
    offset = 0
  end
  if offset >= total_bytes then
    f:close()
    return { items = {}, quarantined = 0, next_offset = offset, total_bytes = total_bytes, remaining_bytes = 0 }
  end

  f:seek("set", offset)
  local items = {}
  local quarantined = 0
  local cur_offset = offset

  while #items < max_items do
    local line = f:read("*l")
    if not line then
      break
    end
    local after_pos = f:seek() or cur_offset
    local trimmed = line:gsub("\r$", "")
    if trimmed ~= "" then
      local ok, obj = json_decode(trimmed)
      if ok and type(obj) == "table" then
        if validator then
          local ok_val, reason, clean = validator(obj)
          if ok_val and clean then
            table.insert(items, clean)
          else
            quarantine_raw_line(queue_name, trimmed, reason)
            quarantined = quarantined + 1
          end
        else
          table.insert(items, obj)
        end
        cur_offset = after_pos
      elseif after_pos < total_bytes then
        quarantine_raw_line(queue_name, trimmed, "malformed_json")
        quarantined = quarantined + 1
        cur_offset = after_pos
      else
        -- Possible partial trailing write at EOF: do not advance past it yet.
        break
      end
    else
      cur_offset = after_pos
    end
  end

  f:close()
  return {
    items = items,
    quarantined = quarantined,
    next_offset = cur_offset,
    total_bytes = total_bytes,
    remaining_bytes = math.max(0, total_bytes - cur_offset),
  }
end

local function count_jsonl_after_offset(path, byte_offset)
  local f = io.open(path, "rb")
  if not f then
    return 0, 0
  end
  local total_bytes = f:seek("end") or 0
  local offset = tonumber(byte_offset) or 0
  if offset < 0 or offset > total_bytes then
    offset = 0
  end
  if offset >= total_bytes then
    f:close()
    return 0, 0
  end
  f:seek("set", offset)
  local count = 0
  for line in f:lines() do
    if line and line:gsub("%s+", "") ~= "" then
      count = count + 1
    end
  end
  f:close()
  return count, math.max(0, total_bytes - offset)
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

-- ==================== ASYNC BATCHED EVENT & CONCEPT FLUSH ====================

function M.flush_events(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end

  if state.flushing_events then
    cb({ ok = true, skipped = "in_flight", sent = 0, accepted = 0, duplicates = 0 }, nil)
    return
  end

  -- Gate BEFORE any network request.
  local auth = policy.authorize_bridge_request({
    base_url = M.get_url(),
    endpoint_path = "/api/ide/events",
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

  local sync_st = M.read_sync_state()
  local batch = read_jsonl_batch(
    M.get_events_path(),
    sync_st.byte_offset,
    opts.batch_size or M.config.batch_size,
    policy.validate_event_record,
    "events"
  )

  if batch.quarantined > 0 then
    sync_st.quarantined_events = (sync_st.quarantined_events or 0) + batch.quarantined
  end

  if #batch.items == 0 then
    if batch.next_offset ~= sync_st.byte_offset or batch.quarantined > 0 then
      sync_st.byte_offset = batch.next_offset
      M.write_sync_state(sync_st)
    end
    state.events_since_flush = 0
    cb({
      ok = true,
      sent = 0,
      accepted = 0,
      duplicates = 0,
      quarantined = batch.quarantined,
      unsent = 0,
    }, nil)
    return
  end

  local ok_enc, body = json_encode({
    client_id = client_id(),
    events = batch.items,
  })
  if not ok_enc then
    cb({ ok = false, queued = true, sent = 0 }, "json encode error")
    return
  end

  state.flushing_events = true
  http_request("POST", auth.url, {
    headers = auth.headers,
    body = body,
    timeout = opts.timeout_ms or M.config.timeout_ms,
  }, function(status, resp_body, err)
    state.flushing_events = false
    local latest = M.read_sync_state()
    if batch.quarantined > 0 then
      latest.quarantined_events = (latest.quarantined_events or 0) + batch.quarantined
    end

    if err or status ~= 200 then
      latest.consecutive_failures = (latest.consecutive_failures or 0) + 1
      latest.last_error = err or ("HTTP " .. tostring(status))
      M.write_sync_state(latest)
      local unsent = count_jsonl_after_offset(M.get_events_path(), latest.byte_offset)
      cb({
        ok = false,
        queued = true,
        sent = 0,
        accepted = 0,
        duplicates = 0,
        quarantined = batch.quarantined,
        unsent = unsent,
        error = latest.last_error,
      }, latest.last_error)
      return
    end

    local ok_dec, data = json_decode(resp_body)
    if not ok_dec or type(data) ~= "table" or data.ok ~= true then
      latest.consecutive_failures = (latest.consecutive_failures or 0) + 1
      latest.last_error = "invalid /api/ide/events response"
      M.write_sync_state(latest)
      cb({ ok = false, queued = true, sent = 0, error = latest.last_error }, latest.last_error)
      return
    end

    latest.byte_offset = batch.next_offset
    latest.last_sync_ts = os.date("!%Y-%m-%dT%H:%M:%SZ")
    latest.last_sync_epoch = os.time()
    latest.consecutive_failures = 0
    latest.last_error = nil
    M.write_sync_state(latest)
    state.events_since_flush = 0

    local unsent = count_jsonl_after_offset(M.get_events_path(), latest.byte_offset)
    cb({
      ok = true,
      sent = #batch.items,
      accepted = tonumber(data.accepted) or 0,
      duplicates = tonumber(data.duplicates) or 0,
      quarantined = batch.quarantined,
      unsent = unsent,
    }, nil)
  end)
end

function M.flush_concepts(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end

  if state.flushing_concepts then
    cb({ ok = true, skipped = "in_flight", sent = 0, accepted = 0, duplicates = 0 }, nil)
    return
  end

  local auth = policy.authorize_bridge_request({
    base_url = M.get_url(),
    endpoint_path = "/api/ide/concepts",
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

  local sync_st = M.read_sync_state()
  local batch = read_jsonl_batch(
    M.get_concepts_path(),
    sync_st.concepts_byte_offset,
    opts.batch_size or M.config.batch_size,
    policy.validate_concept_record,
    "concept_inbox"
  )

  if batch.quarantined > 0 then
    sync_st.quarantined_concepts = (sync_st.quarantined_concepts or 0) + batch.quarantined
  end

  if #batch.items == 0 then
    if batch.next_offset ~= sync_st.concepts_byte_offset or batch.quarantined > 0 then
      sync_st.concepts_byte_offset = batch.next_offset
      M.write_sync_state(sync_st)
    end
    cb({
      ok = true,
      sent = 0,
      accepted = 0,
      duplicates = 0,
      quarantined = batch.quarantined,
      unsent = 0,
    }, nil)
    return
  end

  local ok_enc, body = json_encode({
    client_id = client_id(),
    concepts = batch.items,
  })
  if not ok_enc then
    cb({ ok = false, queued = true, sent = 0 }, "json encode error")
    return
  end

  state.flushing_concepts = true
  http_request("POST", auth.url, {
    headers = auth.headers,
    body = body,
    timeout = opts.timeout_ms or M.config.timeout_ms,
  }, function(status, resp_body, err)
    state.flushing_concepts = false
    local latest = M.read_sync_state()
    if batch.quarantined > 0 then
      latest.quarantined_concepts = (latest.quarantined_concepts or 0) + batch.quarantined
    end

    if err or status ~= 200 then
      latest.last_error = err or ("HTTP " .. tostring(status))
      M.write_sync_state(latest)
      local unsent = count_jsonl_after_offset(M.get_concepts_path(), latest.concepts_byte_offset)
      cb({
        ok = false,
        queued = true,
        sent = 0,
        quarantined = batch.quarantined,
        unsent = unsent,
        error = latest.last_error,
      }, latest.last_error)
      return
    end

    local ok_dec, data = json_decode(resp_body)
    if not ok_dec or type(data) ~= "table" or data.ok ~= true then
      cb({ ok = false, queued = true, sent = 0, error = "invalid /api/ide/concepts response" }, "invalid response")
      return
    end

    latest.concepts_byte_offset = batch.next_offset
    latest.last_sync_ts = os.date("!%Y-%m-%dT%H:%M:%SZ")
    latest.last_sync_epoch = os.time()
    latest.last_error = nil
    M.write_sync_state(latest)

    local unsent = count_jsonl_after_offset(M.get_concepts_path(), latest.concepts_byte_offset)
    cb({
      ok = true,
      sent = #batch.items,
      accepted = tonumber(data.accepted) or 0,
      duplicates = tonumber(data.duplicates) or 0,
      quarantined = batch.quarantined,
      unsent = unsent,
    }, nil)
  end)
end

-- ==================== DIFF HANDOFF (METADATA-ONLY, NO FREE-FORM REQUEST) ====================

local function queue_handoff_locally(payload)
  local path = M.get_handoffs_path()
  ensure_dir(path:match("^(.*)[/\\][^/\\]+$"))
  local ok_enc, encoded = json_encode(payload)
  if not ok_enc then
    return false
  end
  local f = io.open(path, "a")
  if not f then
    return false
  end
  f:write(encoded .. "\n")
  f:close()
  return true
end

--- Post a metadata-only diff handoff request to POST /api/ide/diff-handoff.
--- Policy-gated before HTTP; rejects/quarantines free-form request text and invalid fields.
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
    if not err and status == 200 then
      local ok_dec, data = json_decode(resp_body)
      if ok_dec and type(data) == "table" and data.ok == true and data.handoff_id then
        cb({
          ok = true,
          online = true,
          queued = false,
          handoff_id = tostring(data.handoff_id),
          event_id = payload.event_id,
        }, nil)
        return
      end
    end

    if opts.queue_on_fail ~= false then
      queue_handoff_locally(payload)
    end
    cb({
      ok = false,
      online = false,
      queued = opts.queue_on_fail ~= false,
      handoff_id = nil,
      event_id = payload.event_id,
      error = err or ("HTTP " .. tostring(status)),
    }, err or ("HTTP " .. tostring(status)))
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

  local sync_st = M.read_sync_state()
  local batch = read_jsonl_batch(
    M.get_handoffs_path(),
    sync_st.handoffs_byte_offset,
    25,
    policy.validate_handoff_record,
    "pending_diff_reviews"
  )

  if batch.quarantined > 0 then
    sync_st.quarantined_handoffs = (sync_st.quarantined_handoffs or 0) + batch.quarantined
  end

  if #batch.items == 0 then
    if batch.next_offset ~= sync_st.handoffs_byte_offset or batch.quarantined > 0 then
      sync_st.handoffs_byte_offset = batch.next_offset
      M.write_sync_state(sync_st)
    end
    cb({ ok = true, sent = 0, quarantined = batch.quarantined, unsent = 0 }, nil)
    return
  end

  state.flushing_handoffs = true
  local idx = 1
  local sent = 0
  local handoff_ids = {}

  local function send_next()
    if idx > #batch.items then
      state.flushing_handoffs = false
      local latest = M.read_sync_state()
      latest.handoffs_byte_offset = batch.next_offset
      if batch.quarantined > 0 then
        latest.quarantined_handoffs = (latest.quarantined_handoffs or 0) + batch.quarantined
      end
      latest.last_sync_ts = os.date("!%Y-%m-%dT%H:%M:%SZ")
      latest.last_sync_epoch = os.time()
      M.write_sync_state(latest)
      cb({ ok = true, sent = sent, handoff_ids = handoff_ids, quarantined = batch.quarantined, unsent = 0 }, nil)
      return
    end
    local item = batch.items[idx]
    idx = idx + 1
    M.post_diff_handoff(item, {
      queue_on_fail = false,
      timeout_ms = opts.timeout_ms,
      origin = auth.origin,
    }, function(res, err)
      if not res or not res.ok then
        state.flushing_handoffs = false
        local latest = M.read_sync_state()
        local unsent = count_jsonl_after_offset(M.get_handoffs_path(), latest.handoffs_byte_offset)
        cb({
          ok = false,
          queued = true,
          sent = sent,
          quarantined = batch.quarantined,
          unsent = unsent,
          error = err,
        }, err)
        return
      end
      sent = sent + 1
      if res.handoff_id then
        table.insert(handoff_ids, res.handoff_id)
      end
      send_next()
    end)
  end

  send_next()
end

-- ==================== ORCHESTRATION & TRIGGERS ====================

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
                  "Coach sync: tutor offline/blocked (%s) — queued locally (%d unsent event(s), %d concept(s)).",
                  M.get_url(),
                  st.unsent_events,
                  st.unsent_concepts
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

--- Called by coach.capture after appending to concept_inbox.jsonl; silently flushes asynchronously.
function M.notify_concept_captured(origin)
  vim.schedule(function()
    pcall(M.flush_concepts, { notify = false, origin = origin })
  end)
end

--- Best-effort non-blocking flush on VimLeavePre (never errors or notifies).
function M.flush_on_leave()
  local st = M.status()
  if st.unsent_events > 0 then
    pcall(M.flush_events, { notify = false, timeout_ms = 1000 })
  end
  if st.unsent_concepts > 0 then
    pcall(M.flush_concepts, { notify = false, timeout_ms = 1000 })
  end
end

function M.status()
  policy.load_settings()
  local sync_st = M.read_sync_state()
  local unsent_events, unsynced_bytes = count_jsonl_after_offset(M.get_events_path(), sync_st.byte_offset)
  local unsent_concepts = count_jsonl_after_offset(M.get_concepts_path(), sync_st.concepts_byte_offset)
  local unsent_handoffs = count_jsonl_after_offset(M.get_handoffs_path(), sync_st.handoffs_byte_offset)
  local _, snap_age, snap_fresh = M.read_snapshot()

  return {
    tutor_url = M.get_url(),
    has_token = get_bearer_token() ~= nil,
    last_sync_ts = sync_st.last_sync_ts,
    last_sync_epoch = sync_st.last_sync_epoch,
    unsent_events = unsent_events,
    unsent_concepts = unsent_concepts,
    unsent_handoffs = unsent_handoffs,
    unsynced_bytes = unsynced_bytes,
    quarantined_events = sync_st.quarantined_events or 0,
    quarantined_concepts = sync_st.quarantined_concepts or 0,
    quarantined_handoffs = sync_st.quarantined_handoffs or 0,
    consecutive_failures = sync_st.consecutive_failures,
    last_error = sync_st.last_error,
    snapshot_path = M.get_snapshot_path(),
    snapshot_age_sec = snap_age,
    snapshot_fresh = snap_fresh,
    snapshot_ttl_sec = M.config.snapshot_ttl_sec,
  }
end

return M
