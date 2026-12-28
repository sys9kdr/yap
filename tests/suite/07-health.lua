--# selene: allow(undefined_variable)
-- Concatenated with tests/suite/*.lua into one chunk by tests/run.lua; helpers share lexical scope.
---------------------------------------------------------------------------
-- Health check rendering and :checkhealth integration
---------------------------------------------------------------------------

local function capture_health(fn)
	local original = vim.health
	local calls = {}
	local function recorder(kind)
		return function(msg, advice)
			calls[#calls + 1] = { kind = kind, msg = msg, advice = advice }
		end
	end
	vim.health = {
		start = recorder("start"),
		info = recorder("info"),
		ok = recorder("ok"),
		warn = recorder("warn"),
		error = recorder("error"),
	}
	local ok, err = pcall(fn)
	vim.health = original
	if not ok then
		error(err, 0)
	end
	return calls
end

local function health_call(calls, kind, text)
	for _, call in ipairs(calls) do
		if (kind == nil or call.kind == kind) and (text == nil or tostring(call.msg):find(text, 1, true)) then
			return call
		end
	end
	return nil
end

local function health_advice(call)
	if type(call.advice) == "table" then
		return table.concat(call.advice, "\n")
	end
	return tostring(call.advice or "")
end

local function fake_yap(status)
	return {
		get_compiled = function()
			return {}
		end,
		status = function()
			return status
		end,
	}
end

test("health: reports setup, paths, healthy plugins and self status", function()
	local pack_dir = vim.fs.joinpath(new_dir("health-ok"), "pack", "yap")
	vim.fn.mkdir(pack_dir, "p")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	write(lock_path, '{"version":1,"plugins":{}}\n')
	local status = {
		pack_dir = pack_dir,
		lock_path = lock_path,
		plugins = {
			{
				id = "alpha",
				kind = "start",
				state = "ok",
				dir = vim.fs.joinpath(pack_dir, "start/alpha"),
				rev = "aaaaaaaa1111",
				locked_rev = "aaaaaaaa1111",
			},
			{ id = "local", kind = "local", state = "local", dir = "/tmp/local" },
		},
		stale = {},
		warnings = {},
		self = {
			state = "up-to-date",
			branch = "main",
			rev = "1234567890abcdef",
			remote_rev = "1234567890abcdef",
		},
		summary = { total = 2, installed = 2, missing = 0, mismatch = 0, errors = 0, stale = 0, warnings = 0 },
	}
	local calls = capture_health(function()
		require("yap.health").check(fake_yap(status))
	end)
	assert(calls[1].kind == "start" and calls[1].msg == "yap", vim.inspect(calls[1]))
	assert(
		health_call(calls, "ok", "yap.setup() has been called (2 declared plugin(s))"),
		"setup line missing: " .. vim.inspect(calls)
	)
	assert(health_call(calls, "info", "package root: " .. pack_dir), "package root missing: " .. vim.inspect(calls))
	assert(
		health_call(calls, "info", "lockfile: " .. lock_path .. " (present)"),
		"lockfile line missing: " .. vim.inspect(calls)
	)
	assert(
		health_call(calls, "ok", "all 2 declared plugin(s) are installed and consistent"),
		"plugin ok line missing: " .. vim.inspect(calls)
	)
	assert(
		health_call(calls, "ok", "manifest and package directories are healthy"),
		"manifest ok line missing: " .. vim.inspect(calls)
	)
	local self_call = health_call(calls, "ok", "yap self-update: up-to-date")
	assert(
		self_call
			and self_call.msg:find("branch main", 1, true)
			and self_call.msg:find("head 12345678", 1, true)
			and self_call.msg:find("remote 12345678", 1, true),
		"self ok line missing details: " .. vim.inspect(self_call)
	)
	for _, call in ipairs(calls) do
		assert(call.kind ~= "warn" and call.kind ~= "error", "unexpected health issue: " .. vim.inspect(call))
	end

	local missing_lock_calls = capture_health(function()
		require("yap.health").check(fake_yap({
			pack_dir = pack_dir,
			lock_path = vim.fs.joinpath(pack_dir, "missing-lock.json"),
			plugins = {},
			stale = {},
			warnings = {},
			summary = { total = 0 },
		}))
	end)
	assert(
		health_call(missing_lock_calls, "info", "missing-lock.json (not created yet)"),
		"missing lockfile state not reported: " .. vim.inspect(missing_lock_calls)
	)
	assert(health_call(missing_lock_calls, "ok", "no plugins declared"), vim.inspect(missing_lock_calls))
	assert(
		health_call(missing_lock_calls, "info", "yap self-update: not detected"),
		"missing self info not reported: " .. vim.inspect(missing_lock_calls)
	)
end)

test("health: renders unhealthy plugin states, stale locks, warnings and behind self state", function()
	local status = {
		plugins = {
			{
				id = "broken",
				kind = "start",
				state = "error",
				dir = "/tmp/broken",
				error = "not a git checkout",
			},
			{ id = "missing", kind = "start", state = "missing", dir = "/tmp/missing" },
			{ id = "gone-local", kind = "local", state = "missing", dir = "/tmp/gone-local" },
			{
				id = "mismatch",
				kind = "opt",
				state = "mismatch",
				dir = "/tmp/mismatch",
				error = "lock source a does not match declared source b",
			},
			{ id = "extra", kind = "start", state = "unmanaged", dir = "/tmp/extra" },
			{ id = "unlocked", kind = "start", state = "unlocked", dir = "/tmp/unlocked" },
		},
		missing = { "missing", "gone-local" },
		mismatch = { "mismatch" },
		errors = { "broken" },
		unmanaged = { "extra", "unlocked" },
		stale = { { id = "ghost", src = "https://example.invalid/ghost", rev = "deadbeef1234" } },
		warnings = {
			{ kind = "manifest-missing", path = "/tmp/manifest", message = "manifest is missing" },
			{ kind = "manifest-invalid", path = "/tmp/manifest", message = "manifest is invalid or unreadable" },
			{
				kind = "manifest-stale",
				id = "extra",
				path = "/tmp/extra",
				message = "installed plugin extra is missing from the manifest",
			},
			{
				kind = "temp-leftover",
				id = "alpha",
				path = "/tmp/alpha.yap-tmp-1-1",
				message = "leftover temporary directory for alpha",
			},
			{
				kind = "backup-leftover",
				id = "alpha",
				path = "/tmp/alpha.yap-old-1-1",
				message = "leftover backup directory for alpha",
			},
			{
				kind = "orphan-dir",
				id = "stray",
				path = "/tmp/stray",
				message = "package directory stray is neither declared nor recorded in the lockfile",
			},
		},
		self = {
			state = "behind",
			branch = "main",
			rev = "aaaaaaaa1111",
			remote_rev = "bbbbbbbb2222",
		},
		summary = {
			total = 6,
			installed = 3,
			missing = 2,
			mismatch = 1,
			errors = 1,
			stale = 1,
			warnings = 6,
		},
	}
	local calls = capture_health(function()
		require("yap.health").check(fake_yap(status))
	end)

	local broken = health_call(calls, "error", "broken (start): error — not a git checkout")
	assert(broken and health_advice(broken):find("Inspect the checkout", 1, true), vim.inspect(broken))
	local missing = health_call(calls, "warn", "missing (start): missing")
	assert(
		missing and missing.msg:find("/tmp/missing", 1, true) and health_advice(missing):find(":YapSync", 1, true),
		vim.inspect(missing)
	)
	local gone_local = health_call(calls, "warn", "gone-local (local): missing")
	assert(
		gone_local and health_advice(gone_local):find("Restore the local plugin directory", 1, true),
		vim.inspect(gone_local)
	)
	local mismatch = health_call(calls, "warn", "mismatch (opt): mismatch — lock source a does not match")
	assert(mismatch and health_advice(mismatch):find(":YapUpdate", 1, true), vim.inspect(mismatch))
	local extra = health_call(calls, "warn", "extra (start): unmanaged")
	assert(extra and health_advice(extra):find(":YapSync", 1, true), vim.inspect(extra))
	assert(health_call(calls, "warn", "unlocked (start): unlocked"), vim.inspect(calls))

	local summary = health_call(calls, "info", "plugins: 6 declared, 3 installed, 2 missing, 1 mismatch")
	assert(
		summary
			and summary.msg:find("2 unmanaged", 1, true)
			and summary.msg:find("1 errors", 1, true)
			and summary.msg:find("1 stale lock entries", 1, true),
		"summary counts missing: " .. vim.inspect(summary)
	)
	local stale = health_call(calls, "warn", "stale lock entry: ghost")
	assert(
		stale and stale.msg:find("rev deadbeef", 1, true) and health_advice(stale):find(":YapClean!", 1, true),
		vim.inspect(stale)
	)

	for _, kind in ipairs({
		"manifest-missing",
		"manifest-invalid",
		"manifest-stale",
		"temp-leftover",
		"backup-leftover",
		"orphan-dir",
	}) do
		assert(health_call(calls, "warn", "[" .. kind .. "]"), "missing health warning for " .. kind)
	end
	local manifest_missing = health_call(calls, "warn", "[manifest-missing]")
	assert(health_advice(manifest_missing):find(":YapSync", 1, true), vim.inspect(manifest_missing))
	local temp = health_call(calls, "warn", "[temp-leftover]")
	assert(health_advice(temp):find(":YapUpdate", 1, true), vim.inspect(temp))

	local self = health_call(calls, "warn", "yap self-update: behind")
	assert(
		self
			and self.msg:find("branch main", 1, true)
			and self.msg:find("head aaaaaaaa", 1, true)
			and self.msg:find("remote bbbbbbbb", 1, true)
			and health_advice(self):find("self = true", 1, true),
		vim.inspect(self)
	)
	assert(not health_call(calls, "ok", "all 6 declared plugin(s)"), "healthy plugin claim: " .. vim.inspect(calls))
	assert(not health_call(calls, "ok", "manifest and package directories"), vim.inspect(calls))
end)

test("health: classifies self-update states as info or error", function()
	local function self_calls(self_info)
		return capture_health(function()
			require("yap.health").check(fake_yap({
				plugins = {},
				stale = {},
				warnings = {},
				self = self_info,
				summary = { total = 0 },
			}))
		end)
	end

	local error_calls = self_calls({ state = "error", error = "unreadable HEAD" })
	local self_error = health_call(error_calls, "error", "yap self-update: error — unreadable HEAD")
	assert(self_error, "self error not reported: " .. vim.inspect(error_calls))

	for _, state in ipairs({ "dirty", "off-branch", "ahead", "diverged", "no-remote-ref" }) do
		local calls = self_calls({ state = state, branch = "feature" })
		local call = health_call(calls, "info", "yap self-update: " .. state)
		assert(call, state .. " not reported as info: " .. vim.inspect(calls))
		assert(call.msg:find("branch feature", 1, true), state .. " details missing: " .. vim.inspect(call))
		assert(not health_call(calls, "warn", nil), state .. " unexpectedly warned: " .. vim.inspect(calls))
		assert(not health_call(calls, "error", nil), state .. " unexpectedly errored: " .. vim.inspect(calls))
	end
end)

test("health: reports missing setup and status failures", function()
	local status_called = false
	local calls = capture_health(function()
		require("yap.health").check({
			get_compiled = function()
				return nil
			end,
			status = function()
				status_called = true
				return {}
			end,
		})
	end)
	assert(not status_called, "status should not be called before setup")
	assert(health_call(calls, "start", "yap"), vim.inspect(calls))
	local warn = health_call(calls, "warn", "yap.setup() has not been called")
	assert(warn and health_advice(warn):find("setup(", 1, true), vim.inspect(warn))

	local failed_calls = capture_health(function()
		require("yap.health").check({
			get_compiled = function()
				return {}
			end,
			status = function()
				error("invalid lockfile /tmp/yap-lock.json: broken", 0)
			end,
		})
	end)
	local status_error = health_call(failed_calls, "error", "yap.status() failed: invalid lockfile")
	assert(
		status_error and health_advice(status_error):find("lockfile", 1, true),
		"status failure not reported: " .. vim.inspect(failed_calls)
	)

	local compile_calls = capture_health(function()
		require("yap.health").check({
			get_compiled = function()
				error("compile exploded", 0)
			end,
			status = function()
				return {}
			end,
		})
	end)
	assert(
		health_call(compile_calls, "error", "yap.get_compiled() failed: compile exploded"),
		"get_compiled failure not reported: " .. vim.inspect(compile_calls)
	)
end)

test("health: :checkhealth yap discovers and renders the report", function()
	local pack_dir = vim.fs.joinpath(new_dir("pack-health-integration"), "pack", "yap")
	run_child(
		"health-checkhealth",
		("yap.setup({ { url = 'https://example.invalid/demo', name = 'demo' } }, { pack_dir = %q })"):format(pack_dir),
		table.concat({
			"local api = require('yap')",
			"local status = api.status()",
			"assert(status.pack_dir == " .. string.format("%q", pack_dir) .. ", 'status missing pack_dir')",
			"assert(status.lock_path == "
				.. string.format("%q", vim.fs.joinpath(pack_dir, "yap-lock.json"))
				.. ", 'status missing lock_path')",
			"vim.cmd('checkhealth yap')",
			"local report = nil",
			"local done = vim.wait(5000, function()",
			"  for _, buf in ipairs(vim.api.nvim_list_bufs()) do",
			"    if vim.fn.bufname(buf) == 'health://' then",
			"      local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\\n')",
			"      if text:find('yap ~', 1, true) and text:find('yap.setup() has been called', 1, true) then",
			"        report = text",
			"        return true",
			"      end",
			"    end",
			"  end",
			"  return false",
			"end, 20)",
			"assert(done and report, 'checkhealth report did not render')",
			"assert(report:find('package root: ' .. " .. string.format("%q", pack_dir) .. ", 1, true), report)",
			"assert(report:find('demo (start): missing', 1, true), report)",
			"assert(report:find('manifest-missing', 1, true), report)",
		}, "\n")
	)
end)
