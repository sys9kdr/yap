--- Startup require-graph and --startuptime regression audit for yap.
--- Run with: nvim -l tests/startup-audit.lua
---
--- The audit is self-contained and offline. It creates a throwaway fixture under
--- /tmp/cache with local eager and lazy plugin specs, runs child headless Neovim
--- processes with isolated XDG directories and a warm vim.loader cache, then checks:
---   1. only the documented hot-path yap modules are loaded at startup
---   2. wrapper self time, total startup and yap require self time stay within
---      conservative budgets (median of several warm fresh processes)
local uv = vim.uv

local function dirname(path)
	return path:match("^(.*)/[^/]*$") or "."
end

local function_source = debug.getinfo(1, "S").source
if function_source:sub(1, 1) ~= "@" then
	error("startup-audit: run this script as a file", 0)
end
local script_path = function_source:sub(2)
if script_path:sub(1, 1) ~= "/" then
	script_path = uv.cwd() .. "/" .. script_path
end
local ROOT = dirname(dirname(script_path))

--- Hot-path allowlist for yap modules after setup()/startup on the fixture.
--- Every entry is required to build the plan and register startup triggers:
---   yap                   public setup() shell (lua/yap/init.lua)
---   yap.spec              spec normalization/validation at setup()
---   yap.plan              plan builder, startup hooks and trigger registration
---   yap.internal.loader   shared load-state table used by the plan
--- Everything else (atomic, manifest, installer, git, lock, semver, commands,
--- path, mainmod, diag, dispatch, ...) belongs off the startup path unless the
--- fixture explicitly needs it.
local HOT_ALLOWLIST = {
	["yap"] = "public setup() shell",
	["yap.spec"] = "spec compilation and validation in setup()",
	["yap.plan"] = "plan builder, startup hooks and trigger registration",
	["yap.internal.loader"] = "shared load-state table used by the plan",
}

local function mkdir_p(path)
	if path == "" or path == "/" then
		return
	end
	local stat = uv.fs_stat(path)
	if stat then
		if stat.type ~= "directory" then
			error(("startup-audit: %s exists and is not a directory"):format(path), 0)
		end
		return
	end
	local parent = dirname(path)
	if parent ~= "" and parent ~= "." and parent ~= path then
		mkdir_p(parent)
	end
	local ok, err = uv.fs_mkdir(path, 493)
	if not ok and not (err and tostring(err):find("EEXIST", 1, true)) then
		error(("startup-audit: could not create directory %s: %s"):format(path, tostring(err)), 0)
	end
end

local function write_file(path, content)
	mkdir_p(dirname(path))
	local fd, err = uv.fs_open(path, "w", 420)
	if not fd then
		error(("startup-audit: could not open %s for writing: %s"):format(path, tostring(err)), 0)
	end
	local offset = 0
	while offset < #content do
		local written, werr = uv.fs_write(fd, content:sub(offset + 1), offset)
		if not written or written <= 0 then
			pcall(uv.fs_close, fd)
			error(("startup-audit: could not write %s: %s"):format(path, tostring(werr)), 0)
		end
		offset = offset + written
	end
	local closed, cerr = uv.fs_close(fd)
	if not closed then
		error(("startup-audit: could not close %s: %s"):format(path, tostring(cerr)), 0)
	end
end

local function read_file(path)
	local fd, err = uv.fs_open(path, "r", 420)
	if not fd then
		error(("startup-audit: could not open %s for reading: %s"):format(path, tostring(err)), 0)
	end
	local stat, serr = uv.fs_fstat(fd)
	if not stat then
		pcall(uv.fs_close, fd)
		error(("startup-audit: could not stat %s: %s"):format(path, tostring(serr)), 0)
	end
	local chunks = {}
	local offset = 0
	while offset < stat.size do
		local chunk, rerr = uv.fs_read(fd, math.min(65536, stat.size - offset), offset)
		if not chunk or chunk == "" then
			pcall(uv.fs_close, fd)
			error(("startup-audit: could not read %s: %s"):format(path, tostring(rerr)), 0)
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
		error(("startup-audit: %s must be a number >= %s"):format(name, tostring(minimum)), 0)
	end
	if integer and value % 1 ~= 0 then
		error(("startup-audit: %s must be an integer"):format(name), 0)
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

local function child_env(base, mode)
	local overrides = {
		HOME = base .. "/home",
		XDG_CONFIG_HOME = base .. "/xdg/config",
		XDG_DATA_HOME = base .. "/xdg/data",
		XDG_STATE_HOME = base .. "/xdg/state",
		XDG_CACHE_HOME = base .. "/xdg/cache",
		TERM = "dumb",
		VIMINIT = false,
		NVIM_APPNAME = false,
		YAP_STARTUP_AUDIT_MODE = mode,
	}
	local env = {}
	for key, value in pairs(uv.os_environ()) do
		if overrides[key] == nil then
			env[#env + 1] = key .. "=" .. value
		end
	end
	for key, value in pairs(overrides) do
		if value ~= false then
			env[#env + 1] = key .. "=" .. tostring(value)
		end
	end
	table.sort(env)
	return env
end

local function run_child(env, args, timeout_ms)
	local stdout = uv.new_pipe(false)
	local stderr = uv.new_pipe(false)
	local out_chunks, err_chunks = {}, {}
	local stdout_eof, stderr_eof = false, false
	local exited, exit_code, exit_signal = false, nil, nil
	local handle, spawn_err = uv.spawn("nvim", {
		args = args,
		env = env,
		stdio = { nil, stdout, stderr },
	}, function(code, signal)
		exited = true
		exit_code = code
		exit_signal = signal
	end)
	if not handle then
		pcall(function()
			stdout:close()
		end)
		pcall(function()
			stderr:close()
		end)
		error(("startup-audit: could not spawn nvim: %s"):format(tostring(spawn_err)), 0)
	end

	local function capture(pipe, chunks, on_eof)
		pipe:read_start(function(_, data)
			if data then
				chunks[#chunks + 1] = data
			else
				on_eof()
				pcall(function()
					pipe:close()
				end)
			end
		end)
	end
	capture(stdout, out_chunks, function()
		stdout_eof = true
	end)
	capture(stderr, err_chunks, function()
		stderr_eof = true
	end)

	local finished = vim.wait(timeout_ms, function()
		return exited and stdout_eof and stderr_eof
	end, 5)
	if not finished then
		pcall(function()
			handle:kill("sigkill")
		end)
		vim.wait(1000, function()
			return exited
		end, 5)
		pcall(function()
			stdout:close()
		end)
		pcall(function()
			stderr:close()
		end)
		pcall(function()
			handle:close()
		end)
		error(("startup-audit: child nvim timed out after %dms: %s"):format(timeout_ms, table.concat(args, " ")), 0)
	end
	pcall(function()
		handle:close()
	end)
	return {
		code = exit_code,
		signal = exit_signal,
		stdout = table.concat(out_chunks),
		stderr = table.concat(err_chunks),
	}
end

local function parse_startuptime(text, init_path)
	local wrapper_self, wrapper_total, total_startup
	local yap_requires = {}
	local yap_require_self = 0
	for line in text:gmatch("[^\r\n]+") do
		if line:find("--- NVIM STARTED ---", 1, true) then
			local clock = line:match("^%s*([%d%.]+)")
			if clock then
				total_startup = tonumber(clock)
			end
		end
		local _, total, self_ms, desc = line:match("^%s*([%d%.]+)%s+([%d%.]+)%s+([%d%.]+):%s*(.*)$")
		if desc then
			total = tonumber(total)
			self_ms = tonumber(self_ms)
			if desc == "sourcing " .. init_path then
				wrapper_total = total
				wrapper_self = self_ms
			end
			local mod = desc:match("^require%(['\"]([^'\"]+)['\"]%)")
			if mod and (mod == "yap" or mod:sub(1, 4) == "yap.") then
				yap_requires[#yap_requires + 1] = { name = mod, self_ms = self_ms }
				yap_require_self = yap_require_self + self_ms
			end
		end
	end
	if wrapper_self == nil or wrapper_total == nil then
		error(("startup-audit: --startuptime output has no wrapper line for %s"):format(init_path), 0)
	end
	if total_startup == nil then
		error("startup-audit: --startuptime output has no NVIM STARTED line", 0)
	end
	return {
		wrapper_self = wrapper_self,
		wrapper_total = wrapper_total,
		total_startup = total_startup,
		yap_require_self = yap_require_self,
		yap_requires = yap_requires,
	}
end

local function threshold_label(value)
	if value == 0 then
		return "disabled"
	end
	return ("%.3fms"):format(value)
end

local base_dir
local function cleanup()
	if not base_dir then
		return
	end
	if uv.os_getenv("YAP_STARTUP_AUDIT_KEEP") == "1" then
		print("startup audit fixture kept at " .. base_dir)
		return
	end
	rm_rf(base_dir)
end

local ok, err = xpcall(function()
	local runs = env_number("YAP_STARTUP_AUDIT_RUNS", 5, true, 1)
	local warmups = env_number("YAP_STARTUP_AUDIT_WARMUPS", 2, true, 0)
	local max_self = env_number("YAP_STARTUP_AUDIT_MAX_SELF_MS", 3.0, false, 0)
	local max_total = env_number("YAP_STARTUP_AUDIT_MAX_TOTAL_MS", 100.0, false, 0)
	local max_require = env_number("YAP_STARTUP_AUDIT_MAX_REQUIRE_MS", 3.0, false, 0)

	mkdir_p("/tmp/cache")
	local mkerr
	base_dir, mkerr = uv.fs_mkdtemp("/tmp/cache/yap-startup-audit-XXXXXX")
	if not base_dir then
		error(("startup-audit: could not create fixture directory: %s"):format(tostring(mkerr)), 0)
	end

	local plugins = base_dir .. "/plugins"
	local pack_dir = base_dir .. "/xdg/data/nvim/site/pack/yap"
	local init_path = base_dir .. "/xdg/config/nvim/init.lua"
	local eager_a = plugins .. "/eager-a"
	local eager_b = plugins .. "/eager-b"
	local lazy_c = plugins .. "/lazy-c"
	local lazy_d = plugins .. "/lazy-d"

	write_file(eager_a .. "/plugin/eager-a.lua", "vim.g.audit_eager_a = true\n")
	write_file(eager_a .. "/after/plugin/eager-a.lua", "vim.g.audit_eager_a_after = true\n")
	write_file(eager_b .. "/plugin/eager-b.lua", "vim.g.audit_eager_b = true\n")
	write_file(lazy_c .. "/plugin/lazy-c.lua", "vim.g.audit_lazy_c = true\n")
	write_file(lazy_d .. "/plugin/lazy-d.lua", "vim.g.audit_lazy_d = true\n")
	mkdir_p(base_dir .. "/home")
	mkdir_p(base_dir .. "/xdg/config")
	mkdir_p(base_dir .. "/xdg/data")
	mkdir_p(base_dir .. "/xdg/state")
	mkdir_p(base_dir .. "/xdg/cache")

	write_file(
		init_path,
		table.concat({
			"vim.opt.rtp:prepend(" .. lua_quote(ROOT) .. ")",
			"vim.loader.enable()",
			"vim.opt.swapfile = false",
			"local yap = require('yap')",
			"yap.setup({",
			"  {",
			"    dir = " .. lua_quote(eager_a) .. ",",
			"    name = 'audit-eager-a',",
			"    config = function() vim.g.audit_eager_a_config = true end,",
			"  },",
			"  { dir = " .. lua_quote(eager_b) .. ", name = 'audit-eager-b', lazy = false },",
			"  { dir = " .. lua_quote(lazy_c) .. ", name = 'audit-lazy-c', cmd = 'AuditLazyC' },",
			"  {",
			"    dir = " .. lua_quote(lazy_d) .. ",",
			"    name = 'audit-lazy-d',",
			"    event = 'User AuditLazyD',",
			"    keys = { { '<leader>ad', '<cmd>echo 1<cr>', desc = 'audit' } },",
			"  },",
			"}, { pack_dir = " .. lua_quote(pack_dir) .. " })",
			"vim.api.nvim_create_autocmd('VimEnter', {",
			"  once = true,",
			"  callback = function()",
			"    if os.getenv('YAP_STARTUP_AUDIT_MODE') == 'loaded' then",
			"      local ok, err = pcall(function()",
			"        assert(vim.g.audit_eager_a == true, 'eager plugin/ file did not run')",
			"        assert(vim.g.audit_eager_a_after == true, 'eager after/plugin/ file did not run')",
			"        assert(vim.g.audit_eager_a_config == true, 'eager config hook did not run')",
			"        assert(vim.g.audit_eager_b == true, 'second eager plugin did not load')",
			"        assert(vim.g.audit_lazy_c == nil, 'lazy cmd plugin loaded at startup')",
			"        assert(vim.g.audit_lazy_d == nil, 'lazy event/key plugin loaded at startup')",
			"        local mods = {}",
			"        for name in pairs(package.loaded) do",
			"          if name == 'yap' or name:sub(1, 4) == 'yap.' then",
			"            mods[#mods + 1] = name",
			"          end",
			"        end",
			"        table.sort(mods)",
			"        for _, name in ipairs(mods) do",
			"          print('YAP_AUDIT_MODULE ' .. name)",
			"        end",
			"      end)",
			"      if not ok then",
			"        print('YAP_AUDIT_FAIL ' .. tostring(err))",
			"        vim.cmd('cq')",
			"        return",
			"      end",
			"      print('YAP_AUDIT_DONE')",
			"    end",
			"    vim.cmd('qa!')",
			"  end,",
			"})",
			"",
		}, "\n")
	)

	local base_args = { "--headless", "-u", init_path, "-i", "NONE" }
	local function check_no_yap_diagnostics(res, label)
		local combined = (res.stdout or "") .. (res.stderr or "")
		if combined:find("yap:", 1, true) then
			error(("startup-audit: %s emitted yap diagnostics:\n%s%s"):format(label, res.stdout or "", res.stderr or ""), 0)
		end
	end

	-- Warm vim.loader's bytecode cache in the isolated XDG cache root before any
	-- measured process. Two warmups also settle the filesystem cache for the fixture.
	for i = 1, warmups do
		local warm_log = base_dir .. ("/warmup-%d.log"):format(i)
		local args = { "--headless", "-u", init_path, "-i", "NONE", "--startuptime", warm_log }
		local res = run_child(child_env(base_dir, "timed"), args, 60000)
		if res.code ~= 0 then
			error(
				("startup-audit: warmup %d failed (code %s, signal %s)\nstdout:\n%s\nstderr:\n%s"):format(
					i,
					tostring(res.code),
					tostring(res.signal),
					res.stdout,
					res.stderr
				),
				0
			)
		end
		check_no_yap_diagnostics(res, "warmup " .. tostring(i))
	end

	local loaded_res = run_child(child_env(base_dir, "loaded"), base_args, 60000)
	if loaded_res.code ~= 0 then
		error(
			("startup-audit: loaded-module child failed (code %s, signal %s)\nstdout:\n%s\nstderr:\n%s"):format(
				tostring(loaded_res.code),
				tostring(loaded_res.signal),
				loaded_res.stdout,
				loaded_res.stderr
			),
			0
		)
	end
	check_no_yap_diagnostics(loaded_res, "loaded-module child")
	local loaded = {}
	local loaded_done = false
	local loaded_fail
	for line in loaded_res.stdout:gmatch("[^\r\n]+") do
		local mod = line:match("^YAP_AUDIT_MODULE (.+)$")
		if mod then
			loaded[#loaded + 1] = mod
		elseif line == "YAP_AUDIT_DONE" then
			loaded_done = true
		else
			local fail = line:match("^YAP_AUDIT_FAIL (.+)$")
			if fail then
				loaded_fail = fail
			end
		end
	end
	if loaded_fail then
		error("startup-audit: fixture check failed: " .. loaded_fail, 0)
	end
	if not loaded_done then
		error(
			("startup-audit: loaded-module child did not complete\nstdout:\n%s\nstderr:\n%s"):format(
				loaded_res.stdout,
				loaded_res.stderr
			),
			0
		)
	end

	table.sort(loaded)
	local unexpected = {}
	local loaded_seen = {}
	for _, name in ipairs(loaded) do
		loaded_seen[name] = true
		if not HOT_ALLOWLIST[name] then
			unexpected[#unexpected + 1] = name
		end
	end
	print("startup require graph (" .. #loaded .. " yap module(s)): " .. table.concat(loaded, ", "))
	if #unexpected > 0 then
		local allow_names = {}
		for name in pairs(HOT_ALLOWLIST) do
			allow_names[#allow_names + 1] = name
		end
		table.sort(allow_names)
		local lines = { "unexpected off-hot-path yap module(s) loaded during startup:" }
		for _, name in ipairs(unexpected) do
			lines[#lines + 1] = "  - " .. name
		end
		lines[#lines + 1] = "hot-path allowlist (and why):"
		for _, name in ipairs(allow_names) do
			lines[#lines + 1] = ("  - %s: %s"):format(name, HOT_ALLOWLIST[name])
		end
		error(table.concat(lines, "\n"), 0)
	end
	for name in pairs(HOT_ALLOWLIST) do
		if not loaded_seen[name] then
			print("note: allowlisted hot-path module not loaded by this fixture: " .. name)
		end
	end

	local results = {}
	local require_self_by_module = {}
	for i = 1, runs do
		local time_path = base_dir .. ("/startuptime-%d.log"):format(i)
		local args = { "--headless", "-u", init_path, "-i", "NONE", "--startuptime", time_path }
		local res = run_child(child_env(base_dir, "timed"), args, 60000)
		if res.code ~= 0 then
			error(
				("startup-audit: timed run %d failed (code %s, signal %s)\nstdout:\n%s\nstderr:\n%s"):format(
					i,
					tostring(res.code),
					tostring(res.signal),
					res.stdout,
					res.stderr
				),
				0
			)
		end
		check_no_yap_diagnostics(res, "timed run " .. tostring(i))
		local parsed = parse_startuptime(read_file(time_path), init_path)
		results[#results + 1] = parsed
		for _, item in ipairs(parsed.yap_requires) do
			local list = require_self_by_module[item.name]
			if not list then
				list = {}
				require_self_by_module[item.name] = list
			end
			list[#list + 1] = item.self_ms
		end
		print(
			("startup run %d/%d: wrapper self %.3fms, total %.3fms, yap require self %.3fms"):format(
				i,
				runs,
				parsed.wrapper_self,
				parsed.total_startup,
				parsed.yap_require_self
			)
		)
	end

	local self_values, total_values, require_values = {}, {}, {}
	for _, result in ipairs(results) do
		self_values[#self_values + 1] = result.wrapper_self
		total_values[#total_values + 1] = result.total_startup
		require_values[#require_values + 1] = result.yap_require_self
	end
	local self_median, self_min, self_max = median(self_values), min_max(self_values)
	local total_median, total_min, total_max = median(total_values), min_max(total_values)
	local require_median, require_min, require_max = median(require_values), min_max(require_values)

	print(("startup audit summary (%d warm runs, medians):"):format(runs))
	print(
		("  wrapper self:  %.3fms (min %.3f, max %.3f, budget %s)"):format(
			self_median,
			self_min,
			self_max,
			threshold_label(max_self)
		)
	)
	print(
		("  total startup: %.3fms (min %.3f, max %.3f, budget %s)"):format(
			total_median,
			total_min,
			total_max,
			threshold_label(max_total)
		)
	)
	print(
		("  yap requires:  %.3fms (min %.3f, max %.3f, budget %s)"):format(
			require_median,
			require_min,
			require_max,
			threshold_label(max_require)
		)
	)
	local module_names = {}
	for name in pairs(require_self_by_module) do
		module_names[#module_names + 1] = name
	end
	table.sort(module_names)
	local module_parts = {}
	for _, name in ipairs(module_names) do
		module_parts[#module_parts + 1] = ("%s=%.3fms"):format(name, median(require_self_by_module[name]))
	end
	if #module_parts > 0 then
		print("  yap require self by module (medians): " .. table.concat(module_parts, ", "))
	end

	local failures = {}
	if max_self > 0 and self_median > max_self then
		failures[#failures + 1] = ("wrapper self median %.3fms exceeds budget %.3fms"):format(self_median, max_self)
	end
	if max_total > 0 and total_median > max_total then
		failures[#failures + 1] = ("total startup median %.3fms exceeds budget %.3fms"):format(total_median, max_total)
	end
	if max_require > 0 and require_median > max_require then
		failures[#failures + 1] = ("yap require self median %.3fms exceeds budget %.3fms"):format(
			require_median,
			max_require
		)
	end
	if #failures > 0 then
		error("startup audit failed:\n  - " .. table.concat(failures, "\n  - "), 0)
	end
	print("startup audit passed")
end, debug.traceback)

cleanup()
if not ok then
	vim.api.nvim_err_writeln(tostring(err))
	vim.cmd("cq")
end
