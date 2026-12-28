--# selene: allow(undefined_variable)
-- Concatenated with tests/suite/*.lua into one chunk by tests/run.lua; helpers share lexical scope.
---------------------------------------------------------------------------
-- Installer / lockfile
---------------------------------------------------------------------------

test("installer: locked install, update, rollback, clean and lock determinism", function()
	local repo = make_repo("demo", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
	})
	local pack_dir = vim.fs.joinpath(new_dir("pack-installer"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)

	yap.setup({ { url = "file://" .. repo, name = "demo", version = "1.0.0", lazy = true } }, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	local install_dir = vim.fs.joinpath(pack_dir, "opt", "demo")
	assert(read(vim.fs.joinpath(install_dir, "lua/demo.lua")):find("one"), "installed at the pinned version")

	local lock1 = read(lock_path)
	local locked_rev = vim.json.decode(lock1).plugins.demo.rev
	assert(locked_rev, "lockfile records a revision")
	assert(yap.status().plugins[1].state == "ok", "status is not ok")

	-- Manifest is precomputed at install time with main module and after/plugin scripts.
	local manifest = vim.json.decode(read(vim.fs.joinpath(pack_dir, ".yap-manifest.json")))
	assert(manifest.plugins.demo and manifest.plugins.demo.main == "demo", vim.inspect(manifest))
	assert(
		manifest.plugins.demo.after_files and manifest.plugins.demo.after_files[1] == "after/plugin/demo.lua",
		vim.inspect(manifest)
	)

	-- No-op sync neither reports false repairs nor rewrites the lockfile.
	local noop = yap.sync()
	assert(#noop.installed == 0 and #noop.repaired == 0 and #noop.failed == 0, vim.inspect(noop))
	assert(read(lock_path) == lock1, "no-op sync does not rewrite lockfile")

	-- Deleting the checkout and syncing again must restore the locked revision, not the newest one.
	vim.fn.delete(install_dir, "rf")
	assert(yap.sync().installed[1] == "demo", "sync did not reinstall the locked plugin")
	assert(read(vim.fs.joinpath(install_dir, "lua/demo.lua")):find("one"), "sync respects the lockfile revision")
	assert(read(lock_path) == lock1, "sync does not rewrite an unchanged lockfile")

	-- Relax the constraint; update advances to the default branch.
	yap.setup({ { url = "file://" .. repo, name = "demo", lazy = true } }, opts)
	local updated = yap.update(nil, { force = true, self = false })
	assert(#updated.updated == 1, vim.inspect(updated))
	assert(read(vim.fs.joinpath(install_dir, "lua/demo.lua")):find("two"), "update advanced the checkout")
	local rev_after_update = yap.status().plugins[1].rev
	local lock2 = read(lock_path)
	assert(lock2 ~= lock1, "update wrote the new revision")

	-- A failing build must not replace the previous installation.
	yap.setup({ { url = "file://" .. repo, name = "demo", version = "1.0.0", build = "exit 7", lazy = true } }, opts)
	local failed = yap.update(nil, { force = true, self = false })
	assert(#failed.failed == 1 and #failed.updated == 0, vim.inspect(failed))
	assert(read(vim.fs.joinpath(install_dir, "lua/demo.lua")):find("two"), "failed update preserved the old checkout")
	assert(yap.status().plugins[1].rev == rev_after_update, "failed update kept the old HEAD")

	-- clean removes declared-then-removed plugins, never unmanaged directories.
	local foreign = vim.fs.joinpath(pack_dir, "start", "not-yours")
	write(vim.fs.joinpath(foreign, "marker"), "keep me")
	local local_dir = make_local_plugin("local-clean", "L")
	yap.setup({ { dir = local_dir, name = "local-clean" } }, opts)
	local cleaned = yap.clean()
	assert(vim.tbl_contains(cleaned.removed, "demo"), vim.inspect(cleaned))
	assert(vim.fn.isdirectory(install_dir) == 0, "removed the managed checkout")
	assert(vim.fn.isdirectory(foreign) == 1, "left an unmanaged directory alone")
	assert(#yap.status().stale == 0, "lockfile no longer lists the removed plugin")

	-- update() on a missing plugin installs it at the declared constraint instead of skipping it.
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	local reinstalled = yap.update(nil, { force = true, self = false })
	assert(vim.tbl_contains(reinstalled.installed, "demo"), vim.inspect(reinstalled))
	assert(read(vim.fs.joinpath(pack_dir, "start/demo/lua/demo.lua")):find("two"), "installed the newest revision")
end)

test("install: a Lua build function sees the plugin on 'runtimepath'", function()
	local repo = make_repo("demo", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-buildfn"), "pack", "yap")
	local opts = setup_opts(pack_dir)

	yap.setup({
		{
			url = "file://" .. repo,
			name = "demo",
			lazy = true,
			build = function()
				vim.g.buildfn_main = require("demo").v
				vim.g.buildfn_sourced = vim.g.demo_plugin
			end,
		},
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	assert(vim.g.buildfn_main == "one", "the build function could not require the plugin")
	assert(vim.g.buildfn_sourced == 1, "the build did not source the plugin/ files")
	assert(
		not table.concat(vim.api.nvim_list_runtime_paths(), "\n"):find("yap%-tmp"),
		"the temporary checkout stayed on runtimepath"
	)
	package.loaded["demo"] = nil

	-- A failing Lua build must abort installation: nothing swapped in, nothing locked.
	local pack2 = vim.fs.joinpath(new_dir("pack-buildfail"), "pack", "yap")
	yap.setup({
		{
			url = "file://" .. repo,
			name = "demo",
			lazy = true,
			build = function()
				error("boom")
			end,
		},
	}, setup_opts(pack2))
	local failed = yap.sync()
	assert(#failed.failed == 1 and #failed.installed == 0, vim.inspect(failed))
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack2, "opt", "demo")) == 0, "a failed build must not swap in")
end)

test("installer: switching sources reinstalls from the new source", function()
	local a = make_repo("source-a", { { tag = "v1.0.0", value = "alpha" } })
	local b = make_repo("source-b", { { tag = "v1.0.0", value = "beta" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-source"), "pack", "yap")
	local opts = setup_opts(pack_dir)

	yap.setup({ { url = "file://" .. a, name = "flip" } }, opts)
	yap.sync()
	assert(read(vim.fs.joinpath(pack_dir, "start/flip/lua/demo.lua")):find("alpha"))

	yap.setup({ { url = "file://" .. b, name = "flip" } }, opts)
	local report = yap.sync()
	assert(#report.installed == 1, vim.inspect(report))
	assert(read(vim.fs.joinpath(pack_dir, "start/flip/lua/demo.lua")):find("beta"), "reinstalled from the new source")
end)

test("installer: start/opt relocation and lockfile-target revert", function()
	local repo = make_repo("relocate", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
		{ tag = "v1.2.0", value = "three" },
	})
	local pack_dir = vim.fs.joinpath(new_dir("pack-relocate"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)

	-- Pin the first install so the lockfile records v1.0.0.
	yap.setup({ { url = "file://" .. repo, name = "demo", version = "1.0.0" } }, opts)
	yap.sync()
	local start_dir = vim.fs.joinpath(pack_dir, "start/demo")
	local opt_dir = vim.fs.joinpath(pack_dir, "opt/demo")
	assert(vim.fn.isdirectory(start_dir) == 1, "eager install goes to start")
	local lock_v1 = read(lock_path)

	-- Adding a trigger moves the same checkout to opt without fetching.
	yap.setup({ { url = "file://" .. repo, name = "demo", cmd = "DemoCmd" } }, opts)
	local moved = yap.sync()
	assert(#moved.installed == 0 and #moved.failed == 0, vim.inspect(moved))
	assert(vim.fn.isdirectory(start_dir) == 0 and vim.fn.isdirectory(opt_dir) == 1, "moved start -> opt")
	assert(read(vim.fs.joinpath(opt_dir, "lua/demo.lua")):find("one"), "relocation preserves the checkout")

	-- Removing the trigger moves it back to start.
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	yap.sync()
	assert(vim.fn.isdirectory(start_dir) == 1 and vim.fn.isdirectory(opt_dir) == 0, "moved opt -> start")

	-- Update to the newest revision, then restore the old lockfile and revert to it.
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	assert(#yap.update(nil, { force = true, self = false }).updated == 1, "update did not advance")
	assert(read(vim.fs.joinpath(start_dir, "lua/demo.lua")):find("three"))
	local rev_latest = yap.status().plugins[1].rev

	write(lock_path, lock_v1)
	local reverted = yap.update(nil, { target = "lockfile", force = true })
	assert(#reverted.updated == 1, vim.inspect(reverted))
	assert(read(vim.fs.joinpath(start_dir, "lua/demo.lua")):find("one"), "reverted to the old lockfile revision")
	assert(yap.status().plugins[1].rev ~= rev_latest, "revision did not change")
	assert(yap.status().plugins[1].state == "ok", "lockfile was rewritten to the reverted revision")
end)

test("installer: operation lock serializes mutations, reclaims stale locks and releases on failure", function()
	local repo = make_repo("oplock-demo", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-oplock"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local oplock = require("yap.internal.oplock")
	local lock_path = oplock.lock_path(pack_dir)
	local lockfile_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)

	local handle, acquire_err = oplock.acquire(pack_dir, { timeout_ms = 50 })
	assert(handle, tostring(acquire_err))
	assert(
		read(lock_path):match("^(%d+)") == tostring(vim.uv.os_getpid()),
		"operation lock does not record pid: " .. read(lock_path)
	)

	-- Read-only status never waits for or takes the operation lock.
	local status = yap.status()
	assert(#status.plugins == 1 and status.plugins[1].state == "missing", vim.inspect(status))

	-- A mutating operation reports a clear error while another process owns the lock.
	local ok_sync, sync_err = pcall(yap.sync, { lock_timeout_ms = 40 })
	assert(
		not ok_sync and tostring(sync_err):find("operation lock", 1, true) and tostring(sync_err):find("timed out", 1, true),
		tostring(sync_err)
	)
	assert(oplock.release(handle), "release failed")
	assert(vim.uv.fs_stat(lock_path) == nil, "release left lock file behind")

	local synced = yap.sync()
	assert(#synced.installed == 1 and #synced.failed == 0, vim.inspect(synced))
	assert(vim.uv.fs_stat(lock_path) == nil, "sync leaked operation lock")

	local ok_update, update_err = pcall(yap.update, { "missing" }, { self = false })
	assert(not ok_update and tostring(update_err):find("unknown plugin", 1, true), tostring(update_err))
	assert(vim.uv.fs_stat(lock_path) == nil, "failed update leaked operation lock")

	local saved_lock = read(lockfile_path)
	write(lockfile_path, "{ broken")
	local ok_clean, clean_err = pcall(yap.clean)
	assert(not ok_clean and tostring(clean_err):find("invalid lockfile", 1, true), tostring(clean_err))
	assert(vim.uv.fs_stat(lock_path) == nil, "failed clean leaked operation lock")
	local ok_failed_sync, failed_sync_err = pcall(yap.sync)
	assert(not ok_failed_sync and tostring(failed_sync_err):find("invalid lockfile", 1, true), tostring(failed_sync_err))
	assert(vim.uv.fs_stat(lock_path) == nil, "failed sync leaked operation lock")
	write(lockfile_path, saved_lock)

	-- Dead-owner and age-stale locks are reclaimed.
	write(lock_path, "999999999\nstale\n")
	local reclaimed, reclaim_err = oplock.acquire(pack_dir, { timeout_ms = 100, stale_ms = 60000 })
	assert(reclaimed, tostring(reclaim_err))
	assert(oplock.release(reclaimed))
	write(lock_path, "not-a-pid\n")
	local old = os.time() - 120
	vim.uv.fs_utime(lock_path, old, old)
	local aged, aged_err = oplock.acquire(pack_dir, { timeout_ms = 100, stale_ms = 1000 })
	assert(aged, tostring(aged_err))
	assert(oplock.release(aged))

	local ok_with, with_err = pcall(oplock.with_lock, pack_dir, { timeout_ms = 100 }, function()
		error("boom", 0)
	end)
	assert(not ok_with and tostring(with_err):find("boom", 1, true), tostring(with_err))
	assert(vim.uv.fs_stat(lock_path) == nil, "with_lock leaked lock on error")
end)

test("installer: sync preserves mismatched or unsatisfied lock entries", function()
	local repo = make_repo("sync-lock-policy", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
		{ tag = "v2.0.0", value = "three" },
	})
	local v10 = git_rev(repo, "refs/tags/v1.0.0")
	local v11 = git_rev(repo, "refs/tags/v1.1.0")
	local pack_dir = vim.fs.joinpath(new_dir("pack-sync-lock-policy"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo

	yap.setup({ { url = url, name = "demo", version = "1.0.0", lazy = true } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local dir = vim.fs.joinpath(pack_dir, "opt", "demo")
	local lock_original = read(lock_path)

	-- A checkout whose HEAD was moved out of band must not overwrite its locked revision on sync.
	sh({ "git", "-C", dir, "checkout", "-q", v11 })
	local mismatch = yap.sync()
	assert(#mismatch.installed == 0 and #mismatch.repaired == 0, vim.inspect(mismatch))
	assert(#mismatch.failed == 1 and mismatch.failed[1].id == "demo", vim.inspect(mismatch))
	assert(tostring(mismatch.failed[1].err):find("lock mismatch"), tostring(mismatch.failed[1].err))
	assert(read(lock_path) == lock_original, "sync overwrote a mismatched lock entry")
	assert(git_rev(dir, "HEAD") == v11, "sync moved a mismatched checkout")

	sh({ "git", "-C", dir, "checkout", "-q", v10 })
	-- Missing metadata is repaired when HEAD still satisfies the declared constraint.
	local lock = vim.json.decode(read(lock_path))
	lock.plugins.demo.version = nil
	write(lock_path, vim.json.encode(lock))
	local repaired = yap.sync()
	assert(vim.tbl_contains(repaired.repaired, "demo") and #repaired.failed == 0, vim.inspect(repaired))
	local repaired_lock = vim.json.decode(read(lock_path))
	assert(
		repaired_lock.plugins.demo.version == "1.0.0" and repaired_lock.plugins.demo.rev == v10,
		vim.inspect(repaired_lock)
	)

	-- A newly changed constraint that HEAD does not satisfy must not be recorded as satisfied.
	local lock_before_unsat = read(lock_path)
	yap.setup({ { url = url, name = "demo", version = "2.0.0", lazy = true } }, opts)
	local unsat = yap.sync()
	assert(#unsat.installed == 0 and #unsat.repaired == 0 and #unsat.failed == 1, vim.inspect(unsat))
	assert(tostring(unsat.failed[1].err):find("does not satisfy"), tostring(unsat.failed[1].err))
	assert(read(lock_path) == lock_before_unsat, "sync recorded an unsatisfied constraint")

	-- A changed tag constraint is repaired when it points at HEAD.
	yap.setup({ { url = url, name = "demo", tag = "v1.0.0", lazy = true } }, opts)
	local tag_repair = yap.sync()
	assert(vim.tbl_contains(tag_repair.repaired, "demo") and #tag_repair.failed == 0, vim.inspect(tag_repair))
	local tag_lock = vim.json.decode(read(lock_path))
	assert(
		tag_lock.plugins.demo.tag == "v1.0.0" and tag_lock.plugins.demo.version == nil and tag_lock.plugins.demo.rev == v10,
		vim.inspect(tag_lock)
	)

	-- Missing lock entries still repair when the origin and constraint match, but not when unsatisfied.
	write(lock_path, '{"version":1,"plugins":{}}')
	yap.setup({ { url = url, name = "demo", version = "2.0.0", lazy = true } }, opts)
	local missing_unsat = yap.sync()
	assert(#missing_unsat.repaired == 0 and #missing_unsat.failed == 1, vim.inspect(missing_unsat))
	assert(read(lock_path) == '{"version":1,"plugins":{}}', "missing entry recorded an unsatisfied constraint")
	yap.setup({ { url = url, name = "demo", version = "1.0.0", lazy = true } }, opts)
	local missing_ok = yap.sync()
	assert(vim.tbl_contains(missing_ok.repaired, "demo") and #missing_ok.failed == 0, vim.inspect(missing_ok))
	local missing_lock = vim.json.decode(read(lock_path))
	assert(
		missing_lock.plugins.demo.rev == v10 and missing_lock.plugins.demo.version == "1.0.0",
		vim.inspect(missing_lock)
	)
end)

test("installer: sync defers start/opt relocation until after confirmation", function()
	local repo = make_repo("relocate-confirm", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-relocate-confirm"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local manifest_path = vim.fs.joinpath(pack_dir, ".yap-manifest.json")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo

	yap.setup({ { url = url, name = "demo", lazy = true } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local start_dir = vim.fs.joinpath(pack_dir, "start", "demo")
	local opt_dir = vim.fs.joinpath(pack_dir, "opt", "demo")
	local lock_before = read(lock_path)
	assert(vim.json.decode(read(manifest_path)).plugins.demo.kind == "opt", "initial manifest kind mismatch")

	local orig_uis = vim.api.nvim_list_uis
	local orig_confirm = vim.fn.confirm
	local ok, err = pcall(function()
		vim.api.nvim_list_uis = function()
			return { {} }
		end
		vim.fn.confirm = function()
			return 2
		end
		yap.setup({
			{ url = url, name = "demo" },
			{ url = url, name = "fresh", lazy = true },
		}, opts)
		local cancelled = yap.sync({ confirm = true })
		assert(cancelled.cancelled == true, vim.inspect(cancelled))
		assert(vim.fn.isdirectory(opt_dir) == 1 and vim.fn.isdirectory(start_dir) == 0, "cancelled sync relocated")
		assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "opt", "fresh")) == 0, "cancelled sync installed fresh")
		assert(read(lock_path) == lock_before, "cancelled sync rewrote lockfile")
		assert(
			vim.json.decode(read(manifest_path)).plugins.demo.kind == "opt",
			"cancelled sync left an inconsistent manifest"
		)

		vim.fn.confirm = function()
			return 1
		end
		local applied = yap.sync({ confirm = true })
		assert(#applied.failed == 0 and vim.tbl_contains(applied.installed, "fresh"), vim.inspect(applied))
		assert(vim.fn.isdirectory(start_dir) == 1 and vim.fn.isdirectory(opt_dir) == 0, "confirmed sync did not relocate")
		local manifest = vim.json.decode(read(manifest_path))
		assert(manifest.plugins.demo.kind == "start" and manifest.plugins.fresh.kind == "opt", vim.inspect(manifest))
	end)
	vim.api.nvim_list_uis = orig_uis
	vim.fn.confirm = orig_confirm
	if not ok then
		error(err, 0)
	end
end)

test("installer: sync confirms relocation-only changes", function()
	local repo = make_repo("sync-reloc-only", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-sync-reloc-only"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local manifest_path = vim.fs.joinpath(pack_dir, ".yap-manifest.json")
	local url = "file://" .. repo
	yap.setup({ { url = url, name = "demo", lazy = true } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local start_dir = vim.fs.joinpath(pack_dir, "start", "demo")
	local opt_dir = vim.fs.joinpath(pack_dir, "opt", "demo")
	assert(vim.fn.isdirectory(opt_dir) == 1 and vim.fn.isdirectory(start_dir) == 0, "initial kind wrong")
	assert(vim.json.decode(read(manifest_path)).plugins.demo.kind == "opt", "initial manifest kind mismatch")

	local orig_uis = vim.api.nvim_list_uis
	local orig_confirm = vim.fn.confirm
	local ok, err = pcall(function()
		vim.api.nvim_list_uis = function()
			return { {} }
		end
		local asked = 0
		vim.fn.confirm = function()
			asked = asked + 1
			return 2
		end
		yap.setup({ { url = url, name = "demo" } }, opts)
		local cancelled = yap.sync({ confirm = true })
		assert(cancelled.cancelled == true and asked == 1, vim.inspect(cancelled))
		assert(
			vim.fn.isdirectory(opt_dir) == 1 and vim.fn.isdirectory(start_dir) == 0,
			"cancelled relocation-only sync moved checkout"
		)
		assert(
			vim.json.decode(read(manifest_path)).plugins.demo.kind == "opt",
			"cancelled relocation-only sync changed manifest"
		)
		vim.fn.confirm = function()
			asked = asked + 1
			return 1
		end
		local applied = yap.sync({ confirm = true })
		assert(#applied.failed == 0 and asked == 2, vim.inspect(applied))
		assert(
			vim.fn.isdirectory(start_dir) == 1 and vim.fn.isdirectory(opt_dir) == 0,
			"confirmed relocation-only sync did not move checkout"
		)
		assert(
			vim.json.decode(read(manifest_path)).plugins.demo.kind == "start",
			"confirmed relocation-only sync manifest kind wrong"
		)
	end)
	vim.api.nvim_list_uis = orig_uis
	vim.fn.confirm = orig_confirm
	if not ok then
		error(err, 0)
	end
end)

test("installer: update defers relocation until confirmation", function()
	local repo = make_repo("update-reloc-confirm", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
	})
	local pack_dir = vim.fs.joinpath(new_dir("pack-update-reloc-confirm"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local manifest_path = vim.fs.joinpath(pack_dir, ".yap-manifest.json")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo
	yap.setup({ { url = url, name = "demo", version = "1.0.0" } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local start_dir = vim.fs.joinpath(pack_dir, "start", "demo")
	local opt_dir = vim.fs.joinpath(pack_dir, "opt", "demo")
	local lock_before = read(lock_path)
	assert(vim.json.decode(read(manifest_path)).plugins.demo.kind == "start", "initial manifest kind mismatch")

	local orig_uis = vim.api.nvim_list_uis
	local orig_confirm = vim.fn.confirm
	local ok, err = pcall(function()
		vim.api.nvim_list_uis = function()
			return { {} }
		end
		local asked = 0
		vim.fn.confirm = function()
			asked = asked + 1
			return 2
		end
		yap.setup({ { url = url, name = "demo", lazy = true } }, opts)
		local cancelled = yap.update(nil, { confirm = true, self = false })
		assert(cancelled.cancelled == true and asked == 1, vim.inspect(cancelled))
		assert(
			vim.fn.isdirectory(start_dir) == 1 and vim.fn.isdirectory(opt_dir) == 0,
			"cancelled update relocated checkout"
		)
		assert(read(lock_path) == lock_before, "cancelled update rewrote lockfile")
		assert(vim.json.decode(read(manifest_path)).plugins.demo.kind == "start", "cancelled update changed manifest kind")
		assert(
			#vim.fn.glob(vim.fs.joinpath(pack_dir, "start/*.yap-tmp-*"), false, true) == 0,
			"cancelled update left temporary checkout"
		)
		vim.fn.confirm = function()
			asked = asked + 1
			return 1
		end
		local applied = yap.update(nil, { confirm = true, self = false })
		assert(#applied.updated == 1 and #applied.failed == 0 and asked == 2, vim.inspect(applied))
		assert(
			vim.fn.isdirectory(start_dir) == 0 and vim.fn.isdirectory(opt_dir) == 1,
			"confirmed update did not relocate checkout"
		)
		assert(read(vim.fs.joinpath(opt_dir, "lua/demo.lua")):find("two"), "confirmed update did not advance")
		assert(vim.json.decode(read(manifest_path)).plugins.demo.kind == "opt", "confirmed update manifest kind wrong")
	end)
	vim.api.nvim_list_uis = orig_uis
	vim.fn.confirm = orig_confirm
	if not ok then
		error(err, 0)
	end
end)

test("confirm_ui: render_lines shows pending changes, self-update, failures and instructions", function()
	local ui = require("yap.internal.confirm_ui")
	local lines = ui.render_lines({
		{ id = "demo", old_rev = "12345678deadbeef", new_rev = "abcdef0123456789", label = "v1.2.0" },
		{ id = "fresh", src = "https://example.invalid/fresh", new_rev = "99999999" },
		{ id = "yap (itself)", old_rev = "11111111", new_rev = "22222222" },
	}, "Update 3 plugin(s)", { { id = "broken", err = "clone failed\nfatal: nope" } })
	for _, line in ipairs(lines) do
		assert(type(line) == "string" and not line:find("\n", 1, true), "invalid buffer line: " .. vim.inspect(line))
	end
	local text = table.concat(lines, "\n")
	assert(text:find("yap: Update 3 plugin(s)", 1, true), text)
	assert(text:find("## demo", 1, true), text)
	assert(text:find("Revision before: 12345678", 1, true), text)
	assert(text:find("Revision after:  abcdef01 (v1.2.0)", 1, true), text)
	assert(text:find("## fresh", 1, true), text)
	assert(text:find("New revision: 99999999", 1, true), text)
	assert(text:find("Source:       https://example.invalid/fresh", 1, true), text)
	assert(text:find("## yap (itself)", 1, true), text)
	assert(text:find("Revision after:  22222222", 1, true), text)
	assert(text:find("# Failed", 1, true), text)
	assert(text:find("## broken", 1, true), text)
	assert(text:find("  clone failed", 1, true), text)
	assert(text:find("  fatal: nope", 1, true), text)
	assert(text:find(":write", 1, true) and text:find(":quit", 1, true), text)

	local empty = table.concat(ui.render_lines({}, "Update 0 plugin(s)"), "\n")
	assert(empty:find("No pending changes.", 1, true), empty)
	assert(not empty:find("# Failed", 1, true), empty)
	local moved = table.concat(
		ui.render_lines({
			{ id = "demo", relocate = { from = "/old/demo", to = "/new/demo" } },
		}, "Relocate 1 plugin(s)"),
		"\n"
	)
	assert(moved:find("Move from: /old/demo", 1, true), moved)
	assert(moved:find("Move to:   /new/demo", 1, true), moved)
end)

test("confirm_ui: buffer accepts on :write and cancels on :quit or close", function()
	local ui = require("yap.internal.confirm_ui")
	local lines = ui.render_lines({ { id = "demo", old_rev = "aaaaaaaa", new_rev = "bbbbbbbb" } }, "Update 1 plugin(s)")
	local tabs = vim.fn.tabpagenr("$")
	local results = {}
	local handles = {}
	local function open()
		local h
		h = ui.open(lines, function(ok)
			results[#results + 1] = ok
		end)
		handles[#handles + 1] = h
		return h
	end
	local ok, err = pcall(function()
		local h = open()
		assert(vim.api.nvim_get_current_buf() == h.bufnr, "confirmation buffer is not current")
		assert(vim.bo[h.bufnr].filetype == "yap-confirm", "filetype mismatch")
		assert(vim.bo[h.bufnr].buftype == "acwrite", "buftype mismatch")
		assert(vim.bo[h.bufnr].modifiable == false and vim.bo[h.bufnr].modified == false, "buffer must be read-only")
		assert(vim.fn.tabpagenr("$") == tabs + 1, "confirmation buffer did not open in a separate tabpage")
		local map = vim.fn.maparg("]]", "n", false, true)
		assert(type(map) == "table" and map.buffer == 1, "section navigation mapping missing")
		local buf_lines = vim.api.nvim_buf_get_lines(h.bufnr, 0, -1, false)
		assert(table.concat(buf_lines, "\n"):find("## demo", 1, true), "buffer content mismatch")
		vim.cmd("write")
		assert(#results == 1 and results[1] == true, vim.inspect(results))
		vim.wait(1000, function()
			return h.cleaned
		end, 5)
		assert(h.cleaned and not vim.api.nvim_buf_is_valid(h.bufnr), "accepted buffer not cleaned up")
		assert(vim.fn.tabpagenr("$") == tabs, "accepted confirmation tab not closed")
		h.cancel()
		assert(#results == 1, "duplicate callback after cleanup")

		local h2 = open()
		vim.cmd("quit")
		assert(#results == 2 and results[2] == false, vim.inspect(results))
		vim.wait(1000, function()
			return h2.cleaned
		end, 5)
		assert(vim.fn.tabpagenr("$") == tabs, "quit did not close confirmation tab")

		local h3 = open()
		vim.api.nvim_win_close(h3.win_id, true)
		vim.wait(1000, function()
			return h3.cleaned
		end, 5)
		assert(#results == 3 and results[3] == false, vim.inspect(results))
		assert(vim.fn.tabpagenr("$") == tabs, "closing the window did not close confirmation tab")
	end)
	if not ok then
		for _, h in ipairs(handles) do
			pcall(h.cleanup)
		end
		error(err, 0)
	end
end)

--- Poll until the confirmation buffer appears, then run `action` (`"write"` or `"quit"`) inside it.
local function drive_confirm(action)
	local state = { done = false, seen = false }
	local function poll()
		if state.done then
			return
		end
		local buf = vim.api.nvim_get_current_buf()
		if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype == "yap-confirm" then
			state.done = true
			state.seen = true
			state.buf = buf
			state.lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
			local ok, err = pcall(vim.cmd, action)
			state.action_ok, state.action_err = ok, err
			if not ok then
				pcall(vim.api.nvim_win_close, vim.api.nvim_get_current_win(), true)
			end
		else
			vim.defer_fn(poll, 5)
		end
	end
	vim.defer_fn(poll, 0)
	return state
end

test("installer: confirm_ui buffer cancels and accepts updates", function()
	local repo = make_repo("update-confirm-ui", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
	})
	local pack_dir = vim.fs.joinpath(new_dir("pack-update-confirm-ui"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo
	yap.setup({ { url = url, name = "demo", version = "1.0.0" } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local lock_before = read(lock_path)

	local orig_uis = vim.api.nvim_list_uis
	local ok, err = pcall(function()
		vim.api.nvim_list_uis = function()
			return { {} }
		end
		local tabs = vim.fn.tabpagenr("$")
		yap.setup({ { url = url, name = "demo" } }, opts)
		local cancel_state = drive_confirm("quit")
		local cancelled = yap.update(nil, { confirm_ui = true, self = false })
		cancel_state.done = true
		assert(cancelled.cancelled == true, vim.inspect(cancelled))
		assert(cancel_state.seen and cancel_state.action_ok, tostring(cancel_state.action_err))
		local text = table.concat(cancel_state.lines, "\n")
		assert(text:find("## demo", 1, true), text)
		assert(text:find("Revision before:", 1, true) and text:find("Revision after:", 1, true), text)
		assert(text:find(":write", 1, true) and text:find(":quit", 1, true), text)
		assert(read(lock_path) == lock_before, "cancelled confirm_ui update rewrote lockfile")
		assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/demo")) == 1, "cancelled update changed checkout")
		assert(
			#vim.fn.glob(vim.fs.joinpath(pack_dir, "start/*.yap-tmp-*"), false, true) == 0,
			"cancelled confirm_ui update left temporary checkout"
		)
		assert(vim.fn.tabpagenr("$") == tabs, "cancelled confirm_ui update left confirmation tab open")
		assert(not vim.api.nvim_buf_is_valid(cancel_state.buf), "cancelled confirmation buffer still valid")

		-- Opt in through setup opts; update() still confirms by default.
		yap.setup({ { url = url, name = "demo" } }, setup_opts(pack_dir, { confirm_ui = true }))
		local accept_state = drive_confirm("write")
		local applied = yap.update(nil, { self = false })
		accept_state.done = true
		assert(#applied.updated == 1 and #applied.failed == 0, vim.inspect(applied))
		assert(accept_state.seen and accept_state.action_ok, tostring(accept_state.action_err))
		assert(read(vim.fs.joinpath(pack_dir, "start/demo/lua/demo.lua")):find("two"), "accepted update did not advance")
		assert(vim.fn.tabpagenr("$") == tabs, "accepted confirm_ui update left confirmation tab open")
	end)
	vim.api.nvim_list_uis = orig_uis
	if not ok then
		error(err, 0)
	end
end)

test("installer: confirm_ui reports failures, skips no-op prompts, and keeps default confirm", function()
	local repo = make_repo("confirm-ui-failures", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
	})
	local pack_dir = vim.fs.joinpath(new_dir("pack-confirm-ui-failures"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo
	yap.setup({ { url = url, name = "demo", version = "1.0.0" } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")

	local orig_uis = vim.api.nvim_list_uis
	local orig_confirm = vim.fn.confirm
	local ok, err = pcall(function()
		vim.api.nvim_list_uis = function()
			return { {} }
		end
		local foreign = vim.fs.joinpath(pack_dir, "start", "broken")
		write(vim.fs.joinpath(foreign, "marker"), "keep me")
		yap.setup({
			{ url = url, name = "demo" },
			{ url = url, name = "broken" },
		}, opts)
		local state = drive_confirm("write")
		local report = yap.update(nil, { confirm_ui = true, self = false })
		state.done = true
		assert(#report.updated == 1 and #report.failed == 1, vim.inspect(report))
		assert(report.failed[1].id == "broken", vim.inspect(report.failed))
		assert(state.seen and state.action_ok, tostring(state.action_err))
		local text = table.concat(state.lines, "\n")
		assert(text:find("## broken", 1, true), text)
		assert(text:find("install path exists", 1, true), text)

		-- No pending changes: no buffer and no vim.fn.confirm call.
		local noop_state = drive_confirm("quit")
		local asked = 0
		vim.fn.confirm = function()
			asked = asked + 1
			return 1
		end
		local noop = yap.update({ "demo" }, { confirm_ui = true, self = false })
		noop_state.done = true
		assert(#noop.updated == 0 and #noop.unchanged == 1, vim.inspect(noop))
		assert(not noop_state.seen, "no-op update opened a confirmation buffer")
		assert(asked == 0, "no-op update called vim.fn.confirm")

		-- Default (confirm_ui unset): confirm=true still uses legacy vim.fn.confirm and no confirmation buffer.
		local repo2 = make_repo("confirm-ui-default", {
			{ tag = "v1.0.0", value = "one" },
			{ tag = "v1.1.0", value = "two" },
		})
		local pack2 = vim.fs.joinpath(new_dir("pack-confirm-ui-default"), "pack", "yap")
		local url2 = "file://" .. repo2
		yap.setup({ { url = url2, name = "demo", version = "1.0.0" } }, setup_opts(pack2))
		assert(#yap.sync().installed == 1, "second initial install failed")
		yap.setup({ { url = url2, name = "demo" } }, setup_opts(pack2))
		local confirm_text
		vim.fn.confirm = function(msg)
			asked = asked + 1
			confirm_text = msg
			return 2
		end
		local default_state = drive_confirm("quit")
		local cancelled = yap.update(nil, { confirm = true, self = false })
		default_state.done = true
		assert(cancelled.cancelled == true and asked == 1, vim.inspect(cancelled))
		assert(not default_state.seen, "default update opened a confirm_ui buffer")
		assert(confirm_text and confirm_text:find("demo", 1, true), tostring(confirm_text))

		-- No attached UI: confirm_ui falls back to the legacy auto-accept behavior without prompting or opening a buffer.
		vim.api.nvim_list_uis = function()
			return {}
		end
		vim.fn.confirm = function()
			asked = asked + 1
			return 2
		end
		local fallback_state = drive_confirm("quit")
		local applied = yap.update(nil, { confirm_ui = true, self = false })
		fallback_state.done = true
		assert(#applied.updated == 1 and asked == 1, vim.inspect(applied))
		assert(not fallback_state.seen, "headless confirm_ui update opened a confirmation buffer")
	end)
	vim.api.nvim_list_uis = orig_uis
	vim.fn.confirm = orig_confirm
	if not ok then
		error(err, 0)
	end
end)

test("installer: confirm_ui buffer supports sync confirmation", function()
	local repo = make_repo("sync-confirm-ui", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-sync-confirm-ui"), "pack", "yap")
	local url = "file://" .. repo
	yap.setup({ { url = url, name = "demo" } }, setup_opts(pack_dir, { confirm_ui = true }))

	local orig_uis = vim.api.nvim_list_uis
	local ok, err = pcall(function()
		vim.api.nvim_list_uis = function()
			return { {} }
		end
		local cancel_state = drive_confirm("quit")
		local cancelled = yap.sync({ confirm = true })
		cancel_state.done = true
		assert(cancelled.cancelled == true, vim.inspect(cancelled))
		assert(cancel_state.seen and cancel_state.action_ok, tostring(cancel_state.action_err))
		local text = table.concat(cancel_state.lines, "\n")
		assert(text:find("## demo", 1, true) and text:find("Source:", 1, true), text)
		assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/demo")) == 0, "cancelled sync installed demo")

		local accept_state = drive_confirm("write")
		local report = yap.sync({ confirm = true })
		accept_state.done = true
		assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
		assert(accept_state.seen and accept_state.action_ok, tostring(accept_state.action_err))
		assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/demo")) == 1, "accepted sync did not install demo")
	end)
	vim.api.nvim_list_uis = orig_uis
	if not ok then
		error(err, 0)
	end
end)

test("installer: offline partial relocation failure preserves old package kind and manifest", function()
	local f = make_partial_install("partial-reloc")
	local manifest_path = vim.fs.joinpath(f.pack_dir, ".yap-manifest.json")
	local start_dir = vim.fs.joinpath(f.pack_dir, "start", "demo")
	local opt_dir = vim.fs.joinpath(f.pack_dir, "opt", "demo")
	assert(vim.fn.isdirectory(start_dir) == 1, "partial fixture not installed at start")
	assert(vim.json.decode(read(manifest_path)).plugins.demo.kind == "start", "initial manifest kind mismatch")
	yap.setup({ { url = f.url, name = "demo", lazy = true } }, f.opts)

	local updated = yap.update(nil, { force = true, offline = true, self = false })
	assert(#updated.updated == 0 and #updated.failed == 1, vim.inspect(updated))
	assert(
		vim.fn.isdirectory(start_dir) == 1 and vim.fn.isdirectory(opt_dir) == 0,
		"failed offline update relocated partial checkout"
	)
	assert(read(f.lock_path) == f.lock_v1, "failed offline update rewrote lockfile")
	assert(
		vim.json.decode(read(manifest_path)).plugins.demo.kind == "start",
		"failed offline update changed manifest kind"
	)

	local synced = yap.sync({ offline = true })
	assert(#synced.installed == 0 and #synced.failed == 1, vim.inspect(synced))
	assert(
		vim.fn.isdirectory(start_dir) == 1 and vim.fn.isdirectory(opt_dir) == 0,
		"failed offline sync relocated partial checkout"
	)
	assert(read(f.lock_path) == f.lock_v1, "failed offline sync rewrote lockfile")
	assert(vim.json.decode(read(manifest_path)).plugins.demo.kind == "start", "failed offline sync changed manifest kind")
end)
