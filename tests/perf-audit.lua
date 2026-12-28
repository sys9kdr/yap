--- Cold-start compile/plan performance regression audit for yap.
--- Run with: nvim -l tests/perf-audit.lua
---
--- The audit is self-contained and offline. It creates throwaway fixtures under
--- /tmp/cache (realistic local/managed specs and a 300-local-dir scaling
--- fixture), then measures the real cold-start path in fresh headless Neovim
--- processes with isolated XDG directories and a warm vim.loader cache:
---
---   * require('yap'), require('yap.spec') and require('yap.plan') self times
---   * fresh-process compile, setup (compile+verdicts+annotate+plan+run_plan)
---   * fresh-process direct planner phases: compile, resolve_verdicts,
---     build_plan and run_plan
---   * warm repeated compile/resolve_verdicts/build_plan with JIT disabled
---   * a 300-local-dir scaling fixture (compile, setup, build_plan, run_plan)
---
--- Gates are intentionally generous and mostly relative: fresh-process medians
--- are checked against loose absolute budgets (configurable via YAP_PERF_AUDIT_*)
--- and the large/small paired scaling ratio catches algorithmic (e.g. O(N^2))
--- regressions regardless of host speed. The hot require graph must stay
--- yap/yap.spec/yap.plan.
local uv = vim.uv

local function dirname(path)
	return path:match("^(.*)/[^/]*$") or "."
end

local function_source = debug.getinfo(1, "S").source
if function_source:sub(1, 1) ~= "@" then
	error("perf-audit: run this script as a file", 0)
end
local script_path = function_source:sub(2)
if script_path:sub(1, 1) ~= "/" then
	script_path = uv.cwd() .. "/" .. script_path
end
local ROOT = dirname(dirname(script_path))

local HOT_ALLOWLIST = {
	["yap"] = "public setup() shell (lua/yap/init.lua)",
	["yap.spec"] = "spec compile/validation (lua/yap/spec.lua)",
	["yap.plan"] = "plan builder/runner (lua/yap/plan.lua)",
}

local function mkdir_p(path)
	if path == "" or path == "/" then
		return
	end
	local stat = uv.fs_stat(path)
	if stat then
		if stat.type ~= "directory" then
			error(("perf-audit: %s exists and is not a directory"):format(path), 0)
		end
		return
	end
	local parent = dirname(path)
	if parent ~= "" and parent ~= "." and parent ~= path then
		mkdir_p(parent)
	end
	local ok, err = uv.fs_mkdir(path, 493)
	if not ok and not (err and tostring(err):find("EEXIST", 1, true)) then
		error(("perf-audit: could not create directory %s: %s"):format(path, tostring(err)), 0)
	end
end

local function write_file(path, content)
	mkdir_p(dirname(path))
	local fd, err = uv.fs_open(path, "w", 420)
	if not fd then
		error(("perf-audit: could not open %s for writing: %s"):format(path, tostring(err)), 0)
	end
	local offset = 0
	while offset < #content do
		local written, werr = uv.fs_write(fd, content:sub(offset + 1), offset)
		if not written or written <= 0 then
			pcall(uv.fs_close, fd)
			error(("perf-audit: could not write %s: %s"):format(path, tostring(werr)), 0)
		end
		offset = offset + written
	end
	local closed, cerr = uv.fs_close(fd)
	if not closed then
		error(("perf-audit: could not close %s: %s"):format(path, tostring(cerr)), 0)
	end
end

local function read_file(path)
	local fd, err = uv.fs_open(path, "r", 420)
	if not fd then
		error(("perf-audit: could not open %s for reading: %s"):format(path, tostring(err)), 0)
	end
	local stat, serr = uv.fs_fstat(fd)
	if not stat then
		pcall(uv.fs_close, fd)
		error(("perf-audit: could not stat %s: %s"):format(path, tostring(serr)), 0)
	end
	local chunks = {}
	local offset = 0
	while offset < stat.size do
		local chunk, rerr = uv.fs_read(fd, math.min(65536, stat.size - offset), offset)
		if not chunk or chunk == "" then
			pcall(uv.fs_close, fd)
			error(("perf-audit: could not read %s: %s"):format(path, tostring(rerr)), 0)
		end
		chunks[#chunks + 1] = chunk
		offset = offset + #chunk
	end
	pcall(uv.fs_close, fd)
	return table.concat(chunks)
end

local function rm_rf(path)
	local stat = uv.fs_stat(path)
	if not stat then
		return
	end
	if stat.type == "directory" then
		local scan = uv.fs_scandir(path)
		if scan then
			while true do
				local name = uv.fs_scandir_next(scan)
				if not name then
					break
				end
				rm_rf(path .. "/" .. name)
			end
		end
		uv.fs_rmdir(path)
	else
		uv.fs_unlink(path)
	end
end

local function lua_quote(value)
	return string.format("%q", value)
end

local function env_number(name, default, integer, minimum)
	local raw = uv.os_getenv(name)
	if raw == nil or raw == "" then
		return default
	end
	local value = tonumber(raw)
	if not value or value ~= value or value < minimum or value == math.huge then
		error(("perf-audit: %s must be a number >= %s"):format(name, tostring(minimum)), 0)
	end
	if integer and value % 1 ~= 0 then
		error(("perf-audit: %s must be an integer"):format(name), 0)
	end
	return value
end

local function median(values)
	local sorted = {}
	for i, value in ipairs(values) do
		sorted[i] = value
	end
	table.sort(sorted)
	local n = #sorted
	if n % 2 == 1 then
		return sorted[(n + 1) / 2]
	end
	return (sorted[n / 2] + sorted[n / 2 + 1]) / 2
end

local function min_max(values)
	local lo, hi = values[1], values[1]
	for i = 2, #values do
		if values[i] < lo then
			lo = values[i]
		end
		if values[i] > hi then
			hi = values[i]
		end
	end
	return lo, hi
end

local function child_env(base, extra)
	local overrides = {
		HOME = base .. "/home",
		XDG_CONFIG_HOME = base .. "/xdg/config",
		XDG_DATA_HOME = base .. "/xdg/data",
		XDG_STATE_HOME = base .. "/xdg/state",
		XDG_CACHE_HOME = base .. "/xdg/cache",
		TERM = "dumb",
		VIMINIT = "",
	}
	for key, value in pairs(extra or {}) do
		overrides[key] = value
	end
	return overrides
end

local function run_child(base, init_path, extra_env, timeout_ms)
	local res = vim
		.system({
			"nvim",
			"--headless",
			"-u",
			init_path,
			"-i",
			"NONE",
		}, {
			env = child_env(base, extra_env),
			text = true,
			timeout = timeout_ms or 60000,
		})
		:wait()
	if res.code ~= 0 then
		error(
			("perf-audit: child failed (code %s, signal %s)\nstdout:\n%s\nstderr:\n%s"):format(
				tostring(res.code),
				tostring(res.signal),
				res.stdout or "",
				res.stderr or ""
			),
			0
		)
	end
	return res
end

local function parse_result(text)
	local result = {}
	for line in text:gmatch("[^\r\n]+") do
		local key, value = line:match("^([%w_]+)=(.*)$")
		if key then
			result[key] = value
		end
	end
	return result
end

local function parse_modules(value)
	local modules = {}
	for name in (value or ""):gmatch("[^,]+") do
		modules[#modules + 1] = name
	end
	return modules
end

local function check_hot_modules(modules, label)
	local unexpected = {}
	for _, name in ipairs(modules) do
		if not HOT_ALLOWLIST[name] then
			unexpected[#unexpected + 1] = name
		end
	end
	if #unexpected > 0 then
		table.sort(unexpected)
		error(
			("perf-audit: %s loaded off-hot-path yap module(s): %s (hot allowlist: yap, yap.spec, yap.plan)"):format(
				label,
				table.concat(unexpected, ", ")
			),
			0
		)
	end
end

local PROBE_INIT = [[
local uv = vim.uv
local ROOT = __ROOT__
local base = __BASE__
local out_path = assert(vim.env.YAP_PERF_OUT)
local mode = assert(vim.env.YAP_PERF_MODE)
local fixture = assert(vim.env.YAP_PERF_FIXTURE)

local function write_result(fields)
	local fd = assert(io.open(out_path, "w"))
	for _, key in ipairs({
		"require_ns",
		"compile_ns",
		"resolve_ns",
		"build_plan_ns",
		"run_plan_ns",
		"setup_ns",
		"compile_us",
		"resolve_us",
		"build_plan_us",
		"iterations",
		"entries",
		"diagnostics",
		"error",
		"modules",
	}) do
		if fields[key] ~= nil then
			fd:write(key .. "=" .. tostring(fields[key]) .. "\n")
		end
	end
	fd:close()
end

local function loaded_yap_modules()
	local modules = {}
	for name in pairs(package.loaded) do
		if name == "yap" or name:sub(1, 4) == "yap." then
			modules[#modules + 1] = name
		end
	end
	table.sort(modules)
	return table.concat(modules, ",")
end

local function run()
	vim.opt.rtp:prepend(ROOT)
	vim.loader.enable()
	local specs, opts = dofile(base .. "/fixtures/" .. fixture .. ".lua")
	local req_start = uv.hrtime()
	if mode == "require_spec" then
		require("yap.spec")
		local req_end = uv.hrtime()
		write_result({ require_ns = req_end - req_start, modules = loaded_yap_modules() })
		return
	elseif mode == "require_plan" then
		require("yap.plan")
		local req_end = uv.hrtime()
		write_result({ require_ns = req_end - req_start, modules = loaded_yap_modules() })
		return
	elseif mode == "require_yap" then
		require("yap")
		local req_end = uv.hrtime()
		write_result({ require_ns = req_end - req_start, modules = loaded_yap_modules() })
		return
	end
	local yap = require("yap")
	local req_end = uv.hrtime()
	local require_ns = req_end - req_start
	if mode == "compile" then
		local start = uv.hrtime()
		local compiled = yap.compile(specs, opts)
		local stop = uv.hrtime()
		local entries = 0
		for _ in pairs(compiled.registry) do
			entries = entries + 1
		end
		write_result({
			require_ns = require_ns,
			compile_ns = stop - start,
			entries = entries,
			diagnostics = #compiled.diagnostics,
			modules = loaded_yap_modules(),
		})
		return
	elseif mode == "setup" then
		local start = uv.hrtime()
		local compiled = yap.setup(specs, opts)
		local stop = uv.hrtime()
		local entries = 0
		for _ in pairs(compiled.registry) do
			entries = entries + 1
		end
		write_result({
			require_ns = require_ns,
			setup_ns = stop - start,
			entries = entries,
			diagnostics = #compiled.diagnostics,
			modules = loaded_yap_modules(),
		})
		return
	elseif mode == "phases" then
		local spec_lib = require("yap.spec")
		local plan_lib = require("yap.plan")
		local start = uv.hrtime()
		local compiled = spec_lib.compile(specs, opts)
		local stop = uv.hrtime()
		local compile_ns = stop - start
		start = uv.hrtime()
		local enabled_ok, cond_ok = plan_lib.resolve_verdicts(compiled.registry, opts.pack_dir)
		stop = uv.hrtime()
		local resolve_ns = stop - start
		compiled.enabled_ok = enabled_ok
		compiled.cond_ok = cond_ok
		start = uv.hrtime()
		local plan_fn = plan_lib.build_plan(compiled, {
			pack_dir = opts.pack_dir,
			loader = plan_lib.shared_loader(),
			enabled_ok = enabled_ok,
			cond_ok = cond_ok,
			packloadall_ran = false,
		})
		stop = uv.hrtime()
		local build_plan_ns = stop - start
		start = uv.hrtime()
		plan_fn()
		stop = uv.hrtime()
		local run_plan_ns = stop - start
		write_result({
			require_ns = require_ns,
			compile_ns = compile_ns,
			resolve_ns = resolve_ns,
			build_plan_ns = build_plan_ns,
			run_plan_ns = run_plan_ns,
			diagnostics = #compiled.diagnostics,
			modules = loaded_yap_modules(),
		})
		return
	elseif mode == "warm" then
		local spec_lib = require("yap.spec")
		local plan_lib = require("yap.plan")
		local compiled = spec_lib.compile(specs, opts)
		local enabled_ok, cond_ok = plan_lib.resolve_verdicts(compiled.registry, opts.pack_dir)
		compiled.enabled_ok = enabled_ok
		compiled.cond_ok = cond_ok
		jit.off()
		local batches = 7
		local iterations = 50
		local compile_samples, resolve_samples, build_samples = {}, {}, {}
		for _ = 1, 3 do
			spec_lib.compile(specs, opts)
			plan_lib.resolve_verdicts(compiled.registry, opts.pack_dir)
			plan_lib.build_plan(compiled, {
				pack_dir = opts.pack_dir,
				loader = plan_lib.shared_loader(),
				enabled_ok = enabled_ok,
				cond_ok = cond_ok,
				packloadall_ran = false,
			})
		end
		for _ = 1, batches do
			local start = uv.hrtime()
			for _ = 1, iterations do
				spec_lib.compile(specs, opts)
			end
			local stop = uv.hrtime()
			compile_samples[#compile_samples + 1] = (stop - start) / iterations / 1000
			start = uv.hrtime()
			for _ = 1, iterations do
				plan_lib.resolve_verdicts(compiled.registry, opts.pack_dir)
			end
			stop = uv.hrtime()
			resolve_samples[#resolve_samples + 1] = (stop - start) / iterations / 1000
			start = uv.hrtime()
			for _ = 1, iterations do
				plan_lib.build_plan(compiled, {
					pack_dir = opts.pack_dir,
					loader = plan_lib.shared_loader(),
					enabled_ok = enabled_ok,
					cond_ok = cond_ok,
					packloadall_ran = false,
				})
			end
			stop = uv.hrtime()
			build_samples[#build_samples + 1] = (stop - start) / iterations / 1000
		end
		local function med(values)
			table.sort(values)
			return values[(#values + 1) / 2]
		end
		write_result({
			compile_us = med(compile_samples),
			resolve_us = med(resolve_samples),
			build_plan_us = med(build_samples),
			iterations = batches * iterations,
			modules = loaded_yap_modules(),
		})
		return
	end
	error("unknown perf-audit mode: " .. mode)
end

local ok, err = xpcall(run, debug.traceback)
if not ok then
	write_result({ error = tostring(err) })
	io.stderr:write("YAP_PERF_ERROR " .. tostring(err) .. "\n")
	io.stderr:flush()
	vim.cmd("cq")
	return
end
vim.cmd("qa!")
]]

local function make_local_plugin(base, name, options)
	local dir = base .. "/plugins/" .. name
	local slug = name:gsub("[^%w_]", "_")
	write_file(dir .. "/plugin/plugin.lua", ("vim.g.perf_fixture_%s = true\n"):format(slug))
	write_file(dir .. "/after/plugin/plugin.lua", ("vim.g.perf_fixture_%s_after = true\n"):format(slug))
	write_file(dir .. "/lua/" .. slug .. ".lua", "return { name = " .. lua_quote(name) .. " }\n")
	if options and options.module then
		local rel = options.module:gsub("%.", "/")
		write_file(dir .. "/lua/" .. rel .. ".lua", "return {}\n")
	end
	if options and options.ftdetect then
		mkdir_p(dir .. "/ftdetect")
	end
	return dir
end

local function seed_managed(pack_dir, kind, name)
	local dir = pack_dir .. "/" .. kind .. "/" .. name
	write_file(dir .. "/plugin/plugin.lua", "vim.g.perf_managed = (vim.g.perf_managed or 0) + 1\n")
	write_file(dir .. "/after/plugin/plugin.lua", "vim.g.perf_managed_after = true\n")
	write_file(dir .. "/lua/" .. name:gsub("[^%w_]", "_") .. ".lua", "return {}\n")
	return dir
end

local function make_fixtures(base)
	local pack_dir = base .. "/xdg/data/nvim/site/pack/yap"
	mkdir_p(pack_dir)

	-- Realistic fixture: eager local dirs (hooks, init/config, after/), managed
	-- lazy opt specs covering event/ft/cmd/key/module/build/after/deps fields,
	-- and inline dependency specs. No git, network, lockfile, or version field
	-- (which would intentionally load the cold semver module).
	local alpha = make_local_plugin(base, "perf-alpha")
	local beta = make_local_plugin(base, "perf-beta")
	local gamma = make_local_plugin(base, "perf-gamma")
	local delta = make_local_plugin(base, "perf-delta")
	local epsilon = make_local_plugin(base, "perf-epsilon", { module = "perfmodepsilon" })
	local zeta = make_local_plugin(base, "perf-zeta")
	local eta = make_local_plugin(base, "perf-eta")
	local inline_a = make_local_plugin(base, "perf-inline-a")
	local inline_b = make_local_plugin(base, "perf-inline-b")

	local managed = {
		"m-event-a",
		"m-user",
		"m-ft",
		"m-cmd",
		"m-keys",
		"m-mod",
		"m-build",
		"m-deps",
		"m-branch",
		"m-cond",
		"m-init",
		"m-ftdetect",
	}
	for _, name in ipairs(managed) do
		seed_managed(pack_dir, "opt", name)
	end
	mkdir_p(pack_dir .. "/opt/m-ftdetect/ftdetect")
	seed_managed(pack_dir, "start", "m-start")

	local specs = table.concat({
		"{",
		"  {",
		"    dir = " .. lua_quote(alpha) .. ",",
		"    name = 'perf-alpha',",
		"    config = function() vim.g.perf_alpha_config = true end,",
		"  },",
		"  {",
		"    dir = " .. lua_quote(beta) .. ",",
		"    name = 'perf-beta',",
		"    init = function() vim.g.perf_beta_init = true end,",
		"    config = function() vim.g.perf_beta_config = true end,",
		"  },",
		"  {",
		"    dir = " .. lua_quote(gamma) .. ",",
		"    name = 'perf-gamma',",
		"    priority = 70,",
		"    config = function() vim.g.perf_gamma_config = true end,",
		"  },",
		"  { dir = " .. lua_quote(delta) .. ", name = 'perf-delta' },",
		"  {",
		"    dir = " .. lua_quote(epsilon) .. ",",
		"    name = 'perf-epsilon',",
		"    module = 'perfmodepsilon',",
		"    config = function() vim.g.perf_epsilon_config = true end,",
		"  },",
		"  {",
		"    url = 'https://example.invalid/perf/m-event-a',",
		"    name = 'm-event-a',",
		"    event = { { event = { 'BufReadPost', 'BufWritePre' }, pattern = { '*.rs', '*.toml' } } },",
		"    config = function() vim.g.perf_m_event_a_config = true end,",
		"  },",
		"  {",
		"    url = 'https://example.invalid/perf/m-user',",
		"    name = 'm-user',",
		"    event = 'User PerfAuditEvent',",
		"    keys = { { '<leader>pa', '<cmd>echo 1<cr>', desc = 'perf audit' } },",
		"  },",
		"  {",
		"    url = 'https://example.invalid/perf/m-ft',",
		"    name = 'm-ft',",
		"    ft = { 'lua', 'vim' },",
		"    config = function() vim.g.perf_m_ft_config = true end,",
		"  },",
		"  {",
		"    url = 'https://example.invalid/perf/m-cmd',",
		"    name = 'm-cmd',",
		"    cmd = { 'PerfAuditCmdA', 'PerfAuditCmdB' },",
		"  },",
		"  {",
		"    url = 'https://example.invalid/perf/m-keys',",
		"    name = 'm-keys',",
		"    keys = {",
		"      { '<F8>', rhs = false },",
		"      { '<leader>pk', '<cmd>echo 2<cr>', mode = { 'n', 'v' }, desc = 'perf audit' },",
		"      { '<leader>pf', function() vim.g.perf_key_fn = true end, desc = 'perf audit fn' },",
		"    },",
		"  },",
		"  {",
		"    url = 'https://example.invalid/perf/m-mod',",
		"    name = 'm-mod',",
		"    lazy = true,",
		"    module = { 'perfmod', 'perfmod.sub' },",
		"    after = { 'm-event-a' },",
		"  },",
		"  {",
		"    url = 'https://example.invalid/perf/m-build',",
		"    name = 'm-build',",
		"    build = 'true',",
		"    lazy = true,",
		"  },",
		"  {",
		"    url = 'https://example.invalid/perf/m-deps',",
		"    name = 'm-deps',",
		"    lazy = true,",
		"    dependencies = { 'm-event-a', { 'm-ft', lazy = true } },",
		"  },",
		"  {",
		"    url = 'https://example.invalid/perf/m-branch',",
		"    name = 'm-branch',",
		"    lazy = true,",
		"    branch = 'main',",
		"    commit = '0123456789abcdef0123456789abcdef01234567',",
		"  },",
		"  {",
		"    url = 'https://example.invalid/perf/m-cond',",
		"    name = 'm-cond',",
		"    lazy = true,",
		"    cond = function() return true end,",
		"    enabled = function() return true end,",
		"  },",
		"  {",
		"    url = 'https://example.invalid/perf/m-start',",
		"    name = 'm-start',",
		"    config = function() vim.g.perf_m_start_config = true end,",
		"  },",
		"  {",
		"    url = 'https://example.invalid/perf/m-init',",
		"    name = 'm-init',",
		"    event = 'VeryLazy',",
		"    init = function() vim.g.perf_m_init = true end,",
		"  },",
		"  {",
		"    url = 'https://example.invalid/perf/m-ftdetect',",
		"    name = 'm-ftdetect',",
		"    ft = 'perfdetectft',",
		"  },",
		"  {",
		"    dir = " .. lua_quote(zeta) .. ",",
		"    name = 'perf-zeta',",
		"    cmd = 'PerfAuditLocalCmd',",
		"    config = function() vim.g.perf_zeta_config = true end,",
		"  },",
		"  {",
		"    dir = " .. lua_quote(eta) .. ",",
		"    name = 'perf-eta',",
		"    event = 'User PerfLocalEvent',",
		"    keys = { '<F9>' },",
		"  },",
		"  {",
		"    url = 'https://example.invalid/owner/perf-parent',",
		"    name = 'perf-parent',",
		"    lazy = true,",
		"    dependencies = {",
		"      { dir = " .. lua_quote(inline_a) .. ", name = 'perf-inline-a' },",
		"      { dir = " .. lua_quote(inline_b) .. ", name = 'perf-inline-b', lazy = true },",
		"    },",
		"  },",
		"}",
	}, "\n")
	write_file(
		base .. "/fixtures/small.lua",
		table.concat({
			"return " .. specs .. ", { pack_dir = " .. lua_quote(pack_dir) .. " }",
			"",
		}, "\n")
	)

	-- Scaling fixture: 300 eager local dirs with after/ directories. This is
	-- the path where the batched rtp prepend replaced O(N^2) option copies.
	local scale_specs = { "return {" }
	for i = 1, 300 do
		local name = ("scale-%03d"):format(i)
		local dir = make_local_plugin(base, name)
		scale_specs[#scale_specs + 1] = ("  { dir = %s, name = %q },"):format(lua_quote(dir), name)
	end
	scale_specs[#scale_specs + 1] = "}, { pack_dir = " .. lua_quote(pack_dir) .. " }"
	scale_specs[#scale_specs + 1] = ""
	write_file(base .. "/fixtures/large.lua", table.concat(scale_specs, "\n"))
end

local base_dir
local function cleanup()
	if not base_dir then
		return
	end
	if uv.os_getenv("YAP_PERF_AUDIT_KEEP") == "1" then
		print("perf audit fixture kept at " .. base_dir)
		return
	end
	rm_rf(base_dir)
end

local ok, err = xpcall(function()
	local runs = env_number("YAP_PERF_AUDIT_RUNS", 5, true, 1)
	local warmups = env_number("YAP_PERF_AUDIT_WARMUPS", 2, true, 0)
	local max_require = env_number("YAP_PERF_AUDIT_MAX_REQUIRE_MS", 5.0, false, 0)
	local max_compile = env_number("YAP_PERF_AUDIT_MAX_COMPILE_MS", 12.0, false, 0)
	local max_setup = env_number("YAP_PERF_AUDIT_MAX_SETUP_MS", 30.0, false, 0)
	local max_resolve = env_number("YAP_PERF_AUDIT_MAX_RESOLVE_MS", 2.0, false, 0)
	local max_build = env_number("YAP_PERF_AUDIT_MAX_BUILD_PLAN_MS", 5.0, false, 0)
	local max_run = env_number("YAP_PERF_AUDIT_MAX_RUN_PLAN_MS", 15.0, false, 0)
	local max_warm_compile = env_number("YAP_PERF_AUDIT_MAX_WARM_COMPILE_US", 1500.0, false, 0)
	local max_warm_resolve = env_number("YAP_PERF_AUDIT_MAX_WARM_RESOLVE_US", 200.0, false, 0)
	local max_warm_build = env_number("YAP_PERF_AUDIT_MAX_WARM_BUILD_PLAN_US", 1000.0, false, 0)
	local max_large_compile = env_number("YAP_PERF_AUDIT_MAX_LARGE_COMPILE_MS", 50.0, false, 0)
	local max_large_setup = env_number("YAP_PERF_AUDIT_MAX_LARGE_SETUP_MS", 40.0, false, 0)
	local max_large_build = env_number("YAP_PERF_AUDIT_MAX_LARGE_BUILD_PLAN_MS", 5.0, false, 0)
	local max_large_run = env_number("YAP_PERF_AUDIT_MAX_LARGE_RUN_PLAN_MS", 25.0, false, 0)
	local max_scale_compile = env_number("YAP_PERF_AUDIT_MAX_SCALE_COMPILE_RATIO", 25.0, false, 0)
	local max_scale_setup = env_number("YAP_PERF_AUDIT_MAX_SCALE_SETUP_RATIO", 30.0, false, 0)
	local max_scale_build = env_number("YAP_PERF_AUDIT_MAX_SCALE_BUILD_PLAN_RATIO", 30.0, false, 0)
	local max_scale_run = env_number("YAP_PERF_AUDIT_MAX_SCALE_RUN_PLAN_RATIO", 50.0, false, 0)

	mkdir_p("/tmp/cache")
	local mkerr
	base_dir, mkerr = uv.fs_mkdtemp("/tmp/cache/yap-perf-audit-XXXXXX")
	if not base_dir then
		error(("perf-audit: could not create fixture directory: %s"):format(tostring(mkerr)), 0)
	end
	mkdir_p(base_dir .. "/home")
	mkdir_p(base_dir .. "/xdg/config")
	mkdir_p(base_dir .. "/xdg/data")
	mkdir_p(base_dir .. "/xdg/state")
	mkdir_p(base_dir .. "/xdg/cache")
	make_fixtures(base_dir)
	local init_path = base_dir .. "/probe-init.lua"
	write_file(init_path, (PROBE_INIT:gsub("__ROOT__", lua_quote(ROOT)):gsub("__BASE__", lua_quote(base_dir))))

	local sample_counter = 0
	local function run_probe(mode, fixture)
		sample_counter = sample_counter + 1
		local out_path = base_dir .. ("/result-%04d.txt"):format(sample_counter)
		local res = run_child(base_dir, init_path, {
			YAP_PERF_OUT = out_path,
			YAP_PERF_MODE = mode,
			YAP_PERF_FIXTURE = fixture,
		}, 60000)
		local stat = uv.fs_stat(out_path)
		if not stat then
			error(
				("perf-audit: %s/%s produced no result\nstdout:\n%s\nstderr:\n%s"):format(
					mode,
					fixture,
					res.stdout or "",
					res.stderr or ""
				),
				0
			)
		end
		local parsed = parse_result(read_file(out_path))
		if parsed.error then
			error(("perf-audit: %s/%s child failed: %s"):format(mode, fixture, parsed.error), 0)
		end
		if parsed.diagnostics ~= nil and tonumber(parsed.diagnostics) ~= 0 then
			error(("perf-audit: %s/%s fixture produced %s diagnostic(s)"):format(mode, fixture, parsed.diagnostics), 0)
		end
		if parsed.entries ~= nil and tonumber(parsed.entries) <= 0 then
			error(("perf-audit: %s/%s fixture compiled no entries"):format(mode, fixture), 0)
		end
		local modules = parse_modules(parsed.modules)
		check_hot_modules(modules, ("%s/%s"):format(mode, fixture))
		return parsed
	end

	-- Warm vim.loader's bytecode cache in the isolated XDG root before any
	-- measured process.
	for i = 1, warmups do
		run_probe("setup", "small")
		print(("perf audit warmup %d/%d complete"):format(i, warmups))
	end

	local require_targets = {
		{ mode = "require_spec", label = "yap.spec (lua/yap/spec.lua)", key = "require_ns" },
		{ mode = "require_plan", label = "yap.plan (lua/yap/plan.lua)", key = "require_ns" },
		{ mode = "require_yap", label = "yap (lua/yap/init.lua+spec+plan)", key = "require_ns" },
	}
	local require_results = {}
	for _, target in ipairs(require_targets) do
		local values = {}
		for _ = 1, runs do
			local r = run_probe(target.mode, "small")
			values[#values + 1] = tonumber(r[target.key]) / 1e6
		end
		local med, lo, hi = median(values), min_max(values)
		require_results[#require_results + 1] = {
			label = target.label,
			median = med,
			min = lo,
			max = hi,
			budget = max_require,
		}
	end

	local metrics = {
		{ key = "compile_ns", label = "compile (lua/yap/spec.lua)", field = "compile" },
		{ key = "setup_ns", label = "setup (lua/yap/init.lua: compile+verdicts+annotate+build+run)", field = "setup" },
		{ key = "resolve_ns", label = "resolve_verdicts (lua/yap/plan.lua)", field = "resolve" },
		{ key = "build_plan_ns", label = "build_plan (lua/yap/plan.lua)", field = "build_plan" },
		{ key = "run_plan_ns", label = "run_plan (lua/yap/plan.lua)", field = "run_plan" },
	}
	local small_modes = {
		{ mode = "compile", metrics = { "compile_ns" } },
		{ mode = "setup", metrics = { "setup_ns" } },
		{ mode = "phases", metrics = { "compile_ns", "resolve_ns", "build_plan_ns", "run_plan_ns" } },
	}
	local large_modes = {
		{ mode = "compile", metrics = { "compile_ns" } },
		{ mode = "setup", metrics = { "setup_ns" } },
		{ mode = "phases", metrics = { "compile_ns", "build_plan_ns", "run_plan_ns" } },
	}
	local small_samples = {}
	local large_samples = {}
	for name in pairs({
		compile_ns = true,
		setup_ns = true,
		resolve_ns = true,
		build_plan_ns = true,
		run_plan_ns = true,
	}) do
		small_samples[name] = {}
		large_samples[name] = {}
	end
	for round = 1, runs do
		for _, spec in ipairs(small_modes) do
			local r = run_probe(spec.mode, "small")
			for _, key in ipairs(spec.metrics) do
				local list = small_samples[key]
				list[#list + 1] = tonumber(r[key]) / 1e6
			end
			if round == 1 and spec.mode == "setup" then
				print(("fixture entries: %s (diagnostics %s)"):format(r.entries or "?", r.diagnostics or "?"))
			end
		end
		for _, spec in ipairs(large_modes) do
			local r = run_probe(spec.mode, "large")
			for _, key in ipairs(spec.metrics) do
				local list = large_samples[key]
				list[#list + 1] = tonumber(r[key]) / 1e6
			end
		end
	end

	local warm = run_probe("warm", "small")
	local warm_values = {
		{
			label = "warm compile (jit.off, lua/yap/spec.lua)",
			value = tonumber(warm.compile_us),
			budget = max_warm_compile,
		},
		{
			label = "warm resolve_verdicts (jit.off, lua/yap/plan.lua)",
			value = tonumber(warm.resolve_us),
			budget = max_warm_resolve,
		},
		{
			label = "warm build_plan (jit.off, lua/yap/plan.lua)",
			value = tonumber(warm.build_plan_us),
			budget = max_warm_build,
		},
	}

	local budgets = {
		compile_ns = max_compile,
		setup_ns = max_setup,
		resolve_ns = max_resolve,
		build_plan_ns = max_build,
		run_plan_ns = max_run,
	}
	local large_budgets = {
		compile_ns = max_large_compile,
		setup_ns = max_large_setup,
		build_plan_ns = max_large_build,
		run_plan_ns = max_large_run,
	}
	local scale_budgets = {
		compile_ns = max_scale_compile,
		setup_ns = max_scale_setup,
		build_plan_ns = max_scale_build,
		run_plan_ns = max_scale_run,
	}
	local failures = {}
	local summary = {}

	local function summarize(samples, label, budgets_map, ratio_budgets)
		for _, metric in ipairs(metrics) do
			local values = samples[metric.key]
			if values and #values > 0 then
				local med = median(values)
				local lo, hi = min_max(values)
				local ratio = nil
				if ratio_budgets and small_samples[metric.key] and #small_samples[metric.key] == #values then
					local ratios = {}
					for i = 1, #values do
						ratios[i] = values[i] / math.max(small_samples[metric.key][i], 0.000001)
					end
					ratio = median(ratios)
				end
				summary[#summary + 1] = {
					label = ("%s %s"):format(label, metric.label),
					median = med,
					min = lo,
					max = hi,
					budget = budgets_map[metric.key],
					ratio = ratio,
					ratio_budget = ratio_budgets and ratio_budgets[metric.key] or nil,
				}
				if budgets_map[metric.key] > 0 and med > budgets_map[metric.key] then
					failures[#failures + 1] = ("%s %s median %.3fms exceeds budget %.3fms"):format(
						label,
						metric.label,
						med,
						budgets_map[metric.key]
					)
				end
				if ratio and ratio_budgets[metric.key] > 0 and ratio > ratio_budgets[metric.key] then
					failures[#failures + 1] = ("%s scaling ratio %.1fx exceeds budget %.1fx (%s)"):format(
						label,
						ratio,
						ratio_budgets[metric.key],
						metric.label
					)
				end
			end
		end
	end

	print(("perf audit fresh-process samples (%d runs, medians):"):format(runs))
	for _, item in ipairs(require_results) do
		print(
			("  %-48s %.3fms (min %.3f, max %.3f, budget %.3fms)"):format(
				item.label,
				item.median,
				item.min,
				item.max,
				item.budget
			)
		)
		if item.budget > 0 and item.median > item.budget then
			failures[#failures + 1] = ("require %s median %.3fms exceeds budget %.3fms"):format(
				item.label,
				item.median,
				item.budget
			)
		end
	end
	summarize(small_samples, "small", budgets, nil)
	summarize(large_samples, "large", large_budgets, scale_budgets)
	for _, item in ipairs(summary) do
		if item.ratio then
			print(
				("  %-78s %.3fms (min %.3f, max %.3f, budget %.3fms, scale %.1fx/budget %.1fx)"):format(
					item.label,
					item.median,
					item.min,
					item.max,
					item.budget,
					item.ratio,
					item.ratio_budget
				)
			)
		else
			print(
				("  %-78s %.3fms (min %.3f, max %.3f, budget %.3fms)"):format(
					item.label,
					item.median,
					item.min,
					item.max,
					item.budget
				)
			)
		end
	end
	print("perf audit warm jit.off microbench:")
	for _, item in ipairs(warm_values) do
		print(
			("  %-48s %.2fus (budget %.2fus, %s iterations)"):format(
				item.label,
				item.value,
				item.budget,
				tostring(warm.iterations)
			)
		)
		if item.budget > 0 and item.value > item.budget then
			failures[#failures + 1] = ("%s %.2fus exceeds budget %.2fus"):format(item.label, item.value, item.budget)
		end
	end

	if #failures > 0 then
		error("perf audit failed:\n  - " .. table.concat(failures, "\n  - "), 0)
	end
	print("perf audit passed")
end, debug.traceback)

cleanup()
if not ok then
	error(err, 0)
end
