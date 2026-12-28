--# selene: allow(undefined_variable)
-- Concatenated with tests/suite/*.lua into one chunk by tests/run.lua; helpers share lexical scope.
---------------------------------------------------------------------------
-- Partial-clone safety / recovery
---------------------------------------------------------------------------

test("installer: complete clone works offline and restores the lockfile without lazy fetches", function()
	local repo = make_repo("full-clone-src", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
	})
	local remote = bare_remote("full-clone-remote", repo)
	-- `ext::` is a local transport that honors `--filter`, so pre-fix yap would create a blobless clone here.
	local url = "ext::git-upload-pack " .. remote
	local pack_dir = vim.fs.joinpath(new_dir("full-clone-pack"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local env = git_config_env({ { "protocol.ext.allow", "always" } })

	with_env(env, function()
		yap.setup({ { url = url, name = "demo", version = "1.0.0" } }, opts)
		local report = yap.sync()
		assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	end)
	local dir = vim.fs.joinpath(pack_dir, "start", "demo")
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("one"), "pinned version not checked out")
	local config = read(vim.fs.joinpath(dir, ".git/config"))
	assert(not config:find("promisor") and not config:find("partialclonefilter"), "clone is partial: " .. config)
	assert(not has_promisor_pack(vim.fs.joinpath(dir, ".git/objects/pack")), "clone kept promisor packs")
	local lock_v1 = read(lock_path)

	-- A complete clone contains the blobs for every fetched revision, so offline update and restore work.
	vim.fn.rename(remote, remote .. ".unreachable")
	yap.setup({ { url = url, name = "demo" } }, opts)
	local updated = yap.update(nil, { force = true, offline = true, self = false })
	assert(#updated.updated == 1 and #updated.failed == 0, vim.inspect(updated))
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("two"), "offline update lost the checked-out file")
	write(lock_path, lock_v1)
	local reverted = yap.update(nil, { target = "lockfile", force = true, offline = true, self = false })
	assert(#reverted.updated == 1 and #reverted.failed == 0, vim.inspect(reverted))
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("one"), "offline lockfile restore failed")
	vim.fn.rename(remote .. ".unreachable", remote)
end)

test("installer: update from a legacy partial checkout repairs it into a full clone", function()
	local f = make_partial_install("partial-update")
	yap.setup({ { url = f.url, name = "demo" } }, f.opts)
	local report = yap.update(nil, { force = true, self = false })
	assert(#report.updated == 1 and #report.failed == 0, vim.inspect(report))
	assert(
		read(vim.fs.joinpath(f.install_dir, "lua/demo.lua")):find("two"),
		"update from a partial checkout corrupted the working tree"
	)
	local config = read(vim.fs.joinpath(f.install_dir, ".git/config"))
	assert(not config:find("promisor") and not config:find("partialclonefilter"), "repaired clone is still partial")
	assert(
		not has_promisor_pack(vim.fs.joinpath(f.install_dir, ".git/objects/pack")),
		"repaired clone kept promisor packs"
	)
	local status = yap.status().plugins[1]
	assert(status.state == "ok" and status.rev == f.v11, vim.inspect(status))
	assert(vim.json.decode(read(f.lock_path)).plugins.demo.rev == f.v11, "lockfile was not updated")
end)

test("installer: unreachable remote preserves a legacy partial checkout on update and sync failure", function()
	local f = make_partial_install("partial-offline")
	vim.fn.rename(f.remote, f.remote .. ".unreachable")
	yap.setup({ { url = f.url, name = "demo" } }, f.opts)
	local updated = yap.update(nil, { force = true, offline = true, self = false })
	assert(#updated.updated == 0 and #updated.failed == 1, vim.inspect(updated))
	assert(read(vim.fs.joinpath(f.install_dir, "lua/demo.lua")):find("one"), "failed update replaced the old checkout")
	assert(git_rev(f.install_dir, "HEAD") == f.v10, "failed update moved HEAD")
	assert(read(f.lock_path) == f.lock_v1, "failed update rewrote the lockfile")
	assert(
		#vim.fn.glob(vim.fs.joinpath(f.pack_dir, "start/demo.yap-tmp-*"), false, true) == 0,
		"failed update left a temporary checkout"
	)

	-- sync also tries to replace the partial checkout; an unreachable source must keep it intact.
	yap.setup({ { url = f.url, name = "demo", version = "1.0.0" } }, f.opts)
	local synced = yap.sync()
	assert(#synced.installed == 0 and #synced.failed == 1, vim.inspect(synced))
	assert(
		read(vim.fs.joinpath(f.install_dir, "lua/demo.lua")):find("one"),
		"failed sync repair replaced the old checkout"
	)
	assert(git_rev(f.install_dir, "HEAD") == f.v10, "failed sync repair moved HEAD")
	assert(read(f.lock_path) == f.lock_v1, "failed sync repair rewrote the lockfile")
	vim.fn.rename(f.remote .. ".unreachable", f.remote)
end)

test("installer: sync repairs a managed checkout corrupted by the old partial local clone", function()
	local f = make_partial_install("partial-corrupt")
	-- Reproduce the old silent corruption: a local clone of the partial checkout loses promisor config, and
	-- checking out the next tag exits 0 without unpacking files.
	local corrupt = f.install_dir .. ".broken"
	vim.fn.delete(corrupt, "rf")
	sh({ "git", "clone", "-q", "--no-checkout", f.install_dir, corrupt })
	sh({ "git", "-C", corrupt, "remote", "set-url", "origin", f.url })
	vim.system({ "git", "-C", corrupt, "checkout", "-q", f.v11 }, { text = true }):wait()
	assert(
		vim.fn.filereadable(vim.fs.joinpath(corrupt, "lua/demo.lua")) == 0,
		"fixture did not reproduce the empty-checkout corruption"
	)
	assert(has_promisor_pack(vim.fs.joinpath(corrupt, ".git/objects/pack")), "corrupt fixture lacks promisor packs")
	local verify_ok, verify_err = pcall(require("yap.git").verify, corrupt)
	assert(
		not verify_ok and tostring(verify_err):find("checkout verification failed"),
		"verify did not reject the empty checkout: " .. tostring(verify_err)
	)
	vim.fn.delete(f.install_dir, "rf")
	vim.fn.rename(corrupt, f.install_dir)
	local lock = vim.json.decode(read(f.lock_path))
	lock.plugins.demo.rev = f.v11
	write(f.lock_path, vim.json.encode(lock))

	-- An unmanaged directory is left alone even when it looks like a partial checkout.
	local foreign = vim.fs.joinpath(f.pack_dir, "start", "not-yours")
	write(vim.fs.joinpath(foreign, "marker"), "keep me")

	yap.setup({ { url = f.url, name = "demo", version = "1.1.0" } }, f.opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	assert(read(vim.fs.joinpath(f.install_dir, "lua/demo.lua")):find("two"), "sync did not restore the files")
	assert(not has_promisor_pack(vim.fs.joinpath(f.install_dir, ".git/objects/pack")), "sync kept promisor packs")
	assert(not read(vim.fs.joinpath(f.install_dir, ".git/config")):find("promisor"), "sync kept partial config")
	assert(read(vim.fs.joinpath(foreign, "marker")) == "keep me", "sync touched an unmanaged directory")
end)

test("installer: submodules are complete clones and stay usable offline", function()
	local env = git_config_env({ { "protocol.file.allow", "always" } })
	with_env(env, function()
		local sub = new_dir("submodule-full-src")
		sh({ "git", "init", "-q", "-b", "main" }, sub)
		sh({ "git", "config", "user.email", "yap@example.invalid" }, sub)
		sh({ "git", "config", "user.name", "yap tests" }, sub)
		write(vim.fs.joinpath(sub, "lua/sub.lua"), 'return "s1"\n')
		sh({ "git", "add", "-A" }, sub)
		sh({ "git", "commit", "-qm", "s1" }, sub)
		local s1 = git_rev(sub, "HEAD")
		write(vim.fs.joinpath(sub, "lua/sub.lua"), 'return "s2"\n')
		sh({ "git", "commit", "-qam", "s2" }, sub)
		local s2 = git_rev(sub, "HEAD")
		local s2_blob = git_rev(sub, "HEAD:lua/sub.lua")
		local sub_remote = bare_remote("submodule-full-remote", sub)

		local parent = new_dir("submodule-full-parent")
		sh({ "git", "init", "-q", "-b", "main" }, parent)
		sh({ "git", "config", "user.email", "yap@example.invalid" }, parent)
		sh({ "git", "config", "user.name", "yap tests" }, parent)
		sh({ "git", "submodule", "add", "-q", "file://" .. sub_remote, "deps/sub" }, parent)
		local parent_sub = vim.fs.joinpath(parent, "deps/sub")
		sh({ "git", "checkout", "-q", s1 }, parent_sub)
		write(vim.fs.joinpath(parent, "lua/demo.lua"), 'return { v = "one" }\n')
		sh({ "git", "add", "-A" }, parent)
		sh({ "git", "commit", "-qm", "v1.0.0" }, parent)
		sh({ "git", "tag", "v1.0.0" }, parent)
		sh({ "git", "checkout", "-q", s2 }, parent_sub)
		write(vim.fs.joinpath(parent, "lua/demo.lua"), 'return { v = "two" }\n')
		sh({ "git", "add", "-A" }, parent)
		sh({ "git", "commit", "-qm", "v1.1.0" }, parent)
		sh({ "git", "tag", "v1.1.0" }, parent)
		local parent_remote = bare_remote("submodule-full-parent-remote", parent)
		local url = "file://" .. parent_remote
		local pack_dir = vim.fs.joinpath(new_dir("submodule-full-pack"), "pack", "yap")
		local opts = setup_opts(pack_dir)

		yap.setup({ { url = url, name = "demo", version = "1.0.0" } }, opts)
		local report = yap.sync()
		assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
		local dir = vim.fs.joinpath(pack_dir, "start", "demo")
		local sub_dir = vim.fs.joinpath(dir, "deps/sub")
		local sub_gitdir = vim.fs.joinpath(dir, ".git/modules/deps/sub")
		assert(read(vim.fs.joinpath(sub_dir, "lua/sub.lua")):find("s1"), "submodule was not checked out")
		local config = read(vim.fs.joinpath(sub_gitdir, "config"))
		assert(
			not config:find("promisor") and not config:find("partialclonefilter"),
			"submodule clone is partial: " .. config
		)
		assert(not has_promisor_pack(vim.fs.joinpath(sub_gitdir, "objects/pack")), "submodule kept promisor packs")

		-- The submodule has the other revision's blob locally: no lazy fetch is needed offline.
		vim.fn.rename(sub_remote, sub_remote .. ".unreachable")
		local res = vim.system({ "git", "-C", sub_dir, "cat-file", "-e", s2_blob }, { text = true }):wait()
		assert(res.code == 0, "submodule object missing offline: " .. tostring(res.stderr))
		vim.fn.rename(sub_remote .. ".unreachable", sub_remote)

		-- Updating the parent advances the submodule with another full clone.
		yap.setup({ { url = url, name = "demo" } }, opts)
		local updated = yap.update(nil, { force = true, self = false })
		assert(#updated.updated == 1 and #updated.failed == 0, vim.inspect(updated))
		assert(read(vim.fs.joinpath(sub_dir, "lua/sub.lua")):find("s2"), "submodule was not advanced on update")
		local updated_config = read(vim.fs.joinpath(sub_gitdir, "config"))
		assert(not updated_config:find("promisor"), "updated submodule clone is partial: " .. updated_config)
		assert(not has_promisor_pack(vim.fs.joinpath(sub_gitdir, "objects/pack")), "updated submodule kept promisor packs")
	end)
end)
