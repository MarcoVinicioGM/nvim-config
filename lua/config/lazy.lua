-- config/lazy.lua
-- Version-aware bootstrap for lazy.nvim (v4 P04 + P17 plane mode enforcement).
-- Selects the plugin profile BEFORE importing LazyVim or any incompatible specs.
-- Keeps plugin roots and lockfiles isolated on older hosts and provides a
-- no-download fallback whenever lazy.nvim is absent, offline, or in plane mode.

local profiles = require("config.lazy_profiles")

local function detect_plane_mode()
  local ok_pol, policy = pcall(require, "coach.policy")
  if ok_pol and type(policy) == "table" and type(policy.is_plane_mode) == "function" then
    local ok_pm, val = pcall(policy.is_plane_mode)
    if ok_pm and val == true then
      return true
    end
  end
  return false
end

local plane_mode = detect_plane_mode()
local select_opts = nil
if plane_mode then
  select_opts = { no_download = true }
end

local profile = profiles.select(select_opts)
if plane_mode then
  profile.no_download = true
  profile.checker_enabled = false
  profile.allow_bootstrap = false
  profile.can_bootstrap = false
  profile.plane_mode = true
end

local bootstrap_error = nil

if not profile.lazy_present and profile.can_bootstrap and not profile.no_download then
  local lazyrepo = "https://github.com/folke/lazy.nvim.git"
  local out = vim.fn.system({ "git", "clone", "--filter=blob:none", "--branch=stable", lazyrepo, profile.lazypath })
  if vim.v.shell_error == 0 then
    profile.lazy_present = true
  else
    bootstrap_error = "git clone failed: " .. vim.trim(tostring(out or ""))
  end
end

if profile.name == "fallback" or not profile.lazy_present then
  local state = profiles.load_fallback(profile, {
    bootstrap_error = bootstrap_error,
    notify = not profile.is_headless,
  })
  if type(state) == "table" then
    state.plane_mode = plane_mode or (profile.no_download == true)
    vim.g.nvim_boot_profile = state -- vim.g holds a copy; republish with plane_mode
  end
  return
end

vim.opt.rtp:prepend(profile.lazypath)

local ok_lazy, lazy = pcall(require, "lazy")
if not ok_lazy or type(lazy) ~= "table" or type(lazy.setup) ~= "function" then
  profile.lazy_present = false
  local state = profiles.load_fallback(profile, {
    bootstrap_error = "failed to require lazy.nvim: " .. tostring(lazy),
    notify = not profile.is_headless,
  })
  if type(state) == "table" then
    state.plane_mode = plane_mode or (profile.no_download == true)
    vim.g.nvim_boot_profile = state -- vim.g holds a copy; republish with plane_mode
  end
  return
end

local lazy_opts = profiles.build_lazy_opts(profile)
if plane_mode or profile.no_download then
  -- Hard guarantee: zero update checks and zero missing-plugin downloads offline/plane mode.
  lazy_opts.checker = lazy_opts.checker or {}
  lazy_opts.checker.enabled = false
  lazy_opts.checker.notify = false
  lazy_opts.install = lazy_opts.install or {}
  lazy_opts.install.missing = false
end

local state = profiles.record_state(profile, { mode = "lazy" })
if type(state) == "table" then
  state.plane_mode = plane_mode or (profile.no_download == true)
  vim.g.nvim_boot_profile = state -- vim.g holds a copy; republish with plane_mode
end
lazy.setup(lazy_opts)