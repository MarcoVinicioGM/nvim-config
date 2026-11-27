-- coach/bridge.lua
-- Phase 4: Async Neovim <-> C# Study Studio HTTP bridge.
-- Design invariants:
--   * Never blocks the Neovim main loop (100% async plenary.curl with async vim.system curl fallback).
--   * Hard 1500 ms HTTP timeout; offline = queue locally and move on, zero errors/popups/slowdowns.
--   * Optional bearer auth via COACH_TUTOR_TOKEN (never echoed, never logged).
--   * Strictly metadata-only telemetry (zero source code, snippets, diff text, or absolute paths).
--   * Persistent spool cursor in stdpath("data")/coach/sync-state.json for idempotent replay.
--   * Cached tutor context in stdpath("data")/coach/tutor-snapshot.json with 15-minute (900s) TTL.

local M = {}

local ledger = require("coach.ledger")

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

local ALLOWED_EVENT_KEYS = {
  schema_version = true,
  event_id = true,
  ts = true,
  ts_epoch = true,
  host = true,
  project_hash = true,
  mode = true,
  event_type = true,
  rule_id = true,
  habit_category = true,
  curriculum_ref = true,
  blind_spot_match = true,
  level = true,
  max_level_viewed = true,
  outcome = true,
  self_explained = true,
  time_to_fix_sec = true,
  bypassed_ladder = true,
  llm_tier = true,
  cost_usd = true,
  cached = true,
  hunk_count = true,
  finding_count = true,
  failure_streak = true,
  unlocked = true,
}

local ALLOWED_CONCEPT_KEYS = {
  schema_version = true,
  event_id = true,
  ts = true,
  project_hash = true,
  mode = true,
  symbol = true,
  signature = true,
  note = true,
  has_definition = true,
  curriculum_ref = true,
  unlocked = true,
  spoiler_guarded = true,
  status = true,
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
  local host = "nvim"
  if vim and vim.uv and vim.uv.os_gethostname then
    local ok, h = pcall(vim.uv.os_gethostname)
    if ok and type(h) == "string" and h ~= "" then
      host = h:gsub("[^%w._-]", ""):sub(1, 32)
    end
  end
  return "nvim-" .. host
end

local function get_bearer_token()
  local tok = vim and vim.env and vim.env.COACH_TUTOR_TOKEN
  if type(tok) == "string" and tok ~= "" then
    return tok
  end
  return nil
end

local function post_headers()
  local headers = { ["Content-Type"] = "application/json" }
  local tok = get_bearer_token()
  if tok then
    headers["Authorization"] = "Bearer " .. tok
  end
  return headers
end

-- ==================== PUBLIC CONFIG & PATHS ====================

function M.get_url()
  if state.url_override then
    return state.url_override
  end
  return normalize_url(vim and vim.env and vim.env.COACH_TUTOR_URL)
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

-- ==================== ASYNC HTTP TRANSPORT (1500ms TIMEOUT) ====================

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
      on_done(status, body, err)
    end

    local fn = (method == "POST") and curl.post or curl.get
    local req_opts = {
      timeout = timeout_ms,
      headers = opts.headers,
      body = opts.body,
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
    "--max-time",
    timeout_sec,
    "--connect-timeout",
    timeout_sec,
    "-X",
    method,
    "-w",
    marker .. "%{http_code}",
  }
  if opts.headers then
    for k, v in pairs(opts.headers) do
      table.insert(cmd, "-H")
      table.insert(cmd, k .. ": " .. v)
    end
  end
  if opts.body then
    table.insert(cmd, "--data-raw")
    table.insert(cmd, opts.body)
  end
  table.insert(cmd, url)

  local ok_sys, sys_err = pcall(
    vim.system,
    cmd,
    { text = true },
    vim.schedule_wrap(function(obj)
      if not obj or obj.code ~= 0 then
        local msg = (obj and obj.stderr and obj.stderr ~= "") and vim.trim(obj.stderr) or "unreachable"
        on_done(nil, nil, msg)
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
    vim.schedule(function()
      on_done(nil, nil, tostring(sys_err))
    end)
  end
end

-- ==================== SYNC STATE & SPOOL HELPERS ====================

local function default_sync_state()
  return {
    byte_offset = 0,
    concepts_byte_offset = 0,
    handoffs_byte_offset = 0,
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

local function sanitize_record(rec, whitelist)
  if type(rec) ~= "table" then
    return nil
  end
  local clean = {}
  for k, v in pairs(rec) do
    if whitelist[k] then
      clean[k] = v
    end
  end
  return clean
end

--- Read up to max_items complete newline-terminated JSONL records starting at byte_offset.
local function read_jsonl_batch(path, byte_offset, max_items, whitelist)
  local f = io.open(path, "rb")
  if not f then
    return { items = {}, next_offset = 0, total_bytes = 0, remaining_bytes = 0 }
  end
  local total_bytes = f:seek("end") or 0
  local offset = tonumber(byte_offset) or 0
  if offset < 0 or offset > total_bytes then
    offset = 0 -- file rotated or truncated
  end
  if offset >= total_bytes then
    f:close()
    return { items = {}, next_offset = offset, total_bytes = total_bytes, remaining_bytes = 0 }
  end

  f:seek("set", offset)
  local items = {}
  local cur_offset = offset

  while #items < max_items do
    local line = f:read("*l")
    if not line then
      break
    end
    local after_pos = f:seek() or cur_offset
    -- Only consume complete lines (file position moved past '\n' or hit clean EOF with valid JSON)
    local trimmed = line:gsub("\r$", "")
    if trimmed ~= "" then
      local ok, obj = json_decode(trimmed)
      if ok and type(obj) == "table" then
        local clean = whitelist and sanitize_record(obj, whitelist) or obj
        if clean then
          table.insert(items, clean)
        end
        cur_offset = after_pos
      elseif after_pos < total_bytes then
        -- Malformed line in the middle of the spool: skip so cursor never stalls forever
        cur_offset = after_pos
      else
        -- Possible partial trailing write at EOF: do not advance past it yet
        break
      end
    else
      cur_offset = after_pos
    end
  end

  f:close()
  return {
    items = items,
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
  local path = M.get_snapshot_path()
  ensure_dir(M.get_data_dir())
  local to_save = vim.deepcopy(data)
  to_save._fetched_at_epoch = os.time()
  local ok_enc, encoded = json_encode(to_save)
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
    pcall(rules.reload_snapshot)
  end
  return true
end

--- Async GET /api/ide/context with 15-minute TTL cache in stdpath("data")/coach/tutor-snapshot.json.
--- Offline = silently returns cached snapshot (if any) without error or notification.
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

  http_request("GET", M.get_url() .. "/api/ide/context", {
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
    write_snapshot(data)
    cb(data, nil, false)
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

  local sync_st = M.read_sync_state()
  local batch = read_jsonl_batch(
    M.get_events_path(),
    sync_st.byte_offset,
    opts.batch_size or M.config.batch_size,
    ALLOWED_EVENT_KEYS
  )

  if #batch.items == 0 then
    if batch.next_offset ~= sync_st.byte_offset then
      sync_st.byte_offset = batch.next_offset
      M.write_sync_state(sync_st)
    end
    state.events_since_flush = 0
    cb({ ok = true, sent = 0, accepted = 0, duplicates = 0, unsent = 0 }, nil)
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
  http_request("POST", M.get_url() .. "/api/ide/events", {
    headers = post_headers(),
    body = body,
    timeout = opts.timeout_ms or M.config.timeout_ms,
  }, function(status, resp_body, err)
    state.flushing_events = false
    local latest = M.read_sync_state()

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

  local sync_st = M.read_sync_state()
  local batch = read_jsonl_batch(
    M.get_concepts_path(),
    sync_st.concepts_byte_offset,
    opts.batch_size or M.config.batch_size,
    ALLOWED_CONCEPT_KEYS
  )

  if #batch.items == 0 then
    if batch.next_offset ~= sync_st.concepts_byte_offset then
      sync_st.concepts_byte_offset = batch.next_offset
      M.write_sync_state(sync_st)
    end
    cb({ ok = true, sent = 0, accepted = 0, duplicates = 0, unsent = 0 }, nil)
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
  http_request("POST", M.get_url() .. "/api/ide/concepts", {
    headers = post_headers(),
    body = body,
    timeout = opts.timeout_ms or M.config.timeout_ms,
  }, function(status, resp_body, err)
    state.flushing_concepts = false
    local latest = M.read_sync_state()

    if err or status ~= 200 then
      latest.last_error = err or ("HTTP " .. tostring(status))
      M.write_sync_state(latest)
      local unsent = count_jsonl_after_offset(M.get_concepts_path(), latest.concepts_byte_offset)
      cb({ ok = false, queued = true, sent = 0, unsent = unsent, error = latest.last_error }, latest.last_error)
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
      unsent = unsent,
    }, nil)
  end)
end

-- ==================== DIFF HANDOFF (METADATA-ONLY) ====================

local function sanitize_handoff(entry)
  entry = entry or {}
  local clean_rules = {}
  if type(entry.rule_ids) == "table" then
    for _, r in ipairs(entry.rule_ids) do
      if type(r) == "string" and r ~= "" then
        table.insert(clean_rules, r:sub(1, 64))
      end
    end
  end
  return {
    schema_version = 1,
    event_id = tostring(entry.event_id or ("diff-" .. tostring(os.time()))):sub(1, 128),
    ts = tostring(entry.ts or os.date("!%Y-%m-%dT%H:%M:%SZ")):sub(1, 64),
    project_hash = tostring(entry.project_hash or ""):sub(1, 32),
    mode = (entry.mode == "study" or entry.mode == "work") and entry.mode or "work",
    hunk_count = math.max(0, math.floor(tonumber(entry.hunk_count) or 0)),
    finding_count = math.max(0, math.floor(tonumber(entry.finding_count) or 0)),
    rule_ids = clean_rules,
    request = tostring(entry.request or "review my staged C# changes"):sub(1, 240),
  }
end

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
--- Falls back to appending to pending_diff_reviews.jsonl when offline.
function M.post_diff_handoff(entry, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end

  local payload = sanitize_handoff(entry)
  local ok_enc, body = json_encode(payload)
  if not ok_enc then
    cb({ ok = false, queued = false, online = false }, "json encode error")
    return
  end

  http_request("POST", M.get_url() .. "/api/ide/diff-handoff", {
    headers = post_headers(),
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

  local sync_st = M.read_sync_state()
  local batch = read_jsonl_batch(M.get_handoffs_path(), sync_st.handoffs_byte_offset, 25, nil)
  if #batch.items == 0 then
    cb({ ok = true, sent = 0, unsent = 0 }, nil)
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
      latest.last_sync_ts = os.date("!%Y-%m-%dT%H:%M:%SZ")
      latest.last_sync_epoch = os.time()
      M.write_sync_state(latest)
      cb({ ok = true, sent = sent, handoff_ids = handoff_ids, unsent = 0 }, nil)
      return
    end
    local item = batch.items[idx]
    idx = idx + 1
    M.post_diff_handoff(item, { queue_on_fail = false, timeout_ms = opts.timeout_ms }, function(res, err)
      if not res or not res.ok then
        state.flushing_handoffs = false
        local latest = M.read_sync_state()
        local unsent = count_jsonl_after_offset(M.get_handoffs_path(), latest.handoffs_byte_offset)
        cb({ ok = false, queued = true, sent = sent, unsent = unsent, error = err }, err)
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
        M.fetch_context({ force = opts.force_context, timeout_ms = opts.timeout_ms }, function(snap, ctx_err)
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
                  "Coach sync: tutor offline/unreachable (%s) — queued locally (%d unsent event(s), %d concept(s)).",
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
function M.notify_event_recorded()
  state.events_since_flush = state.events_since_flush + 1
  local threshold = tonumber(M.config.flush_every_n) or 25
  if threshold > 0 and state.events_since_flush >= threshold then
    state.events_since_flush = 0
    vim.schedule(function()
      pcall(M.flush_events, { notify = false })
    end)
  end
end

--- Called by coach.capture after appending to concept_inbox.jsonl; silently flushes asynchronously.
function M.notify_concept_captured()
  vim.schedule(function()
    pcall(M.flush_concepts, { notify = false })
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
    consecutive_failures = sync_st.consecutive_failures,
    last_error = sync_st.last_error,
    snapshot_path = M.get_snapshot_path(),
    snapshot_age_sec = snap_age,
    snapshot_fresh = snap_fresh,
    snapshot_ttl_sec = M.config.snapshot_ttl_sec,
  }
end

return M
