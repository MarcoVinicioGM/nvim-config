-- tests/suites/profiles.lua
-- P04 profiles suite: verifies version-based boot profile selection, isolated
-- root/lockfile, compatibility spec graph, no-download fallback, simulated
-- lazy.nvim VeryLazy registration, and offline :checkhealth coach reporting.

local M = {}

local function norm(p)
  p = tostring(p or ""):gsub("\\", "/")
  if #p > 1 then
    p = p:gsub("/+$", "")
  end
  return p
end

local function clear_commands()
  -- Commands registered during tests are harmless to keep, and coach.setup() is idempotent.
  -- When testing config/lazy.lua directly we inspect both command existence and boot state.
end

M.tests = {
  {
    name = "version_selection_matrix",
    fn = function(ctx)
      local A = ctx.assert
      local profiles = require("config.lazy_profiles")
      local data_dir = ctx.storage.dirs.data
      local config_dir = ctx.root

      local cases = {
        { ver = { major = 0, minor = 10, patch = 3 }, expected = "fallback", isolated = true, imports = {} },
        { ver = { major = 0, minor = 10, patch = 4 }, expected = "compat", isolated = true, imports = { "plugins-compat" } },
        { ver = { major = 0, minor = 11, patch = 0 }, expected = "compat", isolated = true, imports = { "plugins-compat" } },
        { ver = { major = 0, minor = 11, patch = 2 }, expected = "compat", isolated = true, imports = { "plugins-compat" } },
        { ver = { major = 0, minor = 11, patch = 3 }, expected = "full", isolated = false, imports = { "lazyvim.plugins", "plugins" } },
        { ver = { major = 0, minor = 12, patch = 6 }, expected = "full", isolated = false, imports = { "lazyvim.plugins", "plugins" } },
      }

      for _, c in ipairs(cases) do
        local p = profiles.select({
          version = c.ver,
          data_dir = data_dir,
          config_dir = config_dir,
          env = {},
          no_download = false,
          is_headless = false,
          git_available = true,
          lazy_present = false,
        })
        local label = string.format("%d.%d.%d", c.ver.major, c.ver.minor, c.ver.patch)
        A.eq(p.name, c.expected, "wrong profile selected for Neovim " .. label)
        A.eq(p.is_isolated, c.isolated, "wrong isolation flag for Neovim " .. label)
        A.eq(p.imports, c.imports, "wrong import list for Neovim " .. label)

        if c.expected == "compat" then
          A.falsy(vim.tbl_contains(p.imports, "lazyvim.plugins"), "compat must not import lazyvim.plugins")
          A.falsy(vim.tbl_contains(p.imports, "plugins"), "compat must not import full plugins")
          A.eq(p.checker_enabled, false, "compat must disable plugin update checker")
          A.eq(p.can_bootstrap, false, "compat must not auto-clone unpinned lazy.nvim by default")
        elseif c.expected == "full" then
          A.eq(p.checker_enabled, true, "full online profile should keep checker enabled")
          A.eq(p.can_bootstrap, true, "full interactive online profile may bootstrap when lazy is absent")
        else
          A.eq(p.can_bootstrap, false, "fallback below 0.10.4 must never bootstrap")
        end
      end
    end,
  },
  {
    name = "isolated_roots_and_lockfiles",
    fn = function(ctx)
      local A = ctx.assert
      local profiles = require("config.lazy_profiles")

      local full = profiles.select({
        version = { major = 0, minor = 12, patch = 6 },
        data_dir = ctx.storage.dirs.data,
        config_dir = ctx.root,
        lazy_present = false,
      })
      local compat = profiles.select({
        version = { major = 0, minor = 10, patch = 4 },
        data_dir = ctx.storage.dirs.data,
        config_dir = ctx.root,
        lazy_present = false,
      })

      A.neq(norm(compat.root), norm(full.root), "compat root must be isolated from full root")
      A.neq(norm(compat.lazypath), norm(full.lazypath), "compat lazypath must be isolated from full lazypath")
      A.neq(norm(compat.lockfile), norm(full.lockfile), "compat lockfile must not overwrite lazy-lock.json")
      A.match(norm(compat.root), "/lazy%-compat$", "compat root must end with /lazy-compat")
      A.match(norm(compat.lockfile), "/lazy%-compat%-lock%.json$", "compat lockfile must be lazy-compat-lock.json")
      A.match(norm(full.lockfile), "/lazy%-lock%.json$", "full lockfile must remain lazy-lock.json")

      -- Verify separate lockfile exists on disk and is valid JSON.
      local compat_lock_path = vim.fs.joinpath(ctx.root, "lazy-compat-lock.json")
      A.eq(vim.fn.filereadable(compat_lock_path), 1, "lazy-compat-lock.json must exist")
      local raw = table.concat(vim.fn.readfile(compat_lock_path), "\n")
      local ok_j, decoded = pcall(vim.json.decode, raw)
      A.truthy(ok_j and type(decoded) == "table", "lazy-compat-lock.json must be valid JSON object")
    end,
  },
  {
    name = "compat_spec_graph_and_coach_dir_convention",
    fn = function(ctx)
      local A = ctx.assert

      -- Reset cached specs so stdpath("config") is observed cleanly.
      package.loaded["plugins.coach"] = nil
      package.loaded["plugins-compat"] = nil

      local coach_specs = require("plugins.coach")
      A.truthy(type(coach_specs) == "table" and #coach_specs >= 1, "plugins.coach must return spec list")
      local primary = coach_specs[1]
      A.eq(primary.name, "coach", "plugins.coach primary spec must use distinct name 'coach'")
      A.eq(
        norm(primary.dir),
        norm(vim.fn.stdpath("config") .. "/lua"),
        "plugins.coach must match dir = stdpath('config') .. '/lua' convention"
      )
      A.eq(primary.event, "VeryLazy", "plugins.coach must register on VeryLazy")

      local compat_specs = require("plugins-compat")
      A.truthy(type(compat_specs) == "table" and #compat_specs == 1, "plugins-compat must expose only local coach spec")
      local cs = compat_specs[1]
      A.eq(cs.name, "coach", "plugins-compat must reuse local coach spec")
      A.eq(norm(cs.dir), norm(primary.dir), "plugins-compat must share primary coach dir")
      A.eq(cs[1], nil, "plugins-compat must contain no external GitHub repo specs")
      A.eq(cs.dependencies, nil, "plugins-compat zero-dep coach spec must declare no external dependencies")
    end,
  },
  {
    name = "lazy_opts_offline_and_isolation",
    fn = function(ctx)
      local A = ctx.assert
      local profiles = require("config.lazy_profiles")

      local compat = profiles.select({
        version = { major = 0, minor = 10, patch = 4 },
        data_dir = ctx.storage.dirs.data,
        config_dir = ctx.root,
        env = {},
        lazy_present = true,
      })
      local compat_opts = profiles.build_lazy_opts(compat)
      A.eq(norm(compat_opts.root), norm(compat.root), "lazy opts must isolate root")
      A.eq(norm(compat_opts.lockfile), norm(compat.lockfile), "lazy opts must isolate lockfile")
      A.eq(compat_opts.install.missing, false, "compat must disable missing-plugin auto-install")
      A.eq(compat_opts.checker.enabled, false, "compat must disable update checker")
      A.eq(compat_opts.spec, { { import = "plugins-compat" } }, "compat spec must only import plugins-compat")

      local full_offline = profiles.select({
        version = { major = 0, minor = 12, patch = 6 },
        data_dir = ctx.storage.dirs.data,
        config_dir = ctx.root,
        env = { COACH_PLANE_MODE = "1" },
        is_headless = false,
        git_available = true,
        lazy_present = false,
      })
      A.eq(full_offline.no_download, true, "COACH_PLANE_MODE=1 must enable no_download")
      A.eq(full_offline.can_bootstrap, false, "plane mode must forbid lazy.nvim bootstrap")
      local full_offline_opts = profiles.build_lazy_opts(full_offline)
      A.eq(full_offline_opts.install.missing, false, "plane mode must set install.missing = false")
      A.eq(full_offline_opts.checker.enabled, false, "plane mode must disable update checker")

      local full_nodl = profiles.select({
        version = { major = 0, minor = 12, patch = 6 },
        data_dir = ctx.storage.dirs.data,
        config_dir = ctx.root,
        env = { NVIM_NO_DOWNLOAD = "1" },
        is_headless = false,
        git_available = true,
        lazy_present = false,
      })
      A.eq(full_nodl.no_download, true, "NVIM_NO_DOWNLOAD=1 must enable no_download")
      A.eq(full_nodl.can_bootstrap, false, "NVIM_NO_DOWNLOAD=1 must forbid bootstrap")
    end,
  },
  {
    name = "no_download_fallback_registers_coach_without_network",
    fn = function(ctx)
      local A = ctx.assert
      ctx.http.reset()
      local prev_nodl = vim.env.NVIM_NO_DOWNLOAD
      local prev_boot = vim.g.nvim_boot_profile
      vim.env.NVIM_NO_DOWNLOAD = "1"
      vim.g.nvim_boot_profile = nil

      local ok, err = pcall(function()
        package.loaded["config.lazy"] = nil
        require("config.lazy")

        A.eq(#ctx.http.http_calls, 0, "no-download boot must perform zero network calls")
        A.eq(#ctx.http.system_calls, 0, "no-download boot must perform zero git/shell calls")
        A.eq(#ctx.http.bootstrap_attempts, 0, "no-download boot must not attempt lazy bootstrap")

        local state = vim.g.nvim_boot_profile
        A.truthy(type(state) == "table", "boot profile state must be recorded on vim.g.nvim_boot_profile")
        A.eq(state.name, "compat", "host 0.10.4 must select compat profile")
        A.eq(state.mode, "no_download_fallback", "absent lazy.nvim must run no_download_fallback")
        A.eq(state.is_isolated, true, "compat boot state must report isolated=true")
        A.match(norm(state.lockfile), "/lazy%-compat%-lock%.json$", "must record isolated compat lockfile")
        A.truthy(#state.unavailable >= 1, "must report unavailable integrations individually")

        A.eq(vim.fn.exists(":CoachCard"), 2, ":CoachCard must be registered after fallback boot")
        A.eq(vim.fn.exists(":CoachKeys"), 2, ":CoachKeys must be registered after fallback boot")
        clear_commands()
      end)

      vim.env.NVIM_NO_DOWNLOAD = prev_nodl
      vim.g.nvim_boot_profile = prev_boot
      package.loaded["config.lazy"] = nil
      if not ok then
        error(err, 0)
      end
    end,
  },
  {
    name = "simulated_lazy_verylazy_handoff",
    fn = function(ctx)
      local A = ctx.assert
      ctx.http.reset()

      -- Create a synthetic lazy.nvim dir so profiles.select observes lazy_present = true.
      local fake_lazypath = vim.fs.joinpath(ctx.storage.dirs.data, "lazy-compat", "lazy.nvim")
      vim.fn.mkdir(fake_lazypath, "p")

      local captured_opts = nil
      local orig_lazy_preload = package.preload["lazy"]
      local orig_boot = vim.g.nvim_boot_profile
      local orig_rtp = vim.o.runtimepath

      -- Synthetic lazy.nvim stub strictly scoped to this test case.
      package.preload["lazy"] = function()
        return {
          setup = function(opts)
            captured_opts = opts
            local spec = require("plugins-compat")[1]
            if spec.event == "VeryLazy" and type(spec.config) == "function" then
              vim.api.nvim_create_autocmd("User", {
                pattern = "VeryLazy",
                once = true,
                callback = function()
                  spec.config()
                end,
              })
            end
          end,
        }
      end
      package.loaded["lazy"] = nil
      package.loaded["config.lazy"] = nil
      package.loaded["plugins-compat"] = nil

      local ok, err = pcall(function()
        require("config.lazy")

        A.truthy(type(captured_opts) == "table", "config/lazy.lua must call lazy.setup(opts)")
        A.eq(norm(captured_opts.root), norm(vim.fs.joinpath(ctx.storage.dirs.data, "lazy-compat")), "lazy.setup root must be isolated")
        A.match(norm(captured_opts.lockfile), "/lazy%-compat%-lock%.json$", "lazy.setup lockfile must be compat lock")
        A.eq(captured_opts.spec, { { import = "plugins-compat" } }, "lazy.setup spec must import plugins-compat")
        A.eq(captured_opts.install.missing, false, "compat lazy.setup must disable missing installs")
        A.eq(captured_opts.checker.enabled, false, "compat lazy.setup must disable checker")

        -- Drive VeryLazy explicitly before asserting command registration (P04 contract).
        vim.api.nvim_exec_autocmds("User", { pattern = "VeryLazy", modeline = false })
        A.eq(vim.fn.exists(":CoachCard"), 2, ":CoachCard must exist after VeryLazy")
        A.eq(vim.fn.exists(":CoachKeys"), 2, ":CoachKeys must exist after VeryLazy")

        local state = vim.g.nvim_boot_profile
        A.eq(state.name, "compat", "recorded profile must be compat")
        A.eq(state.mode, "lazy", "recorded mode must be lazy when stub provider loaded")
        A.eq(#ctx.http.http_calls, 0, "simulated lazy boot must make zero network calls")
      end)

      package.preload["lazy"] = orig_lazy_preload
      package.loaded["lazy"] = nil
      package.loaded["config.lazy"] = nil
      package.loaded["plugins-compat"] = nil
      vim.g.nvim_boot_profile = orig_boot
      vim.o.runtimepath = orig_rtp
      vim.fn.delete(fake_lazypath, "rf")

      if not ok then
        error(err, 0)
      end
    end,
  },
  {
    name = "health_check_reports_boot_profile_offline",
    fn = function(ctx)
      local A = ctx.assert
      ctx.http.reset()

      local messages = {}
      local orig_health = vim.health
      local orig_boot = vim.g.nvim_boot_profile
      local orig_nodl = vim.env.NVIM_NO_DOWNLOAD

      local function rec(kind)
        return function(msg)
          table.insert(messages, { kind = kind, msg = tostring(msg) })
        end
      end

      vim.health = {
        start = rec("start"),
        ok = rec("ok"),
        warn = rec("warn"),
        error = rec("error"),
        info = rec("info"),
      }
      vim.env.NVIM_NO_DOWNLOAD = "1"
      local profiles = require("config.lazy_profiles")
      local p = profiles.select({
        version = { major = 0, minor = 10, patch = 4 },
        data_dir = ctx.storage.dirs.data,
        config_dir = ctx.root,
        env = { NVIM_NO_DOWNLOAD = "1" },
        lazy_present = false,
      })
      profiles.record_state(p, { mode = "no_download_fallback" })

      local ok, err = pcall(function()
        require("coach.health").check()
      end)

      vim.health = orig_health
      vim.g.nvim_boot_profile = orig_boot
      vim.env.NVIM_NO_DOWNLOAD = orig_nodl

      if not ok then
        error(err, 0)
      end

      A.eq(#ctx.http.http_calls, 0, ":checkhealth coach must not make HTTP calls in offline/no-download mode")
      A.eq(#ctx.http.system_calls, 0, ":checkhealth coach must not spawn curl in offline/no-download mode")

      local joined = {}
      for _, m in ipairs(messages) do
        table.insert(joined, m.kind .. ": " .. m.msg)
      end
      local text = table.concat(joined, "\n")
      A.match(text, "Boot profile: compat", "health must report compat boot profile")
      A.match(text, "lazy%-compat%-lock%.json", "health must report isolated lockfile")
      A.match(text, "lazy%.nvim provider: absent", "health must report absent lazy.nvim")
      A.match(text, "Unavailable in this profile:", "health must list unavailable integrations")
      A.match(text, "probe skipped", "health must report skipped live probes offline")
    end,
  },
}

return M
