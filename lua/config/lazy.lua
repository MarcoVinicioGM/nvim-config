-- config/lazy.lua
-- Version-aware bootstrap for lazy.nvim.
-- Selects the plugin profile BEFORE importing LazyVim or any incompatible specs.
-- Keeps plugin roots and lockfiles isolated on older hosts and provides a
-- no-download fallback whenever lazy.nvim is absent or offline.

local profiles = require("config.lazy_profiles")
local profile = profiles.select()

local bootstrap_error = nil

if not profile.lazy_present and profile.can_bootstrap then
  local lazyrepo = "https://github.com/folke/lazy.nvim.git"
  local out = vim.fn.system({ "git", "clone", "--filter=blob:none", "--branch=stable", lazyrepo, profile.lazypath })
  if vim.v.shell_error == 0 then
    profile.lazy_present = true
  else
    bootstrap_error = "git clone failed: " .. vim.trim(tostring(out or ""))
  end
end

if profile.name == "fallback" or not profile.lazy_present then
  profiles.load_fallback(profile, {
    bootstrap_error = bootstrap_error,
    notify = not profile.is_headless,
  })
  return
end

vim.opt.rtp:prepend(profile.lazypath)

local ok_lazy, lazy = pcall(require, "lazy")
if not ok_lazy or type(lazy) ~= "table" or type(lazy.setup) ~= "function" then
  profile.lazy_present = false
  profiles.load_fallback(profile, {
    bootstrap_error = "failed to require lazy.nvim: " .. tostring(lazy),
    notify = not profile.is_headless,
  })
  return
end

local lazy_opts = profiles.build_lazy_opts(profile)
profiles.record_state(profile, { mode = "lazy" })
lazy.setup(lazy_opts)
