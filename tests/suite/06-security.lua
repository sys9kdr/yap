--# selene: allow(undefined_variable)
-- Concatenated with tests/suite/*.lua into one chunk by tests/run.lua; helpers share lexical scope.
---------------------------------------------------------------------------
-- P0 data-loss / security regressions
---------------------------------------------------------------------------

test("lockfile: unsafe ids and malformed entries are rejected; clean cannot escape", function()
	local root = new_dir("lock-safety-root")
	local pack_dir = vim.fs.joinpath(root, "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local locklib = require("yap.lock")
	local victim = vim.fs.joinpath(root, "victim")
	write(vim.fs.joinpath(victim, "marker"), "keep")
	write(lock_path, vim.json.encode({ version = 1, plugins = { ["../../../victim"] = { src = "x" } } }))
	local ok, err = pcall(locklib.read, lock_path)
	assert(not ok and tostring(err):find("invalid lockfile"), tostring(err))

	local local_dir = new_dir("lock-safety-local")
	local opts = setup_opts(pack_dir)
	yap.setup({ { dir = local_dir, name = "safe-local" } }, opts)
	local clean_ok, clean_err = pcall(yap.clean)
	assert(not clean_ok and tostring(clean_err):find("invalid lockfile"), tostring(clean_err))
	assert(read(vim.fs.joinpath(victim, "marker")) == "keep", "clean escaped pack_dir")

	for _, id in ipairs({ "", ".", "..", "a/b", "a\\b", "foo.yap-tmp-1-2", "foo.yap-old-1-2" }) do
		write(lock_path, vim.json.encode({ version = 1, plugins = { [id] = { src = "x" } } }))
		local bad_ok, bad_err = pcall(locklib.read, lock_path)
		assert(not bad_ok and tostring(bad_err):find("invalid lockfile"), id .. ": " .. tostring(bad_err))
	end
	for _, raw in ipairs({
		'{"version":1,"plugins":{"demo":true}}',
		'{"version":1,"plugins":{"demo":{"rev":123}}}',
		'{"version":1,"plugins":{"demo":{"pin":"yes"}}}',
		"[]",
		'[{"version":1,"plugins":{}}]',
		'{"version":2,"plugins":{}}',
		'{"version":"1","plugins":{}}',
		'{"version":1,"plugins":{"demo":{"src":"x","rev":""}}}',
		'{"version":1,"plugins":{"demo":{"src":"x","rev":"nothex"}}}',
		'{"version":1,"plugins":{"demo":{"src":"x","rev":"abc xyz"}}}',
	}) do
		write(lock_path, raw)
		local bad_ok, bad_err = pcall(locklib.read, lock_path)
		assert(not bad_ok and tostring(bad_err):find("invalid lockfile"), raw .. ": " .. tostring(bad_err))
	end
	write(lock_path, '{"version":1,"plugins":{"demo":{"src":"x","rev":null}}}')
	local parsed = locklib.read(lock_path)
	assert(parsed.plugins.demo.src == "x" and parsed.plugins.demo.rev == nil, vim.inspect(parsed))
end)

test("installer: generated temp names and crash backups are handled without touching foreign dirs", function()
	local repo = make_repo("temp-recovery", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-temp-recovery"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", lazy = true } }, opts)
	assert(yap.sync().installed[1] == "demo", "initial install failed")
	local dir = vim.fs.joinpath(pack_dir, "opt/demo")

	local foreign_tmp = vim.fs.joinpath(pack_dir, "start/foreign.yap-tmp-keep")
	local foreign_old = vim.fs.joinpath(pack_dir, "start/foreign.yap-old-keep")
	write(vim.fs.joinpath(foreign_tmp, "marker"), "keep tmp")
	write(vim.fs.joinpath(foreign_old, "marker"), "keep old")

	-- Simulate a crash after old -> backup but before temp -> dest.
	local dead = dead_pid()
	local backup = dir .. ".yap-old-" .. dead .. "-1"
	local temp = dir .. ".yap-tmp-" .. dead .. "-2"
	write(vim.fs.joinpath(temp, "partial"), "incomplete")
	vim.fn.rename(dir, backup)
	yap.setup({ { url = "file://" .. repo, name = "demo", lazy = true } }, opts)
	local report = yap.sync({ offline = true })
	assert(#report.failed == 0, vim.inspect(report))
	assert(vim.fn.isdirectory(dir) == 1, "crash backup was not restored")
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("one"), "restored checkout lost content")
	assert(vim.fn.isdirectory(backup) == 0 and vim.fn.isdirectory(temp) == 0, "temp/backup left behind")
	assert(read(vim.fs.joinpath(foreign_tmp, "marker")) == "keep tmp", "foreign .yap-tmp- dir was deleted")
	assert(read(vim.fs.joinpath(foreign_old, "marker")) == "keep old", "foreign .yap-old- dir was deleted")
end)

test("installer: clean_temps skips other live process temp and backup dirs", function()
	local repo = make_repo("temp-live", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-temp-live"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", lazy = true } }, opts)
	assert(yap.sync().installed[1] == "demo", "initial install failed")
	local dir = vim.fs.joinpath(pack_dir, "opt", "demo")

	local exited = false
	local handle, pid = vim.uv.spawn("sleep", { args = { "30" } }, function()
		exited = true
	end)
	assert(handle and type(pid) == "number", tostring(pid))
	local ok, err = pcall(function()
		local live_tmp = dir .. ".yap-tmp-" .. pid .. "-1"
		local live_old = dir .. ".yap-old-" .. pid .. "-1"
		local dead = dead_pid()
		local dead_tmp = dir .. ".yap-tmp-" .. dead .. "-1"
		local dead_old = dir .. ".yap-old-" .. dead .. "-1"
		local own_tmp = dir .. ".yap-tmp-" .. vim.uv.os_getpid() .. "-1"
		local ghost = vim.fs.joinpath(pack_dir, "opt", "ghost")
		local ghost_old = ghost .. ".yap-old-" .. pid .. "-1"
		for _, path in ipairs({ live_tmp, live_old, dead_tmp, dead_old, own_tmp, ghost_old }) do
			write(vim.fs.joinpath(path, "marker"), path)
		end

		local first = yap.sync({ offline = true })
		assert(#first.failed == 0, vim.inspect(first))
		assert(vim.fn.isdirectory(live_tmp) == 1 and vim.fn.isdirectory(live_old) == 1, "live process dirs deleted")
		assert(vim.fn.isdirectory(ghost_old) == 1 and vim.fn.isdirectory(ghost) == 0, "live backup restored/removed")
		assert(vim.fn.isdirectory(dead_tmp) == 0 and vim.fn.isdirectory(dead_old) == 0, "dead process dirs left")
		assert(vim.fn.isdirectory(own_tmp) == 0, "own stale temp left behind")

		assert(vim.uv.kill(pid, 15) == 0, "could not stop helper process")
		assert(
			vim.wait(2000, function()
				return exited
			end, 10),
			"helper process did not exit"
		)
		handle:close()
		handle = nil
		write(vim.fs.joinpath(ghost, "marker"), "keep")

		local second = yap.sync({ offline = true })
		assert(#second.failed == 0, vim.inspect(second))
		assert(vim.fn.isdirectory(live_tmp) == 0 and vim.fn.isdirectory(live_old) == 0, "dead pid dirs left")
		assert(vim.fn.isdirectory(ghost_old) == 0, "dead pid backup left behind")
		assert(read(vim.fs.joinpath(ghost, "marker")) == "keep", "clean_temps touched destination dir")
	end)
	if handle then
		vim.uv.kill(pid, 9)
		pcall(handle.close, handle)
	end
	if not ok then
		error(err, 0)
	end
end)

test("installer: update recovers crash backups with highest numeric suffix and preserves live pids", function()
	local repo = make_repo("update-clean-temps", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-update-clean-temps"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo
	yap.setup({ { url = url, name = "demo", lazy = true } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local dir = vim.fs.joinpath(pack_dir, "opt", "demo")
	local dead = dead_pid()
	local backup9 = dir .. ".yap-old-" .. dead .. "-9"
	local backup10 = dir .. ".yap-old-" .. dead .. "-10"
	sh({ "cp", "-a", dir, backup9 })
	sh({ "cp", "-a", dir, backup10 })
	write(vim.fs.joinpath(backup9, "which"), "nine")
	write(vim.fs.joinpath(backup10, "which"), "ten")
	vim.fn.delete(dir, "rf")
	local restored = yap.update(nil, { force = true, offline = true, self = false })
	assert(#restored.failed == 0, vim.inspect(restored))
	assert(
		read(vim.fs.joinpath(dir, "which")) == "ten",
		"update restored lexicographic backup instead of highest numeric suffix"
	)
	assert(vim.fn.isdirectory(backup9) == 0 and vim.fn.isdirectory(backup10) == 0, "update left backups behind")

	local exited = false
	local handle, pid = vim.uv.spawn("sleep", { args = { "30" } }, function()
		exited = true
	end)
	assert(handle and type(pid) == "number", tostring(pid))
	local ok, err = pcall(function()
		local live_tmp = dir .. ".yap-tmp-" .. pid .. "-1"
		local live_old = dir .. ".yap-old-" .. pid .. "-1"
		write(vim.fs.joinpath(live_tmp, "marker"), "live tmp")
		write(vim.fs.joinpath(live_old, "marker"), "live old")
		local report = yap.update(nil, { force = true, offline = true, self = false })
		assert(#report.failed == 0, vim.inspect(report))
		assert(
			vim.fn.isdirectory(live_tmp) == 1 and vim.fn.isdirectory(live_old) == 1,
			"update deleted live process temp/backup dirs"
		)
		assert(vim.uv.kill(pid, 15) == 0, "could not stop helper process")
		assert(
			vim.wait(2000, function()
				return exited
			end, 10),
			"helper process did not exit"
		)
		handle:close()
		handle = nil
	end)
	if handle then
		vim.uv.kill(pid, 9)
		pcall(handle.close, handle)
	end
	if not ok then
		error(err, 0)
	end
end)

test("installer: foreign non-git paths and unmanaged relocations are protected", function()
	local repo = make_repo("foreign-protect", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-foreign-protect"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local foreign = vim.fs.joinpath(pack_dir, "start/foreign-plugin")
	write(vim.fs.joinpath(foreign, "marker"), "keep")
	yap.setup({ { url = "file://" .. repo, name = "foreign-plugin" } }, opts)
	local report = yap.sync()
	assert(#report.failed == 1 and #report.installed == 0, vim.inspect(report))
	assert(read(vim.fs.joinpath(foreign, "marker")) == "keep", "sync replaced a foreign directory")
	local updated = yap.update(nil, { force = true, self = false })
	assert(#updated.failed == 1 and #updated.installed == 0, vim.inspect(updated))
	assert(read(vim.fs.joinpath(foreign, "marker")) == "keep", "update replaced a foreign directory")

	local relocated = vim.fs.joinpath(pack_dir, "start/unmanaged-reloc")
	sh({ "git", "clone", "-q", repo, relocated })
	yap.setup({ { url = "file://" .. repo, name = "unmanaged-reloc", lazy = true } }, opts)
	report = yap.sync()
	assert(#report.failed == 1, vim.inspect(report))
	assert(vim.fn.isdirectory(relocated) == 1, "sync moved an unmanaged checkout")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "opt/unmanaged-reloc")) == 0, "sync adopted unmanaged checkout")
end)

test("installer: update and source-switch sync preserve foreign repos at the other package kind", function()
	local repo_a = make_repo("foreign-other-a", {
		{ tag = "v1.0.0", value = "alpha" },
		{ tag = "v1.1.0", value = "beta" },
	})
	local repo_b = make_repo("foreign-other-b", { { tag = "v1.0.0", value = "gamma" } })
	local foreign_src = make_repo("foreign-other-src", { { tag = "v1.0.0", value = "foreign" } })
	local url_a = "file://" .. repo_a
	local url_b = "file://" .. repo_b

	-- Update at the same package kind must not delete a foreign repository at the other kind path.
	local pack_dir = vim.fs.joinpath(new_dir("pack-foreign-other-update"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = url_a, name = "demo", version = "1.0.0" } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local foreign = vim.fs.joinpath(pack_dir, "opt", "demo")
	sh({ "git", "clone", "-q", foreign_src, foreign })
	write(vim.fs.joinpath(foreign, "marker"), "keep update")
	yap.setup({ { url = url_a, name = "demo" } }, opts)
	local updated = yap.update(nil, { force = true, self = false })
	assert(#updated.updated == 1 and #updated.failed == 0, vim.inspect(updated))
	assert(read(vim.fs.joinpath(foreign, "marker")) == "keep update", "update deleted foreign other-kind repo")

	-- Source-switch sync must also leave a foreign repository at the other kind path alone.
	local pack_switch = vim.fs.joinpath(new_dir("pack-foreign-other-sync"), "pack", "yap")
	local opts2 = setup_opts(pack_switch)
	yap.setup({ { url = url_a, name = "demo", lazy = true, version = "1.0.0" } }, opts2)
	assert(#yap.sync().installed == 1, "initial lazy install failed")
	local managed_target = vim.fs.joinpath(pack_switch, "opt", "demo")
	vim.fn.delete(managed_target, "rf")
	local foreign_start = vim.fs.joinpath(pack_switch, "start", "demo")
	sh({ "git", "clone", "-q", foreign_src, foreign_start })
	write(vim.fs.joinpath(foreign_start, "marker"), "keep sync")
	yap.setup({ { url = url_b, name = "demo", lazy = true } }, opts2)
	local switched = yap.sync()
	assert(#switched.installed == 1 and switched.installed[1] == "demo" and #switched.failed == 0, vim.inspect(switched))
	assert(
		read(vim.fs.joinpath(foreign_start, "marker")) == "keep sync",
		"source-switch sync deleted foreign other-kind repo"
	)
	assert(
		read(vim.fs.joinpath(managed_target, "lua/demo.lua")):find("gamma"),
		"source-switch sync did not install new source"
	)

	-- The old managed checkout at the other kind path is still cleaned up after a source switch.
	local pack_cleanup = vim.fs.joinpath(new_dir("pack-foreign-other-managed"), "pack", "yap")
	local opts3 = setup_opts(pack_cleanup)
	yap.setup({ { url = url_a, name = "demo", version = "1.0.0" } }, opts3)
	assert(#yap.sync().installed == 1, "initial managed install failed")
	yap.setup({ { url = url_b, name = "demo", lazy = true } }, opts3)
	local switched2 = yap.sync()
	assert(#switched2.installed == 1 and #switched2.failed == 0, vim.inspect(switched2))
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_cleanup, "start", "demo")) == 0, "managed old kind left behind")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_cleanup, "opt", "demo")) == 1, "new source not installed at opt")
end)

test("installer: update relocates start/opt, keeps remote refs fresh offline, and repairs lock metadata", function()
	local repo = make_repo("update-reloc", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
	})
	local pack_dir = vim.fs.joinpath(new_dir("pack-update-reloc"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", version = "1.0.0" } }, opts)
	assert(yap.sync().installed[1] == "demo", "initial install failed")
	local start_dir = vim.fs.joinpath(pack_dir, "start/demo")
	local opt_dir = vim.fs.joinpath(pack_dir, "opt/demo")
	assert(vim.fn.isdirectory(start_dir) == 1, "start install missing")

	yap.setup({ { url = "file://" .. repo, name = "demo", lazy = true } }, opts)
	local moved = yap.update(nil, { force = true, self = false })
	assert(#moved.updated == 1 and #moved.failed == 0, vim.inspect(moved))
	assert(vim.fn.isdirectory(start_dir) == 0 and vim.fn.isdirectory(opt_dir) == 1, "update left duplicate kind")
	assert(read(vim.fs.joinpath(opt_dir, "lua/demo.lua")):find("two"), "update did not advance")
	local lock_rev = vim.json.decode(read(lock_path)).plugins.demo.rev

	local offline = yap.update(nil, { force = true, offline = true, self = false })
	assert(#offline.updated == 0 and #offline.failed == 0, vim.inspect(offline))
	assert(read(vim.fs.joinpath(opt_dir, "lua/demo.lua")):find("two"), "offline update downgraded stale refs")
	assert(vim.json.decode(read(lock_path)).plugins.demo.rev == lock_rev, "offline update rewrote lock")

	local adopt = vim.fs.joinpath(pack_dir, "start/adopt")
	sh({ "git", "clone", "-q", "file://" .. repo, adopt })
	local head = git_rev(adopt, "HEAD")
	yap.setup({ { url = "file://" .. repo, name = "adopt" } }, opts)
	local adopted = yap.update(nil, { force = true, self = false })
	assert(vim.tbl_contains(adopted.unchanged, "adopt"), vim.inspect(adopted))
	assert(vim.json.decode(read(lock_path)).plugins.adopt.rev == head, "unchanged update did not record lock")
end)

test("installer: update repairs a checkout with missing working-tree files at the same revision", function()
	local repo = make_repo("update-verify", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-update-verify"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", version = "1.0.0", lazy = true } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local dir = vim.fs.joinpath(pack_dir, "opt", "demo")
	local rev = git_rev(dir, "HEAD")

	-- Local modifications and untracked files are not corruption and must survive a same-revision update.
	write(vim.fs.joinpath(dir, "lua/demo.lua"), "return { v = 'local-patch' }\n")
	write(vim.fs.joinpath(dir, "untracked.txt"), "keep")
	local local_only = yap.update(nil, { force = true, offline = true, self = false })
	assert(#local_only.failed == 0 and #local_only.updated == 0, vim.inspect(local_only))
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("local%-patch"), "update reverted a local modification")
	assert(read(vim.fs.joinpath(dir, "untracked.txt")) == "keep", "update discarded an untracked file")
	vim.fn.delete(vim.fs.joinpath(dir, "untracked.txt"))
	vim.fn.delete(vim.fs.joinpath(dir, "lua/demo.lua"))

	local report = yap.update(nil, { force = true, offline = true, self = false })
	assert(#report.failed == 0, vim.inspect(report))
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("one"), "update did not repair missing tracked file")
	assert(git_rev(dir, "HEAD") == rev, "repair changed the revision")
	assert(yap.status().plugins[1].state == "ok", "repaired checkout status is not ok")
end)

test("installer: build items run with checkout cwd and failed commands are not retried", function()
	local repo = make_repo("build-cwd", { { tag = "v1.0.0", value = "one" } })
	write(vim.fs.joinpath(repo, "build.lua"), "vim.fn.writefile({ vim.fn.getcwd() }, 'lua_cwd.txt')\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "build lua" }, repo)
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-cwd"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local other = new_dir("build-cwd-other")
	local previous = vim.fn.getcwd()
	vim.fn.chdir(other)
	local ok, err = pcall(function()
		yap.setup({
			{
				url = "file://" .. repo,
				name = "build-cwd",
				lazy = true,
				build = {
					function(plugin)
						vim.fn.writefile({ vim.fn.getcwd() }, plugin.dir .. "/fn_cwd.txt")
					end,
					"build.lua",
				},
			},
		}, opts)
		local report = yap.sync()
		assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
		local dir = vim.fs.joinpath(pack_dir, "opt/build-cwd")
		local fn_cwd = read(vim.fs.joinpath(dir, "fn_cwd.txt"))
		local lua_cwd = read(vim.fs.joinpath(dir, "lua_cwd.txt"))
		assert(fn_cwd ~= other and lua_cwd ~= other, "build cwd leaked caller directory")
		assert(fn_cwd:find("build-cwd.yap-tmp-", 1, true), "function cwd: " .. fn_cwd)
		assert(lua_cwd:find("build-cwd.yap-tmp-", 1, true), "lua cwd: " .. lua_cwd)
		assert(vim.fn.getcwd() == other, "caller cwd was not restored")

		vim.g.build_cmd_fail_count = 0
		vim.api.nvim_create_user_command("YapBuildFail", function()
			vim.g.build_cmd_fail_count = vim.g.build_cmd_fail_count + 1
			error("build command boom")
		end, { force = true })
		yap.setup({
			{ url = "file://" .. repo, name = "build-fail-cmd", lazy = true, build = ":YapBuildFail" },
		}, opts)
		report = yap.sync()
		assert(#report.failed == 1, vim.inspect(report))
		assert(vim.g.build_cmd_fail_count == 1, "failed command retried: " .. tostring(vim.g.build_cmd_fail_count))
		pcall(vim.api.nvim_del_user_command, "YapBuildFail")
	end)
	pcall(vim.fn.chdir, previous)
	if not ok then
		error(err, 0)
	end
end)

test("installer: sync build failure is isolated and later installs still persist lock/manifest", function()
	local repo = make_repo("sync-build-isolation", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-sync-build-isolation"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{
			url = "file://" .. repo,
			name = "a-bad",
			lazy = true,
			build = function()
				error("build boom")
			end,
		},
		{ url = "file://" .. repo, name = "b-good", lazy = true },
	}, opts)
	local report = yap.sync()
	assert(#report.failed == 1 and report.failed[1].id == "a-bad", vim.inspect(report))
	assert(vim.tbl_contains(report.installed, "b-good"), vim.inspect(report))
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "opt/a-bad")) == 0, "failed build installed a-bad")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "opt/b-good")) == 1, "b-good missing")
	local lock = vim.json.decode(read(lock_path))
	assert(not lock.plugins["a-bad"] and lock.plugins["b-good"] and lock.plugins["b-good"].rev, vim.inspect(lock))
	local manifest = vim.json.decode(read(vim.fs.joinpath(pack_dir, ".yap-manifest.json")))
	assert(not manifest.plugins["a-bad"] and manifest.plugins["b-good"], vim.inspect(manifest))
	assert(#vim.fn.glob(vim.fs.joinpath(pack_dir, "opt/*.yap-tmp-*"), false, true) == 0, "failed build left temp")
end)

test("atomic: lockfile writes ignore fixed temp symlinks and clean unique temps", function()
	local dir = new_dir("atomic-write")
	local path = vim.fs.joinpath(dir, "data.json")
	local victim = vim.fs.joinpath(dir, "victim")
	write(victim, "keep")
	local atomic = require("yap.internal.atomic")
	vim.uv.fs_symlink(victim, path .. ".tmp")
	local ok, err = atomic.write(path, '{"ok":true}\n')
	assert(ok, tostring(err))
	assert(read(path) == '{"ok":true}', "atomic write content mismatch")
	assert(read(victim) == "keep", "fixed temp symlink target was overwritten")
	local leftovers = vim.fn.glob(path .. ".tmp-*", false, true)
	assert(#leftovers == 0, "atomic write left temp files: " .. vim.inspect(leftovers))
end)

test("status: non-git directory inside an enclosing repo is an error, not unmanaged", function()
	local parent = new_dir("status-parent-repo")
	sh({ "git", "init", "-q", "-b", "main" }, parent)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, parent)
	sh({ "git", "config", "user.name", "yap tests" }, parent)
	write(vim.fs.joinpath(parent, "README"), "parent")
	sh({ "git", "add", "-A" }, parent)
	sh({ "git", "commit", "-qm", "init" }, parent)
	local pack_dir = vim.fs.joinpath(parent, "pack", "yap")
	local dir = vim.fs.joinpath(pack_dir, "start/demo")
	write(vim.fs.joinpath(dir, "marker"), "not a repo")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "https://example.invalid/demo", name = "demo" } }, opts)
	local status = yap.status()
	local demo
	for _, plugin in ipairs(status.plugins) do
		if plugin.id == "demo" then
			demo = plugin
		end
	end
	assert(demo and demo.state == "error", "non-git dir state: " .. vim.inspect(demo))
	assert(vim.tbl_contains(status.errors, "demo"), "non-git dir missing from errors list")
	assert(not demo.rev, "non-git dir inherited enclosing repo HEAD")
end)

test("setup: pack_dir is normalized and validated", function()
	local repo = make_repo("pack-dir-norm", { { tag = "v1.0.0", value = "one" } })
	local base = new_dir("pack-dir-norm-root")
	local pack_dir = vim.fs.joinpath(base, "pack", "yap")
	yap.setup({ { url = "file://" .. repo, name = "demo", lazy = true } }, { pack_dir = pack_dir .. "///" })
	assert(yap.sync().installed[1] == "demo", "trailing-slash pack_dir failed to install")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "opt/demo")) == 1, "normalized path missing")
	local packpath_has_site = false
	for entry in vim.gsplit(vim.o.packpath, ",", { plain = true }) do
		if entry == base then
			packpath_has_site = true
		end
	end
	assert(packpath_has_site, "site was not added to packpath: " .. vim.o.packpath)
	local ok_empty, err_empty = pcall(yap.setup, {}, { pack_dir = "" })
	assert(not ok_empty and tostring(err_empty):find("pack_dir"), tostring(err_empty))
	local ok_type, err_type = pcall(yap.setup, {}, { pack_dir = 42 })
	assert(not ok_type and tostring(err_type):find("pack_dir"), tostring(err_type))
	local ok_layout, err_layout = pcall(yap.setup, {}, { pack_dir = base .. "/notpack/yap" })
	assert(not ok_layout and tostring(err_layout):find("pack_dir"), tostring(err_layout))
end)

test("setup: option_has tolerates spaces and escaped commas in packpath", function()
	local saved_packpath = vim.o.packpath
	local ok, err = pcall(function()
		local plain = new_dir("option-has-plain")
		local plain_pack = vim.fs.joinpath(plain, "pack", "yap")
		vim.o.packpath = "/nonexistent, " .. plain .. " "
		local before_plain = vim.o.packpath
		yap.setup({ { "author/demo", name = "demo", lazy = true } }, { pack_dir = plain_pack })
		assert(vim.o.packpath == before_plain, "spaces around packpath entry not recognized: " .. vim.o.packpath)

		local special = new_dir("option,has-special")
		local special_pack = vim.fs.joinpath(special, "pack", "yap")
		local escaped = require("yap.plan").rtp_escape(special)
		vim.o.packpath = "/nonexistent, " .. escaped .. " "
		local before_special = vim.o.packpath
		yap.setup({ { "author/demo2", name = "demo2", lazy = true } }, { pack_dir = special_pack })
		assert(vim.o.packpath == before_special, "escaped comma with spaces not recognized: " .. vim.o.packpath)
	end)
	vim.o.packpath = saved_packpath
	if not ok then
		error(err, 0)
	end
end)

test("setup: opts type error points at the direct caller", function()
	local chunk = assert(
		loadstring("local yap = ...\nlocal function inner()\n  yap.setup({}, 42)\nend\nreturn inner", "=setup-opts-level")
	)
	local inner = chunk(yap)
	local ok, err = pcall(inner)
	assert(not ok and tostring(err):find("setup%-opts%-level:3:", 1), tostring(err))
end)

test("setup: relative pack_dir is anchored and special-character pack_dir is escaped", function()
	local repo = make_repo("pack-dir-relative-src", { { tag = "v1.0.0", value = "one" } })
	local base = new_dir("pack-dir-relative")
	local previous = vim.fn.getcwd()
	vim.fn.chdir(base)
	local ok, err = pcall(function()
		local compiled = yap.setup(
			{ { url = "file://" .. repo, name = "demo", lazy = true } },
			{ pack_dir = "relative/pack/yap" }
		)
		local expected = vim.fs.joinpath(base, "relative/pack/yap")
		assert(
			compiled.registry.demo.install_dir == expected .. "/opt/demo",
			"relative pack_dir: " .. tostring(compiled.registry.demo.install_dir)
		)
		assert(
			compiled.registry.demo.managed_native_start_ok == true
				and compiled.registry.demo.managed_start_native_plugin_ok == true,
			"plain managed install path flags wrong"
		)
		assert(
			vim.o.packpath:find(vim.fs.joinpath(base, "relative"), 1, true),
			"relative site not absolute in packpath: " .. vim.o.packpath
		)
		local report = yap.sync()
		assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
		assert(vim.fn.isdirectory(vim.fs.joinpath(expected, "opt/demo")) == 1, "relative pack_dir installed at wrong path")
		vim.fn.chdir(previous)
		local reloaded = yap.reload()
		assert(reloaded.registry.demo.install_dir == expected .. "/opt/demo", "reload moved relative pack_dir")
	end)
	vim.fn.chdir(previous)
	if not ok then
		error(err, 0)
	end

	local special_base = new_dir("pack-dir-special")
	local pack_dir = vim.fs.joinpath(special_base, "we,ird$HOME#%[]{}*?", "pack", "yap")
	local pkg = vim.fs.joinpath(pack_dir, "opt", "special")
	write(vim.fs.joinpath(pkg, "plugin/plugin.lua"), "vim.g.special_pack_plugin = (vim.g.special_pack_plugin or 0) + 1\n")
	write(vim.fs.joinpath(pkg, "lua/specialmod.lua"), "return { value = 'ok' }\n")
	local site = vim.fs.joinpath(special_base, "we,ird$HOME#%[]{}*?")
	local escaped_site = site:gsub("\\", "\\\\"):gsub("([,%[%]{}*?$])", "\\%1")
	run_child(
		"special-pack-dir",
		table.concat({
			("yap.setup({ { url = 'https://example.invalid/special', name = 'special', event = 'User YapSpecialPackLoad', config = function() vim.g.special_pack_config = require('specialmod').value end } }, { pack_dir = %q })"):format(
				pack_dir
			),
			"vim.g.special_pack_packpath_1 = vim.o.packpath",
			"yap.reload()",
			"vim.g.special_pack_packpath_2 = vim.o.packpath",
		}, "\n"),
		table.concat({
			"local compiled = yap.get_compiled()",
			"local special_entry = compiled.registry.special",
			"assert(special_entry.managed_native_start_ok == false, 'special managed start path not flagged')",
			"assert(special_entry.managed_start_native_plugin_ok == false, 'special managed plugin path not flagged')",
			("assert(vim.g.special_pack_packpath_1:find(%q, 1, true), 'escaped site missing: ' .. vim.g.special_pack_packpath_1)"):format(
				escaped_site
			),
			"assert(vim.g.special_pack_packpath_1 == vim.g.special_pack_packpath_2, 'reload duplicated escaped packpath entry')",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapSpecialPackLoad' })",
			"assert(vim.g.special_pack_plugin == 1, 'special pack_dir plugin count ' .. tostring(vim.g.special_pack_plugin))",
			"assert(vim.g.special_pack_config == 'ok', 'special pack_dir config ' .. tostring(vim.g.special_pack_config))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal special package dir missing from runtimepath')"):format(
				pkg
			),
		}, "\n")
	)
end)

test("setup: special-character yap root escapes after/plugin runtimepath once", function()
	local special_root = new_dir("yap-root,comma$HOME#%[]{}*?")
	sh({ "cp", "-a", ROOT .. "/lua", special_root .. "/lua" })
	sh({ "cp", "-a", ROOT .. "/after", special_root .. "/after" })
	local plugin = new_dir("hook-special-plugin")
	write(vim.fs.joinpath(plugin, "plugin/plugin.lua"), "vim.g.hook_special_plugin = true\n")
	local after = special_root .. "/after"
	local escaped_after = after:gsub("\\", "\\\\"):gsub("([,%[%]{}*?$])", "\\%1")
	run_child(
		"special-yap-root",
		table.concat({
			("yap.setup({ { dir = %q, name = 'hook-special', config = function() vim.g.hook_special_config = (vim.g.hook_special_config or 0) + 1 end } })"):format(
				plugin
			),
			"yap.reload()",
		}, "\n"),
		table.concat({
			("local escaped = %q"):format(escaped_after),
			"local first = vim.o.runtimepath:find(escaped, 1, true)",
			"assert(first, 'escaped after path missing from runtimepath: ' .. vim.o.runtimepath)",
			"assert(not vim.o.runtimepath:find(escaped, first + #escaped, true), 'after path duplicated')",
			"assert(vim.g.hook_special_config == 1, 'config count ' .. tostring(vim.g.hook_special_config))",
		}, "\n"),
		nil,
		nil,
		special_root
	)
end)
