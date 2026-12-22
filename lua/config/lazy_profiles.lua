-- config/lazy_profiles.lua
-- Version-aware boot profile selection for Neovim >= 0.10.4.
-- Pure and dependency-free so both config/lazy.lua and tests/suites/profiles.lua
-- can inspect the exact selected plugin graph without side effects.

local M = {}

-- Documented minimum versions from STRATEGY-V4 §7 (HEAD pins in lazy-lock.json):
--   LazyVim (28db03f)          requires >= 0.11.2
--   easy-dotnet Roslyn (97871) returns early < 0.11
--   nvim-treesitter (d19def4)  documents >= 0.11
--   nvim-lspconfig (92ee7d4)   documents >= 0.11.3
M.FULL_MIN_VERSION = { major = 0, minor = 11, patch = 3 }
M.FLOOR_VERSION = { major = 0, minor = 10, patch = 4 }

M.COMPAT_UNAVAILABLE = {
  "LazyVim/LazyVim (requires Neovim >= 0.11.2)",
  "easy-dotnet.nvim Roslyn LSP (returns early below Neovim 0.11)",
  "nvim-treesitter main (documents Neovim 0.11+; pure-Lua coach fallback active)",
  "nvim-lspconfig (documents Neovim 0.11.3+)",
  "plenary.nvim-backed local specs (ai-tools, mentor-rag, csharp-smart-docs; unverified compat pins)",
  "neotest / neotest-dotnet / nvim-dap (not included in zero-dependency compat spec)",
  "nvim-lualine/lualine.nvim badge (optional; absent in compat profile)",
  "which-key.nvim / snacks.nvim / telescope.nvim (use :CoachKeys and native UI)",
}

M.FALLBACK_UNAVAILABLE = {
  "lazy.nvim plugin manager (disabled below Neovim 0.10.4 floor)",
  "LazyVim/LazyVim and all external plugin specs",
  "easy-dotnet.nvim Roslyn LSP / nvim-treesitter / nvim-lspconfig",
  "plenary.nvim-backed local specs (ai-tools, mentor-rag, csharp-smart-docs)",
  "neotest / neotest-dotnet / nvim-dap",
}

local function trim_trailing_slash(p)
  p = tostring(p or ""):gsub("\\", "/")
  if #p > 1 then
    p = p:gsub("/+$", "")
  end
  return p
end

local function join_path(a, b)
  if vim.fs and vim.fs.joinpath then
    return vim.fs.joinpath(a, b)
  end
  return trim_trailing_slash(a) .. "/" .. tostring(b or ""):gsub("^/+", "")
end

function M.normalize_version(v)
  if type(v) == "table" then
    return {
      major = tonumber(v.major) or 0,
      minor = tonumber(v.minor) or 0,
      patch = tonumber(v.patch) or 0,
    }
  end
  local cur = vim.version()
  return {
    major = tonumber(cur.major) or 0,
    minor = tonumber(cur.minor) or 0,
    patch = tonumber(cur.patch) or 0,
  }
end

function M.format_version(v)
  local nv = M.normalize_version(v)
  return string.format("%d.%d.%d", nv.major, nv.minor, nv.patch)
end

function M.version_gte(ver, min_ver)
  local a = M.normalize_version(ver)
  local b = M.normalize_version(min_ver)
  if a.major ~= b.major then
    return a.major > b.major
  end
  if a.minor ~= b.minor then
    return a.minor > b.minor
  end
  return a.patch >= b.patch
end

local function env_truthy(val)
  if val == nil then
    return false
  end
  local s = tostring(val):lower()
  return s == "1" or s == "true" or s == "yes" or s == "on"
end

function M.is_no_download(env, opts)
  if opts and opts.no_download ~= nil then
    return opts.no_download == true
  end
  env = env or vim.env
  return env_truthy(env.COACH_PLANE_MODE)
    or env_truthy(env.NVIM_NO_DOWNLOAD)
    or env_truthy(env.NVIM_OFFLINE)
end

local function path_exists(p)
  local uv = vim.uv or vim.loop
  if not uv or not uv.fs_stat then
    return false
  end
  local ok, stat = pcall(uv.fs_stat, p)
  return ok and stat ~= nil
end

--- Select the boot profile BEFORE importing any LazyVim or plugin specs.
---@param opts? table Injectable overrides for tests (version, data_dir, config_dir, env, no_download, lazy_present, is_headless, git_available, bootstrap_compat)
---@return table profile
function M.select(opts)
  opts = opts or {}
  local env = opts.env or vim.env
  local ver = M.normalize_version(opts.version)
  local ver_str = M.format_version(ver)
  local full_min_str = M.format_version(M.FULL_MIN_VERSION)
  local floor_str = M.format_version(M.FLOOR_VERSION)

  local data_dir = trim_trailing_slash(opts.data_dir or vim.fn.stdpath("data"))
  local config_dir = trim_trailing_slash(opts.config_dir or vim.fn.stdpath("config"))

  local no_download = M.is_no_download(env, opts)
  local is_headless
  if opts.is_headless ~= nil then
    is_headless = opts.is_headless == true
  else
    is_headless = #vim.api.nvim_list_uis() == 0
  end
  local git_available
  if opts.git_available ~= nil then
    git_available = opts.git_available == true
  else
    git_available = vim.fn.executable("git") == 1
  end

  local profile
  if M.version_gte(ver, M.FULL_MIN_VERSION) then
    local root = join_path(data_dir, "lazy")
    profile = {
      name = "full",
      reason = string.format("Neovim %s >= %s (full LazyVim profile supported)", ver_str, full_min_str),
      root = root,
      lazypath = join_path(root, "lazy.nvim"),
      lockfile = join_path(config_dir, "lazy-lock.json"),
      spec = {
        { "LazyVim/LazyVim", import = "lazyvim.plugins" },
        { import = "plugins" },
      },
      imports = { "lazyvim.plugins", "plugins" },
      excluded = {},
      unavailable = {},
      checker_enabled = not no_download,
      colorscheme = { "tokyonight", "habamax" },
      is_isolated = false,
      allow_bootstrap = (not no_download) and (not is_headless) and git_available,
    }
  elseif M.version_gte(ver, M.FLOOR_VERSION) then
    local root = join_path(data_dir, "lazy-compat")
    local bootstrap_compat = (opts.bootstrap_compat == true) or env_truthy(env.NVIM_BOOTSTRAP_LAZY)
    profile = {
      name = "compat",
      reason = string.format(
        "Neovim %s is below full-profile floor %s (using isolated compat profile; API floor %s)",
        ver_str,
        full_min_str,
        floor_str
      ),
      root = root,
      lazypath = join_path(root, "lazy.nvim"),
      lockfile = join_path(config_dir, "lazy-compat-lock.json"),
      spec = {
        { import = "plugins-compat" },
      },
      imports = { "plugins-compat" },
      excluded = { "LazyVim/LazyVim", "lazyvim.plugins", "plugins" },
      unavailable = vim.deepcopy(M.COMPAT_UNAVAILABLE),
      checker_enabled = false,
      colorscheme = { "habamax" },
      is_isolated = true,
      allow_bootstrap = bootstrap_compat and (not no_download) and (not is_headless) and git_available,
    }
  else
    local root = join_path(data_dir, "lazy-compat")
    profile = {
      name = "fallback",
      reason = string.format("Neovim %s is below API floor %s (native coach fallback only)", ver_str, floor_str),
      root = root,
      lazypath = join_path(root, "lazy.nvim"),
      lockfile = join_path(config_dir, "lazy-compat-lock.json"),
      spec = {},
      imports = {},
      excluded = { "LazyVim/LazyVim", "lazyvim.plugins", "plugins", "plugins-compat" },
      unavailable = vim.deepcopy(M.FALLBACK_UNAVAILABLE),
      checker_enabled = false,
      colorscheme = { "habamax" },
      is_isolated = true,
      allow_bootstrap = false,
    }
  end

  local lazy_present
  if opts.lazy_present ~= nil then
    lazy_present = opts.lazy_present == true
  else
    lazy_present = path_exists(profile.lazypath)
  end

  profile.neovim_version = ver_str
  profile.min_full_version = full_min_str
  profile.floor_version = floor_str
  profile.no_download = no_download
  profile.is_headless = is_headless
  profile.git_available = git_available
  profile.lazy_present = lazy_present
  profile.can_bootstrap = (not lazy_present) and (profile.allow_bootstrap == true)

  return profile
end

--- Build options table for require("lazy").setup(...) with isolated root/lockfile and offline guards.
function M.build_lazy_opts(profile)
  local install_opts = {
    colorscheme = vim.deepcopy(profile.colorscheme or { "habamax" }),
  }
  if profile.no_download or profile.name ~= "full" then
    install_opts.missing = false
  end

  return {
    root = profile.root,
    lockfile = profile.lockfile,
    spec = vim.deepcopy(profile.spec),
    defaults = {
      lazy = false,
      version = false,
    },
    install = install_opts,
    checker = {
      enabled = profile.checker_enabled == true,
      notify = false,
    },
    change_detection = {
      notify = false,
    },
    performance = {
      rtp = {
        disabled_plugins = {
          "gzip",
          "tarPlugin",
          "tohtml",
          "tutor",
          "zipPlugin",
        },
      },
    },
  }
end

--- Record selected profile metadata for :checkhealth coach and tests.
function M.record_state(profile, extra)
  local unavailable = vim.deepcopy(profile.unavailable or {})
  if extra and type(extra.unavailable_extra) == "table" then
    for _, item in ipairs(extra.unavailable_extra) do
      table.insert(unavailable, item)
    end
  end

  local state = {
    name = profile.name,
    mode = (extra and extra.mode) or "lazy",
    reason = profile.reason,
    neovim_version = profile.neovim_version,
    min_full_version = profile.min_full_version,
    floor_version = profile.floor_version,
    root = profile.root,
    lazypath = profile.lazypath,
    lockfile = profile.lockfile,
    imports = vim.deepcopy(profile.imports or {}),
    excluded = vim.deepcopy(profile.excluded or {}),
    unavailable = unavailable,
    no_download = profile.no_download == true,
    lazy_present = profile.lazy_present == true,
    is_isolated = profile.is_isolated == true,
    checker_enabled = profile.checker_enabled == true,
    bootstrap_error = extra and extra.bootstrap_error or nil,
  }
  vim.g.nvim_boot_profile = state
  return state
end

--- No-download local fallback when lazy.nvim is absent, disabled, or failed to load.
--- Loads options, keymaps, and registers coach core commands without any network access.
function M.load_fallback(profile, opts)
  opts = opts or {}
  local unavailable_extra = {}
  if not profile.lazy_present then
    table.insert(unavailable_extra, "lazy.nvim provider absent (no-download fallback active)")
  end
  if opts.bootstrap_error then
    table.insert(unavailable_extra, "lazy.nvim bootstrap failed: " .. tostring(opts.bootstrap_error))
  end

  pcall(require, "config.options")
  pcall(require, "config.keymaps")

  local ok_coach, coach = pcall(require, "coach")
  if ok_coach and type(coach.setup) == "function" then
    pcall(coach.setup)
  else
    table.insert(unavailable_extra, "coach core failed to load: " .. tostring(coach))
  end

  local state = M.record_state(profile, {
    mode = "no_download_fallback",
    bootstrap_error = opts.bootstrap_error,
    unavailable_extra = unavailable_extra,
  })

  if opts.notify ~= false then
    local detail = opts.bootstrap_error and (" (" .. tostring(opts.bootstrap_error) .. ")") or ""
    vim.notify(
      string.format("Boot profile '%s': no-download fallback active%s — coach commands loaded natively.", profile.name, detail),
      vim.log.levels.WARN
    )
  end

  return state
end

return M
