-- tests/harness.lua
-- Reusable, zero-dependency test harness for Neovim 0.10.4+.
-- Provides:
--   * checkout-first, plugin-free runtimepath setup
--   * isolated temporary stdpath() / XDG storage
--   * deterministic clock (os.time, os.date, vim.uv.now, vim.uv.hrtime)
--   * HTTP / process / browser / bootstrap spies that reject real network calls
--   * minimal assertion helpers

local M = {}

local DEFAULT_EPOCH = 1766349000 -- 2025-12-21T20:30:00Z

local SENSITIVE_ENV_VARS = {
  "OPENROUTER_API_KEY",
  "COACH_TUTOR_TOKEN",
  "COACH_TUTOR_URL",
  "COACH_LAYA_URL",
  "AI_API_BASE",
  "AI_LOCAL_MODEL",
}

local NETWORK_BINARIES = {
  curl = true,
  wget = true,
  nc = true,
  netcat = true,
  ncat = true,
  ssh = true,
  scp = true,
  sftp = true,
  ftp = true,
  ["invoke-webrequest"] = true,
  ["invoke-restmethod"] = true,
}

local GIT_NETWORK_SUBCMDS = {
  clone = true,
  fetch = true,
  pull = true,
  push = true,
  ["ls-remote"] = true,
  submodule = true,
}

local function normalize_path(path)
  if not path or path == "" then
    return ""
  end
  local p = path:gsub("\\", "/")
  if #p > 1 then
    p = p:gsub("/+$", "")
  end
  return p
end

local function basename_lower(bin)
  local b = tostring(bin or ""):gsub("\\", "/"):match("([^/]+)$") or ""
  b = b:lower():gsub("%.exe$", "")
  return b
end

local function contains_url(s)
  if type(s) ~= "string" then
    return false
  end
  return s:match("https?://") ~= nil or s:match("git://") ~= nil or s:match("ssh://") ~= nil
end

local function classify_command(cmd)
  local argv
  local raw
  if type(cmd) == "table" then
    argv = cmd
    raw = table.concat(vim.tbl_map(tostring, cmd), " ")
  else
    raw = tostring(cmd or "")
    argv = {}
    for token in raw:gmatch("%S+") do
      table.insert(argv, token)
    end
  end

  local bin = basename_lower(argv[1] or "")
  if NETWORK_BINARIES[bin] then
    return "network", raw
  end

  if bin == "git" then
    for i = 2, #argv do
      local tok = tostring(argv[i])
      if not tok:match("^%-") then
        if GIT_NETWORK_SUBCMDS[tok:lower()] then
          return "bootstrap_or_network", raw
        end
        break
      end
    end
  end

  if contains_url(raw) then
    return "network_url", raw
  end

  return nil, raw
end

--- Resolve the checkout root from a script path (fallback: cwd).
function M.detect_root(script_path)
  local src = script_path
  if not src or src == "" then
    local info = debug.getinfo(2, "S")
    src = info and info.source or ""
  end
  src = src:gsub("^@", "")
  if src ~= "" then
    local abs = vim.fn.fnamemodify(src, ":p")
    local dir = vim.fn.fnamemodify(abs, ":h")
    -- If called from tests/run.lua or tests/harness.lua, root is one level up.
    if basename_lower(dir) == "tests" then
      return normalize_path(vim.fn.fnamemodify(dir, ":h"))
    end
    return normalize_path(dir)
  end
  return normalize_path(vim.fn.getcwd())
end

--- Replace runtimepath and packpath with checkout + $VIMRUNTIME only (no plugins).
function M.setup_runtimepath(root)
  root = normalize_path(root)
  local vimruntime = normalize_path(vim.env.VIMRUNTIME or vim.fn.expand("$VIMRUNTIME"))
  local orig_rtp = vim.o.runtimepath
  local orig_packpath = vim.o.packpath

  vim.opt.runtimepath = { root, vimruntime }
  vim.opt.packpath = {}

  return {
    root = root,
    vimruntime = vimruntime,
    restore = function()
      vim.o.runtimepath = orig_rtp
      vim.o.packpath = orig_packpath
    end,
  }
end

--- Create an isolated temporary storage tree and redirect stdpath() + XDG env vars.
function M.setup_temp_storage()
  local base = normalize_path(vim.fn.tempname()) .. "-nvim-test"
  local dirs = {
    root = base,
    data = vim.fs.joinpath(base, "data"),
    cache = vim.fs.joinpath(base, "cache"),
    state = vim.fs.joinpath(base, "state"),
    config = vim.fs.joinpath(base, "config"),
    runtime = vim.fs.joinpath(base, "runtime"),
    tmp = vim.fs.joinpath(base, "tmp"),
  }

  for _, d in pairs(dirs) do
    vim.fn.mkdir(d, "p")
  end

  local orig_stdpath = vim.fn.stdpath
  local orig_env = {}
  for _, key in ipairs({
    "XDG_DATA_HOME",
    "XDG_CACHE_HOME",
    "XDG_STATE_HOME",
    "XDG_CONFIG_HOME",
    "XDG_RUNTIME_DIR",
  }) do
    orig_env[key] = vim.env[key]
  end
  for _, key in ipairs(SENSITIVE_ENV_VARS) do
    orig_env[key] = vim.env[key]
    vim.env[key] = nil
  end

  vim.env.XDG_DATA_HOME = dirs.data
  vim.env.XDG_CACHE_HOME = dirs.cache
  vim.env.XDG_STATE_HOME = dirs.state
  vim.env.XDG_CONFIG_HOME = dirs.config
  vim.env.XDG_RUNTIME_DIR = dirs.runtime

  vim.fn.stdpath = function(what)
    if what == "data" then
      return dirs.data
    elseif what == "cache" then
      return dirs.cache
    elseif what == "state" then
      return dirs.state
    elseif what == "config" then
      return dirs.config
    elseif what == "run" then
      return dirs.runtime
    elseif what == "log" then
      return dirs.state
    elseif what == "config_dirs" or what == "data_dirs" then
      return {}
    end
    return vim.fs.joinpath(dirs.tmp, tostring(what or "other"))
  end

  local function cleanup()
    vim.fn.stdpath = orig_stdpath
    for key, val in pairs(orig_env) do
      vim.env[key] = val
    end
    if vim.env.NVIM_TEST_KEEP_TMP ~= "1" and dirs.root:match("-nvim%-test$") then
      pcall(vim.fn.delete, dirs.root, "rf")
    end
  end

  return {
    dirs = dirs,
    path = function(...)
      return vim.fs.joinpath(dirs.root, ...)
    end,
    is_inside = function(p)
      local np = normalize_path(p)
      local nr = normalize_path(dirs.root)
      return np == nr or np:sub(1, #nr + 1) == (nr .. "/")
    end,
    cleanup = cleanup,
  }
end

--- Install a deterministic clock overriding os.time, os.date, vim.uv.now, and vim.uv.hrtime.
function M.setup_clock(initial_epoch)
  local orig_time = os.time
  local orig_date = os.date
  local orig_uv_now = vim.uv.now
  local orig_uv_hrtime = vim.uv.hrtime

  local state = {
    epoch = initial_epoch or DEFAULT_EPOCH,
    hr_ns = 1000000000,
    ms_offset = 0,
  }

  local clock = {
    DEFAULT_EPOCH = DEFAULT_EPOCH,
    real_hrtime = orig_uv_hrtime,
    real_now = orig_uv_now,
  }

  function clock.now()
    return state.epoch
  end

  function clock.set(epoch)
    state.epoch = assert(tonumber(epoch), "clock.set expects numeric epoch seconds")
    state.ms_offset = 0
  end

  function clock.advance(seconds)
    local delta = assert(tonumber(seconds), "clock.advance expects numeric seconds")
    state.epoch = state.epoch + math.floor(delta)
    state.hr_ns = state.hr_ns + math.floor(delta * 1e9)
    return state.epoch
  end

  function clock.advance_ns(ns)
    local delta = assert(tonumber(ns), "clock.advance_ns expects numeric nanoseconds")
    state.hr_ns = state.hr_ns + math.floor(delta)
    local total_ms = state.ms_offset + (delta / 1e6)
    local extra_sec = math.floor(total_ms / 1000)
    state.ms_offset = total_ms - (extra_sec * 1000)
    if extra_sec ~= 0 then
      state.epoch = state.epoch + extra_sec
    end
    return state.hr_ns
  end

  function clock.hrtime()
    return state.hr_ns
  end

  function clock.iso(epoch)
    return orig_date("!%Y-%m-%dT%H:%M:%SZ", epoch or state.epoch)
  end

  function clock.reset(epoch)
    state.epoch = epoch or initial_epoch or DEFAULT_EPOCH
    state.hr_ns = 1000000000
    state.ms_offset = 0
  end

  function clock.restore()
    os.time = orig_time
    os.date = orig_date
    vim.uv.now = orig_uv_now
    vim.uv.hrtime = orig_uv_hrtime
  end

  os.time = function(t)
    if t ~= nil then
      return orig_time(t)
    end
    return state.epoch
  end

  os.date = function(fmt, t)
    if t == nil then
      return orig_date(fmt or "%c", state.epoch)
    end
    return orig_date(fmt, t)
  end

  vim.uv.now = function()
    return (state.epoch * 1000) + math.floor(state.ms_offset)
  end

  vim.uv.hrtime = function()
    return state.hr_ns
  end

  return clock
end

--- Install HTTP, process, browser, and lazy.nvim bootstrap spies that reject real network/bootstrap.
function M.setup_network_guard()
  local orig_system = vim.system
  local orig_fn_system = vim.fn.system
  local orig_jobstart = vim.fn.jobstart
  local orig_popen = io.popen
  local orig_ui_open = vim.ui.open
  local orig_lazy_preload = package.preload["lazy"]
  local orig_curl_preload = package.preload["plenary.curl"]

  local http_handler = nil
  local system_handler = nil

  local guard = {
    http_calls = {},
    system_calls = {},
    open_calls = {},
    bootstrap_attempts = {},
  }

  function guard.reset()
    guard.http_calls = {}
    guard.system_calls = {}
    guard.open_calls = {}
    guard.bootstrap_attempts = {}
    http_handler = nil
    system_handler = nil
  end

  function guard.mock_http(fn)
    http_handler = fn
  end

  function guard.mock_system(fn)
    system_handler = fn
  end

  local function make_curl_method(method)
    return function(url, opts)
      local call = {
        transport = "plenary.curl",
        method = method,
        url = url,
        opts = opts,
      }
      table.insert(guard.http_calls, call)
      if http_handler then
        return http_handler(call)
      end
      error("Real network call rejected in test runner (plenary.curl " .. method .. " " .. tostring(url) .. ")", 2)
    end
  end

  local curl_spy = {
    get = make_curl_method("GET"),
    post = make_curl_method("POST"),
    put = make_curl_method("PUT"),
    delete = make_curl_method("DELETE"),
    patch = make_curl_method("PATCH"),
    head = make_curl_method("HEAD"),
    request = function(opts)
      opts = opts or {}
      local method = tostring(opts.method or "GET"):upper()
      return make_curl_method(method)(opts.url, opts)
    end,
  }

  package.preload["plenary.curl"] = function()
    return curl_spy
  end
  package.loaded["plenary.curl"] = nil

  package.preload["lazy"] = function()
    table.insert(guard.bootstrap_attempts, { module = "lazy" })
    error("Plugin bootstrap rejected in test runner (require('lazy'))", 2)
  end
  package.loaded["lazy"] = nil

  vim.system = function(cmd, opts, on_exit)
    local kind, raw = classify_command(cmd)
    local call = { transport = "vim.system", cmd = cmd, opts = opts, kind = kind, raw = raw }
    table.insert(guard.system_calls, call)
    if kind then
      table.insert(guard.http_calls, call)
    end
    if system_handler then
      return system_handler(call, on_exit)
    end
    error("External process call rejected in test runner (vim.system: " .. raw .. ")", 2)
  end

  vim.fn.system = function(cmd, input)
    local kind, raw = classify_command(cmd)
    local call = { transport = "vim.fn.system", cmd = cmd, input = input, kind = kind, raw = raw }
    table.insert(guard.system_calls, call)
    if kind then
      table.insert(guard.http_calls, call)
    end
    if system_handler then
      return system_handler(call)
    end
    error("External process call rejected in test runner (vim.fn.system: " .. raw .. ")", 2)
  end

  vim.fn.jobstart = function(cmd, opts)
    local kind, raw = classify_command(cmd)
    local call = { transport = "vim.fn.jobstart", cmd = cmd, opts = opts, kind = kind, raw = raw }
    table.insert(guard.system_calls, call)
    if kind then
      table.insert(guard.http_calls, call)
    end
    if system_handler then
      return system_handler(call)
    end
    error("External process call rejected in test runner (vim.fn.jobstart: " .. raw .. ")", 2)
  end

  io.popen = function(cmd, mode)
    local kind, raw = classify_command(cmd)
    local call = { transport = "io.popen", cmd = cmd, mode = mode, kind = kind, raw = raw }
    table.insert(guard.system_calls, call)
    if kind then
      table.insert(guard.http_calls, call)
    end
    if system_handler then
      return system_handler(call)
    end
    error("External process call rejected in test runner (io.popen: " .. raw .. ")", 2)
  end

  vim.ui.open = function(path, opts)
    local call = { path = path, opts = opts }
    table.insert(guard.open_calls, call)
    error("External URL/file open rejected in test runner (vim.ui.open: " .. tostring(path) .. ")", 2)
  end

  function guard.restore()
    vim.system = orig_system
    vim.fn.system = orig_fn_system
    vim.fn.jobstart = orig_jobstart
    io.popen = orig_popen
    vim.ui.open = orig_ui_open
    package.preload["lazy"] = orig_lazy_preload
    package.preload["plenary.curl"] = orig_curl_preload
    package.loaded["lazy"] = nil
    package.loaded["plenary.curl"] = nil
  end

  return guard
end

--- Build a minimal assertion helper table.
function M.make_assert()
  local A = {}

  function A.truthy(val, msg)
    if not val then
      error((msg or "expected truthy value") .. " (got: " .. vim.inspect(val) .. ")", 2)
    end
  end

  function A.falsy(val, msg)
    if val then
      error((msg or "expected falsy value") .. " (got: " .. vim.inspect(val) .. ")", 2)
    end
  end

  function A.eq(actual, expected, msg)
    if not vim.deep_equal(actual, expected) then
      error(
        string.format(
          "%s\n  expected: %s\n  actual:   %s",
          msg or "values not equal",
          vim.inspect(expected),
          vim.inspect(actual)
        ),
        2
      )
    end
  end

  function A.neq(actual, unexpected, msg)
    if vim.deep_equal(actual, unexpected) then
      error((msg or "values should not be equal") .. " (both: " .. vim.inspect(actual) .. ")", 2)
    end
  end

  function A.match(str, pattern, msg)
    local s = tostring(str or "")
    if not s:match(pattern) then
      error(
        string.format(
          "%s\n  pattern: %q\n  actual:  %q",
          msg or "string did not match pattern",
          pattern,
          s
        ),
        2
      )
    end
  end

  function A.throws(fn, pattern, msg)
    local ok, err = pcall(fn)
    if ok then
      error(msg or "expected function to throw an error, but it succeeded", 2)
    end
    if pattern then
      local es = tostring(err or "")
      if not es:match(pattern) then
        error(
          string.format(
            "%s\n  expected error pattern: %q\n  actual error:           %q",
            msg or "thrown error did not match pattern",
            pattern,
            es
          ),
          2
        )
      end
    end
    return err
  end

  return A
end

--- Measure elapsed wall-clock milliseconds of `fn` across 1 discarded cold run plus
--- `iterations` warm samples (default 9) using `clock.real_hrtime()`.
--- Optional `opts.before(i)` / `opts.after(i)` hooks run outside the timed region.
--- Returns { cold_ms, samples, median_ms, max_ms }.
function M.measure_ms(clock, fn, opts)
  opts = opts or {}
  local iterations = opts.iterations or 9
  local before = opts.before
  local after = opts.after
  local real_hrtime = clock.real_hrtime

  if before then
    before(0)
  end
  local cold_t0 = real_hrtime()
  fn(0)
  local cold_ms = (real_hrtime() - cold_t0) / 1e6
  if after then
    after(0)
  end

  local samples = {}
  local max_ms = 0
  for i = 1, iterations do
    if before then
      before(i)
    end
    local t0 = real_hrtime()
    fn(i)
    local ms = (real_hrtime() - t0) / 1e6
    if after then
      after(i)
    end
    samples[i] = ms
    if ms > max_ms then
      max_ms = ms
    end
  end

  local sorted = {}
  for i = 1, #samples do
    sorted[i] = samples[i]
  end
  table.sort(sorted)
  local mid = math.floor(#sorted / 2)
  local median_ms
  if (#sorted % 2) == 1 then
    median_ms = sorted[mid + 1]
  else
    median_ms = (sorted[mid] + sorted[mid + 1]) / 2
  end

  return {
    cold_ms = cold_ms,
    samples = samples,
    median_ms = median_ms,
    max_ms = max_ms,
  }
end

--- Create the full isolated test environment for a run.
function M.create_env(root)
  root = normalize_path(root)
  local rtp = M.setup_runtimepath(root)
  local storage = M.setup_temp_storage()
  local clock = M.setup_clock(DEFAULT_EPOCH)
  local guard = M.setup_network_guard()
  local assert_lib = M.make_assert()

  local env = {
    root = root,
    rtp = rtp,
    storage = storage,
    clock = clock,
    http = guard,
    assert = assert_lib,
    fixtures_dir = vim.fs.joinpath(root, "tests", "fixtures"),
  }

  --- Wait for an async libuv/vim.schedule predicate using the REAL monotonic clock (never hangs under frozen fake clock).
  function env.wait_until(predicate, timeout_ms)
    timeout_ms = timeout_ms or 500
    local deadline = clock.real_hrtime() + (timeout_ms * 1e6)
    while true do
      if predicate() then
        return true
      end
      if clock.real_hrtime() >= deadline then
        return false
      end
      vim.uv.run("nowait")
      if predicate() then
        return true
      end
      vim.wait(10, predicate, 1)
    end
  end

  function env.cleanup()
    guard.restore()
    clock.restore()
    storage.cleanup()
    rtp.restore()
  end

  return env
end

return M
