--- Startup require-graph and --startuptime regression audit for yap.
--- Run with: nvim -l tests/startup-audit.lua
---
--- The audit is self-contained and offline. It creates a throwaway fixture under
--- /tmp/cache with local eager and lazy plugin specs, runs child headless Neovim
--- processes with isolated XDG directories and a warm vim.loader cache, then checks:
---   1. only the documented hot-path yap modules are loaded at startup
---   2. wrapper self time, total startup and yap require self time stay within
---      conservative budgets (median of several warm fresh processes)
---   3. offline smoke children (not timed, after the fixture) cover failed
---      setup/reload rollback and special-character pack_dir/runtimepath escaping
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
--- Everything else (atomic, manifest, installer, git, lock, semver, commands,
--- path, plan_cold, mainmod, diag, dispatch, ...) belongs off the startup path
--- unless the fixture explicitly needs it.
local HOT_ALLOWLIST = {
	["yap"] = "public setup() shell",
	["yap.spec"] = "spec compilation and validation in setup()",
	["yap.plan"] = "plan builder, startup hooks and trigger registration",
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

local function rtp_escape(path)
	if not path:find("[\\,%[%]{}*?$`]") then
		return path
	end
	return (path:gsub("\\", "\\\\"):gsub("([,%[%]{}*?$`])", "\\%1"))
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
			"          io.write('YAP_AUDIT_MODULE ' .. name .. '\\n')",
			"        end",
			"        io.flush()",
			"      end)",
			"      if not ok then",
			"        io.write('YAP_AUDIT_FAIL ' .. tostring(err) .. '\\n')",
			"        io.flush()",
			"        vim.cmd('cq')",
			"        return",
			"      end",
			"      io.write('YAP_AUDIT_DONE\\n')",
			"      io.flush()",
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

	local function run_smoke_child(label, smoke_init, mode)
		local res = run_child(child_env(base_dir, mode), { "--headless", "-u", smoke_init, "-i", "NONE" }, 60000)
		if res.code ~= 0 then
			error(
				("startup-audit: smoke check %s failed (code %s, signal %s)\nstdout:\n%s\nstderr:\n%s"):format(
					label,
					tostring(res.code),
					tostring(res.signal),
					res.stdout,
					res.stderr
				),
				0
			)
		end
		check_no_yap_diagnostics(res, "smoke check " .. label)
		local done = false
		local fail
		for line in res.stdout:gmatch("[^\r\n]+") do
			if line == "YAP_AUDIT_SMOKE_DONE" then
				done = true
			else
				local f = line:match("^YAP_AUDIT_FAIL (.+)$")
				if f then
					fail = f
				end
			end
		end
		if fail then
			error(("startup-audit: smoke check %s failed: %s"):format(label, fail), 0)
		end
		if not done then
			error(
				("startup-audit: smoke check %s did not complete\nstdout:\n%s\nstderr:\n%s"):format(
					label,
					res.stdout,
					res.stderr
				),
				0
			)
		end
		print("startup audit smoke: " .. label .. " passed")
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

	-- Offline smoke checks for recent regression classes. These run in separate,
	-- non-timed children after the timed fixture so they cannot affect the
	-- require-graph allowlist or timing budgets above.
	local smoke_dir = base_dir .. "/smoke"

	-- 1. Failed setup/reload rollback: old triggers, keymaps, command stubs and
	-- module preloads survive; partially applied new triggers do not leak.
	local rollback_old_dir = smoke_dir .. "/rollback-old-plugin"
	write_file(
		rollback_old_dir .. "/plugin/plugin.lua",
		table.concat({
			"vim.g.audit_rollback_old_plugin = (vim.g.audit_rollback_old_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapAuditRollbackOldCmd', function()",
			"  vim.g.audit_rollback_old_cmd = (vim.g.audit_rollback_old_cmd or 0) + 1",
			"end, { force = true })",
		}, "\n")
	)
	write_file(rollback_old_dir .. "/lua/auditrollbackoldmod.lua", "return { value = 'old' }\n")
	local rollback_bad_dir = smoke_dir .. "/rollback-late-bad-plugin"
	write_file(rollback_bad_dir .. "/plugin/plugin.lua", "error('audit rollback late plugin boom')\n")
	local rollback_old_pack = smoke_dir .. "/rollback-old-pack/pack/yap"
	local rollback_new_pack = smoke_dir .. "/rollback-new-pack/pack/yap"
	local rollback_init = smoke_dir .. "/rollback-init.lua"
	write_file(
		rollback_init,
		table.concat({
			"vim.opt.rtp:prepend(" .. lua_quote(ROOT) .. ")",
			"vim.loader.enable()",
			"vim.opt.swapfile = false",
			"local yap = require('yap')",
			"yap.setup({",
			"  {",
			"    dir = " .. lua_quote(rollback_old_dir) .. ",",
			"    name = 'audit-rollback-old',",
			"    cmd = 'YapAuditRollbackOldCmd',",
			"    keys = { '<F5>' },",
			"    event = 'User YapAuditRollbackOldEvent',",
			"    module = 'auditrollbackoldmod',",
			"    config = function() vim.g.audit_rollback_old_config = (vim.g.audit_rollback_old_config or 0) + 1 end,",
			"  },",
			"}, { pack_dir = " .. lua_quote(rollback_old_pack) .. " })",
			"vim.api.nvim_create_autocmd('VimEnter', {",
			"  once = true,",
			"  callback = function()",
			"    local ok, err = pcall(function()",
			"      vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"      local old_preload = package.preload.auditrollbackoldmod",
			"      assert(vim.fn.maparg('<F5>', 'n') ~= '', 'old keymap missing before failed reload')",
			"      assert(old_preload ~= nil, 'old module preload missing before failed reload')",
			"      assert(vim.fn.exists(':YapAuditRollbackOldCmd') == 2, 'old command stub missing before failed reload')",
			"      local old_compiled = yap.get_compiled()",
			"      local old_packpath = vim.o.packpath",
			"      local old_rtp = vim.o.runtimepath",
			"      local ok_bad, err_bad = pcall(yap.setup, {",
			"        { dir = "
				.. lua_quote(rollback_old_dir)
				.. ", name = 'audit-rollback-new', module = 'auditrollbacknewmod', event = 'User YapAuditRollbackNewEvent', keys = { { '<F6>', rhs = '<Nop>', replace_keycodes = true } } },",
			"      }, { pack_dir = " .. lua_quote(rollback_new_pack) .. " })",
			"      assert(not ok_bad, 'late plan failure accepted')",
			"      assert(tostring(err_bad):find('load plan', 1, true), tostring(err_bad))",
			"      assert(vim.o.packpath == old_packpath, 'failed reload changed packpath')",
			"      assert(vim.o.runtimepath == old_rtp, 'failed reload changed runtimepath')",
			"      assert(vim.fn.maparg('<F5>', 'n') ~= '', 'old keymap lost on failed reload')",
			"      assert(vim.fn.maparg('<F6>', 'n') == '', 'new keymap leaked after failed reload')",
			"      assert(package.preload.auditrollbackoldmod == old_preload, 'old module preload changed on failed reload')",
			"      assert(package.preload.auditrollbacknewmod == nil, 'new module preload leaked after failed reload')",
			"      assert(vim.fn.exists(':YapAuditRollbackOldCmd') == 2, 'old command stub lost on failed reload')",
			"      assert(yap.get_compiled() == old_compiled, 'last plan replaced on failed reload')",
			"      vim.bo.filetype = 'lua'",
			"      local ok_late, err_late = pcall(yap.setup, {",
			"        { dir = "
				.. lua_quote(rollback_bad_dir)
				.. ", name = 'audit-rollback-late-bad', ft = 'lua', module = 'auditrollbackoldmod', event = 'User YapAuditRollbackLateEvent', keys = { '<F7>' } },",
			"      }, { pack_dir = " .. lua_quote(rollback_new_pack) .. " })",
			"      assert(not ok_late and tostring(err_late):find('audit rollback late plugin boom', 1, true), tostring(err_late))",
			"      assert(vim.o.packpath == old_packpath, 'late failure changed packpath')",
			"      assert(vim.o.runtimepath == old_rtp, 'late failure changed runtimepath')",
			"      assert(vim.fn.maparg('<F5>', 'n') ~= '', 'old keymap lost on late failure')",
			"      assert(vim.fn.maparg('<F7>', 'n') == '', 'new keymap leaked after late failure')",
			"      assert(package.preload.auditrollbackoldmod == old_preload, 'old module preload changed on late failure')",
			"      assert(vim.fn.exists(':YapAuditRollbackOldCmd') == 2, 'old command stub lost on late failure')",
			"      assert(yap.get_compiled() == old_compiled, 'last plan replaced on late failure')",
			"      vim.api.nvim_exec_autocmds('User', { pattern = 'YapAuditRollbackNewEvent' })",
			"      vim.api.nvim_exec_autocmds('User', { pattern = 'YapAuditRollbackLateEvent' })",
			"      assert(vim.g.audit_rollback_old_plugin == nil, 'failed reload leaked a new event trigger')",
			"      vim.api.nvim_exec_autocmds('User', { pattern = 'YapAuditRollbackOldEvent' })",
			"      assert(vim.g.audit_rollback_old_plugin == 1, 'old event trigger lost: ' .. tostring(vim.g.audit_rollback_old_plugin))",
			"      assert(vim.g.audit_rollback_old_config == 1, 'old config did not run: ' .. tostring(vim.g.audit_rollback_old_config))",
			"      vim.cmd('YapAuditRollbackOldCmd')",
			"      assert(vim.g.audit_rollback_old_cmd == 1, 'old command route lost: ' .. tostring(vim.g.audit_rollback_old_cmd))",
			"      vim.api.nvim_exec_autocmds('User', { pattern = 'YapAuditRollbackNewEvent' })",
			"      vim.api.nvim_exec_autocmds('User', { pattern = 'YapAuditRollbackLateEvent' })",
			"      assert(vim.g.audit_rollback_old_plugin == 1, 'new event trigger leaked after failed reload')",
			"    end)",
			"    if not ok then",
			"      io.write('YAP_AUDIT_FAIL ' .. tostring(err) .. '\\n')",
			"      io.flush()",
			"      vim.cmd('cq')",
			"      return",
			"    end",
			"    io.write('YAP_AUDIT_SMOKE_DONE\\n')",
			"    io.flush()",
			"    vim.cmd('qa!')",
			"  end,",
			"})",
			"",
		}, "\n")
	)
	run_smoke_child("failed reload/setup rollback", rollback_init, "rollback")

	-- 2. Special-character pack_dir / runtimepath escaping: a managed package
	-- under a comma/$/glob pack_dir and a local plugin under such a path both
	-- load, and option strings keep exactly one escaped entry per path.
	local special_root = smoke_dir .. "/special,weird$HOME#%[]{}*?"
	local special_pack_dir = special_root .. "/pack/yap"
	local special_managed_dir = special_pack_dir .. "/start/audit-special"
	local special_local_dir = special_root .. "/local-plugin"
	write_file(
		special_managed_dir .. "/plugin/plugin.lua",
		"vim.g.audit_special_managed_plugin = (vim.g.audit_special_managed_plugin or 0) + 1\n"
	)
	write_file(
		special_managed_dir .. "/after/plugin/plugin.lua",
		"vim.g.audit_special_managed_after = (vim.g.audit_special_managed_after or 0) + 1\n"
	)
	write_file(special_managed_dir .. "/lua/auditspecialmod.lua", "return { value = 'managed-ok' }\n")
	write_file(
		special_local_dir .. "/plugin/plugin.lua",
		"vim.g.audit_special_local_plugin = (vim.g.audit_special_local_plugin or 0) + 1\n"
	)
	write_file(
		special_local_dir .. "/after/plugin/plugin.lua",
		"vim.g.audit_special_local_after = (vim.g.audit_special_local_after or 0) + 1\n"
	)
	write_file(special_local_dir .. "/lua/auditspeciallocalmod.lua", "return { value = 'local-ok' }\n")
	local special_site = dirname(dirname(special_pack_dir))
	local escaped_special_site = rtp_escape(special_site)
	local escaped_special_local_dir = rtp_escape(special_local_dir)
	local escaped_special_local_after = rtp_escape(special_local_dir .. "/after")
	local escaped_special_managed_dir = rtp_escape(special_managed_dir)
	local escaped_special_managed_after = rtp_escape(special_managed_dir .. "/after")
	local special_init = smoke_dir .. "/special-init.lua"
	-- Keep vim.loader's cache_loader out of this smoke: its runtimepath lookup does not resolve modules under
	-- escaped special-character paths, which is outside yap's escaping contract.
	write_file(
		special_init,
		table.concat({
			"vim.opt.rtp:prepend(" .. lua_quote(ROOT) .. ")",
			"vim.opt.swapfile = false",
			"local yap = require('yap')",
			"yap.setup({",
			"  {",
			"    dir = " .. lua_quote(special_local_dir) .. ",",
			"    name = 'audit-special-local',",
			"    config = function() vim.g.audit_special_local_config = require('auditspeciallocalmod').value end,",
			"  },",
			"  {",
			"    url = 'https://example.invalid/audit-special',",
			"    name = 'audit-special',",
			"    config = function() vim.g.audit_special_managed_config = require('auditspecialmod').value end,",
			"  },",
			"}, { pack_dir = " .. lua_quote(special_pack_dir) .. " })",
			"local packpath_before_reload = vim.o.packpath",
			"local rtp_before_reload = vim.o.runtimepath",
			"yap.reload()",
			"local packpath_after_reload = vim.o.packpath",
			"local rtp_after_reload = vim.o.runtimepath",
			"vim.api.nvim_create_autocmd('VimEnter', {",
			"  once = true,",
			"  callback = function()",
			"    local ok, err = pcall(function()",
			"      assert(packpath_before_reload == packpath_after_reload, 'reload changed escaped packpath')",
			"      assert(rtp_before_reload == rtp_after_reload, 'reload changed escaped runtimepath')",
			"      local function escaped_once(value, escaped, label)",
			"        local count, pos = 0, 1",
			"        while true do",
			"          local first = value:find(escaped, pos, true)",
			"          if not first then break end",
			"          local before = first > 1 and value:sub(first - 1, first - 1) or ''",
			"          local after = first + #escaped <= #value and value:sub(first + #escaped, first + #escaped) or ''",
			"          if (first == 1 or before == ',') and (after == '' or after == ',') then count = count + 1 end",
			"          pos = first + 1",
			"        end",
			"        assert(count == 1, label .. ' expected one escaped entry, found ' .. count .. ': ' .. escaped)",
			"      end",
			"      local function literal_once(list, path, label)",
			"        local count = 0",
			"        for _, entry in ipairs(list) do if entry == path then count = count + 1 end end",
			"        assert(count == 1, label .. ' expected one literal entry, found ' .. count .. ': ' .. path)",
			"      end",
			"      escaped_once(vim.o.packpath, " .. lua_quote(escaped_special_site) .. ", 'packpath')",
			"      escaped_once(vim.o.runtimepath, " .. lua_quote(escaped_special_local_dir) .. ", 'runtimepath')",
			"      escaped_once(vim.o.runtimepath, " .. lua_quote(escaped_special_local_after) .. ", 'runtimepath')",
			"      local runtime_paths = vim.api.nvim_list_runtime_paths()",
			"      literal_once(runtime_paths, " .. lua_quote(special_local_dir) .. ", 'runtimepath')",
			"      literal_once(runtime_paths, " .. lua_quote(special_local_dir .. "/after") .. ", 'runtimepath')",
			"      assert(vim.g.audit_special_local_plugin == 1, 'special local plugin count ' .. tostring(vim.g.audit_special_local_plugin))",
			"      assert(vim.g.audit_special_local_after == 1, 'special local after count ' .. tostring(vim.g.audit_special_local_after))",
			"      assert(vim.g.audit_special_local_config == 'local-ok', 'special local config ' .. tostring(vim.g.audit_special_local_config))",
			"      assert(vim.g.audit_special_managed_plugin == 1, 'special managed plugin count ' .. tostring(vim.g.audit_special_managed_plugin))",
			"      assert(vim.g.audit_special_managed_after == 1, 'special managed after count ' .. tostring(vim.g.audit_special_managed_after))",
			"      assert(vim.g.audit_special_managed_config == 'managed-ok', 'special managed config ' .. tostring(vim.g.audit_special_managed_config))",
			"      escaped_once(vim.o.runtimepath, " .. lua_quote(escaped_special_managed_dir) .. ", 'runtimepath')",
			"      escaped_once(vim.o.runtimepath, " .. lua_quote(escaped_special_managed_after) .. ", 'runtimepath')",
			"      runtime_paths = vim.api.nvim_list_runtime_paths()",
			"      literal_once(runtime_paths, " .. lua_quote(special_managed_dir) .. ", 'runtimepath')",
			"      literal_once(runtime_paths, " .. lua_quote(special_managed_dir .. "/after") .. ", 'runtimepath')",
			"    end)",
			"    if not ok then",
			"      io.write('YAP_AUDIT_FAIL ' .. tostring(err) .. '\\n')",
			"      io.flush()",
			"      vim.cmd('cq')",
			"      return",
			"    end",
			"    io.write('YAP_AUDIT_SMOKE_DONE\\n')",
			"    io.flush()",
			"    vim.cmd('qa!')",
			"  end,",
			"})",
			"",
		}, "\n")
	)
	run_smoke_child("special-character pack_dir/runtimepath escaping", special_init, "special")

	print("startup audit passed")
end, debug.traceback)

cleanup()
if not ok then
	vim.api.nvim_err_writeln(tostring(err))
	vim.cmd("cq")
end
