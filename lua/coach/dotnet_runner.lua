-- coach/dotnet_runner.lua
-- Pure, 0.10.4-compatible helper for C# test/debugger resolution and execution (P09).
--   * Resolves actual `netcoredbg` and `dotnet` executables (returns nil when absent; never fabricates paths)
--   * Resolves nearest `.csproj` and actual built target DLL (`<AssemblyName>` or stem, newest mtime)
--   * Extends LazyVim's `test.core` extra options without replacing adapter conversion or consumers
--   * Registers `coach.test_coach` consumer at most once
--   * Builds explicit argv arrays for `dotnet test` / `easy-dotnet` terminal (safe with spaces, zero `--no-build`)
--   * Keeps `coreclr` consistent across DAP and neotest-dotnet
--   * Leaves tests usable when `netcoredbg` is missing

local M = {}

M.DAP_ADAPTER_NAME = "coreclr"

M.DEFAULT_CUSTOM_ATTRIBUTES = {
  xunit = { "Fact", "Theory" },
  nunit = { "Test", "TestCase", "TestCaseSource", "Values" },
  tunit = { "Test", "Arguments", "ClassDataSource", "MethodDataSource", "Matrix" },
  mstest = { "TestMethod", "DataTestMethod" },
}

local function normalize_sep(path)
  return tostring(path or ""):gsub("\\", "/")
end

local function trim_trailing_slash(path)
  local p = normalize_sep(path)
  if #p > 1 and not p:match("^%a:/$") then
    p = p:gsub("/+$", "")
  end
  return p
end

local function join_path(...)
  if vim.fs and vim.fs.joinpath then
    return vim.fs.joinpath(...)
  end
  local parts = {}
  for i = 1, select("#", ...) do
    local s = select(i, ...)
    if type(s) == "string" and s ~= "" then
      table.insert(parts, (s:gsub("[/\\]+$", "")))
    end
  end
  return table.concat(parts, "/")
end

local function is_windows(opts)
  if opts and opts.is_windows ~= nil then
    return opts.is_windows == true
  end
  return vim.fn.has("win32") == 1
end

local function exepath_fn(opts)
  return (opts and opts.exepath) or vim.fn.exepath
end

local function executable_fn(opts)
  return (opts and opts.executable) or function(p)
    return vim.fn.executable(p) == 1
  end
end

local function data_dir_fn(opts)
  if opts and opts.data_dir then
    return opts.data_dir
  end
  return vim.fn.stdpath("data")
end

local function env_tbl(opts)
  return (opts and opts.env) or vim.env
end

--- Resolve an executable by checking PATH first, then explicit verified candidate paths.
--- Returns the real executable path or nil if none is actually executable.
local function resolve_candidates(name, extra_candidates, opts)
  local ep = exepath_fn(opts)
  local is_exec = executable_fn(opts)

  local from_path = ep(name)
  if type(from_path) == "string" and from_path ~= "" then
    return from_path
  end

  for _, full in ipairs(extra_candidates or {}) do
    if type(full) == "string" and full ~= "" and is_exec(full) then
      return full
    end
  end

  return nil
end

--- Resolve the actual `netcoredbg` executable path, or nil when not installed.
--- Checks PATH, Mason `bin/`, and Mason `packages/netcoredbg/`.
function M.resolve_netcoredbg(opts)
  opts = opts or {}
  local data_dir = data_dir_fn(opts)
  local candidates = is_windows(opts)
      and { "netcoredbg.exe", "netcoredbg.cmd", "netcoredbg" }
    or { "netcoredbg" }

  local paths = {}
  local mason_bin = join_path(data_dir, "mason", "bin")
  local mason_pkg = join_path(data_dir, "mason", "packages", "netcoredbg")
  local mason_pkg_nested = join_path(mason_pkg, "netcoredbg")

  for _, name in ipairs(candidates) do
    table.insert(paths, join_path(mason_bin, name))
  end
  for _, name in ipairs(candidates) do
    table.insert(paths, join_path(mason_pkg, name))
    table.insert(paths, join_path(mason_pkg_nested, name))
  end

  return resolve_candidates("netcoredbg", paths, opts)
end

--- Resolve the actual `dotnet` executable path, or nil when not installed.
--- Checks PATH, DOTNET_ROOT, and standard user-local install directory (`~/.dotnet`).
function M.resolve_dotnet(opts)
  opts = opts or {}
  local env = env_tbl(opts)
  local exe_name = is_windows(opts) and "dotnet.exe" or "dotnet"
  local paths = {}

  if type(env.DOTNET_ROOT) == "string" and env.DOTNET_ROOT ~= "" then
    table.insert(paths, join_path(env.DOTNET_ROOT, exe_name))
  end

  local home = env.HOME or env.USERPROFILE
  if type(home) == "string" and home ~= "" then
    table.insert(paths, join_path(home, ".dotnet", exe_name))
  end

  return resolve_candidates("dotnet", paths, opts)
end

function M.has_debugger(opts)
  return M.resolve_netcoredbg(opts) ~= nil
end

function M.has_space(path)
  return type(path) == "string" and path:find("%s") ~= nil
end

--- Safe directory scan using vim.uv.fs_scandir (handles spaces and Unicode without shell/glob).
local function scandir_entries(dir)
  local uv = vim.uv or vim.loop
  if not uv or not uv.fs_scandir or not uv.fs_scandir_next then
    return {}
  end
  local handle = uv.fs_scandir(dir)
  if not handle then
    return {}
  end
  local entries = {}
  while true do
    local name, typ = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    table.insert(entries, { name = name, type = typ })
  end
  table.sort(entries, function(a, b)
    return a.name < b.name
  end)
  return entries
end

local function stat_file(path)
  local uv = vim.uv or vim.loop
  if not uv or not uv.fs_stat then
    return nil
  end
  local ok, st = pcall(uv.fs_stat, path)
  if ok and st then
    return st
  end
  return nil
end

local function read_text_file(path)
  local fd = io.open(path, "rb")
  if not fd then
    return nil
  end
  local content = fd:read("*a")
  fd:close()
  return content
end

local function parent_dir(path)
  local p = trim_trailing_slash(path)
  if p == "" or p == "/" or p:match("^%a:/$") then
    return nil
  end
  local parent = p:match("^(.*)/[^/]+$")
  if not parent or parent == "" then
    if p:sub(1, 1) == "/" then
      return "/"
    end
    return nil
  end
  if parent:match("^%a:$") then
    return parent .. "/"
  end
  return parent
end

--- Walk upward from `start_path` (file or directory) to find the nearest `*.csproj`.
--- Returns `(csproj_path, project_dir)` or `(nil, nil)`.
function M.find_project_file(start_path)
  local cur = start_path
  if type(cur) ~= "string" or cur == "" then
    cur = vim.fn.getcwd()
  end
  cur = trim_trailing_slash(cur)

  local st = stat_file(cur)
  if st and st.type == "file" then
    if cur:lower():sub(-7) == ".csproj" then
      return cur, parent_dir(cur)
    end
    cur = parent_dir(cur)
  end

  local seen = {}
  while cur and not seen[cur] do
    seen[cur] = true
    local csprojs = {}
    for _, entry in ipairs(scandir_entries(cur)) do
      if entry.type == "file" and entry.name:lower():sub(-7) == ".csproj" then
        table.insert(csprojs, join_path(cur, entry.name))
      end
    end
    if #csprojs > 0 then
      return csprojs[1], cur
    end
    cur = parent_dir(cur)
  end

  return nil, nil
end

--- Parse `<AssemblyName>` from a `.csproj` file, falling back to the `.csproj` file stem.
function M.read_assembly_name(csproj_path)
  if type(csproj_path) ~= "string" or csproj_path == "" then
    return nil
  end
  local content = read_text_file(csproj_path)
  if type(content) == "string" then
    local name = content:match("<AssemblyName>%s*([^<%s][^<]-)%s*</AssemblyName>")
    if name and name ~= "" then
      return vim.trim(name)
    end
  end
  local base = normalize_sep(csproj_path):match("([^/]+)$") or csproj_path
  return base:gsub("%.[Cc][Ss][Pp][Rr][Oo][Jj]$", "")
end

local function mtime_key(st)
  if not st or type(st.mtime) ~= "table" then
    return 0
  end
  return (tonumber(st.mtime.sec) or 0) * 1e9 + (tonumber(st.mtime.nsec) or 0)
end

local function tfm_sort_key(name)
  local major, minor = name:match("^net(%d+)%.(%d+)")
  if major then
    return tonumber(major) * 100 + (tonumber(minor) or 0)
  end
  return 0
end

--- Resolve the actual built target DLL for `start_path` (file, dir, or `.csproj`).
--- Inspects `<AssemblyName>` (or `.csproj` stem) and scans `bin/<Config>/net*/<name>.dll`
--- via `vim.uv.fs_scandir`, choosing the newest built DLL (highest TFM on tie).
--- Returns `dll_path` or `nil` if no built DLL is found.
function M.resolve_target_dll(start_path, opts)
  opts = opts or {}
  local csproj, proj_dir = M.find_project_file(start_path)
  if not csproj or not proj_dir then
    return nil
  end

  local assembly = M.read_assembly_name(csproj)
  if not assembly or assembly == "" then
    return nil
  end
  local target_filename = assembly .. ".dll"
  local configs = opts.configs or { "Debug", "Release" }

  for _, cfg in ipairs(configs) do
    local bin_cfg = join_path(proj_dir, "bin", cfg)
    local candidates = {}
    for _, entry in ipairs(scandir_entries(bin_cfg)) do
      if entry.type == "directory" then
        local dll_path = join_path(bin_cfg, entry.name, target_filename)
        local st = stat_file(dll_path)
        if st and st.type == "file" then
          table.insert(candidates, {
            path = dll_path,
            mtime = mtime_key(st),
            tfm = tfm_sort_key(entry.name),
            name = entry.name,
          })
        end
      end
    end

    if #candidates > 0 then
      table.sort(candidates, function(a, b)
        if a.mtime ~= b.mtime then
          return a.mtime > b.mtime
        end
        if a.tfm ~= b.tfm then
          return a.tfm > b.tfm
        end
        return a.name > b.name
      end)
      return candidates[1].path
    end
  end

  return nil
end

--- Split a simple CLI args string into argv tokens without involving a shell.
local function split_args_string(str)
  local tokens = {}
  if type(str) ~= "string" or str == "" then
    return tokens
  end
  local i = 1
  local len = #str
  while i <= len do
    while i <= len and str:sub(i, i):match("%s") do
      i = i + 1
    end
    if i > len then
      break
    end
    local buf = {}
    local quote = nil
    while i <= len do
      local ch = str:sub(i, i)
      if quote then
        if ch == quote then
          quote = nil
        else
          table.insert(buf, ch)
        end
      else
        if ch == '"' or ch == "'" then
          quote = ch
        elseif ch:match("%s") then
          break
        else
          table.insert(buf, ch)
        end
      end
      i = i + 1
    end
    if #buf > 0 then
      table.insert(tokens, table.concat(buf))
    end
  end
  return tokens
end

local function append_extra_args(argv, extra, opts)
  opts = opts or {}
  local list = {}
  if type(extra) == "table" then
    for _, v in ipairs(extra) do
      table.insert(list, tostring(v))
    end
  elseif type(extra) == "string" and extra ~= "" then
    list = split_args_string(extra)
  end

  for _, tok in ipairs(list) do
    -- Never treat stale `--no-build` output as a check of current edits.
    if opts.strip_no_build and tok:lower() == "--no-build" then
      -- intentionally dropped
    else
      table.insert(argv, tok)
    end
  end
end

--- Build an explicit argv array for `dotnet test` (never shell-concatenated, never `--no-build`).
--- Returns `(argv, nil)` or `(nil, err_reason)`.
function M.build_dotnet_test_argv(target_path, opts)
  opts = opts or {}
  local dotnet = opts.dotnet_cmd or M.resolve_dotnet(opts)
  if not dotnet then
    return nil, "dotnet_not_found"
  end

  local argv = { dotnet, "test" }
  if type(target_path) == "string" and target_path ~= "" then
    table.insert(argv, target_path)
  end

  if opts.verbosity ~= false then
    table.insert(argv, "--verbosity")
    table.insert(argv, tostring(opts.verbosity or "minimal"))
  end

  if type(opts.filter) == "string" and opts.filter ~= "" then
    table.insert(argv, "--filter")
    table.insert(argv, opts.filter)
  end

  append_extra_args(argv, opts.additional_args, { strip_no_build = true })
  return argv, nil
end

--- Build an explicit argv array for `easy-dotnet` terminal actions (`run`, `test`, `restore`, `build`).
--- Keeps `path` as a single argv element so paths with spaces are never split by a shell.
function M.build_dotnet_action_argv(action, path, args, opts)
  opts = opts or {}
  local dotnet = opts.dotnet_cmd or M.resolve_dotnet(opts) or "dotnet"
  local argv

  if action == "run" then
    argv = { dotnet, "run", "--project", tostring(path or "") }
  elseif action == "test" then
    argv = { dotnet, "test", tostring(path or "") }
  elseif action == "restore" then
    argv = { dotnet, "restore", tostring(path or "") }
  elseif action == "build" then
    argv = { dotnet, "build", tostring(path or "") }
  else
    return nil, "unknown_action:" .. tostring(action)
  end

  append_extra_args(argv, args, { strip_no_build = (action == "test") })
  return argv, nil
end

--- Decide whether `<leader>tr` should use the explicit argv-based `dotnet test` CLI fallback.
--- Uses CLI fallback when `neotest` is absent or when the target path contains spaces
--- (pinned neotest-dotnet `e27c67a8` concatenates a build command string).
function M.should_use_cli_fallback(target_path, opts)
  opts = opts or {}
  if opts.force_cli then
    return true, "forced"
  end
  local has_neotest = opts.has_neotest
  if has_neotest == nil then
    has_neotest = (package.loaded["neotest"] ~= nil)
  end
  if not has_neotest then
    return true, "neotest_unavailable"
  end
  if M.has_space(target_path) then
    return true, "spaced_path"
  end
  return false, nil
end

--- Run `dotnet test` asynchronously via `vim.system` with an explicit argv array.
--- Never uses `--no-build`, never concatenates a shell command string.
function M.run_test_cli(target_path, opts, on_done)
  if type(opts) == "function" then
    on_done = opts
    opts = {}
  end
  opts = opts or {}
  on_done = on_done or function() end

  local argv, err = M.build_dotnet_test_argv(target_path, opts)
  if not argv then
    local res = {
      ok = false,
      reason = err,
      code = -1,
      stdout = "",
      stderr = "",
      argv = nil,
    }
    on_done(res)
    return nil, err
  end

  local sys_opts = { text = true }
  if type(opts.cwd) == "string" and opts.cwd ~= "" then
    sys_opts.cwd = opts.cwd
  end

  local ok_sys, proc = pcall(vim.system, argv, sys_opts, function(out)
    local code = out and out.code or -1
    local stdout = (out and out.stdout) or ""
    local stderr = (out and out.stderr) or ""
    local res = {
      ok = (code == 0),
      reason = (code == 0) and nil or "test_failed",
      code = code,
      stdout = stdout,
      stderr = stderr,
      argv = argv,
    }
    if opts.sync_callback then
      on_done(res)
    else
      vim.schedule(function()
        on_done(res)
      end)
    end
  end)

  if not ok_sys then
    local res = {
      ok = false,
      reason = "spawn_failed",
      error = tostring(proc),
      code = -1,
      stdout = "",
      stderr = "",
      argv = argv,
    }
    on_done(res)
    return nil, "spawn_failed"
  end

  return proc, nil
end

--- Build the `dap.adapters.coreclr` table when `netcoredbg` exists; returns nil if missing.
function M.build_coreclr_adapter(opts)
  local cmd = M.resolve_netcoredbg(opts)
  if not cmd then
    return nil
  end
  return {
    type = "executable",
    command = cmd,
    args = { "--interpreter=vscode" },
  }
end

--- Build the `dap.configurations.cs` entry with consistent `coreclr` adapter name
--- and real target DLL resolution.
function M.build_dap_cs_configurations(opts)
  opts = opts or {}
  return {
    {
      type = M.DAP_ADAPTER_NAME,
      name = "launch - netcoredbg",
      request = "launch",
      program = function()
        local buf_path = vim.api.nvim_buf_get_name(0)
        local start = (buf_path ~= "") and buf_path or vim.fn.getcwd()
        local dll = M.resolve_target_dll(start, opts)
        if dll then
          return dll
        end
        local csproj, proj_dir = M.find_project_file(start)
        local default_dir = proj_dir and join_path(proj_dir, "bin", "Debug")
          or join_path(vim.fn.getcwd(), "bin", "Debug")
        return vim.fn.input("Path to dll (" .. (csproj and vim.fn.fnamemodify(csproj, ":t") or "project") .. "): ", default_dir .. "/", "file")
      end,
    },
  }
end

--- Extend LazyVim `test.core` neotest `opts` in place WITHOUT replacing its adapter
--- conversion or existing consumers, registering `coach.test_coach` at most once.
function M.extend_neotest_opts(opts, extra)
  extra = extra or {}
  opts = opts or {}
  opts.adapters = opts.adapters or {}

  local dotnet_defaults = {
    discovery_root = "project",
    dap = { adapter_name = M.DAP_ADAPTER_NAME },
    custom_attributes = vim.deepcopy(M.DEFAULT_CUSTOM_ATTRIBUTES),
    -- Pinned neotest-dotnet (e27c67a8) reads `dotnet_additional_args`, NOT `dotnet_test_args`.
    dotnet_additional_args = { "--verbosity", "minimal" },
  }

  -- Preserve LazyVim's keyed adapter table so test.core's `config` converts all adapters
  -- (including neotest-python, etc.) into the list neotest expects.
  local existing_dotnet = opts.adapters["neotest-dotnet"]
  if type(existing_dotnet) == "table" then
    -- Strip deprecated/ignored `dotnet_test_args` if present.
    existing_dotnet.dotnet_test_args = nil
    opts.adapters["neotest-dotnet"] = vim.tbl_deep_extend("force", dotnet_defaults, existing_dotnet)
    opts.adapters["neotest-dotnet"].dap = opts.adapters["neotest-dotnet"].dap or {}
    opts.adapters["neotest-dotnet"].dap.adapter_name = M.DAP_ADAPTER_NAME
  else
    opts.adapters["neotest-dotnet"] = dotnet_defaults
  end

  -- Preserve existing consumers (e.g., trouble, overseer) and register coach consumer ONCE.
  opts.consumers = opts.consumers or {}
  if opts.consumers.coach == nil then
    local consumer = extra.coach_consumer
    if consumer == nil then
      local ok_tc, test_coach = pcall(require, "coach.test_coach")
      if ok_tc and type(test_coach.consumer) == "function" then
        consumer = test_coach.consumer
      end
    end
    if type(consumer) == "function" then
      opts.consumers.coach = consumer
    end
  end

  return opts
end

local function close_coach_ui()
  local ui = package.loaded["coach.ui"]
  if type(ui) == "table" and type(ui.close_card) == "function" then
    pcall(ui.close_card)
  end
end

local function open_cli_output(res, target_path)
  if #vim.api.nvim_list_uis() == 0 then
    return
  end
  local lines = {
    string.format("dotnet test (CLI fallback) — exit %d", res.code or -1),
    "Target: " .. tostring(target_path or ""),
    "",
  }
  if type(res.stdout) == "string" and res.stdout ~= "" then
    vim.list_extend(lines, vim.split(res.stdout, "\n", { plain = true }))
  end
  if type(res.stderr) == "string" and res.stderr ~= "" then
    table.insert(lines, "")
    table.insert(lines, "--- stderr ---")
    vim.list_extend(lines, vim.split(res.stderr, "\n", { plain = true }))
  end
  vim.cmd("botright split")
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(0, buf)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "text"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
end

--- Run nearest test (`<leader>tr`): closes Coach UI first, uses argv CLI fallback
--- for spaced C# paths or when neotest is unavailable, otherwise delegates to neotest.
function M.run_nearest(opts)
  opts = opts or {}
  close_coach_ui()

  local file_path = opts.file_path or vim.api.nvim_buf_get_name(0)
  local csproj = nil
  if file_path ~= "" and file_path:lower():sub(-3) == ".cs" then
    csproj = M.find_project_file(file_path)
  end
  local target = csproj or file_path
  local ok_nt, neotest = pcall(require, "neotest")

  local use_cli, reason = M.should_use_cli_fallback(target, {
    has_neotest = ok_nt,
    force_cli = opts.force_cli,
  })
  if use_cli and (target ~= "" or not ok_nt) then
    return M.run_test_cli(target ~= "" and target or vim.fn.getcwd(), {
      filter = opts.filter,
      additional_args = opts.additional_args,
      dotnet_cmd = opts.dotnet_cmd,
      cwd = opts.cwd,
      sync_callback = opts.sync_callback,
    }, function(res)
      if opts.on_done then
        opts.on_done(res, reason)
      else
        open_cli_output(res, target)
      end
    end)
  end

  if ok_nt and type(neotest.run) == "table" and type(neotest.run.run) == "function" then
    return neotest.run.run()
  end

  vim.notify("Coach: neither neotest nor dotnet CLI is available to run tests.", vim.log.levels.WARN)
  return nil
end

--- Debug nearest test (`<leader>td`): closes Coach UI first, verifies `netcoredbg`
--- exists (leaving tests usable when missing), keeps `coreclr` consistent, and invokes DAP.
function M.debug_nearest(opts)
  opts = opts or {}
  close_coach_ui()

  local netcoredbg = M.resolve_netcoredbg(opts)
  if not netcoredbg then
    local msg = "Debugger (netcoredbg) not found — install netcoredbg or run <leader>tr to run tests without debugging."
    if opts.notify ~= false then
      vim.notify(msg, vim.log.levels.WARN, { title = "C# Debug" })
    end
    return false, "netcoredbg_not_found"
  end

  local ok_dap, dap = pcall(require, "dap")
  if ok_dap and type(dap) == "table" and type(dap.adapters) == "table" then
    dap.adapters[M.DAP_ADAPTER_NAME] = {
      type = "executable",
      command = netcoredbg,
      args = { "--interpreter=vscode" },
    }
  end

  local ok_nt, neotest = pcall(require, "neotest")
  if not ok_nt or type(neotest.run) ~= "table" or type(neotest.run.run) ~= "function" then
    local msg = "neotest is not available — cannot launch DAP test debug session."
    if opts.notify ~= false then
      vim.notify(msg, vim.log.levels.WARN, { title = "C# Debug" })
    end
    return false, "neotest_unavailable"
  end

  local file_path = opts.file_path or vim.api.nvim_buf_get_name(0)
  if M.has_space(file_path) and not opts.skip_prebuild then
    local csproj = M.find_project_file(file_path)
    if csproj then
      local argv, err = M.build_dotnet_action_argv("build", csproj, nil, opts)
      if argv and not err then
        vim.system(argv, { text = true }, function(out)
          vim.schedule(function()
            if out and out.code == 0 then
              neotest.run.run({ strategy = "dap" })
            else
              if opts.notify ~= false then
                vim.notify("dotnet build failed before debug launch.", vim.log.levels.ERROR, { title = "C# Debug" })
              end
            end
          end)
        end)
        return true, "building"
      end
    end
  end

  neotest.run.run({ strategy = "dap" })
  return true, nil
end

return M
