--- yap test suite. Run with:  nvim -l tests/run.lua
---
--- Everything is local: repositories are created under a temporary directory, so the suite never touches the network.
--- Startup/lazy behaviour runs in child Neovim processes because the ordering it tests only exists during real startup.
local source = debug.getinfo(1, "S").source:sub(2)
local ROOT = vim.fn.fnamemodify(source, ":p:h:h")
vim.opt.rtp:append(ROOT)

local yap = require("yap")

local TMP = vim.fs.joinpath(vim.fn.stdpath("cache"), "yap-tests-" .. tostring(vim.uv.os_getpid()))
vim.fn.delete(TMP, "rf")
vim.fn.mkdir(TMP, "p")

local tests = {}
local function test(name, fn)
	tests[#tests + 1] = { name = name, fn = fn }
end

local function sh(cmd, cwd)
	local res = vim.system(cmd, { cwd = cwd, text = true }):wait()
	if res.code ~= 0 then
		error(
			("%s failed (%d):\n%s\n%s"):format(table.concat(cmd, " "), res.code or -1, res.stdout or "", res.stderr or ""),
			0
		)
	end
	return res.stdout or ""
end

local function write(path, content)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	vim.fn.writefile(vim.split(content, "\n"), path)
end

local function read(path)
	return table.concat(vim.fn.readfile(path), "\n")
end

local counter = 0
local function new_dir(label)
	counter = counter + 1
	local dir = vim.fs.joinpath(TMP, ("%03d-%s"):format(counter, label))
	vim.fn.delete(dir, "rf")
	vim.fn.mkdir(dir, "p")
	return dir
end

--- Create a git repository with one file changed per version: `versions = { {tag="v1.0.0", value="one"}, ... }`.
local function make_repo(label, versions)
	local dir = new_dir(label)
	sh({ "git", "init", "-q", "-b", "main" }, dir)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, dir)
	sh({ "git", "config", "user.name", "yap tests" }, dir)
	for _, version in ipairs(versions) do
		write(vim.fs.joinpath(dir, "lua/demo.lua"), ("return { v = %q }"):format(version.value))
		write(
			vim.fs.joinpath(dir, "plugin/demo.lua"),
			("vim.g.demo_plugin = (vim.g.demo_plugin or 0) + 1\nvim.g.demo_version = %q"):format(version.value)
		)
		write(vim.fs.joinpath(dir, "after/plugin/demo.lua"), "vim.g.demo_after = (vim.g.demo_after or 0) + 1\n")
		sh({ "git", "add", "-A" }, dir)
		sh({ "git", "commit", "-qm", version.tag }, dir)
		sh({ "git", "tag", version.tag }, dir)
	end
	return dir
end

--- A local directory plugin (no git), for startup source-order tests.
local function make_local_plugin(label, order)
	local dir = new_dir(label)
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		("vim.g.order = (vim.g.order or '') .. %q\nvim.api.nvim_create_user_command('LocalCmd', function() vim.g.local_ran = true end, { force = true })\n"):format(
			order
		)
	)
	write(vim.fs.joinpath(dir, "after/plugin/plugin.lua"), "vim.g.local_after = (vim.g.local_after or 0) + 1\n")
	write(vim.fs.joinpath(dir, "lua/localmod.lua"), "return { ok = true }\n")
	return dir
end

local function setup_opts(pack_dir, extra)
	return vim.tbl_extend("force", {
		pack_dir = pack_dir,
	}, extra or {})
end

local function with_env(vars, fn)
	local saved = {}
	for k, v in pairs(vars) do
		saved[k] = vim.env[k]
		vim.env[k] = v
	end
	local ok, err = pcall(fn)
	for k, v in pairs(saved) do
		vim.env[k] = v
	end
	if not ok then
		error(err, 0)
	end
end

local function git_config_env(entries)
	local vars = { GIT_CONFIG_COUNT = tostring(#entries) }
	for i, entry in ipairs(entries) do
		vars["GIT_CONFIG_KEY_" .. (i - 1)] = entry[1]
		vars["GIT_CONFIG_VALUE_" .. (i - 1)] = entry[2]
	end
	return vars
end

--- A bare local remote that honors filters, used to build partial-clone fixtures on purpose.
local function bare_remote(label, src)
	local remote = new_dir(label)
	sh({ "git", "clone", "-q", "--bare", src, remote })
	sh({ "git", "-C", remote, "config", "uploadpack.allowFilter", "true" })
	sh({ "git", "-C", remote, "config", "uploadpack.allowAnySHA1InWant", "true" })
	return remote
end

local function has_promisor_pack(dir)
	return #vim.fn.glob(vim.fs.joinpath(dir, "*.promisor"), false, true) > 0
end

local function git_rev(repo, ref)
	return sh({ "git", "-C", repo, "rev-parse", ref }):gsub("%s+$", "")
end

--- Install a plugin through yap, then replace its directory with a blobless checkout of the locked tag,
--- reproducing the state older yap created for network installs.
local function make_partial_install(label)
	local repo = make_repo(label .. "-src", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
	})
	local remote = bare_remote(label .. "-remote", repo)
	local url = "file://" .. remote
	local pack_dir = vim.fs.joinpath(new_dir(label .. "-pack"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	yap.setup({ { url = url, name = "demo", version = "1.0.0" } }, opts)
	local first = yap.sync()
	assert(#first.installed == 1 and #first.failed == 0, vim.inspect(first))
	local install_dir = vim.fs.joinpath(pack_dir, "start", "demo")
	local lock_v1 = read(lock_path)
	vim.fn.delete(install_dir, "rf")
	sh({ "git", "clone", "-q", "--no-checkout", "--filter=blob:none", url, install_dir })
	sh({ "git", "-C", install_dir, "checkout", "-q", "v1.0.0" })
	assert(read(vim.fs.joinpath(install_dir, ".git/config")):find("promisor"), "fixture is not a partial clone")
	assert(read(vim.fs.joinpath(install_dir, "lua/demo.lua")):find("one"), "fixture checkout is incomplete")
	return {
		remote = remote,
		url = url,
		pack_dir = pack_dir,
		opts = opts,
		lock_path = lock_path,
		install_dir = install_dir,
		lock_v1 = lock_v1,
		v10 = git_rev(remote, "v1.0.0"),
		v11 = git_rev(remote, "v1.1.0"),
	}
end

local function run_child(label, pre, body, argv)
	local init = vim.fs.joinpath(TMP, label .. "-init.lua")
	write(
		init,
		table.concat({
			("vim.opt.rtp:append(%q)"):format(ROOT),
			"vim.opt.swapfile = false",
			"local yap = require('yap')",
			pre or "",
			"vim.api.nvim_create_autocmd('VimEnter', { callback = function()",
			"  local ok, err = pcall(function()",
			body,
			"  end)",
			"  if ok then",
			"    print('CHILD_OK')",
			"    vim.cmd('qa!')",
			"  else",
			"    print('CHILD_FAIL: ' .. tostring(err))",
			"    vim.cmd('cq')",
			"  end",
			"end })",
		}, "\n")
	)
	local cmd = { "nvim", "--headless", "-u", init, "-i", "NONE" }
	if argv then
		vim.list_extend(cmd, argv)
	end
	local res = vim.system(cmd, { text = true, timeout = 60000 }):wait()
	assert(
		res.code == 0,
		("child %s failed (%d)\nstdout:\n%s\nstderr:\n%s"):format(label, res.code or -1, res.stdout or "", res.stderr or "")
	)
end

---------------------------------------------------------------------------
-- Specification / planner
---------------------------------------------------------------------------

test("compile: identity, package kind and routes", function()
	local compiled = yap.compile({
		{ "author/start-plugin.nvim" },
		{ "author/lazy-plugin", name = "lazy", cmd = "LazyCmd", event = "User YapTest", ft = "lua" },
		{ "author/parent", dependencies = { "author/eager-dep", { "author/forced-opt-dep", lazy = true } } },
	})
	local start = compiled.registry["start-plugin.nvim"]
	assert(start, "identity keeps the repository basename")
	assert(start.eager == true and start.pack_kind == "start", "plugin without triggers is start/eager")
	local lazy = compiled.registry.lazy
	assert(lazy.eager == false and lazy.pack_kind == "opt", "triggered plugin is opt")
	assert(compiled.registry["eager-dep"].pack_kind == "start", "dep of eager plugin uses start/")
	assert(compiled.registry["forced-opt-dep"].pack_kind == "opt", "lazy=true dep stays opt/")
	assert(vim.tbl_contains(compiled.routes.cmds.LazyCmd, "lazy"))
	assert(vim.tbl_contains(compiled.routes.fts.lua, "lazy"))
	-- compile exposes no sorted `order` anymore: only the installer sorts (for lockfile/install order), asserted by
	-- the lock-determinism test. compile keeps spec insertion order.
	assert(vim.tbl_count(compiled.registry) == 5, "registry holds every spec")
end)

test("compile: duplicate identity is rejected", function()
	local ok, err = pcall(yap.compile, {
		{ "author/a", name = "same" },
		{ "author/b", name = "same" },
	})
	assert(not ok and tostring(err):find("duplicate"), tostring(err))
end)

test("compile: circular dependency is rejected", function()
	local ok, err = pcall(yap.compile, {
		{ "author/a", name = "a", dependencies = { "b" } },
		{ "author/b", name = "b", dependencies = { "a" } },
	})
	assert(not ok and tostring(err):find("circular"), tostring(err))
end)

test("compile: glob characters in a name are rejected", function()
	local ok, err = pcall(yap.compile, { { "author/a", name = "bad*name" } })
	assert(not ok and tostring(err):find("glob"), tostring(err))
end)

test("compile: malformed spec shapes are rejected, not silently dropped", function()
	-- Map-shaped/sparse arrays would be read as empty by ipairs, silently
	-- making a lazy spec eager (or triggerless); empty dev/module values
	-- would overwrite src / register a dead route.
	local bad_specs = {
		{ { "author/a", dev_path = 42 }, "dev_path must be a non-empty string" },
		{ { "author/a", dev_path = "" }, "dev_path must be a non-empty string" },
		{ { "author/a", dev = 42 }, "dev must be a boolean or a path string" },
		{ { "author/a", module = "" }, "module must not be empty" },
		{ { "author/a", module = { [1] = "a", [3] = "b" } }, "module must be an array" },
		{ { "author/a", ft = { lua = true } }, "ft must be an array" },
		{ { "author/a", cmd = { [2] = "A" } }, "cmd must be an array" },
		{ { "author/a", event = { pattern = "*.rs" } }, "event must be an array" },
		{ { "author/a", keys = { lhs = "<F9>" } }, "keys must be an array" },
		{ { "author/a", keys = { { lhs = "x", ft = { lua = true } } } }, "keys[1].ft must be a string or string[]" },
		{ { "author/a", keys = { { lhs = "x", mode = { n = true } } } }, "mode must be a string or string[]" },
		{ { "author/a", after = { b = true } }, "after must be an array" },
		{ { "author/a", dependencies = { b = true } }, "dependencies must be a string, name array, or spec array" },
		{ { "author/a", build = { cmd = "make" } }, "build must be a string, function, false" },
		{ { "author/a", silent = 1 }, "silent must be a boolean" },
		{ { "author/a", pin = "yes" }, "pin must be a boolean" },
		{ { [1] = "author/a", [0] = "x", lazy = true }, "must not be sparse" },
	}
	for _, case in ipairs(bad_specs) do
		local ok, err = pcall(yap.compile, { case[1] })
		assert(not ok and tostring(err):find(case[2], 1, true), ("%s -> %s"):format(case[2], tostring(err)))
	end

	local ok, err = pcall(yap.compile, { { "author/a", dev = true } }, { dev = { path = "" } })
	assert(not ok and tostring(err):find("opts.dev.path must be a non-empty string", 1, true), tostring(err))
	ok, err = pcall(yap.compile, { { "author/a", dev = true } }, { dev_root = {} })
	assert(not ok and tostring(err):find("opts.dev_root must be a non-empty string", 1, true), tostring(err))
	ok, err = pcall(yap.compile, { { "author/a" } }, { dev = { patterns = { a = true } } })
	assert(not ok and tostring(err):find("opts.dev.patterns must be an array of strings", 1, true), tostring(err))

	-- Valid forms stay valid: event map form, empty mode (lazy, no handler),
	-- optional = false (matches yap; must not warn or suppress a later warning).
	local compiled = yap.compile({
		{ "author/a", event = { event = "BufReadPre", pattern = "*.rs" } },
		{ "author/b", keys = { { lhs = "x", mode = {} } } },
		{ "author/c", optional = false },
		{ "author/d", optional = true },
	})
	assert(compiled.registry.a.has_route, "event map form still routes")
	assert(compiled.registry.b.has_route and not compiled.registry.b.eager, "empty mode stays lazy")
	local optional_warnings = 0
	for _, diag in ipairs(compiled.diagnostics) do
		if diag.detail and diag.detail:find("'optional'", 1, true) then
			optional_warnings = optional_warnings + 1
			assert(diag.detail:find("author/d", 1, true), diag.detail)
		end
	end
	assert(optional_warnings == 1, "only optional = true warns, exactly once")

	-- Dot-prefixed [1] is a local path, and dev.patterns must not rewrite it.
	local local_compiled = yap.compile({ { ".hidden/myproj" } }, { dev = { patterns = { "myproj" } } })
	local entry = local_compiled.registry.myproj
	assert(entry.local_plugin == true, ".hidden/myproj is local")
	assert(entry.src == ".hidden/myproj", "dev.patterns does not overwrite a local source: " .. entry.src)
end)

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

---------------------------------------------------------------------------
-- Startup and lazy activation (child Neovim processes)
---------------------------------------------------------------------------

test("startup: local start package sources once, config sees plugin and after files", function()
	local dir = make_local_plugin("local-start", "S")
	run_child(
		"local-start",
		("yap.setup({ { dir = %q, name = 'local-start', config = function() vim.g.local_config = (vim.g.local_config or 0) + 1; vim.g.local_config_order = vim.g.order; vim.g.local_config_after = vim.g.local_after end } })"):format(
			dir
		),
		table.concat({
			"assert(vim.g.order == 'S', 'plugin order ' .. tostring(vim.g.order))",
			"assert(vim.g.local_after == 1, 'after count ' .. tostring(vim.g.local_after))",
			"assert(vim.g.local_config == 1, 'config count ' .. tostring(vim.g.local_config))",
			"assert(vim.g.local_config_order == 'S', 'config ran before plugin/: ' .. tostring(vim.g.local_config_order))",
			"assert(vim.g.local_config_after == 1, 'config ran before after/plugin/: ' .. tostring(vim.g.local_config_after))",
			"assert(vim.fn.exists(':LocalCmd') == 2, 'plugin command missing')",
		}, "\n")
	)
end)

test("startup: init runs inside setup(), before the plugin round and config", function()
	-- lazy.nvim users disable netrw with `vim.g.loaded_netrw` guards that must land before Neovim's
	-- startup plugin round sources `runtime/plugin/netrwPlugin.vim`. yap runs `init` synchronously in
	-- setup(), so a global set there is visible to plugin/ files sourced in that round; `config` runs
	-- after its own plugin/ and after/plugin/ files (load-relative) and sees it too. Locks both halves.
	local dir = new_dir("guard-order")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.seq = (vim.g.seq or '') .. 'p'\nvim.g.guard_at_plugin = tostring(vim.g.guard)\n"
	)
	run_child(
		"guard-order",
		(table.concat({
			"yap.setup({ { dir = %q, name = 'guard-order',",
			"  init = function() vim.g.seq = (vim.g.seq or '') .. 'i'; vim.g.guard = 'set-in-init' end,",
			"  config = function() vim.g.seq = vim.g.seq .. 'c'; vim.g.guard_at_config = vim.g.guard end } })",
		}, "\n")):format(dir),
		table.concat({
			"assert(vim.g.seq == 'ipc', 'order ' .. tostring(vim.g.seq))",
			"assert(vim.g.guard_at_plugin == 'set-in-init', 'plugin saw ' .. tostring(vim.g.guard_at_plugin))",
			"assert(vim.g.guard_at_config == 'set-in-init', 'config saw ' .. tostring(vim.g.guard_at_config))",
		}, "\n")
	)
end)

test("startup: eager config runs before the startup buffer is entered", function()
	local dir = make_local_plugin("config-bufenter", "C")
	local startup_dir = new_dir("config-bufenter-startup")
	run_child(
		"config-bufenter",
		(table.concat({
			"yap.setup({ { dir = %q, name = 'config-bufenter',",
			"  config = function()",
			"    vim.g.config_did_enter = vim.v.vim_did_enter",
			"    vim.api.nvim_create_autocmd('BufEnter', { callback = function() vim.g.config_saw_startup_buf = true end })",
			"  end } })",
		}, "\n")):format(dir),
		table.concat({
			"assert(vim.g.config_did_enter == 0, 'config ran with vim_did_enter already set')",
			"assert(vim.g.config_saw_startup_buf, 'config ran after the startup buffer was entered')",
		}, "\n"),
		{ startup_dir }
	)
end)

test("startup: VimEnter finalizer still configures when loadplugins is disabled after setup()", function()
	-- The after/plugin hook is only sourced while 'loadplugins' is on. If the vimrc turns it off after setup(),
	-- Neovim never sources native start packages; the VimEnter finalizer still runs config once. That edge is
	-- documented: config does not run first, the files are simply never sourced. Turning 'loadplugins' off
	-- before setup() follows the normal plugin -> after/plugin -> config rule (test below).
	local dir = make_local_plugin("late-noplugin", "N")
	run_child(
		"late-noplugin",
		(table.concat({
			"yap.setup({ { dir = %q, name = 'late-noplugin',",
			"  config = function()",
			"    vim.g.late_config = (vim.g.late_config or 0) + 1",
			"    vim.g.late_config_at = vim.v.vim_did_enter",
			"    vim.g.late_config_saw_plugin = vim.g.order",
			"  end } })",
			"vim.go.loadplugins = false",
		}, "\n")):format(dir),
		table.concat({
			"assert(vim.g.late_config == 1, 'config count ' .. tostring(vim.g.late_config))",
			"assert(vim.g.late_config_at == 1, 'config did not run from the VimEnter finalizer')",
			"assert(vim.g.late_config_saw_plugin == nil, 'native start plugin was sourced with loadplugins off')",
		}, "\n")
	)
end)

test("startup: eager config runs after its own and other plugins' after/plugin scripts", function()
	-- Load-relative contract: config never runs before its own plugin/ or after/plugin/ files are sourced. At startup
	-- it lands after the whole native after/plugin pass too ("pac" for this plugin, and the other plugin's scripts
	-- have already run), while still before the first startup buffer.
	local dir = new_dir("config-after-order")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.seq = (vim.g.seq or '') .. 'p'\n")
	write(vim.fs.joinpath(dir, "after/plugin/plugin.lua"), "vim.g.seq = (vim.g.seq or '') .. 'a'\n")
	local other = new_dir("config-after-other")
	write(vim.fs.joinpath(other, "plugin/plugin.lua"), "vim.g.other_plugin = 1\n")
	write(vim.fs.joinpath(other, "after/plugin/plugin.lua"), "vim.g.other_after = (vim.g.other_after or 0) + 1\n")
	run_child(
		"config-after-order",
		(table.concat({
			"yap.setup({ { dir = %q, name = 'config-after-other' },",
			"  { dir = %q, name = 'config-after-order', config = function()",
			"    vim.g.seq = vim.g.seq .. 'c'",
			"    vim.g.config_saw_other_plugin = vim.g.other_plugin",
			"    vim.g.config_saw_other_after = vim.g.other_after",
			"    vim.g.config_did_enter = vim.v.vim_did_enter",
			"  end } })",
		}, "\n")):format(other, dir),
		table.concat({
			"assert(vim.g.seq == 'pac', 'order ' .. tostring(vim.g.seq))",
			"assert(vim.g.config_saw_other_plugin == 1, 'other plugin/ missing at config')",
			"assert(vim.g.config_saw_other_after == 1, 'other after/plugin missing at config')",
			"assert(vim.g.config_did_enter == 0, 'config ran at VimEnter')",
		}, "\n")
	)
end)

test("startup: loadplugins off before setup keeps config after plugin/ and after/plugin/", function()
	-- Same load-relative rule when native plugin loading is disabled at setup(): yap activates and sources the
	-- package inside setup(), then configures it (plugin -> after/plugin -> config), all before VimEnter.
	local dir = new_dir("noplugins-before")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.seq = (vim.g.seq or '') .. 'p'\n")
	write(vim.fs.joinpath(dir, "after/plugin/plugin.lua"), "vim.g.seq = (vim.g.seq or '') .. 'a'\n")
	run_child(
		"noplugins-before",
		(table.concat({
			"vim.go.loadplugins = false",
			"yap.setup({ { dir = %q, name = 'noplugins-before', config = function()",
			"  vim.g.seq = vim.g.seq .. 'c'",
			"  vim.g.config_at_setup = vim.g.seq",
			"  vim.g.config_did_enter = vim.v.vim_did_enter",
			"  vim.g.config_count = (vim.g.config_count or 0) + 1",
			"end } })",
			"vim.g.seq_after_setup = vim.g.seq",
		}, "\n")):format(dir),
		table.concat({
			"assert(vim.g.seq == 'pac', 'order ' .. tostring(vim.g.seq))",
			"assert(vim.g.seq_after_setup == 'pac', 'config did not run inside setup(): ' .. tostring(vim.g.seq_after_setup))",
			"assert(vim.g.config_at_setup == 'pac', 'config saw ' .. tostring(vim.g.config_at_setup))",
			"assert(vim.g.config_did_enter == 0, 'config ran at VimEnter')",
			"assert(vim.g.config_count == 1, 'config count ' .. tostring(vim.g.config_count))",
		}, "\n")
	)
end)

test("startup: managed start package sources once via packloadall", function()
	local repo = make_repo("start-managed", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-start"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", lazy = true } }, opts)
	yap.sync()
	-- Reload as eager; sync moves opt -> start.
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	yap.sync()
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/demo")) == 1, "moved to start")

	run_child(
		"start-managed",
		("yap.setup({ { url = 'file://%s', name = 'demo', config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })"):format(
			repo,
			pack_dir
		),
		table.concat({
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.demo_after == 1, 'after count ' .. tostring(vim.g.demo_after))",
			"assert(vim.g.demo_config == 1, 'config count ' .. tostring(vim.g.demo_config))",
			"assert(vim.g.demo_version == 'one')",
		}, "\n")
	)
end)

test("extras: setup() registers no command; yap.extras.setup() registers :Yap once", function()
	local repo = make_repo("extras", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-extras"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	yap.sync()

	run_child(
		"extras",
		("yap.setup({ { url = 'file://%s', name = 'demo' } }, { pack_dir = %q })"):format(repo, pack_dir),
		table.concat({
			"assert(vim.fn.exists(':Yap') == 0, 'setup() must not register :Yap')",
			"require('yap.extras').setup()",
			"require('yap.extras').setup()",
			"assert(vim.fn.exists(':Yap') == 2, ':Yap registered after extras.setup()')",
			-- no subcommand: warns, must not error
			"vim.cmd('Yap')",
		}, "\n")
	)
end)

test("startup: event trigger before the plugin phase sources plugin/after once", function()
	local repo = make_repo("event-managed", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-event"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", event = "User YapTrigger", lazy = true } }, opts)
	yap.sync()

	run_child(
		"event",
		("yap.setup({ { url = 'file://%s', name = 'demo', event = 'User YapTrigger', config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })\nvim.cmd('doautocmd User YapTrigger')"):format(
			repo,
			pack_dir
		),
		table.concat({
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.demo_after == 1, 'after count ' .. tostring(vim.g.demo_after))",
			"assert(vim.g.demo_config == 1, 'config count ' .. tostring(vim.g.demo_config))",
		}, "\n")
	)
end)

test("startup: command typed during startup is replayed at VimEnter", function()
	local repo = make_repo("startup-cmd", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-startup-cmd"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", cmd = "YapStartupCmd", lazy = true } }, opts)
	yap.sync()

	-- Replace the fixture plugin file with one that defines the trigger command and records its execution.
	for _, rev in ipairs(vim.split(sh({ "git", "tag" }, repo), "\n", { trimempty = true })) do
		-- no-op: keep the list deterministic; the installed checkout is edited directly for this test only
		_ = rev
	end
	local plugin_file = vim.fs.joinpath(pack_dir, "opt/demo/plugin/demo.lua")
	write(
		plugin_file,
		table.concat({
			"vim.g.demo_plugin = (vim.g.demo_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapStartupCmd', function() vim.g.startup_cmd_ran = (vim.g.startup_cmd_ran or 0) + 1 end, { force = true })",
		}, "\n")
	)

	run_child(
		"startup-cmd",
		("yap.setup({ { url = 'file://%s', name = 'demo', cmd = 'YapStartupCmd' } }, { pack_dir = %q })\nvim.cmd('YapStartupCmd')"):format(
			repo,
			pack_dir
		),
		table.concat({
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.startup_cmd_ran == 1, 'command ran ' .. tostring(vim.g.startup_cmd_ran))",
		}, "\n")
	)
end)

test("startup: command trigger after startup loads dependencies first", function()
	local a = make_repo("dep-a", { { tag = "v1.0.0", value = "one" } })
	local b = make_repo("dep-b", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-deps"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. a, name = "dep-a", lazy = true },
		{ url = "file://" .. b, name = "dep-b", cmd = "DepCmd", dependencies = { "dep-a" }, lazy = true },
	}, opts)
	yap.sync()

	-- Give each installed plugin an order marker and a command.
	write(
		vim.fs.joinpath(pack_dir, "opt/dep-a/plugin/demo.lua"),
		"vim.g.order = (vim.g.order or '') .. 'A'\nvim.api.nvim_create_user_command('DepACmd', function() end, { force = true })"
	)
	write(
		vim.fs.joinpath(pack_dir, "opt/dep-b/plugin/demo.lua"),
		"vim.g.order = (vim.g.order or '') .. 'B'\nvim.api.nvim_create_user_command('DepCmd', function() vim.g.dep_cmd_ran = true end, { force = true })"
	)

	run_child(
		"deps",
		("yap.setup({ { url = 'file://%s', name = 'dep-a', lazy = true }, { url = 'file://%s', name = 'dep-b', cmd = 'DepCmd', dependencies = { 'dep-a' }, lazy = true, config = function() vim.g.dep_config = (vim.g.dep_config or 0) + 1 end } }, { pack_dir = %q })"):format(
			a,
			b,
			pack_dir
		),
		table.concat({
			"vim.cmd('DepCmd')",
			"assert(vim.g.order == 'AB', 'dependency order ' .. tostring(vim.g.order))",
			"assert(vim.g.dep_cmd_ran == true, 'command did not run')",
			"assert(vim.g.dep_config == 1, 'config count ' .. tostring(vim.g.dep_config))",
			"assert(vim.fn.exists(':DepACmd') == 2, 'dependency plugin was not sourced')",
		}, "\n")
	)
end)

test("startup: filetype trigger activates the plugin and replays FileType", function()
	local repo = make_repo("ft-managed", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-ft"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", ft = "yapft" } }, opts)
	yap.sync()

	run_child(
		"ft",
		("yap.setup({ { url = 'file://%s', name = 'demo', ft = 'yapft', config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })"):format(
			repo,
			pack_dir
		),
		table.concat({
			"vim.bo.filetype = 'yapft'",
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.demo_config == 1, 'config count ' .. tostring(vim.g.demo_config))",
		}, "\n")
	)
end)

test("startup: key trigger loads the plugin once and runs the declared rhs", function()
	local repo = make_repo("keys-managed", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-keys"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{
			url = "file://" .. repo,
			name = "demo",
			keys = { {
				"<F6>",
				rhs = function()
					vim.g.key_rhs = true
				end,
			} },
		},
	}, opts)
	yap.sync()

	local key_body = table.concat({
		"  local lhs = '<F6>'",
		"  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), 'mx', false)",
		"  assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
		"  assert(vim.g.demo_config == 1, 'config count ' .. tostring(vim.g.demo_config))",
		"  assert(vim.g.key_rhs == true, 'declared rhs did not run')",
	}, "\n")
	run_child(
		"keys",
		("yap.setup({ { url = 'file://%s', name = 'demo', keys = { { '<F6>', rhs = function() vim.g.key_rhs = true end } }, config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })"):format(
			repo,
			pack_dir
		),
		key_body
	)
end)

local function run_child_args(label, extra_args, pre, body)
	local init = vim.fs.joinpath(TMP, label .. "-init.lua")
	write(
		init,
		table.concat({
			("vim.opt.rtp:append(%q)"):format(ROOT),
			"vim.opt.swapfile = false",
			"local yap = require('yap')",
			pre or "",
			"vim.api.nvim_create_autocmd('VimEnter', { callback = function()",
			"  local ok, err = pcall(function()",
			body,
			"  end)",
			"  if ok then",
			"    print('CHILD_OK')",
			"    vim.cmd('qa!')",
			"  else",
			"    print('CHILD_FAIL: ' .. tostring(err))",
			"    vim.cmd('cq')",
			"  end",
			"end })",
		}, "\n")
	)
	local cmd = { "nvim", "--headless", "-u", init, "-i", "NONE" }
	vim.list_extend(cmd, extra_args or {})
	local res = vim.system(cmd, { text = true, timeout = 60000 }):wait()
	assert(
		res.code == 0,
		("child %s failed (%d)\nstdout:\n%s\nstderr:\n%s"):format(label, res.code or -1, res.stdout or "", res.stderr or "")
	)
end

test("startup: CLI file FileType after load_plugins() sources plugin/ and after/plugin/ once", function()
	local repo = make_repo("cli-ft", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-cli-ft"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", ft = "lua" } }, opts)
	yap.sync()

	local target = vim.fs.joinpath(TMP, "cli-ft-target.lua")
	write(target, "-- lua file")
	run_child_args(
		"cli-ft",
		{ target },
		("yap.setup({ { url = 'file://%s', name = 'demo', ft = 'lua', config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })"):format(
			repo,
			pack_dir
		),
		table.concat({
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.demo_after == 1, 'after count ' .. tostring(vim.g.demo_after))",
			"assert(vim.g.demo_config == 1, 'config count ' .. tostring(vim.g.demo_config))",
		}, "\n")
	)
end)

test("startup: --noplugin trigger sources plugin/ and after/plugin/ once", function()
	local repo = make_repo("noplugin", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-noplugin"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", event = "User YapNoPlugin" } }, opts)
	yap.sync()

	run_child_args(
		"noplugin",
		{ "--noplugin" },
		("yap.setup({ { url = 'file://%s', name = 'demo', event = 'User YapNoPlugin', config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })\nvim.cmd('doautocmd User YapNoPlugin')"):format(
			repo,
			pack_dir
		),
		table.concat({
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.demo_after == 1, 'after count ' .. tostring(vim.g.demo_after))",
			"assert(vim.g.demo_config == 1, 'config count ' .. tostring(vim.g.demo_config))",
		}, "\n")
	)
end)

test("startup: trigger inside after/plugin/ phase sources plugin/ and after/plugin/ once", function()
	local starter = make_repo("starter", { { tag = "v1.0.0", value = "s" } })
	local lazy = make_repo("after-triggered", { { tag = "v1.0.0", value = "l" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-after-phase"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. starter, name = "starter" },
		{ url = "file://" .. lazy, name = "demo", event = "User YapFromAfter" },
	}, opts)
	yap.sync()

	write(
		vim.fs.joinpath(pack_dir, "start/starter/plugin/demo.lua"),
		"vim.g.starter_plugin = (vim.g.starter_plugin or 0) + 1"
	)
	write(vim.fs.joinpath(pack_dir, "start/starter/after/plugin/demo.lua"), "vim.cmd('doautocmd User YapFromAfter')")
	run_child(
		"after-phase",
		("yap.setup({ { url = 'file://%s', name = 'starter' }, { url = 'file://%s', name = 'demo', event = 'User YapFromAfter', config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })"):format(
			starter,
			lazy,
			pack_dir
		),
		table.concat({
			"assert(vim.g.starter_plugin == 1, 'starter count ' .. tostring(vim.g.starter_plugin))",
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.demo_after == 1, 'after count ' .. tostring(vim.g.demo_after))",
			"assert(vim.g.demo_config == 1, 'config count ' .. tostring(vim.g.demo_config))",
		}, "\n")
	)
end)

test("startup: packloadall before setup() still loads opt/ plugin/ and after/plugin/ once", function()
	local lazy = make_repo("packload-o", { { tag = "v1.0.0", value = "o" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-packload"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. lazy, name = "demo", event = "User YapPackload" },
	}, opts)
	yap.sync()

	run_child(
		"packloadall",
		("vim.cmd('packloadall')\nyap.setup({ { url = 'file://%s', name = 'demo', event = 'User YapPackload', config = function() vim.g.demo_config = (vim.g.demo_config or 0) + 1 end } }, { pack_dir = %q })\nvim.cmd('doautocmd User YapPackload')"):format(
			lazy,
			pack_dir
		),
		table.concat({
			"assert(vim.g.demo_plugin == 1, 'demo plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.demo_after == 1, 'demo after count ' .. tostring(vim.g.demo_after))",
			"assert(vim.g.demo_config == 1, 'demo config count ' .. tostring(vim.g.demo_config))",
		}, "\n")
	)
end)

test("self: detect_dir locates the checkout the modules were loaded from", function()
	local selfmod = require("yap.internal.self")
	assert(selfmod.detect_dir() == ROOT, "detect_dir: " .. tostring(selfmod.detect_dir()))
end)

test("update: self-update fast-forwards a clean default-branch clone only", function()
	local upstream = new_dir("self-upstream")
	sh({ "git", "init", "-q", "-b", "main" }, upstream)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, upstream)
	sh({ "git", "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, upstream)
	sh({ "git", "commit", "-qm", "one" }, upstream)
	local clone = vim.fs.joinpath(TMP, "self-checkout")
	sh({ "git", "clone", "-q", upstream, clone })

	local function advance_upstream(msg)
		write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), ("return { %q }\n"):format(msg))
		sh({ "git", "commit", "-qam", msg }, upstream)
		return sh({ "git", "rev-parse", "HEAD" }, upstream):gsub("%s+$", "")
	end

	local inst = require("yap.installer")
	local self_pack = new_dir("self-pack")
	local self_lock = vim.fs.joinpath(self_pack, "yap-lock.json")
	local base = { pack_dir = self_pack, lock_path = self_lock, force = true }
	local function run(extra, names)
		local opts = vim.tbl_extend("force", base, extra or {})
		return inst.update({ registry = {}, order = {} }, names, opts)
	end

	assert(run({ self = false }).self == nil, "self=false must skip self-update")
	assert(run({ self_dir = clone, self_src = upstream }).self.state == "up-to-date", "fresh clone is current")

	local tip = advance_upstream("two")
	local report = run({ self_dir = clone, self_src = upstream })
	assert(report.self.state == "updated", "expected updated, got " .. report.self.state)
	assert(report.self.new == tip, "reported new rev mismatch")
	assert(sh({ "git", "rev-parse", "HEAD" }, clone):gsub("%s+$", "") == tip, "clone HEAD did not move")

	assert(run({ self_dir = clone, self_src = upstream }).self.state == "up-to-date", "second run is current")

	advance_upstream("three")
	write(vim.fs.joinpath(clone, "lua/yap/init.lua"), "return { local = true }\n")
	assert(run({ self_dir = clone, self_src = upstream }).self.state == "skipped-dirty", "dirty tree must not move")
	sh({ "git", "checkout", "-q", "--", "lua/yap/init.lua" }, clone)

	sh({ "git", "checkout", "-qb", "feature" }, clone)
	assert(run({ self_dir = clone, self_src = upstream }).self.state == "skipped-off-branch", "off-branch must not move")
	sh({ "git", "checkout", "-q", "main" }, clone)

	-- A diverged clone (local commit on top) is never merged; only true fast-forwards apply.
	write(vim.fs.joinpath(clone, "local-note.lua"), "local\n")
	sh({ "git", "add", "-A" }, clone)
	sh({ "git", "commit", "-qm", "local" }, clone)
	local diverged = run({ self_dir = clone, self_src = upstream }).self.state
	assert(diverged == "skipped-diverged" or diverged == "skipped-dirty", "diverged: " .. diverged)
	sh({ "git", "reset", "-q", "--hard", "origin/main" }, clone)

	-- Name filter: `yap` addresses the self-update target.
	advance_upstream("four")
	report = run({ self_dir = clone, self_src = upstream }, { "yap" })
	assert(report.self.state == "updated", "named self update failed: " .. report.self.state)
end)

---------------------------------------------------------------------------
-- Oracle wave 8: ds4-generated, execution-verified, ds4-pruned selection
-- (524 generated -> 441 pass -> prune keep/merge representatives; REPORT8-yap.md)
---------------------------------------------------------------------------

-- Y1-spec/SPEC-01: `author/repo` 形式、`ssh://` URL、`git@` URL をそれぞれ `[1]` または `url` に持つ3 spec
test("oracle8: source resolution keeps explicit URLs and expands bare GitHub ids", function()
	local spec = require("yap.spec")
	local c = spec.compile({
		{ "acme/one.nvim" },
		{ url = "ssh://git@example.com/acme/two.nvim" },
		{ "git@github.com:acme/three.nvim" },
	})
	local one = c.registry["one.nvim"]
	local two = c.registry["two.nvim"]
	local three = c.registry["three.nvim"]
	assert(one and one.src == "https://github.com/acme/one.nvim", "bare id must expand to GitHub HTTPS URL")
	assert(one.pkg == "one.nvim", "pkg must be the repository basename")
	assert(two and two.src == "ssh://git@example.com/acme/two.nvim", "explicit ssh URL must be preserved")
	assert(two.pkg == "two.nvim", "ssh URL basename must be identity")
	assert(three and three.src == "git@github.com:acme/three.nvim", "git@ URL must be preserved")
	assert(three.pkg == "three.nvim", "git@ URL basename must be identity")
end)

-- Y1-spec/SPEC-04: `dev = true` と `opts.dev.path = <devroot>`、identity は `devplug.nvim`
test("oracle8: dev=true resolves under dev.path using the plugin identity", function()
	local spec = require("yap.spec")
	local root = new_dir("oracle8-devroot")
	local expected = root .. "/devplug.nvim"
	vim.fn.mkdir(expected, "p")
	local c = spec.compile({ { "acme/devplug.nvim", dev = true } }, { dev = { path = root } })
	local e = c.registry["devplug.nvim"]
	assert(e, "dev plugin must be registered")
	assert(e.src == expected, "dev=true must resolve to <dev_root>/<id>")
	assert(e.dir == expected, "dev checkout must be loaded from the resolved path")
	assert(e.local_plugin == true, "dev checkout must be local")
	assert(e.pkg == nil, "dev checkout must not be installer-managed")
end)

-- Y1-spec/SPEC-07: `opts.dev.patterns = { "foo.bar" }`、URL に `fooXbar` を含む spec と `foo.bar` を含む spec
test("oracle8: dev.patterns matches URL substrings literally, not as Lua patterns", function()
	local spec = require("yap.spec")
	local root = new_dir("oracle8-patterns")
	local c = spec.compile({
		{ "https://example.com/fooXbar/nomatch.nvim" },
		{ "https://example.com/foo.bar/match.nvim" },
	}, { dev = { path = root, patterns = { "foo.bar" } } })
	local nomatch = c.registry["nomatch.nvim"]
	local match = c.registry["match.nvim"]
	assert(nomatch.src == "https://example.com/fooXbar/nomatch.nvim", "dot must not act as a Lua wildcard")
	assert(nomatch.local_plugin == false, "non-matching URL must stay remote")
	assert(match.src == root .. "/match.nvim", "literal substring match must use dev root")
	assert(match.local_plugin == true, "matched URL must become local")
end)

-- Y1-spec/SPEC-08: `enabled=false` と `cond=false` の spec がそれぞれ inline/string dependency を持つ
test("oracle8: enabled=false and cond=false skip dependency expansion", function()
	local spec = require("yap.spec")
	local c = spec.compile({
		{ "acme/app-off.nvim", enabled = false, dependencies = { "acme/dep-off.nvim" } },
		{ "acme/app-cond.nvim", cond = false, dependencies = "acme/dep-cond.nvim" },
	})
	assert(c.registry["app-off.nvim"], "disabled parent itself must be registered")
	assert(c.registry["app-cond.nvim"], "cond=false parent itself must be registered")
	assert(c.registry["dep-off.nvim"] == nil, "enabled=false must skip dependency registration")
	assert(c.registry["dep-cond.nvim"] == nil, "cond=false must skip dependency registration")
	assert(#c.registry["app-off.nvim"].after == 0, "disabled parent must not gain dependency after entries")
	assert(#c.registry["app-cond.nvim"].after == 0, "cond=false parent must not gain dependency after entries")
end)

-- Y1-spec/SPEC-09: 親 spec の dependencies に `{ dir = <absolute child.nvim path> }` の inline spec を指定
test("oracle8: inline dir dependency derives its identity and becomes local", function()
	local spec = require("yap.spec")
	local root = new_dir("oracle8-inline-dep")
	local dep_path = root .. "/child.nvim"
	local c = spec.compile({
		{ "acme/parent.nvim", dependencies = { { dir = dep_path } } },
	})
	local dep = c.registry["child.nvim"]
	local parent = c.registry["parent.nvim"]
	assert(dep, "inline dir dependency must be registered by its basename")
	assert(dep.local_plugin == true, "inline dir dependency must be local")
	assert(dep.dir == dep_path, "inline dependency dir must resolve to the given path")
	assert(parent.after[1] == "child.nvim", "parent must depend on the derived inline dep id")
end)

-- Y1-spec/SPEC-10: トップレベルで `"acme/real.nvim"` を `name = "alias"` に改名し、別 spec が `"acme/real.nvim"` に依存
test("oracle8: dependency by source resolves to a renamed top-level plugin", function()
	local spec = require("yap.spec")
	local c = spec.compile({
		{ "acme/real.nvim", name = "alias" },
		{ "acme/app.nvim", dependencies = { "acme/real.nvim" } },
	})
	assert(c.registry["alias"], "renamed top-level plugin must exist")
	assert(c.registry["real.nvim"] == nil, "repo basename must not be re-registered")
	assert(c.registry["app.nvim"].after[1] == "alias", "dependency must target the renamed id")
end)

-- Y1-spec/SPEC-12: `after = { "ghost.nvim" }` を持つ spec（`ghost.nvim` は未定義）
test("oracle8: unknown after dependency is reported as a compile diagnostic", function()
	local spec = require("yap.spec")
	local c = spec.compile({ { "acme/a.nvim", after = { "ghost.nvim" } } })
	assert(c.registry["a.nvim"].after[1] == "ghost.nvim", "after entry itself must be preserved")
	local found = false
	for _, d in ipairs(c.diagnostics) do
		if d.message and d.message:find("after dependency on 'ghost.nvim' which does not exist", 1, true) then
			found = true
			break
		end
	end
	assert(found, "missing after target must produce a diagnostic warning")
end)

-- Y1-spec/SPEC-18: `version="1.0.0"`、`version="not-a-range" + commit="deadbeef"`、`version=false + branch="dev"` の3 spec
test("oracle8: version is stored only when it can win revision precedence", function()
	local spec = require("yap.spec")
	local c = spec.compile({
		{ "acme/v.nvim", version = "1.0.0" },
		{ "acme/vcommit.nvim", version = "not-a-range", commit = "deadbeef" },
		{ "acme/vfalse.nvim", version = false, branch = "dev" },
	})
	assert(c.registry["v.nvim"].version == "1.0.0", "winning version range must be preserved")
	assert(c.registry["vcommit.nvim"].commit == "deadbeef", "commit must be preserved")
	assert(c.registry["vcommit.nvim"].version == nil, "version losing to commit must not be stored or parsed")
	assert(c.registry["vfalse.nvim"].version == nil, "version=false must mean no version constraint")
	assert(c.registry["vfalse.nvim"].branch == "dev", "branch must remain when version=false")
end)

-- Y1-spec/SPEC-20: 2 spec に `import`、1 spec に `specs`、1 spec に `submodules=false`、1 spec に `submodules=true`
test("oracle8: unsupported fields warn once per field and submodules=true stays silent", function()
	local spec = require("yap.spec")
	local c = spec.compile({
		{ "acme/a.nvim", import = "foo" },
		{ "acme/b.nvim", import = "bar" },
		{ "acme/c.nvim", specs = { "x" } },
		{ "acme/d.nvim", submodules = false },
		{ "acme/e.nvim", submodules = true },
	})
	assert(#c.diagnostics == 3, "exactly import/specs/submodules-false diagnostics must be emitted")
	local counts = {}
	for _, d in ipairs(c.diagnostics) do
		if d.id == "yap-020" then
			for _, field in ipairs({ "import", "specs", "submodules" }) do
				if d.detail and d.detail:find("'" .. field .. "'", 1, true) then
					counts[field] = (counts[field] or 0) + 1
				end
			end
		end
	end
	assert(counts.import == 1, "import must warn once despite two occurrences")
	assert(counts.specs == 1, "specs must warn once")
	assert(counts.submodules == 1, "submodules=false must warn once")
	assert(counts.submodules_true == nil, "submodules=true must not warn")
end)

-- Y1-specB/SPEC2-22: `opts.dev.patterns = {"acme/"}` のもとで spec が `dev = false`
test("oracle8: dev=false opts out of dev pattern matching", function()
	local ok, spec = pcall(require, "yap.spec")
	local compile = (ok and spec or require("yap.internal.spec")).compile
	local root = new_dir("oracle8-dev-pattern-root")
	local r = compile({ { "acme/tool.nvim", dev = false } }, { dev = { path = root, patterns = { "acme/" } } })
	local e = assert(r.registry["tool.nvim"], "spec must derive id from source")
	assert(e.src == "https://github.com/acme/tool.nvim", "dev=false must suppress pattern dev resolution")
	assert(e.local_plugin == false, "dev=false keeps the plugin managed")
	assert(e.pack_kind == "start", "trigger-free plugin is start")
end)

-- Y2-trigger/TRG-06: 3プラグイン。2つが `FileType` pattern `lua`、1つが pattern `python`
test("oracle8: event route shares same pattern variant across plugins", function()
	local function C(specs)
		local a, b = yap.compile(specs)
		if type(a) == "table" and a.routes then
			return a.entries or a, a.routes
		end
		if type(b) == "table" then
			return a, b
		end
		return a, a and a.routes or a
	end

	local _, routes = C({
		{ src = "https://example.invalid/a.nvim", event = { event = "FileType", pattern = "lua" } },
		{ src = "https://example.invalid/b.nvim", event = { event = "FileType", pattern = "lua" } },
		{ src = "https://example.invalid/c.nvim", event = { event = "FileType", pattern = "python" } },
	})
	local vs = routes.events and routes.events.FileType
	assert(vs and #vs == 2, "two patterns must create two variants")
	local by = {}
	for _, v in ipairs(vs) do
		by[v.pattern] = v.ids
	end
	assert(by.lua and #by.lua == 2, "lua variant must contain both plugins")
	assert(vim.tbl_contains(by.lua, "a.nvim") and vim.tbl_contains(by.lua, "b.nvim"), "lua ids must include a and b")
	assert(by.python and #by.python == 1 and by.python[1] == "c.nvim", "python variant must contain only c")
end)

-- Y2-trigger/TRG-08: 2プラグイン。`event = "User MyEvent"` と `event = "User"`
test("oracle8: User event string pattern is distinct from plain User", function()
	local function C(specs)
		local a, b = yap.compile(specs)
		if type(a) == "table" and a.routes then
			return a.entries or a, a.routes
		end
		if type(b) == "table" then
			return a, b
		end
		return a, a and a.routes or a
	end

	local _, routes = C({
		{ src = "https://example.invalid/u1.nvim", event = "User MyEvent" },
		{ src = "https://example.invalid/u2.nvim", event = "User" },
	})
	local vs = routes.events and routes.events.User
	assert(vs and #vs == 2, "User must have patterned and plain variants")
	local by = {}
	for _, v in ipairs(vs) do
		by[v.pattern == nil and "<none>" or v.pattern] = v.ids
	end
	assert(by.MyEvent and by.MyEvent[1] == "u1.nvim", "User MyEvent must use pattern MyEvent")
	assert(by["<none>"] and by["<none>"][1] == "u2.nvim", "plain User must remain patternless")
end)

-- Y2-trigger/TRG-21: 2プラグイン。aは通常 `<leader>s`、bは通常 `<leader>s` の後に `rhs=false`
test("oracle8: false removes only its plugin id from shared key variant", function()
	local function C(specs)
		local a, b = yap.compile(specs)
		if type(a) == "table" and a.routes then
			return a.entries or a, a.routes
		end
		if type(b) == "table" then
			return a, b
		end
		return a, a and a.routes or a
	end

	local _, routes = C({
		{ src = "https://example.invalid/a.nvim", keys = { { lhs = "<leader>s" } } },
		{
			src = "https://example.invalid/b.nvim",
			keys = { { lhs = "<leader>s" }, { lhs = "<leader>s", rhs = false } },
		},
	})
	local vs = routes.keys and routes.keys["<leader>s"]
	assert(vs and #vs == 1, "shared variant must remain for the other plugin")
	assert(#vs[1].ids == 1, "only the false-declaring plugin id must be removed")
	assert(vs[1].ids[1] == "a.nvim", "a.nvim must remain in the shared route")
end)

-- Y3-dispatch/D-08: User autocmd callback 内から同じ event を `dispatch.refire` する。
test("oracle8: refire guard prevents dispatcher re-entry", function()
	local dispatch = require("yap.internal.dispatch")
	local group_name = "oracle8_refire"
	pcall(vim.api.nvim_del_augroup_by_name, group_name)
	local count = 0
	local group = vim.api.nvim_create_augroup(group_name, { clear = true })
	vim.api.nvim_create_autocmd("User", {
		group = group,
		pattern = "Oracle8Refire",
		callback = function()
			count = count + 1
			dispatch.refire("User", { group = group, pattern = "Oracle8Refire" })
		end,
	})
	dispatch.refire("User", { group = group, pattern = "Oracle8Refire" })
	assert(count == 1, "nested refire of same event is ignored")
	pcall(vim.api.nvim_del_augroup_by_name, group_name)
end)

-- Y3-dispatch/D-13: 不正な command 名と正常な command 名を同時に `install_cmd_stubs` へ渡す。
test("oracle8: one invalid command name does not block other stubs", function()
	local dispatch = require("yap.internal.dispatch")
	local good, bad = "Oracle8Good", "bad-name"
	pcall(vim.api.nvim_del_user_command, good)
	pcall(vim.api.nvim_del_user_command, bad)
	dispatch.install_cmd_stubs({ [bad] = { "x" }, [good] = { "y" } }, {}, function()
		return true
	end)
	local cmds = vim.api.nvim_get_commands({ builtin = false })
	assert(cmds[good] ~= nil, "valid stub is registered despite invalid sibling")
	assert(cmds[bad] == nil, "invalid command name is not registered")
	pcall(vim.api.nvim_del_user_command, good)
end)

-- Y3-dispatch/D-20: count=3, register=a 付きで key trigger を起動し、load 中に同じ lhs の plugin map を定義。
test("oracle8: key trigger replays lhs with count and register restored", function()
	local pre = "vim.g.oracle8_key_pre = true"
	local body = [[
    local dispatch = require("yap.internal.dispatch")
    local loaded = false
    local function load()
      loaded = true
      vim.keymap.set("n", "<F9>", function()
        vim.g.oracle8_seen_count = vim.v.count
        vim.g.oracle8_seen_reg = vim.v.register
      end)
      return true
    end
    vim.keymap.set("n", "<F9>", function()
      dispatch.keys(load, "n", "<F9>", { "k" }, nil, nil)
    end)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('"a3<F9>', true, false, true), "x", false)
    vim.wait(200, function() return vim.g.oracle8_seen_count ~= nil end, 10)
    assert(loaded, "trigger loads plugin")
    assert(vim.g.oracle8_seen_count == 3, "count is restored before replaying lhs")
    assert(vim.g.oracle8_seen_reg == "a", "register is restored before replaying lhs")
  ]]
	run_child("oracle8_key_count_reg", pre, body)
end)

-- Y3-dispatch/D-23: command stub を起動するが、load 後も plugin が command を定義しない。
test("oracle8: command trigger warns when plugin defines no command", function()
	local dispatch = require("yap.internal.dispatch")
	local name = "Oracle8Missing"
	pcall(vim.api.nvim_del_user_command, name)
	local diag = require("yap.internal.diag")
	local old_warn = diag.warn
	local warned
	diag.warn = function(msg)
		warned = msg
	end
	local ok, err = pcall(function()
		dispatch.install_cmd_stubs({ [name] = { "x" } }, {}, function()
			return true
		end)
		vim.cmd(name)
	end)
	diag.warn = old_warn
	assert(ok, "missing command must not raise: " .. tostring(err))
	assert(
		type(warned) == "string" and warned:find("not defined", 1, true) ~= nil,
		"warns that plugin defined no command"
	)
	assert(vim.fn.exists(":" .. name) == 0, "stub is removed even when plugin defines nothing")
end)

-- Y4-semver/SEM-02: `to_semver_range("*")` と prerelease 候補
test("oracle8: semver star wildcard rejects prerelease candidate", function()
	local range = require("yap.internal.semver").to_semver_range("*")
	assert(range:has(vim.version.parse("99.1.2")), "* must match stable 99.1.2")
	assert(
		not range:has(vim.version.parse("1.2.3-alpha")),
		"* has no lower prerelease, so prerelease candidate must be rejected"
	)
end)

-- Y4-semver/SEM-08: `to_semver_range("^1.2.3")`
test("oracle8: semver caret comparator", function()
	local range = require("yap.internal.semver").to_semver_range("^1.2.3")
	assert(range:has(vim.version.parse("1.2.3")), "^ must include lower bound")
	assert(range:has(vim.version.parse("1.9.0")), "^1.2.3 must include 1.9.0")
	assert(not range:has(vim.version.parse("1.2.2")), "^1.2.3 must exclude 1.2.2")
	assert(not range:has(vim.version.parse("2.0.0")), "^1.2.3 must exclude 2.0.0")
end)

-- Y4-semver/SEM-09: `to_semver_range("~1.2.3")`
test("oracle8: semver tilde comparator", function()
	local range = require("yap.internal.semver").to_semver_range("~1.2.3")
	assert(range:has(vim.version.parse("1.2.3")), "~ must include lower bound")
	assert(range:has(vim.version.parse("1.2.9")), "~1.2.3 must include 1.2.9")
	assert(not range:has(vim.version.parse("1.3.0")), "~1.2.3 must exclude 1.3.0")
end)

-- Y4-semver/SEM-13: `1.2.3 || 2.0.0`, `1.2.3||2.0.0`
test("oracle8: semver OR ranges rejected", function()
	local to_range = require("yap.internal.semver").to_semver_range
	for _, spec in ipairs({ "1.2.3 || 2.0.0", "1.2.3||2.0.0" }) do
		local ok = pcall(to_range, spec)
		assert(not ok, "OR semver range must be rejected: " .. spec)
	end
end)

-- Y4-semver/SEM-14: git ref 風文字列 `main`, `abc123`, `deadbeef`, `release-1.2.3`, `refs/tags/v1.0.0`
test("oracle8: semver rejects git refs", function()
	local to_range = require("yap.internal.semver").to_semver_range
	for _, spec in ipairs({ "main", "abc123", "deadbeef", "release-1.2.3", "refs/tags/v1.0.0" }) do
		local ok = pcall(to_range, spec)
		assert(not ok, "git ref must be rejected as semver range: " .. spec)
	end
end)

-- Y4-semver/SEM-15: malformed version tokens（`1.2.3.4`, `1.2.3-`, `1.2.3+`, `1.2.3-alpha..1`, `1.x-alpha`, `1.x.2`, `1.2
test("oracle8: semver malformed version tokens rejected", function()
	local to_range = require("yap.internal.semver").to_semver_range
	local bad = {
		"1.2.3.4",
		"1.2.3-",
		"1.2.3+",
		"1.2.3-alpha..1",
		"1.x-alpha",
		"1.x.2",
		"1.2.3foo",
		"1.2.3-alpha+",
	}
	for _, spec in ipairs(bad) do
		local ok = pcall(to_range, spec)
		assert(not ok, "malformed semver token must be rejected: " .. spec)
	end
end)

-- Y4-semver/SEM-16: 不正 comparator 表記（`=>1.2.3`, `><1.2.3`, `==1.2.3`, `~>1.2.3`, `!=1.2.3`）
test("oracle8: semver invalid comparator syntax rejected", function()
	local to_range = require("yap.internal.semver").to_semver_range
	for _, spec in ipairs({ "=>1.2.3", "><1.2.3", "==1.2.3", "~>1.2.3", "!=1.2.3" }) do
		local ok = pcall(to_range, spec)
		assert(not ok, "invalid comparator syntax must be rejected: " .. spec)
	end
end)

-- Y4-semver/SEM-18: `to_semver_range("1.2.3-RC.1")` と候補 `1.2.3-rc.1` / `1.2.3-RC.1`
test("oracle8: semver prerelease bound is lowercased for lazy parity", function()
	local range = require("yap.internal.semver").to_semver_range("1.2.3-RC.1")
	assert(range:has(vim.version.parse("1.2.3-rc.1")), "lowercase prerelease candidate must match lowercased bound")
	assert(not range:has(vim.version.parse("1.2.3-RC.1")), "uppercase prerelease candidate must be rejected")
end)

-- Y4-semver/SEM-19: `to_semver_range(">=1.2.3-alpha")` と候補 `1.2.4-alpha`, `1.2.4-beta`, `1.2.4`
test("oracle8: semver prerelease lower bound requires matching candidate tag", function()
	local range = require("yap.internal.semver").to_semver_range(">=1.2.3-alpha")
	assert(range:has(vim.version.parse("1.2.4-alpha")), "same prerelease tag at higher version must match")
	assert(not range:has(vim.version.parse("1.2.4-beta")), "different prerelease tag must be rejected")
	assert(not range:has(vim.version.parse("1.2.4")), "stable candidate must be rejected when lower bound has prerelease")
end)

-- Y4-semver/SEM-23: setup 時に `version = "abc123", commit = "deadbeef"` の spec を compile
test("oracle8: compile commit precedence skips invalid version range", function()
	local ok, err = pcall(setup_opts, new_dir("semver-compile-commit"), {
		specs = { { "acme/demo", version = "abc123", commit = "deadbeef" } },
	})
	assert(ok, "commit precedence must skip invalid version range validation: " .. tostring(err))
end)

-- Y4-semver/SEM-25: setup 時に `version = false` の spec を compile
test("oracle8: compile version false disables range validation", function()
	local ok, err = pcall(setup_opts, new_dir("semver-compile-false"), {
		specs = { { "acme/demo", version = false } },
	})
	assert(ok, "version=false must disable semver range validation: " .. tostring(err))
end)

-- Y4-semverA/SEM-28: `to_semver_range("^0.2.3")` と `to_semver_range("^0.0.3")`、各候補
test("oracle8: caret ranges honor zero-major upper bounds", function()
	local semver = require("yap.internal.semver")
	local caret = semver.to_semver_range("^0.2.3")
	assert(caret:has(vim.version.parse("0.2.3")), "^0.2.3 must accept boundary")
	assert(caret:has(vim.version.parse("0.2.9")), "^0.2.3 must accept same minor")
	assert(not caret:has(vim.version.parse("0.3.0")), "^0.2.3 must stop before next minor")

	local patch = semver.to_semver_range("^0.0.3")
	assert(patch:has(vim.version.parse("0.0.3")), "^0.0.3 must accept boundary")
	assert(not patch:has(vim.version.parse("0.0.4")), "^0.0.3 must stop before next patch")
end)

-- Y4-semverA/SEM-31: hyphen range `to_semver_range("1.2.3 - 2.3")`、候補 `1.2.2`/`1.2.3`/`2.3.9`/`2.4.0`
test("oracle8: hyphen range with partial upper bound expands to next minor", function()
	local semver = require("yap.internal.semver")
	local r = semver.to_semver_range("1.2.3 - 2.3")
	assert(not r:has(vim.version.parse("1.2.2")), "hyphen lower bound must be inclusive from 1.2.3")
	assert(r:has(vim.version.parse("1.2.3")), "hyphen lower bound must be included")
	assert(r:has(vim.version.parse("2.3.9")), "partial upper 2.3 must include 2.3.x")
	assert(not r:has(vim.version.parse("2.4.0")), "partial upper 2.3 must exclude 2.4.0")
end)

-- Y4-semverA/SEM-36: 空白・タブ・改行・空白なし複合: `" 1.2.3"`, `"1.2.3 "`, `">=1.2.3\t<2.0.0"`, `">=1.2.3<2.0.0"`, `"1.2.3\n"`
test("oracle8: whitespace and glued compound ranges are rejected", function()
	local semver = require("yap.internal.semver")
	local bad = {
		" 1.2.3",
		"1.2.3 ",
		">=1.2.3\t<2.0.0",
		">=1.2.3<2.0.0",
		"1.2.3\n",
	}
	for _, spec in ipairs(bad) do
		local ok = pcall(semver.to_semver_range, spec)
		assert(not ok, "whitespace or glued compound range must be rejected: " .. string.format("%q", spec))
	end
end)

-- Y4-semverA/SEM-37: 不正 hyphen 表記: `>=1.2.3 - 2.0.0`, `1.2.3 - <=2.0.0`, `1.2.3\t-\t2.0.0`, `1.2.3  -  2.0.0`
test("oracle8: malformed hyphen ranges are rejected", function()
	local semver = require("yap.internal.semver")
	local bad = {
		">=1.2.3 - 2.0.0",
		"1.2.3 - <=2.0.0",
		"1.2.3\t-\t2.0.0",
		"1.2.3  -  2.0.0",
	}
	for _, spec in ipairs(bad) do
		local ok = pcall(semver.to_semver_range, spec)
		assert(not ok, "malformed hyphen range must be rejected: " .. string.format("%q", spec))
	end
end)

-- Y4-semverA/SEM-39: compile に `version = 123`, `version = true`, `version = {}` の spec
test("oracle8: compile rejects non-string non-false version values", function()
	for i, bad in ipairs({ 123, true, {} }) do
		local pack = new_dir("oracle8-sem39-" .. i)
		local ok = pcall(yap.compile, { { "owner/name", version = bad } }, setup_opts(pack, {}))
		assert(not ok, "compile must reject invalid version type: " .. type(bad))
	end
end)

-- Y4-semverA/SEM-40: compile に `version = ""` の spec
test("oracle8: compile accepts empty version range as wildcard", function()
	local pack = new_dir("oracle8-sem40")
	local ok, compiled = pcall(yap.compile, { { "owner/empty", version = "" } }, setup_opts(pack, {}))
	assert(ok, "empty version range must compile: " .. tostring(compiled))
	assert(type(compiled) == "table" and compiled.registry, "compile must return registry")
	assert(next(compiled.registry) ~= nil, "compiled registry must contain the spec entry")
end)

-- Y4-semverA/SEM-41: compile に `version = "1.2.3 || 2.0.0", branch = "main"` の spec
test("oracle8: branch does not suppress invalid version range validation", function()
	local pack = new_dir("oracle8-sem41")
	local ok, err =
		pcall(yap.compile, { { "owner/name", version = "1.2.3 || 2.0.0", branch = "main" } }, setup_opts(pack, {}))
	assert(not ok, "invalid version must still fail when only branch is also set")
	assert(tostring(err):find("version", 1, true), "error should mention version: " .. tostring(err))
end)

-- Y4-semverA/SEM-45: partial version 付き comparator `>=1.2`, `^1`, `~1.2` と各候補
test("oracle8: comparators accept partial version operands with standard expansion", function()
	local semver = require("yap.internal.semver")
	local ge = semver.to_semver_range(">=1.2")
	assert(not ge:has(vim.version.parse("1.1.9")), ">=1.2 must exclude 1.1.9")
	assert(ge:has(vim.version.parse("1.2.0")), ">=1.2 must include 1.2.0")
	assert(ge:has(vim.version.parse("2.0.0")), ">=1.2 must include later majors")

	local caret = semver.to_semver_range("^1")
	assert(caret:has(vim.version.parse("1.0.0")), "^1 must include 1.0.0")
	assert(caret:has(vim.version.parse("1.9.9")), "^1 must include 1.9.9")
	assert(not caret:has(vim.version.parse("2.0.0")), "^1 must exclude 2.0.0")

	local tilde = semver.to_semver_range("~1.2")
	assert(tilde:has(vim.version.parse("1.2.0")), "~1.2 must include 1.2.0")
	assert(tilde:has(vim.version.parse("1.2.9")), "~1.2 must include 1.2.9")
	assert(not tilde:has(vim.version.parse("1.3.0")), "~1.2 must exclude 1.3.0")
end)

-- Y4-semverB/SEM-37: `to_semver_range("=1.2.3-alpha")` と候補 `1.2.3-alpha`, `1.2.3`, `1.2.3-beta`
test("oracle8: semver exact prerelease comparator enforces prerelease equality", function()
	local semver = require("yap.internal.semver")
	local r = semver.to_semver_range("=1.2.3-alpha")
	assert(r:has(vim.version.parse("1.2.3-alpha")), "same prerelease should match")
	assert(not r:has(vim.version.parse("1.2.3")), "release without prerelease must not match")
	assert(not r:has(vim.version.parse("1.2.3-beta")), "different prerelease must not match")
end)

-- Y4-semverB/SEM-38: `to_semver_range("^1.2.3-alpha")` と候補 `1.2.3-alpha`, `1.2.4`
test("oracle8: semver caret range with prerelease lower rejects release candidate", function()
	local semver = require("yap.internal.semver")
	local r = semver.to_semver_range("^1.2.3-alpha")
	assert(r:has(vim.version.parse("1.2.3-alpha")), "lower prerelease candidate should match")
	assert(not r:has(vim.version.parse("1.2.4")), "candidate without lower prerelease tag must be rejected")
end)

-- Y4-semverB/SEM-42: `to_semver_range("1.2.3")` と候補 `1.2.3+build.9`
test("oracle8: semver candidate build metadata is ignored for matching", function()
	local semver = require("yap.internal.semver")
	local r = semver.to_semver_range("1.2.3")
	assert(r:has(vim.version.parse("1.2.3+build.9")), "build metadata must not prevent equality match")
end)

-- Y5-name-url/NAME-12: `[1] = ".git"`
test("oracle8: .gitのみのソースを空名として拒否する", function()
	local compile = require("yap.spec").compile
	local pack = new_dir("oracle8-12")
	local ok, res, extra = pcall(compile, { { ".git" } }, setup_opts(pack))
	local text
	if not ok then
		text = tostring(res)
	else
		local errs = (type(res) == "table" and res.errors) or extra
		if type(errs) == "string" then
			text = errs
		else
			assert(type(errs) == "table" and #errs > 0, ".git-only source must report an error")
			text = tostring(errs[1])
		end
	end
	assert(text:find("non-empty string", 1, true), ".git-only source must derive an empty name error")
end)

-- Y5-name-url/NAME-13: `[1] = "https://github.com/owner/repo:"`
test("oracle8: 末尾コロンの境界文字はwhole-string検証で拒否する", function()
	local compile = require("yap.spec").compile
	local pack = new_dir("oracle8-13")
	local ok, res, extra = pcall(compile, { { "https://github.com/owner/repo:" } }, setup_opts(pack))
	local text
	if not ok then
		text = tostring(res)
	else
		local errs = (type(res) == "table" and res.errors) or extra
		if type(errs) == "string" then
			text = errs
		else
			assert(type(errs) == "table" and #errs > 0, "boundary-ending URL must report an error")
			text = tostring(errs[1])
		end
	end
	assert(text:find("path separators", 1, true), "whole-string fallback must reject embedded slashes")
end)

-- Y5-name-urlA/NAME-23: `[1] = "https://github.com/owner/repo//"`
test("oracle8: double trailing slash is rejected as path separator", function()
	local function rejected(specs)
		local ok, res = pcall(yap.compile, specs)
		if not ok then
			return true
		end
		if type(res) ~= "table" then
			return false
		end
		local d = res.diagnostics
		return type(d) == "table" and next(d) ~= nil
	end
	assert(
		rejected({ { "https://github.com/owner/repo//" } }),
		"double trailing slash must leave a separator and fail validation"
	)
end)

-- Y5-name-urlA/NAME-24: `[1] = "https://github.com/owner/.git"`
test("oracle8: .git basename after trim leaves a separator", function()
	local function rejected(specs)
		local ok, res = pcall(yap.compile, specs)
		if not ok then
			return true
		end
		if type(res) ~= "table" then
			return false
		end
		local d = res.diagnostics
		return type(d) == "table" and next(d) ~= nil
	end
	assert(
		rejected({ { "https://github.com/owner/.git" } }),
		".git-only basename must not yield a separator-containing identity"
	)
end)

-- Y5-name-urlA/NAME-37: `[1] = "..."`
test("oracle8: three-dot positional source is a valid local plugin identity", function()
	local res = yap.compile({ { "..." } })
	local e = res.registry["..."]
	assert(e, "three-dot local source must derive identity '...'")
	assert(e.src == "...", "dot-prefixed relative source must be kept as-is")
	assert(e.local_plugin == true, "dot-prefixed source is local")
	assert(e.pack_kind == "start", "no trigger means start package")
	assert(e.eager == true, "start package is eager")
end)

-- Y5-name-urlB/NAME-33: `{ dir = "/tmp/dirwin", url = "https://example.com/urlwin" }`（`[1]` なし）を `compile`
test("oracle8: NAME-33 dir wins over url and supplies identity when no positional source", function()
	local spec = require("yap.spec")
	local pack = new_dir("oracle8-name-33")
	local res = spec.compile({
		{ dir = "/tmp/dirwin", url = "https://example.com/urlwin" },
	}, setup_opts(pack, {}))
	local e = assert(res.registry["dirwin"], "dir basename must be identity when dir and url both set")
	assert(e.src == "/tmp/dirwin", "dir must take precedence over url in resolve_src")
	assert(e.local_plugin == true, "dir source must be local_plugin")
end)

-- Y6-installer-lock/INST-11: 導入済みpluginのspec.srcを別リポジトリへ変更して `sync`
test("oracle8: sync reinstalls when source changes", function()
	local installer = require("yap.installer")
	local lock = require("yap.lock")
	local pack = new_dir("o8-sync-source-change")
	local opts = setup_opts(pack)
	opts.lock_path = vim.fs.joinpath(pack, "yap.lock.json")
	local repo_a = make_repo("o8-sync-src-a", { { tag = "v1.0.0", value = "one" } })
	local repo_b = make_repo("o8-sync-src-b", { { tag = "v1.0.0", value = "two" } })
	local e = { id = "demo", src = repo_a, pack_kind = "start", version = "1.0.0" }
	local c = { registry = { demo = e } }
	installer.sync(c, opts)
	local installed = vim.fs.joinpath(pack, "start", "demo", "lua", "demo.lua")
	assert(read(installed):find("one", 1, true), "first source must be installed")
	e.src = repo_b
	installer.sync(c, opts)
	assert(read(installed):find("two", 1, true), "second source must replace old install")
	local got = lock.read(opts.lock_path)
	assert(got.plugins.demo.src == repo_b, "lock source must follow spec source")
end)

-- Y6-installer-lock/INST-20: 破損lockfileが存在する状態で `sync`
test("oracle8: sync aborts on corrupt lockfile", function()
	local installer = require("yap.installer")
	local pack = new_dir("o8-sync-corrupt-lock")
	local opts = setup_opts(pack)
	opts.lock_path = vim.fs.joinpath(pack, "yap.lock.json")
	write(opts.lock_path, "{bad")
	local repo = make_repo("o8-sync-corrupt-repo", { { tag = "v1.0.0", value = "one" } })
	local e = { id = "demo", src = repo, pack_kind = "start" }
	local c = { registry = { demo = e } }
	local ok, err = pcall(installer.sync, c, opts)
	assert(not ok, "sync must fail on corrupt lockfile")
	assert(tostring(err):find("invalid lockfile", 1, true), "error must identify invalid lockfile")
	assert(not vim.uv.fs_stat(vim.fs.joinpath(pack, "start", "demo")), "corrupt lock must prevent installation")
end)

-- Y6-installer-lockA/INST-34: lock.src だけを別値に壊し、spec.src は同じまま `sync`
test("oracle8: sync repairs mismatched lock src", function()
	local installer = require("yap.installer")
	local lock = require("yap.lock")
	local repo = make_repo("sync-src", { { tag = "v1.0.0", value = "one" } })
	local entry = { id = "demo", src = repo, pack_kind = "start", eager = true }
	local compiled = {
		registry = { demo = entry },
		routes = { events = {}, fts = {}, cmds = {}, keys = {} },
		diagnostics = {},
		enabled_ok = {},
		cond_ok = {},
	}
	local opts = setup_opts(new_dir("sync-src-pack"), {})
	opts.lock_path = vim.fs.joinpath(opts.pack_dir, "lock.json")
	opts.confirm = false
	installer.sync(compiled, opts)
	local l = lock.read(opts.lock_path)
	assert(l.plugins.demo, "lock entry must exist")
	l.plugins.demo.src = repo .. "-wrong"
	lock.write(opts.lock_path, l)
	installer.sync(compiled, opts)
	l = lock.read(opts.lock_path)
	assert(l.plugins.demo.src == repo, "sync must restore lock src from spec")
end)

-- Y7-self/SELF-01: `lua/yap/init.lua` を持つ origin 付き git clone に対して `self.detect({ self_dir = checkout })`
test("oracle8: detect returns self target for checkout with origin", function()
	local function make_clone(label)
		local up = new_dir(label .. "-up")
		sh({ "git", "init", "-q", "-b", "main" }, up)
		sh({ "git", "config", "user.email", "yap@example.invalid" }, up)
		sh({ "git", "config", "user.name", "yap tests" }, up)
		write(vim.fs.joinpath(up, "lua/yap/init.lua"), "return {}\n")
		sh({ "git", "add", "-A" }, up)
		sh({ "git", "commit", "-qm", "one" }, up)
		local holder = new_dir(label .. "-clone")
		local clone = vim.fs.joinpath(holder, "repo")
		sh({ "git", "clone", "-q", up, clone })
		return up, clone
	end
	local upstream, checkout = make_clone("o8-self01")
	local selfmod = require("yap.internal.self")
	local d = selfmod.detect({ self_dir = checkout })
	assert(d ~= nil, "detect must return a target for a checkout with origin")
	assert(d.id == "yap" and d.self == true, "detect must identify yap as self target")
	assert(d.dir == checkout, "detect dir mismatch")
	assert(d.src == upstream, "detect src must be the origin URL, got " .. tostring(d.src))
end)

-- Y7-self/SELF-02: `lua/yap/init.lua` はあるが origin を持たない git リポジトリで `self.detect({ self_dir = dir })`
test("oracle8: detect rejects git checkout without origin", function()
	local dir = new_dir("o8-self02")
	sh({ "git", "init", "-q", "-b", "main" }, dir)
	write(vim.fs.joinpath(dir, "lua/yap/init.lua"), "return {}\n")
	local selfmod = require("yap.internal.self")
	assert(selfmod.detect({ self_dir = dir }) == nil, "no-origin checkout must not be a self target")
end)

-- Y7-self/SELF-03: git 管理外のディレクトリに `lua/yap/init.lua` を置き `self.detect({ self_dir = dir })`
test("oracle8: detect rejects non-git directory", function()
	local dir = new_dir("o8-self03")
	write(vim.fs.joinpath(dir, "lua/yap/init.lua"), "return {}\n")
	local selfmod = require("yap.internal.self")
	assert(selfmod.detect({ self_dir = dir }) == nil, "non-git directory must not be a self target")
end)

-- Y7-self/SELF-05: 最新の origin/main と一致する clean な clone で `self.state(dir)`
test("oracle8: state classifies clean current clone as up-to-date", function()
	local function make_clone(label)
		local up = new_dir(label .. "-up")
		sh({ "git", "init", "-q", "-b", "main" }, up)
		sh({ "git", "config", "user.email", "yap@example.invalid" }, up)
		sh({ "git", "config", "user.name", "yap tests" }, up)
		write(vim.fs.joinpath(up, "lua/yap/init.lua"), "return {}\n")
		sh({ "git", "add", "-A" }, up)
		sh({ "git", "commit", "-qm", "one" }, up)
		local holder = new_dir(label .. "-clone")
		local clone = vim.fs.joinpath(holder, "repo")
		sh({ "git", "clone", "-q", up, clone })
		return up, clone
	end
	local _, clone = make_clone("o8-self05")
	local rev = sh({ "git", "rev-parse", "HEAD" }, clone):gsub("%s+$", "")
	local st = require("yap.internal.self").state(clone)
	assert(st.state == "up-to-date", "expected up-to-date, got " .. tostring(st.state))
	assert(st.branch == "main", "expected main branch, got " .. tostring(st.branch))
	assert(st.default_branch == "main", "expected default main, got " .. tostring(st.default_branch))
	assert(st.rev == rev and st.remote_rev == rev, "up-to-date revs must match HEAD")
end)

-- Y7-self/SELF-06: clone 後に upstream main が進み、clone が fetch 済みで HEAD が origin/main の祖先
test("oracle8: state classifies fetched older HEAD as behind", function()
	local function make_clone(label)
		local up = new_dir(label .. "-up")
		sh({ "git", "init", "-q", "-b", "main" }, up)
		sh({ "git", "config", "user.email", "yap@example.invalid" }, up)
		sh({ "git", "config", "user.name", "yap tests" }, up)
		write(vim.fs.joinpath(up, "lua/yap/init.lua"), "return {}\n")
		sh({ "git", "add", "-A" }, up)
		sh({ "git", "commit", "-qm", "one" }, up)
		local holder = new_dir(label .. "-clone")
		local clone = vim.fs.joinpath(holder, "repo")
		sh({ "git", "clone", "-q", up, clone })
		return up, clone
	end
	local upstream, clone = make_clone("o8-self06")
	local old = sh({ "git", "rev-parse", "HEAD" }, clone):gsub("%s+$", "")
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return { two = true }\n")
	sh({ "git", "commit", "-qam", "two" }, upstream)
	local tip = sh({ "git", "rev-parse", "HEAD" }, upstream):gsub("%s+$", "")
	sh({ "git", "fetch", "-q", "origin" }, clone)
	local st = require("yap.internal.self").state(clone)
	assert(st.state == "behind", "expected behind, got " .. tostring(st.state))
	assert(st.rev == old, "behind rev must be old HEAD")
	assert(st.remote_rev == tip, "behind remote_rev must be fetched tip")
	assert(st.branch == "main" and st.default_branch == "main", "behind must stay on default branch")
end)

-- Y7-self/SELF-07: clone に未 push の local commit があり、origin/main が HEAD の祖先
test("oracle8: state classifies local-only commit as ahead", function()
	local function make_clone(label)
		local up = new_dir(label .. "-up")
		sh({ "git", "init", "-q", "-b", "main" }, up)
		sh({ "git", "config", "user.email", "yap@example.invalid" }, up)
		sh({ "git", "config", "user.name", "yap tests" }, up)
		write(vim.fs.joinpath(up, "lua/yap/init.lua"), "return {}\n")
		sh({ "git", "add", "-A" }, up)
		sh({ "git", "commit", "-qm", "one" }, up)
		local holder = new_dir(label .. "-clone")
		local clone = vim.fs.joinpath(holder, "repo")
		sh({ "git", "clone", "-q", up, clone })
		sh({ "git", "config", "user.email", "yap@example.invalid" }, clone)
		sh({ "git", "config", "user.name", "yap tests" }, clone)
		return up, clone
	end
	local _, clone = make_clone("o8-self07")
	local base = sh({ "git", "rev-parse", "HEAD" }, clone):gsub("%s+$", "")
	write(vim.fs.joinpath(clone, "local.lua"), "return true\n")
	sh({ "git", "add", "-A" }, clone)
	sh({ "git", "commit", "-qm", "local" }, clone)
	local local_tip = sh({ "git", "rev-parse", "HEAD" }, clone):gsub("%s+$", "")
	local st = require("yap.internal.self").state(clone)
	assert(st.state == "ahead", "expected ahead, got " .. tostring(st.state))
	assert(st.rev == local_tip, "ahead rev must be local tip")
	assert(st.remote_rev == base, "ahead remote_rev must remain origin tip")
end)

-- Y7-self/SELF-08: clone に local commit があり、upstream main も別 commit で進み、clone が fetch 済み
test("oracle8: state classifies independent local and remote commits as diverged", function()
	local function make_clone(label)
		local up = new_dir(label .. "-up")
		sh({ "git", "init", "-q", "-b", "main" }, up)
		sh({ "git", "config", "user.email", "yap@example.invalid" }, up)
		sh({ "git", "config", "user.name", "yap tests" }, up)
		write(vim.fs.joinpath(up, "lua/yap/init.lua"), "return {}\n")
		sh({ "git", "add", "-A" }, up)
		sh({ "git", "commit", "-qm", "one" }, up)
		local holder = new_dir(label .. "-clone")
		local clone = vim.fs.joinpath(holder, "repo")
		sh({ "git", "clone", "-q", up, clone })
		sh({ "git", "config", "user.email", "yap@example.invalid" }, clone)
		sh({ "git", "config", "user.name", "yap tests" }, clone)
		return up, clone
	end
	local upstream, clone = make_clone("o8-self08")
	write(vim.fs.joinpath(clone, "local.lua"), "return true\n")
	sh({ "git", "add", "-A" }, clone)
	sh({ "git", "commit", "-qm", "local" }, clone)
	local local_tip = sh({ "git", "rev-parse", "HEAD" }, clone):gsub("%s+$", "")
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return { remote = true }\n")
	sh({ "git", "commit", "-qam", "remote" }, upstream)
	local remote_tip = sh({ "git", "rev-parse", "HEAD" }, upstream):gsub("%s+$", "")
	sh({ "git", "fetch", "-q", "origin" }, clone)
	local st = require("yap.internal.self").state(clone)
	assert(st.state == "diverged", "expected diverged, got " .. tostring(st.state))
	assert(st.rev == local_tip, "diverged rev must be local tip")
	assert(st.remote_rev == remote_tip, "diverged remote_rev must be remote tip")
end)

-- Y7-self/SELF-09: clone で detached HEAD にした状態で `self.state`
test("oracle8: state classifies detached HEAD as off-branch", function()
	local function make_clone(label)
		local up = new_dir(label .. "-up")
		sh({ "git", "init", "-q", "-b", "main" }, up)
		sh({ "git", "config", "user.email", "yap@example.invalid" }, up)
		sh({ "git", "config", "user.name", "yap tests" }, up)
		write(vim.fs.joinpath(up, "lua/yap/init.lua"), "return {}\n")
		sh({ "git", "add", "-A" }, up)
		sh({ "git", "commit", "-qm", "one" }, up)
		local holder = new_dir(label .. "-clone")
		local clone = vim.fs.joinpath(holder, "repo")
		sh({ "git", "clone", "-q", up, clone })
		return up, clone
	end
	local _, clone = make_clone("o8-self09")
	sh({ "git", "checkout", "-q", "--detach", "HEAD" }, clone)
	local st = require("yap.internal.self").state(clone)
	assert(st.state == "off-branch", "detached HEAD must be off-branch, got " .. tostring(st.state))
	assert(st.branch == nil, "detached HEAD branch must be nil")
end)

-- Y7-self/SELF-10: clone で default branch から feature branch に切り替えた状態で `self.state`
test("oracle8: state classifies non-default branch as off-branch", function()
	local function make_clone(label)
		local up = new_dir(label .. "-up")
		sh({ "git", "init", "-q", "-b", "main" }, up)
		sh({ "git", "config", "user.email", "yap@example.invalid" }, up)
		sh({ "git", "config", "user.name", "yap tests" }, up)
		write(vim.fs.joinpath(up, "lua/yap/init.lua"), "return {}\n")
		sh({ "git", "add", "-A" }, up)
		sh({ "git", "commit", "-qm", "one" }, up)
		local holder = new_dir(label .. "-clone")
		local clone = vim.fs.joinpath(holder, "repo")
		sh({ "git", "clone", "-q", up, clone })
		return up, clone
	end
	local _, clone = make_clone("o8-self10")
	sh({ "git", "checkout", "-qb", "feature" }, clone)
	local st = require("yap.internal.self").state(clone)
	assert(st.state == "off-branch", "feature branch must be off-branch, got " .. tostring(st.state))
	assert(st.branch == "feature", "branch must be feature, got " .. tostring(st.branch))
	assert(st.default_branch == "main", "default branch must be main, got " .. tostring(st.default_branch))
end)

-- Y7-self/SELF-11: clean な clone に未追跡ファイルを追加した状態で `self.state`
test("oracle8: state classifies untracked file as dirty", function()
	local function make_clone(label)
		local up = new_dir(label .. "-up")
		sh({ "git", "init", "-q", "-b", "main" }, up)
		sh({ "git", "config", "user.email", "yap@example.invalid" }, up)
		sh({ "git", "config", "user.name", "yap tests" }, up)
		write(vim.fs.joinpath(up, "lua/yap/init.lua"), "return {}\n")
		sh({ "git", "add", "-A" }, up)
		sh({ "git", "commit", "-qm", "one" }, up)
		local holder = new_dir(label .. "-clone")
		local clone = vim.fs.joinpath(holder, "repo")
		sh({ "git", "clone", "-q", up, clone })
		return up, clone
	end
	local _, clone = make_clone("o8-self11")
	write(vim.fs.joinpath(clone, "scratch.txt"), "untracked\n")
	local st = require("yap.internal.self").state(clone)
	assert(st.state == "dirty", "untracked file must make checkout dirty, got " .. tostring(st.state))
end)

-- Y7-self/SELF-12: clone から `refs/remotes/origin/main` を削除した状態で `self.state`
test("oracle8: state classifies missing origin default ref as no-remote-ref", function()
	local function make_clone(label)
		local up = new_dir(label .. "-up")
		sh({ "git", "init", "-q", "-b", "main" }, up)
		sh({ "git", "config", "user.email", "yap@example.invalid" }, up)
		sh({ "git", "config", "user.name", "yap tests" }, up)
		write(vim.fs.joinpath(up, "lua/yap/init.lua"), "return {}\n")
		sh({ "git", "add", "-A" }, up)
		sh({ "git", "commit", "-qm", "one" }, up)
		local holder = new_dir(label .. "-clone")
		local clone = vim.fs.joinpath(holder, "repo")
		sh({ "git", "clone", "-q", up, clone })
		return up, clone
	end
	local _, clone = make_clone("o8-self12")
	sh({ "git", "update-ref", "-d", "refs/remotes/origin/main" }, clone)
	local st = require("yap.internal.self").state(clone)
	assert(st.state == "no-remote-ref", "missing origin/main must be no-remote-ref, got " .. tostring(st.state))
end)

-- Y7-self/SELF-13: git 管理外ディレクトリで `self.state(dir)`
test("oracle8: state reports error for non-git directory", function()
	local dir = new_dir("o8-self13")
	local st = require("yap.internal.self").state(dir)
	assert(st.state == "error", "non-git directory must report error, got " .. tostring(st.state))
	assert(type(st.error) == "string" and st.error ~= "", "error state must include an error message")
end)

-- Y7-selfB/SELF-23: `.gitignore` 対象の未追跡ファイルを clean clone に置いた状態で `self.state`
test("oracle8: self.state ignores gitignored files", function()
	local selfmod = require("yap.internal.self")
	local upstream = new_dir("self-ignore-upstream")
	local function git(args, cwd)
		local cmd = { "git" }
		vim.list_extend(cmd, args)
		return (sh(cmd, cwd):gsub("%s+$", ""))
	end
	git({ "init", "-q", "-b", "main" }, upstream)
	git({ "config", "user.email", "yap@example.invalid" }, upstream)
	git({ "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, ".gitignore"), "ignored.txt\n")
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	git({ "add", "-A" }, upstream)
	git({ "commit", "-qm", "one" }, upstream)
	local parent = new_dir("self-ignore-clone-parent")
	local clone = vim.fs.joinpath(parent, "clone")
	git({ "clone", "-q", upstream, clone }, TMP)
	write(vim.fs.joinpath(clone, "ignored.txt"), "ignored\n")
	local st = selfmod.state(clone)
	assert(st.state == "up-to-date", "ignored file must not make checkout dirty: " .. tostring(st.state))
end)

-- Y7-selfB/SELF-29: default branch から `feature/foo` のようなスラッシュを含む branch に切り替えて `self.state`
test("oracle8: self.state preserves slash-containing branch name and marks off-branch", function()
	local selfmod = require("yap.internal.self")
	local upstream = new_dir("self-slash-upstream")
	local function git(args, cwd)
		local cmd = { "git" }
		vim.list_extend(cmd, args)
		return (sh(cmd, cwd):gsub("%s+$", ""))
	end
	git({ "init", "-q", "-b", "main" }, upstream)
	git({ "config", "user.email", "yap@example.invalid" }, upstream)
	git({ "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	git({ "add", "-A" }, upstream)
	git({ "commit", "-qm", "one" }, upstream)
	local parent = new_dir("self-slash-clone-parent")
	local clone = vim.fs.joinpath(parent, "clone")
	git({ "clone", "-q", upstream, clone }, TMP)
	git({ "checkout", "-qb", "feature/foo" }, clone)
	local st = selfmod.state(clone)
	assert(st.state == "off-branch", "feature/foo must be off-branch: " .. tostring(st.state))
	assert(st.branch == "feature/foo", "branch name must preserve slash: " .. tostring(st.branch))
end)

-- Y7-selfB/SELF-30: `git worktree` で作成した `.git` がファイルの作業ツリーで `self.state`
test("oracle8: self.state reads branch via git fallback in a worktree", function()
	local selfmod = require("yap.internal.self")
	local upstream = new_dir("self-worktree-upstream")
	local function git(args, cwd)
		local cmd = { "git" }
		vim.list_extend(cmd, args)
		return (sh(cmd, cwd):gsub("%s+$", ""))
	end
	git({ "init", "-q", "-b", "main" }, upstream)
	git({ "config", "user.email", "yap@example.invalid" }, upstream)
	git({ "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	git({ "add", "-A" }, upstream)
	git({ "commit", "-qm", "one" }, upstream)
	local parent = new_dir("self-worktree-parent")
	local clone = vim.fs.joinpath(parent, "clone")
	git({ "clone", "-q", upstream, clone }, TMP)
	local wt = vim.fs.joinpath(parent, "wt")
	git({ "worktree", "add", "-q", "-b", "worktree-branch", wt }, clone)
	local st = selfmod.state(wt)
	assert(st.branch == "worktree-branch", "worktree branch must be read: " .. tostring(st.branch))
	assert(st.state == "off-branch", "worktree branch must be off-branch: " .. tostring(st.state))
end)

-- Y7-selfB/SELF-31: default branch が `trunk` の upstream から clone して `self.state`
test("oracle8: self.state uses custom default branch trunk", function()
	local selfmod = require("yap.internal.self")
	local upstream = new_dir("self-trunk-upstream")
	local function git(args, cwd)
		local cmd = { "git" }
		vim.list_extend(cmd, args)
		return (sh(cmd, cwd):gsub("%s+$", ""))
	end
	-- fix typo-safe command builder
	local function run(args, cwd)
		local cmd = { "git" }
		vim.list_extend(cmd, args)
		return (sh(cmd, cwd):gsub("%s+$", ""))
	end
	run({ "init", "-q", "-b", "trunk" }, upstream)
	run({ "config", "user.email", "yap@example.invalid" }, upstream)
	run({ "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	run({ "add", "-A" }, upstream)
	run({ "commit", "-qm", "one" }, upstream)
	local parent = new_dir("self-trunk-clone-parent")
	local clone = vim.fs.joinpath(parent, "clone")
	run({ "clone", "-q", upstream, clone }, TMP)
	local st = selfmod.state(clone)
	assert(st.default_branch == "trunk", "default branch must be trunk: " .. tostring(st.default_branch))
	assert(st.state == "up-to-date", "clean clone must be up-to-date: " .. tostring(st.state))
end)

-- Y7-selfB/SELF-35: upstream と一致する clean clone に `self.check`
test("oracle8: self.check reports up-to-date with current revision", function()
	local selfmod = require("yap.internal.self")
	local upstream = new_dir("self-check-current-upstream")
	local function git(args, cwd)
		local cmd = { "git" }
		vim.list_extend(cmd, args)
		return (sh(cmd, cwd):gsub("%s+$", ""))
	end
	git({ "init", "-q", "-b", "main" }, upstream)
	git({ "config", "user.email", "yap@example.invalid" }, upstream)
	git({ "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	git({ "add", "-A" }, upstream)
	git({ "commit", "-qm", "one" }, upstream)
	local parent = new_dir("self-check-current-clone-parent")
	local clone = vim.fs.joinpath(parent, "clone")
	git({ "clone", "-q", upstream, clone }, TMP)
	local head = git({ "rev-parse", "HEAD" }, clone)
	local res = selfmod.check(clone)
	assert(res.state == "up-to-date", "clean current clone must be up-to-date: " .. tostring(res.state))
	assert(res.rev == head, "rev must be current HEAD")
end)

-- Y8-commands/CMP-01: `M.complete("st", "Yap st")`
test("oracle8: complete filters subcommands by prefix", function()
	local commands = require("yap.commands")
	local got = commands.complete("st", "Yap st")
	assert(vim.deep_equal(got, { "status" }), "prefix st must complete to status")
end)

-- Y8-commands/CMP-03: `M.complete("zz", "Yap zz")`
test("oracle8: complete returns empty for unknown subcommand prefix", function()
	local commands = require("yap.commands")
	local got = commands.complete("zz", "Yap zz")
	assert(vim.deep_equal(got, {}), "unknown prefix must produce no candidates")
end)

-- Y8-commands/CMP-04: 3 プラグインを setup 後、`M.complete("", "Yap update ")`
test("oracle8: complete offers compiled plugin ids after update", function()
	local yap = require("yap")
	local commands = require("yap.commands")
	local base = new_dir("cmp_update_all")
	local pack = base .. "/pack/yap"
	local root = base .. "/local"
	local specs = {}
	for _, id in ipairs({ "gamma", "alpha", "beta" }) do
		write(root .. "/" .. id .. "/plugin/" .. id .. ".lua", "-- " .. id)
		specs[#specs + 1] = {
			dir = root .. "/" .. id,
			name = id,
			event = "User YapOracleCompletion",
		}
	end
	yap.setup(specs, setup_opts(pack, {}))
	local got = commands.complete("", "Yap update ")
	table.sort(got)
	assert(vim.deep_equal(got, { "alpha", "beta", "gamma" }), "all compiled plugin ids must be offered")
end)

-- Y8-commands/CMP-05: 3 プラグインを setup 後、`M.complete("be", "Yap update be")`
test("oracle8: complete filters plugin ids by prefix after update", function()
	local yap = require("yap")
	local commands = require("yap.commands")
	local base = new_dir("cmp_update_prefix")
	local pack = base .. "/pack/yap"
	local root = base .. "/local"
	local specs = {}
	for _, id in ipairs({ "alpha", "beta", "gamma" }) do
		write(root .. "/" .. id .. "/plugin/" .. id .. ".lua", "-- " .. id)
		specs[#specs + 1] = {
			dir = root .. "/" .. id,
			name = id,
			event = "User YapOracleCompletion",
		}
	end
	yap.setup(specs, setup_opts(pack, {}))
	local got = commands.complete("be", "Yap update be")
	assert(vim.deep_equal(got, { "beta" }), "plugin id prefix must filter update candidates")
end)

-- Y8-commands/CMP-06: 3 プラグインを setup 後、`M.complete("ga", "Yap update alpha ga")`
test("oracle8: complete supports plugin id prefix after earlier update names", function()
	local yap = require("yap")
	local commands = require("yap.commands")
	local base = new_dir("cmp_update_multi")
	local pack = base .. "/pack/yap"
	local root = base .. "/local"
	local specs = {}
	for _, id in ipairs({ "alpha", "beta", "gamma" }) do
		write(root .. "/" .. id .. "/plugin/" .. id .. ".lua", "-- " .. id)
		specs[#specs + 1] = {
			dir = root .. "/" .. id,
			name = id,
			event = "User YapOracleCompletion",
		}
	end
	yap.setup(specs, setup_opts(pack, {}))
	local got = commands.complete("ga", "Yap update alpha ga")
	assert(vim.deep_equal(got, { "gamma" }), "later update names must still complete plugin ids")
end)

-- Y8-commands/DSP-03: `status` サブコマンド、status が plugin/stale/self behind/summary を返す
test("oracle8: dispatch status renders status summary", function()
	local commands = require("yap.commands")
	local status = {
		plugins = {
			{
				id = "alpha.nvim",
				kind = "opt",
				state = "ok",
				rev = "1234567890",
				locked_rev = "abcdef1234",
				dir = "/tmp/alpha",
			},
		},
		stale = { { id = "old.nvim" } },
		self = { state = "behind", rev = "1111111199", remote_rev = "2222222288" },
		summary = { total = 1, installed = 1, missing = 0, mismatch = 0, stale = 1 },
	}
	local api = {
		status = function()
			return status
		end,
	}
	local orig = vim.notify
	local calls = {}
	vim.notify = function(msg, level)
		calls[#calls + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(commands.dispatch, api, { fargs = { "status" }, bang = false })
	vim.notify = orig
	assert(ok, "dispatch must not throw: " .. tostring(err))
	assert(#calls == 1, "exactly one status notification expected")
	assert(calls[1].level == vim.log.levels.INFO, "status must notify at INFO")
	local msg = calls[1].msg
	for _, needle in ipairs({
		"alpha.nvim",
		"12345678",
		"abcdef12",
		"old.nvim",
		"stale (not declared)",
		"yap (itself)",
		"behind",
		"run :Yap update",
		"total 1, installed 1, missing 0, mismatch 0, stale 1",
	}) do
		assert(msg:find(needle, 1, true), "status output missing: " .. needle)
	end
end)

-- Y8-commands/DSP-05: `sync` サブコマンド、report に installed/repaired/removed/updated/unchanged
test("oracle8: dispatch sync calls API with confirm and renders report", function()
	local commands = require("yap.commands")
	local seen_opts
	local report = {
		installed = { "a", "b" },
		repaired = { "r1", "r2" },
		removed = { "c" },
		updated = {
			{ id = "d", label = "v2" },
			{ id = "e", rev = "1234567890" },
		},
		unchanged = { "f", "g" },
	}
	local api = {
		sync = function(opts)
			seen_opts = opts
			return report
		end,
	}
	local orig = vim.notify
	local calls = {}
	vim.notify = function(msg, level)
		calls[#calls + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(commands.dispatch, api, { fargs = { "sync" }, bang = false })
	vim.notify = orig
	assert(ok, "dispatch must not throw: " .. tostring(err))
	assert(seen_opts and seen_opts.confirm == true, "sync must request confirmation")
	assert(#calls == 1, "exactly one sync notification expected")
	assert(calls[1].level == vim.log.levels.INFO, "sync report must notify at INFO")
	local msg = calls[1].msg
	for _, needle in ipairs({
		"installed 2: a, b",
		"repaired lock metadata for 2 plugin(s)",
		"removed 1: c",
		"updated 2: d v2, e 12345678",
		"up to date: 2",
	}) do
		assert(msg:find(needle, 1, true), "sync report missing: " .. needle)
	end
end)

-- Y8-commands/DSP-07: `sync` の report が `{ cancelled = true, installed = { "ignored" } }`
test("oracle8: dispatch sync reports cancellation only", function()
	local commands = require("yap.commands")
	local api = {
		sync = function()
			return { cancelled = true, installed = { "ignored" } }
		end,
	}
	local orig = vim.notify
	local calls = {}
	vim.notify = function(msg, level)
		calls[#calls + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(commands.dispatch, api, { fargs = { "sync" }, bang = false })
	vim.notify = orig
	assert(ok, "dispatch must not throw: " .. tostring(err))
	assert(#calls == 1, "exactly one sync notification expected")
	assert(calls[1].level == vim.log.levels.INFO, "cancelled sync must notify at INFO")
	assert(calls[1].msg:find("cancelled", 1, true), "cancellation must be reported")
	assert(not calls[1].msg:find("ignored", 1, true), "installed list must be ignored when cancelled")
end)

-- Y8-commands/DSP-08: `update`（name なし、bang なし）
test("oracle8: dispatch update without names uses confirm and no force", function()
	local commands = require("yap.commands")
	local seen_names, seen_opts
	local api = {
		update = function(names, opts)
			seen_names = names
			seen_opts = opts
			return { unchanged = { "a", "b" } }
		end,
	}
	local orig = vim.notify
	local calls = {}
	vim.notify = function(msg, level)
		calls[#calls + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(commands.dispatch, api, { fargs = { "update" }, bang = false })
	vim.notify = orig
	assert(ok, "dispatch must not throw: " .. tostring(err))
	assert(seen_names == nil, "no names must pass nil to update")
	assert(seen_opts and seen_opts.confirm == true, "plain update must confirm")
	assert(seen_opts.force == false, "plain update must not force")
	assert(#calls == 1, "exactly one update notification expected")
	assert(calls[1].level == vim.log.levels.INFO, "update report must notify at INFO")
	assert(calls[1].msg:find("up to date: 2", 1, true), "unchanged count must be shown")
end)

-- Y8-commands/DSP-09: `update alpha beta` を bang 付きで実行
test("oracle8: dispatch bang update passes names and force", function()
	local commands = require("yap.commands")
	local seen_names, seen_opts
	local api = {
		update = function(names, opts)
			seen_names = names
			seen_opts = opts
			return { updated = { { id = "alpha", label = "v1.0.0" } } }
		end,
	}
	local orig = vim.notify
	local calls = {}
	vim.notify = function(msg, level)
		calls[#calls + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(commands.dispatch, api, {
		fargs = { "update", "alpha", "beta" },
		bang = true,
	})
	vim.notify = orig
	assert(ok, "dispatch must not throw: " .. tostring(err))
	assert(vim.deep_equal(seen_names, { "alpha", "beta" }), "update names must be forwarded")
	assert(seen_opts and seen_opts.confirm == false, "bang update must skip confirmation")
	assert(seen_opts.force == true, "bang update must set force")
	assert(#calls == 1, "exactly one update notification expected")
	assert(calls[1].msg:find("updated 1: alpha v1.0.0", 1, true), "updated entry must be shown")
end)

-- Y8-commands/DSP-11: `clean`、report `{ removed = { "old.nvim" } }`
test("oracle8: dispatch clean renders removed entries", function()
	local commands = require("yap.commands")
	local api = {
		clean = function()
			return { removed = { "old.nvim" } }
		end,
	}
	local orig = vim.notify
	local calls = {}
	vim.notify = function(msg, level)
		calls[#calls + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(commands.dispatch, api, { fargs = { "clean" }, bang = false })
	vim.notify = orig
	assert(ok, "dispatch must not throw: " .. tostring(err))
	assert(#calls == 1, "exactly one clean notification expected")
	assert(calls[1].level == vim.log.levels.INFO, "clean report must notify at INFO")
	assert(calls[1].msg:find("removed 1: old.nvim", 1, true), "removed entry must be shown")
end)

-- Y8-commands/DSP-12: `reload` で API が truthy な report を返す
test("oracle8: dispatch reload notifies on truthy result", function()
	local commands = require("yap.commands")
	local api = {
		reload = function()
			return {}
		end,
	}
	local orig = vim.notify
	local calls = {}
	vim.notify = function(msg, level)
		calls[#calls + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(commands.dispatch, api, { fargs = { "reload" }, bang = false })
	vim.notify = orig
	assert(ok, "dispatch must not throw: " .. tostring(err))
	assert(#calls == 1, "exactly one reload notification expected")
	assert(calls[1].level == vim.log.levels.INFO, "reload success must notify at INFO")
	assert(calls[1].msg:find("reloaded", 1, true), "reload success must be reported")
end)

-- Y8-commands/REG-01: `commands.register(api1)` の後に `commands.register(api2)`、続けて `:Yap status`
test("oracle8: register is idempotent and preserves first API", function()
	local commands = require("yap.commands")
	pcall(vim.cmd, "delcommand Yap")
	local api_calls = {}
	local function make_api(tag)
		return {
			status = function()
				api_calls[#api_calls + 1] = tag
				return { plugins = {}, stale = {}, summary = {} }
			end,
		}
	end
	local orig = vim.notify
	local notes = {}
	vim.notify = function(msg, level)
		notes[#notes + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(function()
		commands.register(make_api("first"))
		commands.register(make_api("second"))
		vim.cmd("Yap status")
	end)
	vim.notify = orig
	pcall(vim.cmd, "delcommand Yap")
	assert(ok, "registered :Yap must run without error: " .. tostring(err))
	assert(vim.deep_equal(api_calls, { "first" }), "second register must not replace the command")
	assert(#notes == 1, "status should produce one notification")
end)

-- Y8-commands/REG-02: 外部で作成済みの `:Yap` がある状態で `commands.register(api)`
test("oracle8: register does not replace an existing Yap command", function()
	local commands = require("yap.commands")
	pcall(vim.cmd, "delcommand Yap")
	local foreign_called = 0
	vim.api.nvim_create_user_command("Yap", function()
		foreign_called = foreign_called + 1
	end, { nargs = "*" })
	local fake_called = false
	local api = {
		status = function()
			fake_called = true
			return {}
		end,
	}
	local ok, err = pcall(function()
		commands.register(api)
		vim.cmd("Yap status")
	end)
	pcall(vim.cmd, "delcommand Yap")
	assert(ok, "existing :Yap must run without error: " .. tostring(err))
	assert(foreign_called == 1, "pre-existing :Yap must remain active")
	assert(fake_called == false, "register must not replace an existing :Yap")
end)

-- Y8-commandsA/CMP-13: `M.complete("", "Yap frobnicate ")`
test("oracle8: complete unknown subcommand trailing returns nothing", function()
	local M = require("yap.commands")
	local got = M.complete("", "Yap frobnicate ")
	assert(vim.deep_equal(got, {}), "only update should accept plugin id completion")
end)

-- Y8-commandsA/DSP-23: `status` で self が `up-to-date`、rev/remote_revあり
test("oracle8: dispatch status up-to-date self omits update hint", function()
	local M = require("yap.commands")
	local api = {
		status = function()
			return {
				plugins = {},
				stale = {},
				self = { state = "up-to-date", rev = "1234567890abcdef", remote_rev = "abcdef1234567890" },
				summary = { total = 0, installed = 0, missing = 0, mismatch = 0, stale = 0 },
			}
		end,
	}
	local orig = vim.notify
	local notes = {}
	vim.notify = function(msg, level)
		notes[#notes + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(function()
		M.dispatch(api, { fargs = { "status" }, bang = false })
		assert(#notes == 1, "status must notify once")
		assert(
			notes[1].msg:find("up-to-date (head 12345678, remote abcdef12)", 1, true) ~= nil,
			"up-to-date self should show head and remote revisions"
		)
		assert(notes[1].msg:find("run :Yap update", 1, true) == nil, "only behind self should suggest :Yap update")
	end)
	vim.notify = orig
	if not ok then
		error(err, 0)
	end
end)

-- Y8-commandsA/REG-03: `M.register()` をapiなしで呼び、dispatch時に `package.loaded["yap"]` を差し替え
test("oracle8: register without api resolves yap at dispatch time", function()
	local M = require("yap.commands")
	pcall(vim.api.nvim_del_user_command, "Yap")
	local orig_notify = vim.notify
	local notes = {}
	vim.notify = function(msg, level)
		notes[#notes + 1] = { msg = msg, level = level }
	end
	local old_yap = package.loaded["yap"]
	local called = false
	local fake = {
		status = function()
			called = true
			return {
				plugins = {},
				stale = {},
				summary = { total = 0, installed = 0, missing = 0, mismatch = 0, stale = 0 },
			}
		end,
	}
	package.loaded["yap"] = fake
	local ok, err = pcall(function()
		M.register()
		vim.cmd("Yap status")
		assert(called, "dispatch must resolve require('yap') at dispatch time")
		assert(#notes == 1, "status must notify once")
		assert(notes[1].level == vim.log.levels.INFO, "status notification must be INFO")
	end)
	package.loaded["yap"] = old_yap
	pcall(vim.api.nvim_del_user_command, "Yap")
	vim.notify = orig_notify
	if not ok then
		error(err, 0)
	end
end)

-- Y8-commandsB/CMP-10: `alpha`/`beta`/`gamma` を setup 後、`M.complete("al", "Yap! update al")`
test("oracle8: :Yap! update のプラグインID補完", function()
	local root = new_dir("cmp10")
	local pack = root .. "/site/pack/yap"
	vim.fn.mkdir(pack, "p")
	yap.setup({
		{ "author/alpha" },
		{ "author/beta" },
		{ "author/gamma" },
	}, setup_opts(pack, {}))
	local cmds = require("yap.commands")
	local got = cmds.complete("al", "Yap! update al")
	assert(
		vim.deep_equal(got, { "alpha" }),
		"bang付き :Yap! update でも update のプラグインID補完が効くべき"
	)
end)

-- Y8-commandsB/CMP-11: `alpha`/`beta` を setup 後、`M.complete("al", "Yap   update al")`（コマンド名とサブコマンド間に複数空白）
test("oracle8: 複数空白を挟んだ update の補完", function()
	local root = new_dir("cmp11")
	local pack = root .. "/site/pack/yap"
	vim.fn.mkdir(pack, "p")
	yap.setup({
		{ "author/alpha" },
		{ "author/beta" },
	}, setup_opts(pack, {}))
	local cmds = require("yap.commands")
	local got = cmds.complete("al", "Yap   update al")
	assert(
		vim.deep_equal(got, { "alpha" }),
		"複数空白を挟んでも update のプラグインID補完が効くべき"
	)
end)

-- Y8-commandsB/DSP-20: sync レポート `{ updated = {{ id="plug", rev="1234567890abcdef" }}, unchanged = {"a","b"} }`
test("oracle8: updated の rev フォールバックと unchanged 件数表示", function()
	local M = require("yap.commands")
	local api = {
		sync = function()
			return {
				updated = { { id = "plug", rev = "1234567890abcdef" } },
				unchanged = { "a", "b" },
			}
		end,
	}
	local notes = {}
	local orig = vim.notify
	vim.notify = function(msg, level)
		notes[#notes + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(function()
		M.dispatch(api, { fargs = { "sync" }, bang = false })
		assert(#notes == 1, "レポート通知は1回であるべき")
		assert(notes[1].level == vim.log.levels.INFO, "成功レポートは INFO であるべき")
		assert(
			notes[1].msg:find("updated 1: plug 12345678", 1, true),
			"label がなければ rev 先頭8桁を表示すべき（要判断）"
		)
		assert(notes[1].msg:find("up to date: 2", 1, true), "unchanged 件数が表示されるべき")
	end)
	vim.notify = orig
	if not ok then
		error(err)
	end
end)

-- Y1-spec/SPEC-02: 末尾スラッシュ付きの絶対パスを `dir` に指定
test("oracle8: dir is normalized as a local checkout and keeps basename identity", function()
	local spec = require("yap.spec")
	local root = new_dir("oracle8-dir")
	local p = root .. "/my-local.nvim/"
	local c = spec.compile({ { dir = p } })
	local e = c.registry["my-local.nvim"]
	assert(e, "dir basename must be the registry id")
	assert(e.local_plugin == true, "dir must mark the plugin local")
	assert(e.pkg == nil, "local plugins must not have an installer package name")
	assert((e.src:gsub("/+$", "")) == root .. "/my-local.nvim", "src must resolve to the dir path")
	assert(e.dir == root .. "/my-local.nvim", "runtime path must have no trailing slash")
end)

-- Y1-spec/SPEC-03: `.src = "~/yap-oracle-tilde.nvim"`（トップレベル `[1]` なし）
test("oracle8: src alias expands tilde and becomes a local plugin", function()
	local spec = require("yap.spec")
	local raw = "~/yap-oracle-tilde.nvim"
	local expanded = vim.fn.expand(raw)
	local c = spec.compile({ { src = raw } })
	local e = c.registry["yap-oracle-tilde.nvim"]
	assert(e, "src alias must participate in identity derivation")
	assert(e.src == expanded, "leading ~ must be expanded")
	assert(e.local_plugin == true, "expanded ~ path must be local")
	assert(e.dir == expanded, "local dir must be the expanded absolute path")
end)

-- Y1-spec/SPEC-05: `dev=true`, `fallback=true` で、dev root 配下に存在するプラグインと存在しないプラグインを同時に compile
test("oracle8: dev.fallback uses remote only for missing root-derived checkout", function()
	local spec = require("yap.spec")
	local root = new_dir("oracle8-fallback")
	vim.fn.mkdir(root .. "/present.nvim", "p")
	local c = spec.compile({
		{ "acme/missing.nvim", dev = true },
		{ "acme/present.nvim", dev = true },
	}, { dev = { path = root, fallback = true } })
	local missing = c.registry["missing.nvim"]
	local present = c.registry["present.nvim"]
	assert(missing, "missing plugin must still be registered")
	assert(missing.src == "https://github.com/acme/missing.nvim", "missing dev checkout must fall back to remote")
	assert(missing.local_plugin == false, "fallback remote must be installer-managed")
	assert(missing.pkg == "missing.nvim", "fallback remote must keep package name")
	assert(present.src == root .. "/present.nvim", "existing dev checkout must be used")
	assert(present.local_plugin == true, "existing dev checkout must remain local")
end)

-- Y1-spec/SPEC-11: 明示 `after = { "a.nvim" }` と単一文字列 `dependencies = "acme/d.nvim"` を持つ spec
test("oracle8: after merges explicit first then dependency-derived without mutating input", function()
	local spec = require("yap.spec")
	local b_spec = { "acme/b.nvim", after = { "a.nvim" }, dependencies = "acme/d.nvim" }
	local c = spec.compile({
		{ "acme/a.nvim" },
		{ "acme/d.nvim" },
		b_spec,
	})
	local after = c.registry["b.nvim"].after
	assert(#after == 2, "after must contain explicit and dependency-derived entries once each")
	assert(after[1] == "a.nvim", "explicit after must come first")
	assert(after[2] == "d.nvim", "dependency-derived after must come second")
	assert(#b_spec.after == 1 and b_spec.after[1] == "a.nvim", "compile must not mutate the input after table")
end)

-- Y1-spec/SPEC-13: source 以外のフィールドを持たない最小 spec `{ "acme/plain.nvim" }`
test("oracle8: minimal spec receives documented defaults", function()
	local spec = require("yap.spec")
	local c = spec.compile({ { "acme/plain.nvim" } })
	local e = c.registry["plain.nvim"]
	assert(e, "minimal spec must be registered")
	assert(e.enabled == true, "enabled defaults to true")
	assert(e.cond == nil, "cond defaults to nil")
	assert(e.priority == 50, "priority defaults to 50")
	assert(e.silent == false, "silent defaults to false")
	assert(e.pin == false, "pin defaults to false")
	assert(#e.after == 0, "after defaults to empty")
	assert(e.lazy == nil, "lazy defaults to nil")
	assert(e.has_route == false, "no trigger means no route")
	assert(e.eager == true, "triggerless non-dependency must be eager")
	assert(e.pack_kind == "start", "eager plugin must be placed under start")
	assert(e.local_plugin == false, "GitHub source must be installer-managed")
	assert(e.pkg == "plain.nvim", "managed plugin must keep package basename")
end)

-- Y1-spec/SPEC-15: `enabled="yes"`, `cond=1`, `priority="high"`, `lazy="yes"` をそれぞれ単独で指定
test("oracle8: enabled/cond/priority/lazy reject invalid types", function()
	local spec = require("yap.spec")
	local cases = {
		{ field = "enabled", value = "yes", msg = "enabled must be a function or boolean" },
		{ field = "cond", value = 1, msg = "cond must be a function or boolean" },
		{ field = "priority", value = "high", msg = "priority must be a number" },
		{ field = "lazy", value = "yes", msg = "lazy must be a boolean" },
	}
	for _, c in ipairs(cases) do
		local s = { "acme/bad-" .. c.field .. ".nvim" }
		s[c.field] = c.value
		local ok, err = pcall(spec.compile, { s })
		assert(not ok, c.field .. " with invalid type must be rejected")
		assert(tostring(err):find(c.msg, 1, true), c.field .. " error must describe allowed types, got: " .. tostring(err))
	end
end)

-- Y1-spec/SPEC-16: `opts` のみ、`config=true + main`、`config=function + opts`、および非対応の `config={...}` をそれぞれ compile
test("oracle8: opts/config desugaring and deprecated table config rejection", function()
	local spec = require("yap.spec")
	local opts1 = { foo = 1 }
	local fn = function() end
	local c = spec.compile({
		{ "acme/opts.nvim", opts = opts1 },
		{ "acme/configtrue.nvim", config = true, main = "my.mod" },
		{ "acme/configfn.nvim", config = fn, opts = { bar = 2 } },
	})
	local opts_e = c.registry["opts.nvim"]
	assert(type(opts_e.config) == "function", "opts without config must desugar to a setup function")
	assert(opts_e.opts == opts1, "opts table must be preserved")
	local true_e = c.registry["configtrue.nvim"]
	assert(type(true_e.config) == "function", "config=true must desugar to a setup function")
	assert(true_e.main == "my.mod", "explicit main must be preserved")
	local fn_e = c.registry["configfn.nvim"]
	assert(fn_e.config == fn, "explicit config function must be preserved")

	local ok, err = pcall(spec.compile, { { "acme/badcfg.nvim", config = { a = 1 } } })
	assert(not ok, "table-valued config must be rejected")
	assert(tostring(err):find("deprecated opts alias", 1, true), "table config error must name the deprecated opts alias")
end)

-- Y1-spec/SPEC-21: keys entry に `lhs="K"`, `rhs="<cmd>echo 1<cr>"`, `desc="D"`, 未対応オプション `remap=true`, `noremap=false`
test("oracle8: dropped key options are reported in sorted order while route keeps supported fields", function()
	local spec = require("yap.spec")
	local c = spec.compile({
		{
			"acme/keys.nvim",
			keys = {
				{ "K", rhs = "<cmd>echo 1<cr>", desc = "D", remap = true, noremap = false },
			},
		},
	})
	local variants = c.routes.keys["K"]
	assert(variants and variants[1], "supported key route must be registered")
	assert(variants[1].mode == "n", "default mode must be n")
	assert(variants[1].rhs == "<cmd>echo 1<cr>", "rhs must be preserved")
	assert(variants[1].desc == "D", "desc must be preserved")
	assert(variants[1].ids[1] == "keys.nvim", "route must reference the plugin id")
	local found = false
	for _, d in ipairs(c.diagnostics) do
		if d.id == "yap-016" and d.detail and d.detail:find("noremap, remap", 1, true) then
			found = true
			break
		end
	end
	assert(found, "dropped key options must be listed in sorted order in yap-016")
end)

-- Y1-spec/SPEC-22: `build=false`, `build={}`, `build={"echo 1"}`, `build=<function>` の4 spec
test("oracle8: build=false and empty build list normalize to nil", function()
	local spec = require("yap.spec")
	local fn = function() end
	local c = spec.compile({
		{ "acme/b1.nvim", build = false },
		{ "acme/b2.nvim", build = {} },
		{ "acme/b3.nvim", build = { "echo 1" } },
		{ "acme/b4.nvim", build = fn },
	})
	assert(c.registry["b1.nvim"].build == nil, "build=false must normalize to nil")
	assert(c.registry["b2.nvim"].build == nil, "empty build list must normalize to nil")
	local b3 = c.registry["b3.nvim"].build
	assert(type(b3) == "table" and b3[1] == "echo 1", "non-empty build list must be preserved")
	assert(c.registry["b4.nvim"].build == fn, "build function must be preserved")
end)

-- Y1-spec/SPEC-25: trigger `event="BufEnter"` を持ちつつ `lazy=false` を指定
test("oracle8: lazy=false forces start placement even when a trigger route exists", function()
	local spec = require("yap.spec")
	local c = spec.compile({
		{ "acme/force-start.nvim", event = "BufEnter", lazy = false },
	})
	local e = c.registry["force-start.nvim"]
	assert(e, "plugin must be registered")
	assert(e.has_route == true, "event trigger must still create a route")
	assert(e.eager == true, "lazy=false must override trigger-derived laziness")
	assert(e.pack_kind == "start", "lazy=false plugin must be placed under start")
	local variants = c.routes.events["BufEnter"]
	assert(variants and variants[1] and variants[1].ids[1] == "force-start.nvim", "event route must reference the plugin")
end)

-- Y2-trigger/TRG-02: `event = "BufReadPre *.rs"` の文字列pattern形式
test("oracle8: string event with pattern parses into event and pattern", function()
	local function C(specs)
		local a, b = yap.compile(specs)
		if type(a) == "table" and a.routes then
			return a.entries or a, a.routes
		end
		if type(b) == "table" then
			return a, b
		end
		return a, a and a.routes or a
	end

	local _, routes = C({
		{ src = "https://example.invalid/p.nvim", event = "BufReadPre *.rs" },
	})
	local vs = routes.events and routes.events.BufReadPre
	assert(vs and #vs == 1, "patterned string event must create one variant")
	assert(vs[1].pattern == "*.rs", "pattern must be split from the event string")
	assert(vs[1].ids[1] == "p.nvim", "plugin id must be routed")
end)

-- Y2-trigger/TRG-04: `event = { event = {"BufRead", "BufWrite"}, pattern = "*.rs" }`
test("oracle8: event array with shared pattern expands aliases", function()
	local function C(specs)
		local a, b = yap.compile(specs)
		if type(a) == "table" and a.routes then
			return a.entries or a, a.routes
		end
		if type(b) == "table" then
			return a, b
		end
		return a, a and a.routes or a
	end

	local _, routes = C({
		{
			src = "https://example.invalid/arr.nvim",
			event = { event = { "BufRead", "BufWrite" }, pattern = "*.rs" },
		},
	})
	local read = routes.events and routes.events.BufReadPost
	local write = routes.events and routes.events.BufWritePre
	assert(read and #read == 1, "BufRead alias must route to BufReadPost")
	assert(write and #write == 1, "BufWrite alias must route to BufWritePre")
	assert(read[1].pattern == "*.rs", "BufRead variant must inherit shared pattern")
	assert(write[1].pattern == "*.rs", "BufWrite variant must inherit shared pattern")
	assert(read[1].ids[1] == "arr.nvim" and write[1].ids[1] == "arr.nvim", "same plugin id must appear in both routes")
end)

-- Y2-trigger/TRG-15: `keys = { "<leader>a", { "<leader>b", ":echo 1<CR>" } }`
test("oracle8: keys array supports string and tuple entries", function()
	local function C(specs)
		local a, b = yap.compile(specs)
		if type(a) == "table" and a.routes then
			return a.entries or a, a.routes
		end
		if type(b) == "table" then
			return a, b
		end
		return a, a and a.routes or a
	end

	local _, routes = C({
		{
			src = "https://example.invalid/keys.nvim",
			keys = { "<leader>a", { "<leader>b", ":echo 1<CR>" } },
		},
	})
	local a = routes.keys and routes.keys["<leader>a"]
	local b = routes.keys and routes.keys["<leader>b"]
	assert(a and #a == 1 and a[1].mode == "n" and a[1].rhs == nil, "string tuple must route as n-mode without rhs")
	assert(b and #b == 1, "tuple key must route one variant")
	assert(b[1].mode == "n", "tuple key mode must default to n")
	assert(b[1].rhs == ":echo 1<CR>", "second tuple element must become rhs")
	assert(b[1].ids[1] == "keys.nvim", "plugin id must be routed")
end)

-- Y2-trigger/TRG-16: `keys = { { lhs = "<leader>m", mode = { "n", "v", "n" } } }`
test("oracle8: key mode array expands in order and deduplicates", function()
	local function C(specs)
		local a, b = yap.compile(specs)
		if type(a) == "table" and a.routes then
			return a.entries or a, a.routes
		end
		if type(b) == "table" then
			return a, b
		end
		return a, a and a.routes or a
	end

	local _, routes = C({
		{
			src = "https://example.invalid/modes.nvim",
			keys = { { lhs = "<leader>m", mode = { "n", "v", "n" } } },
		},
	})
	local vs = routes.keys and routes.keys["<leader>m"]
	assert(vs and #vs == 2, "duplicate modes must be deduplicated")
	assert(vs[1].mode == "n", "first mode must be n in declaration order")
	assert(vs[2].mode == "v", "second mode must be v in declaration order")
	assert(vs[1].ids[1] == "modes.nvim" and vs[2].ids[1] == "modes.nvim", "plugin id must be in both mode variants")
end)

-- Y2-trigger/TRG-20: 同一lhsの宣言順。`x`: 通常→false、`y`: 通常→false→通常(rhs付き)
test("oracle8: key false cancels and later binding re-adds in declaration order", function()
	local function C(specs)
		local a, b = yap.compile(specs)
		if type(a) == "table" and a.routes then
			return a.entries or a, a.routes
		end
		if type(b) == "table" then
			return a, b
		end
		return a, a and a.routes or a
	end

	local _, routes = C({
		{
			src = "https://example.invalid/order.nvim",
			keys = {
				{ lhs = "<leader>x" },
				{ lhs = "<leader>x", rhs = false },
				{ lhs = "<leader>y" },
				{ lhs = "<leader>y", rhs = false },
				{ lhs = "<leader>y", rhs = ":echo<CR>" },
			},
		},
	})
	assert(not (routes.keys and routes.keys["<leader>x"]), "later false must cancel earlier x binding")
	local y = routes.keys and routes.keys["<leader>y"]
	assert(y and #y == 1, "later binding must re-add y as one variant")
	assert(y[1].rhs == ":echo<CR>", "re-added y must use the later rhs")
	assert(y[1].ids[1] == "order.nvim", "plugin id must be present in re-added route")
end)

-- Y2-trigger/TRG-22: 同一lhs `<leader>f` を global と `ft = "lua"` の2宣言
test("oracle8: key ft declaration is distinct from global declaration", function()
	local function C(specs)
		local a, b = yap.compile(specs)
		if type(a) == "table" and a.routes then
			return a.entries or a, a.routes
		end
		if type(b) == "table" then
			return a, b
		end
		return a, a and a.routes or a
	end

	local _, routes = C({
		{
			src = "https://example.invalid/ftkey.nvim",
			keys = {
				{ lhs = "<leader>f" },
				{ lhs = "<leader>f", ft = "lua" },
			},
		},
	})
	local vs = routes.keys and routes.keys["<leader>f"]
	assert(vs and #vs == 2, "global and ft-scoped keys must be separate variants")
	local global, lua
	for _, v in ipairs(vs) do
		if v.ft == nil then
			global = v
		elseif type(v.ft) == "table" and v.ft[1] == "lua" then
			lua = v
		end
	end
	assert(global and global.ids[1] == "ftkey.nvim", "global variant must exist")
	assert(lua and lua.ids[1] == "ftkey.nvim", "lua-scoped variant must exist with normalized ft array")
end)

-- Y1-specA/SPEC-26: `url = "https://gitlab.com/acme/foo.nvim.git"` のみを持つ spec
test("oracle8: url field derives identity without .git", function()
	local compile = require("yap.spec").compile
	local url = "https://gitlab.com/acme/foo.nvim.git"
	local c = compile({ { url = url } })
	local e = c.registry["foo.nvim"]
	assert(e ~= nil, "url-only spec should derive id from URL basename without .git")
	assert(e.src == url, "url field should be the resolved source")
	assert(e.pkg == "foo.nvim", "non-local package dir should use derived id")
	assert(e.pack_kind == "start", "trigger-free plugin should be eager/start")
end)

-- Y1-specA/SPEC-29: 明示 `name` が `"bad name"`, `"bad/name"`, `".."` の各 spec
test("oracle8: explicit invalid package names are rejected", function()
	local compile = require("yap.spec").compile
	local cases = {
		{ name = "bad name", needle = "whitespace" },
		{ name = "bad/name", needle = "path separators" },
		{ name = "..", needle = "relative path component" },
	}
	for _, c in ipairs(cases) do
		local ok, err = pcall(compile, { { "acme/foo.nvim", name = c.name } })
		assert(not ok, "invalid explicit name should be rejected: " .. c.name)
		assert(tostring(err):find(c.needle, 1, true), "error should mention " .. c.needle .. ": " .. tostring(err))
	end
end)

-- Y1-specA/SPEC-32: `[1] = "acme/lazy.nvim"`、`lazy = true`、trigger なし
test("oracle8: lazy=true without trigger stays opt", function()
	local compile = require("yap.spec").compile
	local c = compile({ { "acme/lazy.nvim", lazy = true } })
	local e = c.registry["lazy.nvim"]
	assert(e ~= nil, "spec should compile")
	assert(e.lazy == true, "lazy=true should be preserved")
	assert(e.has_route == false, "spec has no trigger route")
	assert(e.eager == false, "lazy=true must not be eager")
	assert(e.pack_kind == "opt", "lazy plugin belongs under opt")
end)

-- Y1-specA/SPEC-34: `module = { "mod.one", "mod.two" }`
test("oracle8: module array registers require routes", function()
	local compile = require("yap.spec").compile
	local c = compile({ { "acme/mod.nvim", module = { "mod.one", "mod.two" } } })
	local e = c.registry["mod.nvim"]
	assert(e ~= nil, "spec should compile")
	assert(e.has_route == true, "module is a trigger")
	assert(e.pack_kind == "opt", "module-triggered plugin should be lazy/opt")
	assert(c.routes.modules["mod.one"] and c.routes.modules["mod.one"][1] == "mod.nvim", "first module route missing")
	assert(c.routes.modules["mod.two"] and c.routes.modules["mod.two"][1] == "mod.nvim", "second module route missing")
end)

-- Y1-specA/SPEC-38: 2 プラグインが同じ `lhs = "K", mode = "n"` を異なる `rhs` (`"a"`, `"b"`) で宣言
test("oracle8: shared key with different rhs warns and keeps first", function()
	local compile = require("yap.spec").compile
	local c = compile({
		{ "acme/a.nvim", keys = { { lhs = "K", rhs = "a" } } },
		{ "acme/b.nvim", keys = { { lhs = "K", rhs = "b" } } },
	})
	local variants = c.routes.keys.K
	assert(variants and #variants == 1, "shared lhs/mode should share one route variant")
	assert(variants[1].rhs == "a", "first declaration should win rhs")
	assert(
		#variants[1].ids == 2 and variants[1].ids[1] == "a.nvim" and variants[1].ids[2] == "b.nvim",
		"both plugin ids should share the variant"
	)
	local found = false
	for _, d in ipairs(c.diagnostics) do
		if type(d.message) == "string" and d.message:find("keeping the first", 1, true) then
			found = true
		end
	end
	assert(found, "mismatched shared key options should warn")
end)

-- Y2-triggerA/TRG-41: 1 spec、`cmd = "Foo", lazy = true`
test("oracle8: TRG-41 lazy true with cmd stays lazy but keeps route", function()
	local opts = setup_opts(new_dir("oracle8-trg41"), {})
	local r = yap.compile({ { "trg41", cmd = "Foo", lazy = true } }, opts)
	local e = r.registry.trg41
	assert(e and e.eager == false and e.pack_kind == "opt", "explicit lazy=true must keep plugin lazy")
	assert(r.routes.cmds.Foo and r.routes.cmds.Foo[1] == "trg41", "cmd route must still exist")
end)

-- Y2-triggerA/TRG-43: 1 spec、event/cmd/ft/keys を同時指定
test("oracle8: TRG-43 mixed trigger kinds build all routes", function()
	local opts = setup_opts(new_dir("oracle8-trg43"), {})
	local r = yap.compile({
		{
			"trg43",
			event = "BufRead",
			cmd = { "Foo", "Bar" },
			ft = { "lua", "python" },
			keys = { "<leader>a", { lhs = "<leader>b", mode = { "n", "v" }, ft = "lua" } },
		},
	}, opts)
	local e = r.registry.trg43
	assert(e and e.eager == false and e.pack_kind == "opt", "triggered spec must be lazy/opt")
	assert(r.routes.events.BufReadPost and r.routes.events.BufReadPost[1].ids[1] == "trg43", "event route missing")
	assert(r.routes.cmds.Foo and r.routes.cmds.Foo[1] == "trg43", "cmd Foo route missing")
	assert(r.routes.cmds.Bar and r.routes.cmds.Bar[1] == "trg43", "cmd Bar route missing")
	assert(r.routes.fts.lua and r.routes.fts.lua[1] == "trg43", "ft lua route missing")
	assert(r.routes.fts.python and r.routes.fts.python[1] == "trg43", "ft python route missing")
	local a = r.routes.keys["<leader>a"]
	assert(a and #a == 1 and a[1].mode == "n", "string key must be n-mode variant")
	local b = r.routes.keys["<leader>b"]
	assert(b and #b == 2 and b[1].mode == "n" and b[2].mode == "v", "mode array key must expand")
	assert(b[1].ft and b[1].ft[1] == "lua" and b[2].ft[1] == "lua", "ft must propagate to expanded key variants")
end)

-- Y3-dispatch/D-02: BufReadPost の dispatch で、load 中に BufReadPre/BufReadPost の autocmd を登録。
test("oracle8: BufReadPost dispatch replays BufReadPre root with original data", function()
	local dispatch = require("yap.internal.dispatch")
	local group_name = "oracle8_brp_chain"
	pcall(vim.api.nvim_del_augroup_by_name, group_name)
	local buf = vim.api.nvim_get_current_buf()
	local seen = { pre_data = "unset", post_data = "unset", pre_buf = nil, post_buf = nil }
	local function load()
		local group = vim.api.nvim_create_augroup(group_name, { clear = true })
		vim.api.nvim_create_autocmd("BufReadPre", {
			group = group,
			callback = function(ev)
				seen.pre_data = ev.data
				seen.pre_buf = ev.buf
			end,
		})
		vim.api.nvim_create_autocmd("BufReadPost", {
			group = group,
			callback = function(ev)
				seen.post_data = ev.data
				seen.post_buf = ev.buf
			end,
		})
		return true
	end
	dispatch.event(
		{ event = "BufReadPost", buf = buf, data = { tag = "x" } },
		{ { event = "BufReadPost", ids = { "p" } } },
		load
	)
	assert(vim.deep_equal(seen.pre_data, { tag = "x" }), "BufReadPre root gets the triggering data")
	assert(seen.post_data == nil, "BufReadPost replay must not get root data")
	assert(seen.pre_buf == buf and seen.post_buf == buf, "buffer is forwarded to both replays")
	pcall(vim.api.nvim_del_augroup_by_name, group_name)
end)

-- Y3-dispatch/D-04: 既存 User augroup と、load 中に新規登録する User augroup を用意して User event を dispatch。
test("oracle8: User event replay preserves pattern/data and excludes preexisting group", function()
	local dispatch = require("yap.internal.dispatch")
	local pre_name = "oracle8_user_pre"
	local new_name = "oracle8_user_new"
	pcall(vim.api.nvim_del_augroup_by_name, pre_name)
	pcall(vim.api.nvim_del_augroup_by_name, new_name)
	local pre = 0
	local seen_match, seen_data
	local pre_group = vim.api.nvim_create_augroup(pre_name, { clear = true })
	vim.api.nvim_create_autocmd("User", {
		group = pre_group,
		pattern = "Oracle8User",
		callback = function()
			pre = pre + 1
		end,
	})
	local function load()
		local group = vim.api.nvim_create_augroup(new_name, { clear = true })
		vim.api.nvim_create_autocmd("User", {
			group = group,
			pattern = "Oracle8User",
			callback = function(ev)
				seen_match = ev.match
				seen_data = ev.data
			end,
		})
		return true
	end
	dispatch.event(
		{ event = "User", match = "Oracle8User", data = { n = 7 }, buf = 0 },
		{ { event = "User", ids = { "u" } } },
		load
	)
	assert(pre == 0, "preexisting User augroup is not replayed")
	assert(seen_match == "Oracle8User", "replay preserves User pattern")
	assert(vim.deep_equal(seen_data, { n = 7 }), "replay preserves User data")
	pcall(vim.api.nvim_del_augroup_by_name, pre_name)
	pcall(vim.api.nvim_del_augroup_by_name, new_name)
end)

-- Y3-dispatch/D-05: load 中に group なしの User autocmd を登録して User event を dispatch。
test("oracle8: event replay skips ungrouped autocmds", function()
	local dispatch = require("yap.internal.dispatch")
	local seen = 0
	local id
	local function load()
		id = vim.api.nvim_create_autocmd("User", {
			pattern = "Oracle8Ungrouped",
			callback = function()
				seen = seen + 1
			end,
		})
		return true
	end
	dispatch.event(
		{ event = "User", match = "Oracle8Ungrouped", data = {}, buf = 0 },
		{ { event = "User", ids = { "u" } } },
		load
	)
	assert(seen == 0, "ungrouped autocmd cannot be distinguished and is not replayed")
	if id then
		pcall(vim.api.nvim_del_autocmd, id)
	end
end)

-- Y3-dispatch/D-06: 既存 FileType augroup を用意し、load 中に新規 FileType augroup を登録して FileType dispatch。
test("oracle8: FileType replay runs preexisting FileType handlers again", function()
	local dispatch = require("yap.internal.dispatch")
	local pre_name = "oracle8_ft_pre"
	local new_name = "oracle8_ft_new"
	pcall(vim.api.nvim_del_augroup_by_name, pre_name)
	pcall(vim.api.nvim_del_augroup_by_name, new_name)
	local pre, new = 1, 0
	local pre_group = vim.api.nvim_create_augroup(pre_name, { clear = true })
	vim.api.nvim_create_autocmd("FileType", {
		group = pre_group,
		pattern = "*",
		callback = function()
			pre = pre + 1
		end,
	})
	local function load()
		local group = vim.api.nvim_create_augroup(new_name, { clear = true })
		vim.api.nvim_create_autocmd("FileType", {
			group = group,
			pattern = "*",
			callback = function()
				new = new + 1
			end,
		})
		return true
	end
	dispatch.ft({ event = "FileType", buf = vim.api.nvim_get_current_buf(), match = "oracle8ft" }, { "p" }, load)
	assert(pre == 2, "FileType is exempt from preexisting-group exclusion")
	assert(new == 1, "fresh FileType handler runs once")
	pcall(vim.api.nvim_del_augroup_by_name, pre_name)
	pcall(vim.api.nvim_del_augroup_by_name, new_name)
end)

-- Y3-dispatch/D-12: 同名の既存 user command がある状態で `install_cmd_stubs`。
test("oracle8: install_cmd_stubs does not replace an existing command", function()
	local dispatch = require("yap.internal.dispatch")
	local name = "Oracle8Existing"
	pcall(vim.api.nvim_del_user_command, name)
	local existing_called, loaded = false, false
	vim.api.nvim_create_user_command(name, function()
		existing_called = true
	end, {})
	dispatch.install_cmd_stubs({ [name] = { "x" } }, {}, function()
		loaded = true
		return true
	end)
	vim.cmd(name)
	assert(existing_called, "existing command remains callable")
	assert(not loaded, "stub loader is not installed over existing command")
	pcall(vim.api.nvim_del_user_command, name)
end)

-- Y3-dispatch/D-14: range/bang/args 付きで command stub を起動し、load 中に実 command を定義。
test("oracle8: command stub replay preserves range, bang and raw args", function()
	local dispatch = require("yap.internal.dispatch")
	local name = "Oracle8Replay"
	pcall(vim.api.nvim_del_user_command, name)
	local orig_buf = vim.api.nvim_get_current_buf()
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_set_current_buf(buf)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "one", "two" })
	local recorded
	dispatch.install_cmd_stubs({ [name] = { "x" } }, {}, function()
		vim.api.nvim_create_user_command(name, function(command)
			recorded = command
		end, { nargs = "*", bang = true, range = true })
		return true
	end)
	vim.cmd("1,2" .. name .. "! hello world")
	assert(recorded ~= nil, "plugin command is replayed after load")
	assert(recorded.range == 2 and recorded.line1 == 1 and recorded.line2 == 2, "range is preserved")
	assert(recorded.bang == true, "bang is preserved")
	assert(recorded.args == "hello world", "raw args are preserved")
	pcall(vim.api.nvim_del_user_command, name)
	pcall(vim.api.nvim_set_current_buf, orig_buf)
	pcall(vim.api.nvim_buf_delete, buf, { force = true })
end)

-- Y3-dispatch/D-16: stub と実 user command が共存する状態で `clear_cmd_stubs`。
test("oracle8: clear_cmd_stubs removes only yap stubs", function()
	local dispatch = require("yap.internal.dispatch")
	local stub, real = "Oracle8StubClear", "Oracle8RealClear"
	pcall(vim.api.nvim_del_user_command, stub)
	pcall(vim.api.nvim_del_user_command, real)
	dispatch.install_cmd_stubs({ [stub] = { "x" } }, {}, function()
		return true
	end)
	vim.api.nvim_create_user_command(real, function() end, {})
	dispatch.clear_cmd_stubs()
	local cmds = vim.api.nvim_get_commands({ builtin = false })
	assert(cmds[stub] == nil, "stub is removed")
	assert(cmds[real] ~= nil, "real user command is preserved")
	pcall(vim.api.nvim_del_user_command, real)
end)

-- Y3-dispatch/D-11: 同一 desc の trigger map、別 desc の map、desc なし map、特殊キー表記違いの trigger map を登録して `dispatch.clear`。
test("oracle8: clear removes only matching trigger maps including special-key notation", function()
	local dispatch = require("yap.internal.dispatch")
	local lhs = { "<F9>", "<F8>", "<F7>", "<C-h>" }
	for _, k in ipairs(lhs) do
		pcall(vim.keymap.del, "n", k)
	end
	vim.keymap.set("n", "<F9>", function() end, { desc = "yap: trigger" })
	vim.keymap.set("n", "<F8>", function() end, { desc = "user map" })
	vim.keymap.set("n", "<F7>", function() end, {})
	vim.keymap.set("n", "<C-h>", function() end, { desc = "yap: trigger" })
	dispatch.clear({
		{ mode = "n", lhs = "<F9>", desc = "yap: trigger" },
		{ mode = "n", lhs = "<F8>", desc = "yap: trigger" },
		{ mode = "n", lhs = "<F7>", desc = "yap: trigger" },
		{ mode = "n", lhs = "<C-H>", desc = "yap: trigger" },
	})
	assert(vim.fn.maparg("<F9>", "n") == "", "trigger map removed")
	assert(vim.fn.maparg("<F8>", "n") ~= "", "different desc survives")
	assert(vim.fn.maparg("<F7>", "n") ~= "", "desc-less map survives nil trigger desc guard")
	assert(vim.fn.maparg("<C-h>", "n") == "", "special key compared by termcoded bytes")
	for _, k in ipairs(lhs) do
		pcall(vim.keymap.del, "n", k)
	end
end)

-- Y4-semver/SEM-03: `1.x`, `1.*`, `1.X`, `1.2.x`
test("oracle8: semver component wildcards are accepted and scoped", function()
	local to_range = require("yap.internal.semver").to_semver_range
	for _, spec in ipairs({ "1.x", "1.*", "1.X" }) do
		local range = to_range(spec)
		assert(range:has(vim.version.parse("1.2.3")), spec .. " must match 1.2.3")
		assert(not range:has(vim.version.parse("2.0.0")), spec .. " must not match 2.0.0")
	end
	local range = to_range("1.2.x")
	assert(range:has(vim.version.parse("1.2.9")), "1.2.x must match 1.2.9")
	assert(not range:has(vim.version.parse("1.3.0")), "1.2.x must not match 1.3.0")
end)

-- Y4-semver/SEM-05: `to_semver_range("1.2.3")`
test("oracle8: semver exact range rejects prerelease candidate", function()
	local range = require("yap.internal.semver").to_semver_range("1.2.3")
	assert(range:has(vim.version.parse("1.2.3")), "exact range must match itself")
	assert(not range:has(vim.version.parse("1.2.4")), "exact range must not match 1.2.4")
	assert(not range:has(vim.version.parse("1.2.3-alpha")), "exact stable range must reject prerelease candidate")
end)

-- Y5-name-url/NAME-01: `[1] = "https://github.com/owner/telescope.nvim.git/"`
test("oracle8: URL末尾の.git/を除去し.nvimは保持する", function()
	local compile = require("yap.spec").compile
	local pack = new_dir("oracle8-01")
	local src = "https://github.com/owner/telescope.nvim.git/"
	local ok, res, extra = pcall(compile, { { src } }, setup_opts(pack))
	assert(ok, tostring(res))
	local errs = (type(res) == "table" and res.errors) or extra
	if type(errs) == "table" then
		assert(#errs == 0, "compile must succeed without errors")
	end
	local reg = res.registry or res
	local plan = reg["telescope.nvim"]
	assert(plan, "registry key must be telescope.nvim")
	assert(plan.src == src, "src must remain the original URL")
	assert(plan.local_plugin == false, "https URL must not be local_plugin")
end)

-- Y5-name-url/NAME-02: `[1] = "git@github.com:owner/plugin.nvim.git"`
test("oracle8: scp形式git@のbasenameをidentityにする", function()
	local compile = require("yap.spec").compile
	local pack = new_dir("oracle8-02")
	local src = "git@github.com:owner/plugin.nvim.git"
	local ok, res, extra = pcall(compile, { { src } }, setup_opts(pack))
	assert(ok, tostring(res))
	local errs = (type(res) == "table" and res.errors) or extra
	if type(errs) == "table" then
		assert(#errs == 0, "compile must succeed without errors")
	end
	local reg = res.registry or res
	local plan = reg["plugin.nvim"]
	assert(plan, "registry key must be plugin.nvim")
	assert(plan.src == src, "scp-style git@ source must be preserved")
	assert(plan.local_plugin == false, "git@ source must not be local_plugin")
end)

-- Y5-name-url/NAME-03: `[1] = "owner/repo.git"`
test("oracle8: bare author/repo.gitをGitHub URLへ展開し.gitを除く", function()
	local compile = require("yap.spec").compile
	local pack = new_dir("oracle8-03")
	local ok, res, extra = pcall(compile, { { "owner/repo.git" } }, setup_opts(pack))
	assert(ok, tostring(res))
	local errs = (type(res) == "table" and res.errors) or extra
	if type(errs) == "table" then
		assert(#errs == 0, "compile must succeed without errors")
	end
	local reg = res.registry or res
	local plan = reg["repo"]
	assert(plan, "registry key must be repo")
	assert(plan.src == "https://github.com/owner/repo.git", "bare source must expand to GitHub URL")
	assert(plan.local_plugin == false, "expanded GitHub URL must not be local_plugin")
end)

-- Y5-name-url/NAME-04: `{ "owner/repo", name = "foo:bar" }`
test("oracle8: 明示nameのコロンは許可される", function()
	local compile = require("yap.spec").compile
	local pack = new_dir("oracle8-04")
	local ok, res, extra = pcall(compile, { { "owner/repo", name = "foo:bar" } }, setup_opts(pack))
	assert(ok, tostring(res))
	local errs = (type(res) == "table" and res.errors) or extra
	if type(errs) == "table" then
		assert(#errs == 0, "colon must be allowed in explicit name")
	end
	local reg = res.registry or res
	local plan = reg["foo:bar"]
	assert(plan, "registry key must be foo:bar")
	assert(plan.src == "https://github.com/owner/repo", "src must expand bare source")
	assert(plan.local_plugin == false, "bare GitHub source must not be local_plugin")
end)

-- Y5-name-url/NAME-05: 明示 `name = "bad name"` と `"bad\tname"`
test("oracle8: 明示nameの空白を拒否する", function()
	local compile = require("yap.spec").compile
	local pack = new_dir("oracle8-05")
	local function compile_error(specs)
		local ok, res, extra = pcall(compile, specs, setup_opts(pack))
		if not ok then
			return tostring(res)
		end
		local errs = (type(res) == "table" and res.errors) or extra
		if type(errs) == "string" then
			return errs
		end
		assert(type(errs) == "table" and #errs > 0, "compile must report an error")
		local parts = {}
		for _, e in ipairs(errs) do
			if type(e) == "string" then
				parts[#parts + 1] = e
			elseif type(e) == "table" then
				parts[#parts + 1] = tostring(e.err or e.message or e.reason or e)
			else
				parts[#parts + 1] = tostring(e)
			end
		end
		return table.concat(parts, "\n")
	end
	for _, bad in ipairs({ "bad name", "bad\tname" }) do
		local text = compile_error({ { "owner/repo", name = bad } })
		assert(text:find("whitespace", 1, true), "whitespace name must be rejected: " .. bad)
	end
end)

-- Y5-name-url/NAME-15: `[1] = "/tmp/yap-local-plugin"`
test("oracle8: 絶対パスをlocal_pluginとして保持する", function()
	local compile = require("yap.spec").compile
	local pack = new_dir("oracle8-15")
	local src = "/tmp/yap-local-plugin"
	local ok, res, extra = pcall(compile, { { src } }, setup_opts(pack))
	assert(ok, tostring(res))
	local errs = (type(res) == "table" and res.errors) or extra
	if type(errs) == "table" then
		assert(#errs == 0, "compile must succeed without errors")
	end
	local reg = res.registry or res
	local plan = reg["yap-local-plugin"]
	assert(plan, "registry key must be yap-local-plugin")
	assert(plan.src == src, "absolute path must be preserved")
	assert(plan.local_plugin == true, "absolute path must be local_plugin")
end)

-- Y5-name-urlA/NAME-34: `{ dir = "" }` と `{ dir = "/" }`
test("oracle8: empty dir and root-only dir cannot produce identity", function()
	local function rejected(specs)
		local ok, res = pcall(yap.compile, specs)
		if not ok then
			return true
		end
		if type(res) ~= "table" then
			return false
		end
		local d = res.diagnostics
		return type(d) == "table" and next(d) ~= nil
	end
	assert(rejected({ { dir = "" } }), "empty dir must not produce a valid identity")
	assert(rejected({ { dir = "/" } }), "root slash dir must not produce a valid identity")
end)

-- Y5-name-urlA/NAME-32: 明示 `name = 123` と `name = false`
test("oracle8: non-string explicit names are rejected", function()
	local function rejected(specs)
		local ok, res = pcall(yap.compile, specs)
		if not ok then
			return true
		end
		if type(res) ~= "table" then
			return false
		end
		local d = res.diagnostics
		return type(d) == "table" and next(d) ~= nil
	end
	assert(rejected({ { "owner/repo", name = 123 } }), "numeric explicit name must be rejected")
	assert(rejected({ { "owner/repo", name = false } }), "boolean false explicit name must be rejected")
end)

-- Y6-installer-lock/INST-01: 存在しないlockfileパスを `yap.lock.read` に渡す
test("oracle8: lock.read missing file returns empty lock", function()
	local lock = require("yap.lock")
	local dir = new_dir("o8-lock-missing")
	local got = lock.read(vim.fs.joinpath(dir, "none.json"))
	assert(got.version == 1, "missing lockfile must normalize version to 1")
	assert(type(got.plugins) == "table" and next(got.plugins) == nil, "missing lockfile must have empty plugins")
end)

-- Y6-installer-lock/INST-03: 破損JSON `{ not json` をlockfileとして `read`
test("oracle8: lock.read rejects corrupt JSON", function()
	local lock = require("yap.lock")
	local dir = new_dir("o8-lock-corrupt")
	local path = vim.fs.joinpath(dir, "bad.json")
	write(path, "{ not json")
	local ok, err = pcall(lock.read, path)
	assert(not ok, "corrupt lockfile must raise")
	assert(tostring(err):find("invalid lockfile", 1, true), "error must identify invalid lockfile")
end)

-- Y6-installer-lock/INST-05: 4096バイトを超えるlockfileを `read`
test("oracle8: lock.read reads lockfile larger than first chunk", function()
	local lock = require("yap.lock")
	local dir = new_dir("o8-lock-large")
	local path = vim.fs.joinpath(dir, "large.json")
	local plugins = {}
	for i = 1, 300 do
		plugins["p" .. i] = { src = string.rep("x", 32), rev = ("%040d"):format(i) }
	end
	local raw = vim.json.encode({ version = 1, plugins = plugins })
	assert(#raw > 4096, "fixture must exceed first read chunk")
	write(path, raw)
	local got = lock.read(path)
	local count = 0
	for _ in pairs(got.plugins) do
		count = count + 1
	end
	assert(count == 300, "all 300 plugin entries must be read")
	assert(got.plugins.p300.src == string.rep("x", 32), "last entry must be intact")
end)

-- Y6-installer-lock/INST-07: 正常lockを書いた後、エンコード不能な値を含むlockを `write`
test("oracle8: lock.write failure preserves previous lockfile", function()
	local lock = require("yap.lock")
	local dir = new_dir("o8-lock-atomic")
	local path = vim.fs.joinpath(dir, "yap.lock")
	lock.write(path, { version = 1, plugins = { keep = { rev = "old" } } })
	local ok = pcall(lock.write, path, { version = 1, plugins = {}, bad = function() end })
	assert(not ok, "unserializable lock must fail")
	local got = lock.read(path)
	assert(got.plugins.keep.rev == "old", "previous lockfile must remain intact after failed write")
end)

-- Y6-installer-lock/INST-15: `pin = true` のentryで `sync`
test("oracle8: sync records pin flag in lockfile", function()
	local installer = require("yap.installer")
	local lock = require("yap.lock")
	local pack = new_dir("o8-sync-pin")
	local opts = setup_opts(pack)
	opts.lock_path = vim.fs.joinpath(pack, "yap.lock.json")
	local repo = make_repo("o8-sync-pin-repo", { { tag = "v1.0.0", value = "one" } })
	local e = { id = "demo", src = repo, pack_kind = "start", pin = true }
	local c = { registry = { demo = e } }
	installer.sync(c, opts)
	local got = lock.read(opts.lock_path)
	assert(got.plugins.demo and got.plugins.demo.pin == true, "pin flag must be persisted")
end)

-- Y6-installer-lock/INST-12: `enabled_ok.demo = false` のcompiledで `sync`
test("oracle8: sync skips disabled plugin", function()
	local installer = require("yap.installer")
	local lock = require("yap.lock")
	local pack = new_dir("o8-sync-disabled")
	local opts = setup_opts(pack)
	opts.lock_path = vim.fs.joinpath(pack, "yap.lock.json")
	local repo = make_repo("o8-sync-disabled-repo", { { tag = "v1.0.0", value = "one" } })
	local e = { id = "demo", src = repo, pack_kind = "start" }
	local c = { registry = { demo = e }, enabled_ok = { demo = false } }
	installer.sync(c, opts)
	assert(not vim.uv.fs_stat(vim.fs.joinpath(pack, "start", "demo")), "disabled plugin must not be installed")
	local got = lock.read(opts.lock_path)
	assert(got.plugins.demo == nil, "disabled plugin must not be locked")
end)

-- Y6-installer-lock/INST-24: 導入済みpluginがcompiledに存在する状態で `clean`
test("oracle8: clean preserves active installed plugin", function()
	local installer = require("yap.installer")
	local lock = require("yap.lock")
	local pack = new_dir("o8-clean-preserve")
	local opts = setup_opts(pack)
	opts.lock_path = vim.fs.joinpath(pack, "yap.lock.json")
	local repo = make_repo("o8-clean-preserve-repo", { { tag = "v1.0.0", value = "one" } })
	local e = { id = "demo", src = repo, pack_kind = "start" }
	local c = { registry = { demo = e } }
	installer.sync(c, opts)
	installer.clean(c, opts)
	assert(vim.uv.fs_stat(vim.fs.joinpath(pack, "start", "demo")), "active plugin must not be cleaned")
	local got = lock.read(opts.lock_path)
	assert(got.plugins.demo ~= nil, "active plugin lock entry must remain")
end)

-- Y6-installer-lock/INST-25: 未導入pluginを含むcompiledで `status` を呼ぶ
test("oracle8: status does not install or write lock", function()
	local installer = require("yap.installer")
	local lock = require("yap.lock")
	local pack = new_dir("o8-status-readonly")
	local opts = setup_opts(pack)
	opts.lock_path = vim.fs.joinpath(pack, "yap.lock.json")
	local repo = make_repo("o8-status-readonly-repo", { { tag = "v1.0.0", value = "one" } })
	local e = { id = "demo", src = repo, pack_kind = "start" }
	local c = { registry = { demo = e } }
	installer.status(c, opts)
	assert(not vim.uv.fs_stat(vim.fs.joinpath(pack, "start", "demo")), "status must not install missing plugin")
	local got = lock.read(opts.lock_path)
	assert(got.plugins.demo == nil, "status must not write lock entry")
end)

-- Y6-installer-lockA/INST-33: 導入済み plugin の lock.rev を HEAD と異なる値に改変して `sync`
test("oracle8: sync repairs stale lock rev from HEAD", function()
	local installer = require("yap.installer")
	local lock = require("yap.lock")
	local repo = make_repo("sync-rev", { { tag = "v1.0.0", value = "one" } })
	local entry = { id = "demo", src = repo, pack_kind = "start", eager = true }
	local compiled = {
		registry = { demo = entry },
		routes = { events = {}, fts = {}, cmds = {}, keys = {} },
		diagnostics = {},
		enabled_ok = {},
		cond_ok = {},
	}
	local opts = setup_opts(new_dir("sync-rev-pack"), {})
	opts.lock_path = vim.fs.joinpath(opts.pack_dir, "lock.json")
	opts.confirm = false
	installer.sync(compiled, opts)
	local inst = vim.fs.joinpath(opts.pack_dir, "start", "demo")
	local head = (sh({ "git", "rev-parse", "HEAD" }, inst):gsub("%s+$", ""))
	local l = lock.read(opts.lock_path)
	assert(l.plugins.demo, "lock entry must exist")
	l.plugins.demo.rev = string.rep("0", 40)
	lock.write(opts.lock_path, l)
	installer.sync(compiled, opts)
	l = lock.read(opts.lock_path)
	assert(l.plugins.demo.rev == head, "sync must repair rev to actual HEAD")
end)

-- Y7-self/SELF-04: origin 付き git リポジトリだが `lua/yap/init.lua` が存在しないディレクトリで `self.detect`
test("oracle8: detect rejects checkout missing lua/yap/init.lua", function()
	local up = new_dir("o8-self04-up")
	sh({ "git", "init", "-q", "-b", "main" }, up)
	local dir = new_dir("o8-self04-dir")
	sh({ "git", "init", "-q", "-b", "main" }, dir)
	sh({ "git", "remote", "add", "origin", up }, dir)
	local selfmod = require("yap.internal.self")
	assert(selfmod.detect({ self_dir = dir }) == nil, "missing lua/yap/init.lua must not be detected")
end)

-- Y7-self/SELF-14: upstream が進んだが未 fetch の clone に対して `self.check(dir, { offline = true })`
test("oracle8: check with offline skips without fetching", function()
	local function make_clone(label)
		local up = new_dir(label .. "-up")
		sh({ "git", "init", "-q", "-b", "main" }, up)
		sh({ "git", "config", "user.email", "yap@example.invalid" }, up)
		sh({ "git", "config", "user.name", "yap tests" }, up)
		write(vim.fs.joinpath(up, "lua/yap/init.lua"), "return {}\n")
		sh({ "git", "add", "-A" }, up)
		sh({ "git", "commit", "-qm", "one" }, up)
		local holder = new_dir(label .. "-clone")
		local clone = vim.fs.joinpath(holder, "repo")
		sh({ "git", "clone", "-q", up, clone })
		return up, clone
	end
	local upstream, clone = make_clone("o8-self14")
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return { two = true }\n")
	sh({ "git", "commit", "-qam", "two" }, upstream)
	local selfmod = require("yap.internal.self")
	assert(selfmod.state(clone).state == "up-to-date", "precondition: stale origin ref is up-to-date")
	local res = selfmod.check(clone, { offline = true })
	assert(res.state == "skipped-offline", "offline check must skip, got " .. tostring(res.state))
	assert(selfmod.state(clone).state == "up-to-date", "offline check must not fetch origin")
end)

-- Y7-self/SELF-15: local commit を持つ ahead な clone で `self.check(dir)`
test("oracle8: check skips ahead checkout", function()
	local function make_clone(label)
		local up = new_dir(label .. "-up")
		sh({ "git", "init", "-q", "-b", "main" }, up)
		sh({ "git", "config", "user.email", "yap@example.invalid" }, up)
		sh({ "git", "config", "user.name", "yap tests" }, up)
		write(vim.fs.joinpath(up, "lua/yap/init.lua"), "return {}\n")
		sh({ "git", "add", "-A" }, up)
		sh({ "git", "commit", "-qm", "one" }, up)
		local holder = new_dir(label .. "-clone")
		local clone = vim.fs.joinpath(holder, "repo")
		sh({ "git", "clone", "-q", up, clone })
		sh({ "git", "config", "user.email", "yap@example.invalid" }, clone)
		sh({ "git", "config", "user.name", "yap tests" }, clone)
		return up, clone
	end
	local _, clone = make_clone("o8-self15")
	write(vim.fs.joinpath(clone, "local.lua"), "return true\n")
	sh({ "git", "add", "-A" }, clone)
	sh({ "git", "commit", "-qm", "local" }, clone)
	local res = require("yap.internal.self").check(clone)
	assert(res.state == "skipped-ahead", "ahead checkout must be skipped, got " .. tostring(res.state))
end)

-- Y7-selfA/SELF-20: origin を持たない git リポジトリに `lua/yap/init.lua` をコミットし、`self.detect({self_dir=repo, self_src="file:///inj
test("oracle8: detect honors injected self_src without origin", function()
	local selfmod = require("yap.internal.self")
	local repo = new_dir("oracle8-detect-src-no-origin")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(vim.fs.joinpath(repo, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "one" }, repo)

	local target = selfmod.detect({ self_dir = repo, self_src = "file:///injected/yap" })
	assert(target ~= nil, "injected self_src should make a checkout target")
	assert(target.id == "yap" and target.self == true, "self target identity must be yap/self=true")
	assert(target.dir == repo, "target.dir mismatch: " .. tostring(target.dir))
	assert(target.src == "file:///injected/yap", "injected src must be preserved")
end)

-- Y7-selfA/SELF-26: コミット済みファイルを変更して `git add` した clean でないリポジトリで `self.state(repo)`
test("oracle8: state reports staged changes as dirty", function()
	local selfmod = require("yap.internal.self")
	local repo = new_dir("oracle8-state-staged")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(vim.fs.joinpath(repo, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "one" }, repo)
	write(vim.fs.joinpath(repo, "lua/yap/init.lua"), "return { staged = true }\n")
	sh({ "git", "add", "lua/yap/init.lua" }, repo)

	local st = selfmod.state(repo)
	assert(st.state == "dirty", "staged modification must be dirty, got " .. tostring(st.state))
end)

-- Y7-selfA/SELF-27: feature ブランチに切り替えたうえで追跡ファイルを未ステージ変更したリポジトリで `self.state`
test("oracle8: dirty state takes precedence over off-branch", function()
	local selfmod = require("yap.internal.self")
	local repo = new_dir("oracle8-dirty-over-offbranch")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(vim.fs.joinpath(repo, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "one" }, repo)
	sh({ "git", "checkout", "-qb", "feature" }, repo)
	write(vim.fs.joinpath(repo, "lua/yap/init.lua"), "return { dirty = true }\n")

	local st = selfmod.state(repo)
	assert(st.state == "dirty", "dirty must win over off-branch, got " .. tostring(st.state))
end)

-- Y7-selfA/SELF-29: コミットを1つも持たない `git init` 直後のリポジトリで `self.state(repo)`
test("oracle8: state reports error for unborn HEAD", function()
	local selfmod = require("yap.internal.self")
	local repo = new_dir("oracle8-state-unborn")
	sh({ "git", "init", "-q", "-b", "main" }, repo)

	local st = selfmod.state(repo)
	assert(st.state == "error", "unborn HEAD must be error, got " .. tostring(st.state))
	assert(st.error ~= nil, "error state must carry an error reason")
end)

-- Y7-selfB/SELF-33: 未追跡ファイルで dirty な clone に `self.check`
test("oracle8: self.check skips dirty checkout", function()
	local selfmod = require("yap.internal.self")
	local upstream = new_dir("self-check-dirty-upstream")
	local function git(args, cwd)
		local cmd = { "git" }
		vim.list_extend(cmd, args)
		return (sh(cmd, cwd):gsub("%s+$", ""))
	end
	git({ "init", "-q", "-b", "main" }, upstream)
	git({ "config", "user.email", "yap@example.invalid" }, upstream)
	git({ "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	git({ "add", "-A" }, upstream)
	git({ "commit", "-qm", "one" }, upstream)
	local parent = new_dir("self-check-dirty-clone-parent")
	local clone = vim.fs.joinpath(parent, "clone")
	git({ "clone", "-q", upstream, clone }, TMP)
	write(vim.fs.joinpath(clone, "dirty.txt"), "dirty\n")
	local res = selfmod.check(clone)
	assert(res.state == "skipped-dirty", "dirty must be skipped: " .. tostring(res.state))
end)

-- Y7-selfB/SELF-37: clone に local commit があり、upstream も別 commit に進んだ未 fetch 状態で `self.check`
test("oracle8: self.check detects unfetched divergence after fetch", function()
	local selfmod = require("yap.internal.self")
	local upstream = new_dir("self-unfetched-diverge-upstream")
	local function git(args, cwd)
		local cmd = { "git" }
		vim.list_extend(cmd, args)
		return (sh(cmd, cwd):gsub("%s+$", ""))
	end
	git({ "init", "-q", "-b", "main" }, upstream)
	git({ "config", "user.email", "yap@example.invalid" }, upstream)
	git({ "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	git({ "add", "-A" }, upstream)
	git({ "commit", "-qm", "one" }, upstream)
	local parent = new_dir("self-unfetched-diverge-clone-parent")
	local clone = vim.fs.joinpath(parent, "clone")
	git({ "clone", "-q", upstream, clone }, TMP)
	git({ "config", "user.email", "yap@example.invalid" }, clone)
	git({ "config", "user.name", "yap tests" }, clone)
	write(vim.fs.joinpath(clone, "local-note.lua"), "local\n")
	git({ "add", "-A" }, clone)
	git({ "commit", "-qm", "local" }, clone)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return { upstream = true }\n")
	git({ "commit", "-qam", "upstream" }, upstream)
	local res = selfmod.check(clone)
	assert(res.state == "skipped-diverged", "unfetched divergence must skip: " .. tostring(res.state))
end)

-- Y7-selfB/SELF-39: default branch が `trunk` の clone で upstream trunk が進み `self.check`
test("oracle8: self.check reports update-available for custom trunk branch", function()
	local selfmod = require("yap.internal.self")
	local upstream = new_dir("self-check-trunk-upstream")
	local function git(args, cwd)
		local cmd = { "git" }
		vim.list_extend(cmd, args)
		return (sh(cmd, cwd):gsub("%s+$", ""))
	end
	git({ "init", "-q", "-b", "trunk" }, upstream)
	git({ "config", "user.email", "yap@example.invalid" }, upstream)
	git({ "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	git({ "add", "-A" }, upstream)
	git({ "commit", "-qm", "one" }, upstream)
	local parent = new_dir("self-check-trunk-clone-parent")
	local clone = vim.fs.joinpath(parent, "clone")
	git({ "clone", "-q", upstream, clone }, TMP)
	local old = git({ "rev-parse", "HEAD" }, clone)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return { v = 2 }\n")
	git({ "commit", "-qam", "two" }, upstream)
	local new = git({ "rev-parse", "HEAD" }, upstream)
	local res = selfmod.check(clone)
	assert(res.state == "update-available", "expected update-available: " .. tostring(res.state))
	assert(res.branch == "trunk", "branch must be trunk: " .. tostring(res.branch))
	assert(res.old == old, "old rev mismatch")
	assert(res.new == new, "new rev mismatch")
end)

-- Y8-commands/CMP-02: `M.complete("", "Yap ")`
test("oracle8: complete returns all subcommands after Yap space", function()
	local commands = require("yap.commands")
	local got = commands.complete("", "Yap ")
	table.sort(got)
	assert(
		vim.deep_equal(got, { "clean", "reload", "status", "sync", "update" }),
		"all documented :Yap subcommands must be offered"
	)
end)

-- Y8-commands/CMP-08: `M.complete("", "Yap status ")`
test("oracle8: complete offers nothing after status", function()
	local commands = require("yap.commands")
	local got = commands.complete("", "Yap status ")
	assert(vim.deep_equal(got, {}), "status takes no completion arguments")
end)

-- Y8-commands/DSP-01: `M.dispatch(api, { fargs = {}, bang = false })`
test("oracle8: dispatch without subcommand warns with allowed commands", function()
	local commands = require("yap.commands")
	local orig = vim.notify
	local calls = {}
	vim.notify = function(msg, level)
		calls[#calls + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(commands.dispatch, {}, { fargs = {}, bang = false })
	vim.notify = orig
	assert(ok, "dispatch must not throw: " .. tostring(err))
	assert(#calls == 1, "exactly one warning expected")
	assert(calls[1].level == vim.log.levels.WARN, "missing subcommand must warn")
	for _, sub in ipairs({ "status", "sync", "update", "clean", "reload" }) do
		assert(calls[1].msg:find(sub, 1, true), "warning must mention " .. sub)
	end
end)

-- Y8-commands/DSP-06: `sync` の report に failed あり
test("oracle8: dispatch sync warns on failed report entries", function()
	local commands = require("yap.commands")
	local api = {
		sync = function()
			return { failed = { { id = "bad", err = "network down" } } }
		end,
	}
	local orig = vim.notify
	local calls = {}
	vim.notify = function(msg, level)
		calls[#calls + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(commands.dispatch, api, { fargs = { "sync" }, bang = false })
	vim.notify = orig
	assert(ok, "dispatch must not throw: " .. tostring(err))
	assert(#calls == 1, "exactly one sync notification expected")
	assert(calls[1].level == vim.log.levels.WARN, "failed sync report must warn")
	assert(calls[1].msg:find("failed bad: network down", 1, true), "failure details must be shown")
end)

-- Y8-commandsA/DSP-15: `M.dispatch(api, { fargs = { "update", "alpha", "beta" }, bang = false })`
test("oracle8: dispatch update with names and no bang confirms without force", function()
	local M = require("yap.commands")
	local captured
	local api = {
		update = function(names, opts)
			captured = { names = names, opts = opts }
			return {}
		end,
	}
	local orig = vim.notify
	local notes = {}
	vim.notify = function(msg, level)
		notes[#notes + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(function()
		M.dispatch(api, { fargs = { "update", "alpha", "beta" }, bang = false })
		assert(captured ~= nil, "api.update must be called")
		assert(vim.deep_equal(captured.names, { "alpha", "beta" }), "all names must be forwarded")
		assert(captured.opts ~= nil, "opts must be passed")
		assert(captured.opts.confirm == true, "no bang must keep confirmation")
		assert(captured.opts.force == false, "no bang must not force")
	end)
	vim.notify = orig
	if not ok then
		error(err, 0)
	end
end)

-- Y8-commandsA/DSP-16: `sync` サブコマンド、APIが空report `{}` を返す
test("oracle8: dispatch sync with empty report notifies nothing to do", function()
	local M = require("yap.commands")
	local api = {
		sync = function(opts)
			assert(opts ~= nil and opts.confirm == true, "sync must request confirmation")
			return {}
		end,
	}
	local orig = vim.notify
	local notes = {}
	vim.notify = function(msg, level)
		notes[#notes + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(function()
		M.dispatch(api, { fargs = { "sync" }, bang = false })
		assert(#notes == 1, "empty sync report must notify once")
		assert(notes[1].msg == "yap: nothing to do", "empty report must say nothing to do")
		assert(notes[1].level == vim.log.levels.INFO, "empty sync report is informational")
	end)
	vim.notify = orig
	if not ok then
		error(err, 0)
	end
end)

-- Y8-commandsA/DSP-21: `status` サブコマンド、plugins/stale空、summary全0
test("oracle8: dispatch status with empty report prints zero summary", function()
	local M = require("yap.commands")
	local api = {
		status = function()
			return {
				plugins = {},
				stale = {},
				summary = { total = 0, installed = 0, missing = 0, mismatch = 0, stale = 0 },
			}
		end,
	}
	local orig = vim.notify
	local notes = {}
	vim.notify = function(msg, level)
		notes[#notes + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(function()
		M.dispatch(api, { fargs = { "status" }, bang = false })
		assert(#notes == 1, "status must notify once")
		assert(
			notes[1].msg == "yap status\ntotal 0, installed 0, missing 0, mismatch 0, stale 0",
			"empty status must still print the zero summary"
		)
		assert(notes[1].level == vim.log.levels.INFO, "status is informational")
	end)
	vim.notify = orig
	if not ok then
		error(err, 0)
	end
end)

-- Y8-commandsA/REG-04: `require("yap.extras").setup()`
test("oracle8: extras.setup registers Yap command", function()
	pcall(vim.api.nvim_del_user_command, "Yap")
	local ok, err = pcall(function()
		require("yap.extras").setup()
		assert(vim.fn.exists(":Yap") ~= 0, "extras.setup must create :Yap")
	end)
	pcall(vim.api.nvim_del_user_command, "Yap")
	if not ok then
		error(err, 0)
	end
end)

-- Y8-commandsA/REG-05: `M.register(api)` 後に `:Yap! update alpha beta` を実行
test("oracle8: registered Yap command forwards bang and multiple names", function()
	local M = require("yap.commands")
	pcall(vim.api.nvim_del_user_command, "Yap")
	local captured
	local api = {
		update = function(names, opts)
			captured = { names = names, opts = opts }
			return { unchanged = { "alpha", "beta" } }
		end,
	}
	local orig = vim.notify
	local notes = {}
	vim.notify = function(msg, level)
		notes[#notes + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(function()
		M.register(api)
		vim.cmd("Yap! update alpha beta")
		assert(captured ~= nil, "command must dispatch update")
		assert(vim.deep_equal(captured.names, { "alpha", "beta" }), "all names after update must be forwarded")
		assert(captured.opts ~= nil, "opts must be passed")
		assert(captured.opts.confirm == false, "bang must disable confirmation")
		assert(captured.opts.force == true, "bang must set force")
	end)
	pcall(vim.api.nvim_del_user_command, "Yap")
	vim.notify = orig
	if not ok then
		error(err, 0)
	end
end)

-- Y8-commandsA/REG-06: `M.register({})` 後に `vim.fn.getcompletion("Yap st", "cmdline")`
test("oracle8: registered command completion delegates to M.complete", function()
	pcall(vim.api.nvim_del_user_command, "Yap")
	local ok, err = pcall(function()
		require("yap.commands").register({})
		local got = vim.fn.getcompletion("Yap st", "cmdline")
		assert(vim.deep_equal(got, { "status" }), "getcompletion must delegate to M.complete and return status")
	end)
	pcall(vim.api.nvim_del_user_command, "Yap")
	if not ok then
		error(err, 0)
	end
end)

-- Y8-commands/DSP-04: `status` サブコマンドで API が error
test("oracle8: dispatch status reports API errors", function()
	local commands = require("yap.commands")
	local api = {
		status = function()
			error("boom")
		end,
	}
	local orig = vim.notify
	local calls = {}
	vim.notify = function(msg, level)
		calls[#calls + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(commands.dispatch, api, { fargs = { "status" }, bang = false })
	vim.notify = orig
	assert(ok, "dispatch must catch API errors: " .. tostring(err))
	assert(#calls == 1, "exactly one error notification expected")
	assert(calls[1].level == vim.log.levels.ERROR, "API error must notify at ERROR")
	assert(calls[1].msg:find("boom", 1, true), "error notification must include the failure")
end)
---------------------------------------------------------------------------
-- Oracle wave 8: manually corrected cases (ds4 expectation/code errors fixed
-- against spec; see REPORT8-yap.md)
---------------------------------------------------------------------------

test("oracle8: trigger routes normalize (alias, map form, cmd/ft/module/keys)", function()
	local c = yap.compile({
		{ "a/ev.nvim", event = "BufRead" },
		{ "a/map.nvim", event = { event = "BufRead", pattern = "*.lua" } },
		{ "a/vl.nvim", event = "VeryLazy" },
		{ "a/cmd.nvim", cmd = { "Foo", "Bar" } },
		{ "a/ft.nvim", ft = { "lua", "python" } },
		{ "a/mod.nvim", module = "my.mod" },
		{ "a/keys.nvim", keys = "<leader>x" },
		{ "a/fn.nvim", keys = { { lhs = "<leader>r", rhs = function() end } } },
		{ "a/off.nvim", keys = { { lhs = "<leader>d", rhs = false } } },
		{ "a/lz.nvim", lazy = true },
		{ "a/eg.nvim", lazy = false, event = "BufRead" },
		{ "a/plain.nvim" },
	})
	assert(c.registry["ev.nvim"].pack_kind == "opt", "event trigger is opt")
	assert(not c.routes.events.BufRead, "BufRead alias must not remain")
	local vs = c.routes.events.BufReadPost
	assert(vs and #vs == 2, "patternless and patterned BufReadPost variants")
	assert(vim.tbl_contains(c.routes.events.VeryLazy[1].ids, "vl.nvim"), "VeryLazy routed as-is")
	assert(vim.tbl_contains(c.routes.cmds.Foo, "cmd.nvim") and vim.tbl_contains(c.routes.cmds.Bar, "cmd.nvim"))
	assert(vim.tbl_contains(c.routes.fts.lua, "ft.nvim") and vim.tbl_contains(c.routes.fts.python, "ft.nvim"))
	assert(vim.tbl_contains(c.routes.modules["my.mod"], "mod.nvim"), "module route")
	assert(c.routes.keys["<leader>x"][1].mode == "n", "string keys default to normal mode")
	assert(type(c.routes.keys["<leader>r"][1].rhs) == "function", "function rhs preserved")
	assert(not c.routes.keys["<leader>d"], "rhs=false creates no key route")
	assert(c.registry["off.nvim"].pack_kind == "opt", "rhs=false plugin stays opt")
	assert(c.registry["lz.nvim"].pack_kind == "opt", "lazy=true without trigger is opt")
	assert(c.registry["eg.nvim"].pack_kind == "start", "lazy=false overrides trigger")
	assert(c.registry["plain.nvim"].pack_kind == "start", "no trigger defaults to start")
end)

test("oracle8: duplicate trigger declarations dedup route ids", function()
	local c = yap.compile({
		{ "a/b", event = { "BufRead", "BufRead" }, ft = { "lua", "lua" }, cmd = { "Foo", "Foo" } },
	})
	assert(#c.routes.events.BufReadPost[1].ids == 1, "event id appears once")
	assert(#c.routes.fts.lua == 1, "ft id appears once")
	assert(#c.routes.cmds.Foo == 1, "cmd id appears once")
end)

test("oracle8: silent=true suppresses compile diagnostics without eating dedup slots", function()
	local quiet = yap.compile({ { "acme/quiet.nvim", after = { "ghost.nvim" }, silent = true } })
	assert(#quiet.diagnostics == 0, "silent suppresses per-plugin warnings per README")
	local loud = yap.compile({ { "acme/loud.nvim", after = { "ghost.nvim" } } })
	assert(#loud.diagnostics == 1, "non-silent still warns")
	local both = yap.compile({
		{ "acme/a.nvim", import = "x", silent = true },
		{ "acme/b.nvim", import = "y" },
	})
	local imports = 0
	for _, d in ipairs(both.diagnostics) do
		if d.detail and d.detail:find("import", 1, true) then
			imports = imports + 1
		end
	end
	assert(imports == 1, "silent spec must not consume the dedup slot for a later spec")
end)

test("oracle8: semver hyphen range upper bound is exclusive (lazy parity)", function()
	local range = require("yap.internal.semver").to_semver_range("1.2.3 - 2.3.4")
	assert(range:has(vim.version.parse("1.5.0")), "middle included")
	assert(not range:has(vim.version.parse("2.3.4")), "full upper bound excluded")
	local partial = require("yap.internal.semver").to_semver_range("1.2.3 - 2.3")
	assert(partial:has(vim.version.parse("2.3.9")), "partial upper expands to <2.4.0")
	assert(not partial:has(vim.version.parse("2.4.0")), "partial upper ceiling excluded")
	local ok, err = pcall(yap.compile, { { "acme/demo", version = "abc123" } })
	assert(not ok and tostring(err):find("semver range", 1, true), "invalid range fails compile: " .. tostring(err))
end)

test("oracle8: identity derives from [1] while dir/url override the source", function()
	local c = yap.compile({ { "owner/repo", url = "https://example.com/custom.git" } })
	assert(
		c.registry.repo and c.registry.repo.src == "https://example.com/custom.git",
		"url wins for src, [1] for identity"
	)
	local d = yap.compile({ { "owner/repo", dir = "/tmp/dir-wins", url = "https://example.com/url-wins" } })
	assert(
		d.registry.repo and d.registry.repo.src == "/tmp/dir-wins" and d.registry.repo.local_plugin,
		"dir wins for src"
	)
	local ok = pcall(yap.compile, { { name = "x" } })
	assert(not ok, "spec without any source is rejected")
end)

test("oracle8: lock.read empty file, directory, and write newline/no-temp", function()
	local lock = require("yap.lock")
	local dir = new_dir("o8-lock-manual")
	local empty = vim.fs.joinpath(dir, "empty.json")
	local fd = assert(io.open(empty, "w"))
	fd:close()
	assert(lock.read(empty).version == 1, "truly empty lockfile is empty lock")
	local ok, err = pcall(lock.read, dir)
	assert(
		not ok and tostring(err):find("could not read lockfile", 1, true),
		"directory is not an empty lock: " .. tostring(err)
	)
	local path = vim.fs.joinpath(dir, "nested", "yap.lock")
	lock.write(path, { version = 1, plugins = { a = { src = "s", rev = "r" } } })
	local raw_fd = assert(io.open(path, "r"))
	local raw = raw_fd:read("*a")
	raw_fd:close()
	assert(raw:sub(-1) == "\n", "lockfile ends with newline")
	assert(#vim.fn.glob(path .. ".tmp-*", false, true) == 0, "no temp left behind")
end)

test("oracle8: self.detect rejects empty injected self_src", function()
	local repo = new_dir("o8-empty-self-src")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(vim.fs.joinpath(repo, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "one" }, repo)
	assert(
		require("yap.internal.self").detect({ self_dir = repo, self_src = "" }) == nil,
		"empty self_src is not a source"
	)
end)

test("oracle8: command stub completion loads plugin and delegates", function()
	local dispatch = require("yap.internal.dispatch")
	local name = "Oracle8Complete"
	pcall(vim.api.nvim_del_user_command, name)
	local loaded = false
	dispatch.install_cmd_stubs({ [name] = { "x" } }, {}, function()
		loaded = true
		vim.api.nvim_create_user_command(name, function() end, {
			nargs = "*",
			complete = function()
				return { "alpha", "beta" }
			end,
		})
		return true
	end)
	local res = vim.fn.getcompletion(name .. " ", "cmdline")
	assert(loaded, "completion loads the plugin")
	assert(vim.tbl_contains(res, "alpha"), "delegated candidates returned")
	pcall(vim.api.nvim_del_user_command, name)
end)

test("oracle8: event trigger loads dependency first and only once", function()
	local pack = new_dir("o8-evdep-pack")
	local dep = make_local_plugin("o8-evdep-dep", "dep,")
	local main = make_local_plugin("o8-evdep-main", "main,")
	local dep_name = vim.fn.fnamemodify(dep, ":t")
	local specs = {
		{ dir = dep },
		{ dir = main, event = "User Oracle8EvDep", dependencies = { dep_name } },
	}
	local pre = ("require('yap').setup(%s, %s)"):format(vim.inspect(specs), vim.inspect(setup_opts(pack)))
	local body = [[
		vim.api.nvim_exec_autocmds("User", { pattern = "Oracle8EvDep" })
		assert(vim.g.order == "dep,main,", "dependency sourced before dependent: " .. tostring(vim.g.order))
		vim.api.nvim_exec_autocmds("User", { pattern = "Oracle8EvDep" })
		assert(vim.g.order == "dep,main,", "second event does not reload")
	]]
	run_child("oracle8-evdep", pre, body)
end)

test("oracle8: command stubs appear on CmdlineEnter and completion loads", function()
	local pack = new_dir("o8-cmdcomp-pack")
	local plugin = new_dir("o8-cmdcomp-plugin")
	write(
		plugin .. "/plugin/cmd.lua",
		"vim.g.oracle8_cmd_loaded = true\n"
			.. "vim.api.nvim_create_user_command('Oracle8Cmd', function() end, { nargs = '*', complete = function() return { 'alpha' } end })\n"
	)
	local specs = { { dir = plugin, cmd = "Oracle8Cmd" } }
	local pre = ("require('yap').setup(%s, %s)"):format(vim.inspect(specs), vim.inspect(setup_opts(pack)))
	local body = [[
		assert(vim.fn.exists(":Oracle8Cmd") == 0, "no stub before CmdlineEnter")
		vim.api.nvim_exec_autocmds("CmdlineEnter", { pattern = ":" })
		assert(vim.fn.exists(":Oracle8Cmd") == 2, "stub registered on CmdlineEnter")
		local res = vim.fn.getcompletion("Oracle8Cmd ", "cmdline")
		assert(vim.g.oracle8_cmd_loaded == true, "completion loads plugin")
		assert(vim.tbl_contains(res, "alpha"), "completion delegates")
	]]
	run_child("oracle8-cmdcomp", pre, body)
end)

test("oracle8: failing config is warn-only and runs once", function()
	local pack = new_dir("o8-cfgerr-pack")
	local plugin = make_local_plugin("o8-cfgerr", "x")
	local specs = {
		{
			dir = plugin,
			event = "User Oracle8CfgFail",
			config = function()
				_G.oracle8_cfg_count = (_G.oracle8_cfg_count or 0) + 1
				error("oracle8 config boom")
			end,
		},
	}
	-- config closure cannot cross into the child via inspect; declare it there.
	local pre = ([[
		_G.oracle8_cfg_count = 0
		require("yap").setup({
			{ dir = %s, event = "User Oracle8CfgFail", config = function()
				_G.oracle8_cfg_count = _G.oracle8_cfg_count + 1
				error("oracle8 config boom")
			end },
		}, %s)
	]]):format(vim.inspect(plugin), vim.inspect(setup_opts(pack)))
	local _ = specs
	local body = [[
		local ok1 = pcall(vim.api.nvim_exec_autocmds, "User", { pattern = "Oracle8CfgFail" })
		assert(ok1, "config failure must not abort dispatch")
		assert(_G.oracle8_cfg_count == 1, "config ran once")
		local ok2 = pcall(vim.api.nvim_exec_autocmds, "User", { pattern = "Oracle8CfgFail" })
		assert(ok2 and _G.oracle8_cfg_count == 1, "config not rerun")
	]]
	run_child("oracle8-cfgerr", pre, body)
end)

test("oracle8: synced remote plugin loads only when its event fires", function()
	local pack_dir = vim.fs.joinpath(new_dir("o8-remote-pack"), "pack", "yap")
	local repo = make_repo("o8-remote-repo", { { tag = "v1.0.0", value = "one" } })
	local specs = { { url = "file://" .. repo, name = "demo", event = "User Oracle8Remote" } }
	local opts = setup_opts(pack_dir)
	yap.setup(specs, opts)
	local report = yap.sync()
	assert(#report.failed == 0, vim.inspect(report))
	local pre = ("require('yap').setup(%s, %s)"):format(vim.inspect(specs), vim.inspect(opts))
	local body = [[
		assert(vim.g.demo_plugin == nil, "not loaded before event")
		vim.api.nvim_exec_autocmds("User", { pattern = "Oracle8Remote" })
		assert(vim.g.demo_plugin == 1, "loaded on event")
	]]
	run_child("oracle8-remote", pre, body)
end)

-- Mutation-rescue: generated cases re-added after mutation testing showed gaps

-- Y5-name-url/NAME-06: 明示 `name = "bad\0name"` と `"bad\127name"`
test("oracle8: 明示nameの制御文字とDELを拒否する", function()
	local compile = require("yap.spec").compile
	local pack = new_dir("oracle8-06")
	local function compile_error(specs)
		local ok, res, extra = pcall(compile, specs, setup_opts(pack))
		if not ok then
			return tostring(res)
		end
		local errs = (type(res) == "table" and res.errors) or extra
		if type(errs) == "string" then
			return errs
		end
		assert(type(errs) == "table" and #errs > 0, "compile must report an error")
		local parts = {}
		for _, e in ipairs(errs) do
			if type(e) == "string" then
				parts[#parts + 1] = e
			elseif type(e) == "table" then
				parts[#parts + 1] = tostring(e.err or e.message or e.reason or e)
			else
				parts[#parts + 1] = tostring(e)
			end
		end
		return table.concat(parts, "\n")
	end
	for _, bad in ipairs({ "bad\0name", "bad\127name" }) do
		local text = compile_error({ { "owner/repo", name = bad } })
		assert(text:find("control characters", 1, true), "control character name must be rejected")
	end
end)

-- Y5-name-url/NAME-11: URL `https://github.com/owner/bad\1name` と `.../bad name`
test("oracle8: URL由来名の制御文字と空白を拒否する", function()
	local compile = require("yap.spec").compile
	local pack = new_dir("oracle8-11")
	local function compile_error(src)
		local ok, res, extra = pcall(compile, { { src } }, setup_opts(pack))
		if not ok then
			return tostring(res)
		end
		local errs = (type(res) == "table" and res.errors) or extra
		if type(errs) == "string" then
			return errs
		end
		assert(type(errs) == "table" and #errs > 0, "compile must report an error")
		local parts = {}
		for _, e in ipairs(errs) do
			if type(e) == "string" then
				parts[#parts + 1] = e
			elseif type(e) == "table" then
				parts[#parts + 1] = tostring(e.err or e.message or e.reason or e)
			else
				parts[#parts + 1] = tostring(e)
			end
		end
		return table.concat(parts, "\n")
	end
	local control = compile_error("https://github.com/owner/bad\1name")
	assert(control:find("control characters", 1, true), "control byte in derived name must be rejected")
	local space = compile_error("https://github.com/owner/bad name")
	assert(space:find("whitespace", 1, true), "whitespace in derived name must be rejected")
end)

-- Y5-name-url/NAME-20: `https://`, `http://`, `file://`, `ssh://`, `git://`, `git@` の各URLを明示name `p` でコンパイル
test("oracle8: 既知URLスキームとgit@を非localとして保持する", function()
	local compile = require("yap.spec").compile
	local pack = new_dir("oracle8-20")
	local urls = {
		"https://example.com/a.git",
		"http://example.com/a",
		"file:///tmp/a",
		"ssh://git@example.com/a",
		"git://example.com/a",
		"git@github.com:owner/a.git",
	}
	for _, url in ipairs(urls) do
		local ok, res, extra = pcall(compile, { { url, name = "p" } }, setup_opts(pack))
		assert(ok, tostring(res))
		local errs = (type(res) == "table" and res.errors) or extra
		if type(errs) == "table" then
			assert(#errs == 0, "compile must succeed without errors: " .. url)
		end
		local reg = res.registry or res
		local plan = reg["p"]
		assert(plan, "registry key p must exist for " .. url)
		assert(plan.src == url, "URL must be preserved: " .. url)
		assert(plan.local_plugin == false, "URL must not be local_plugin: " .. url)
	end
end)

-- Y4-semverA/SEM-44: 4成分以上になる wildcard: `1.2.3.*`, `1.2.x.x`, `1.x.x.x`
test("oracle8: wildcard versions with more than three components are rejected", function()
	local semver = require("yap.internal.semver")
	for _, spec in ipairs({ "1.2.3.*", "1.2.x.x", "1.x.x.x" }) do
		local ok = pcall(semver.to_semver_range, spec)
		assert(not ok, "more than three version components must be rejected: " .. spec)
	end
end)

-- Y4-semver/SEM-20: `to_semver_range("<1.2.3-alpha")` と候補 `1.2.2`, `1.2.3-alpha`, `1.2.2-alpha`
test("oracle8: semver strict less-than excludes prerelease tags", function()
	local range = require("yap.internal.semver").to_semver_range("<1.2.3-alpha")
	assert(range:has(vim.version.parse("1.2.2")), "strict < must accept stable version below bound")
	assert(not range:has(vim.version.parse("1.2.3-alpha")), "strict < must exclude prerelease boundary itself")
	assert(not range:has(vim.version.parse("1.2.2-alpha")), "strict < must reject prerelease candidates")
end)

-- Y4-semver/SEM-21: `to_semver_range("<=1.2.3-alpha")` と候補 `1.2.2`, `1.2.3-alpha`, `1.2.3-beta`
test("oracle8: semver less-or-equal allows stable and boundary prerelease", function()
	local range = require("yap.internal.semver").to_semver_range("<=1.2.3-alpha")
	assert(range:has(vim.version.parse("1.2.2")), "<= must accept stable candidate below bound")
	assert(range:has(vim.version.parse("1.2.3-alpha")), "<= must include prerelease boundary itself")
	assert(not range:has(vim.version.parse("1.2.3-beta")), "<= must reject different prerelease tag")
end)

test("oracle8: semver prerelease .x identifier is not stripped as wildcard", function()
	local range = require("yap.internal.semver").to_semver_range(">=1.2.3-alpha.x")
	assert(range:has(vim.version.parse("1.2.4-alpha.x")), "same prerelease tag matches")
	assert(not range:has(vim.version.parse("1.2.4-alpha")), "stripped tag must not match")
end)

test("oracle8: lock.read non-ENOENT open failure is an error, not empty", function()
	local lock = require("yap.lock")
	local dir = new_dir("o8-lock-enotdir")
	local file = vim.fs.joinpath(dir, "afile")
	write(file, "x")
	local ok, err = pcall(lock.read, vim.fs.joinpath(file, "lock.json"))
	assert(not ok and tostring(err):find("could not read lockfile", 1, true), tostring(err))
end)

test("oracle8: silent=true suppresses local-build warning, non-silent warns", function()
	local quiet = yap.compile({ { dir = "/tmp/o8-local", build = "make", silent = true } })
	assert(#quiet.diagnostics == 0, "silent suppresses warn() diagnostics")
	local loud = yap.compile({ { dir = "/tmp/o8-local", build = "make" } })
	assert(#loud.diagnostics == 1, "local build warns when not silent")
end)

test("oracle8: dispatch.clear with nil desc never deletes user maps", function()
	local dispatch = require("yap.internal.dispatch")
	vim.keymap.set("n", "<F9>", "<cmd>echo 1<cr>", {})
	dispatch.clear({ { mode = "n", lhs = "<F9>" } })
	local found = false
	for _, km in ipairs(vim.api.nvim_get_keymap("n")) do
		if km.lhs == "<F9>" then
			found = true
		end
	end
	assert(found, "desc-less user map must survive clear with nil desc")
	vim.keymap.del("n", "<F9>")
end)

test("oracle8: update({}) updates nothing, not everything", function()
	local pack_dir = vim.fs.joinpath(new_dir("o8-update-empty-pack"), "pack", "yap")
	local repo = make_repo("o8-update-empty-repo", { { tag = "v1.0.0", value = "one" } })
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	assert(#yap.sync().failed == 0)
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local before = read(lock_path)
	write(vim.fs.joinpath(repo, "lua/demo.lua"), "return { v = 'two' }\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "two" }, repo)
	yap.update({})
	assert(read(lock_path) == before, "update({}) must not advance any plugin")
end)

test("oracle8: packpath entry with escaped comma is not duplicated", function()
	local base = new_dir("o8,comma")
	local pack_dir = vim.fs.joinpath(base, "site", "pack", "yap")
	local site = vim.fs.joinpath(base, "site")
	local saved = vim.o.packpath
	local ok, err = pcall(function()
		local preset = (site:gsub(",", "\\,")) .. "," .. saved
		vim.o.packpath = preset
		yap.setup({ { "a/b" } }, setup_opts(pack_dir))
		assert(vim.o.packpath == preset, "escaped-comma site entry recognized, not re-added: " .. vim.o.packpath)
	end)
	vim.o.packpath = saved
	assert(ok, tostring(err))
end)

---------------------------------------------------------------------------
-- Oracle wave 10: ds4-generated (270 cases), execution-verified, consolidated
-- selection + regression tests for the bugs it found (REPORT10-yap.md)
---------------------------------------------------------------------------

test("oracle10: verdicts treat only false as disabling and contain hook errors", function()
	local plan = require("yap.plan")
	local compiled = require("yap.spec").compile({
		{ "a/one", enabled = false },
		{ "a/two", cond = false },
		{
			"a/three",
			enabled = function()
				error("boom")
			end,
			cond = function()
				return true
			end,
		},
		{ "a/four" },
	}, {})
	local enabled_ok, cond_ok = plan.resolve_verdicts(compiled.registry, "/tmp/pack/yap")
	assert(enabled_ok.one == false and cond_ok.one == true, "enabled=false disables only enabled")
	assert(enabled_ok.two == true and cond_ok.two == false, "cond=false disables only cond")
	assert(enabled_ok.three == false and cond_ok.three == true, "throwing enabled hook is contained as false")
	assert(enabled_ok.four == true and cond_ok.four == true, "defaults are enabled")
end)

test("oracle10: cond receives plugin view, enabled receives no argument", function()
	local plan = require("yap.plan")
	local seen = {}
	local compiled = require("yap.spec").compile({
		{
			"acme/widget.nvim",
			lazy = true,
			enabled = function(...)
				seen.enabled_args = select("#", ...)
				return true
			end,
			cond = function(view)
				seen.view = view
				return true
			end,
		},
	}, {})
	plan.resolve_verdicts(compiled.registry, "/tmp/pack/yap")
	assert(seen.enabled_args == 0, "enabled hook takes no argument")
	assert(seen.view.name == "widget.nvim", "view name is the identity")
	assert(seen.view.dir == "/tmp/pack/yap/opt/widget.nvim", "view dir is the install path: " .. tostring(seen.view.dir))
	assert(seen.view.url == "https://github.com/acme/widget.nvim", "view url is the resolved src")
	assert(seen.view.lazy == true, "view lazy reflects lazy=true")
end)

test("oracle10: cmd trigger loads dependencies deepest-first, skipping cond=false subtree", function()
	local base = new_dir("o10-dep-order")
	local dirs = {}
	for _, name in ipairs({ "oa", "ob", "oc", "od" }) do
		dirs[name] = base .. "/" .. name
		vim.fn.mkdir(dirs[name], "p")
	end
	local pre = string.format(
		[[
		_G.__order = {}
		local function cfg(name) return function() table.insert(_G.__order, name) end end
		yap.setup({
			{ "oa", dir = %q, cmd = "Oracle10DepA", lazy = true, dependencies = { "ob", "od" }, config = cfg("oa") },
			{ "ob", dir = %q, lazy = true, dependencies = { "oc" }, config = cfg("ob") },
			{ "oc", dir = %q, lazy = true, config = cfg("oc") },
			{ "od", dir = %q, lazy = true, cond = function() return false end, config = cfg("od") },
		}, { pack_dir = %q })
	]],
		dirs.oa,
		dirs.ob,
		dirs.oc,
		dirs.od,
		base .. "/pack/yap"
	)
	local body = [[
		vim.api.nvim_exec_autocmds("CmdlineEnter", {})
		vim.cmd("Oracle10DepA")
		assert(vim.deep_equal(_G.__order, { "oc", "ob", "oa" }), "dep order: " .. vim.inspect(_G.__order))
	]]
	run_child("o10-dep-order", pre, body)
end)

test("oracle10: reload keeps loaded plugin loaded and loads newly added one once", function()
	local base = new_dir("o10-reload")
	local r1, r2 = base .. "/r1", base .. "/r2"
	vim.fn.mkdir(r1 .. "/plugin", "p")
	vim.fn.mkdir(r2, "p")
	write(r1 .. "/plugin/r1.lua", "vim.g.o10_r1_src = (vim.g.o10_r1_src or 0) + 1\n")
	local pre = string.format(
		[[
		_G.__cfg = {}
		yap.setup({
			{ "r1", dir = %q, config = function() _G.__cfg.r1 = (_G.__cfg.r1 or 0) + 1 end },
		}, { pack_dir = %q })
	]],
		r1,
		base .. "/pack/yap"
	)
	local body = string.format(
		[[
		assert(_G.__cfg.r1 == 1 and vim.g.o10_r1_src == 1, "initial load once")
		yap.reload({
			{ "r1", dir = %q, config = function() _G.__cfg.r1 = (_G.__cfg.r1 or 0) + 1 end },
			{ "r2", dir = %q, config = function() _G.__cfg.r2 = (_G.__cfg.r2 or 0) + 1 end },
		})
		assert(_G.__cfg.r1 == 1, "reload must not re-run loaded config")
		assert(vim.g.o10_r1_src == 1, "reload must not re-source loaded plugin")
		assert(_G.__cfg.r2 == 1, "newly added plugin loads once")
	]],
		r1,
		r2
	)
	run_child("o10-reload", pre, body)
end)

test("oracle10: VeryLazy plugin loads once even if User VeryLazy refires", function()
	local base = new_dir("o10-verylazy")
	local plug = base .. "/plug"
	vim.fn.mkdir(plug, "p")
	local pre = string.format(
		[[
		_G.__cfg = 0
		yap.setup({
			{ "vlplug", dir = %q, event = "VeryLazy", config = function() _G.__cfg = _G.__cfg + 1 end },
		}, { pack_dir = %q })
	]],
		plug,
		base .. "/pack/yap"
	)
	local body = [[
		vim.wait(2000, function() return _G.__cfg >= 1 end)
		assert(_G.__cfg == 1, "VeryLazy loaded the plugin once, got " .. _G.__cfg)
		vim.api.nvim_exec_autocmds("User", { pattern = "VeryLazy" })
		assert(_G.__cfg == 1, "manual VeryLazy refire must not reload")
	]]
	run_child("o10-verylazy", pre, body)
end)

test("oracle10: offline sync refuses missing plugin and preserves old checkout on source change", function()
	local repo = make_repo("o10-offline-repo", { { tag = "v1.0.0", value = "one" } })
	local repo2 = make_repo("o10-offline-repo2", { { tag = "v1.0.0", value = "two" } })
	local pack_dir = vim.fs.joinpath(new_dir("o10-offline-pack"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	local report = yap.sync({ offline = true })
	assert(#report.installed == 0 and #report.failed == 1, "offline sync must not install: " .. vim.inspect(report))
	assert(report.failed[1].err:find("offline", 1, true), "error mentions offline: " .. report.failed[1].err)
	assert(vim.uv.fs_stat(vim.fs.joinpath(pack_dir, "start", "demo")) == nil, "no checkout created offline")
	local first = yap.sync()
	assert(#first.installed == 1, "online sync installs")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local before = read(lock_path)
	yap.setup({ { url = "file://" .. repo2, name = "demo" } }, opts)
	local changed = yap.sync({ offline = true })
	assert(#changed.failed == 1, "offline source change must fail: " .. vim.inspect(changed))
	assert(read(lock_path) == before, "lockfile preserved on offline source change")
	assert(read(vim.fs.joinpath(pack_dir, "start", "demo", "lua/demo.lua")):find("one"), "old checkout preserved")
end)

test("oracle10: sync relocates start to opt without cloning and cleans only yap temps", function()
	local repo = make_repo("o10-reloc-repo", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("o10-reloc-pack"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	assert(#yap.sync().installed == 1, "initial install")
	write(vim.fs.joinpath(pack_dir, "start", "demo", "marker.txt"), "keep")
	vim.fn.mkdir(vim.fs.joinpath(pack_dir, "opt", "junk.yap-tmp-123"), "p")
	vim.fn.mkdir(vim.fs.joinpath(pack_dir, "opt", "junk.yap-old-123"), "p")
	vim.fn.mkdir(vim.fs.joinpath(pack_dir, "opt", "regular"), "p")
	yap.setup({ { url = "file://" .. repo, name = "demo", lazy = true } }, opts)
	local report = yap.sync()
	assert(#report.installed == 0 and #report.failed == 0, "relocation is not a reinstall: " .. vim.inspect(report))
	assert(read(vim.fs.joinpath(pack_dir, "opt", "demo", "marker.txt")):find("keep"), "checkout moved with marker")
	assert(vim.uv.fs_stat(vim.fs.joinpath(pack_dir, "start", "demo")) == nil, "start copy gone")
	assert(vim.uv.fs_stat(vim.fs.joinpath(pack_dir, "opt", "junk.yap-tmp-123")) == nil, "temp dir cleaned")
	assert(vim.uv.fs_stat(vim.fs.joinpath(pack_dir, "opt", "junk.yap-old-123")) == nil, "old dir cleaned")
	assert(vim.uv.fs_stat(vim.fs.joinpath(pack_dir, "opt", "regular")) ~= nil, "regular dir kept")
end)

test("oracle10: clean removes locked orphans but preserves unmanaged and declared dirs", function()
	local repo = make_repo("o10-clean-repo", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("o10-clean-pack"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo" }, { url = "file://" .. repo, name = "orphan" } }, opts)
	assert(#yap.sync().installed == 2, "both installed")
	vim.fn.mkdir(vim.fs.joinpath(pack_dir, "start", "unmanaged"), "p")
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	local report = yap.clean()
	assert(vim.uv.fs_stat(vim.fs.joinpath(pack_dir, "start", "orphan")) == nil, "locked orphan removed")
	assert(vim.uv.fs_stat(vim.fs.joinpath(pack_dir, "start", "unmanaged")) ~= nil, "unmanaged dir preserved")
	assert(vim.uv.fs_stat(vim.fs.joinpath(pack_dir, "start", "demo")) ~= nil, "declared dir preserved")
	assert(#report.removed == 1, "exactly one removed: " .. vim.inspect(report))
end)

test("oracle10: installer requires lock_path with a clear error", function()
	local installer = require("yap.installer")
	local compiled = require("yap.spec").compile({ { "a/b" } }, {})
	local ok, err = pcall(installer.sync, compiled, { pack_dir = "/tmp/o10-pack" })
	assert(
		not ok and tostring(err):find("opts.lock_path is required", 1, true),
		"clear lock_path error: " .. tostring(err)
	)
end)

test("oracle10: update rejects unknown names sorted before changing anything", function()
	local repo = make_repo("o10-upd-repo", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("o10-upd-pack"), "pack", "yap")
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, setup_opts(pack_dir))
	yap.sync()
	local ok, err = pcall(yap.update, { "demo", "zzz", "aaa" }, { confirm = false, self = false })
	assert(not ok, "unknown names must error")
	assert(tostring(err):find("unknown plugin(s): aaa, zzz", 1, true), "sorted unknown list: " .. tostring(err))
end)

test("oracle10: pin blocks update until force_pin, target=lockfile reverts", function()
	local repo = make_repo("o10-pin-repo", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
	})
	local pack_dir = vim.fs.joinpath(new_dir("o10-pin-pack"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local demo = vim.fs.joinpath(pack_dir, "start", "demo", "lua/demo.lua")
	yap.setup({ { url = "file://" .. repo, name = "demo", version = "1.0.0", pin = true } }, opts)
	yap.sync()
	assert(read(demo):find("one"), "installed at v1")
	yap.setup({ { url = "file://" .. repo, name = "demo", pin = true } }, opts)
	local pinned = yap.update(nil, { confirm = false, self = false })
	assert(#pinned.updated == 0 and read(demo):find("one"), "pin blocks update: " .. vim.inspect(pinned))
	local forced = yap.update(nil, { confirm = false, self = false, force_pin = true })
	assert(#forced.updated == 1 and read(demo):find("two"), "force_pin updates: " .. vim.inspect(forced))
	-- Move the checkout behind yap's back; target=lockfile must restore the recorded rev.
	sh({ "git", "-C", vim.fs.joinpath(pack_dir, "start", "demo"), "checkout", "-q", "v1.0.0" })
	assert(read(demo):find("one"), "checkout moved to v1")
	local reverted = yap.update(nil, { confirm = false, self = false, force_pin = true, target = "lockfile" })
	assert(read(demo):find("two"), "lockfile target restores the recorded rev: " .. vim.inspect(reverted))
end)

test("oracle10: git best_tag picks max in range and ignores non-semver", function()
	local git = require("yap.git")
	local range = require("yap.internal.semver").to_semver_range("^1.0.0", nil, "x")
	assert(git.best_tag({ "v1.2.0", "v1.10.0", "nightly", "v2.0.0" }, range) == "v1.10.0", "max in range")
	local none = require("yap.internal.semver").to_semver_range("^9.0.0", nil, "x")
	assert(git.best_tag({ "v1.2.0" }, none) == nil, "no match is nil")
	assert(git.best_tag({}, range) == nil, "empty tags is nil")
end)

test("oracle10: git resolve priority locked > commit > tag > version > branch", function()
	local git = require("yap.git")
	local repo = make_repo("o10-resolve-repo", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
	})
	sh({ "git", "branch", "dev", "v1.0.0" }, repo)
	sh({ "git", "update-ref", "refs/remotes/origin/dev", "v1.0.0" }, repo)
	sh({ "git", "update-ref", "refs/remotes/origin/main", "HEAD" }, repo)
	local v1, v2 = git_rev(repo, "v1.0.0"), git_rev(repo, "v1.1.0")
	local rev = git.resolve({ commit = v2, tag = "v1.0.0" }, repo, { locked_rev = v1 })
	assert(rev == v1, "locked_rev wins")
	rev = git.resolve({ commit = v1, tag = "v1.1.0" }, repo, {})
	assert(rev == v1, "commit wins over tag")
	rev = git.resolve({ tag = "v1.0.0", version = "^1.0.0", branch = "dev" }, repo, {})
	assert(rev == v1, "tag wins over version/branch")
	rev = git.resolve({ version = "^1.0.0", branch = "dev" }, repo, {})
	assert(rev == v2, "version wins over branch")
	rev = git.resolve({ branch = "dev" }, repo, {})
	assert(rev == v1, "branch resolves via origin/dev")
	local ok, err = pcall(git.resolve, { branch = "nope" }, repo, {})
	assert(not ok and tostring(err):find('branch "nope" not found', 1, true), "branch error: " .. tostring(err))
	ok, err = pcall(git.resolve, { version = "^9.0.0" }, repo, {})
	assert(not ok and tostring(err):find("no tag matches", 1, true), "version error: " .. tostring(err))
end)

test("oracle10: git default_branch fallbacks and head via packed-refs", function()
	local git = require("yap.git")
	local repo = make_repo("o10-defbr-repo", { { tag = "v1.0.0", value = "one" } })
	assert(git.default_branch(repo) == "main", "main preferred")
	sh({ "git", "pack-refs", "--all" }, repo)
	assert(git.head(repo) == git_rev(repo, "HEAD"), "head reads packed-refs")
	local trunk = new_dir("o10-trunk-repo")
	sh({ "git", "init", "-q", "-b", "trunk" }, trunk)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, trunk)
	sh({ "git", "config", "user.name", "yap tests" }, trunk)
	write(trunk .. "/f.txt", "x")
	sh({ "git", "add", "-A" }, trunk)
	sh({ "git", "commit", "-qm", "init" }, trunk)
	assert(git.default_branch(trunk) == "trunk", "sole branch is the default")
end)

test("oracle10: git run returns failure without throwing, ok throws with stderr", function()
	local git = require("yap.git")
	local repo = make_repo("o10-gitrun-repo", { { tag = "v1.0.0", value = "one" } })
	local ok_res = git.run({ "rev-parse", "HEAD" }, { cwd = repo })
	assert(ok_res.code == 0 and ok_res.stdout:find("%x%x%x%x"), "run success shape")
	local bad = git.run({ "rev-parse", "no-such-ref" }, { cwd = repo })
	assert(bad.code ~= 0 and (bad.stderr or "") ~= "", "run failure shape, no throw")
	local ok, err = pcall(git.ok, { "rev-parse", "no-such-ref" }, { cwd = repo })
	assert(not ok and tostring(err):find("failed", 1, true), "ok throws: " .. tostring(err))
end)

test("oracle10: manifest inspect collects sorted after files and main", function()
	local manifest = require("yap.internal.manifest")
	local dir = new_dir("o10-manifest-plug")
	write(dir .. "/lua/alpha.lua", "return {}\n")
	write(dir .. "/after/plugin/z.lua", "")
	write(dir .. "/after/plugin/a.vim", "")
	write(dir .. "/after/plugin/sub/b.lua", "")
	write(dir .. "/after/plugin/skip.txt", "")
	write(dir .. "/plugin/alpha.lua", "")
	local meta = manifest.inspect("alpha", dir, "opt")
	assert(meta.kind == "opt" and meta.main == "alpha", "kind/main: " .. vim.inspect(meta))
	assert(meta.has_after_dir == true, "has_after_dir")
	assert(
		vim.deep_equal(meta.after_files, { "after/plugin/a.vim", "after/plugin/sub/b.lua", "after/plugin/z.lua" }),
		"sorted lua/vim after files only: " .. vim.inspect(meta.after_files)
	)
	local bare = manifest.inspect("beta", new_dir("o10-manifest-bare"), "start")
	assert(bare.main == false and bare.has_after_dir == false and bare.after_files == nil, "bare package meta")
end)

test("oracle10: manifest build excludes temps, read rejects corrupt, write is best-effort", function()
	local manifest = require("yap.internal.manifest")
	local pack = new_dir("o10-manifest-pack") .. "/pack/yap"
	vim.fn.mkdir(pack .. "/start/keep", "p")
	vim.fn.mkdir(pack .. "/opt/skip.yap-tmp-1", "p")
	vim.fn.mkdir(pack .. "/opt/skip.yap-old-1", "p")
	write(pack .. "/start/notdir", "x")
	local built = manifest.build(pack, { keep = "boom" })
	assert(built.version == 1 and built.plugins.keep and built.plugins.keep.broken == "boom", "build+broken")
	assert(built.plugins["skip.yap-tmp-1"] == nil and built.plugins.notdir == nil, "temps/files excluded")
	assert(manifest.read(pack) == nil, "missing manifest reads nil")
	write(manifest.path(pack), "{corrupt")
	assert(manifest.read(pack) == nil, "corrupt manifest reads nil")
	write(manifest.path(pack), vim.json.encode({ version = 99, plugins = {} }))
	assert(manifest.read(pack) == nil, "wrong version reads nil")
	local file_pack = new_dir("o10-manifest-file") .. "/afile"
	write(file_pack, "x")
	local ok = pcall(manifest.write, file_pack, built)
	assert(ok, "write to a file path must not throw")
	local ok2, rebuilt = pcall(manifest.rebuild, file_pack)
	assert(ok2 and type(rebuilt) == "table", "rebuild returns manifest even when write fails")
	manifest.write(pack, built)
	local raw = table.concat(vim.fn.readfile(manifest.path(pack), "b"), "\n")
	assert(manifest.read(pack).plugins.keep.broken == "boom", "write/read round-trip")
	assert(#vim.fn.glob(pack .. "/*.tmp-*", false, true) == 0, "no temp leftovers: " .. raw)
end)

test("oracle10: build run_sync shell/function/colon/unsupported items", function()
	local build = require("yap.internal.build")
	local dir = new_dir("o10-build")
	local ok, err = build.run_sync("printf hi > marker.txt", { name = "x", dir = dir, spec = {} })
	assert(ok and read(dir .. "/marker.txt") == "hi", "shell build in plugin dir: " .. tostring(err))
	ok, err = build.run_sync("echo oops >&2; exit 3", { name = "x", dir = dir, spec = {} })
	assert(
		not ok and err:find("exit 3", 1, true) and err:find("oops", 1, true),
		"shell failure detail: " .. tostring(err)
	)
	local order = {}
	ok = build.run_sync({
		function()
			order[#order + 1] = "fn"
		end,
		"true",
	}, { name = "x", dir = dir, spec = {} })
	assert(ok and order[1] == "fn", "array items run in order")
	ok, err = build.run_sync({ 42 }, { name = "x", dir = dir, spec = {} })
	assert(not ok and err:find("unsupported type number", 1, true), "unsupported item: " .. tostring(err))
	ok, err = build.run_sync(function()
		error("fn boom")
	end, { name = "x", dir = dir, spec = {} })
	assert(not ok and err:find("fn boom", 1, true), "function failure: " .. tostring(err))
end)

test("oracle10: build colon item retries after prepare, prepare failure is fatal for functions", function()
	local build = require("yap.internal.build")
	local dir = new_dir("o10-build-colon")
	local prepared = 0
	local ok = build.run_sync(":Oracle10BuildCmd", {
		name = "x",
		dir = dir,
		spec = {},
		prepare = function()
			prepared = prepared + 1
			vim.api.nvim_create_user_command("Oracle10BuildCmd", function()
				vim.g.o10_build_cmd = true
			end, {})
		end,
	})
	vim.api.nvim_del_user_command("Oracle10BuildCmd")
	assert(ok and prepared == 1 and vim.g.o10_build_cmd == true, "colon build prepared then retried")
	vim.g.o10_build_cmd = nil
	local ran = false
	local ok2, err = build.run_sync(function()
		ran = true
	end, {
		name = "x",
		dir = dir,
		spec = {},
		prepare = function()
			error("prep boom")
		end,
	})
	assert(not ok2 and not ran and err:find("prep boom", 1, true), "prepare failure blocks function build")
end)

test("oracle10: cmdproxy defers startup command and replays at VimEnter with range/bang/mods", function()
	local base = new_dir("o10-cmdproxy")
	local pre = string.format(
		[[
		vim.opt.rtp:append(%q)
		local calls = {}
		require("yap.internal.cmdproxy").defer(calls, "Oracle10Deferred")
		vim.api.nvim_buf_set_lines(0, 0, -1, false, { "a", "b", "c" })
		vim.cmd("silent 2,3Oracle10Deferred! hello")
		-- plugin defines the real command before VimEnter, as :packadd would
		vim.api.nvim_create_user_command("Oracle10Deferred", function(cmd)
			_G.__got = { range = cmd.range, line1 = cmd.line1, line2 = cmd.line2, bang = cmd.bang, args = cmd.args, mods = cmd.mods }
		end, { nargs = "*", bang = true, range = true })
	]],
		ROOT
	)
	local body = [[
		assert(_G.__got, "deferred command replayed")
		assert(_G.__got.range == 2 and _G.__got.line1 == 2 and _G.__got.line2 == 3, vim.inspect(_G.__got))
		assert(_G.__got.bang == true and _G.__got.args == "hello", vim.inspect(_G.__got))
		assert(_G.__got.mods:find("silent", 1, true), "mods preserved: " .. vim.inspect(_G.__got))
	]]
	run_child("o10-cmdproxy", pre, body)
	assert(base ~= nil)
end)

test("oracle10: diag flush prefers message over detail and skips empty diagnostics", function()
	local diag = require("yap.internal.diag")
	local notes = {}
	local saved = vim.notify
	vim.notify = function(msg, level)
		notes[#notes + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(diag.flush, {
		{ message = "full message", detail = "ignored", id = "x" },
		{ detail = "only detail", id = "plug" },
		{ detail = "no id detail" },
		{},
	})
	vim.notify = saved
	assert(ok, tostring(err))
	assert(#notes == 3, "three notifications: " .. vim.inspect(notes))
	assert(notes[1].msg == "yap: full message", "message wins")
	assert(notes[2].msg == "yap: plug: only detail", "id prefix")
	assert(notes[3].msg == "yap: no id detail", "bare detail")
	assert(notes[1].level == vim.log.levels.WARN, "warn level")
end)

test("oracle10: mainmod mini shortcut, normname match, single-module fallback", function()
	local mainmod = require("yap.internal.mainmod")
	assert(mainmod.get_main(nil, "mini.foo") == "mini.foo", "mini.* shortcut without dir")
	assert(mainmod.get_main(nil, "mini.nvim") == nil, "mini.nvim itself needs a dir")
	local dir = new_dir("o10-mainmod")
	write(dir .. "/lua/foo-bar.lua", "return {}\n")
	write(dir .. "/lua/other.lua", "return {}\n")
	assert(mainmod.get_main(dir, "foo.bar.nvim") == "foo-bar", "normname match wins among many")
	assert(mainmod.get_main(dir, "unrelated.nvim") == nil, "no match among many is nil")
	local single = new_dir("o10-mainmod-single")
	write(single .. "/lua/only.lua", "return {}\n")
	assert(mainmod.get_main(single, "whatever.nvim") == "only", "single module fallback")
	local so = new_dir("o10-mainmod-so")
	write(so .. "/lua/mymod.so", "")
	assert(mainmod.get_main(so, "mymod.nvim") == "mymod", ".so topname")
end)

test("oracle10: loader records are per-instance and shared is a singleton", function()
	local loader = require("yap.internal.loader")
	local a, b = loader.new(), loader.new()
	assert(a:record("x") == a:record("x"), "same id same record")
	assert(a:record("x") ~= b:record("x"), "instances do not share records")
	assert(loader.shared() == loader.shared(), "shared singleton")
end)

test("oracle10: setup rejects empty/non-string pack_dir and normalizes trailing slash", function()
	local base = new_dir("o10-packdir")
	local saved = vim.o.packpath
	local ok, err = pcall(function()
		local ok1, err1 = pcall(yap.setup, { { "a/b" } }, { pack_dir = "" })
		assert(not ok1 and tostring(err1):find("pack_dir must be a non-empty string", 1, true), tostring(err1))
		local ok2, err2 = pcall(yap.setup, { { "a/b" } }, { pack_dir = 42 })
		assert(not ok2 and tostring(err2):find("pack_dir must be a non-empty string", 1, true), tostring(err2))
		local pack_dir = base .. "/site/pack/yap/"
		local compiled = yap.setup({ { "a/b" } }, { pack_dir = pack_dir })
		assert(compiled.registry.b.install_dir == base .. "/site/pack/yap/start/b", compiled.registry.b.install_dir)
		assert(vim.o.packpath:find(base .. "/site", 1, true), "site added to packpath despite trailing slash")
	end)
	vim.o.packpath = saved
	assert(ok, tostring(err))
end)

test("oracle10: update rejects string names and non-string entries clearly", function()
	local pack_dir = vim.fs.joinpath(new_dir("o10-updnames-pack"), "pack", "yap")
	yap.setup({ { "a/b" } }, setup_opts(pack_dir))
	local ok, err = pcall(yap.update, "b")
	assert(not ok and tostring(err):find("names must be an array", 1, true), tostring(err))
	ok, err = pcall(yap.update, { 42 })
	assert(not ok and tostring(err):find("names must be an array", 1, true), tostring(err))
end)

test("oracle10: failed setup preserves previous compiled state", function()
	local base = new_dir("o10-failsetup")
	local saved_pp, saved_rtp = vim.o.packpath, vim.o.runtimepath
	local ok, err = pcall(function()
		yap.setup({ { "keep", src = "https://example.com/keep.nvim", lazy = true } }, setup_opts(base .. "/pack/yap"))
		local before = yap.get_compiled()
		local ok1 = pcall(yap.setup, { { "x/y", event = 42 } }, setup_opts(base .. "/pack/yap"))
		assert(not ok1, "invalid spec setup fails")
		assert(yap.get_compiled() == before, "compiled preserved after failed setup")
	end)
	vim.o.packpath, vim.o.runtimepath = saved_pp, saved_rtp
	assert(ok, tostring(err))
end)

test("oracle10: dispatch event replay excludes preexisting groups", function()
	local dispatch = require("yap.internal.dispatch")
	local group = vim.api.nvim_create_augroup("o10-preexisting", { clear = true })
	local counts = { user = 0, ft = 0 }
	vim.api.nvim_create_autocmd("User", {
		group = group,
		pattern = "O10Ev",
		callback = function()
			counts.user = counts.user + 1
		end,
	})
	vim.api.nvim_create_autocmd("FileType", {
		group = group,
		pattern = "o10ft",
		callback = function()
			counts.ft = counts.ft + 1
		end,
	})
	local ok, err = pcall(function()
		local loaded = {}
		dispatch.event(
			{ event = "User", match = "O10Ev", buf = vim.api.nvim_get_current_buf(), data = { x = 1 } },
			{ { event = "User", ids = { "p1" } } },
			function(id)
				loaded[#loaded + 1] = id
				vim.api.nvim_create_autocmd("User", {
					group = vim.api.nvim_create_augroup("o10-fresh", { clear = true }),
					pattern = "O10Ev",
					callback = function()
						counts.user = counts.user + 10
					end,
				})
				return true
			end
		)
		assert(vim.deep_equal(loaded, { "p1" }), "route id loaded")
		assert(counts.user == 10, "only the newly registered handler replays: " .. counts.user)
	end)
	vim.api.nvim_del_augroup_by_id(group)
	pcall(vim.api.nvim_del_augroup_by_name, "o10-fresh")
	assert(ok, tostring(err))
end)

test("oracle10: dispatch clear removes only desc-matching maps in the given buffer", function()
	local dispatch = require("yap.internal.dispatch")
	local buf = vim.api.nvim_create_buf(false, true)
	vim.keymap.set("n", "<F9>", "<nop>", { buffer = buf, desc = "yap: load p1" })
	vim.keymap.set("n", "<F9>", "<nop>", { desc = "user map" })
	local ok, err = pcall(function()
		dispatch.clear({ { mode = "n", lhs = "<F9>", desc = "yap: load p1", buf = buf } })
		assert(vim.fn.maparg("<F9>", "n", false, true).desc == "user map", "global user map kept")
		assert(#vim.api.nvim_buf_get_keymap(buf, "n") == 0, "buffer trigger map removed")
	end)
	pcall(vim.keymap.del, "n", "<F9>")
	vim.api.nvim_buf_delete(buf, { force = true })
	assert(ok, tostring(err))
end)

test("oracle10: spec flatten handles nested/empty lists and rejects cycles", function()
	local spec = require("yap.spec")
	local compiled = spec.compile({ { { "a/one" }, {} }, "a/two" }, {})
	assert(compiled.registry.one and compiled.registry.two, "nested and bare specs flattened")
	local cyclic = {}
	cyclic[1] = cyclic
	local ok, err = pcall(spec.compile, cyclic, {})
	assert(
		not ok and tostring(err):find("cyclic spec list", 1, true),
		"cyclic spec list rejected cleanly: " .. tostring(err)
	)
end)

test("oracle10: commands complete works behind modifiers and bang", function()
	local commands = require("yap.commands")
	local pack_dir = vim.fs.joinpath(new_dir("o10-complete-pack"), "pack", "yap")
	yap.setup({ { "a/alpha" }, { "a/beta" } }, setup_opts(pack_dir))
	assert(vim.deep_equal(commands.complete("re", "silent Yap re"), { "reload" }), "modifier subcommand completion")
	assert(
		vim.deep_equal(commands.complete("al", "vertical Yap! update al"), { "alpha" }),
		"modifier+bang plugin completion"
	)
	assert(vim.deep_equal(commands.complete("", "Yap update "), { "alpha", "beta" }), "plugin ids sorted")
	assert(vim.deep_equal(commands.complete("", "Yap status "), {}), "no completion after status")
end)

test("oracle10: lock whitespace-only file is empty, write is sorted with newline", function()
	local lock = require("yap.lock")
	local dir = new_dir("o10-lock")
	local path = dir .. "/nested/yap-lock.json"
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	local fd = assert(vim.uv.fs_open(path, "w", 438))
	vim.uv.fs_write(fd, "\n  \n")
	vim.uv.fs_close(fd)
	assert(vim.deep_equal(lock.read(path), { version = 1, plugins = {} }), "whitespace-only lock is empty")
	lock.write(path, { version = 1, plugins = { b = { rev = "b" }, a = { rev = "a" } } })
	local raw = table.concat(vim.fn.readfile(path, "b"), "\n")
	assert(raw:sub(-1) == "\n", "lock ends with newline")
	assert(raw:find('"a"', 1, true) < raw:find('"b"', 1, true), "plugin keys sorted")
	assert(raw:find('"plugins"', 1, true) < raw:find('"version"', 1, true), "top keys sorted")
	assert(#vim.fn.glob(vim.fs.dirname(path) .. "/*.tmp-*", false, true) == 0, "no temp leftovers")
end)

---------------------------------------------------------------------------
-- Run
---------------------------------------------------------------------------

local failed = {}
for _, case in ipairs(tests) do
	local ok, err = pcall(case.fn)
	if ok then
		print("PASS " .. case.name)
	else
		print("FAIL " .. case.name .. ": " .. tostring(err))
		failed[#failed + 1] = case.name
	end
end

vim.fn.delete(TMP, "rf")
print(("\n%d passed, %d failed"):format(#tests - #failed, #failed))
if #failed > 0 then
	vim.cmd("cq")
end
