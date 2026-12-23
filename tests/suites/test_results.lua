-- tests/suites/test_results.lua
-- P09 test_results suite: verifies LazyVim test.core extension (preserving adapter conversion
-- and consumers), single coach.test_coach registration, leaf-only C# result filtering (mixed
-- adapters, duplicate parents, same-named tests, partial updates, pass reset), removal of
-- automatic coach test notices, executable/target DLL resolution, consistent `coreclr`,
-- missing-debugger usability, and spaced-path argv CLI fallback (plus honest PEND when live
-- dotnet SDK / netcoredbg / neotest / nvim-dap are absent).

local M = {}

local function write_file(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local fd = assert(io.open(path, "wb"))
  fd:write(content)
  fd:close()
end

local function read_file(path)
  local fd = io.open(path, "rb")
  if not fd then
    return nil
  end
  local data = fd:read("*a")
  fd:close()
  return data
end

local function copy_dir_files(src_dir, dst_dir)
  vim.fn.mkdir(dst_dir, "p")
  local handle = vim.uv.fs_scandir(src_dir)
  if not handle then
    return
  end
  while true do
    local name, typ = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    local src = vim.fs.joinpath(src_dir, name)
    local dst = vim.fs.joinpath(dst_dir, name)
    if typ == "file" then
      local data = read_file(src)
      if data then
        write_file(dst, data)
      end
    end
  end
end

local function reset_test_coach(ctx, tag)
  local tc = require("coach.test_coach")
  local ledger = require("coach.ledger")
  local policy = require("coach.policy")
  local ladder = require("coach.ladder")

  tc.reset_state_for_tests()
  policy.reset()
  ladder.reset_state_for_tests()
  ctx.http.reset()

  local data_dir = vim.fs.joinpath(ctx.storage.dirs.data, "coach")
  vim.fn.mkdir(data_dir, "p")
  local events_path = vim.fs.joinpath(data_dir, "events_tr_" .. tag .. ".jsonl")
  ledger.set_path(events_path)
  return tc, ledger, events_path
end

local function find_spec(specs, name_substring)
  for _, spec in ipairs(specs) do
    if type(spec) == "table" and type(spec[1]) == "string" and spec[1]:find(name_substring, 1, true) then
      return spec
    end
  end
  return nil
end

M.tests = {
  {
    name = "mixed adapters ignore non-C# languages and accept dotnet/C#",
    fn = function(ctx)
      local tc = reset_test_coach(ctx, "mixed")
      local root = "/tmp/proj alpha"

      -- Non-C# adapters MUST be ignored completely.
      for _, adapter in ipairs({ "neotest-python", "neotest-jest", "pytest", "neotest-go", "neotest-rust", "plenary" }) do
        local out = tc.handle_results(adapter, {
          ["/tmp/proj alpha/test_main.py::test_fails"] = {
            status = "failed",
            short = "AssertionError: Expected: 5",
          },
        }, false, { project_root = root })
        ctx.assert.eq(#out, 0, "adapter " .. adapter .. " should be ignored")
        ctx.assert.eq(tc.get_streak(root, adapter, "/tmp/proj alpha/test_main.py::test_fails"), 0)
      end

      -- Omitted adapter_id with mixed .py and .cs entries processes ONLY the .cs entry.
      local mixed = tc.handle_results(nil, {
        ["/tmp/proj alpha/test_foo.py::test_bar"] = {
          status = "failed",
          short = "NullReferenceException: canary",
        },
        ["/tmp/proj alpha/OrderTests.cs::OrderTests::Total_Matches"] = {
          status = "failed",
          short = "NullReferenceException: Object reference not set",
        },
      }, false, { project_root = root })
      ctx.assert.eq(#mixed, 1, "only C# entry should produce a candidate")
      ctx.assert.eq(mixed[1].rule_id, "TEST_NRE")
      ctx.assert.eq(tc.get_streak(root, nil, "/tmp/proj alpha/test_foo.py::test_bar"), 0)
      ctx.assert.eq(tc.get_streak(root, nil, "/tmp/proj alpha/OrderTests.cs::OrderTests::Total_Matches"), 1)

      -- Sub-scoped neotest-dotnet adapter id (neotest-dotnet:/path) MUST be accepted.
      local dotnet_out = tc.handle_results("neotest-dotnet:/tmp/proj alpha", {
        ["/tmp/proj alpha/BatchTests.cs::BatchTests::Runs"] = {
          status = "failed",
          short = "IndexOutOfRangeException: index 3",
        },
      }, false, { project_root = root })
      ctx.assert.eq(#dotnet_out, 1, "neotest-dotnet:<root> adapter must be accepted")
      ctx.assert.eq(dotnet_out[1].rule_id, "TEST_INDEX_BOUNDS")
    end,
  },

  {
    name = "duplicate parents and container nodes are ignored (leaf-only)",
    fn = function(ctx)
      local tc = reset_test_coach(ctx, "parents")
      local root = "/tmp/shipment lab"
      local file_id = "/tmp/shipment lab/ShipmentTests.cs"
      local ns_id = file_id .. "::ShipmentLab"
      local cls_id = ns_id .. ".ShipmentTests"
      local theory_id = cls_id .. ".AdjustCount"
      local leaf_a = theory_id .. "(input: 4)"
      local leaf_b = theory_id .. "(input: 5)"

      local out = tc.handle_results("neotest-dotnet", {
        ["/tmp/shipment lab/"] = { status = "failed", short = "dir failed" },
        [file_id] = { status = "failed", short = "file failed", type = "file" },
        [ns_id] = { status = "failed", short = "NullReferenceException in ns", type = "namespace" },
        [cls_id] = { status = "failed", short = "class failed", children = { theory_id } },
        [theory_id] = { status = "failed", short = "theory container failed" },
        [leaf_a] = { status = "failed", short = "Assert.Equal() Expected: 5, Actual: 4" },
        [leaf_b] = { status = "passed" },
      }, false, { project_root = root })

      ctx.assert.eq(#out, 1, "only leaf failure should produce a candidate")
      ctx.assert.eq(out[1].rule_id, "TEST_ASSERT")
      ctx.assert.eq(tc.get_streak(root, "neotest-dotnet", "/tmp/shipment lab/"), 0)
      ctx.assert.eq(tc.get_streak(root, "neotest-dotnet", file_id), 0)
      ctx.assert.eq(tc.get_streak(root, "neotest-dotnet", ns_id), 0)
      ctx.assert.eq(tc.get_streak(root, "neotest-dotnet", cls_id), 0)
      ctx.assert.eq(tc.get_streak(root, "neotest-dotnet", theory_id), 0)
      ctx.assert.eq(tc.get_streak(root, "neotest-dotnet", leaf_a), 1)
      ctx.assert.eq(tc.get_streak(root, "neotest-dotnet", leaf_b), 0)

      -- List-shaped duplicate entries for the exact same leaf count once per run.
      local dup_out = tc.handle_results("neotest-dotnet", {
        { id = leaf_a, status = "failed", short = "Assert.Equal() Expected: 5, Actual: 4" },
        { id = leaf_a, status = "failed", short = "Assert.Equal() Expected: 5, Actual: 4" },
      }, false, { project_root = root })
      ctx.assert.eq(#dup_out, 1)
      ctx.assert.eq(tc.get_streak(root, "neotest-dotnet", leaf_a), 2, "duplicate leaf in one run must increment streak once")

      -- Explicit position metadata marks container node even without child keys in the batch.
      local pos_out = tc.handle_results("neotest-dotnet", {
        ["/tmp/shipment lab/Other.cs::OtherTests"] = {
          status = "failed",
          short = "NullReferenceException: container",
        },
      }, false, {
        project_root = root,
        positions = {
          ["/tmp/shipment lab/Other.cs::OtherTests"] = { type = "namespace" },
        },
      })
      ctx.assert.eq(#pos_out, 0, "position-typed namespace must be ignored")
    end,
  },

  {
    name = "same-named tests are isolated by project, adapter, and full local identity",
    fn = function(ctx)
      local tc = reset_test_coach(ctx, "samenamed")
      local id_a1 = "/repo/A/OrderTests.cs::OrderTests::AppliesAdjustment"
      local id_a2 = "/repo/A/BatchTests.cs::BatchTests::AppliesAdjustment"
      local id_b1 = "/repo/B/OrderTests.cs::OrderTests::AppliesAdjustment"

      tc.handle_results("neotest-dotnet:/repo/A", {
        [id_a1] = { status = "failed", short = "Assert.Equal() Expected: 5" },
        [id_a2] = { status = "failed", short = "Assert.Equal() Expected: 5" },
      }, false, { project_root = "/repo/A" })

      tc.handle_results("neotest-dotnet:/repo/B", {
        [id_b1] = { status = "failed", short = "Assert.Equal() Expected: 5" },
      }, false, { project_root = "/repo/B" })

      ctx.assert.eq(tc.get_streak("/repo/A", "neotest-dotnet:/repo/A", id_a1), 1)
      ctx.assert.eq(tc.get_streak("/repo/A", "neotest-dotnet:/repo/A", id_a2), 1)
      ctx.assert.eq(tc.get_streak("/repo/B", "neotest-dotnet:/repo/B", id_b1), 1)

      -- Fail id_a1 a second time; siblings stay at 1.
      tc.handle_results("neotest-dotnet:/repo/A", {
        [id_a1] = { status = "failed", short = "Assert.Equal() Expected: 5" },
      }, false, { project_root = "/repo/A" })
      ctx.assert.eq(tc.get_streak("/repo/A", "neotest-dotnet:/repo/A", id_a1), 2)
      ctx.assert.eq(tc.get_streak("/repo/A", "neotest-dotnet:/repo/A", id_a2), 1)
      ctx.assert.eq(tc.get_streak("/repo/B", "neotest-dotnet:/repo/B", id_b1), 1)

      -- Same test id under a different dotnet adapter keeps its own streak.
      tc.handle_results("neotest-dotnet:alt", {
        [id_a1] = { status = "failed", short = "Assert.Equal() Expected: 5" },
      }, false, { project_root = "/repo/A" })
      ctx.assert.eq(tc.get_streak("/repo/A", "neotest-dotnet:alt", id_a1), 1)
      ctx.assert.eq(tc.get_streak("/repo/A", "neotest-dotnet:/repo/A", id_a1), 2)

      -- Passing id_a1 in project A resets ONLY that exact scoped leaf.
      tc.handle_results("neotest-dotnet:/repo/A", {
        [id_a1] = { status = "passed" },
      }, false, { project_root = "/repo/A" })
      ctx.assert.eq(tc.get_streak("/repo/A", "neotest-dotnet:/repo/A", id_a1), 0)
      ctx.assert.eq(tc.get_streak("/repo/A", "neotest-dotnet:alt", id_a1), 1)
      ctx.assert.eq(tc.get_streak("/repo/A", "neotest-dotnet:/repo/A", id_a2), 1)
      ctx.assert.eq(tc.get_streak("/repo/B", "neotest-dotnet:/repo/B", id_b1), 1)
    end,
  },

  {
    name = "partial updates are completely ignored",
    fn = function(ctx)
      local tc, _, events_path = reset_test_coach(ctx, "partial")
      local root = "/repo/partial"
      local test_id = "/repo/partial/CalcTests.cs::CalcTests::Sum"

      local out = tc.handle_results("neotest-dotnet", {
        [test_id] = { status = "failed", short = "NullReferenceException: boom" },
      }, true, { project_root = root })

      ctx.assert.eq(#out, 0)
      ctx.assert.eq(tc.get_streak(root, "neotest-dotnet", test_id), 0)
      ctx.assert.falsy(tc.get_available(), "partial update must not make a question available")
      ctx.assert.falsy(read_file(events_path), "partial update must not write ledger")

      -- Partial pass must NOT reset an active failure streak either.
      tc.handle_results("neotest-dotnet", {
        [test_id] = { status = "failed", short = "NullReferenceException: boom" },
      }, false, { project_root = root })
      ctx.assert.eq(tc.get_streak(root, "neotest-dotnet", test_id), 1)

      tc.handle_results("neotest-dotnet", {
        [test_id] = { status = "passed" },
      }, true, { project_root = root })
      ctx.assert.eq(tc.get_streak(root, "neotest-dotnet", test_id), 1, "partial pass must not reset streak")
      ctx.assert.truthy(tc.get_available(), "partial pass must not clear available question")
    end,
  },

  {
    name = "pass reset clears streak and available question; 1st unknown quiet, 2nd or recognized available",
    fn = function(ctx)
      local tc = reset_test_coach(ctx, "reset")
      local root = "/repo/reset"
      local test_u = "/repo/reset/Tests.cs::Tests::Mystery"
      local test_r = "/repo/reset/Tests.cs::Tests::Bounds"

      -- 1st failure with Unknown error: increments streak to 1, NO question available yet.
      local out1 = tc.handle_results("neotest-dotnet", {
        [test_u] = { status = "failed", short = "process exited unexpectedly" },
      }, false, { project_root = root })
      ctx.assert.eq(tc.get_streak(root, "neotest-dotnet", test_u), 1)
      ctx.assert.eq(#out1, 0, "1st unknown failure must not surface a question")

      -- 2nd failure with Unknown error: makes ONE question available (still level_recorded = 0).
      local out2 = tc.handle_results("neotest-dotnet", {
        [test_u] = { status = "failed", short = "process exited unexpectedly" },
      }, false, { project_root = root })
      ctx.assert.eq(tc.get_streak(root, "neotest-dotnet", test_u), 2)
      ctx.assert.eq(#out2, 1, "2nd unknown failure should make a question available")
      ctx.assert.eq(out2[1].level_recorded, 0, "must not auto-record L1")
      ctx.assert.truthy(tc.get_available(out2[1].scope_key))

      -- Passing test_u resets streak AND clears available question.
      tc.handle_results("neotest-dotnet", {
        [test_u] = { status = "passed" },
      }, false, { project_root = root })
      ctx.assert.eq(tc.get_streak(root, "neotest-dotnet", test_u), 0)
      ctx.assert.falsy(tc.get_available(out2[1].scope_key))

      -- Multiple simultaneous recognized failures emit at most ONE candidate per final run.
      local multi = tc.handle_results("neotest-dotnet", {
        [test_u] = { status = "failed", short = "ObjectDisposedException: closed" },
        [test_r] = { status = "failed", short = "IndexOutOfRangeException: 5" },
      }, false, { project_root = root })
      ctx.assert.eq(#multi, 1, "at most one candidate per final run")
    end,
  },

  {
    name = "zero automatic toasts, zero automatic L1 writes, zero DAP launches; explicit open records metadata-only L1",
    fn = function(ctx)
      local tc, ledger, events_path = reset_test_coach(ctx, "quiet")
      local notifications = {}
      local orig_notify = vim.notify
      vim.notify = function(msg, level, opts)
        table.insert(notifications, { msg = msg, level = level, opts = opts })
      end

      local dap_called = false
      local orig_dap_preload = package.preload["dap"]
      local orig_dap_loaded = package.loaded["dap"]
      package.loaded["dap"] = {
        run = function() dap_called = true end,
        continue = function() dap_called = true end,
      }

      local ok, err = pcall(function()
        local root = "/repo/secret client path"
        local canary = "CANARY_TEST_SECRET_TOKEN_987"
        local test_id = root .. "/SecretTests.cs::SecretTests::" .. canary

        local out = tc.handle_results("neotest-dotnet", {
          [test_id] = { status = "failed", short = "NullReferenceException: " .. canary },
        }, false, { project_root = root })

        ctx.assert.eq(#out, 1)
        ctx.assert.eq(#notifications, 0, "automatic coach test notices must be removed")
        ctx.assert.falsy(dap_called, "test failure must never launch DAP")
        ctx.assert.falsy(read_file(events_path), "failure alone must not record L1 before explicit open")

        -- Explicit open records L1 ONCE, metadata-only.
        local opened, open_err = tc.open_available(out[1].scope_key, { mode = "study" })
        ctx.assert.falsy(open_err)
        ctx.assert.eq(opened.level, 1)
        ctx.assert.eq(opened.rule_id, "TEST_NRE")

        -- Repeated open does not emit a duplicate L1 record.
        tc.open_available(out[1].scope_key, { mode = "study" })

        vim.uv.run("nowait")
        ctx.wait_until(function()
          local d = read_file(events_path)
          return d ~= nil and d ~= ""
        end, 300)

        local raw = read_file(events_path) or ""
        ctx.assert.truthy(raw ~= "", "explicit open should record metadata-only L1 event")
        ctx.assert.falsy(raw:find(canary, 1, true), "canary test name/error must never enter ledger")
        ctx.assert.falsy(raw:find(root, 1, true), "project path must never enter ledger")

        local rows = ledger.read_events()
        ctx.assert.eq(#rows, 1, "expected exactly 1 L1 ledger record")
        ctx.assert.eq(rows[1].event_type, "test_failure")
        ctx.assert.eq(rows[1].level, 1)
        ctx.assert.eq(rows[1].max_level_viewed, 1)
        ctx.assert.eq(rows[1].rule_id, "TEST_FAILURE", "ledger event uses policy-allowlisted TEST_FAILURE rule_id")
      end)

      vim.notify = orig_notify
      package.preload["dap"] = orig_dap_preload
      package.loaded["dap"] = orig_dap_loaded
      if not ok then
        error(err, 0)
      end
    end,
  },

  {
    name = "plugins/csharp.lua preserves LazyVim test.core extra, coreclr consistency, and registers coach once",
    fn = function(ctx)
      local tc = reset_test_coach(ctx, "reg")
      local runner = require("coach.dotnet_runner")

      local specs = dofile(vim.fs.joinpath(ctx.root, "lua", "plugins", "csharp.lua"))
      local nt_spec = find_spec(specs, "nvim-neotest/neotest")
      ctx.assert.truthy(nt_spec, "neotest spec must exist")
      ctx.assert.falsy(nt_spec.config, "neotest spec must NOT override LazyVim test.core config function")
      ctx.assert.eq(type(nt_spec.opts), "function", "neotest spec must extend via opts function")
      ctx.assert.eq(type(nt_spec.keys), "table", "neotest spec must declare keymaps via keys table")

      -- Simulate LazyVim test.core opts with existing python adapter + consumers.
      local py_adapter = { python = "python3" }
      local trouble_consumer = function() return {} end
      local overseer_consumer = function() return {} end
      local simulated_opts = {
        adapters = {
          ["neotest-python"] = py_adapter,
          ["neotest-dotnet"] = {
            dotnet_test_args = { "--legacy-ignored" },
          },
        },
        consumers = {
          trouble = trouble_consumer,
          overseer = overseer_consumer,
        },
      }

      -- Run opts twice to verify idempotency and single registration.
      local opts1 = nt_spec.opts(nil, simulated_opts)
      local opts2 = nt_spec.opts(nil, opts1)

      ctx.assert.eq(opts2.adapters["neotest-python"], py_adapter, "existing neotest-python adapter must be preserved")
      ctx.assert.eq(opts2.consumers.trouble, trouble_consumer, "existing trouble consumer must be preserved")
      ctx.assert.eq(opts2.consumers.overseer, overseer_consumer, "existing overseer consumer must be preserved")
      ctx.assert.eq(opts2.consumers.coach, tc.consumer, "coach consumer must be registered")

      local dotnet_cfg = opts2.adapters["neotest-dotnet"]
      ctx.assert.truthy(dotnet_cfg, "neotest-dotnet adapter config must exist")
      ctx.assert.falsy(dotnet_cfg.dotnet_test_args, "deprecated dotnet_test_args must not be present")
      ctx.assert.eq(dotnet_cfg.dotnet_additional_args, { "--verbosity", "minimal" }, "pinned neotest-dotnet reads dotnet_additional_args")
      ctx.assert.eq(dotnet_cfg.dap.adapter_name, "coreclr", "neotest-dotnet dap.adapter_name must be coreclr")

      -- Consumer registration is idempotent per client.
      local mock_client = { listeners = {} }
      tc.consumer(mock_client)
      tc.consumer(mock_client)
      ctx.assert.eq(tc.get_register_count(), 1, "consumer must attach only once per client")

      -- coach/init.lua must not contain a duplicate test_coach.attach() registration.
      local init_src = read_file(vim.fs.joinpath(ctx.root, "lua", "coach", "init.lua")) or ""
      ctx.assert.falsy(init_src:find("test_coach%.attach", 1, false), "coach/init.lua must not double-register test_coach")

      -- soft attach() must not overwrite an existing consumer.
      local orig_nt = package.loaded["neotest"]
      local existing = function() return {} end
      package.loaded["neotest"] = { consumers = { coach = existing } }
      tc.reset_state_for_tests()
      local attached = tc.attach()
      ctx.assert.truthy(attached)
      ctx.assert.eq(package.loaded["neotest"].consumers.coach, existing, "attach() must not overwrite existing consumer")
      package.loaded["neotest"] = orig_nt

      -- easy-dotnet spec uses noBuild = false and auto_register_dap = false.
      local ed_spec_src = read_file(vim.fs.joinpath(ctx.root, "lua", "plugins", "csharp.lua")) or ""
      ctx.assert.truthy(ed_spec_src:find("noBuild = false", 1, true), "easy-dotnet must not use stale noBuild = true")
      ctx.assert.truthy(ed_spec_src:find("auto_register_dap = false", 1, true), "easy-dotnet must not clobber coreclr adapter")
      ctx.assert.truthy(ed_spec_src:find("build_dotnet_action_argv", 1, true), "easy-dotnet terminal must use argv")
      ctx.assert.eq(runner.DAP_ADAPTER_NAME, "coreclr")
    end,
  },

  {
    name = "executable and target DLL resolution handle spaced paths and missing netcoredbg",
    fn = function(ctx)
      local runner = require("coach.dotnet_runner")
      local fake_data = vim.fs.joinpath(ctx.storage.dirs.root, "fake data")

      -- Missing netcoredbg returns nil (NEVER fabricates a nonexistent Mason path).
      local missing = runner.resolve_netcoredbg({
        data_dir = fake_data,
        exepath = function() return "" end,
        executable = function() return false end,
      })
      ctx.assert.eq(missing, nil, "missing netcoredbg must return nil")
      ctx.assert.eq(runner.build_coreclr_adapter({
        data_dir = fake_data,
        exepath = function() return "" end,
        executable = function() return false end,
      }), nil, "missing netcoredbg must not build a broken coreclr adapter")

      -- Verified Mason package binary resolves when PATH is empty.
      local mason_bin = vim.fs.joinpath(fake_data, "mason", "bin", "netcoredbg")
      local found_mason = runner.resolve_netcoredbg({
        data_dir = fake_data,
        is_windows = false,
        exepath = function() return "" end,
        executable = function(p) return p == mason_bin end,
      })
      ctx.assert.eq(found_mason, mason_bin)

      local adapter = runner.build_coreclr_adapter({
        data_dir = fake_data,
        is_windows = false,
        exepath = function() return "" end,
        executable = function(p) return p == mason_bin end,
      })
      ctx.assert.eq(adapter.type, "executable")
      ctx.assert.eq(adapter.command, mason_bin)
      ctx.assert.eq(adapter.args, { "--interpreter=vscode" })

      -- Target DLL resolution honors <AssemblyName> inside a spaced directory and picks newest TFM/mtime.
      local proj_dir = vim.fs.joinpath(ctx.storage.dirs.root, "spaced workspace", "Order Lab")
      local csproj = vim.fs.joinpath(proj_dir, "Order.csproj")
      write_file(csproj, [[<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFrameworks>net8.0;net9.0</TargetFrameworks>
    <AssemblyName>CustomOrderApp</AssemblyName>
  </PropertyGroup>
</Project>
]])
      local dll8 = vim.fs.joinpath(proj_dir, "bin", "Debug", "net8.0", "CustomOrderApp.dll")
      local dll9 = vim.fs.joinpath(proj_dir, "bin", "Debug", "net9.0", "CustomOrderApp.dll")
      write_file(dll8, "fake-dll-8")
      write_file(dll9, "fake-dll-9")
      -- Ensure deterministic mtimes (dll9 newer than dll8).
      vim.uv.fs_utime(dll8, 1700000000, 1700000000)
      vim.uv.fs_utime(dll9, 1700000100, 1700000100)

      local cs_file = vim.fs.joinpath(proj_dir, "Sub Folder", "OrderTests.cs")
      write_file(cs_file, "class OrderTests {}")

      local resolved_dll = runner.resolve_target_dll(cs_file)
      ctx.assert.eq(resolved_dll, dll9, "must resolve <AssemblyName>.dll with newest mtime in spaced path")
    end,
  },

  {
    name = "missing debugger leaves tests usable and debug_nearest fails cleanly",
    fn = function(ctx)
      local runner = require("coach.dotnet_runner")
      local warnings = {}
      local orig_notify = vim.notify
      vim.notify = function(msg, level)
        table.insert(warnings, { msg = msg, level = level })
      end

      local calls = {}
      ctx.http.mock_system(function(call, on_exit)
        table.insert(calls, call)
        if on_exit then
          on_exit({ code = 0, stdout = "Passed!", stderr = "" })
        end
        return { pid = 1 }
      end)

      local ok, err = pcall(function()
        -- Debug fails cleanly with netcoredbg_not_found.
        local dbg_ok, dbg_reason = runner.debug_nearest({
          data_dir = vim.fs.joinpath(ctx.storage.dirs.root, "no-mason"),
          exepath = function() return "" end,
          executable = function() return false end,
        })
        ctx.assert.falsy(dbg_ok)
        ctx.assert.eq(dbg_reason, "netcoredbg_not_found")
        ctx.assert.eq(#warnings, 1, "user-initiated <leader>td should explain missing netcoredbg once")

        -- Running tests via <leader>tr still works via argv CLI fallback.
        local run_result = nil
        runner.run_nearest({
          file_path = vim.fs.joinpath(ctx.storage.dirs.root, "My Spaced Project", "Tests.cs"),
          dotnet_cmd = "/fake/dotnet",
          sync_callback = true,
          on_done = function(res)
            run_result = res
          end,
        })
        ctx.assert.truthy(run_result and run_result.ok, "tests must remain usable when netcoredbg is absent")
        ctx.assert.eq(#calls, 1)
      end)

      vim.notify = orig_notify
      if not ok then
        error(err, 0)
      end
    end,
  },

  {
    name = "spaced-path CLI fallback builds explicit argv (no --no-build) and runs red-to-green mock",
    fn = function(ctx)
      local runner = require("coach.dotnet_runner")
      local spaced_csproj = vim.fs.joinpath(ctx.storage.dirs.root, "My Space Lab", "Shipment Tests", "Shipment.csproj")

      -- should_use_cli_fallback triggers for spaced paths even when neotest is present.
      local use_cli, reason = runner.should_use_cli_fallback(spaced_csproj, { has_neotest = true })
      ctx.assert.truthy(use_cli)
      ctx.assert.eq(reason, "spaced_path")

      -- Argv keeps spaced path as ONE element and strips stale `--no-build`.
      local argv, err = runner.build_dotnet_test_argv(spaced_csproj, {
        dotnet_cmd = "/opt/dotnet/dotnet",
        filter = "FullyQualifiedName~ByValue",
        additional_args = { "--no-build", "--nologo" },
      })
      ctx.assert.falsy(err)
      ctx.assert.eq(argv, {
        "/opt/dotnet/dotnet",
        "test",
        spaced_csproj,
        "--verbosity",
        "minimal",
        "--filter",
        "FullyQualifiedName~ByValue",
        "--nologo",
      })

      -- easy-dotnet terminal action argv also keeps spaced path intact and strips --no-build on test.
      local term_argv = runner.build_dotnet_action_argv("test", spaced_csproj, "--no-build --logger console", {
        dotnet_cmd = "/opt/dotnet/dotnet",
      })
      ctx.assert.eq(term_argv, {
        "/opt/dotnet/dotnet",
        "test",
        spaced_csproj,
        "--logger",
        "console",
      })

      -- Red-to-green cycle via vim.system mock.
      local run_num = 0
      local recorded = {}
      ctx.http.mock_system(function(call, on_exit)
        run_num = run_num + 1
        table.insert(recorded, call.cmd)
        if on_exit then
          if run_num == 1 then
            on_exit({ code = 1, stdout = "Failed! Expected: 99, Actual: 5", stderr = "" })
          else
            on_exit({ code = 0, stdout = "Passed! Total tests: 3", stderr = "" })
          end
        end
        return { pid = run_num }
      end)

      local r1, r2
      runner.run_test_cli(spaced_csproj, { dotnet_cmd = "/opt/dotnet/dotnet", sync_callback = true }, function(res) r1 = res end)
      runner.run_test_cli(spaced_csproj, { dotnet_cmd = "/opt/dotnet/dotnet", sync_callback = true }, function(res) r2 = res end)

      ctx.assert.falsy(r1.ok, "1st run (broken expectation) must report failure")
      ctx.assert.eq(r1.code, 1)
      ctx.assert.truthy(r2.ok, "2nd run (fixed expectation) must report pass")
      ctx.assert.eq(r2.code, 0)
      ctx.assert.eq(recorded[1][3], spaced_csproj, "spaced path must remain single argv element")
      for _, tok in ipairs(recorded[1]) do
        ctx.assert.neq(tok, "--no-build", "CLI fallback must build current edits")
      end
    end,
  },

  {
    name = "live dotnet test in spaced fixture path runs edited build (red -> green)",
    fn = function(ctx)
      local runner = require("coach.dotnet_runner")
      local dotnet = runner.resolve_dotnet()
      if not dotnet then
        ctx.pending("dotnet SDK not installed on this host — live spaced-path red-to-green CLI build check pending")
        return
      end

      local src = vim.fs.joinpath(ctx.fixtures_dir, "Shipment")
      local dst = vim.fs.joinpath(ctx.storage.dirs.root, "spaced shipment lab")
      copy_dir_files(src, dst)

      local csproj = vim.fs.joinpath(dst, "Shipment.csproj")
      local tests_cs = vim.fs.joinpath(dst, "ShipmentTests.cs")
      local original = assert(read_file(tests_cs))
      local broken = original:gsub("Assert%.Equal%(5, first%.Count%);", "Assert.Equal(99, first.Count);", 1)
      ctx.assert.neq(broken, original, "expected assertion line to mutate")
      write_file(tests_cs, broken)

      local red_res
      local proc1 = runner.run_test_cli(csproj, { dotnet_cmd = dotnet }, function(res) red_res = res end)
      if proc1 then
        ctx.wait_until(function() return red_res ~= nil end, 60000)
      end
      ctx.assert.truthy(red_res, "red run timed out")
      ctx.assert.falsy(red_res.ok, "mutated assertion must fail when CLI fallback rebuilds edits")

      write_file(tests_cs, original)
      local green_res
      local proc2 = runner.run_test_cli(csproj, { dotnet_cmd = dotnet }, function(res) green_res = res end)
      if proc2 then
        ctx.wait_until(function() return green_res ~= nil end, 60000)
      end
      ctx.assert.truthy(green_res, "green run timed out")
      ctx.assert.truthy(green_res.ok, "restored assertion must pass on rerun")
    end,
  },

  {
    name = "live <leader>td breakpoint check (where supported)",
    fn = function(ctx)
      local runner = require("coach.dotnet_runner")
      local missing = {}
      if not runner.resolve_dotnet() then
        table.insert(missing, "dotnet SDK")
      end
      if not runner.resolve_netcoredbg() then
        table.insert(missing, "netcoredbg")
      end
      if not pcall(require, "neotest") then
        table.insert(missing, "neotest")
      end
      if not pcall(require, "dap") then
        table.insert(missing, "nvim-dap")
      end
      if #missing > 0 then
        ctx.pending("missing prerequisites on host: " .. table.concat(missing, ", "))
        return
      end
      ctx.pending("interactive DAP breakpoint hit requires an attached LazyVim host with netcoredbg")
    end,
  },
}

return M
