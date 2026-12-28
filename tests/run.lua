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

--- A minimal git repository whose plugin/ script runs `script`.
local function make_plugin_repo(label, script)
	local dir = new_dir(label)
	sh({ "git", "init", "-q", "-b", "main" }, dir)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, dir)
	sh({ "git", "config", "user.name", "yap tests" }, dir)
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), script)
	sh({ "git", "add", "-A" }, dir)
	sh({ "git", "commit", "-qm", "initial" }, dir)
	return dir
end

--- A git repository whose plugin/ and after/plugin/ scripts append marker..p / marker..a to `vim.g.takeover_seq`.
local function make_marker_repo(label, marker)
	local dir = new_dir(label)
	sh({ "git", "init", "-q", "-b", "main" }, dir)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, dir)
	sh({ "git", "config", "user.name", "yap tests" }, dir)
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		("vim.g.takeover_seq = (vim.g.takeover_seq or '') .. %q\n"):format(marker .. "p")
	)
	write(
		vim.fs.joinpath(dir, "after/plugin/plugin.lua"),
		("vim.g.takeover_seq = (vim.g.takeover_seq or '') .. %q\n"):format(marker .. "a")
	)
	write(vim.fs.joinpath(dir, "lua/specialmanagedmod.lua"), ("return { value = %q }\n"):format(marker))
	sh({ "git", "add", "-A" }, dir)
	sh({ "git", "commit", "-qm", "initial" }, dir)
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
	local keys = {}
	for k, v in pairs(vars) do
		keys[#keys + 1] = k
		saved[k] = vim.env[k]
		vim.env[k] = v
	end
	local ok, err = pcall(fn)
	for _, k in ipairs(keys) do
		vim.env[k] = saved[k]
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

--- A pid that has just exited, for temp-name fixtures that must be treated as dead on every host.
local function dead_pid()
	local exited = false
	local handle = assert(vim.uv.spawn("sleep", { args = { "0" } }, function()
		exited = true
	end))
	local pid = handle:get_pid()
	assert(
		vim.wait(2000, function()
			return exited
		end, 5),
		"helper process did not exit"
	)
	handle:close()
	return pid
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

local function run_child(label, pre, body, argv, timeout, root)
	local init = vim.fs.joinpath(TMP, label .. "-init.lua")
	local rtp_root = root or ROOT
	local escaped_root = rtp_root:gsub("\\", "\\\\"):gsub("([,%[%]{}*?$])", "\\%1")
	write(
		init,
		table.concat({
			("vim.o.runtimepath = vim.o.runtimepath .. ',' .. %q"):format(escaped_root),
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
	local res = vim.system(cmd, { text = true, timeout = timeout or 60000 }):wait()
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

test("compile: precomputes module arrays and local native-runtime flags", function()
	local compiled = yap.compile({
		{ "author/modstr", name = "modstr", module = "modstr.mod" },
		{ "author/modtable", name = "modtable", module = { "modtable", "modtable.sub" } },
		{ "author/modfalse", name = "modfalse", module = false },
		{ "author/modnil", name = "modnil" },
		{ dir = "/tmp/yap-plain-local", name = "plainlocal" },
		{ dir = "/tmp/yap,comma-local", name = "commalocal" },
		{ dir = "/tmp/yap-$special[]{}", name = "speciallocal" },
	})
	local modstr = compiled.registry.modstr
	assert(modstr.module == "modstr.mod", "public module string changed")
	assert(vim.deep_equal(modstr.modules, { "modstr.mod" }), "string module not normalized")
	local modtable = compiled.registry.modtable
	assert(modtable.module[1] == "modtable" and modtable.module[2] == "modtable.sub", "public module table changed")
	assert(
		vim.deep_equal(modtable.modules, { "modtable", "modtable.sub" }),
		"table module not normalized: " .. vim.inspect(modtable.modules)
	)
	assert(compiled.registry.modfalse.module == false and compiled.registry.modfalse.modules == nil, "module=false")
	assert(compiled.registry.modnil.module == nil and compiled.registry.modnil.modules == nil, "module=nil")
	assert(vim.tbl_contains(compiled.routes.modules["modstr.mod"], "modstr"), "string module route missing")
	assert(vim.tbl_contains(compiled.routes.modules.modtable, "modtable"), "table module route missing")
	assert(vim.tbl_contains(compiled.routes.modules["modtable.sub"], "modtable"), "submodule route missing")
	assert(compiled.routes.modules[""] == nil, "false/nil module registered a route")
	assert(compiled.registry.plainlocal.local_native_runtime_ok == true, "plain local dir flagged special")
	assert(compiled.registry.commalocal.local_native_runtime_ok == true, "comma local dir should stay native-ok")
	assert(compiled.registry.speciallocal.local_native_runtime_ok == false, "special local dir not flagged")
end)

test("compile: empty trigger fields still make a plugin lazy unless lazy is false", function()
	local compiled = yap.compile({
		{ "author/empty-ft", ft = {} },
		{ "author/empty-event", event = {} },
		{ "author/forced-eager", ft = {}, lazy = false },
	})
	assert(compiled.registry["empty-ft"].eager == false, "empty ft must stay lazy")
	assert(compiled.registry["empty-ft"].pack_kind == "opt", "empty ft goes to opt/")
	assert(compiled.registry["empty-event"].eager == false, "empty event must stay lazy")
	assert(compiled.registry["forced-eager"].eager == true, "lazy=false must force eager")
	assert(compiled.registry["forced-eager"].pack_kind == "start", "lazy=false goes to start/")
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

test("compile: event specs accept pattern arrays and nested event lists", function()
	local compiled = yap.compile({
		{
			"author/patterns",
			name = "patterns",
			event = { { event = { "BufReadPost", "BufWritePre" }, pattern = { "*.rs", "*.toml" } } },
		},
		{ "author/nested", name = "nested", event = { { "User", "BufNewFile" } } },
	})
	local function has_variant(event, pattern, id)
		for _, variant in ipairs(compiled.routes.events[event] or {}) do
			if variant.pattern == pattern and vim.tbl_contains(variant.ids, id) then
				return true
			end
		end
		return false
	end
	assert(has_variant("BufReadPost", "*.rs", "patterns"), "first array pattern missing")
	assert(has_variant("BufReadPost", "*.toml", "patterns"), "second array pattern missing")
	assert(has_variant("BufWritePre", "*.rs", "patterns"), "event array missing")
	assert(has_variant("User", nil, "nested"), "nested list event missing")
	assert(has_variant("BufNewFile", nil, "nested"), "second nested list event missing")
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

test("startup: disabled parents do not load their inline dependencies", function()
	local parent = new_dir("disabled-parent")
	local child = new_dir("disabled-child")
	local grandchild = new_dir("disabled-grandchild")
	write(vim.fs.joinpath(parent, "plugin/p.lua"), "vim.g.disabled_parent = true\n")
	write(vim.fs.joinpath(child, "plugin/c.lua"), "vim.g.disabled_child = true\n")
	write(vim.fs.joinpath(grandchild, "plugin/g.lua"), "vim.g.disabled_grandchild = true\n")
	local parent_enabled = new_dir("enabled-parent")
	local child_enabled = new_dir("enabled-child")
	write(vim.fs.joinpath(parent_enabled, "plugin/p.lua"), "vim.g.enabled_parent_disabled = true\n")
	write(vim.fs.joinpath(child_enabled, "plugin/c.lua"), "vim.g.enabled_child_disabled = true\n")
	run_child(
		"disabled-inline-deps",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'disabled-parent', cond = function() return false end, dependencies = {"):format(parent),
			("    { dir = %q, name = 'disabled-child', dependencies = { { dir = %q, name = 'disabled-grandchild' } } },"):format(
				child,
				grandchild
			),
			"  } },",
			("  { dir = %q, name = 'disabled-parent-enabled', enabled = function() return false end, dependencies = {"):format(
				parent_enabled
			),
			("    { dir = %q, name = 'disabled-child-enabled' },"):format(child_enabled),
			"  } },",
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.disabled_parent == nil, 'disabled parent loaded')",
			"assert(vim.g.disabled_child == nil, 'disabled parent inline dep loaded')",
			"assert(vim.g.disabled_grandchild == nil, 'nested disabled inline dep loaded')",
			"assert(vim.g.enabled_parent_disabled == nil, 'enabled=false parent loaded')",
			"assert(vim.g.enabled_child_disabled == nil, 'enabled=false parent inline dep loaded')",
			"local c = yap.get_compiled()",
			"assert(c.registry['disabled-child'].pack_kind == 'opt', 'demoted inline dep kept start/')",
			"assert(c.enabled_ok['disabled-child'] == false, 'inline dep verdict stayed active')",
			"assert(c.enabled_ok['disabled-grandchild'] == false, 'nested inline dep verdict stayed active')",
		}, "\n")
	)
end)

test("compile: shared inline dependency stays active through an active parent", function()
	local a = new_dir("shared-dep-parent-a")
	local b = new_dir("shared-dep-parent-b")
	local dep = new_dir("shared-dep")
	local compiled = yap.compile({
		{
			dir = a,
			name = "shared-parent-a",
			cond = function()
				return false
			end,
			dependencies = { { dir = dep, name = "shared-dep" } },
		},
		{
			dir = b,
			name = "shared-parent-b",
			dependencies = { "shared-dep" },
		},
	}, {})
	local enabled_ok, cond_ok = require("yap.plan").resolve_verdicts(compiled.registry, "/tmp/yap-unused")
	assert(cond_ok["shared-parent-a"] == false, "disabled parent verdict missing")
	assert(enabled_ok["shared-dep"] ~= false, "shared dep dropped despite active parent")
	assert(compiled.registry["shared-dep"].pack_kind == "start", "shared dep lost its eager kind")
end)

test("startup: init can require an eager local plugin's module", function()
	local dir = new_dir("init-local-require")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.init_local_require_loaded = true\n")
	write(vim.fs.joinpath(dir, "lua/initlocalmod.lua"), "return { value = 'ok' }\n")
	run_child(
		"init-local-require",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'init-local-require', init = function() vim.g.init_local_require = require('initlocalmod').value end },"):format(
				dir
			),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.init_local_require == 'ok', 'init require ' .. tostring(vim.g.init_local_require))",
			"assert(vim.g.init_local_require_loaded == true, 'plugin files not sourced')",
		}, "\n")
	)
end)

test("startup: disabled plugin installs no trigger handlers or maps", function()
	local dir = new_dir("disabled-routes")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.disabled_routes_loaded = true\n")
	write(vim.fs.joinpath(dir, "lua/disabledmod.lua"), "return { value = 'bad' }\n")
	run_child(
		"disabled-routes",
		table.concat({
			("yap.setup({ { dir = %q, name = 'disabled-routes', cond = function() return false end,"):format(dir),
			"  event = 'User DisabledRoute', cmd = 'DisabledRouteCmd', ft = 'disabledrouteft', keys = { '<F7>' }, module = 'disabledmod' } })",
		}, "\n"),
		table.concat({
			"vim.api.nvim_exec_autocmds('User', { pattern = 'DisabledRoute' })",
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':DisabledRouteCmd') == 0, 'disabled command stub installed')",
			"assert(vim.fn.maparg('<F7>', 'n') == '', 'disabled key map installed')",
			"vim.bo.filetype = 'disabledrouteft'",
			"assert(not pcall(require, 'disabledmod'), 'disabled module trigger fired')",
			"assert(vim.g.disabled_routes_loaded == nil, 'disabled plugin loaded')",
		}, "\n")
	)
end)

test("startup: shared after dependency is configured before an eager dependent", function()
	local dep = new_dir("shared-after-dep")
	local parent = new_dir("shared-after-parent")
	write(vim.fs.joinpath(dep, "plugin/plugin.lua"), "vim.g.shared_after_plugin = (vim.g.shared_after_plugin or 0) + 1\n")
	write(
		vim.fs.joinpath(parent, "plugin/plugin.lua"),
		"vim.g.shared_after_parent = (vim.g.shared_after_parent or 0) + 1\n"
	)
	run_child(
		"shared-after-order",
		table.concat({
			"vim.cmd('enew | setfiletype sharedafterft')",
			"yap.setup({",
			("  { dir = %q, name = 'shared-after-dep', ft = 'sharedafterft', config = function() vim.g.shared_after_order = 'D' end },"):format(
				dep
			),
			("  { dir = %q, name = 'shared-after-parent', after = { 'shared-after-dep' }, config = function() vim.g.shared_after_order = (vim.g.shared_after_order or '') .. 'P' end },"):format(
				parent
			),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.shared_after_plugin == 1, 'ft dep plugin count ' .. tostring(vim.g.shared_after_plugin))",
			"assert(vim.g.shared_after_parent == 1, 'eager parent plugin count ' .. tostring(vim.g.shared_after_parent))",
			"assert(vim.g.shared_after_order == 'DP', 'config order ' .. tostring(vim.g.shared_after_order))",
		}, "\n")
	)
end)

test("startup: event replay skips pre-existing groups and reaches new ones once", function()
	local dir = new_dir("event-replay-groups")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.event_replay_loaded = (vim.g.event_replay_loaded or 0) + 1",
			"local g = vim.api.nvim_create_augroup('YapNewReplayGroup', { clear = true })",
			"vim.api.nvim_create_autocmd('User', { group = g, pattern = 'YapReplayEvent', callback = function(ev)",
			"  vim.g.event_replay_new = (vim.g.event_replay_new or 0) + 1",
			"  vim.g.event_replay_data = ev.data",
			"end })",
		}, "\n")
	)
	run_child(
		"event-replay-groups",
		table.concat({
			"local eg = vim.api.nvim_create_augroup('YapExistingReplayGroup', { clear = true })",
			"vim.api.nvim_create_autocmd('User', { group = eg, pattern = 'YapReplayEvent', callback = function()",
			"  vim.g.event_replay_existing = (vim.g.event_replay_existing or 0) + 1",
			"end })",
			("yap.setup({ { dir = %q, name = 'event-replay-groups', event = 'User YapReplayEvent' } })"):format(dir),
		}, "\n"),
		table.concat({
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapReplayEvent', data = { x = 7 } })",
			"assert(vim.g.event_replay_loaded == 1, 'plugin count ' .. tostring(vim.g.event_replay_loaded))",
			"assert(vim.g.event_replay_existing == 1, 'pre-existing handler count ' .. tostring(vim.g.event_replay_existing))",
			"assert(vim.g.event_replay_new == 1, 'new handler count ' .. tostring(vim.g.event_replay_new))",
			"assert(vim.g.event_replay_data and vim.g.event_replay_data.x == 7, 'event data lost')",
		}, "\n")
	)
end)

test("startup: top-level dependency of a lazy plugin loads at startup", function()
	local parent = new_dir("topdep-parent")
	local dep = new_dir("topdep-dep")
	write(vim.fs.joinpath(parent, "plugin/parent.lua"), "vim.g.topdep_parent = true\n")
	write(vim.fs.joinpath(dep, "plugin/dep.lua"), "vim.g.topdep_dep = true\n")
	run_child(
		"topdep-startup",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'topdep-parent', event = 'User Topdep', dependencies = { 'topdep-dep' } },"):format(
				parent
			),
			("  { dir = %q, name = 'topdep-dep' },"):format(dep),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.topdep_parent == nil, 'lazy parent loaded early')",
			"assert(vim.g.topdep_dep == true, 'top-level dependency did not load at startup')",
		}, "\n")
	)
end)

test("startup: local eager dependencies source before their dependent", function()
	local dep = new_dir("local-dep")
	local parent = new_dir("local-parent")
	write(vim.fs.joinpath(dep, "plugin/dep.lua"), "vim.g.local_dep_order = (vim.g.local_dep_order or '') .. 'D'\n")
	write(vim.fs.joinpath(parent, "plugin/parent.lua"), "vim.g.local_dep_order = (vim.g.local_dep_order or '') .. 'P'\n")
	run_child(
		"local-dep-order",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'local-parent', dependencies = { { dir = %q, name = 'local-dep', config = function(p) vim.g.local_dep_plugin_lazy = p.lazy end } } },"):format(
				parent,
				dep
			),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.local_dep_order == 'DP', 'source order ' .. tostring(vim.g.local_dep_order))",
			"assert(vim.g.local_dep_plugin_lazy == true, 'inline dep plugin.lazy ' .. tostring(vim.g.local_dep_plugin_lazy))",
		}, "\n")
	)
end)

test("startup: local dir loads after/ runtime files in native packadd order", function()
	local dir = new_dir("local-after-order")
	write(vim.fs.joinpath(dir, "ftplugin/yap-after-ft.lua"), "vim.g.ft_order = (vim.g.ft_order or '') .. 'base;'\n")
	write(
		vim.fs.joinpath(dir, "after/ftplugin/yap-after-ft.lua"),
		"vim.g.ft_order = (vim.g.ft_order or '') .. 'after;'\n"
	)
	run_child(
		"local-after-order",
		("yap.setup({ { dir = %q, name = 'local-after-order' } })"):format(dir),
		table.concat({
			"vim.cmd('enew | setfiletype yap-after-ft')",
			"assert(vim.g.ft_order == 'base;after;', 'ftplugin order ' .. tostring(vim.g.ft_order))",
		}, "\n")
	)
end)

test("startup: lazy local plugin activation adds its after/ directory to runtimepath", function()
	local dir = new_dir("local-after-lazy")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.lazy_local_plugin = (vim.g.lazy_local_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapLocalAfterCmd', function() vim.g.lazy_local_ran = true end, { force = true })",
		}, "\n")
	)
	write(vim.fs.joinpath(dir, "after/plugin/plugin.lua"), "vim.g.lazy_local_after = (vim.g.lazy_local_after or 0) + 1\n")
	write(vim.fs.joinpath(dir, "ftplugin/yap-after-ft.lua"), "vim.g.ft_order = (vim.g.ft_order or '') .. 'base;'\n")
	write(
		vim.fs.joinpath(dir, "after/ftplugin/yap-after-ft.lua"),
		"vim.g.ft_order = (vim.g.ft_order or '') .. 'after;'\n"
	)
	run_child(
		"local-after-lazy",
		("yap.setup({ { dir = %q, name = 'local-after-lazy', cmd = 'YapLocalAfterCmd' } })"):format(dir),
		table.concat({
			"assert(vim.g.lazy_local_plugin == nil, 'lazy local plugin loaded before its command')",
			"vim.cmd('YapLocalAfterCmd')",
			"assert(vim.g.lazy_local_plugin == 1, 'plugin count ' .. tostring(vim.g.lazy_local_plugin))",
			"assert(vim.g.lazy_local_after == 1, 'after/plugin count ' .. tostring(vim.g.lazy_local_after))",
			"assert(vim.g.lazy_local_ran == true, 'command did not run')",
			"vim.cmd('enew | setfiletype yap-after-ft')",
			"assert(vim.g.ft_order == 'base;after;', 'ftplugin order ' .. tostring(vim.g.ft_order))",
		}, "\n")
	)
end)

test("startup: deferred local dirs keep priority, dependency and after/ runtimepath order", function()
	local function batch_dir(label, order)
		local dir = new_dir(label)
		write(
			vim.fs.joinpath(dir, "plugin/plugin.lua"),
			("vim.g.batch_order = (vim.g.batch_order or '') .. %q\n"):format(order)
		)
		return dir
	end
	local dep = batch_dir("batch-dep", "D")
	local parent = batch_dir("batch-parent", "P")
	local high = batch_dir("batch-high", "H")
	local mid = batch_dir("batch-mid", "M")
	local low = batch_dir("batch-low", "L")
	for _, dir in ipairs({ dep, parent, high }) do
		vim.fn.mkdir(vim.fs.joinpath(dir, "after"), "p")
	end
	local expected_prefix = table.concat({
		dep,
		dep .. "/after",
		parent,
		parent .. "/after",
		high,
		high .. "/after",
		mid,
		low,
	}, ",")
	run_child(
		"local-batch-order",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'batch-low', priority = 10 },"):format(low),
			("  { dir = %q, name = 'batch-mid', priority = 30 },"):format(mid),
			("  { dir = %q, name = 'batch-high', priority = 50 },"):format(high),
			("  { dir = %q, name = 'batch-parent', priority = 70, dependencies = { { dir = %q, name = 'batch-dep' } } },"):format(
				parent,
				dep
			),
			"})",
			"vim.g.rtp_after_setup = vim.o.runtimepath",
		}, "\n"),
		table.concat({
			"assert(vim.g.batch_order == 'DPHML', 'source order ' .. tostring(vim.g.batch_order))",
			("local expected = %q"):format(expected_prefix),
			"assert(",
			"  vim.g.rtp_after_setup:sub(1, #expected) == expected,",
			"  'rtp prefix ' .. vim.g.rtp_after_setup",
			")",
		}, "\n")
	)
end)

test("startup: deferred local rtp batching keeps existing entries and trailing commas", function()
	local existing = new_dir("batch-existing")
	local added = new_dir("batch-added")
	vim.fn.mkdir(vim.fs.joinpath(added, "after"), "p")
	run_child(
		"local-batch-rtp-existing",
		table.concat({
			("vim.opt.rtp:append(%q)"):format(ROOT .. "/after"),
			("vim.o.runtimepath = %q .. ',' .. vim.o.runtimepath .. ','"):format(existing),
			"local before_rtp = vim.o.runtimepath",
			("yap.setup({ { dir = %q, name = 'batch-existing', priority = 100 }, { dir = %q, name = 'batch-added' } })"):format(
				existing,
				added
			),
			"vim.g.rtp_before_setup = before_rtp",
			"vim.g.rtp_after_setup = vim.o.runtimepath",
		}, "\n"),
		table.concat({
			("local prefix = %q"):format(added .. "," .. added .. "/after"),
			"local expected = prefix .. ',' .. vim.g.rtp_before_setup",
			"assert(vim.g.rtp_after_setup == expected, 'rtp ' .. vim.g.rtp_after_setup)",
			"assert(vim.g.rtp_after_setup:sub(-1) == ',', 'trailing comma lost')",
		}, "\n")
	)
end)

test("startup: init receives opts, main, pkg and identity from the spec", function()
	local dir = new_dir("init-view")
	local dep = new_dir("init-view-dep")
	run_child(
		"init-view",
		table.concat({
			("yap.setup({ { dir = %q, name = 'init-view', lazy = true, opts = { x = 7 }, main = 'init-view-main',"):format(
				dir
			),
			("  event = 'User InitView', cmd = 'InitViewCmd', ft = 'lua', keys = { '<F9>' }, dependencies = { { dir = %q, name = 'init-dep' } },"):format(
				dep
			),
			"  init = function(p)",
			"    vim.g.init_view = { name = p.name, dir = p.dir, lazy = p.lazy, x = p.opts and p.opts.x, main = p.main, pkg = p.pkg,",
			"      event = p.event, cmd = p.cmd, ft = p.ft, key = p.keys and p.keys[1], dep = p.dependencies and p.dependencies[1],",
			"      config = p.config, init = type(p.init) }",
			"  end } })",
		}, "\n"),
		table.concat({
			"local v = vim.g.init_view or {}",
			"assert(v.name == 'init-view', 'name ' .. tostring(v.name))",
			("assert(v.dir == %q, 'dir ' .. tostring(v.dir))"):format(dir),
			"assert(v.lazy == true, 'lazy ' .. tostring(v.lazy))",
			"assert(v.x == 7, 'opts ' .. tostring(v.x))",
			"assert(v.main == 'init-view-main', 'main ' .. tostring(v.main))",
			"assert(v.pkg == nil, 'local dir pkg ' .. tostring(v.pkg))",
			"assert(v.event == 'User InitView', 'event ' .. tostring(v.event))",
			"assert(v.cmd == 'InitViewCmd', 'cmd ' .. tostring(v.cmd))",
			"assert(v.ft == 'lua', 'ft ' .. tostring(v.ft))",
			"assert(v.key == '<F9>', 'key ' .. tostring(v.key))",
			"assert(v.dep == 'init-dep', 'dep ' .. tostring(v.dep))",
			"assert(v.config == nil, 'raw config should stay nil with opts')",
			"assert(v.init == 'function', 'init ' .. tostring(v.init))",
		}, "\n")
	)
end)

test("startup: config receives the loaded plugin table with spec fields", function()
	local dir = new_dir("config-view")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "-- config-view\n")
	run_child(
		"config-view",
		table.concat({
			("yap.setup({ { dir = %q, name = 'config-view', priority = 77, silent = true, opts = { x = 9 }, config = function(p, opts)"):format(
				dir
			),
			"  vim.g.config_view = { name = p.name, dir = p.dir, lazy = p.lazy, priority = p.priority, silent = p.silent, x = p.opts and p.opts.x, arg = opts.x, pkg = p.pkg }",
			"end } })",
		}, "\n"),
		table.concat({
			"local v = vim.g.config_view or {}",
			"assert(v.name == 'config-view', 'name ' .. tostring(v.name))",
			("assert(v.dir == %q, 'dir ' .. tostring(v.dir))"):format(dir),
			"assert(v.lazy == false, 'lazy ' .. tostring(v.lazy))",
			"assert(v.priority == 77, 'priority ' .. tostring(v.priority))",
			"assert(v.silent == true, 'silent ' .. tostring(v.silent))",
			"assert(v.x == 9 and v.arg == 9, 'opts ' .. tostring(v.x) .. '/' .. tostring(v.arg))",
			"assert(v.pkg == nil, 'local dir pkg ' .. tostring(v.pkg))",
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

test("startup: eager config sees plugin/ before startup argv directory and file buffers", function()
	local dir = new_dir("argv-eager-config")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.argv_eager_plugin = (vim.g.argv_eager_plugin or 0) + 1",
			"vim.g.argv_eager_order = (vim.g.argv_eager_order or '') .. 'p'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(dir, "after/plugin/plugin.lua"),
		table.concat({
			"vim.g.argv_eager_after = (vim.g.argv_eager_after or 0) + 1",
			"vim.g.argv_eager_order = (vim.g.argv_eager_order or '') .. 'a'",
		}, "\n")
	)
	local setup = table.concat({
		("yap.setup({ { dir = %q, name = 'argv-eager', config = function()"):format(dir),
		"  vim.g.argv_eager_config = (vim.g.argv_eager_config or 0) + 1",
		"  vim.g.argv_eager_config_saw_plugin = vim.g.argv_eager_plugin",
		"  vim.g.argv_eager_config_saw_after = vim.g.argv_eager_after",
		"  vim.g.argv_eager_order = (vim.g.argv_eager_order or '') .. 'c'",
		"  vim.api.nvim_create_autocmd('BufEnter', { callback = function() vim.g.argv_eager_bufenter = (vim.g.argv_eager_bufenter or 0) + 1 end })",
		"  vim.api.nvim_create_autocmd('BufReadPost', { callback = function() vim.g.argv_eager_bufreadpost = (vim.g.argv_eager_bufreadpost or 0) + 1 end })",
		"end } })",
	}, "\n")
	local body = table.concat({
		"assert(vim.g.argv_eager_config == 1, 'config count ' .. tostring(vim.g.argv_eager_config))",
		"assert(vim.g.argv_eager_config_saw_plugin == 1, 'config ran before plugin/: ' .. tostring(vim.g.argv_eager_config_saw_plugin))",
		"assert(vim.g.argv_eager_config_saw_after == 1, 'config ran before after/plugin/: ' .. tostring(vim.g.argv_eager_config_saw_after))",
		"assert(vim.g.argv_eager_order == 'pac', 'order ' .. tostring(vim.g.argv_eager_order))",
		"assert(vim.g.argv_eager_plugin == 1, 'plugin count ' .. tostring(vim.g.argv_eager_plugin))",
		"assert(vim.g.argv_eager_after == 1, 'after count ' .. tostring(vim.g.argv_eager_after))",
		"assert((vim.g.argv_eager_bufenter or 0) >= 1, 'config BufEnter handler did not see startup buffer')",
	}, "\n")
	local startup_dir = new_dir("argv-eager-startup-dir")
	run_child("argv-eager-dir", setup, body, { startup_dir })
	local target = vim.fs.joinpath(TMP, "argv-eager-startup-file.txt")
	write(target, "startup file\n")
	run_child(
		"argv-eager-file",
		setup,
		body .. "\nassert((vim.g.argv_eager_bufreadpost or 0) >= 1, 'config BufReadPost handler did not see startup file')",
		{ target }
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

test("startup takeover: local eager plugins use per-plugin order, priority and dependency order", function()
	local function order_dir(label, marker, priority, with_ftdetect)
		local dir = new_dir(label)
		write(
			vim.fs.joinpath(dir, "plugin/plugin.lua"),
			("vim.g.takeover_seq = (vim.g.takeover_seq or '') .. %q\n"):format(marker .. "p")
		)
		if with_ftdetect then
			write(
				vim.fs.joinpath(dir, "ftdetect/ft.lua"),
				("vim.g.takeover_seq = (vim.g.takeover_seq or '') .. %q\n"):format(marker .. "f")
			)
		end
		write(
			vim.fs.joinpath(dir, "after/plugin/after.lua"),
			("vim.g.takeover_seq = (vim.g.takeover_seq or '') .. %q\n"):format(marker .. "a")
		)
		return dir, priority
	end
	local dep = order_dir("takeover-local-dep", "D", nil, true)
	local parent = order_dir("takeover-local-parent", "P", 70, true)
	local high = order_dir("takeover-local-high", "H", 80, false)
	local low = order_dir("takeover-local-low", "L", 10, false)
	local disabled = order_dir("takeover-local-disabled", "X", nil, false)
	local function config(marker)
		return ("function() vim.g.takeover_seq = (vim.g.takeover_seq or '') .. %q; vim.g.takeover_config_did_enter = vim.v.vim_did_enter end"):format(
			marker .. "c"
		)
	end
	run_child(
		"takeover-local-order",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'takeover-local-low', priority = 10, config = %s },"):format(low, config("L")),
			("  { dir = %q, name = 'takeover-local-high', priority = 80, config = %s },"):format(high, config("H")),
			("  { dir = %q, name = 'takeover-local-parent', priority = 70, dependencies = { { dir = %q, name = 'takeover-local-dep', config = %s } }, config = %s },"):format(
				parent,
				dep,
				config("D"),
				config("P")
			),
			("  { dir = %q, name = 'takeover-local-disabled', cond = false, config = %s },"):format(disabled, config("X")),
			"}, { startup_takeover = true })",
			"vim.g.takeover_after_setup = vim.g.takeover_seq",
			"assert(vim.go.loadplugins == false, 'startup_takeover did not disable loadplugins')",
			"local before_reload = vim.g.takeover_seq",
			"yap.reload()",
			"assert(vim.g.takeover_seq == before_reload, 'reload re-sourced eager plugins: ' .. tostring(vim.g.takeover_seq))",
		}, "\n"),
		table.concat({
			"assert(",
			"  vim.g.takeover_seq == 'HpHcHaDpDfDcDaPpPfPcPaLpLcLa',",
			"  'takeover order ' .. tostring(vim.g.takeover_seq)",
			")",
			"assert(vim.g.takeover_after_setup == vim.g.takeover_seq, 'eager load did not finish inside setup()')",
			"assert(vim.g.takeover_config_did_enter == 0, 'config ran at VimEnter')",
			"assert(vim.g.takeover_seq:find('X', 1, true) == nil, 'disabled local plugin sourced')",
		}, "\n")
	)
end)

test("startup takeover: managed start packages use dependency order and skip disabled packages", function()
	local dep_repo = make_marker_repo("takeover-managed-dep", "D")
	local parent_repo = make_marker_repo("takeover-managed-parent", "P")
	local disabled_repo = make_marker_repo("takeover-managed-disabled", "X")
	local pack_dir = vim.fs.joinpath(new_dir("pack-takeover-managed"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. dep_repo, name = "zdep" },
		{ url = "file://" .. parent_repo, name = "aparent", dependencies = { "zdep" } },
		{ url = "file://" .. disabled_repo, name = "disabled" },
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 3 and #report.failed == 0, vim.inspect(report))
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/zdep")) == 1, "dep not installed in start/")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/aparent")) == 1, "parent not installed in start/")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/disabled")) == 1, "disabled not installed in start/")

	run_child(
		"takeover-managed-order",
		table.concat({
			"yap.setup({",
			("  { url = 'file://%s', name = 'aparent', dependencies = { 'zdep' }, config = function() vim.g.takeover_seq = (vim.g.takeover_seq or '') .. 'Pc' end },"):format(
				parent_repo
			),
			("  { url = 'file://%s', name = 'zdep', config = function() vim.g.takeover_seq = (vim.g.takeover_seq or '') .. 'Dc' end },"):format(
				dep_repo
			),
			("  { url = 'file://%s', name = 'disabled', cond = false, config = function() vim.g.takeover_disabled_config = true end },"):format(
				disabled_repo
			),
			("}, { pack_dir = %q, startup_takeover = true })"):format(pack_dir),
			"vim.g.takeover_after_setup = vim.g.takeover_seq",
		}, "\n"),
		table.concat({
			"assert(",
			"  vim.g.takeover_seq == 'DpDcDaPpPcPa',",
			"  'managed takeover order ' .. tostring(vim.g.takeover_seq)",
			")",
			"assert(vim.g.takeover_after_setup == vim.g.takeover_seq, 'managed load did not finish inside setup()')",
			"assert(vim.g.takeover_disabled_config == nil, 'disabled config ran')",
			"assert(vim.go.loadplugins == false, 'loadplugins stayed on')",
		}, "\n")
	)
end)

test("startup takeover: lazy trigger and opts/config=true use per-plugin order", function()
	local lazy_dir = new_dir("takeover-lazy-cmd")
	write(
		vim.fs.joinpath(lazy_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.takeover_lazy_seq = (vim.g.takeover_lazy_seq or '') .. 'p'",
			"vim.api.nvim_create_user_command('TakeoverLazyCmd', function() vim.g.takeover_lazy_ran = true end, { force = true })",
		}, "\n")
	)
	write(
		vim.fs.joinpath(lazy_dir, "after/plugin/after.lua"),
		"vim.g.takeover_lazy_seq = (vim.g.takeover_lazy_seq or '') .. 'a'\n"
	)
	local opts_dir = new_dir("takeover-opts-main")
	write(vim.fs.joinpath(opts_dir, "plugin/plugin.lua"), "vim.g.takeover_opts_seq = 'p'\n")
	write(
		vim.fs.joinpath(opts_dir, "after/plugin/after.lua"),
		"vim.g.takeover_opts_seq = vim.g.takeover_opts_seq .. 'a'\n"
	)
	write(
		vim.fs.joinpath(opts_dir, "lua/optsmod.lua"),
		"return { setup = function(opts) vim.g.takeover_opts_value = opts.value; vim.g.takeover_opts_saw = vim.g.takeover_opts_seq end }\n"
	)
	run_child(
		"takeover-lazy-opts",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'takeover-lazy-cmd', cmd = 'TakeoverLazyCmd', config = function() vim.g.takeover_lazy_seq = (vim.g.takeover_lazy_seq or '') .. 'c'; vim.g.takeover_lazy_config_saw = vim.g.takeover_lazy_seq end },"):format(
				lazy_dir
			),
			("  { dir = %q, name = 'optsmod', opts = { value = 'ok' } },"):format(opts_dir),
			"}, { startup_takeover = true })",
			"assert(vim.g.takeover_lazy_seq == nil, 'lazy plugin loaded at startup')",
		}, "\n"),
		table.concat({
			"assert(vim.g.takeover_lazy_seq == nil, 'lazy plugin loaded before trigger')",
			"assert(vim.g.takeover_opts_value == 'ok', 'config=true opts not passed: ' .. tostring(vim.g.takeover_opts_value))",
			"assert(vim.g.takeover_opts_saw == 'p', 'opts config saw after/plugin: ' .. tostring(vim.g.takeover_opts_saw))",
			"assert(vim.g.takeover_opts_seq == 'pa', 'opts plugin order ' .. tostring(vim.g.takeover_opts_seq))",
			"vim.cmd('TakeoverLazyCmd')",
			"assert(vim.g.takeover_lazy_ran == true, 'lazy command did not run')",
			"assert(vim.g.takeover_lazy_seq == 'pca', 'lazy order ' .. tostring(vim.g.takeover_lazy_seq))",
			"assert(vim.g.takeover_lazy_config_saw == 'pc', 'lazy config saw ' .. tostring(vim.g.takeover_lazy_config_saw))",
		}, "\n")
	)
end)

test("startup takeover: special-character local and managed paths load per plugin once", function()
	local special_root = vim.fs.joinpath(new_dir("takeover-special-root"), "pack,weird$HOME[]{}")
	local special_pack_dir = special_root .. "/pack/yap"
	local repo = make_marker_repo("takeover-special-managed-src", "M")
	yap.setup({
		{ url = "file://" .. repo, name = "takeover-managed-special" },
	}, setup_opts(special_pack_dir))
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))

	local local_dir = special_root .. "/local-plugin"
	write(vim.fs.joinpath(local_dir, "plugin/plugin.lua"), "vim.g.takeover_seq = (vim.g.takeover_seq or '') .. 'Lp'\n")
	write(
		vim.fs.joinpath(local_dir, "after/plugin/after.lua"),
		"vim.g.takeover_seq = (vim.g.takeover_seq or '') .. 'La'\n"
	)
	write(vim.fs.joinpath(local_dir, "lua/speciallocalmod.lua"), "return { value = 'local-ok' }\n")
	run_child(
		"takeover-special",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'takeover-local-special', config = function() vim.g.takeover_seq = (vim.g.takeover_seq or '') .. 'Lc'; vim.g.takeover_local_mod = require('speciallocalmod').value end },"):format(
				local_dir
			),
			("  { url = 'file://%s', name = 'takeover-managed-special', config = function() vim.g.takeover_seq = (vim.g.takeover_seq or '') .. 'Mc'; vim.g.takeover_managed_mod = require('specialmanagedmod').value end },"):format(
				repo
			),
			("}, { pack_dir = %q, startup_takeover = true })"):format(special_pack_dir),
		}, "\n"),
		table.concat({
			"assert(vim.g.takeover_seq == 'LpLcLaMpMcMa', 'special order ' .. tostring(vim.g.takeover_seq))",
			"assert(vim.g.takeover_local_mod == 'local-ok', 'local module ' .. tostring(vim.g.takeover_local_mod))",
			"assert(vim.g.takeover_managed_mod == 'M', 'managed module ' .. tostring(vim.g.takeover_managed_mod))",
		}, "\n")
	)
end)

test("startup takeover: failed setup restores loadplugins and options", function()
	local dir = new_dir("takeover-rollback")
	local pack = vim.fs.joinpath(new_dir("pack-takeover-rollback"), "pack", "yap")
	run_child(
		"takeover-rollback",
		"",
		table.concat({
			"local old_rtp = vim.o.runtimepath",
			"local old_packpath = vim.o.packpath",
			"local old_loadplugins = vim.go.loadplugins",
			("local ok, err = pcall(yap.setup, { { dir = %q, name = 'takeover-bad', keys = { { '<F6>', rhs = '<Nop>', replace_keycodes = true } } } }, { pack_dir = %q, startup_takeover = true })"):format(
				dir,
				pack
			),
			"assert(not ok, 'late takeover plan failure accepted')",
			"assert(tostring(err):find('load plan', 1, true), tostring(err))",
			"assert(vim.go.loadplugins == old_loadplugins, 'failed takeover setup changed loadplugins')",
			"assert(vim.o.runtimepath == old_rtp, 'failed takeover setup changed runtimepath')",
			"assert(vim.o.packpath == old_packpath, 'failed takeover setup changed packpath')",
			"assert(yap.get_compiled() == nil, 'failed takeover setup installed a plan')",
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

test("startup: managed start dependencies keep native scan order (documented limitation)", function()
	local dep =
		make_plugin_repo("managed-start-dep", "vim.g.managed_start_order = (vim.g.managed_start_order or '') .. 'D'\n")
	local parent =
		make_plugin_repo("managed-start-parent", "vim.g.managed_start_order = (vim.g.managed_start_order or '') .. 'P'\n")
	local pack_dir = vim.fs.joinpath(new_dir("pack-managed-start-order"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. parent, name = "aparent", dependencies = { "zdep" } },
		{ url = "file://" .. dep, name = "zdep" },
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 2 and #report.failed == 0, vim.inspect(report))
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/aparent")) == 1, "parent not installed in start/")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/zdep")) == 1, "dep not installed in start/")

	run_child(
		"managed-start-order",
		table.concat({
			"yap.setup({",
			("  { url = 'file://%s', name = 'aparent', dependencies = { 'zdep' }, config = function() vim.g.managed_start_config = (vim.g.managed_start_config or '') .. 'P' end },"):format(
				parent
			),
			("  { url = 'file://%s', name = 'zdep', config = function() vim.g.managed_start_config = (vim.g.managed_start_config or '') .. 'D' end },"):format(
				dep
			),
			("}, { pack_dir = %q })"):format(pack_dir),
		}, "\n"),
		table.concat({
			"local c = yap.get_compiled()",
			"assert(c.registry.aparent.pack_kind == 'start' and c.registry.zdep.pack_kind == 'start', 'eager dep lost start/')",
			-- Documented limitation: managed start packages are sourced by Neovim's native scan in name order, not
			-- dependency order. yap still runs config hooks dependency-first.
			"assert(vim.g.managed_start_order == 'PD', 'native scan order ' .. tostring(vim.g.managed_start_order))",
			"assert(vim.g.managed_start_config == 'DP', 'config order ' .. tostring(vim.g.managed_start_config))",
		}, "\n")
	)
end)

test("startup: disabled managed start package still sourced natively (documented limitation)", function()
	local cond_repo = make_plugin_repo("managed-disabled-cond", "vim.g.managed_disabled_cond = true\n")
	local enabled_repo = make_plugin_repo("managed-disabled-enabled", "vim.g.managed_disabled_enabled = true\n")
	local pack_dir = vim.fs.joinpath(new_dir("pack-disabled-managed-start"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. cond_repo, name = "disabled-cond" },
		{ url = "file://" .. enabled_repo, name = "disabled-enabled" },
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 2 and #report.failed == 0, vim.inspect(report))
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/disabled-cond")) == 1, "cond package not in start/")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/disabled-enabled")) == 1, "enabled package not in start/")

	run_child(
		"disabled-managed-start",
		table.concat({
			"yap.setup({",
			("  { url = 'file://%s', name = 'disabled-cond', cond = false, config = function() vim.g.disabled_cond_config = true end },"):format(
				cond_repo
			),
			("  { url = 'file://%s', name = 'disabled-enabled', enabled = false, config = function() vim.g.disabled_enabled_config = true end },"):format(
				enabled_repo
			),
			("}, { pack_dir = %q })"):format(pack_dir),
		}, "\n"),
		table.concat({
			"local c = yap.get_compiled()",
			"assert(c.cond_ok['disabled-cond'] == false and c.enabled_ok['disabled-enabled'] == false, 'disabled verdict missing')",
			"assert(vim.g.disabled_cond_config == nil and vim.g.disabled_enabled_config == nil, 'disabled config ran')",
			-- Documented limitation: Neovim's native start scan does not consult yap's enabled/cond verdicts, so an
			-- already-installed package under start/ is still sourced.
			"assert(vim.g.managed_disabled_cond == true, 'native start scan skipped cond=false package')",
			"assert(vim.g.managed_disabled_enabled == true, 'native start scan skipped enabled=false package')",
		}, "\n")
	)
end)

test("extras: setup() registers no command; yap.extras.setup() registers :Yap once by default", function()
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
			"local api = require('yap')",
			"local calls = {}",
			"api.status = function() calls[#calls + 1] = 'status'; return { plugins = {}, summary = {} } end",
			"api.sync = function() calls[#calls + 1] = 'sync'; return { installed = {} } end",
			"api.update = function(names) calls[#calls + 1] = 'update:' .. table.concat(names or {}, ','); return { updated = {} } end",
			"api.clean = function() calls[#calls + 1] = 'clean'; return { removed = {} } end",
			"api.reload = function() calls[#calls + 1] = 'reload'; return { diagnostics = {} } end",
			"require('yap.extras').setup({ use_command = false })",
			"assert(vim.fn.exists(':Yap') == 0, 'use_command=false must skip :Yap')",
			"require('yap.extras').setup()",
			"require('yap.extras').setup({ use_command = true })",
			"assert(vim.fn.exists(':Yap') == 2, ':Yap registered after extras.setup()')",
			"local ok, err = pcall(require('yap.extras').setup, { use_command = 'yes' })",
			"assert(not ok and tostring(err):find('use_command', 1, true), 'invalid use_command accepted')",
			-- no subcommand: warns, must not error
			"vim.cmd('Yap')",
			"vim.cmd('Yap status')",
			"vim.cmd('Yap sync')",
			"vim.cmd('Yap update demo')",
			"vim.cmd('Yap clean')",
			"vim.cmd('Yap reload')",
			"assert(table.concat(calls, ',') == 'status,sync,update:demo,clean,reload', 'dispatched: ' .. table.concat(calls, ','))",
		}, "\n")
	)
end)

test("startup: event pattern arrays route each pattern independently", function()
	local dir = new_dir("event-patterns")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.pattern_event_loaded = (vim.g.pattern_event_loaded or 0) + 1\n"
	)
	run_child(
		"event-patterns",
		("yap.setup({ { dir = %q, name = 'event-patterns', event = { { event = 'User', pattern = { 'YapPatOne', 'YapPatTwo' } } } } })"):format(
			dir
		),
		table.concat({
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapPatOther' })",
			"assert(vim.g.pattern_event_loaded == nil, 'unrelated pattern loaded the plugin')",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapPatOne' })",
			"assert(vim.g.pattern_event_loaded == 1, 'matching pattern did not load the plugin')",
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

test("startup: lazy ft trigger sources the local plugin's own ftdetect", function()
	local dir = new_dir("ftdetect-local")
	write(
		vim.fs.joinpath(dir, "ftdetect/plugin.lua"),
		"vim.filetype.add({ extension = { yapftlocal = 'yapftlocal' } })\n"
	)
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.ftdetect_local_plugin = (vim.g.ftdetect_local_plugin or 0) + 1\n"
	)
	local target = vim.fs.joinpath(TMP, "ftdetect-local-target.yapftlocal")
	write(target, "x")
	run_child(
		"ftdetect-local",
		("yap.setup({ { dir = %q, name = 'ftdetect-local', ft = 'yapftlocal' } })"):format(dir),
		table.concat({
			"assert(vim.bo.filetype == 'yapftlocal', 'filetype ' .. tostring(vim.bo.filetype))",
			"assert(vim.g.ftdetect_local_plugin == 1, 'plugin count ' .. tostring(vim.g.ftdetect_local_plugin))",
		}, "\n"),
		{ target }
	)
end)

test("startup: lazy ft trigger sources the installed plugin's own ftdetect", function()
	local repo = make_repo("ftdetect-managed", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-ftdetect"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", ft = "yapftmanaged" } }, opts)
	yap.sync()
	write(
		vim.fs.joinpath(pack_dir, "opt/demo/ftdetect/demo.lua"),
		"vim.filetype.add({ extension = { yapftmanaged = 'yapftmanaged' } })\n"
	)
	local target = vim.fs.joinpath(TMP, "ftdetect-managed-target.yapftmanaged")
	write(target, "x")
	run_child(
		"ftdetect-managed",
		("yap.setup({ { url = 'file://%s', name = 'demo', ft = 'yapftmanaged', config = function() vim.g.ftdetect_managed_config = (vim.g.ftdetect_managed_config or 0) + 1 end } }, { pack_dir = %q })"):format(
			repo,
			pack_dir
		),
		table.concat({
			"assert(vim.bo.filetype == 'yapftmanaged', 'filetype ' .. tostring(vim.bo.filetype))",
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.ftdetect_managed_config == 1, 'config count ' .. tostring(vim.g.ftdetect_managed_config))",
		}, "\n"),
		{ target }
	)
end)

test("startup: key trigger replays the key through the active mapping", function()
	local dir = new_dir("keys-replay")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.key_replay_loaded = (vim.g.key_replay_loaded or 0) + 1",
			"vim.keymap.set('n', '<F6>', function() vim.g.key_replay_override = (vim.g.key_replay_override or 0) + 1 end)",
		}, "\n")
	)
	run_child(
		"keys-replay",
		table.concat({
			("yap.setup({ { dir = %q, name = 'keys-replay', keys = {"):format(dir),
			"  { '<F5>', function() vim.g.key_replay_rhs = (vim.g.key_replay_rhs or 0) + 1; return 'ihi' end, expr = true, silent = true },",
			"  { '<F6>', 'ihi', silent = true },",
			"} } })",
		}, "\n"),
		table.concat({
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F5>', true, false, true), 'mx', false)",
			"assert(vim.g.key_replay_loaded == 1, 'plugin count ' .. tostring(vim.g.key_replay_loaded))",
			"assert(vim.g.key_replay_rhs == 1, 'expr rhs count ' .. tostring(vim.g.key_replay_rhs))",
			"assert(vim.api.nvim_get_current_line() == 'hi', 'expr result ' .. vim.inspect(vim.api.nvim_get_current_line()))",
			"local map = vim.fn.maparg('<F5>', 'n', false, true)",
			"assert(map.desc == nil, 'declared rhs kept trigger desc ' .. tostring(map.desc))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'mx', false)",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F6>', true, false, true), 'mx', false)",
			"assert(vim.g.key_replay_loaded == 1, 'second key reloaded plugin')",
			"assert(vim.g.key_replay_override == 1, 'plugin mapping did not take precedence')",
		}, "\n")
	)
end)

test("startup: requiring a lazy plugin's Lua module loads it automatically", function()
	local dir = new_dir("auto-require")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.auto_require_loaded = (vim.g.auto_require_loaded or 0) + 1\n")
	write(vim.fs.joinpath(dir, "lua/autoreqmod/init.lua"), "return { value = 'root' }\n")
	write(vim.fs.joinpath(dir, "lua/autoreqmod/sub.lua"), "return { value = 'sub' }\n")
	local blocked = new_dir("auto-require-blocked")
	write(vim.fs.joinpath(blocked, "plugin/plugin.lua"), "vim.g.auto_require_blocked_loaded = true\n")
	write(vim.fs.joinpath(blocked, "lua/blockedmod.lua"), "return { value = 'blocked' }\n")
	run_child(
		"auto-require",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'auto-require', lazy = true, config = function() vim.g.auto_require_config = (vim.g.auto_require_config or 0) + 1 end },"):format(
				dir
			),
			("  { dir = %q, name = 'auto-require-blocked', lazy = true, module = false },"):format(blocked),
			"})",
		}, "\n"),
		table.concat({
			"local sub = require('autoreqmod.sub')",
			"assert(sub.value == 'sub', 'submodule value ' .. tostring(sub.value))",
			"assert(vim.g.auto_require_loaded == 1, 'plugin count ' .. tostring(vim.g.auto_require_loaded))",
			"assert(vim.g.auto_require_config == 1, 'config count ' .. tostring(vim.g.auto_require_config))",
			"local root = require('autoreqmod')",
			"assert(root.value == 'root', 'root value ' .. tostring(root.value))",
			"assert(vim.g.auto_require_loaded == 1, 'plugin reloaded ' .. tostring(vim.g.auto_require_loaded))",
			"assert(not pcall(require, 'blockedmod'), 'module=false plugin was auto-loaded')",
			"assert(vim.g.auto_require_blocked_loaded == nil, 'module=false plugin files were sourced')",
		}, "\n")
	)
end)

test("startup: auto-require prefers normalized-name and Lua providers", function()
	local named = new_dir("auto-order-named")
	write(vim.fs.joinpath(named, "plugin/plugin.lua"), "vim.g.auto_order_named = (vim.g.auto_order_named or 0) + 1\n")
	write(vim.fs.joinpath(named, "lua/sharedmod.lua"), "return { from = 'named' }\n")
	local other = new_dir("auto-order-other")
	write(vim.fs.joinpath(other, "plugin/plugin.lua"), "vim.g.auto_order_other = (vim.g.auto_order_other or 0) + 1\n")
	write(vim.fs.joinpath(other, "lua/sharedmod.lua"), "return { from = 'other' }\n")
	local bin = new_dir("auto-order-bin")
	write(vim.fs.joinpath(bin, "plugin/plugin.lua"), "vim.g.auto_order_bin = (vim.g.auto_order_bin or 0) + 1\n")
	write(vim.fs.joinpath(bin, "lua/mixedmod.so"), "not a real shared object\n")
	local lua = new_dir("auto-order-lua")
	write(vim.fs.joinpath(lua, "plugin/plugin.lua"), "vim.g.auto_order_lua = (vim.g.auto_order_lua or 0) + 1\n")
	write(vim.fs.joinpath(lua, "lua/mixedmod.lua"), "return { from = 'lua' }\n")
	run_child(
		"auto-require-order",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'aaa-provider', lazy = true },"):format(other),
			("  { dir = %q, name = 'sharedmod.nvim', lazy = true },"):format(named),
			("  { dir = %q, name = 'aaa-bin-provider', lazy = true },"):format(bin),
			("  { dir = %q, name = 'zzz-lua-provider', lazy = true },"):format(lua),
			"})",
		}, "\n"),
		table.concat({
			"local shared = require('sharedmod')",
			"assert(shared.from == 'named', 'normalized-name provider did not win: ' .. tostring(shared.from))",
			"assert(vim.g.auto_order_named == 1, 'named provider plugin not loaded')",
			"assert(vim.g.auto_order_other == nil, 'alphabetical provider was loaded')",
			"local mixed = require('mixedmod')",
			"assert(mixed.from == 'lua', 'Lua provider did not beat binary: ' .. tostring(mixed.from))",
			"assert(vim.g.auto_order_lua == 1, 'Lua provider plugin not loaded')",
			"assert(vim.g.auto_order_bin == nil, 'binary provider was loaded')",
		}, "\n")
	)
end)

test("startup: selecting a lazy plugin's colorscheme loads the plugin", function()
	local dir = new_dir("auto-colorscheme")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.auto_colorscheme_loaded = (vim.g.auto_colorscheme_loaded or 0) + 1\n"
	)
	write(
		vim.fs.joinpath(dir, "colors/autocolorscheme.lua"),
		"vim.g.auto_colorscheme_file = (vim.g.auto_colorscheme_file or 0) + 1\n"
	)
	run_child(
		"auto-colorscheme",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'auto-colorscheme', lazy = true, config = function() vim.g.auto_colorscheme_config = (vim.g.auto_colorscheme_config or 0) + 1 end },"):format(
				dir
			),
			"})",
			"local color_ok, color_err = pcall(vim.cmd, 'colorscheme autocolorscheme')",
			"assert(color_ok, tostring(color_err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.auto_colorscheme_loaded == 1, 'plugin count ' .. tostring(vim.g.auto_colorscheme_loaded))",
			"assert(vim.g.auto_colorscheme_config == 1, 'config count ' .. tostring(vim.g.auto_colorscheme_config))",
			"assert(vim.g.auto_colorscheme_file == 1, 'colorscheme count ' .. tostring(vim.g.auto_colorscheme_file))",
		}, "\n")
	)
end)

test("startup: active runtimepath colorscheme wins over a lazy plugin with the same name", function()
	local active = new_dir("active-colorscheme")
	local lazy = new_dir("lazy-colorscheme")
	write(vim.fs.joinpath(active, "colors/sharedcolor.vim"), "let g:shared_color = 'active'\n")
	write(vim.fs.joinpath(lazy, "colors/sharedcolor.lua"), "vim.g.shared_color = 'lazy'\n")
	write(vim.fs.joinpath(lazy, "plugin/plugin.lua"), "vim.g.shared_color_lazy_loaded = true\n")
	run_child(
		"active-colorscheme",
		table.concat({
			("vim.opt.rtp:prepend(%q)"):format(active),
			"yap.setup({",
			("  { dir = %q, name = 'lazy-colorscheme', lazy = true },"):format(lazy),
			"})",
			"local color_ok, color_err = pcall(vim.cmd, 'colorscheme sharedcolor')",
			"assert(color_ok, tostring(color_err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.shared_color == 'active', 'colorscheme ' .. tostring(vim.g.shared_color))",
			"assert(vim.g.shared_color_lazy_loaded == nil, 'lazy plugin loaded despite active colorscheme')",
		}, "\n")
	)
end)

test("startup: lazy vim colorscheme loads its plugin", function()
	local dir = new_dir("lazy-vim-colorscheme")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.vim_color_loaded = (vim.g.vim_color_loaded or 0) + 1\n")
	write(vim.fs.joinpath(dir, "colors/vimcolor.vim"), "let g:vim_color_file = get(g:, 'vim_color_file', 0) + 1\n")
	run_child(
		"lazy-vim-colorscheme",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'lazy-vim-colorscheme', lazy = true },"):format(dir),
			"})",
			"local color_ok, color_err = pcall(vim.cmd, 'colorscheme vimcolor')",
			"assert(color_ok, tostring(color_err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.vim_color_loaded == 1, 'plugin count ' .. tostring(vim.g.vim_color_loaded))",
			"assert(vim.g.vim_color_file == 1, 'colorscheme count ' .. tostring(vim.g.vim_color_file))",
		}, "\n")
	)
end)

test("startup: managed manifest module/colors indexes work and old manifests fall back", function()
	local function make_managed_repo(label, files)
		local repo = new_dir(label)
		sh({ "git", "init", "-q", "-b", "main" }, repo)
		sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
		sh({ "git", "config", "user.name", "yap tests" }, repo)
		for rel, content in pairs(files) do
			write(vim.fs.joinpath(repo, rel), content)
		end
		sh({ "git", "add", "-A" }, repo)
		sh({ "git", "commit", "-qm", "initial" }, repo)
		return repo
	end
	local module_repo = make_managed_repo("manifest-module-src", {
		["plugin/plugin.lua"] = "vim.g.manifest_module_plugin = (vim.g.manifest_module_plugin or 0) + 1\n",
		["lua/managedauto.lua"] = "return { value = 'managed' }\n",
		["lua/managedauto/sub.lua"] = "return { value = 'managed-sub' }\n",
	})
	local color_repo = make_managed_repo("manifest-color-src", {
		["plugin/plugin.lua"] = "vim.g.manifest_color_plugin = (vim.g.manifest_color_plugin or 0) + 1\n",
		["lua/blockedmanaged.lua"] = "return { value = 'blocked' }\n",
		["colors/managedcolor.lua"] = "vim.g.manifest_color_file = (vim.g.manifest_color_file or 0) + 1\n",
	})
	local pack_dir = vim.fs.joinpath(new_dir("pack-manifest-index"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local manifestlib = require("yap.internal.manifest")
	local manifest_path = manifestlib.path(pack_dir)
	local url_a = "file://" .. module_repo
	local url_b = "file://" .. color_repo
	yap.setup({
		{ url = url_a, name = "managed-module", lazy = true },
		{ url = url_b, name = "managed-color", lazy = true, module = false },
	}, opts)
	local synced = yap.sync()
	assert(#synced.installed == 2 and #synced.failed == 0, vim.inspect(synced))
	local manifest = vim.json.decode(read(manifest_path))
	assert(
		vim.deep_equal(manifest.plugins["managed-module"].modules, { "managedauto", "managedauto.sub" }),
		vim.inspect(manifest.plugins["managed-module"])
	)
	assert(
		vim.deep_equal(manifest.plugins["managed-color"].modules, { "blockedmanaged" }),
		vim.inspect(manifest.plugins["managed-color"])
	)
	assert(
		vim.deep_equal(manifest.plugins["managed-color"].colors, { "managedcolor" }),
		vim.inspect(manifest.plugins["managed-color"])
	)

	local module_setup = ("yap.setup({ { url = %q, name = 'managed-module', lazy = true }, { url = %q, name = 'managed-color', lazy = true, module = false } }, { pack_dir = %q })"):format(
		url_a,
		url_b,
		pack_dir
	)
	local module_body = table.concat({
		"local blocked_ok, blocked_err = pcall(require, 'blockedmanaged')",
		"assert(not blocked_ok and tostring(blocked_err):find('module = false', 1, true), tostring(blocked_err))",
		"assert(vim.g.manifest_color_plugin == nil, 'module=false plugin loaded on blocked require')",
		"local mod = require('managedauto')",
		"assert(mod.value == 'managed', 'module value ' .. tostring(mod.value))",
		"assert(vim.g.manifest_module_plugin == 1, 'module plugin count ' .. tostring(vim.g.manifest_module_plugin))",
		"local sub = require('managedauto.sub')",
		"assert(sub.value == 'managed-sub', 'submodule value ' .. tostring(sub.value))",
		"assert(vim.g.manifest_module_plugin == 1, 'module plugin reloaded')",
	}, "\n")
	local color_pre = table.concat({
		module_setup,
		"local color_ok, color_err = pcall(vim.cmd, 'colorscheme managedcolor')",
		"assert(color_ok, tostring(color_err))",
	}, "\n")
	local color_body = table.concat({
		"assert(vim.g.manifest_color_plugin == 1, 'color plugin count ' .. tostring(vim.g.manifest_color_plugin))",
		"assert(vim.g.manifest_color_file == 1, 'color file count ' .. tostring(vim.g.manifest_color_file))",
	}, "\n")
	local function run_index_children(label)
		run_child(label .. "-module", module_setup, module_body)
		run_child(label .. "-color", color_pre, color_body)
	end
	run_index_children("manifest-plan-index")

	-- Remove the optional index fields to simulate an old version-1 manifest: fs fallback must still work.
	local old_manifest = vim.deepcopy(manifest)
	for _, id in ipairs({ "managed-module", "managed-color" }) do
		old_manifest.plugins[id].modules = nil
		old_manifest.plugins[id].colors = nil
	end
	write(manifest_path, vim.json.encode(old_manifest))
	assert(manifestlib.read(pack_dir) ~= nil, "old-style manifest rewrite was rejected")
	run_index_children("manifest-plan-old-fallback")
end)

test("startup: key triggers detach when another path loads the plugin", function()
	local dir = new_dir("keys-detach")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.key_detach_plugin = (vim.g.key_detach_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapKeyDetach', function() vim.g.key_detach_cmd = true end, { force = true })",
		}, "\n")
	)
	run_child(
		"keys-detach",
		table.concat({
			("yap.setup({ { dir = %q, name = 'keys-detach', cmd = 'YapKeyDetach', keys = {"):format(dir),
			"  '<F7>',",
			"  { '<F8>', rhs = function() vim.g.key_detach_rhs = (vim.g.key_detach_rhs or 0) + 1 end, desc = 'detach rhs' },",
			"} } })",
		}, "\n"),
		table.concat({
			"assert(vim.fn.maparg('<F7>', 'n') ~= '', 'trigger missing before load')",
			"assert(vim.fn.maparg('<F8>', 'n') ~= '', 'rhs trigger missing before load')",
			"vim.cmd('YapKeyDetach')",
			"assert(vim.g.key_detach_plugin == 1, 'plugin not loaded')",
			"assert(vim.fn.maparg('<F7>', 'n') == '', 'no-rhs key trigger remained installed')",
			"assert(vim.fn.maparg('<F8>', 'n') ~= '', 'declared rhs mapping disappeared')",
			"local map = vim.fn.maparg('<F8>', 'n', false, true)",
			"assert(map.desc == 'detach rhs', 'rhs desc ' .. tostring(map.desc))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F8>', true, false, true), 'mx', false)",
			"assert(vim.g.key_detach_rhs == 1, 'rhs count ' .. tostring(vim.g.key_detach_rhs))",
			"assert(vim.g.key_detach_plugin == 1, 'rhs press reloaded plugin')",
		}, "\n")
	)
end)

test("startup: loading a plugin removes its command stubs before sourcing", function()
	local dir = new_dir("cmd-stub-detach")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.cmd_stub_loaded = (vim.g.cmd_stub_loaded or 0) + 1",
			"if vim.fn.exists(':YapCmdStubDetach') == 0 then",
			"  vim.g.cmd_stub_defined = 1",
			"  vim.api.nvim_create_user_command('YapCmdStubDetach', function() vim.g.cmd_stub_ran = true end, {})",
			"end",
		}, "\n")
	)
	run_child(
		"cmd-stub-detach",
		table.concat({
			("yap.setup({ { dir = %q, name = 'cmd-stub-detach', cmd = 'YapCmdStubDetach', event = 'User YapCmdStubDetachLoad' } } )"):format(
				dir
			),
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':YapCmdStubDetach') == 2, 'command stub was not installed')",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapCmdStubDetachLoad' })",
		}, "\n"),
		table.concat({
			"assert(vim.g.cmd_stub_loaded == 1, 'plugin not loaded')",
			"assert(vim.g.cmd_stub_defined == 1, 'stub blocked the plugin command')",
			"vim.cmd('YapCmdStubDetach')",
			"assert(vim.g.cmd_stub_ran == true, 'plugin command did not run')",
		}, "\n")
	)
end)

test("startup: key map options survive trigger cleanup and apply to the declared rhs", function()
	local dir = new_dir("keys-options")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.key_options_loaded = (vim.g.key_options_loaded or 0) + 1",
			"vim.api.nvim_create_user_command('YapKeyOptionsLoad', function() vim.g.key_options_cmd = true end, { force = true })",
		}, "\n")
	)
	run_child(
		"keys-options",
		table.concat({
			("yap.setup({ { dir = %q, name = 'keys-options', cmd = 'YapKeyOptionsLoad', keys = {"):format(dir),
			"  { '<F4>', rhs = function() return 'lt' end, expr = true, silent = true, nowait = true, script = true, replace_keycodes = false, unique = true, desc = 'decl' },",
			"} } })",
		}, "\n"),
		table.concat({
			"local before = vim.fn.maparg('<F4>', 'n', false, true)",
			"assert(before.desc == 'decl', 'trigger desc ' .. tostring(before.desc))",
			"assert(before.nowait == 1, 'trigger nowait ' .. tostring(before.nowait))",
			"vim.cmd('YapKeyOptionsLoad')",
			"assert(vim.g.key_options_loaded == 1, 'plugin not loaded')",
			"local after = vim.fn.maparg('<F4>', 'n', false, true)",
			"assert(after.desc == 'decl', 'rhs desc ' .. tostring(after.desc))",
			"assert(after.nowait == 1, 'rhs nowait ' .. tostring(after.nowait))",
			"assert(after.silent == 1, 'rhs silent ' .. tostring(after.silent))",
			"assert(after.expr == 1, 'rhs expr ' .. tostring(after.expr))",
			"assert(after.script == 1, 'rhs script ' .. tostring(after.script))",
			"assert(after.replace_keycodes == 0, 'rhs replace_keycodes ' .. tostring(after.replace_keycodes))",
		}, "\n")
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

test("startup: eager package found in opt/ loads natively instead of assuming start scan", function()
	local pack_dir = vim.fs.joinpath(new_dir("pack-moved-kind"), "pack", "yap")
	local pkg = vim.fs.joinpath(pack_dir, "opt", "moved-start")
	write(vim.fs.joinpath(pkg, "plugin/plugin.lua"), "vim.g.moved_plugin = (vim.g.moved_plugin or 0) + 1\n")
	write(vim.fs.joinpath(pkg, "after/plugin/plugin.lua"), "vim.g.moved_after = (vim.g.moved_after or 0) + 1\n")
	write(vim.fs.joinpath(pkg, "lua/movedmod.lua"), "return { value = 'ok' }\n")

	run_child(
		"moved-kind",
		("yap.setup({ { url = 'https://example.invalid/moved-start', name = 'moved-start', config = function() vim.g.moved_config = require('movedmod').value end } }, { pack_dir = %q })"):format(
			pack_dir
		),
		table.concat({
			"assert(vim.g.moved_plugin == 1, 'moved plugin count ' .. tostring(vim.g.moved_plugin))",
			"assert(vim.g.moved_after == 1, 'moved after count ' .. tostring(vim.g.moved_after))",
			"assert(vim.g.moved_config == 'ok', 'moved config ' .. tostring(vim.g.moved_config))",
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
	sh({ "git", "config", "user.email", "yap@example.invalid" }, clone)
	sh({ "git", "config", "user.name", "yap tests" }, clone)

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
-- Additional regression coverage
---------------------------------------------------------------------------

test("compile: nested spec lists flatten and malformed triggers are rejected", function()
	local compiled = yap.compile({
		"author/one",
		{ "author/two", cmd = "TwoCmd" },
		{ { { "author/three", name = "three" } } },
	})
	assert(compiled.registry.one and compiled.registry.two and compiled.registry.three, "nested specs did not flatten")
	assert(compiled.registry.two.eager == false, "cmd trigger must stay lazy")
	assert(vim.tbl_contains(compiled.routes.cmds.TwoCmd, "two"), "cmd route missing")
	local ok, err = pcall(yap.compile, { { "author/bad", keys = { { lhs = "" } } } })
	assert(not ok and tostring(err):find("non%-empty lhs"), tostring(err))
	local ok2, err2 = pcall(yap.compile, { { "author/badver", version = "^1.0.0 || ^2.0.0" } })
	assert(not ok2 and tostring(err2):find("semver range"), tostring(err2))
end)

test("compile: top-level plugin stays eager when named by a lazy dependency", function()
	local compiled = yap.compile({
		{ "author/lazy-parent", name = "lazy-parent", event = "User LazyParent", dependencies = { "top-dep" } },
		{ "author/top-dep", name = "top-dep" },
	})
	assert(compiled.registry["lazy-parent"].pack_kind == "opt", "lazy parent must stay opt")
	assert(compiled.registry["top-dep"].pack_kind == "start", "top-level dependency was demoted to opt")
end)

test("compile: dependencies merge with explicit after and missing after warns", function()
	local compiled = yap.compile({
		{ "author/parent", name = "parent", dependencies = { "dep" }, after = { "other" } },
		{ "author/dep", name = "dep" },
		{ "author/other", name = "other" },
	})
	local parent = compiled.registry.parent
	assert(vim.deep_equal(parent.after, { "other", "dep" }), "merged after: " .. vim.inspect(parent.after))
	assert(vim.deep_equal(parent.dependencies, { "dep" }), "dependencies: " .. vim.inspect(parent.dependencies))
	local missing = yap.compile({ { "author/p", name = "p", after = { "nope" } } })
	local msg = table.concat(
		vim.tbl_map(function(d)
			return d.message or d.detail or ""
		end, missing.diagnostics),
		"\n"
	)
	assert(msg:find("after dependency on 'nope'"), "missing after warning: " .. msg)
end)

test("compile: dev paths, patterns and fallback select local or managed sources", function()
	local dev_root = new_dir("dev-root")
	local dev_plugin = vim.fs.joinpath(dev_root, "devplugin")
	vim.fn.mkdir(dev_plugin, "p")
	vim.fn.mkdir(vim.fs.joinpath(dev_root, "patterned"), "p")
	local explicit = new_dir("dev-explicit")
	local compiled = yap.compile({
		{ "author/devplugin", dev = true },
		{ "author/other", dev_path = explicit },
		{ "author/patterned" },
		{ "author/missingdev", dev = true },
		{ ".hidden/devpattern", name = "local-patterned" },
	}, {
		dev = { path = dev_root, patterns = { "author/patterned", "devpattern" }, fallback = true },
	})
	local dev = compiled.registry.devplugin
	assert(dev.local_plugin == true and dev.dir == dev_plugin, "dev root: " .. vim.inspect(dev.dir))
	assert(dev.pkg == nil, "dev checkout must not be managed")
	local other = compiled.registry.other
	assert(other.local_plugin == true and other.dir == explicit, "dev_path: " .. vim.inspect(other.dir))
	local patterned = compiled.registry.patterned
	assert(
		patterned.local_plugin == true and patterned.dir == vim.fs.joinpath(dev_root, "patterned"),
		"dev pattern: " .. vim.inspect(patterned.dir)
	)
	local missing = compiled.registry.missingdev
	assert(missing.local_plugin == false, "missing dev with fallback must stay managed")
	assert(missing.src == "https://github.com/author/missingdev", "fallback src: " .. tostring(missing.src))
	local local_patterned = compiled.registry["local-patterned"]
	assert(
		local_patterned.local_plugin == true
			and local_patterned.src == ".hidden/devpattern"
			and local_patterned.dir:sub(-#"/.hidden/devpattern") == "/.hidden/devpattern",
		"dev.patterns rewrote a local source: " .. vim.inspect(local_patterned)
	)
end)

test("installer: disabled verdicts skip sync/update and cond receives the plugin", function()
	local repo = make_repo("disabled-verdict", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-disabled-verdict"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{
			url = "file://" .. repo,
			name = "disabled-demo",
			opts = { x = 3 },
			enabled = function()
				return false
			end,
		},
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 0 and #report.failed == 0, vim.inspect(report))
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "opt/disabled-demo")) == 0, "disabled plugin was installed")

	local seen
	yap.setup({
		{
			url = "file://" .. repo,
			name = "disabled-demo",
			lazy = true,
			opts = { x = 4 },
			cond = function(plugin)
				seen = plugin
				return false
			end,
		},
	}, opts)
	report = yap.update(nil, { force = true, self = false })
	assert(#report.updated == 0 and #report.installed == 0, vim.inspect(report))
	assert(seen and seen.name == "disabled-demo" and seen.opts.x == 4, "cond plugin view: " .. vim.inspect(seen))

	yap.setup({ { url = "file://" .. repo, name = "disabled-demo", lazy = true } }, opts)
	assert(yap.sync().installed[1] == "disabled-demo", "enabled plugin was not installed")
end)

test("installer: version ranges choose matching tags, pin blocks updates and tag wins", function()
	local repo = make_repo("semver-range", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
		{ tag = "v2.0.0", value = "three" },
	})
	local pack_dir = vim.fs.joinpath(new_dir("pack-semver-range"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local dir = vim.fs.joinpath(pack_dir, "start/semver-demo")
	yap.setup({ { url = "file://" .. repo, name = "semver-demo", version = "^1.0.0", pin = true } }, opts)
	assert(yap.sync().installed[1] == "semver-demo", "semver install failed")
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("two"), "range did not pick v1.1.0")

	write(vim.fs.joinpath(repo, "lua/demo.lua"), "return { v = 'four' }\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "v1.2.0" }, repo)
	sh({ "git", "tag", "v1.2.0" }, repo)

	yap.setup({ { url = "file://" .. repo, name = "semver-demo", version = "^1.0.0", pin = true } }, opts)
	local pinned = yap.update(nil, { force = true, self = false })
	assert(vim.tbl_contains(pinned.unchanged, "semver-demo"), "pin was not reported unchanged: " .. vim.inspect(pinned))
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("two"), "pinned plugin moved")
	local forced = yap.update(nil, { force = true, force_pin = true, self = false })
	assert(#forced.updated == 1, "force_pin did not update: " .. vim.inspect(forced))
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("four"), "range did not pick v1.2.0")

	yap.setup({
		{ url = "file://" .. repo, name = "semver-demo", tag = "v1.0.0", version = "^1.0.0" },
	}, opts)
	local tagged = yap.update(nil, { force = true, self = false })
	assert(#tagged.updated == 1, "tag override did not update: " .. vim.inspect(tagged))
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("one"), "tag did not win over version")

	local ok, err = pcall(yap.update, { "not-declared" }, { force = true, self = false })
	assert(not ok and tostring(err):find("unknown plugin"), tostring(err))
end)

test("installer: build list runs shell steps and functions in order in the checkout", function()
	local repo = make_repo("build-list", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-list"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{
			url = "file://" .. repo,
			name = "build-list",
			lazy = true,
			build = {
				"echo one > first.txt",
				function(plugin)
					vim.g.build_list_plugin = { name = plugin.name, dir = plugin.dir }
					vim.fn.writefile({ "two" }, plugin.dir .. "/second.txt")
				end,
				"cat first.txt second.txt > combined.txt",
			},
		},
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	local dir = vim.fs.joinpath(pack_dir, "opt/build-list")
	assert(read(vim.fs.joinpath(dir, "combined.txt")) == "one\ntwo", "build step order/output mismatch")
	assert(vim.g.build_list_plugin and vim.g.build_list_plugin.name == "build-list", vim.inspect(vim.g.build_list_plugin))
end)

test("installer: build command killed by signal fails the install", function()
	local repo = make_repo("build-signal", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-signal"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "build-signal", lazy = true, build = "kill -TERM $$" } }, opts)
	local report = yap.sync()
	assert(#report.failed == 1 and report.failed[1].id == "build-signal", vim.inspect(report))
	local err = tostring(report.failed[1].err)
	assert(err:find("signal 15", 1, true), "signal not reported: " .. err)
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "opt/build-signal")) == 0, "signal-killed build was installed")
	assert(
		#vim.fn.glob(vim.fs.joinpath(pack_dir, "opt/build-signal.yap-tmp-*"), false, true) == 0,
		"signal-killed build left a temporary checkout"
	)
end)

test("installer: build functions see spec plugin fields and shell builds honor $SHELL", function()
	local repo = make_repo("build-view", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-view"), "pack", "yap")
	local wrapper_dir = new_dir("build-shell-wrapper")
	local wrapper = vim.fs.joinpath(wrapper_dir, "fake-shell")
	write(
		wrapper,
		table.concat({
			"#!/bin/sh",
			"printf '%s' \"$1\" > shell_arg.txt",
			'exec /bin/sh "$@"',
		}, "\n")
	)
	assert(vim.uv.fs_chmod(wrapper, 493), "could not make fake shell executable")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo
	local seen
	with_env({ SHELL = wrapper }, function()
		yap.setup({
			{
				url = url,
				name = "build-view",
				lazy = true,
				opts = { x = 1 },
				module = "buildviewmod",
				data = { key = "value" },
				build = {
					function(plugin)
						seen = {
							name = plugin.name,
							dir = plugin.dir,
							url = plugin.url,
							lazy = plugin.lazy,
							opts = plugin.opts and plugin.opts.x,
							module = plugin.module,
							data = plugin.data and plugin.data.key,
							priority = plugin.priority,
							build_type = type(plugin.build),
							spec_name = plugin.spec and plugin.spec.id,
						}
						vim.fn.writefile({ "view" }, plugin.dir .. "/view.txt")
					end,
					"echo shell > shell.txt",
				},
			},
		}, opts)
		local report = yap.sync()
		assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	end)
	local dir = vim.fs.joinpath(pack_dir, "opt/build-view")
	assert(
		seen and seen.name == "build-view" and seen.dir ~= dir and seen.dir:find("build-view.yap-tmp-", 1, true),
		"build plugin dir mismatch: " .. vim.inspect(seen)
	)
	assert(seen.url == url, "build plugin url mismatch: " .. vim.inspect(seen))
	assert(seen.lazy == true, "build plugin lazy mismatch: " .. vim.inspect(seen))
	assert(seen.opts == 1, "build plugin opts mismatch: " .. vim.inspect(seen))
	assert(seen.module == "buildviewmod", "build plugin module mismatch: " .. vim.inspect(seen))
	assert(seen.data == "value", "build plugin data mismatch: " .. vim.inspect(seen))
	assert(seen.priority == 50, "build plugin priority mismatch: " .. vim.inspect(seen))
	assert(seen.build_type == "table", "build plugin build field mismatch: " .. vim.inspect(seen))
	assert(seen.spec_name == "build-view", "build plugin spec field mismatch: " .. vim.inspect(seen))
	assert(read(vim.fs.joinpath(dir, "view.txt")) == "view", "build function output missing")
	assert(read(vim.fs.joinpath(dir, "shell.txt")) == "shell", "shell build output missing")
	assert(read(vim.fs.joinpath(dir, "shell_arg.txt")) == "-c", "shell did not receive -c")
end)

test("compile: function triggers evaluate with plugin table for event/cmd/ft/keys", function()
	local dir = new_dir("function-triggers")
	local seen = {}
	local compiled = yap.compile({
		{
			dir = dir,
			name = "fn-triggers",
			opts = { x = 7 },
			event = function(plugin, base)
				seen.event = {
					name = plugin.name,
					dir = plugin.dir,
					url = plugin.url,
					lazy = plugin.lazy,
					opts = plugin.opts and plugin.opts.x,
					base_type = type(base),
					base_len = #base,
					raw_event = type(plugin.event),
				}
				base[1] = "User FnTrigger"
				return base
			end,
			cmd = function(plugin)
				seen.cmd = plugin.name
				return { "FnCmdOne", "FnCmdTwo" }
			end,
			ft = function(plugin)
				seen.ft = plugin.name
				return "fntrigger"
			end,
			keys = function(plugin)
				seen.keys = plugin.name
				return "<F4>"
			end,
		},
		{
			dir = new_dir("function-trigger-nil"),
			name = "fn-nil",
			event = function(plugin, base)
				seen.nil_plugin = plugin
				assert(type(base) == "table", "trigger base must be a table")
				return nil
			end,
		},
		{
			dir = new_dir("function-trigger-eager"),
			name = "fn-eager",
			lazy = false,
			cmd = function(plugin)
				seen.eager_lazy = plugin.lazy
				return "FnEagerCmd"
			end,
		},
	})
	local entry = compiled.registry["fn-triggers"]
	assert(entry.eager == false and entry.pack_kind == "opt", "function trigger must make the plugin lazy")
	assert(seen.event.name == "fn-triggers", vim.inspect(seen.event))
	assert(seen.event.dir == dir, "plugin dir mismatch: " .. tostring(seen.event.dir))
	assert(seen.event.url == dir, "plugin url mismatch: " .. tostring(seen.event.url))
	assert(seen.event.lazy == true, "plugin.lazy " .. tostring(seen.event.lazy))
	assert(seen.event.opts == 7, "plugin.opts.x " .. tostring(seen.event.opts))
	assert(seen.event.base_type == "table" and seen.event.base_len == 0, vim.inspect(seen.event))
	assert(seen.event.raw_event == "function", "plugin.event should stay the raw field")
	assert(
		seen.cmd == "fn-triggers" and seen.ft == "fn-triggers" and seen.keys == "fn-triggers",
		"plugin table mismatch in trigger callbacks: " .. vim.inspect(seen)
	)

	local event_found = false
	for _, variant in ipairs(compiled.routes.events.User or {}) do
		if variant.pattern == "FnTrigger" and vim.tbl_contains(variant.ids, "fn-triggers") then
			event_found = true
		end
	end
	assert(event_found, "function event route missing: " .. vim.inspect(compiled.routes.events))
	assert(vim.tbl_contains(compiled.routes.cmds.FnCmdOne or {}, "fn-triggers"), "first function cmd route missing")
	assert(vim.tbl_contains(compiled.routes.cmds.FnCmdTwo or {}, "fn-triggers"), "second function cmd route missing")
	assert(vim.tbl_contains(compiled.routes.fts.fntrigger or {}, "fn-triggers"), "function ft route missing")
	local key_found = false
	for _, variant in ipairs(compiled.routes.keys["<F4>"] or {}) do
		if vim.tbl_contains(variant.ids, "fn-triggers") then
			key_found = true
		end
	end
	assert(key_found, "function key route missing: " .. vim.inspect(compiled.routes.keys))

	local nil_entry = compiled.registry["fn-nil"]
	assert(nil_entry.eager == false and nil_entry.pack_kind == "opt", "nil-returning function trigger must stay lazy")
	assert(seen.nil_plugin.name == "fn-nil" and seen.nil_plugin.lazy == true, "nil trigger plugin view")
	assert(seen.eager_lazy == false, "lazy=false must expose plugin.lazy=false")
	assert(compiled.registry["fn-eager"].eager == true, "lazy=false must force eager despite function trigger")
	assert(vim.tbl_contains(compiled.routes.cmds.FnEagerCmd or {}, "fn-eager"), "eager function cmd route missing")

	local ok, err =
		pcall(yap.compile, { {
			"author/badfn",
			name = "badfn",
			event = function()
				return 42
			end,
		} })
	assert(not ok and tostring(err):find("event%[1%] must be a string"), tostring(err))
	local ok2, err2 = pcall(yap.compile, {
		{
			"author/badkeysfn",
			name = "badkeysfn",
			keys = function()
				return { { lhs = "" } }
			end,
		},
	})
	assert(not ok2 and tostring(err2):find("non%-empty lhs"), tostring(err2))
	local ok3, compiled3 = pcall(yap.compile, {
		{
			"author/throwfn",
			name = "throwfn",
			cmd = function()
				error("boom")
			end,
			ft = function()
				return "throwft"
			end,
		},
	})
	assert(ok3, tostring(compiled3))
	local throw_msg = table.concat(
		vim.tbl_map(function(d)
			return d.message or d.detail or ""
		end, compiled3.diagnostics),
		"\n"
	)
	assert(
		throw_msg:find("cmd trigger function failed:") and throw_msg:find("boom"),
		"throwing trigger warning missing: " .. throw_msg
	)
	assert(
		vim.tbl_contains(compiled3.routes.fts.throwft or {}, "throwfn"),
		"valid trigger field lost after throwing sibling: " .. vim.inspect(compiled3.routes.fts)
	)
end)

test("startup: function triggers activate plugins through event/cmd/ft/keys", function()
	local event_dir = new_dir("fn-event")
	local cmd_dir = new_dir("fn-cmd")
	local ft_dir = new_dir("fn-ft")
	local key_dir = new_dir("fn-keys")
	write(vim.fs.joinpath(event_dir, "plugin/plugin.lua"), "vim.g.fn_event_loaded = true\n")
	write(
		vim.fs.joinpath(cmd_dir, "plugin/plugin.lua"),
		"vim.g.fn_cmd_loaded = true\nvim.api.nvim_create_user_command('FnLoadedCmd', function() vim.g.fn_cmd_ran = true end, { force = true })\n"
	)
	write(vim.fs.joinpath(ft_dir, "plugin/plugin.lua"), "vim.g.fn_ft_loaded = true\n")
	write(vim.fs.joinpath(key_dir, "plugin/plugin.lua"), "vim.g.fn_key_loaded = true\n")
	run_child(
		"function-triggers",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'fn-event', event = function(p) return 'User FnEvent' end },"):format(event_dir),
			("  { dir = %q, name = 'fn-cmd', cmd = function(p) return 'FnLoadedCmd' end },"):format(cmd_dir),
			("  { dir = %q, name = 'fn-ft', ft = function(p) return 'fnloadedft' end },"):format(ft_dir),
			("  { dir = %q, name = 'fn-keys', keys = function(p) return '<F8>' end },"):format(key_dir),
			"})",
		}, "\n"),
		table.concat({
			"vim.api.nvim_exec_autocmds('User', { pattern = 'FnEvent' })",
			"assert(vim.g.fn_event_loaded == true, 'function event did not load plugin')",
			"vim.cmd('FnLoadedCmd')",
			"assert(vim.g.fn_cmd_loaded == true, 'function cmd did not load plugin')",
			"assert(vim.g.fn_cmd_ran == true, 'function cmd did not replay the command')",
			"vim.bo.filetype = 'fnloadedft'",
			"assert(vim.g.fn_ft_loaded == true, 'function ft did not load plugin')",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F8>', true, false, true), 'mx', false)",
			"assert(vim.g.fn_key_loaded == true, 'function key did not load plugin')",
		}, "\n")
	)
end)

test("installer: explicit build.lua runs in checkout with plugin context", function()
	local repo = make_repo("build-lua-explicit", { { tag = "v1.0.0", value = "one" } })
	write(
		vim.fs.joinpath(repo, "build.lua"),
		table.concat({
			"local plugin = ...",
			"assert(type(plugin) == 'table' and plugin.name == 'build-lua-explicit', 'missing plugin context')",
			"assert(require('demo').v == 'one', 'plugin module not resolvable')",
			"vim.g.build_lua_context = { name = plugin.name, dir = plugin.dir }",
			"vim.fn.writefile({ 'built' }, plugin.dir .. '/built.txt')",
		}, "\n")
	)
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "add build.lua" }, repo)
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-lua-explicit"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. repo, name = "build-lua-explicit", lazy = true, build = "build.lua" },
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	local dir = vim.fs.joinpath(pack_dir, "opt/build-lua-explicit")
	assert(read(vim.fs.joinpath(dir, "built.txt")) == "built", "explicit build.lua did not run in checkout")
	assert(
		vim.g.build_lua_context and vim.g.build_lua_context.name == "build-lua-explicit",
		vim.inspect(vim.g.build_lua_context)
	)
	assert(
		not table.concat(vim.api.nvim_list_runtime_paths(), "\n"):find("yap%-tmp"),
		"the temporary checkout stayed on runtimepath"
	)
	package.loaded["demo"] = nil
end)

test("installer: build.lua and build/init.lua auto-detect, build=false disables it", function()
	local root_repo = make_repo("build-auto-root", { { tag = "v1.0.0", value = "one" } })
	write(
		vim.fs.joinpath(root_repo, "build.lua"),
		"local plugin = ...\nvim.fn.writefile({ 'root' }, plugin.dir .. '/built.txt')\n"
	)
	write(vim.fs.joinpath(root_repo, "build/init.lua"), "error('build/init.lua must not win over build.lua')\n")
	sh({ "git", "add", "-A" }, root_repo)
	sh({ "git", "commit", "-qm", "add build.lua" }, root_repo)

	local init_repo = make_repo("build-auto-init", { { tag = "v1.0.0", value = "one" } })
	write(
		vim.fs.joinpath(init_repo, "build/init.lua"),
		"local plugin = ...\nvim.fn.writefile({ 'init' }, plugin.dir .. '/built.txt')\n"
	)
	sh({ "git", "add", "-A" }, init_repo)
	sh({ "git", "commit", "-qm", "add build/init.lua" }, init_repo)

	local off_repo = make_repo("build-auto-off", { { tag = "v1.0.0", value = "one" } })
	write(vim.fs.joinpath(off_repo, "build.lua"), "error('build=false must disable auto-detection')\n")
	sh({ "git", "add", "-A" }, off_repo)
	sh({ "git", "commit", "-qm", "add failing build.lua" }, off_repo)

	local pack_dir = vim.fs.joinpath(new_dir("pack-build-auto"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. root_repo, name = "build-auto-root", lazy = true },
		{ url = "file://" .. init_repo, name = "build-auto-init", lazy = true },
		{ url = "file://" .. off_repo, name = "build-auto-off", lazy = true, build = false },
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 3 and #report.failed == 0, vim.inspect(report))
	assert(
		read(vim.fs.joinpath(pack_dir, "opt/build-auto-root/built.txt")) == "root",
		"auto-detected build.lua did not run"
	)
	assert(
		read(vim.fs.joinpath(pack_dir, "opt/build-auto-init/built.txt")) == "init",
		"auto-detected build/init.lua did not run"
	)
	assert(
		vim.fn.filereadable(vim.fs.joinpath(pack_dir, "opt/build-auto-off/built.txt")) == 0,
		"build=false still ran auto-detected build.lua"
	)
end)

test("installer: failing Lua build file aborts install and preserves old checkout", function()
	local repo = make_repo("build-lua-fail", { { tag = "v1.0.0", value = "one" } })
	write(
		vim.fs.joinpath(repo, "build.lua"),
		"local plugin = ...\nvim.fn.writefile({ 'one' }, plugin.dir .. '/built.txt')\n"
	)
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "add build.lua" }, repo)
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-lua-fail"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "build-lua-fail", lazy = true } }, opts)
	assert(yap.sync().installed[1] == "build-lua-fail", "initial install failed")
	local dir = vim.fs.joinpath(pack_dir, "opt/build-lua-fail")
	assert(read(vim.fs.joinpath(dir, "built.txt")) == "one", "initial build.lua did not run")

	write(vim.fs.joinpath(repo, "build.lua"), "error('lua build boom')\n")
	write(vim.fs.joinpath(repo, "lua/demo.lua"), "return { v = 'two' }\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "break build" }, repo)
	local failed = yap.update(nil, { force = true, self = false })
	assert(#failed.failed == 1 and #failed.updated == 0, vim.inspect(failed))
	assert(tostring(failed.failed[1].err):find("lua build boom"), tostring(failed.failed[1].err))
	assert(read(vim.fs.joinpath(dir, "built.txt")) == "one", "failed Lua build replaced the old checkout")
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("one"), "failed Lua build advanced the old checkout")

	local pack2 = vim.fs.joinpath(new_dir("pack-build-lua-fail-fresh"), "pack", "yap")
	yap.setup({ { url = "file://" .. repo, name = "build-lua-fail", lazy = true } }, setup_opts(pack2))
	local fresh = yap.sync()
	assert(#fresh.failed == 1 and #fresh.installed == 0, vim.inspect(fresh))
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack2, "opt/build-lua-fail")) == 0, "failed fresh build swapped in")
end)

test("installer: build preparation and cleanup handle special-character paths and escaped runtimepath", function()
	local repo = make_repo("build-special-path", { { tag = "v1.0.0", value = "one" } })
	write(
		vim.fs.joinpath(repo, "ftdetect/special.lua"),
		"vim.g.build_special_ftdetect = (vim.g.build_special_ftdetect or 0) + 1\n"
	)
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "add ftdetect" }, repo)
	local root = new_dir("pack-build-special")
	local pack_dir = vim.fs.joinpath(root, "we`ird,pack$HOME#%[]{}*?", "pack", "yap")
	local opts = setup_opts(pack_dir)
	local original_rtp = vim.o.runtimepath
	local custom_entry = vim.fs.joinpath(root, "escaped,dir$HOME#%`x")
	local escaped_entry = custom_entry:gsub("\\", "\\\\"):gsub("([,%[%]{}*?$`])", "\\%1")
	local custom_rtp = escaped_entry .. "," .. original_rtp
	vim.o.runtimepath = custom_rtp
	package.loaded["demo"] = nil
	vim.g.demo_plugin = 0
	local ok, err = pcall(function()
		vim.g.build_special_ftdetect = 0
		vim.g.build_special_ok = false
		yap.setup({
			{
				url = "file://" .. repo,
				name = "build-special",
				lazy = true,
				build = function(plugin)
					assert(require("demo").v == "one", "plugin module not resolvable from special path")
					assert(vim.g.demo_plugin == 1, "plugin file not sourced from special path")
					assert(vim.g.build_special_ftdetect == 1, "ftdetect file not sourced from special path")
					local escaped_temp = plugin.dir:gsub("\\", "\\\\"):gsub("([,%[%]{}*?$`])", "\\%1")
					assert(vim.o.runtimepath:find(escaped_temp, 1, true), "escaped temporary runtimepath entry missing")
					vim.g.build_special_ok = true
				end,
			},
		}, opts)
		local report = yap.sync()
		assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
		assert(vim.g.build_special_ok, "special-path build did not run")
		assert(vim.o.runtimepath == custom_rtp, "build cleanup did not restore exact runtimepath")
	end)
	vim.o.runtimepath = original_rtp
	package.loaded["demo"] = nil
	if not ok then
		error(err, 0)
	end
end)

test("installer: build command retry only runs missing commands", function()
	local repo = make_repo("build-retry-src", { { tag = "v1.0.0", value = "one" } })
	write(
		vim.fs.joinpath(repo, "plugin/prepared.lua"),
		table.concat({
			"vim.api.nvim_create_user_command('YapBuildPrepared', function()",
			"  vim.g.build_prepared_ran = (vim.g.build_prepared_ran or 0) + 1",
			"end, { force = true })",
		}, "\n")
	)
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "prepared command" }, repo)
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-retry"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo

	vim.g.build_prepared_ran = 0
	pcall(vim.api.nvim_del_user_command, "YapBuildPrepared")
	yap.setup({ { url = url, name = "build-retry", lazy = true, build = ":YapBuildPrepared" } }, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	assert(
		vim.g.build_prepared_ran == 1,
		"missing build command was not retried after preparation: " .. tostring(vim.g.build_prepared_ran)
	)
	pcall(vim.api.nvim_del_user_command, "YapBuildPrepared")

	vim.g.build_e492_count = 0
	vim.api.nvim_create_user_command("YapBuildE492", function()
		vim.g.build_e492_count = vim.g.build_e492_count + 1
		error("E492: Not an editor command: YapBuildE492")
	end, { force = true })
	yap.setup({ { url = url, name = "build-e492", lazy = true, build = ":YapBuildE492" } }, opts)
	local failed = yap.sync()
	assert(#failed.failed == 1 and #failed.installed == 0, vim.inspect(failed))
	assert(
		vim.g.build_e492_count == 1,
		"existing E492 command callback was retried: " .. tostring(vim.g.build_e492_count)
	)
	pcall(vim.api.nvim_del_user_command, "YapBuildE492")
end)

test("installer: build module cleanup restores preloaded modules and handles C and slash names", function()
	local repo = make_repo("build-module-edge", { { tag = "v1.0.0", value = "one" } })
	write(vim.fs.joinpath(repo, "lua/demo/sub.lua"), "return { v = 'sub' }\n")
	write(vim.fs.joinpath(repo, "lua/ns/sub.lua"), "return { v = 'slash' }\n")
	write(vim.fs.joinpath(repo, "lua/cmod.so"), "fake\n")
	write(vim.fs.joinpath(repo, "lua/dmod.dll"), "fake\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "module edge fixtures" }, repo)
	local url = "file://" .. repo

	local old_demo = { v = "preloaded" }
	package.loaded["demo"] = old_demo
	package.loaded["demo.sub"] = nil
	package.loaded["ns/sub"] = nil
	package.loaded["cmod"] = nil
	package.loaded["dmod"] = nil
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-module-edge"), "pack", "yap")
	yap.setup({
		{
			url = url,
			name = "module-edge",
			lazy = true,
			build = function()
				package.loaded["demo"] = nil
				assert(require("demo").v == "one", "temporary demo module did not load")
				package.loaded["demo.sub"] = require("demo.sub")
				package.loaded["ns/sub"] = require("ns.sub")
				package.loaded["cmod"] = {}
				package.loaded["dmod"] = {}
			end,
		},
	}, setup_opts(pack_dir))
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	assert(package.loaded["demo"] == old_demo, "pre-existing package.loaded value not restored")
	assert(package.loaded["demo.sub"] == nil, "temporary submodule leaked")
	assert(package.loaded["ns/sub"] == nil, "slash-named temporary module leaked")
	assert(package.loaded["cmod"] == nil, "temporary .so module leaked")
	assert(package.loaded["dmod"] == nil, "temporary .dll module leaked")

	local old_fail = { v = "old-fail" }
	package.loaded["demo"] = old_fail
	local pack_fail = vim.fs.joinpath(new_dir("pack-build-module-edge-fail"), "pack", "yap")
	yap.setup({
		{
			url = url,
			name = "module-edge-fail",
			lazy = true,
			build = function()
				package.loaded["demo"] = nil
				require("demo")
				error("build boom")
			end,
		},
	}, setup_opts(pack_fail))
	local failed = yap.sync()
	assert(#failed.failed == 1 and #failed.installed == 0, vim.inspect(failed))
	assert(package.loaded["demo"] == old_fail, "failed build did not restore pre-existing package.loaded value")
	package.loaded["demo"] = nil
end)

test("installer: build modules loaded from the temporary checkout are cleared", function()
	local repo = make_repo("build-module-clean", { { tag = "v1.0.0", value = "one" } })
	write(vim.fs.joinpath(repo, "lua/demo/sub.lua"), "return { v = 'sub' }\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "add submodule" }, repo)
	local pack_dir = vim.fs.joinpath(new_dir("pack-build-module-clean"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo
	package.loaded["demo"] = nil
	package.loaded["demo.sub"] = nil

	yap.setup({
		{
			url = url,
			name = "demo",
			lazy = true,
			build = function()
				assert(require("demo").v == "one", "root module not loadable from temp checkout")
				assert(require("demo.sub").v == "sub", "submodule not loadable from temp checkout")
			end,
		},
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	assert(package.loaded["demo"] == nil, "root module from temporary checkout leaked into package.loaded")
	assert(package.loaded["demo.sub"] == nil, "submodule from temporary checkout leaked into package.loaded")

	local pack2 = vim.fs.joinpath(new_dir("pack-build-module-fail"), "pack", "yap")
	yap.setup({
		{
			url = url,
			name = "demo",
			lazy = true,
			build = function()
				require("demo")
				require("demo.sub")
				error("build fails after require")
			end,
		},
	}, setup_opts(pack2))
	local failed = yap.sync()
	assert(#failed.failed == 1 and #failed.installed == 0, vim.inspect(failed))
	assert(package.loaded["demo"] == nil, "failed build left root module from temporary checkout loaded")
	assert(package.loaded["demo.sub"] == nil, "failed build left submodule from temporary checkout loaded")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack2, "opt", "demo")) == 0, "failed build swapped in checkout")
end)

test("status: reports managed and local states and counts missing locals", function()
	local repo = make_repo("status-demo", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-status"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "status-demo", lazy = true } }, opts)
	yap.sync()
	local dir = vim.fs.joinpath(pack_dir, "opt/status-demo")

	local function plugin_state(id)
		for _, plugin in ipairs(yap.status().plugins) do
			if plugin.id == id then
				return plugin
			end
		end
	end
	assert(plugin_state("status-demo").state == "ok", "fresh status not ok")

	local lock = vim.json.decode(read(lock_path))
	lock.plugins["status-demo"].rev = string.rep("0", 40)
	write(lock_path, vim.json.encode(lock))
	local status = yap.status()
	assert(plugin_state("status-demo").state == "mismatch", "mismatch state missing")
	assert(vim.tbl_contains(status.mismatch, "status-demo"), "mismatch list missing id")

	write(lock_path, vim.json.encode({ version = 1, plugins = {} }))
	status = yap.status()
	assert(plugin_state("status-demo").state == "unmanaged", "unmanaged state missing")
	assert(vim.tbl_contains(status.unmanaged, "status-demo"), "unmanaged list missing id")

	vim.fn.delete(vim.fs.joinpath(dir, ".git"), "rf")
	status = yap.status()
	assert(plugin_state("status-demo").state == "error", "error state missing")
	assert(vim.tbl_contains(status.errors, "status-demo"), "errors list missing id")

	vim.fn.delete(dir, "rf")
	status = yap.status()
	assert(plugin_state("status-demo").state == "missing", "missing state missing")
	assert(vim.tbl_contains(status.missing, "status-demo"), "missing list missing id")

	local local_dir = new_dir("status-local")
	local missing_local = vim.fs.joinpath(TMP, "status-local-missing")
	yap.setup({
		{ dir = local_dir, name = "status-local" },
		{ dir = missing_local, name = "status-local-missing" },
	}, opts)
	status = yap.status()
	assert(plugin_state("status-local").state == "local", "local state missing")
	assert(plugin_state("status-local-missing").state == "missing", "missing local state missing")
	assert(vim.tbl_contains(status.missing, "status-local-missing"), "missing local not counted")
	assert(status.summary.missing == #status.missing, "summary missing mismatch")
end)

test("startup: opts function feeds config=true with auto-detected main", function()
	local dir = new_dir("config-true-auto")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.cfg_true_loaded = (vim.g.cfg_true_loaded or 0) + 1\n")
	write(
		vim.fs.joinpath(dir, "lua/cfgtrue.lua"),
		"return { setup = function(opts) vim.g.cfg_true_setup = { x = opts.x, plugin = vim.g.cfg_true_loaded } end }\n"
	)
	run_child(
		"config-true-auto",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'cfg-true.nvim', opts = function(plugin, base) assert(plugin.name == 'cfg-true.nvim', 'opts plugin name'); base.x = 13; return base end },"):format(
				dir
			),
			"})",
		}, "\n"),
		table.concat({
			"local v = vim.g.cfg_true_setup or {}",
			"assert(v.x == 13, 'opts x ' .. tostring(v.x))",
			"assert(v.plugin == 1, 'setup ran before plugin files: ' .. tostring(v.plugin))",
		}, "\n")
	)
end)

test("startup: explicit module trigger loads root and submodule", function()
	local dir = new_dir("explicit-module")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.explicit_module_loaded = (vim.g.explicit_module_loaded or 0) + 1\n"
	)
	write(vim.fs.joinpath(dir, "lua/explicitmod/init.lua"), "return { value = 'root' }\n")
	write(vim.fs.joinpath(dir, "lua/explicitmod/sub.lua"), "return { value = 'sub' }\n")
	run_child(
		"explicit-module",
		("yap.setup({ { dir = %q, name = 'explicit-module', module = 'explicitmod' } })"):format(dir),
		table.concat({
			"local sub = require('explicitmod.sub')",
			"assert(sub.value == 'sub', 'submodule value ' .. tostring(sub.value))",
			"assert(vim.g.explicit_module_loaded == 1, 'plugin count ' .. tostring(vim.g.explicit_module_loaded))",
			"local root = require('explicitmod')",
			"assert(root.value == 'root', 'root value ' .. tostring(root.value))",
			"assert(vim.g.explicit_module_loaded == 1, 'plugin reloaded')",
		}, "\n")
	)
end)

test("startup: direct build_plan guards unknown/disabled/cond ids and falls back for entry.module", function()
	local mod_dir = new_dir("direct-plan-mod")
	write(
		vim.fs.joinpath(mod_dir, "plugin/plugin.lua"),
		"vim.g.direct_plan_mod_plugin = (vim.g.direct_plan_mod_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(mod_dir, "lua/directplanmod.lua"), "return { value = 'direct' }\n")
	local disabled_dir = new_dir("direct-plan-disabled")
	write(vim.fs.joinpath(disabled_dir, "plugin/plugin.lua"), "vim.g.direct_plan_disabled = true\n")
	local cond_dir = new_dir("direct-plan-cond")
	write(vim.fs.joinpath(cond_dir, "plugin/plugin.lua"), "vim.g.direct_plan_cond = true\n")
	local pack_dir = vim.fs.joinpath(new_dir("pack-direct-plan"), "pack", "yap")
	run_child(
		"direct-plan",
		table.concat({
			"local spec_lib = require('yap.spec')",
			"local plan_lib = require('yap.plan')",
			("local compiled = spec_lib.compile({ { dir = %q, name = 'direct-mod', lazy = true, module = 'directplanmod' }, { dir = %q, name = 'direct-disabled', event = 'User DirectDisabled', enabled = false }, { dir = %q, name = 'direct-cond', event = 'User DirectCond', cond = false } })"):format(
				mod_dir,
				disabled_dir,
				cond_dir
			),
			"-- Simulate direct build_plan callers whose entries lack the precomputed metadata.",
			"for _, entry in pairs(compiled.registry) do",
			"  entry.modules = nil",
			"  entry.local_native_runtime_ok = nil",
			"end",
			"table.insert(compiled.routes.events.User, { pattern = 'DirectUnknown', ids = { 'direct-disabled', 'direct-cond', 'direct-unknown' } })",
			("local enabled_ok, cond_ok = plan_lib.resolve_verdicts(compiled.registry, %q)"):format(pack_dir),
			"enabled_ok['direct-unknown'] = true",
			"cond_ok['direct-unknown'] = true",
			("local plan = plan_lib.build_plan(compiled, { pack_dir = %q, enabled_ok = enabled_ok, cond_ok = cond_ok })"):format(
				pack_dir
			),
			"plan()",
		}, "\n"),
		table.concat({
			"vim.api.nvim_exec_autocmds('User', { pattern = 'DirectUnknown' })",
			"assert(vim.g.direct_plan_disabled == nil and vim.g.direct_plan_cond == nil, 'disabled/cond/unknown route loaded')",
			"local mod = require('directplanmod')",
			"assert(mod.value == 'direct', 'module fallback value: ' .. tostring(mod and mod.value))",
			"assert(vim.g.direct_plan_mod_plugin == 1, 'fallback module load did not source plugin: ' .. tostring(vim.g.direct_plan_mod_plugin))",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'DirectDisabled' })",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'DirectCond' })",
			"assert(vim.g.direct_plan_disabled == nil and vim.g.direct_plan_cond == nil, 'disabled/cond event loaded')",
		}, "\n")
	)
end)

test("startup: direct build_plan falls back for precomputed entry/key metadata", function()
	local opts_dir = new_dir("direct-meta-opts")
	write(
		vim.fs.joinpath(opts_dir, "plugin/plugin.lua"),
		"vim.g.direct_meta_opts_plugin = (vim.g.direct_meta_opts_plugin or 0) + 1\n"
	)
	local keys_dir = new_dir("direct-meta-keys")
	write(
		vim.fs.joinpath(keys_dir, "plugin/plugin.lua"),
		"vim.g.direct_meta_keys_plugin = (vim.g.direct_meta_keys_plugin or 0) + 1\n"
	)
	local pack_dir = vim.fs.joinpath(new_dir("pack-direct-meta"), "pack", "yap")
	run_child(
		"direct-meta",
		table.concat({
			"local spec_lib = require('yap.spec')",
			"local plan_lib = require('yap.plan')",
			("local compiled = spec_lib.compile({ { dir = %q, name = 'direct-meta-opts', lazy = true, event = 'User DirectMetaOpts', opts = function(plugin, base) base.via = 'fn'; base.name = plugin.name; return base end, config = function(plugin, opts) vim.g.direct_meta_opts = opts.via .. ':' .. opts.name .. ':' .. tostring(plugin.lazy) end }, { dir = %q, name = 'direct-meta-static', lazy = true, keys = { { '<F7>', rhs = '' }, { '<F8>', rhs = '<Nop>' } } }, { dir = %q, name = 'direct-meta-declared', lazy = true, keys = { { '<F10>', rhs = '<cmd>let g:direct_meta_rhs = 1<cr>', desc = 'direct', silent = true, nowait = true } } } })"):format(
				opts_dir,
				keys_dir,
				keys_dir
			),
			"-- Simulate direct build_plan callers whose entries lack annotate()/compile() metadata.",
			"for _, entry in pairs(compiled.registry) do",
			"  entry.view_lazy = nil",
			"  entry.needs_manifest_main = nil",
			"  entry.opts_is_function = nil",
			"  entry.opts_is_table = nil",
			"  entry.modules = nil",
			"  entry.local_native_runtime_ok = nil",
			"end",
			("local enabled_ok, cond_ok = plan_lib.resolve_verdicts(compiled.registry, %q)"):format(pack_dir),
			("local plan = plan_lib.build_plan(compiled, { pack_dir = %q, enabled_ok = enabled_ok, cond_ok = cond_ok })"):format(
				pack_dir
			),
			"plan()",
		}, "\n"),
		table.concat({
			"assert(vim.fn.maparg('<F7>', 'n') ~= '' and vim.fn.maparg('<F8>', 'n') ~= '', 'static key maps missing')",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F7>', true, false, true), 'mx', false)",
			"assert(vim.g.direct_meta_keys_plugin == nil, 'static nop loaded the direct plugin')",
			"local declared = vim.fn.maparg('<F10>', 'n', false, true)",
			"assert(",
			"  declared and declared.desc == 'direct' and declared.silent == 1 and declared.nowait == 1,",
			"  'declared key opts lost: ' .. vim.inspect(declared)",
			")",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'DirectMetaOpts' })",
			"assert(vim.g.direct_meta_opts_plugin == 1, 'direct opts plugin did not load')",
			"assert(",
			"  vim.g.direct_meta_opts == 'fn:direct-meta-opts:true',",
			"  'opts/lazy fallback failed: ' .. tostring(vim.g.direct_meta_opts)",
			")",
		}, "\n")
	)
end)

test("startup: static nop and false key entries do not load the plugin", function()
	local dir = new_dir("keys-static")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.keys_static_loaded = (vim.g.keys_static_loaded or 0) + 1\n")
	run_child(
		"keys-static",
		table.concat({
			("yap.setup({ { dir = %q, name = 'keys-static', keys = {"):format(dir),
			"  { '<F7>', '' },",
			"  { '<F8>', false },",
			"} } })",
		}, "\n"),
		table.concat({
			"assert(vim.fn.maparg('<F7>', 'n') ~= '', 'static nop mapping missing')",
			"assert(vim.fn.maparg('<F8>', 'n') == '', 'false key entry installed a map')",
			"local static_map = vim.fn.maparg('<F7>', 'n', false, true)",
			"assert(static_map.desc == 'yap: load on key', 'static nop desc ' .. tostring(static_map.desc))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F7>', true, false, true), 'mx', false)",
			"assert(vim.g.keys_static_loaded == nil, 'static nop loaded the plugin')",
			"vim.api.nvim_set_keymap('n', '<F7>', '', { noremap = true })",
			("yap.reload({ { dir = %q, name = 'keys-static' } })"):format(dir),
			"assert(vim.fn.maparg('<F7>', 'n') ~= '', 'reload deleted a user map matching static nop')",
		}, "\n")
	)
end)

test("dispatch: clear ignores nil desc and keys ignores false rhs", function()
	local dispatch = require("yap.internal.dispatch")
	vim.api.nvim_set_keymap("n", "<F10>", "", { noremap = true })
	local removed = dispatch.clear({ { mode = "n", lhs = "<F10>" } })
	assert(removed == 0, "clear matched a nil-desc user map")
	assert(vim.fn.maparg("<F10>", "n") ~= "", "clear deleted a nil-desc user map")
	pcall(vim.keymap.del, "n", "<F10>")
	local ok, err = pcall(dispatch.keys, function()
		return false
	end, "n", "<F11>", {}, false)
	assert(ok, "dispatch.keys(false) errored: " .. tostring(err))
end)

test("startup: deferred key replay preserves count, register and operator", function()
	local normal_dir = new_dir("deferred-key-normal")
	write(
		vim.fs.joinpath(normal_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.deferred_key_plugin = (vim.g.deferred_key_plugin or 0) + 1",
			"vim.keymap.set('n', '<F9>', function() vim.g.deferred_key_count = vim.v.count; vim.g.deferred_key_reg = vim.v.register end)",
		}, "\n")
	)
	local operator_dir = new_dir("deferred-key-operator")
	write(
		vim.fs.joinpath(operator_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.deferred_key_op_plugin = (vim.g.deferred_key_op_plugin or 0) + 1",
			"vim.keymap.set('o', 'gc', 'iw')",
		}, "\n")
	)
	local immediate_dir = new_dir("immediate-key-operator")
	write(
		vim.fs.joinpath(immediate_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.immediate_key_op_plugin = (vim.g.immediate_key_op_plugin or 0) + 1",
			"vim.keymap.set('o', 'gx', 'iw')",
		}, "\n")
	)
	run_child(
		"deferred-key-state",
		table.concat({
			("yap.setup({ { dir = %q, name = 'deferred-key-normal', keys = { '<F9>' } },"):format(normal_dir),
			("  { dir = %q, name = 'deferred-key-operator', keys = { { 'gc', mode = 'o' } } },"):format(operator_dir),
			("  { dir = %q, name = 'immediate-key-operator', keys = { { 'gx', mode = 'o' } } } } )"):format(immediate_dir),
			"vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'hello world' })",
			"vim.api.nvim_win_set_cursor(0, { 1, 0 })",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('\"a3<F9>', true, false, true), 'mx', false)",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('dgc', true, false, true), 'mx', false)",
		}, "\n"),
		table.concat({
			"assert(vim.g.deferred_key_count == 3 and vim.g.deferred_key_reg == 'a', 'deferred count/register: ' .. tostring(vim.g.deferred_key_count) .. '/' .. tostring(vim.g.deferred_key_reg))",
			"assert(vim.deep_equal(vim.api.nvim_buf_get_lines(0, 0, -1, false), { ' world' }), 'deferred operator: ' .. vim.inspect(vim.api.nvim_buf_get_lines(0, 0, -1, false)))",
			"vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'alpha beta' })",
			"vim.api.nvim_win_set_cursor(0, { 1, 0 })",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('dgx', true, false, true), 'mx', false)",
			"assert(vim.deep_equal(vim.api.nvim_buf_get_lines(0, 0, -1, false), { ' beta' }), 'immediate operator: ' .. vim.inspect(vim.api.nvim_buf_get_lines(0, 0, -1, false)))",
		}, "\n")
	)
end)

test("startup: shared key triggers load all plugins once and mode variants detach", function()
	local a = new_dir("keys-shared-a")
	local b = new_dir("keys-shared-b")
	write(vim.fs.joinpath(a, "plugin/plugin.lua"), "vim.g.keys_shared_a = (vim.g.keys_shared_a or 0) + 1\n")
	write(vim.fs.joinpath(b, "plugin/plugin.lua"), "vim.g.keys_shared_b = (vim.g.keys_shared_b or 0) + 1\n")
	run_child(
		"keys-shared",
		table.concat({
			("yap.setup({ { dir = %q, name = 'keys-shared-a', keys = { '<F5>', { '<F6>', mode = { 'n', 'v' } } } },"):format(
				a
			),
			("  { dir = %q, name = 'keys-shared-b', keys = { '<F5>' } } })"):format(b),
		}, "\n"),
		table.concat({
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F5>', true, false, true), 'mx', false)",
			"assert(vim.g.keys_shared_a == 1 and vim.g.keys_shared_b == 1, 'shared key did not load both')",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F5>', true, false, true), 'mx', false)",
			"assert(vim.g.keys_shared_a == 1 and vim.g.keys_shared_b == 1, 'shared key reloaded plugins')",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F6>', true, false, true), 'mx', false)",
			"assert(vim.g.keys_shared_a == 1, 'mode key reloaded plugin')",
			"assert(vim.fn.maparg('<F6>', 'n') == '' and vim.fn.maparg('<F6>', 'v') == '', 'mode variants stayed mapped')",
		}, "\n")
	)
end)

test("startup: command stub completion loads and replays args, bang and range", function()
	local dir = new_dir("cmd-replay")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.cmd_replay_loaded = (vim.g.cmd_replay_loaded or 0) + 1",
			"vim.api.nvim_create_user_command('YapReplayArgs', function(c)",
			"  vim.g.cmd_replay_args = { args = c.args, bang = c.bang, range = c.range, line1 = c.line1, line2 = c.line2, mods = c.mods }",
			"end, { nargs = '*', bang = true, range = true, force = true })",
			"vim.api.nvim_create_user_command('YapReplayComplete', function() end, {",
			"  nargs = '*',",
			"  force = true,",
			"  complete = function() return { 'alpha', 'beta' } end,",
			"})",
		}, "\n")
	)
	run_child(
		"cmd-replay",
		("yap.setup({ { dir = %q, name = 'cmd-replay', cmd = { 'YapReplayArgs', 'YapReplayComplete' } } })"):format(dir),
		table.concat({
			"vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'one', 'two', 'three' })",
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':YapReplayArgs') == 2, 'command stub missing')",
			'vim.cmd([[silent 1,2YapReplayArgs! foo "bar baz"]])',
			"assert(vim.g.cmd_replay_loaded == 1, 'command did not load plugin')",
			"local a = vim.g.cmd_replay_args or {}",
			"assert(a.args == 'foo \"bar baz\"', 'args: ' .. vim.inspect(a.args))",
			"assert(a.bang == true and a.range == 2 and a.line1 == 1 and a.line2 == 2, 'range/bang: ' .. vim.inspect(a))",
			"assert(a.mods == 'silent', 'mods: ' .. tostring(a.mods))",
		}, "\n")
	)
	run_child(
		"cmd-complete",
		("yap.setup({ { dir = %q, name = 'cmd-complete', cmd = 'YapReplayComplete' } })"):format(dir),
		table.concat({
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"local comp = vim.fn.getcompletion('YapReplayComplete al', 'cmdline')",
			"assert(vim.g.cmd_replay_loaded == 1, 'completion did not load plugin')",
			"assert(vim.tbl_contains(comp, 'alpha'), 'completion missing alpha: ' .. vim.inspect(comp))",
		}, "\n")
	)
end)

test("startup: reload replaces triggers and keeps loaded plugins loaded", function()
	local dir = new_dir("reload-triggers")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.reload_trigger_loaded = (vim.g.reload_trigger_loaded or 0) + 1",
			"vim.api.nvim_create_user_command('YapReloadNew', function() vim.g.reload_trigger_ran = true end, { force = true })",
		}, "\n")
	)
	run_child(
		"reload-triggers",
		table.concat({
			("yap.setup({ { dir = %q, name = 'reload-triggers', cmd = 'YapReloadOld', keys = { '<F5>' } } })"):format(dir),
			("yap.reload({ { dir = %q, name = 'reload-triggers', cmd = 'YapReloadNew', keys = { '<F6>' } } })"):format(dir),
		}, "\n"),
		table.concat({
			"assert(vim.fn.maparg('<F5>', 'n') == '', 'old key trigger survived reload')",
			"assert(vim.fn.maparg('<F6>', 'n') ~= '', 'new key trigger missing after reload')",
			"assert(not pcall(vim.cmd, 'YapReloadOld'), 'old command route survived reload')",
			"assert(vim.g.reload_trigger_loaded == nil, 'old command loaded plugin')",
			"vim.cmd('YapReloadNew')",
			"assert(vim.g.reload_trigger_loaded == 1, 'new command did not load plugin')",
			"assert(vim.g.reload_trigger_ran == true, 'new command did not run')",
		}, "\n")
	)
end)

test("startup: failed setup/reload rolls back triggers, preloads, loader state and options", function()
	local old_dir = new_dir("rollback-old")
	write(
		vim.fs.joinpath(old_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.rollback_old_plugin = (vim.g.rollback_old_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapRollbackOldCmd', function()",
			"  vim.g.rollback_old_cmd = (vim.g.rollback_old_cmd or 0) + 1",
			"end, { force = true })",
		}, "\n")
	)
	write(vim.fs.joinpath(old_dir, "lua/rollbackoldmod.lua"), "return { value = 'old' }\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-rollback-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-rollback-new"), "pack", "yap")
	run_child(
		"rollback-reload",
		table.concat({
			("yap.setup({ { dir = %q, name = 'rollback-old', cmd = 'YapRollbackOldCmd', keys = { '<F5>' }, event = 'User YapRollbackOldEvent', module = 'rollbackoldmod', config = function() vim.g.rollback_old_config = (vim.g.rollback_old_config or 0) + 1 end } }, { pack_dir = %q })"):format(
				old_dir,
				old_pack
			),
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':YapRollbackOldCmd') == 2, 'old command stub missing before reload')",
		}, "\n"),
		table.concat({
			"assert(vim.fn.maparg('<F5>', 'n') ~= '', 'old keymap missing before reload')",
			"assert(package.preload.rollbackoldmod ~= nil, 'old preload missing before reload')",
			"local old_compiled = yap.get_compiled()",
			"local old_packpath = vim.o.packpath",
			"local old_rtp = vim.o.runtimepath",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-new', module = 'rollbacknewmod', event = 'User YapRollbackNewEvent', keys = { { '<F6>', rhs = '<Nop>', replace_keycodes = true } } },"):format(
				old_dir
			),
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok, 'late plan failure accepted')",
			"assert(tostring(err):find('load plan', 1, true), tostring(err))",
			"assert(vim.o.packpath == old_packpath, 'failed reload changed packpath')",
			"assert(vim.o.runtimepath == old_rtp, 'failed reload changed runtimepath')",
			"assert(vim.fn.maparg('<F5>', 'n') ~= '', 'old keymap lost on failed reload')",
			"assert(vim.fn.maparg('<F6>', 'n') == '', 'new keymap leaked after failed reload')",
			"assert(package.preload.rollbackoldmod ~= nil, 'old module preload lost on failed reload')",
			"assert(package.preload.rollbacknewmod == nil, 'new module preload leaked after failed reload')",
			"assert(vim.fn.exists(':YapRollbackOldCmd') == 2, 'old command stub lost on failed reload')",
			"assert(yap.get_compiled() == old_compiled, 'last plan replaced on failed reload')",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapRollbackOldEvent' })",
			"assert(vim.g.rollback_old_plugin == 1, 'old event trigger lost: ' .. tostring(vim.g.rollback_old_plugin))",
			"assert(vim.g.rollback_old_config == 1, 'old config did not run: ' .. tostring(vim.g.rollback_old_config))",
			"vim.cmd('YapRollbackOldCmd')",
			"assert(vim.g.rollback_old_cmd == 1, 'old command route lost: ' .. tostring(vim.g.rollback_old_cmd))",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapRollbackNewEvent' })",
			"assert(vim.g.rollback_old_plugin == 1, 'new event trigger leaked')",
			"local packpath_before_compile = vim.o.packpath",
			"local rtp_before_compile = vim.o.runtimepath",
			"local ok_compile, err_compile = pcall(yap.setup, { { 'author/bad', event = 'User Bad' .. string.char(0) .. 'Event' } }, { pack_dir = new_pack })",
			"assert(not ok_compile and tostring(err_compile):find('control', 1, true), tostring(err_compile))",
			"assert(vim.o.packpath == packpath_before_compile, 'compile failure changed packpath')",
			"assert(vim.o.runtimepath == rtp_before_compile, 'compile failure changed runtimepath')",
			"assert(yap.get_compiled() == old_compiled, 'compile failure replaced last plan')",
		}, "\n")
	)
end)

test("startup: failed setup restores pre-existing callback, empty, <Nop> and buffer keymaps", function()
	local dir = new_dir("rollback-user-maps")
	local pack = vim.fs.joinpath(new_dir("pack-rollback-user-maps"), "pack", "yap")
	run_child(
		"rollback-user-maps",
		"",
		table.concat({
			"local buf = vim.api.nvim_get_current_buf()",
			"vim.keymap.set('n', '<F5>', function() vim.g.user_cb = (vim.g.user_cb or 0) + 1 end, { desc = 'user cb', silent = true })",
			"vim.api.nvim_set_keymap('n', '<F6>', '', { noremap = true, silent = true, desc = 'user empty' })",
			"vim.api.nvim_set_keymap('n', '<F7>', '<Nop>', { noremap = true, desc = 'user nop' })",
			"vim.keymap.set('n', '<F8>', function() vim.g.user_buf_cb = true end, { buffer = buf, desc = 'user buf cb' })",
			"local before5 = vim.fn.maparg('<F5>', 'n', false, true)",
			"local before6 = vim.fn.maparg('<F6>', 'n', false, true)",
			"local before7 = vim.fn.maparg('<F7>', 'n', false, true)",
			"local before8",
			"for _, km in ipairs(vim.api.nvim_buf_get_keymap(buf, 'n')) do",
			"  if km.lhs == '<F8>' then before8 = km end",
			"end",
			"assert(before5.callback and before6.rhs == '' and before7.rhs == '<Nop>' and before8 and before8.callback, 'fixture maps missing')",
			("local ok, err = pcall(yap.setup, { { dir = %q, name = 'rollback-user-maps', keys = { '<F5>', '<F6>', '<F7>', '<F8>', { '<F9>', rhs = '<Nop>', replace_keycodes = true } } } }, { pack_dir = %q })"):format(
				dir,
				pack
			),
			"assert(not ok, 'late plan failure accepted')",
			"assert(tostring(err):find('load plan', 1, true), tostring(err))",
			"assert(yap.get_compiled() == nil, 'failed initial setup installed last plan')",
			"local after5 = vim.fn.maparg('<F5>', 'n', false, true)",
			"local after6 = vim.fn.maparg('<F6>', 'n', false, true)",
			"local after7 = vim.fn.maparg('<F7>', 'n', false, true)",
			"assert(after5.callback == before5.callback and after5.desc == 'user cb' and after5.silent == 1, 'callback map not restored: ' .. vim.inspect(after5))",
			"assert(after6.rhs == '' and after6.desc == 'user empty' and after6.silent == 1, 'empty rhs map not restored: ' .. vim.inspect(after6))",
			"assert(after7.rhs == '<Nop>' and after7.desc == 'user nop', '<Nop> map not restored: ' .. vim.inspect(after7))",
			"local after8",
			"for _, km in ipairs(vim.api.nvim_buf_get_keymap(buf, 'n')) do",
			"  if km.lhs == '<F8>' then after8 = km end",
			"end",
			"assert(after8 and after8.callback == before8.callback and after8.desc == 'user buf cb', 'buffer map not restored: ' .. vim.inspect(after8))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F5>', true, true, true), 'x', false)",
			"assert(vim.g.user_cb == 1, 'restored callback map did not run: ' .. tostring(vim.g.user_cb))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F8>', true, true, true), 'x', false)",
			"assert(vim.g.user_buf_cb == true, 'restored buffer callback map did not run')",
		}, "\n")
	)
end)

test("startup: failed initial setup leaves no trigger groups or keymaps", function()
	local dir = new_dir("rollback-initial")
	local pack = vim.fs.joinpath(new_dir("pack-rollback-initial"), "pack", "yap")
	run_child(
		"rollback-initial",
		"",
		table.concat({
			"local old_packpath = vim.o.packpath",
			"local old_rtp = vim.o.runtimepath",
			("local ok, err = pcall(yap.setup, { { dir = %q, name = 'rollback-initial', keys = { { '<F6>', rhs = '<Nop>', replace_keycodes = true } } } }, { pack_dir = %q })"):format(
				dir,
				pack
			),
			"assert(not ok, 'late plan failure accepted')",
			"assert(tostring(err):find('load plan', 1, true), tostring(err))",
			"assert(yap.get_compiled() == nil, 'failed initial setup installed last plan')",
			"assert(vim.o.packpath == old_packpath, 'failed initial setup changed packpath')",
			"assert(vim.o.runtimepath == old_rtp, 'failed initial setup changed runtimepath')",
			"assert(vim.fn.maparg('<F6>', 'n') == '', 'failed initial setup leaked keymap')",
			"for _, autocmd in ipairs(vim.api.nvim_get_autocmds({})) do",
			"  assert(not (autocmd.group_name or ''):match('^yap_'), 'failed initial setup leaked augroup: ' .. tostring(autocmd.group_name))",
			"end",
		}, "\n")
	)
end)

test("startup: failed reload after module/key application rolls back partial plan", function()
	local old_dir = new_dir("rollback-late-old")
	write(
		vim.fs.joinpath(old_dir, "plugin/plugin.lua"),
		"vim.g.rollback_late_old_plugin = (vim.g.rollback_late_old_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(old_dir, "lua/rollbacklatemod.lua"), "return { value = 'old' }\n")
	local bad_dir = new_dir("rollback-late-bad")
	write(vim.fs.joinpath(bad_dir, "plugin/plugin.lua"), "error('rollback late plugin boom')\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-rollback-late-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-rollback-late-new"), "pack", "yap")
	run_child(
		"rollback-late",
		("yap.setup({ { dir = %q, name = 'rollback-late-old', cmd = 'YapRollbackLateOld', keys = { '<F5>' }, event = 'User YapRollbackLateOld', module = 'rollbacklatemod' } }, { pack_dir = %q })"):format(
			old_dir,
			old_pack
		),
		table.concat({
			"local old_compiled = yap.get_compiled()",
			"local old_packpath = vim.o.packpath",
			"local old_rtp = vim.o.runtimepath",
			"vim.bo.filetype = 'lua'",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-late-bad', ft = 'lua', module = 'rollbacklatemod', keys = { '<F7>' } },"):format(
				bad_dir
			),
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok and tostring(err):find('rollback late plugin boom', 1, true), tostring(err))",
			"assert(vim.o.packpath == old_packpath, 'late failure changed packpath')",
			"assert(vim.o.runtimepath == old_rtp, 'late failure changed runtimepath')",
			"assert(vim.fn.maparg('<F5>', 'n') ~= '', 'old keymap lost after late failure')",
			"assert(vim.fn.maparg('<F7>', 'n') == '', 'new keymap leaked after late failure')",
			"assert(package.preload.rollbacklatemod ~= nil, 'old module preload lost after late failure')",
			"assert(yap.get_compiled() == old_compiled, 'last plan replaced after late failure')",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapRollbackLateOld' })",
			"assert(vim.g.rollback_late_old_plugin == 1, 'old event lost after late failure')",
		}, "\n")
	)
end)

test("startup: successful reload clears old command stubs and installs new ones", function()
	local dir = new_dir("reload-stub")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.reload_stub_plugin = true\n")
	run_child(
		"reload-stub",
		("yap.setup({ { dir = %q, name = 'reload-stub', cmd = 'YapReloadStubOld' } })"):format(dir),
		table.concat({
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':YapReloadStubOld') == 2, 'old stub not installed')",
			("yap.reload({ { dir = %q, name = 'reload-stub', cmd = 'YapReloadStubNew' } })"):format(dir),
			"assert(vim.fn.exists(':YapReloadStubOld') == 0, 'old stub survived reload')",
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':YapReloadStubNew') == 2, 'new stub not installed')",
			"assert(vim.fn.exists(':YapReloadStubOld') == 0, 'old stub returned after reload')",
		}, "\n")
	)
end)

test("startup: failed plan rolls back command stubs replaced during init", function()
	local old_dir = new_dir("rollback-stub-old")
	write(
		vim.fs.joinpath(old_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.rollback_stub_old_loaded = (vim.g.rollback_stub_old_loaded or 0) + 1",
			"vim.api.nvim_create_user_command('YapRollbackStubOld', function() vim.g.rollback_stub_old_cmd = true end, { force = true })",
		}, "\n")
	)
	local new_dir_path = new_dir("rollback-stub-new")
	write(
		vim.fs.joinpath(new_dir_path, "plugin/plugin.lua"),
		"vim.g.rollback_stub_new_loaded = (vim.g.rollback_stub_new_loaded or 0) + 1\n"
	)
	local bad_dir = new_dir("rollback-stub-bad")
	write(vim.fs.joinpath(bad_dir, "plugin/plugin.lua"), "error('stub reload boom')\n")
	run_child(
		"rollback-stub-reload",
		table.concat({
			("yap.setup({ { dir = %q, name = 'rollback-stub-old', cmd = 'YapRollbackStubOld' } })"):format(old_dir),
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':YapRollbackStubOld') == 2, 'old stub missing before reload')",
		}, "\n"),
		table.concat({
			"vim.bo.filetype = 'lua'",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-stub-new', cmd = { 'YapRollbackStubOld', 'YapRollbackStubNew' }, init = function() vim.api.nvim_exec_autocmds('CmdlineEnter', {}) end },"):format(
				new_dir_path
			),
			("  { dir = %q, name = 'rollback-stub-bad', ft = 'lua' },"):format(bad_dir),
			"})",
			"assert(not ok and tostring(err):find('stub reload boom', 1, true), tostring(err))",
			"assert(vim.fn.exists(':YapRollbackStubOld') == 2, 'old stub lost after failed reload')",
			"assert(vim.fn.exists(':YapRollbackStubNew') == 0, 'new stub leaked after failed reload')",
			"vim.cmd('YapRollbackStubOld')",
			"assert(vim.g.rollback_stub_old_loaded == 1, 'old stub callback lost: ' .. tostring(vim.g.rollback_stub_old_loaded))",
			"assert(vim.g.rollback_stub_old_cmd == true, 'old command did not replay after rollback')",
			"assert(vim.g.rollback_stub_new_loaded == nil, 'new stub callback leaked: ' .. tostring(vim.g.rollback_stub_new_loaded))",
		}, "\n")
	)

	local init_new = new_dir("rollback-stub-init-new")
	local bad_ft = new_dir("rollback-stub-init-bad")
	write(vim.fs.joinpath(bad_ft, "ftdetect/bad.lua"), "error('stub init boom')\n")
	run_child(
		"rollback-stub-initial",
		"",
		table.concat({
			"vim.bo.filetype = 'lua'",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-stub-init-new', cmd = 'YapRollbackStubInitNew', init = function() vim.api.nvim_exec_autocmds('CmdlineEnter', {}) end },"):format(
				init_new
			),
			("  { dir = %q, name = 'rollback-stub-init-bad', ft = 'lua' },"):format(bad_ft),
			"})",
			"assert(not ok and tostring(err):find('stub init boom', 1, true), tostring(err))",
			"assert(vim.fn.exists(':YapRollbackStubInitNew') == 0, 'failed initial setup leaked new stub')",
			"assert(yap.get_compiled() == nil, 'failed initial setup installed plan')",
		}, "\n")
	)
end)

test("startup: failed setup rollback preserves user runtimepath and packpath edits", function()
	local initial_pack = vim.fs.joinpath(new_dir("pack-opt-initial"), "pack", "yap")
	local user_rtp = new_dir("opt-user-rtp-initial")
	local user_pack = new_dir("opt-user-pack-initial")
	local hook_dir = new_dir("opt-init-hook")
	local bad_ft = new_dir("opt-bad-ft")
	write(vim.fs.joinpath(bad_ft, "ftdetect/bad.lua"), "error('option rollback boom')\n")
	run_child(
		"rollback-option-initial",
		table.concat({
			"local old_rtp = vim.o.runtimepath",
			"local old_pack = vim.o.packpath",
			("local user_rtp = %q"):format(user_rtp),
			("local user_pack = %q"):format(user_pack),
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'opt-init-hook', init = function() vim.o.runtimepath = user_rtp .. ',' .. vim.o.runtimepath; vim.o.packpath = user_pack .. ',' .. vim.o.packpath end, ft = 'lua' },"):format(
				hook_dir
			),
			("  { dir = %q, name = 'opt-bad-ft', ft = 'lua' },"):format(bad_ft),
			("}, { pack_dir = %q })"):format(initial_pack),
			"assert(not ok and tostring(err):find('option rollback boom', 1, true), tostring(err))",
			"assert(vim.o.runtimepath == user_rtp .. ',' .. old_rtp, 'rtp rollback erased user edit: ' .. vim.o.runtimepath)",
			"assert(vim.o.packpath == user_pack .. ',' .. old_pack, 'packpath rollback erased user edit: ' .. vim.o.packpath)",
			"assert(yap.get_compiled() == nil, 'failed initial setup installed plan')",
		}, "\n"),
		"assert(yap.get_compiled() == nil, 'failed initial setup installed plan after startup')"
	)

	local old_dir = new_dir("opt-old")
	write(vim.fs.joinpath(old_dir, "plugin/plugin.lua"), "vim.g.opt_old_plugin = (vim.g.opt_old_plugin or 0) + 1\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-opt-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-opt-new"), "pack", "yap")
	local user_rtp_reload = new_dir("opt-user-rtp-reload")
	local user_pack_reload = new_dir("opt-user-pack-reload")
	local hook_reload = new_dir("opt-hook-reload")
	local new_bad = new_dir("opt-reload-bad")
	write(vim.fs.joinpath(new_bad, "plugin/plugin.lua"), "error('option reload boom')\n")
	run_child(
		"rollback-option-reload",
		("yap.setup({ { dir = %q, name = 'opt-old' } }, { pack_dir = %q })"):format(old_dir, old_pack),
		table.concat({
			"local old_rtp = vim.o.runtimepath",
			"local old_pack = vim.o.packpath",
			("assert(old_rtp:find(%q, 1, true), 'old plugin dir missing from rtp: ' .. old_rtp)"):format(old_dir),
			("local user_rtp = %q"):format(user_rtp_reload),
			("local user_pack = %q"):format(user_pack_reload),
			"vim.bo.filetype = 'lua'",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'opt-hook-reload', init = function() vim.o.runtimepath = user_rtp .. ',' .. vim.o.runtimepath; vim.o.packpath = user_pack .. ',' .. vim.o.packpath end },"):format(
				hook_reload
			),
			("  { dir = %q, name = 'opt-new-bad', ft = 'lua' },"):format(new_bad),
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok and tostring(err):find('option reload boom', 1, true), tostring(err))",
			"assert(vim.o.runtimepath == user_rtp .. ',' .. old_rtp, 'reload rtp rollback wrong: ' .. vim.o.runtimepath)",
			"assert(vim.o.packpath == user_pack .. ',' .. old_pack, 'reload packpath rollback wrong: ' .. vim.o.packpath)",
			("assert(not vim.o.runtimepath:find(%q, 1, true), 'new bad dir leaked on rtp')"):format(new_bad),
		}, "\n")
	)
end)

test("startup: failed reload preserves loaded plugins and failed/missing loader state", function()
	local loaded_dir = new_dir("rollback-loader-loaded")
	write(
		vim.fs.joinpath(loaded_dir, "plugin/plugin.lua"),
		"vim.g.rollback_loaded_plugin = (vim.g.rollback_loaded_plugin or 0) + 1\n"
	)
	local failed_dir = new_dir("rollback-loader-failed")
	write(
		vim.fs.joinpath(failed_dir, "plugin/plugin.lua"),
		"vim.g.rollback_failed_attempts = (vim.g.rollback_failed_attempts or 0) + 1\n"
	)
	local missing_dir = vim.fs.joinpath(new_dir("rollback-loader-missing"), "gone")
	local bad_ft = new_dir("rollback-loader-bad")
	write(vim.fs.joinpath(bad_ft, "plugin/plugin.lua"), "error('loader reload boom')\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-loader-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-loader-new"), "pack", "yap")
	run_child(
		"rollback-loader",
		table.concat({
			"vim.notify = function() end",
			"yap.setup({",
			("  { dir = %q, name = 'rollback-loaded', config = function() vim.g.rollback_loaded_config = (vim.g.rollback_loaded_config or 0) + 1 end },"):format(
				loaded_dir
			),
			("  { dir = %q, name = 'rollback-failed', event = 'User YapRollbackFailed', module = 'missing_rollback_module' },"):format(
				failed_dir
			),
			("  { dir = %q, name = 'rollback-missing', event = 'User YapRollbackMissing' },"):format(missing_dir),
			("}, { pack_dir = %q })"):format(old_pack),
		}, "\n"),
		table.concat({
			"assert(vim.g.rollback_loaded_plugin == 1, 'old loaded plugin count: ' .. tostring(vim.g.rollback_loaded_plugin))",
			"assert(vim.g.rollback_loaded_config == 1, 'old loaded config count: ' .. tostring(vim.g.rollback_loaded_config))",
			"pcall(vim.api.nvim_exec_autocmds, 'User', { pattern = 'YapRollbackFailed' })",
			"pcall(vim.api.nvim_exec_autocmds, 'User', { pattern = 'YapRollbackMissing' })",
			"local loader = require('yap.plan').shared_loader()",
			"assert(loader.by_id['rollback-failed'].failed == true, 'failed fixture missing')",
			"assert(loader.by_id['rollback-missing'].failed == true, 'missing fixture missing')",
			"assert(vim.g.rollback_failed_attempts == 1, 'failed fixture attempt count: ' .. tostring(vim.g.rollback_failed_attempts))",
			"vim.bo.filetype = 'lua'",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-loaded', config = function() vim.g.rollback_loaded_config = (vim.g.rollback_loaded_config or 0) + 1 end },"):format(
				loaded_dir
			),
			("  { dir = %q, name = 'rollback-failed', event = 'User YapRollbackFailed', module = 'missing_rollback_module' },"):format(
				failed_dir
			),
			("  { dir = %q, name = 'rollback-missing', event = 'User YapRollbackMissing' },"):format(missing_dir),
			("  { dir = %q, name = 'rollback-bad', ft = 'lua' },"):format(bad_ft),
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok and tostring(err):find('loader reload boom', 1, true), tostring(err))",
			"assert(vim.g.rollback_loaded_plugin == 1, 'failed reload re-sourced loaded plugin: ' .. tostring(vim.g.rollback_loaded_plugin))",
			"assert(vim.g.rollback_loaded_config == 1, 'failed reload reconfigured loaded plugin: ' .. tostring(vim.g.rollback_loaded_config))",
			"assert(vim.g.rollback_failed_attempts == 1, 'failed reload retried failed plugin: ' .. tostring(vim.g.rollback_failed_attempts))",
			"local after = require('yap.plan').shared_loader()",
			"assert(after.by_id['rollback-failed'].failed == true and after.by_id['rollback-failed'].processed == true, 'failed recovery state lost')",
			"assert(after.by_id['rollback-missing'].failed == true and after.by_id['rollback-missing'].processed == true, 'missing recovery state lost')",
		}, "\n")
	)
end)

test("startup: failed reload restores pending startup load records and runtimepath", function()
	local old_dir = new_dir("rollback-pending-old")
	write(
		vim.fs.joinpath(old_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.rollback_pending_plugin = (vim.g.rollback_pending_plugin or 0) + 1",
			"local group = vim.api.nvim_create_augroup('YapRollbackPendingFT', { clear = true })",
			"vim.api.nvim_create_autocmd('FileType', { group = group, pattern = 'lua', callback = function()",
			"  vim.g.rollback_pending_ft_replay = (vim.g.rollback_pending_ft_replay or 0) + 1",
			"end })",
		}, "\n")
	)
	write(
		vim.fs.joinpath(old_dir, "after/plugin/plugin.lua"),
		"vim.g.rollback_pending_after = (vim.g.rollback_pending_after or 0) + 1\n"
	)
	local bad_ft = new_dir("rollback-pending-bad")
	write(vim.fs.joinpath(bad_ft, "ftdetect/bad.lua"), "error('pending rollback boom')\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-pending-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-pending-new"), "pack", "yap")
	run_child(
		"rollback-pending",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'rollback-pending', ft = 'lua', config = function() vim.g.rollback_pending_config = (vim.g.rollback_pending_config or 0) + 1 end },"):format(
				old_dir
			),
			("}, { pack_dir = %q })"):format(old_pack),
			"vim.bo.filetype = 'lua'",
			"local before = require('yap.plan').shared_loader()",
			"assert(before.by_id['rollback-pending'] and before.by_id['rollback-pending'].pending, 'fixture pending record missing')",
			"assert(not before.by_id['rollback-pending'].pending.hooks_ran, 'fixture pending hooks already ran')",
			("assert(vim.o.runtimepath:find(%q, 1, true), 'fixture old rtp missing')"):format(old_dir),
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-pending-bad', ft = 'lua' },"):format(bad_ft),
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok and tostring(err):find('pending rollback boom', 1, true), tostring(err))",
			"local after = require('yap.plan').shared_loader()",
			"assert(after.by_id['rollback-pending'] and after.by_id['rollback-pending'].pending, 'failed reload lost pending record')",
			"assert(not after.by_id['rollback-pending'].pending.hooks_ran, 'failed reload ran pending hooks')",
			"local in_order = false",
			"for _, id in ipairs(after.pending_order) do if id == 'rollback-pending' then in_order = true end end",
			"assert(in_order, 'failed reload lost pending_order entry')",
			("assert(vim.o.runtimepath:find(%q, 1, true), 'failed reload removed old pending rtp')"):format(old_dir),
			"assert(yap.get_compiled() ~= nil, 'failed reload lost compiled plan')",
		}, "\n"),
		table.concat({
			"assert(vim.g.rollback_pending_plugin == 1, 'pending plugin count: ' .. tostring(vim.g.rollback_pending_plugin))",
			"assert(vim.g.rollback_pending_after == 1, 'pending after count: ' .. tostring(vim.g.rollback_pending_after))",
			"assert(vim.g.rollback_pending_config == 1, 'pending config count: ' .. tostring(vim.g.rollback_pending_config))",
			"assert(vim.g.rollback_pending_ft_replay == 1, 'pending replay lost: ' .. tostring(vim.g.rollback_pending_ft_replay))",
		}, "\n")
	)
end)

test("startup: failed reload removes deferred command proxies without disturbing old plan proxies", function()
	local old_dir = new_dir("rollback-proxy-old")
	write(
		vim.fs.joinpath(old_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.rollback_proxy_old_plugin = (vim.g.rollback_proxy_old_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapRollbackProxyOldCmd', function()",
			"  vim.g.rollback_proxy_old_cmd = (vim.g.rollback_proxy_old_cmd or 0) + 1",
			"end, { force = true })",
		}, "\n")
	)
	write(vim.fs.joinpath(old_dir, "lua/rollbackproxyoldmod.lua"), "return { value = 'old' }\n")
	local old_trigger_dir = new_dir("rollback-proxy-old-trigger")
	write(
		vim.fs.joinpath(old_trigger_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.rollback_proxy_old_trigger_plugin = (vim.g.rollback_proxy_old_trigger_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapRollbackProxyOldTriggerCmd', function()",
			"  vim.g.rollback_proxy_old_trigger_cmd = (vim.g.rollback_proxy_old_trigger_cmd or 0) + 1",
			"end, { force = true })",
		}, "\n")
	)
	write(vim.fs.joinpath(old_trigger_dir, "lua/rollbackproxyoldtriggermod.lua"), "return { value = 'old-trigger' }\n")
	local new_dir_path = new_dir("rollback-proxy-new")
	write(
		vim.fs.joinpath(new_dir_path, "plugin/plugin.lua"),
		table.concat({
			"vim.g.rollback_proxy_new_plugin = (vim.g.rollback_proxy_new_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapRollbackProxyNewCmd', function() vim.g.rollback_proxy_new_cmd = true end, { force = true })",
			"vim.api.nvim_create_user_command('YapRollbackProxyNewLoose', function() vim.g.rollback_proxy_new_loose = true end, { force = true })",
		}, "\n")
	)
	write(vim.fs.joinpath(new_dir_path, "lua/rollbackproxynewmod.lua"), "return { value = 'new' }\n")
	local bad_dir = new_dir("rollback-proxy-bad")
	write(vim.fs.joinpath(bad_dir, "ftdetect/bad.lua"), "error('proxy rollback boom')\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-proxy-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-proxy-new"), "pack", "yap")
	run_child(
		"rollback-proxy",
		table.concat({
			("yap.setup({ { dir = %q, name = 'rollback-proxy-old', cmd = 'YapRollbackProxyOldCmd', module = 'rollbackproxyoldmod', config = function() vim.g.rollback_proxy_old_config = (vim.g.rollback_proxy_old_config or 0) + 1 end }, { dir = %q, name = 'rollback-proxy-old-trigger', event = 'User YapRollbackProxyOldEvent', keys = { '<F5>' }, module = 'rollbackproxyoldtriggermod', config = function() vim.g.rollback_proxy_old_trigger_config = (vim.g.rollback_proxy_old_trigger_config or 0) + 1 end } }, { pack_dir = %q })"):format(
				old_dir,
				old_trigger_dir,
				old_pack
			),
			"vim.cmd('YapRollbackProxyOldCmd')",
			"local old_vimenter_ids = {}",
			"for _, autocmd in ipairs(vim.api.nvim_get_autocmds({ event = 'VimEnter' })) do old_vimenter_ids[autocmd.id] = true end",
			"local old_compiled = yap.get_compiled()",
			"local ok_bad, err_bad = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-proxy-new', cmd = { 'YapRollbackProxyNewCmd', 'YapRollbackProxyNewLoose' }, module = 'rollbackproxynewmod', init = function()"):format(
				new_dir_path
			),
			"    vim.cmd('YapRollbackProxyNewCmd')",
			"    vim.api.nvim_exec_autocmds('CmdUndefined', { pattern = 'YapRollbackProxyNewLoose' })",
			"  end },",
			("  { dir = %q, name = 'rollback-proxy-bad', ft = 'lua' },"):format(bad_dir),
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok_bad and tostring(err_bad):find('proxy rollback boom', 1, true), tostring(err_bad))",
			"assert(yap.get_compiled() == old_compiled, 'failed reload replaced plan')",
			"assert(vim.fn.exists(':YapRollbackProxyNewCmd') == 0, 'new queued proxy leaked')",
			"assert(vim.fn.exists(':YapRollbackProxyNewLoose') == 0, 'new loose proxy leaked')",
			"for _, autocmd in ipairs(vim.api.nvim_get_autocmds({ event = 'VimEnter' })) do",
			"  assert(old_vimenter_ids[autocmd.id], 'failed reload leaked VimEnter autocmd ' .. tostring(autocmd.id))",
			"end",
			"assert(vim.fn.maparg('<F5>', 'n') ~= '', 'old keymap lost')",
			"assert(package.preload.rollbackproxyoldtriggermod ~= nil, 'old preload lost')",
			"assert(package.preload.rollbackproxynewmod == nil, 'new preload leaked')",
		}, "\n"),
		table.concat({
			"assert(vim.g.rollback_proxy_old_plugin == 1, 'old plugin count: ' .. tostring(vim.g.rollback_proxy_old_plugin))",
			"assert(vim.g.rollback_proxy_old_cmd == 1, 'old deferred command replay lost: ' .. tostring(vim.g.rollback_proxy_old_cmd))",
			"assert(vim.g.rollback_proxy_old_config == 1, 'old config count: ' .. tostring(vim.g.rollback_proxy_old_config))",
			"assert(vim.g.rollback_proxy_new_plugin == nil, 'new plugin leaked: ' .. tostring(vim.g.rollback_proxy_new_plugin))",
			"assert(vim.g.rollback_proxy_new_cmd == nil and vim.g.rollback_proxy_new_loose == nil, 'new command replayed')",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapRollbackProxyOldEvent' })",
			"assert(vim.g.rollback_proxy_old_trigger_plugin == 1, 'old event trigger lost: ' .. tostring(vim.g.rollback_proxy_old_trigger_plugin))",
			"assert(vim.g.rollback_proxy_old_trigger_config == 1, 'old trigger config lost: ' .. tostring(vim.g.rollback_proxy_old_trigger_config))",
			"vim.cmd('YapRollbackProxyOldTriggerCmd')",
			"assert(vim.g.rollback_proxy_old_trigger_cmd == 1, 'old trigger command lost')",
		}, "\n")
	)
end)

test("startup: failed reload preserves partial pending hook and early-source progress", function()
	local old_dir = new_dir("rollback-partial-old")
	write(
		vim.fs.joinpath(old_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.rollback_partial_plugin = (vim.g.rollback_partial_plugin or 0) + 1",
			"local group = vim.api.nvim_create_augroup('YapRollbackPartialFT', { clear = true })",
			"vim.api.nvim_create_autocmd('FileType', { group = group, pattern = 'lua', callback = function()",
			"  vim.g.rollback_partial_ft_replay = (vim.g.rollback_partial_ft_replay or 0) + 1",
			"end })",
		}, "\n")
	)
	write(
		vim.fs.joinpath(old_dir, "after/plugin/plugin.lua"),
		"vim.g.rollback_partial_after = (vim.g.rollback_partial_after or 0) + 1\n"
	)
	write(vim.fs.joinpath(old_dir, "lua/rollbackpartialmod.lua"), "return { value = 'old' }\n")
	local bad_ft = new_dir("rollback-partial-bad")
	write(vim.fs.joinpath(bad_ft, "ftdetect/bad.lua"), "error('partial pending rollback boom')\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-partial-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-partial-new"), "pack", "yap")
	local old_spec = ("  { dir = %q, name = 'rollback-partial-old', ft = 'lua', module = 'rollbackpartialmod', config = function() vim.g.rollback_partial_config = (vim.g.rollback_partial_config or 0) + 1 end },"):format(
		old_dir
	)
	run_child(
		"rollback-partial-pending",
		table.concat({
			"yap.setup({",
			old_spec,
			("}, { pack_dir = %q })"):format(old_pack),
			"vim.bo.filetype = 'lua'",
			"local before = require('yap.plan').shared_loader()",
			"assert(before.by_id['rollback-partial-old'] and before.by_id['rollback-partial-old'].pending, 'fixture pending missing')",
			"assert(not before.by_id['rollback-partial-old'].pending.hooks_ran, 'fixture hooks already ran')",
			"local old_compiled = yap.get_compiled()",
			"local ok, err = pcall(yap.setup, {",
			old_spec,
			("  { dir = %q, name = 'rollback-partial-bad', ft = 'lua', init = function()"):format(bad_ft),
			"    vim.g.rollback_partial_new_init = (vim.g.rollback_partial_new_init or 0) + 1",
			"    assert(require('rollbackpartialmod').value == 'old', 'old module not loaded')",
			"  end },",
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok and tostring(err):find('partial pending rollback boom', 1, true), tostring(err))",
			"assert(yap.get_compiled() == old_compiled, 'failed reload replaced plan')",
			"local after = require('yap.plan').shared_loader()",
			"local rec = after.by_id['rollback-partial-old']",
			"assert(rec and rec.pending, 'old pending record lost')",
			"assert(rec.pending.hooks_ran == true, 'partial hook progress lost')",
			"assert(rec.pending.plugin_sourced == true, 'early plugin source progress lost')",
			("assert(after.pre_sourced_rtp[%q] == true, 'pre_sourced_rtp flag missing')"):format(old_dir),
			("assert(not vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'early-sourced pending dir not hidden until finalizer')"):format(
				old_dir
			),
			"assert(vim.g.rollback_partial_new_init == 1, 'new init did not run')",
			"assert(vim.g.rollback_partial_config == 1, 'partial config count: ' .. tostring(vim.g.rollback_partial_config))",
		}, "\n"),
		table.concat({
			"assert(vim.g.rollback_partial_plugin == 1, 'pending plugin sourced twice: ' .. tostring(vim.g.rollback_partial_plugin))",
			"assert(vim.g.rollback_partial_after == 1, 'pending after count: ' .. tostring(vim.g.rollback_partial_after))",
			"assert(vim.g.rollback_partial_config == 1, 'pending config ran again at finalization: ' .. tostring(vim.g.rollback_partial_config))",
			"assert(vim.g.rollback_partial_ft_replay == 1, 'pending ft replay lost: ' .. tostring(vim.g.rollback_partial_ft_replay))",
			"assert(vim.g.rollback_partial_new_init == 1, 'new init side effect changed')",
		}, "\n")
	)
end)

test("startup: failed reload restores module triggers, submodule searcher and auto-module loader", function()
	local old_mod = new_dir("rollback-mod-old")
	write(
		vim.fs.joinpath(old_mod, "plugin/plugin.lua"),
		"vim.g.rollback_oldmod_plugin = (vim.g.rollback_oldmod_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(old_mod, "lua/rollbackoldmod/init.lua"), "return { value = 'old-root' }\n")
	write(vim.fs.joinpath(old_mod, "lua/rollbackoldmod/sub.lua"), "return { value = 'old-sub' }\n")
	local old_pre = new_dir("rollback-mod-old-pre")
	write(
		vim.fs.joinpath(old_pre, "plugin/plugin.lua"),
		"vim.g.rollback_oldpre_plugin = (vim.g.rollback_oldpre_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(old_pre, "lua/rollbackoldpre.lua"), "return { value = 'old-pre' }\n")
	local old_auto = new_dir("rollback-auto-old")
	write(
		vim.fs.joinpath(old_auto, "plugin/plugin.lua"),
		"vim.g.rollback_oldauto_plugin = (vim.g.rollback_oldauto_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(old_auto, "lua/rollbackoldauto.lua"), "return { value = 'old-auto' }\n")
	local new_shared = new_dir("rollback-mod-new-shared")
	write(
		vim.fs.joinpath(new_shared, "plugin/plugin.lua"),
		"vim.g.rollback_newshared_plugin = (vim.g.rollback_newshared_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(new_shared, "lua/rollbackoldpre.lua"), "return { value = 'new-pre' }\n")
	local new_only = new_dir("rollback-mod-new-only")
	write(
		vim.fs.joinpath(new_only, "plugin/plugin.lua"),
		"vim.g.rollback_newonly_plugin = (vim.g.rollback_newonly_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(new_only, "lua/rollbacknewonlymod.lua"), "return { value = 'new-only' }\n")
	local new_auto = new_dir("rollback-auto-new")
	write(
		vim.fs.joinpath(new_auto, "plugin/plugin.lua"),
		"vim.g.rollback_newauto_plugin = (vim.g.rollback_newauto_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(new_auto, "lua/rollbacknewauto.lua"), "return { value = 'new-auto' }\n")
	local bad_ft = new_dir("rollback-mod-bad")
	write(vim.fs.joinpath(bad_ft, "plugin/plugin.lua"), "error('module reload boom')\n")
	local old_pack = vim.fs.joinpath(new_dir("pack-mod-old"), "pack", "yap")
	local new_pack = vim.fs.joinpath(new_dir("pack-mod-new"), "pack", "yap")
	run_child(
		"rollback-modules-reload",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'rollback-oldmod', module = 'rollbackoldmod' },"):format(old_mod),
			("  { dir = %q, name = 'rollback-oldpre', module = 'rollbackoldpre' },"):format(old_pre),
			("  { dir = %q, name = 'rollback-oldauto', lazy = true },"):format(old_auto),
			("}, { pack_dir = %q })"):format(old_pack),
		}, "\n"),
		table.concat({
			"local loader_count = #package.loaders",
			"vim.bo.filetype = 'lua'",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-newshared', module = 'rollbackoldpre' },"):format(new_shared),
			("  { dir = %q, name = 'rollback-newonly', module = 'rollbacknewonlymod' },"):format(new_only),
			("  { dir = %q, name = 'rollback-newauto', lazy = true },"):format(new_auto),
			("  { dir = %q, name = 'rollback-mod-bad', ft = 'lua' },"):format(bad_ft),
			("}, { pack_dir = %q })"):format(new_pack),
			"assert(not ok and tostring(err):find('module reload boom', 1, true), tostring(err))",
			"assert(#package.loaders == loader_count, 'searcher count changed: ' .. #package.loaders .. ' vs ' .. loader_count)",
			"assert(package.preload.rollbackoldmod ~= nil, 'old preload lost after failed reload')",
			"assert(package.preload.rollbackoldpre ~= nil, 'old same-name preload lost after failed reload')",
			"assert(package.preload.rollbacknewonlymod == nil, 'new preload leaked after failed reload')",
			"local pre = require('rollbackoldpre')",
			"assert(pre.value == 'old-pre', 'old preload callback wrong: ' .. tostring(pre.value))",
			"assert(vim.g.rollback_oldpre_plugin == 1, 'old preload plugin count: ' .. tostring(vim.g.rollback_oldpre_plugin))",
			"assert(vim.g.rollback_newshared_plugin == nil, 'new shared preload plugin leaked')",
			"local sub = require('rollbackoldmod.sub')",
			"assert(sub.value == 'old-sub', 'submodule trigger wrong: ' .. tostring(sub.value))",
			"assert(vim.g.rollback_oldmod_plugin == 1, 'old module plugin count: ' .. tostring(vim.g.rollback_oldmod_plugin))",
			"assert(vim.g.rollback_newshared_plugin == nil, 'new shared preload plugin leaked')",
			"local auto = require('rollbackoldauto')",
			"assert(auto.value == 'old-auto', 'old auto module wrong: ' .. tostring(auto.value))",
			"assert(vim.g.rollback_oldauto_plugin == 1, 'old auto plugin count: ' .. tostring(vim.g.rollback_oldauto_plugin))",
			"assert(not pcall(require, 'rollbacknewonlymod'), 'new only module still loadable')",
			"assert(vim.g.rollback_newonly_plugin == nil, 'new only plugin leaked')",
			"assert(not pcall(require, 'rollbacknewauto'), 'new auto module still loadable')",
			"assert(vim.g.rollback_newauto_plugin == nil, 'new auto plugin leaked')",
		}, "\n")
	)
end)

test("startup: failed initial setup restores module preloads, searcher and auto-module loader", function()
	local new_shared = new_dir("rollback-init-shared")
	write(
		vim.fs.joinpath(new_shared, "plugin/plugin.lua"),
		"vim.g.rollback_init_shared_plugin = (vim.g.rollback_init_shared_plugin or 0) + 1\n"
	)
	local new_only = new_dir("rollback-init-only")
	write(
		vim.fs.joinpath(new_only, "plugin/plugin.lua"),
		"vim.g.rollback_init_only_plugin = (vim.g.rollback_init_only_plugin or 0) + 1\n"
	)
	local new_auto = new_dir("rollback-init-auto")
	write(
		vim.fs.joinpath(new_auto, "plugin/plugin.lua"),
		"vim.g.rollback_init_auto_plugin = (vim.g.rollback_init_auto_plugin or 0) + 1\n"
	)
	write(vim.fs.joinpath(new_auto, "lua/rollbackinitauto.lua"), "return { value = 'auto' }\n")
	local bad_ft = new_dir("rollback-init-bad")
	write(vim.fs.joinpath(bad_ft, "plugin/plugin.lua"), "error('module init boom')\n")
	local pack = vim.fs.joinpath(new_dir("pack-mod-init"), "pack", "yap")
	run_child(
		"rollback-modules-initial",
		"",
		table.concat({
			"package.preload.rollbackshared = function() return { user = 'keep' } end",
			"local loader_count = #package.loaders",
			"vim.bo.filetype = 'lua'",
			"local ok, err = pcall(yap.setup, {",
			("  { dir = %q, name = 'rollback-init-shared', module = 'rollbackshared' },"):format(new_shared),
			("  { dir = %q, name = 'rollback-init-only', module = 'rollbackinitonly' },"):format(new_only),
			("  { dir = %q, name = 'rollback-init-auto', lazy = true },"):format(new_auto),
			("  { dir = %q, name = 'rollback-init-bad', ft = 'lua' },"):format(bad_ft),
			("}, { pack_dir = %q })"):format(pack),
			"assert(not ok and tostring(err):find('module init boom', 1, true), tostring(err))",
			"assert(#package.loaders == loader_count, 'initial rollback leaked searcher')",
			"assert(package.preload.rollbackshared ~= nil, 'user preload lost')",
			"assert(package.preload.rollbackinitonly == nil, 'new preload leaked')",
			"local shared = require('rollbackshared')",
			"assert(shared.user == 'keep', 'user preload overwritten: ' .. vim.inspect(shared))",
			"assert(vim.g.rollback_init_shared_plugin == nil, 'new shared plugin loaded through leaked preload')",
			"assert(not pcall(require, 'rollbackinitonly'), 'new only module still loadable')",
			"assert(vim.g.rollback_init_only_plugin == nil, 'new only plugin leaked')",
			"assert(not pcall(require, 'rollbackinitauto'), 'new auto module still loadable')",
			"assert(vim.g.rollback_init_auto_plugin == nil, 'new auto plugin leaked')",
			("assert(not vim.o.runtimepath:find(%q, 1, true), 'failed initial setup leaked bad dir rtp')"):format(bad_ft),
		}, "\n")
	)
end)

test("startup: init and config failures warn but do not abort other plugins", function()
	local bad = new_dir("failing-hooks")
	local good = new_dir("good-hooks")
	write(vim.fs.joinpath(bad, "plugin/plugin.lua"), "vim.g.failing_hooks_plugin = true\n")
	write(vim.fs.joinpath(good, "plugin/plugin.lua"), "vim.g.good_hooks_plugin = true\n")
	run_child(
		"failing-hooks",
		table.concat({
			"vim.g.failing_hook_notes = ''",
			"vim.notify = function(msg) vim.g.failing_hook_notes = vim.g.failing_hook_notes .. tostring(msg) .. '\\n' end",
			"yap.setup({",
			("  { dir = %q, name = 'failing-hooks', init = function() error('init boom') end, config = function() error('config boom') end },"):format(
				bad
			),
			("  { dir = %q, name = 'good-hooks', config = function() vim.g.good_hooks_config = true end },"):format(good),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.failing_hooks_plugin == true, 'plugin files did not load after init failure')",
			"assert(vim.g.good_hooks_plugin == true and vim.g.good_hooks_config == true, 'other plugin aborted')",
			"local notes = vim.g.failing_hook_notes or ''",
			"assert(notes:find('init failed for failing%-hooks'), 'init warning missing: ' .. notes)",
			"assert(notes:find('config failed for failing%-hooks'), 'config warning missing: ' .. notes)",
		}, "\n")
	)
end)

test("manifest: inspect indexes modules and colors and read rejects unsafe entries", function()
	local dir = new_dir("manifest-index")
	write(vim.fs.joinpath(dir, "lua/root.lua"), "return 1\n")
	write(vim.fs.joinpath(dir, "lua/root/init.lua"), "return 2\n")
	write(vim.fs.joinpath(dir, "lua/pkg/init.lua"), "return 3\n")
	write(vim.fs.joinpath(dir, "lua/pkg/sub.lua"), "return 4\n")
	write(vim.fs.joinpath(dir, "lua/cmod.so"), "")
	write(vim.fs.joinpath(dir, "lua/other.dll"), "")
	write(vim.fs.joinpath(dir, "lua/.hidden.lua"), "return 5\n")
	write(vim.fs.joinpath(dir, "colors/foo.lua"), "")
	write(vim.fs.joinpath(dir, "colors/bar.vim"), "")
	write(vim.fs.joinpath(dir, "colors/nested/baz.lua"), "")

	local manifestlib = require("yap.internal.manifest")
	local meta = manifestlib.inspect("demo", dir, "opt")
	assert(
		vim.deep_equal(meta.modules, { "cmod", "other", "pkg", "pkg.sub", "root" }),
		"modules index mismatch: " .. vim.inspect(meta.modules)
	)
	assert(
		vim.deep_equal(meta.colors, { "bar", "foo", "nested/baz" }),
		"colors index mismatch: " .. vim.inspect(meta.colors)
	)

	local pack_dir = new_dir("manifest-index-pack")
	local manifest_path = manifestlib.path(pack_dir)
	local ok, err = manifestlib.write(pack_dir, { version = 1, plugins = { demo = meta } })
	assert(ok, tostring(err))
	local loaded = manifestlib.read(pack_dir)
	assert(loaded and vim.deep_equal(loaded.plugins.demo.modules, meta.modules), "modules did not round-trip")
	assert(loaded and vim.deep_equal(loaded.plugins.demo.colors, meta.colors), "colors did not round-trip")

	-- Old manifests without the optional fields remain valid.
	write(
		manifest_path,
		vim.json.encode({ version = 1, plugins = { demo = { kind = "opt", main = false, has_after_dir = false } } })
	)
	assert(manifestlib.read(pack_dir) ~= nil, "old manifest without modules/colors was rejected")

	local base = { kind = "opt", main = false, has_after_dir = false }
	local function rejects(field, value, label)
		local entry = vim.deepcopy(base)
		entry[field] = value
		write(manifest_path, vim.json.encode({ version = 1, plugins = { demo = entry } }))
		assert(manifestlib.read(pack_dir) == nil, label or ("unsafe manifest was accepted: " .. vim.inspect(entry)))
	end
	for _, value in ipairs({
		"not-a-list",
		{ "foo/bar" },
		{ "foo\\bar" },
		{ "foo..bar" },
		{ ".foo" },
		{ "foo." },
		{ "" },
		{ ".." },
		{ "bad\nname" },
	}) do
		rejects("modules", value)
	end
	for _, value in ipairs({
		"not-a-list",
		{ "../evil" },
		{ "/abs" },
		{ "./foo" },
		{ "foo//bar" },
		{ "foo/" },
		{ "foo\\bar" },
		{ "C:evil" },
		{ "" },
		{ "bad\nname" },
	}) do
		rejects("colors", value)
	end
	write(
		manifest_path,
		'{"version":1,"plugins":{"demo":{"kind":"opt","main":false,"has_after_dir":false,"modules":{"2":"foo"}}}}'
	)
	assert(manifestlib.read(pack_dir) == nil, "non-dense modules array was accepted")
	write(
		manifest_path,
		'{"version":1,"plugins":{"demo":{"kind":"opt","main":false,"has_after_dir":false,"colors":{"1":"foo","3":"bar"}}}}'
	)
	assert(manifestlib.read(pack_dir) == nil, "non-dense colors array was accepted")
	write(
		manifest_path,
		vim.json.encode({
			version = 1,
			plugins = {
				demo = { kind = "opt", main = false, has_after_dir = false, modules = vim.NIL, colors = vim.NIL },
			},
		})
	)
	assert(manifestlib.read(pack_dir) == nil, "null modules/colors were accepted")
end)

test("manifest: corrupt and invalid manifests fall back to runtime main and after/plugin discovery", function()
	local repo = new_dir("manifest-src")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(vim.fs.joinpath(repo, "lua/demo.lua"), "return { setup = function(opts) vim.g.manifest_setup = opts.x end }\n")
	write(vim.fs.joinpath(repo, "plugin/demo.lua"), "vim.g.manifest_plugin = (vim.g.manifest_plugin or 0) + 1\n")
	write(vim.fs.joinpath(repo, "after/plugin/demo.lua"), "vim.g.manifest_after = (vim.g.manifest_after or 0) + 1\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "v1.0.0" }, repo)
	sh({ "git", "tag", "v1.0.0" }, repo)

	local pack_dir = vim.fs.joinpath(new_dir("manifest-pack"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local manifestlib = require("yap.internal.manifest")
	local manifest_path = manifestlib.path(pack_dir)
	local url = "file://" .. repo

	yap.setup({
		{ url = url, name = "demo", event = "User ManifestLoad", opts = { x = 7 } },
	}, opts)
	local synced = yap.sync()
	assert(#synced.installed == 1 and #synced.failed == 0, vim.inspect(synced))
	local manifest = vim.json.decode(read(manifest_path))
	assert(manifest.plugins.demo and manifest.plugins.demo.main == "demo", vim.inspect(manifest))

	local child_setup = ("yap.setup({ { url = %q, name = 'demo', event = 'User ManifestLoad', opts = { x = 7 } } }, { pack_dir = %q })"):format(
		url,
		pack_dir
	)
	local child_body = table.concat({
		"vim.api.nvim_exec_autocmds('User', { pattern = 'ManifestLoad' })",
		"assert(vim.g.manifest_plugin == 1, 'plugin files: ' .. tostring(vim.g.manifest_plugin))",
		"assert(vim.g.manifest_after == 1, 'after/plugin fallback failed: ' .. tostring(vim.g.manifest_after))",
		"assert(vim.g.manifest_setup == 7, 'main module fallback failed: ' .. tostring(vim.g.manifest_setup))",
	}, "\n")

	write(manifest_path, "{ not valid json")
	assert(manifestlib.read(pack_dir) == nil, "corrupt manifest was accepted")
	run_child("manifest-corrupt", child_setup, child_body)

	write(
		manifest_path,
		vim.json.encode({
			version = 99,
			plugins = { demo = { main = "wrong", after_files = { "after/plugin/wrong.lua" } } },
		})
	)
	assert(manifestlib.read(pack_dir) == nil, "manifest with wrong version was accepted")
	run_child("manifest-bad-version", child_setup, child_body)

	write(manifest_path, '{"version":1,"plugins":"not-a-table"}')
	assert(manifestlib.read(pack_dir) == nil, "manifest with invalid plugins shape was accepted")

	write(manifest_path, vim.json.encode({ version = 1, plugins = { demo = 123 } }))
	assert(manifestlib.read(pack_dir) == nil, "manifest with malformed plugin entry was accepted")
	run_child("manifest-bad-entry", child_setup, child_body)

	write(
		manifest_path,
		vim.json.encode({
			version = 1,
			plugins = { demo = { kind = "opt", main = false, has_after_dir = true, after_files = vim.NIL } },
		})
	)
	assert(manifestlib.read(pack_dir) == nil, "manifest with null after_files was accepted")
	run_child("manifest-null-after", child_setup, child_body)

	write(
		manifest_path,
		vim.json.encode({
			version = 1,
			plugins = {
				demo = {
					kind = "opt",
					main = "demo",
					has_after_dir = true,
					after_files = { "after/plugin/demo.lua" },
				},
			},
		})
	)
	assert(manifestlib.read(pack_dir) ~= nil, "valid manifest was rejected")

	for _, bad in ipairs({
		{
			version = 1,
			plugins = {
				demo = {
					kind = "opt",
					main = false,
					has_after_dir = true,
					after_files = { "after/plugin/../evil.lua" },
				},
			},
		},
		{
			version = 1,
			plugins = {
				demo = {
					kind = "opt",
					main = false,
					has_after_dir = true,
					after_files = { "after/plugin/../../evil.lua" },
				},
			},
		},
		{
			version = 1,
			plugins = {
				demo = { kind = "opt", main = false, has_after_dir = true, after_files = { "/after/plugin/abs.lua" } },
			},
		},
		{
			version = 1,
			plugins = {
				demo = { kind = "opt", main = false, has_after_dir = true, after_files = { "plugin/demo.lua" } },
			},
		},
		{
			version = 1,
			plugins = {
				demo = {
					kind = "opt",
					main = false,
					has_after_dir = true,
					after_files = { "after/plugin/bad\n.lua" },
				},
			},
		},
		{
			version = 1,
			plugins = {
				demo = { kind = "opt", main = false, has_after_dir = true, after_files = { "after/plugin/./demo.lua" } },
			},
		},
		{
			version = 1,
			plugins = {
				demo = {
					kind = "opt",
					main = false,
					has_after_dir = true,
					after_files = { "after/plugin/demo.lua", "after/plugin/../evil.lua" },
				},
			},
		},
		{
			version = 1,
			plugins = { demo = { kind = "opt", main = "../../evil", has_after_dir = false } },
		},
		{ version = 1, plugins = { demo = { kind = "opt", main = "/abs", has_after_dir = false } } },
		{ version = 1, plugins = { demo = { kind = "opt", main = "bad\nname", has_after_dir = false } } },
		{ version = 1, plugins = { demo = { kind = "opt", main = "a/b", has_after_dir = false } } },
	}) do
		write(manifest_path, vim.json.encode(bad))
		assert(manifestlib.read(pack_dir) == nil, "unsafe manifest was accepted: " .. vim.inspect(bad))
	end
	write(
		manifest_path,
		'{"version":1,"plugins":{"demo":{"kind":"opt","main":false,"has_after_dir":true,"after_files":{"1":"after/plugin/a.lua","3":"after/plugin/b.lua"}}}}'
	)
	assert(manifestlib.read(pack_dir) == nil, "non-dense after_files was accepted")
end)

test("lockfile: corrupt or non-object lockfiles fail loudly without mutating installs", function()
	local repo = make_repo("lock-corrupt", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-lock-corrupt"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local locklib = require("yap.lock")
	local opts = setup_opts(pack_dir)

	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local install_dir = vim.fs.joinpath(pack_dir, "start/demo")

	for _, raw in ipairs({ "{ broken", '"not-an-object"' }) do
		write(lock_path, raw)
		local ok, err = pcall(locklib.read, lock_path)
		assert(not ok and tostring(err):find("invalid lockfile"), tostring(err))
	end

	write(lock_path, "{ broken")
	local actions = {
		function()
			return yap.status()
		end,
		function()
			return yap.sync()
		end,
		function()
			return yap.update(nil, { force = true, self = false })
		end,
		function()
			return yap.clean()
		end,
	}
	for _, action in ipairs(actions) do
		local ok, err = pcall(action)
		assert(not ok and tostring(err):find("invalid lockfile"), tostring(err))
	end
	assert(read(vim.fs.joinpath(install_dir, "lua/demo.lua")):find("one"), "corrupt lockfile mutated checkout")
	assert(read(lock_path) == "{ broken", "corrupt lockfile was overwritten")
end)

test("lockfile: directory lock path errors before mutating installs", function()
	local repo = make_repo("lock-dir", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-lock-dir"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	vim.fn.mkdir(lock_path, "p")
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	local actions = {
		function()
			return yap.status()
		end,
		function()
			return yap.sync()
		end,
		function()
			return yap.update(nil, { force = true, self = false })
		end,
		function()
			return yap.clean()
		end,
	}
	for _, action in ipairs(actions) do
		local ok, err = pcall(action)
		assert(not ok and tostring(err):find("invalid lockfile"), tostring(err))
	end
	assert(
		vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start", "demo")) == 0,
		"directory lock path mutated installs before failing"
	)
end)

test("installer: requires a non-empty lock_path option", function()
	local inst = require("yap.installer")
	local compiled = { registry = {}, order = {} }
	local cases = {
		function()
			return inst.status(compiled, { pack_dir = new_dir("lock-path-status") })
		end,
		function()
			return inst.clean(compiled, { pack_dir = new_dir("lock-path-clean") })
		end,
		function()
			return inst.sync(compiled, { pack_dir = new_dir("lock-path-sync") })
		end,
		function()
			return inst.update(compiled, nil, { pack_dir = new_dir("lock-path-update") })
		end,
	}
	for _, fn in ipairs(cases) do
		local ok, err = pcall(fn)
		assert(not ok and tostring(err):find("lock_path", 1, true), tostring(err))
	end
end)

test("lockfile: missing version or plugins shape is normalized and sync repairs it", function()
	local repo = make_repo("lock-shape", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-lock-shape"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local locklib = require("yap.lock")
	local opts = setup_opts(pack_dir)

	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local dir = vim.fs.joinpath(pack_dir, "start/demo")

	write(lock_path, '{"plugins":{}}')
	local parsed = locklib.read(lock_path)
	assert(parsed.version == 1 and type(parsed.plugins) == "table", vim.inspect(parsed))
	local status = yap.status()
	local state
	for _, plugin in ipairs(status.plugins) do
		if plugin.id == "demo" then
			state = plugin.state
		end
	end
	assert(state == "unmanaged", "missing lock entry state: " .. tostring(state))

	write(lock_path, '{"version":1}')
	parsed = locklib.read(lock_path)
	assert(parsed.version == 1 and next(parsed.plugins) == nil, vim.inspect(parsed))

	write(lock_path, '{"version":1,"plugins":"bad"}')
	parsed = locklib.read(lock_path)
	assert(parsed.version == 1 and next(parsed.plugins) == nil, vim.inspect(parsed))

	write(lock_path, " \n\t\n")
	parsed = locklib.read(lock_path)
	assert(parsed.version == 1 and next(parsed.plugins) == nil, "whitespace-only lockfile: " .. vim.inspect(parsed))

	-- sync repairs lock metadata for an existing checkout and writes a valid version/plugins shape.
	write(lock_path, '{"version":1}')
	local report = yap.sync()
	assert(vim.tbl_contains(report.repaired, "demo"), vim.inspect(report))
	local repaired = vim.json.decode(read(lock_path))
	assert(repaired.version == 1 and repaired.plugins.demo and repaired.plugins.demo.rev, vim.inspect(repaired))
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("one"), "sync changed existing checkout")
end)

test("lockfile: write rejects stale concurrent overwrite and reports write errors", function()
	local dir = new_dir("lock-concurrent")
	local path = vim.fs.joinpath(dir, "yap-lock.json")
	local locklib = require("yap.lock")
	write(path, vim.json.encode({ version = 1, plugins = { demo = { src = "a", rev = "111" } } }))
	local a = locklib.read(path)
	local b = locklib.read(path)
	a.plugins.demo.rev = "222"
	locklib.write(path, a)
	b.plugins.demo.rev = "333"
	local ok, err = pcall(locklib.write, path, b)
	assert(not ok and tostring(err):find("changed on disk"), tostring(err))
	assert(vim.json.decode(read(path)).plugins.demo.rev == "222", "stale write overwrote newer lock entry")
	-- The writer that just wrote can write again; its snapshot was refreshed.
	a.plugins.other = { src = "b", rev = "444" }
	locklib.write(path, a)
	assert(vim.json.decode(read(path)).plugins.other.rev == "444", "updated lock entry missing")

	local missing_path = vim.fs.joinpath(dir, "missing-lock.json")
	local c = locklib.read(missing_path)
	write(missing_path, '{"version":1,"plugins":{}}')
	local ok2, err2 = pcall(locklib.write, missing_path, c)
	assert(not ok2 and tostring(err2):find("changed on disk"), tostring(err2))

	local blocker = vim.fs.joinpath(dir, "blocker")
	write(blocker, "not a dir")
	local ok3, err3 = pcall(locklib.write, vim.fs.joinpath(blocker, "lock.json"), locklib.empty())
	assert(not ok3 and tostring(err3):find("could not write lockfile"), tostring(err3))
end)

test("manifest: write failures are reported by rebuild and surfaced by sync", function()
	local repo = make_repo("manifest-fail", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-manifest-fail"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local manifestlib = require("yap.internal.manifest")
	local manifest_path = manifestlib.path(pack_dir)
	local url = "file://" .. repo

	local blocker = vim.fs.joinpath(new_dir("manifest-fail-blocker"), "blocker")
	write(blocker, "not a dir")
	local ok, err = pcall(manifestlib.rebuild, blocker)
	assert(not ok and tostring(err):find("could not write manifest"), tostring(err))
	local okw, errw = manifestlib.write(blocker, { version = 1, plugins = {} })
	assert(not okw and errw ~= nil, tostring(errw))

	yap.setup({ { url = url, name = "demo", version = "1.0.0", lazy = true } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	vim.fn.delete(manifest_path, "rf")
	vim.fn.mkdir(manifest_path, "p")
	yap.setup({
		{ url = url, name = "demo", version = "1.0.0", lazy = true },
		{ url = url, name = "fresh", lazy = true },
	}, opts)
	local report = yap.sync()
	assert(vim.tbl_contains(report.installed, "fresh"), vim.inspect(report))
	local manifest_failure
	for _, f in ipairs(report.failed) do
		if f.id == "manifest" then
			manifest_failure = f
		end
	end
	assert(manifest_failure and tostring(manifest_failure.err):find("could not write manifest"), vim.inspect(report))
end)

test("installer: sync surfaces lockfile write failure in report", function()
	local repo = make_repo("lock-write-fail", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-lock-write-fail"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo
	yap.setup({ { url = url, name = "demo", version = "1.0.0", lazy = true } }, opts)
	local locklib = require("yap.lock")
	local original = locklib.write
	local ok, err = pcall(function()
		locklib.write = function()
			error("simulated lock write failure", 0)
		end
		local report = yap.sync()
		assert(#report.installed == 1, vim.inspect(report))
		assert(#report.failed == 1 and report.failed[1].id == "lockfile", vim.inspect(report))
		assert(tostring(report.failed[1].err):find("simulated lock write failure"), tostring(report.failed[1].err))
	end)
	locklib.write = original
	if not ok then
		error(err, 0)
	end
end)

test("installer: offline sync and update preserve installs and fail without network", function()
	local f = make_partial_install("offline-edge")
	-- A legacy partial checkout cannot be repaired offline: sync must fail without cloning or moving HEAD.
	yap.setup({ { url = f.url, name = "demo", version = "1.0.0" } }, f.opts)
	local partial_sync = yap.sync({ offline = true })
	assert(#partial_sync.installed == 0 and #partial_sync.failed == 1, vim.inspect(partial_sync))
	assert(tostring(partial_sync.failed[1].err):find("offline"), partial_sync.failed[1].err)
	assert(read(vim.fs.joinpath(f.install_dir, "lua/demo.lua")):find("one"), "offline sync altered partial checkout")
	assert(git_rev(f.install_dir, "HEAD") == f.v10, "offline sync moved HEAD")
	assert(read(f.lock_path) == f.lock_v1, "offline sync rewrote lockfile")
	assert(
		#vim.fn.glob(vim.fs.joinpath(f.pack_dir, "start/demo.yap-tmp-*"), false, true) == 0,
		"offline sync left a temporary checkout"
	)

	-- Source switch offline: both sync and update fail and preserve the old checkout and lock entry.
	local other = make_repo("offline-other", { { tag = "v1.0.0", value = "other" } })
	local other_url = "file://" .. other
	yap.setup({ { url = other_url, name = "demo" } }, f.opts)
	local switched_sync = yap.sync({ offline = true })
	assert(#switched_sync.installed == 0 and #switched_sync.failed == 1, vim.inspect(switched_sync))
	assert(tostring(switched_sync.failed[1].err):find("offline"), switched_sync.failed[1].err)
	assert(
		read(vim.fs.joinpath(f.install_dir, "lua/demo.lua")):find("one"),
		"offline source-switch sync replaced checkout"
	)
	assert(git_rev(f.install_dir, "HEAD") == f.v10, "offline source-switch sync moved HEAD")
	assert(read(f.lock_path) == f.lock_v1, "offline source-switch sync rewrote lockfile")

	local switched_update = yap.update(nil, { force = true, offline = true, self = false })
	assert(#switched_update.updated == 0 and #switched_update.failed == 1, vim.inspect(switched_update))
	assert(
		read(vim.fs.joinpath(f.install_dir, "lua/demo.lua")):find("one"),
		"offline source-switch update replaced checkout"
	)
	assert(git_rev(f.install_dir, "HEAD") == f.v10, "offline source-switch update moved HEAD")
	assert(read(f.lock_path) == f.lock_v1, "offline source-switch update rewrote lockfile")

	-- Missing plugin offline: sync, update and locked restore fail without creating a checkout.
	vim.fn.delete(f.install_dir, "rf")
	yap.setup({ { url = other_url, name = "demo" } }, f.opts)
	local missing_sync = yap.sync({ offline = true })
	assert(#missing_sync.installed == 0 and #missing_sync.failed == 1, vim.inspect(missing_sync))
	assert(tostring(missing_sync.failed[1].err):find("offline"), missing_sync.failed[1].err)
	assert(vim.fn.isdirectory(f.install_dir) == 0, "offline sync installed a missing plugin")
	assert(read(f.lock_path) == f.lock_v1, "offline missing sync rewrote lockfile")

	local missing_update = yap.update(nil, { force = true, offline = true, self = false })
	assert(
		#missing_update.installed == 0 and #missing_update.updated == 0 and #missing_update.failed == 1,
		vim.inspect(missing_update)
	)
	assert(vim.fn.isdirectory(f.install_dir) == 0, "offline update installed a missing plugin")

	yap.setup({ { url = f.url, name = "demo" } }, f.opts)
	local locked_update = yap.update(nil, { target = "lockfile", force = true, offline = true, self = false })
	assert(
		#locked_update.installed == 0 and #locked_update.updated == 0 and #locked_update.failed == 1,
		vim.inspect(locked_update)
	)
	assert(vim.fn.isdirectory(f.install_dir) == 0, "offline locked restore installed a missing plugin")
	assert(read(f.lock_path) == f.lock_v1, "offline locked restore rewrote lockfile")
end)

test("status/clean: disabled plugins, stale lock entries, unmanaged and local directories", function()
	local repo = make_repo("status-clean", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-status-clean"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. repo, name = "alpha" },
		{ url = "file://" .. repo, name = "beta" },
		{ url = "file://" .. repo, name = "switch" },
	}, opts)
	local synced = yap.sync()
	assert(#synced.installed == 3 and #synced.failed == 0, vim.inspect(synced))
	local switch_dir = vim.fs.joinpath(pack_dir, "start/switch")
	assert(vim.fn.isdirectory(switch_dir) == 1, "managed switch install missing")
	local local_dir = make_local_plugin("status-clean-local", "L")

	-- Disable alpha and switch `switch` to a local directory. sync leaves alpha's existing install alone.
	yap.setup({
		{
			url = "file://" .. repo,
			name = "alpha",
			enabled = function()
				return false
			end,
		},
		{ url = "file://" .. repo, name = "beta" },
		{ dir = local_dir, name = "switch" },
	}, opts)
	local resync = yap.sync()
	assert(#resync.installed == 0 and #resync.failed == 0, vim.inspect(resync))
	assert(read(vim.fs.joinpath(pack_dir, "start/alpha/lua/demo.lua")):find("one"), "disabled existing install changed")

	-- Add stale lock entries, an unmanaged directory, and a declared checkout with no lock entry.
	local lock = vim.json.decode(read(lock_path))
	lock.plugins.ghost = { src = "https://example.invalid/ghost", rev = string.rep("1", 40) }
	lock.plugins.zombie = { src = "https://example.invalid/zombie", rev = string.rep("2", 40) }
	write(lock_path, vim.json.encode(lock))
	write(vim.fs.joinpath(pack_dir, "start/ghost/marker"), "stale")
	local foreign = vim.fs.joinpath(pack_dir, "start/foreign")
	write(vim.fs.joinpath(foreign, "marker"), "keep me")
	local orphan = vim.fs.joinpath(pack_dir, "start/orphan")
	sh({ "git", "clone", "-q", repo, orphan })
	yap.setup({
		{
			url = "file://" .. repo,
			name = "alpha",
			enabled = function()
				return false
			end,
		},
		{ url = "file://" .. repo, name = "beta" },
		{ url = "file://" .. repo, name = "orphan" },
		{ dir = local_dir, name = "switch" },
	}, opts)

	local status = yap.status()
	local by_id = {}
	for _, plugin in ipairs(status.plugins) do
		by_id[plugin.id] = plugin
	end
	assert(by_id.alpha.state == "ok", "disabled installed plugin state: " .. tostring(by_id.alpha.state))
	assert(by_id.beta.state == "ok", "beta state: " .. tostring(by_id.beta.state))
	assert(
		by_id.switch.kind == "local" and by_id.switch.state == "local",
		"local switch state: " .. vim.inspect(by_id.switch)
	)
	assert(by_id.orphan.state == "unmanaged", "unmanaged declared state: " .. tostring(by_id.orphan.state))
	assert(vim.tbl_contains(status.unmanaged, "orphan"), "unmanaged list missing orphan")
	assert(#status.stale == 3, "stale entries: " .. vim.inspect(status.stale))
	assert(
		status.stale[1].id == "ghost" and status.stale[2].id == "switch" and status.stale[3].id == "zombie",
		vim.inspect(status.stale)
	)
	assert(status.stale[1].src == "https://example.invalid/ghost", "stale metadata lost")
	assert(status.summary.stale == 3, "summary stale: " .. tostring(status.summary.stale))

	local cleaned = yap.clean()
	for _, id in ipairs({ "ghost", "switch", "zombie" }) do
		assert(vim.tbl_contains(cleaned.removed, id), "clean did not remove " .. id .. ": " .. vim.inspect(cleaned))
	end
	assert(vim.fn.isdirectory(switch_dir) == 0, "clean kept stale managed checkout after local switch")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/ghost")) == 0, "clean kept stale ghost checkout")
	assert(vim.fn.isdirectory(orphan) == 1, "clean removed unmanaged declared checkout")
	assert(read(vim.fs.joinpath(foreign, "marker")) == "keep me", "clean removed foreign directory")
	assert(vim.fn.isdirectory(local_dir) == 1, "clean touched local plugin dir")
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/alpha")) == 1, "clean removed disabled declared plugin")
	local after = vim.json.decode(read(lock_path))
	assert(
		not after.plugins.ghost and not after.plugins.switch and not after.plugins.zombie,
		"stale lock entries survived clean"
	)
	assert(after.plugins.alpha and after.plugins.beta, "declared lock entries removed by clean")
	local after_status = yap.status()
	assert(#after_status.stale == 0, "stale remained after clean")
	assert(vim.tbl_contains(after_status.unmanaged, "orphan"), "orphan should remain unmanaged")
end)

test("status: reports a lock source that differs from the declared source as mismatch", function()
	local repo_a = make_repo("status-src-a", { { tag = "v1.0.0", value = "one" } })
	local repo_b = make_repo("status-src-b", { { tag = "v1.0.0", value = "two" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-status-src-mismatch"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	local url_a = "file://" .. repo_a
	yap.setup({ { url = url_a, name = "demo", lazy = true } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local lock = vim.json.decode(read(lock_path))
	lock.plugins.demo.src = "file://" .. repo_b
	write(lock_path, vim.json.encode(lock))
	yap.setup({ { url = url_a, name = "demo", lazy = true } }, opts)
	local status = yap.status()
	local demo
	for _, plugin in ipairs(status.plugins) do
		if plugin.id == "demo" then
			demo = plugin
		end
	end
	assert(demo and demo.state == "mismatch", "lock source mismatch state: " .. vim.inspect(demo))
	assert(vim.tbl_contains(status.mismatch, "demo"), "lock source mismatch not listed: " .. vim.inspect(status.mismatch))
end)

test("self: status reports up-to-date, behind, dirty, off-branch and no remote ref", function()
	local upstream = new_dir("self-status-upstream")
	sh({ "git", "init", "-q", "-b", "main" }, upstream)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, upstream)
	sh({ "git", "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, upstream)
	sh({ "git", "commit", "-qm", "one" }, upstream)
	local clone = vim.fs.joinpath(new_dir("self-status-clone"), "checkout")
	sh({ "git", "clone", "-q", upstream, clone })
	sh({ "git", "config", "user.email", "yap@example.invalid" }, clone)
	sh({ "git", "config", "user.name", "yap tests" }, clone)
	local initial = git_rev(clone, "HEAD")

	local inst = require("yap.installer")
	local selfmod = require("yap.internal.self")
	local pack = new_dir("self-status-pack")
	local base = { pack_dir = pack, lock_path = vim.fs.joinpath(pack, "yap-lock.json") }
	local compiled = { registry = {}, order = {} }
	local function self_state(dir)
		local opts = vim.tbl_extend("force", base, { self_dir = dir })
		return inst.status(compiled, opts).self
	end

	local st = self_state(clone)
	assert(st and st.state == "up-to-date", vim.inspect(st))
	assert(st.branch == "main" and st.default_branch == "main", vim.inspect(st))
	assert(st.rev == initial and st.remote_rev == initial, vim.inspect(st))
	local detected_empty = selfmod.detect({ self_dir = clone, self_src = "" })
	local detected = selfmod.detect({ self_dir = clone })
	assert(
		detected_empty and detected and detected_empty.src == detected.src and detected_empty.src ~= "",
		"empty self_src did not fall back to origin: " .. vim.inspect(detected_empty)
	)

	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return { two = true }\n")
	sh({ "git", "commit", "-qam", "two" }, upstream)
	local tip = git_rev(upstream, "HEAD")
	assert(self_state(clone).state == "up-to-date", "status fetched or ignored the local remote ref")
	sh({ "git", "fetch", "-q", "origin" }, clone)
	st = self_state(clone)
	assert(st.state == "behind", vim.inspect(st))
	assert(st.rev == initial and st.remote_rev == tip, vim.inspect(st))

	write(vim.fs.joinpath(clone, "lua/yap/init.lua"), "return { dirty = true }\n")
	assert(self_state(clone).state == "dirty", "dirty state missing")
	sh({ "git", "checkout", "-q", "--", "lua/yap/init.lua" }, clone)

	sh({ "git", "checkout", "-qb", "feature" }, clone)
	st = self_state(clone)
	assert(st.state == "off-branch", vim.inspect(st))
	assert(st.branch == "feature" and st.default_branch == "main", vim.inspect(st))
	sh({ "git", "checkout", "-q", "main" }, clone)

	-- Local commits ahead of origin report "ahead"; diverged history reports "diverged".
	sh({ "git", "reset", "-q", "--hard", "origin/main" }, clone)
	write(vim.fs.joinpath(clone, "lua/yap/init.lua"), "return { local = true }\n")
	sh({ "git", "commit", "-qam", "local" }, clone)
	local ahead_head = git_rev(clone, "HEAD")
	st = self_state(clone)
	assert(st.state == "ahead", "ahead state: " .. vim.inspect(st))
	local ahead_update = inst.update(compiled, nil, vim.tbl_extend("force", base, { self_dir = clone, force = true }))
	assert(ahead_update.self and ahead_update.self.state == "skipped-ahead", vim.inspect(ahead_update.self))
	assert(git_rev(clone, "HEAD") == ahead_head, "ahead update moved HEAD")
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return { three = true }\n")
	sh({ "git", "commit", "-qam", "three" }, upstream)
	sh({ "git", "fetch", "-q", "origin" }, clone)
	st = self_state(clone)
	assert(st.state == "diverged", "diverged state: " .. vim.inspect(st))

	-- An origin with no fetched remote-tracking ref cannot be compared and is never fetched by status/update.
	local noref = new_dir("self-status-noref")
	sh({ "git", "init", "-q", "-b", "main" }, noref)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, noref)
	sh({ "git", "config", "user.name", "yap tests" }, noref)
	write(vim.fs.joinpath(noref, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, noref)
	sh({ "git", "commit", "-qm", "one" }, noref)
	sh({ "git", "remote", "add", "origin", "file://" .. upstream }, noref)
	local noref_head = git_rev(noref, "HEAD")
	st = self_state(noref)
	assert(st and st.state == "no-remote-ref", vim.inspect(st))
	assert(st.branch == "main" and st.default_branch == "main", vim.inspect(st))
	local noref_opts = vim.tbl_extend("force", base, { self_dir = noref, force = true })
	local report = inst.update(compiled, nil, noref_opts)
	assert(report.self and report.self.state == "skipped-no-remote-ref", vim.inspect(report.self))
	assert(git_rev(noref, "HEAD") == noref_head, "no-remote-ref update moved HEAD")
	local remote_ref = vim
		.system({ "git", "-C", noref, "rev-parse", "--verify", "--quiet", "origin/main" }, { text = true })
		:wait()
	assert(remote_ref.code ~= 0, "no-remote-ref update fetched unexpectedly")

	-- No origin at all: self-update detection is absent, not an error.
	local noorigin = new_dir("self-status-noorigin")
	sh({ "git", "init", "-q", "-b", "main" }, noorigin)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, noorigin)
	sh({ "git", "config", "user.name", "yap tests" }, noorigin)
	write(vim.fs.joinpath(noorigin, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, noorigin)
	sh({ "git", "commit", "-qm", "one" }, noorigin)
	assert(selfmod.detect({ self_dir = noorigin }) == nil, "no-origin checkout was detected")
	local noorigin_opts = vim.tbl_extend("force", base, { self_dir = noorigin, force = true })
	assert(inst.status(compiled, noorigin_opts).self == nil, "no-origin status self not nil")
	assert(inst.update(compiled, nil, noorigin_opts).self == nil, "no-origin update self not nil")
end)

test("update: validates names/opts tables and update({}) is a no-op", function()
	local repo = make_repo("update-args", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-update-args"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local dir = vim.fs.joinpath(pack_dir, "start/demo")
	local v1 = git_rev(dir, "HEAD")
	write(vim.fs.joinpath(repo, "lua/demo.lua"), "return { v = 'two' }\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "two" }, repo)
	local v2 = git_rev(repo, "HEAD")

	local function fails(fn, needle)
		local ok, err = pcall(fn)
		assert(not ok and tostring(err):find(needle, 1, true), tostring(err))
	end
	fails(function()
		return yap.update("demo")
	end, "names must be")
	fails(function()
		return yap.update({ "demo", 2 })
	end, "names must be")
	fails(function()
		return yap.update({ "demo", confirm = true })
	end, "pass plugin names as an array")
	fails(function()
		return yap.update({ confirm = true }, { force = true })
	end, "pass plugin names as an array")

	local noop = yap.update({})
	assert(#(noop.updated or {}) == 0 and #(noop.installed or {}) == 0, vim.inspect(noop))
	assert(git_rev(dir, "HEAD") == v1, "update({}) advanced a plugin")

	local updated = yap.update({ force = true, self = false })
	assert(#updated.updated == 1 and updated.updated[1].id == "demo", vim.inspect(updated))
	assert(git_rev(dir, "HEAD") == v2, "update(opts) did not update")
end)

test("update: self-update respects filters, offline mode and lockfile target", function()
	local upstream = new_dir("self-filter-upstream")
	sh({ "git", "init", "-q", "-b", "main" }, upstream)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, upstream)
	sh({ "git", "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, upstream)
	sh({ "git", "commit", "-qm", "one" }, upstream)
	local clone = vim.fs.joinpath(new_dir("self-filter-clone"), "checkout")
	sh({ "git", "clone", "-q", upstream, clone })
	local initial = git_rev(clone, "HEAD")
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return { two = true }\n")
	sh({ "git", "commit", "-qam", "two" }, upstream)
	local tip = git_rev(upstream, "HEAD")

	local inst = require("yap.installer")
	local pack = new_dir("self-filter-pack")
	local base = { pack_dir = pack, lock_path = vim.fs.joinpath(pack, "yap-lock.json"), force = true }
	local local_dir = new_dir("self-filter-local")
	local compiled = {
		registry = { ["local"] = { id = "local", local_plugin = true, dir = local_dir } },
		order = {},
	}
	local function run(extra, names)
		return inst.update(compiled, names, vim.tbl_extend("force", base, extra or {}))
	end

	-- A plugin-name filter excludes yap itself.
	local report = run({ self_dir = clone }, { "local" })
	assert(report.self == nil, "filtered plugin update touched self: " .. vim.inspect(report.self))
	assert(git_rev(clone, "HEAD") == initial, "filtered plugin update advanced self")
	assert(report.updated and #report.updated == 0 and #report.failed == 0, vim.inspect(report))

	-- Offline self-check skips without fetching or moving.
	report = run({ self_dir = clone, offline = true }, { "yap" })
	assert(report.self and report.self.state == "skipped-offline", vim.inspect(report.self))
	assert(git_rev(clone, "HEAD") == initial, "offline self-update moved HEAD")

	-- target = "lockfile" never advances yap itself.
	report = run({ self_dir = clone, target = "lockfile" })
	assert(report.self == nil, "lockfile target touched self: " .. vim.inspect(report.self))
	assert(git_rev(clone, "HEAD") == initial, "lockfile target advanced self")

	-- `yap` is only a known filter target when self-update is enabled/detected.
	local ok, err = pcall(run, { self_dir = clone, self = false }, { "yap" })
	assert(not ok and tostring(err):find("unknown plugin"), tostring(err))

	-- Without a filter, the clean default-branch clone fast-forwards.
	report = run({ self_dir = clone })
	assert(report.self and report.self.state == "updated", vim.inspect(report.self))
	assert(git_rev(clone, "HEAD") == tip, "self-update did not fast-forward")
end)

test("installer: update failure is isolated per plugin and preserves failed installs", function()
	local repo_good = make_repo("atomic-good", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
	})
	local repo_bad = make_repo("atomic-bad", {
		{ tag = "v1.0.0", value = "alpha" },
		{ tag = "v1.1.0", value = "beta" },
	})
	local pack_dir = vim.fs.joinpath(new_dir("pack-atomic-update"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	yap.setup({
		{ url = "file://" .. repo_good, name = "good", version = "1.0.0" },
		{ url = "file://" .. repo_bad, name = "bad", version = "1.0.0" },
	}, opts)
	assert(#yap.sync().installed == 2, "initial install failed")
	local good_dir = vim.fs.joinpath(pack_dir, "start/good")
	local bad_dir = vim.fs.joinpath(pack_dir, "start/bad")
	local lock_before = vim.json.decode(read(lock_path))

	-- bad's build fails while good updates: bad keeps its old checkout and lock entry; good advances.
	yap.setup({
		{ url = "file://" .. repo_good, name = "good" },
		{ url = "file://" .. repo_bad, name = "bad", build = "exit 9" },
	}, opts)
	local report = yap.update(nil, { force = true, self = false })
	assert(#report.updated == 1 and report.updated[1].id == "good", vim.inspect(report))
	assert(#report.failed == 1 and report.failed[1].id == "bad", vim.inspect(report))
	assert(read(vim.fs.joinpath(good_dir, "lua/demo.lua")):find("two"), "good did not update")
	assert(read(vim.fs.joinpath(bad_dir, "lua/demo.lua")):find("alpha"), "failed bad update replaced checkout")
	local lock_after = vim.json.decode(read(lock_path))
	assert(lock_after.plugins.good.rev ~= lock_before.plugins.good.rev, "good lock entry not updated")
	assert(lock_after.plugins.bad.rev == lock_before.plugins.bad.rev, "failed bad lock entry changed")
	assert(lock_after.plugins.bad.src == lock_before.plugins.bad.src, "failed bad lock src changed")
	assert(#vim.fn.glob(vim.fs.joinpath(pack_dir, "start/*.yap-tmp-*"), false, true) == 0, "failed update left temp")
	assert(#vim.fn.glob(vim.fs.joinpath(pack_dir, "start/*.yap-old-*"), false, true) == 0, "failed update left backup")
end)

test("installer: sync source-switch failure is isolated and preserves the old checkout", function()
	local repo_a = make_repo("atomic-sync-a", { { tag = "v1.0.0", value = "alpha" } })
	local repo_b = make_repo("atomic-sync-b", { { tag = "v1.0.0", value = "beta" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-atomic-sync"), "pack", "yap")
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo_a, name = "flip" } }, opts)
	assert(#yap.sync().installed == 1, "initial install failed")
	local dir = vim.fs.joinpath(pack_dir, "start/flip")
	local lock_before = read(lock_path)
	local missing_src = "file://" .. repo_a .. "-missing"

	-- flip switches to an unreachable source; fresh installs successfully in the same sync.
	yap.setup({
		{ url = missing_src, name = "flip" },
		{ url = "file://" .. repo_b, name = "fresh" },
	}, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and report.installed[1] == "fresh", vim.inspect(report))
	assert(#report.failed == 1 and report.failed[1].id == "flip", vim.inspect(report))
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("alpha"), "failed source switch replaced old checkout")
	assert(read(lock_path) ~= lock_before, "fresh install did not write lockfile")
	local lock = vim.json.decode(read(lock_path))
	local old = vim.json.decode(lock_before)
	assert(
		lock.plugins.flip.src == old.plugins.flip.src and lock.plugins.flip.rev == old.plugins.flip.rev,
		"failed flip lock entry changed"
	)
	assert(lock.plugins.fresh and lock.plugins.fresh.rev, "fresh lock entry missing")
	assert(read(vim.fs.joinpath(pack_dir, "start/fresh/lua/demo.lua")):find("beta"), "fresh did not install")
	assert(#vim.fn.glob(vim.fs.joinpath(pack_dir, "start/*.yap-tmp-*"), false, true) == 0, "failed sync left temp")
end)

test("git: helptags refuses a symlinked doc directory outside the checkout", function()
	local git = require("yap.git")
	local root = new_dir("helptags-root")
	local outside = new_dir("helptags-outside")
	write(vim.fs.joinpath(outside, "tags"), "SENTINEL")
	write(vim.fs.joinpath(outside, "demo.txt"), "*demo.txt*\tdemo\n")
	local doc = vim.fs.joinpath(root, "doc")
	vim.fn.mkdir(doc, "p")
	write(vim.fs.joinpath(doc, "demo.txt"), "*demo.txt*\tdemo\n")
	git.helptags(root)
	assert(read(vim.fs.joinpath(doc, "tags")):find("demo.txt", 1, true), "real doc tags were not generated")
	vim.fn.delete(doc, "rf")
	assert(vim.uv.fs_symlink(outside, doc), "could not create doc symlink")
	git.helptags(root)
	assert(read(vim.fs.joinpath(outside, "tags")) == "SENTINEL", "helptags followed doc symlink outside checkout")
end)

test("git: ambient git environment cannot redirect or dirty operations", function()
	local git = require("yap.git")
	local selfmod = require("yap.internal.self")
	local repo = make_repo("git-env-src", { { tag = "v1.0.0", value = "one" } })
	local clone = vim.fs.joinpath(new_dir("git-env-clone-parent"), "clone")
	sh({ "git", "clone", "-q", repo, clone })
	local index = vim.fs.joinpath(new_dir("git-env-index"), "index")
	local objects = new_dir("git-env-objects")
	local other = new_dir("git-env-other")
	sh({ "git", "init", "-q", "-b", "main" }, other)
	with_env({ GIT_INDEX_FILE = index }, function()
		local ok, err = pcall(git.verify, repo)
		assert(ok, "verify leaked GIT_INDEX_FILE: " .. tostring(err))
		local st = selfmod.state(clone)
		assert(st.state == "up-to-date", "self.state leaked GIT_INDEX_FILE: " .. vim.inspect(st))
	end)
	with_env({ GIT_OBJECT_DIRECTORY = objects, GIT_INDEX_FILE = index }, function()
		local ok, err = pcall(git.verify, repo)
		assert(ok, "verify leaked GIT_OBJECT_DIRECTORY: " .. tostring(err))
	end)
	with_env({ GIT_DIR = vim.fs.joinpath(other, ".git") }, function()
		local res = git.run({ "rev-parse", "--absolute-git-dir" }, { cwd = repo })
		assert(
			res.code == 0 and vim.uv.fs_realpath(res.stdout) == vim.uv.fs_realpath(vim.fs.joinpath(repo, ".git")),
			"git.run leaked GIT_DIR: " .. vim.inspect(res)
		)
	end)
	with_env(git_config_env({ { "protocol.file.allow", "always" } }), function()
		local res = git.run({ "config", "--get", "protocol.file.allow" }, { cwd = repo })
		assert(res.code == 0 and res.stdout == "always", "GIT_CONFIG_COUNT was cleared: " .. vim.inspect(res))
	end)

	-- Ambient one-shot config must not inject executable hooks or hide untracked files; only protocol allow entries
	-- survive, and they still work alongside dropped entries.
	local sentinel = vim.fs.joinpath(new_dir("git-env-fsmonitor"), "ran")
	local hook = vim.fs.joinpath(new_dir("git-env-hook"), "fsmonitor")
	write(hook, "#!/bin/sh\ntouch '" .. sentinel .. "'\nexit 1\n")
	assert(vim.uv.fs_chmod(hook, 493), "could not make fsmonitor hook executable")
	write(vim.fs.joinpath(repo, "untracked.txt"), "new\n")
	with_env(
		git_config_env({
			{ "protocol.file.allow", "always" },
			{ "core.fsmonitor", hook },
			{ "status.showUntrackedFiles", "no" },
		}),
		function()
			local status = git.run({ "status", "--porcelain" }, { cwd = repo })
			assert(
				status.code == 0 and status.stdout:find("untracked.txt", 1, true),
				"ambient status.showUntrackedFiles leaked: " .. vim.inspect(status)
			)
			assert(vim.uv.fs_stat(sentinel) == nil, "ambient core.fsmonitor command was executed")
			local res = git.run({ "config", "--get", "protocol.file.allow" }, { cwd = repo })
			assert(res.code == 0 and res.stdout == "always", "safe protocol config was dropped: " .. vim.inspect(res))
			local fsmonitor = git.run({ "config", "--get", "core.fsmonitor" }, { cwd = repo })
			assert(
				fsmonitor.code ~= 0 and fsmonitor.stdout == "",
				"ambient core.fsmonitor config leaked: " .. vim.inspect(fsmonitor)
			)
		end
	)
end)

test("git: ref resolution rejects option-like refs and uses tag/remote namespaces", function()
	local git = require("yap.git")
	local repo = make_repo("git-ref-src", { { tag = "v1.0.0", value = "one" } })
	write(vim.fs.joinpath(repo, "lua/demo.lua"), 'return { v = "two" }\n')
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "two" }, repo)
	local tag_rev = git_rev(repo, "refs/tags/v1.0.0")
	local head_rev = git_rev(repo, "HEAD")
	sh({ "git", "branch", "v1.0.0", "HEAD" }, repo)
	sh({ "git", "branch", "feature", "HEAD" }, repo)
	assert(tag_rev ~= head_rev, "fixture tag and branch unexpectedly point at the same commit")
	local rev, label = git.resolve({ id = "demo", tag = "v1.0.0" }, repo)
	assert(rev == tag_rev and label == "v1.0.0", "tag resolution used the wrong namespace: " .. tostring(rev))
	local commit_rev = git.resolve({ id = "demo", commit = head_rev:sub(1, 8) }, repo)
	assert(commit_rev == head_rev, "short commit hash did not resolve: " .. tostring(commit_rev))
	for _, entry in ipairs({
		{ id = "demo", tag = "--all" },
		{ id = "demo", tag = "v1.0.0~0" },
		{ id = "demo", tag = "v1.0.0^{}" },
		{ id = "demo", commit = "--all" },
		{ id = "demo", commit = "HEAD~1" },
		{ id = "demo", commit = "main^{/two}" },
		{ id = "demo", commit = ".." },
		{ id = "demo", commit = head_rev .. ".." .. tag_rev },
		{ id = "demo", branch = "--all" },
		{ id = "demo", branch = "main~1" },
		{ id = "demo", branch = "main^{/two}" },
		{ id = "demo", branch = "main..other" },
		{ id = "demo", branch = "main@{0}" },
	}) do
		local ok, err = pcall(git.resolve, entry, repo)
		assert(not ok, "invalid ref expression was accepted: " .. vim.inspect(entry) .. " -> " .. tostring(err))
	end
	for _, locked in ipairs({ "--all", "HEAD~1", "main@{0}", "..", head_rev .. ".." .. tag_rev }) do
		local ok = pcall(git.resolve, { id = "demo" }, repo, { locked_rev = locked })
		assert(not ok, "invalid locked rev was accepted: " .. locked)
	end
	local locked_rev = git.resolve({ id = "demo" }, repo, { locked_rev = head_rev })
	assert(locked_rev == head_rev, "exact locked rev did not resolve: " .. tostring(locked_rev))
	local clone = vim.fs.joinpath(new_dir("git-ref-clone-parent"), "clone")
	sh({ "git", "clone", "-q", repo, clone })
	local branch_rev, branch_label = git.resolve({ id = "demo", branch = "feature" }, clone)
	assert(branch_rev == head_rev and branch_label == "feature", "branch resolution failed: " .. tostring(branch_rev))

	-- Local-only tags survive fetch; remote tag additions and moves are still picked up. A tag deleted upstream remains
	-- stale locally (the tradeoff for not using --prune-tags).
	sh({ "git", "-C", clone, "tag", "local-only", tag_rev })
	sh({ "git", "tag", "-f", "v1.0.0", "HEAD" }, repo)
	sh({ "git", "tag", "v2.0.0", "HEAD" }, repo)
	git.fetch(clone)
	assert(vim.tbl_contains(git.tags(clone), "local-only"), "fetch deleted a local-only tag")
	assert(git_rev(clone, "refs/tags/v1.0.0") == head_rev, "fetch did not update a moved remote tag")
	assert(git_rev(clone, "refs/tags/v2.0.0") == head_rev, "fetch did not fetch a new remote tag")
	sh({ "git", "tag", "-d", "v1.0.0" }, repo)
	git.fetch(clone)
	assert(vim.tbl_contains(git.tags(clone), "local-only"), "fetch deleted a local-only tag after remote delete")
	assert(vim.tbl_contains(git.tags(clone), "v1.0.0"), "deleted remote tag unexpectedly pruned")
	assert(git.remote_url(clone) == repo, "remote_url mismatch: " .. tostring(git.remote_url(clone)))
	assert(git.remote_url(new_dir("git-ref-no-remote")) == nil, "remote_url returned a URL without origin")
end)

test("git: is_partial parses config case-insensitively and handles worktree .git files", function()
	local git = require("yap.git")
	local root = new_dir("is-partial-config")
	local config = vim.fs.joinpath(root, ".git/config")
	local function check(text, want, msg)
		write(config, text)
		assert(git.is_partial(root) == want, msg)
	end
	check('[remote "origin"]\n\tPromisor = TRUE\n', true, "case-insensitive promisor not detected")
	check('[remote "origin"]\n\tPartialCloneFilter = BLOB:NONE\n', true, "case-insensitive filter not detected")
	check('[remote "origin"]\n\tpromisor = false\n', false, "false promisor treated as partial")
	check('# [remote "origin"]\n# promisor = true\n', false, "commented promisor treated as partial")
	check("[alias]\n\tpromisor = true\n", false, "unrelated promisor key treated as partial")
	check("[extensions]\n\tPartialClone = origin\n", true, "extensions.partialclone not detected")
	check("[remote.origin]\n\tpromisor = true\n", true, "legacy dotted section not detected")
	check("[remote.origin] partialclonefilter = blob:none\n", true, "legacy dotted same-line filter not detected")
	check('[remote "origin"] promisor = true\n', true, "same-line section not detected")
	check("[alias] promisor = true\n", false, "same-line unrelated key treated as partial")
	check("[extensions] partialclone = origin\n", true, "same-line extensions.partialclone not detected")
	check('[remote "origin"] promisor = false\n', false, "same-line false promisor treated as partial")

	local repo = make_repo("is-partial-worktree-src", { { tag = "v1.0.0", value = "one" } })
	local wt = vim.fs.joinpath(new_dir("is-partial-worktree-parent"), "wt")
	sh({ "git", "worktree", "add", "-q", "-b", "wt", wt }, repo)
	assert(read(vim.fs.joinpath(wt, ".git")):find("^gitdir:"), "fixture worktree .git is not a file")
	assert(not git.is_partial(wt), "clean worktree reported partial")
	sh({ "git", "config", "remote.origin.promisor", "true" }, repo)
	assert(git.is_partial(wt), "worktree did not read common config")
	sh({ "git", "config", "--unset", "remote.origin.promisor" }, repo)
	local pack = vim.fs.joinpath(repo, ".git/objects/pack")
	vim.fn.mkdir(pack, "p")
	write(vim.fs.joinpath(pack, "fixture.promisor"), "")
	assert(git.is_partial(wt), "worktree did not read common promisor packs")

	local rel = new_dir("is-partial-relative")
	local sub = vim.fs.joinpath(rel, "checkout")
	local gitdir = vim.fs.joinpath(rel, "gitdir")
	write(vim.fs.joinpath(gitdir, "config"), '[remote "origin"]\n\tpromisor = true\n')
	write(vim.fs.joinpath(sub, ".git"), "gitdir: ../gitdir\n")
	assert(git.is_partial(sub), "relative .git file was not resolved")
end)

test("git: local clone from existing does not inherit objects/info/alternates", function()
	local git = require("yap.git")
	local base = make_repo("alternates-base", { { tag = "v1.0.0", value = "one" } })
	local existing = vim.fs.joinpath(new_dir("alternates-existing-parent"), "existing")
	sh({ "git", "clone", "-q", "--shared", base, existing })
	assert(vim.uv.fs_stat(vim.fs.joinpath(existing, ".git/objects/info/alternates")), "fixture lacks alternates")
	local dest = vim.fs.joinpath(new_dir("alternates-dest-parent"), "dest")
	git.clone("file://" .. base, dest, { existing = existing })
	assert(
		vim.uv.fs_stat(vim.fs.joinpath(dest, ".git/objects/info/alternates")) == nil,
		"local clone propagated objects/info/alternates"
	)

	local http_existing = vim.fs.joinpath(new_dir("alternates-http-existing-parent"), "existing")
	sh({ "git", "clone", "-q", base, http_existing })
	local http_alt = vim.fs.joinpath(http_existing, ".git/objects/info/http-alternates")
	write(http_alt, "http://example.invalid/objects\n")
	local http_dest = vim.fs.joinpath(new_dir("alternates-http-dest-parent"), "dest")
	git.clone("file://" .. base, http_dest, { existing = http_existing })
	assert(
		vim.uv.fs_stat(vim.fs.joinpath(http_dest, ".git/objects/info/http-alternates")) == nil,
		"local clone propagated objects/info/http-alternates"
	)

	vim.fn.rename(base, base .. ".gone")
	vim.fn.rename(existing, existing .. ".gone")
	local rev = git.rev(dest, "HEAD")
	git.checkout(dest, rev)
	assert(read(vim.fs.joinpath(dest, "lua/demo.lua")):find("one", 1, true), "clone lost objects after source removal")
end)

test("installer: update from an alternates checkout keeps remote-tracking ref objects", function()
	local git = require("yap.git")
	local repo = make_repo("alternates-update-src", {
		{ tag = "v1.0.0", value = "one" },
		{ tag = "v1.1.0", value = "two" },
	})
	local pack_dir = vim.fs.joinpath(new_dir("alternates-update-pack"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local url = "file://" .. repo
	yap.setup({ { url = url, name = "demo", version = "1.0.0" } }, opts)
	local first = yap.sync()
	assert(#first.installed == 1 and #first.failed == 0, vim.inspect(first))
	local dir = vim.fs.joinpath(pack_dir, "start/demo")
	vim.fn.delete(dir, "rf")
	sh({ "git", "clone", "-q", "--shared", "--no-checkout", repo, dir })
	sh({ "git", "-C", dir, "remote", "set-url", "origin", url })
	local v10 = git_rev(repo, "refs/tags/v1.0.0")
	sh({ "git", "-C", dir, "checkout", "-q", v10 })
	assert(vim.uv.fs_stat(vim.fs.joinpath(dir, ".git/objects/info/alternates")), "fixture lacks alternates")

	write(vim.fs.joinpath(repo, "lua/demo.lua"), 'return { v = "three" }\n')
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "three" }, repo)
	local tip = git_rev(repo, "HEAD")
	yap.setup({ { url = url, name = "demo" } }, opts)
	local report = yap.update(nil, { force = true, self = false })
	assert(#report.updated == 1 and #report.failed == 0, vim.inspect(report))
	assert(git_rev(dir, "HEAD") == tip, "update did not advance from alternates checkout")
	assert(read(vim.fs.joinpath(dir, "lua/demo.lua")):find("three", 1, true), "updated files missing")
	assert(
		vim.uv.fs_stat(vim.fs.joinpath(dir, ".git/objects/info/alternates")) == nil,
		"updated clone kept alternates dependency"
	)
	vim.fn.rename(repo, repo .. ".gone")
	assert(git.rev(dir, "HEAD") == tip, "updated checkout lost remote-tracking object after source removal")
end)

test("self: apply revalidates branch, clean tree and expected HEAD", function()
	local selfmod = require("yap.internal.self")
	local upstream = new_dir("self-apply-upstream")
	sh({ "git", "init", "-q", "-b", "main" }, upstream)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, upstream)
	sh({ "git", "config", "user.name", "yap tests" }, upstream)
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, upstream)
	sh({ "git", "commit", "-qm", "one" }, upstream)
	local clone = vim.fs.joinpath(new_dir("self-apply-clone-parent"), "clone")
	sh({ "git", "clone", "-q", upstream, clone })
	sh({ "git", "config", "user.email", "yap@example.invalid" }, clone)
	sh({ "git", "config", "user.name", "yap tests" }, clone)
	local initial = git_rev(clone, "HEAD")
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return { two = true }\n")
	sh({ "git", "commit", "-qam", "two" }, upstream)
	local tip = git_rev(upstream, "HEAD")
	local change = selfmod.check(clone)
	assert(
		change.state == "update-available" and change.old == initial and change.new == tip and change.branch == "main",
		vim.inspect(change)
	)

	write(vim.fs.joinpath(clone, "lua/yap/init.lua"), "return { dirty = true }\n")
	local ok, err = pcall(selfmod.apply, clone, "main", initial)
	assert(not ok and tostring(err):find("clean", 1, true), tostring(err))
	assert(git_rev(clone, "HEAD") == initial, "apply moved a dirty checkout")
	sh({ "git", "checkout", "-q", "--", "lua/yap/init.lua" }, clone)

	sh({ "git", "checkout", "-qb", "feature" }, clone)
	ok, err = pcall(selfmod.apply, clone, "main", initial)
	assert(not ok and tostring(err):find("branch", 1, true), tostring(err))
	assert(git_rev(clone, "HEAD") == initial, "apply moved an off-branch checkout")
	sh({ "git", "checkout", "-q", "main" }, clone)

	write(vim.fs.joinpath(clone, "local-note.lua"), "local\n")
	sh({ "git", "add", "-A" }, clone)
	sh({ "git", "commit", "-qm", "local" }, clone)
	local moved = git_rev(clone, "HEAD")
	ok, err = pcall(selfmod.apply, clone, "main", initial)
	assert(not ok and tostring(err):find("HEAD", 1, true), tostring(err))
	assert(git_rev(clone, "HEAD") == moved, "apply moved a checkout whose HEAD changed")
	sh({ "git", "reset", "-q", "--hard", initial }, clone)

	ok, err = pcall(selfmod.apply, clone, "main", initial, string.rep("0", 40))
	assert(not ok and tostring(err):find("expected", 1, true), tostring(err))
	assert(git_rev(clone, "HEAD") == initial, "apply moved a checkout with wrong expected target")

	-- Remote advances after check: apply must refuse the stale expected_new target.
	write(vim.fs.joinpath(upstream, "lua/yap/init.lua"), "return { three = true }\n")
	sh({ "git", "commit", "-qam", "three" }, upstream)
	local tip2 = git_rev(upstream, "HEAD")
	sh({ "git", "fetch", "-q", "origin" }, clone)
	ok, err = pcall(selfmod.apply, clone, "main", initial, tip)
	assert(not ok and tostring(err):find("changed", 1, true), tostring(err))
	assert(git_rev(clone, "HEAD") == initial, "apply ignored a moved remote target")

	local old, new = selfmod.apply(clone, "main", initial, tip2)
	assert(old == initial and new == tip2 and git_rev(clone, "HEAD") == tip2, "apply did not fast-forward")
end)

test("self: detect ignores vendored yap inside an enclosing parent repository", function()
	local selfmod = require("yap.internal.self")
	local upstream = new_dir("self-nested-upstream")
	sh({ "git", "init", "-q", "-b", "main" }, upstream)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, upstream)
	sh({ "git", "config", "user.name", "yap tests" }, upstream)
	local nested_file = vim.fs.joinpath(upstream, "vendor/yap/lua/yap/init.lua")
	write(nested_file, "return {}\n")
	sh({ "git", "add", "-A" }, upstream)
	sh({ "git", "commit", "-qm", "one" }, upstream)
	local parent = vim.fs.joinpath(new_dir("self-nested-parent"), "parent")
	sh({ "git", "clone", "-q", upstream, parent })
	local nested = vim.fs.joinpath(parent, "vendor/yap")
	local initial = git_rev(parent, "HEAD")
	write(nested_file, "return { two = true }\n")
	sh({ "git", "commit", "-qam", "two" }, upstream)
	assert(git_rev(upstream, "HEAD") ~= initial, "fixture did not advance upstream")

	assert(selfmod.detect({ self_dir = nested }) == nil, "vendored yap bound to enclosing parent repo")
	local inst = require("yap.installer")
	local pack = new_dir("self-nested-pack")
	local compiled = { registry = {}, order = {} }
	local opts = {
		pack_dir = pack,
		lock_path = vim.fs.joinpath(pack, "yap-lock.json"),
		self_dir = nested,
		force = true,
	}
	assert(inst.status(compiled, opts).self == nil, "status reported self for nested yap")
	local report = inst.update(compiled, nil, opts)
	assert(report.self == nil, "update touched nested yap: " .. vim.inspect(report.self))
	assert(git_rev(parent, "HEAD") == initial, "self-update fast-forwarded enclosing parent repository")
end)

test("git/self: .git/HEAD symref path traversal is rejected", function()
	local git = require("yap.git")
	local selfmod = require("yap.internal.self")
	local parent = new_dir("head-traversal-parent")
	local repo = vim.fs.joinpath(parent, "repo")
	vim.fn.mkdir(repo, "p")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(vim.fs.joinpath(repo, "lua/yap/init.lua"), "return {}\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "one" }, repo)
	local sentinel = string.rep("a", 40)
	write(vim.fs.joinpath(parent, "outside"), sentinel .. "\n")
	write(vim.fs.joinpath(repo, ".git/HEAD"), "ref: refs/heads/../../../../outside\n")
	local ok, res = pcall(git.head, repo)
	assert(not ok, "HEAD traversal resolved outside file: " .. tostring(res))
	local st = selfmod.state(repo)
	assert(st.state == "error", "self.state did not reject invalid HEAD: " .. vim.inspect(st))
	local apply_ok, apply_err = pcall(selfmod.apply, repo, "../../../../outside", sentinel)
	assert(not apply_ok and tostring(apply_err):find("branch", 1, true), tostring(apply_err))
end)

test("self: state contains git errors instead of throwing", function()
	local selfmod = require("yap.internal.self")
	local repo = make_repo("self-state-error-src", { { tag = "v1.0.0", value = "one" } })
	vim.fn.delete(vim.fs.joinpath(repo, ".git/objects"), "rf")
	local ok, st = pcall(selfmod.state, repo)
	assert(ok, "self.state threw: " .. tostring(st))
	assert(st.state == "error" and st.error ~= nil, "self.state did not report error: " .. vim.inspect(st))
	local check = selfmod.check(repo)
	assert(check.state == "skipped-error", "check did not skip error state: " .. vim.inspect(check))
end)

test("git: run_parallel raises when wait times out", function()
	local git = require("yap.git")
	local original = vim.wait
	local waited = false
	vim.wait = function()
		waited = true
		return false
	end
	local saved_co
	local ran_later = false
	local ok, err = pcall(git.run_parallel, {
		function()
			saved_co = coroutine.running()
			coroutine.yield()
		end,
		function()
			ran_later = true
		end,
	}, 1)
	vim.wait = original
	assert(waited, "run_parallel did not wait")
	assert(not ok and tostring(err):find("timed out", 1, true), "timeout error missing: " .. tostring(err))
	assert(saved_co, "timed-out task did not yield")
	local resumed, resume_err = coroutine.resume(saved_co)
	assert(resumed, "could not resume timed-out worker: " .. tostring(resume_err))
	assert(not ran_later, "timed-out worker ran a later task")
end)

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

---------------------------------------------------------------------------
-- :Yap command completion and report rendering
---------------------------------------------------------------------------

local function contains(haystack, needle)
	return haystack:find(needle, 1, true) ~= nil
end

local function capture_notify(fn)
	local calls = {}
	local original = vim.notify
	vim.notify = function(msg, level)
		calls[#calls + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(fn)
	vim.notify = original
	if not ok then
		error(err, 0)
	end
	return calls
end

test("commands: completion handles modifiers, bang and update plugin names", function()
	local commands = require("yap.commands")
	local pack_dir = vim.fs.joinpath(new_dir("pack-commands-complete"), "pack", "yap")
	yap.setup({ { "author/alpha" }, { "author/beta" } }, { pack_dir = pack_dir })
	local subcommands = { "status", "sync", "update", "clean", "reload" }
	local plugins = { "alpha", "beta" }

	local function expect(actual, expected, label)
		assert(vim.deep_equal(actual, expected), label .. ": " .. vim.inspect(actual))
	end

	expect(commands.complete("", "Yap "), subcommands, "plain subcommands")
	expect(commands.complete("up", "Yap up"), { "update" }, "plain subcommand prefix")
	expect(commands.complete("", "Yap update "), plugins, "plain update names")
	expect(commands.complete("a", "Yap update a"), { "alpha" }, "plain update name prefix")

	for _, prefix in ipairs({
		":silent Yap ",
		":silent! Yap ",
		":noautocmd Yap ",
		"Yap! ",
		":silent Yap! ",
	}) do
		expect(commands.complete("", prefix), subcommands, "subcommands after " .. prefix)
	end

	for _, prefix in ipairs({
		":silent Yap update ",
		":silent! Yap update ",
		":noautocmd Yap update ",
		"Yap! update ",
		":silent Yap! update ",
		":filter /alpha/ Yap update ",
	}) do
		expect(commands.complete("", prefix), plugins, "update names after " .. prefix)
	end

	expect(commands.complete("a", ":silent Yap update a"), { "alpha" }, "update prefix after modifier")
	expect(commands.complete("", ":silent Yap status "), {}, "no names after status")
end)

test("commands: update report renders self states and avoids contradictory output", function()
	local commands = require("yap.commands")
	local function dispatch_update(report, bang)
		bang = bang == true
		local calls = capture_notify(function()
			commands.dispatch({
				update = function(names, opts)
					assert(names == nil, "unexpected names: " .. vim.inspect(names))
					assert(opts.confirm == not bang and opts.force == bang, "update opts: " .. vim.inspect(opts))
					return report
				end,
			}, { fargs = { "update" }, bang = bang })
		end)
		assert(#calls == 1, "expected one notification: " .. vim.inspect(calls))
		return calls[1]
	end

	local function empty_report(self)
		return { updated = {}, unchanged = {}, failed = {}, installed = {}, self = self }
	end

	local updated = dispatch_update(empty_report({ state = "updated", old = "aaaaaaaa1111", new = "bbbbbbbb2222" }))
	assert(contains(updated.msg, "yap self-update: updated"), updated.msg)
	assert(contains(updated.msg, "aaaaaaaa..bbbbbbbb"), updated.msg)
	assert(contains(updated.msg, "restart Neovim"), updated.msg)
	assert(not contains(updated.msg, "nothing to do"), updated.msg)
	assert(updated.level == vim.log.levels.INFO, tostring(updated.level))

	local current = dispatch_update(empty_report({ state = "up-to-date", rev = "1234567890abcdef" }))
	assert(contains(current.msg, "yap self-update: up-to-date"), current.msg)
	assert(contains(current.msg, "head 12345678"), current.msg)
	assert(not contains(current.msg, "nothing to do"), current.msg)

	for _, state in ipairs({
		"skipped-dirty",
		"skipped-off-branch",
		"skipped-diverged",
		"skipped-offline",
		"skipped-no-remote-ref",
		"cancelled",
	}) do
		local call = dispatch_update(empty_report({ state = state }))
		assert(contains(call.msg, state), state .. ": " .. call.msg)
		assert(not contains(call.msg, "nothing to do"), state .. ": " .. call.msg)
		assert(call.level == vim.log.levels.INFO, state .. " level: " .. tostring(call.level))
	end

	local skipped_error = dispatch_update(empty_report({ state = "skipped-error", reason = "unreadable HEAD" }))
	assert(contains(skipped_error.msg, "skipped-error"), skipped_error.msg)
	assert(contains(skipped_error.msg, "unreadable HEAD"), skipped_error.msg)
	assert(skipped_error.level == vim.log.levels.WARN, tostring(skipped_error.level))

	local failed = dispatch_update(empty_report({ state = "failed", err = "merge failed" }))
	assert(contains(failed.msg, "yap self-update: failed"), failed.msg)
	assert(contains(failed.msg, "merge failed"), failed.msg)
	assert(not contains(failed.msg, "nothing to do"), failed.msg)
	assert(failed.level == vim.log.levels.WARN, tostring(failed.level))

	local errored = dispatch_update(empty_report({ state = "error", error = "bad HEAD" }))
	assert(contains(errored.msg, "yap self-update: error"), errored.msg)
	assert(contains(errored.msg, "bad HEAD"), errored.msg)
	assert(errored.level == vim.log.levels.WARN, tostring(errored.level))

	local combined = dispatch_update({
		installed = { "fresh" },
		updated = { { id = "demo", rev = "1234567890", label = "v1.2.0" } },
		unchanged = { "other" },
		failed = {},
		self = { state = "updated", old = "11111111", new = "22222222" },
	}, true)
	assert(contains(combined.msg, "installed 1: fresh"), combined.msg)
	assert(contains(combined.msg, "updated 1: demo v1.2.0"), combined.msg)
	assert(contains(combined.msg, "up to date: 1"), combined.msg)
	assert(contains(combined.msg, "yap self-update: updated"), combined.msg)
	assert(not contains(combined.msg, "nothing to do"), combined.msg)

	local cancelled = dispatch_update({
		cancelled = true,
		failed = { { id = "bad", err = "boom" } },
		self = { state = "cancelled" },
	})
	assert(contains(cancelled.msg, "cancelled"), cancelled.msg)
	assert(contains(cancelled.msg, "failed bad: boom"), cancelled.msg)
	local _, cancel_count = cancelled.msg:gsub("cancelled", "")
	assert(cancel_count == 1, "cancelled self state duplicated: " .. cancelled.msg)
	assert(cancelled.level == vim.log.levels.WARN, tostring(cancelled.level))
end)

test("commands: status summary includes errors, unmanaged and error detail", function()
	local commands = require("yap.commands")
	local status = {
		plugins = {
			{
				id = "broken",
				kind = "start",
				state = "error",
				dir = "/tmp/broken",
				locked_rev = "abcdef123456",
				error = "fatal: not a git repository",
			},
			{
				id = "ok",
				kind = "opt",
				state = "ok",
				rev = "1234567890ab",
				locked_rev = "1234567890ab",
				dir = "/tmp/ok",
			},
		},
		stale = {},
		unmanaged = { "extra" },
		errors = { "broken" },
		self = { state = "error", rev = "fedcba987654", error = "could not read HEAD" },
		summary = { total = 2, installed = 2, missing = 0, mismatch = 0, errors = 1, stale = 0 },
	}
	local calls = capture_notify(function()
		commands.dispatch({
			status = function()
				return status
			end,
		}, { fargs = { "status" }, bang = false })
	end)
	assert(#calls == 1, "expected one notification: " .. vim.inspect(calls))
	local msg = calls[1].msg
	assert(calls[1].level == vim.log.levels.INFO, tostring(calls[1].level))
	assert(contains(msg, "total 2, installed 2, missing 0, mismatch 0, stale 0"), msg)
	assert(contains(msg, "errors 1"), msg)
	assert(contains(msg, "unmanaged 1"), msg)
	assert(contains(msg, "broken"), msg)
	assert(contains(msg, "fatal: not a git repository"), msg)
	assert(contains(msg, "could not read HEAD"), msg)

	local fallback_calls = capture_notify(function()
		commands.dispatch({
			status = function()
				return {
					plugins = {},
					stale = {},
					errors = { "broken" },
					summary = { total = 0, installed = 0, missing = 0, mismatch = 0, stale = 0 },
				}
			end,
		}, { fargs = { "status" }, bang = false })
	end)
	assert(contains(fallback_calls[1].msg, "errors 1"), fallback_calls[1].msg)
end)

---------------------------------------------------------------------------
-- Spec validation / compatibility regressions
---------------------------------------------------------------------------

test("compile: validates unsafe names/paths, sparse arrays and cyclic specs", function()
	local spec_lib = require("yap.spec")
	local function fails(specs, needle, opts)
		local ok, err = pcall(spec_lib.compile, specs, opts)
		assert(not ok, "expected failure containing " .. needle)
		assert(tostring(err):find(needle, 1, true), ("%s not in %s"):format(needle, tostring(err)))
	end

	-- NUL/control bytes in names and path-like fields must be rejected before any path is built.
	fails({ { "author/a", name = "foo\0bar" } }, "NUL")
	fails({ { "author/a", name = "foo\1bar" } }, "control")
	fails({ { src = "/tmp/foo\0bar", name = "a" } }, "NUL")
	fails({ { dir = "/tmp/foo\0bar", name = "a" } }, "NUL")
	fails({ { url = "file:///tmp/foo\0bar", name = "a" } }, "NUL")
	fails({ { "author/a", dev = "/tmp/foo\0bar" } }, "NUL")
	fails({ { "author/a", dev_path = "/tmp/foo\0bar" } }, "NUL")
	fails({ { "author/a", branch = "main\0x" } }, "NUL")

	-- dev_path type/non-empty validation.
	fails({ { "author/a", dev_path = 42 } }, "dev_path")
	fails({ { "author/a", dev_path = {} } }, "dev_path")
	fails({ { "author/a", dev_path = "" } }, "dev_path")
	fails({ { "author/a", dev = 42 } }, "dev must be")

	-- Revision expressions are not exact branch/tag names or commit ids.
	fails({ { "author/a", branch = "main~1" } }, "revision expressions")
	fails({ { "author/a", branch = "main..other" } }, "revision expressions")
	fails({ { "author/a", branch = "main@{0}" } }, "revision expressions")
	fails({ { "author/a", tag = "v1.0.0^{}" } }, "revision expressions")
	fails({ { "author/a", tag = "v1.0.0~1" } }, "revision expressions")
	fails({ { "author/a", commit = "HEAD~1" } }, "revision expressions")
	fails({ { "author/a", commit = "main^{/one}" } }, "revision expressions")
	fails({ { "author/a", commit = ".." } }, "revision expressions")
	local valid_refs = spec_lib.compile({
		{ "author/refs-ok", name = "refs-ok", branch = "feature/x", tag = "v1.2.3", commit = "abcdef123456" },
	})
	assert(valid_refs.registry["refs-ok"], "valid exact branch/tag/commit were rejected")

	-- keys entry desc type and empty keys[].ft arrays.
	fails({ { "author/a", keys = { { "<F5>", desc = 42 } } } }, "desc")
	fails({ { "author/a", keys = { { "<F5>", ft = {} } } } }, "empty array")
	fails({ { "author/a", keys = { { "<F5>", ft = { [1] = "lua", [3] = "python" } } } } }, "sparse")
	fails({ { "author/a", keys = { { "<F5>", ft = { lua = true } } } } }, "sparse")

	-- Empty event patterns/pattern arrays.
	fails({ { "author/a", event = { { event = "BufRead", pattern = "" } } } }, "pattern")
	fails({ { "author/a", event = { { event = "BufRead", pattern = {} } } } }, "pattern array must not be empty")
	fails({ { "author/a", event = { { event = "BufRead", pattern = { "*.rs", "" } } } } }, "pattern must not be empty")
	fails({ { "author/a", event = { { event = {} } } } }, "event must not be empty")
	fails({ { "author/a", event = { pattern = "*.rs" } } }, "event must be specified")

	-- Empty module string/array and sparse arrays in trigger/install fields.
	fails({ { "author/a", module = "" } }, "module must be a non-empty string")
	fails({ { "author/a", module = { [1] = "a", [3] = "b" } } }, "sparse")
	fails({ { "author/a", ft = { [1] = "lua", [3] = "python" } } }, "sparse")
	fails({ { "author/a", cmd = { [2] = "Foo" } } }, "sparse")
	fails({ { "author/a", after = { [1] = "x", [3] = "y" } } }, "sparse")
	fails({ { "author/a", build = { [1] = "echo one", [3] = "echo two" } } }, "sparse")
	fails({ { "author/a", dependencies = { [1] = "dep-a", [3] = "dep-b" } } }, "sparse")
	fails({ { "author/a" } }, "sparse", { dev = { patterns = { [1] = "author/", [3] = "other/" } } })
	fails({ { "author/a" } }, "sparse", { dev = { patterns = { ["author/"] = true } } })

	-- Cyclic and sparse spec tables must fail with an actionable error, never recurse/crash.
	local cyclic = {}
	cyclic[1] = cyclic
	fails({ cyclic }, "cyclic")
	fails({ { [1] = "author/a", [3] = "author/b" } }, "sparse")
	fails({ { [1] = "author/a", [3] = "author/b", name = "x" } }, "sparse")

	local ok_spec = yap.compile({ { "author/ok", name = "ok", keys = { { "<F5>", desc = "valid desc" } } } })
	assert(ok_spec.registry.ok, "valid keys desc was rejected")
end)

test("compile: reserved temp/backup ids, src alias, map-shaped fields and dev_root", function()
	local spec_lib = require("yap.spec")
	local function fails(specs, needle, opts)
		local ok, err = pcall(spec_lib.compile, specs, opts)
		assert(not ok, "expected failure containing " .. needle)
		assert(tostring(err):find(needle, 1, true), ("%s not in %s"):format(needle, tostring(err)))
	end

	-- Generated temp/backup suffixes are reserved even as substrings; valid dotted/hyphenated/digit ids still work.
	fails({ { "author/a", name = "foo.yap-tmp-1-2" } }, "reserved")
	fails({ { "author/a", name = "foo.yap-old-1-2" } }, "reserved")
	fails({ { "author/a", name = "foo.yap-tmp-extra" } }, "reserved")
	fails({ { "author/a", name = "foo.yap-old-extra" } }, "reserved")
	fails({ { "author/foo.yap-tmp-1-2" } }, "reserved")
	fails({ { dir = "/tmp/foo.yap-old-1-2" } }, "reserved")
	local valid = spec_lib.compile({
		{ "author/my.plugin-2.vim", name = "my.plugin-2.vim" },
		{ "author/dotted.name-9" },
		{ "author/foo-yap-tmp-1-2" },
		{ "author/foo.yap-tmp" },
		{ "author/foo.yap-oldish-1" },
	})
	assert(
		valid.registry["my.plugin-2.vim"] and valid.registry["dotted.name-9"],
		"valid dotted/hyphenated/digit names rejected"
	)
	assert(
		valid.registry["foo-yap-tmp-1-2"] and valid.registry["foo.yap-tmp"] and valid.registry["foo.yap-oldish-1"],
		"reserved-marker lookalikes rejected"
	)

	-- .src is validated even when [1] is present and shadows it.
	fails({ { "author/a", src = 42 } }, "src must be a non-empty string")
	fails({ { "author/a", src = "" } }, "src must be a non-empty string")
	fails({ { "author/a", src = "bad\0src" } }, "src")
	fails({ { src = 42, name = "a" } }, "src must be a non-empty string")

	-- Map-shaped after/build are rejected instead of silently iterated as empty.
	fails({ { "author/a", after = { dep = true } } }, "map-shaped")
	fails({ { "author/a", after = { [1] = "dep", extra = true } } }, "map-shaped")
	fails({ { "author/a", build = { cmd = "echo hi" } } }, "map-shaped")
	fails({ { "author/a", build = { [1] = "echo hi", extra = true } } }, "map-shaped")

	-- opts.dev_root must be a usable path string.
	fails({ { "author/a", dev = true } }, "dev_root", { dev_root = 42 })
	fails({ { "author/a" } }, "dev_root", { dev_root = "" })
	fails({ { "author/a" } }, "dev_root", { dev_root = {} })
	fails({ { "author/a" } }, "NUL", { dev_root = "/tmp/dev\0root" })
	local dev_root = new_dir("spec-dev-root")
	local dev_compiled = spec_lib.compile({ { "author/devplugin", dev = true } }, { dev_root = dev_root })
	assert(
		dev_compiled.registry.devplugin.local_plugin == true
			and dev_compiled.registry.devplugin.dir == vim.fs.joinpath(dev_root, "devplugin"),
		"valid opts.dev_root rejected: " .. vim.inspect(dev_compiled.registry.devplugin)
	)

	-- Dot-relative sources are local checkouts (never managed or GitHub-prefixed), including hidden directories.
	local hidden = spec_lib.compile({
		{ ".hidden/repo", name = "hidden-repo" },
		{ src = ".hidden/repo2", name = "hidden-repo2" },
	})
	local entry = hidden.registry["hidden-repo"]
	assert(entry and entry.local_plugin == true, "hidden relative source stayed managed: " .. vim.inspect(entry))
	assert(
		entry.src == ".hidden/repo" and entry.dir:sub(-#"/.hidden/repo") == "/.hidden/repo",
		"hidden relative source path: " .. vim.inspect(entry)
	)
	local alias = hidden.registry["hidden-repo2"]
	assert(
		alias and alias.local_plugin == true and alias.src == ".hidden/repo2",
		"hidden relative .src stayed managed: " .. vim.inspect(alias)
	)
end)

test("compile: local/dev source precedence, root path, url preservation and schemes", function()
	local dev_root = new_dir("semantics-dev-root")
	local local_dir = new_dir("semantics-local-dir")
	local dev_dir = new_dir("semantics-dev-dir")
	vim.fn.mkdir(vim.fs.joinpath(dev_root, "dirwins"), "p")
	local seen
	local compiled = yap.compile({
		{ "author/dirwins", name = "dirwins", dir = local_dir, dev = dev_dir },
		{ "author/devpathwins", name = "devpathwins", dir = local_dir, dev_path = dev_dir },
		{ "author/fallback", name = "fallback", dev = true },
		{ dir = "/", name = "rootdir" },
		{ src = "/", name = "rootsrc" },
		{ "file:///tmp/yap-repo", name = "file-src" },
		{ "ssh://git@example.invalid/x.git", name = "ssh-src" },
		{ "git://example.invalid/x.git", name = "git-src" },
		{ "ext::git-upload-pack /tmp/yap-repo", name = "ext-src" },
		{
			"author/urlcheck",
			name = "urlcheck",
			dir = local_dir,
			event = function(plugin)
				seen = plugin
				return "User YapUrlCheck"
			end,
		},
	}, { dev = { path = dev_root, fallback = true } })

	local dirwins = compiled.registry.dirwins
	assert(dirwins.local_plugin == true and dirwins.dir == local_dir, "dir did not win: " .. vim.inspect(dirwins))
	assert(dirwins.src == "https://github.com/author/dirwins", "remote src lost: " .. tostring(dirwins.src))
	local devpathwins = compiled.registry.devpathwins
	assert(
		devpathwins.local_plugin == true and devpathwins.dir == local_dir,
		"dir did not win over dev_path: " .. vim.inspect(devpathwins)
	)
	local fallback = compiled.registry.fallback
	assert(fallback.local_plugin == false, "missing dev fallback stayed local")
	assert(fallback.dev == nil and fallback.dev_path == nil, "fallback did not clear dev: " .. vim.inspect(fallback))
	assert(fallback.src == "https://github.com/author/fallback", "fallback src: " .. tostring(fallback.src))
	assert(compiled.registry.rootdir.dir == "/", "root dir became " .. vim.inspect(compiled.registry.rootdir.dir))
	assert(compiled.registry.rootdir.src == "/", "root src became " .. vim.inspect(compiled.registry.rootdir.src))
	assert(compiled.registry.rootsrc.dir == "/", "root src dir became " .. vim.inspect(compiled.registry.rootsrc.dir))
	assert(compiled.registry["file-src"].src == "file:///tmp/yap-repo", "file:// src mangled")
	assert(compiled.registry["ssh-src"].src == "ssh://git@example.invalid/x.git", "ssh:// src mangled")
	assert(compiled.registry["git-src"].src == "git://example.invalid/x.git", "git:// src mangled")
	assert(compiled.registry["ext-src"].src == "ext::git-upload-pack /tmp/yap-repo", "ext:: src mangled")
	assert(
		compiled.registry.urlcheck.src == "https://github.com/author/urlcheck"
			and compiled.registry.urlcheck.dir == local_dir,
		"local plugin lost remote url: " .. vim.inspect(compiled.registry.urlcheck)
	)
	assert(seen and seen.dir == local_dir and seen.url == "https://github.com/author/urlcheck", vim.inspect(seen))

	-- Version ranges are validated even for local dir/dev specs (but never lowered/applied to local checkouts).
	local function fails_version(spec, opts)
		local ok, err = pcall(yap.compile, { spec }, opts)
		assert(not ok and tostring(err):find("semver range"), tostring(err))
	end
	fails_version({ dir = local_dir, name = "v-dir", version = "not-a-range" })
	fails_version({ "author/v-dev", name = "v-dev", dev = true, version = "not-a-range" }, { dev = { path = dev_root } })
	fails_version({ "author/v-devpath", name = "v-devpath", dev_path = dev_dir, version = "not-a-range" })
	local good = yap.compile({ { dir = local_dir, name = "v-good", version = "^1.0.0" } })
	assert(good.registry["v-good"].version == "^1.0.0", "local version metadata missing")
end)

test("compile: dependencies single spec-table forms and unsupported-only specs", function()
	local local_dir = new_dir("dep-single-local")
	local compiled = yap.compile({
		{
			"author/parent",
			name = "parent",
			dependencies = { "author/dep", name = "dep-renamed", opts = { x = 7 }, lazy = true },
		},
		{
			"author/parent2",
			name = "parent2",
			dependencies = {
				dir = local_dir,
				name = "dep-local",
				opts = { y = 9 },
				config = function() end,
			},
		},
	})
	local dep = compiled.registry["dep-renamed"]
	assert(dep and dep.opts and dep.opts.x == 7 and dep.lazy == true, "single dep fields dropped: " .. vim.inspect(dep))
	assert(
		vim.tbl_contains(compiled.registry.parent.after, "dep-renamed"),
		"single dep not wired into after: " .. vim.inspect(compiled.registry.parent.after)
	)
	local local_dep = compiled.registry["dep-local"]
	assert(
		local_dep and local_dep.local_plugin == true and local_dep.dir == local_dir and local_dep.opts.y == 9,
		"map-only dep dropped fields: " .. vim.inspect(local_dep)
	)
	assert(
		vim.tbl_contains(compiled.registry.parent2.after, "dep-local"),
		"map-only dep not wired into after: " .. vim.inspect(compiled.registry.parent2.after)
	)

	local spec_lib = require("yap.spec")
	local unsupported = spec_lib.compile({
		{ import = "my.plugins" },
		{ specs = { { "author/x" } } },
	})
	assert(vim.tbl_count(unsupported.registry) == 0, "unsupported-only specs registered plugins")
	local ids = {}
	for _, d in ipairs(unsupported.diagnostics) do
		if d.id == "yap-020" then
			ids[d.id] = (ids[d.id] or 0) + 1
		end
	end
	assert((ids["yap-020"] or 0) == 2, "missing yap-020 diagnostics: " .. vim.inspect(unsupported.diagnostics))
	local with_source = spec_lib.compile({ { "author/x", name = "x", import = "my.plugins" } })
	assert(with_source.registry.x, "sourced spec with import was dropped")
	assert(
		#with_source.diagnostics == 1 and with_source.diagnostics[1].id == "yap-020",
		"import diagnostic missing: " .. vim.inspect(with_source.diagnostics)
	)
end)

test("compile: disabled/throwing function triggers and key route cancellation", function()
	local calls = 0
	local compiled = yap.compile({
		{
			"author/disabled-event",
			name = "disabled-event",
			enabled = false,
			event = function()
				calls = calls + 1
				return "User YapDisabledFn"
			end,
		},
		{
			"author/disabled-cmd",
			name = "disabled-cmd",
			cond = false,
			cmd = function()
				calls = calls + 1
				return "YapDisabledFnCmd"
			end,
		},
		{
			"author/enabled-cmd",
			name = "enabled-cmd",
			cmd = function()
				return "YapEnabledFnCmd"
			end,
		},
	})
	assert(calls == 0, "statically disabled trigger functions executed")
	assert(compiled.routes.events.User == nil, "disabled event route registered")
	assert(compiled.routes.cmds.YapDisabledFnCmd == nil, "disabled cmd route registered")
	assert(vim.tbl_contains(compiled.routes.cmds.YapEnabledFnCmd or {}, "enabled-cmd"), "valid cmd route missing")
	assert(compiled.registry["disabled-event"].pack_kind == "opt", "disabled function trigger must stay lazy")

	local ok, thrown = pcall(yap.compile, {
		{
			"author/throwfn",
			name = "throwfn",
			cmd = function()
				error("boom")
			end,
			ft = function()
				return "throwft"
			end,
		},
		{
			"author/goodfn",
			name = "goodfn",
			cmd = function()
				return "YapGoodFnCmd"
			end,
		},
	})
	assert(ok, tostring(thrown))
	local msg = table.concat(
		vim.tbl_map(function(d)
			return d.message or d.detail or ""
		end, thrown.diagnostics),
		"\n"
	)
	assert(msg:find("cmd trigger function failed:") and msg:find("boom"), "throw warning missing: " .. msg)
	assert(vim.tbl_contains(thrown.routes.fts.throwft or {}, "throwfn"), "sibling valid trigger lost")
	assert(vim.tbl_contains(thrown.routes.cmds.YapGoodFnCmd or {}, "goodfn"), "other plugin trigger lost")

	-- Equivalent lhs cancellation: <C-h> and <c-H> address the same key.
	local cancelled = yap.compile({
		{
			"author/key-equiv",
			name = "key-equiv",
			keys = { { "<C-h>", rhs = "x" }, { "<c-H>", rhs = false } },
		},
	})
	assert(cancelled.routes.keys["<C-h>"] == nil and cancelled.routes.keys["<c-H>"] == nil, "equivalent lhs not canceled")

	-- rhs=false cancels only this plugin's own binding (lazy.nvim resolves keys per plugin), not another plugin's.
	local fn_not_canceled = yap.compile({
		{
			"author/fn-key",
			name = "fn-key",
			keys = function()
				return "<F5>"
			end,
		},
		{ "author/static-false", name = "static-false", keys = { { "<F5>", rhs = false } } },
	})
	assert(
		vim.tbl_contains((fn_not_canceled.routes.keys["<F5>"] or {})[1].ids or {}, "fn-key"),
		"other plugin's false canceled a function key"
	)
	local static_not_canceled = yap.compile({
		{ "author/static-key", name = "static-key", keys = { "<F5>" } },
		{ "author/static-false", name = "static-false", keys = { { "<F5>", rhs = false } } },
	})
	assert(
		vim.tbl_contains((static_not_canceled.routes.keys["<F5>"] or {})[1].ids or {}, "static-key"),
		"other plugin's false canceled a static key"
	)

	-- Mixed function/static declaration order within one plugin's key list for rhs=false cancellation.
	local canceled_mixed = yap.compile({
		{
			"author/mixed-fn-false",
			name = "mixed-fn-false",
			keys = {
				{ "<F9>", rhs = function() end },
				{ "<F9>", rhs = false },
			},
		},
	})
	assert(canceled_mixed.routes.keys["<F9>"] == nil, "later false did not cancel function rhs binding")
	local readded_mixed = yap.compile({
		{
			"author/mixed-false-fn",
			name = "mixed-false-fn",
			keys = {
				{ "<F9>", rhs = false },
				{ "<F9>", rhs = function() end },
			},
		},
	})
	assert(
		vim.tbl_contains((readded_mixed.routes.keys["<F9>"] or {})[1].ids or {}, "mixed-false-fn"),
		"later function rhs binding did not re-add canceled key"
	)
	local canceled_fn_list = yap.compile({
		{
			"author/mixed-list",
			name = "mixed-list",
			keys = function()
				return {
					{ "<F9>", rhs = function() end },
					{ "<F9>", rhs = false },
				}
			end,
		},
	})
	assert(canceled_fn_list.routes.keys["<F9>"] == nil, "later false did not cancel function trigger list entry")

	-- Statically disabled plugin options/rhs must not leak onto an active shared key.
	local shared = yap.compile({
		{
			"author/disabled-key",
			name = "disabled-key",
			enabled = false,
			keys = { { "<F6>", rhs = "BAD", desc = "BAD" } },
		},
		{ "author/active-key", name = "active-key", keys = { { "<F6>", rhs = "GOOD", desc = "GOOD" } } },
	})
	local variants = shared.routes.keys["<F6>"] or {}
	assert(#variants == 1, "disabled key variant leaked: " .. vim.inspect(variants))
	assert(
		variants[1].rhs == "GOOD" and variants[1].desc == "GOOD" and vim.deep_equal(variants[1].ids, { "active-key" }),
		"disabled key options leaked: " .. vim.inspect(variants)
	)
	local not_canceled = yap.compile({
		{ "author/active-key2", name = "active-key2", keys = { "<F7>" } },
		{ "author/disabled-false", name = "disabled-false", enabled = false, keys = { { "<F7>", rhs = false } } },
	})
	assert(not_canceled.routes.keys["<F7>"] ~= nil, "disabled plugin false canceled active key")

	-- Dynamic (function verdict) disabled plugin options/rhs must not leak in plan grouping either.
	local disabled_dir = new_dir("keys-dyn-disabled")
	local active_dir = new_dir("keys-dyn-active")
	write(vim.fs.joinpath(disabled_dir, "plugin/plugin.lua"), "vim.g.keys_dyn_disabled = true\n")
	write(vim.fs.joinpath(active_dir, "plugin/plugin.lua"), "vim.g.keys_dyn_active = (vim.g.keys_dyn_active or 0) + 1\n")
	run_child(
		"keys-dynamic-disabled-options",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'dyn-disabled', cond = function() return false end, keys = { { '<F8>', rhs = function() vim.g.keys_dyn_bad = true end, desc = 'BAD' } } },"):format(
				disabled_dir
			),
			("  { dir = %q, name = 'dyn-active', keys = { { '<F8>', rhs = function() vim.g.keys_dyn_rhs = true end, desc = 'GOOD' } } },"):format(
				active_dir
			),
			"})",
		}, "\n"),
		table.concat({
			"local map = vim.fn.maparg('<F8>', 'n', false, true)",
			"assert(map.desc == 'GOOD', 'disabled desc leaked: ' .. tostring(map.desc))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F8>', true, false, true), 'mx', false)",
			"assert(vim.g.keys_dyn_active == 1, 'active plugin did not load')",
			"assert(vim.g.keys_dyn_rhs == true, 'active rhs did not run')",
			"assert(vim.g.keys_dyn_bad == nil, 'disabled rhs ran')",
		}, "\n")
	)
end)

test("semver: wildcard hyphen ranges, prerelease upper bounds and strict string candidates", function()
	local semver = require("yap.internal.semver")
	local function range(spec)
		return semver.to_semver_range(spec)
	end

	local one_star = range("1 - *")
	assert(one_star:has("1.0.0") and one_star:has("2.5.0"), "1 - * lower/unbounded failed")
	assert(not one_star:has("0.9.9"), "1 - * included below lower bound")
	assert(not one_star:has("1.0.0-alpha"), "1 - * included prerelease without lower prerelease")

	local star_one = range("* - 1")
	assert(star_one:has("0.9.9") and star_one:has("1.9.9"), "* - 1 range failed")
	assert(not star_one:has("2.0.0"), "* - 1 included partial upper major")

	local partial_star = range("1.2 - *")
	assert(partial_star:has("1.2.0") and partial_star:has("2.0.0"), "1.2 - * failed")
	assert(not partial_star:has("1.1.9"), "1.2 - * included below lower bound")
	assert(range("1 - x"):has("2.0.0"), "1 - x failed")
	assert(range("* - *"):has("0.0.0") and range("* - *"):has("5.0.0"), "* - * failed")

	-- Both lazy.nvim and Neovim treat the hyphen upper bound as exclusive (`to`).
	local hyphen_upper = range("1.2.3 - 2.0.0")
	assert(hyphen_upper:has("1.2.3") and hyphen_upper:has("1.2.4"), "hyphen range missing lower versions")
	assert(not hyphen_upper:has("2.0.0"), "exclusive hyphen upper bound was included")
	assert(not hyphen_upper:has("2.0.1"), "hyphen range included above upper bound")
	local partial_upper = range("1.2 - 2")
	assert(partial_upper:has("2.9.9"), "partial hyphen upper excluded 2.x")
	assert(not partial_upper:has("3.0.0"), "partial hyphen upper included next major")

	-- lazy.nvim parity: candidate prerelease must equal the lower bound's prerelease tag; the upper bound is exclusive.
	local prerelease = range("1.2.3-alpha - 2.0.0-alpha")
	assert(prerelease:has("1.2.3-alpha"), "prerelease hyphen lower bound failed")
	assert(not prerelease:has("2.0.0-alpha"), "exclusive prerelease hyphen upper bound was included")
	assert(not prerelease:has("2.0.0-beta") and not prerelease:has("2.0.0"), "prerelease parity mismatch")
	local stable_lower = range("1.2.3 - 2.0.0-alpha")
	assert(stable_lower:has("1.2.3"), "stable lower bound missing")
	assert(not stable_lower:has("2.0.0-alpha") and not stable_lower:has("2.0.0"), "stable lower accepted prerelease")

	-- Neovim intentionally clears the prerelease tag on computed ^/~ upper bounds (`~1.2.3-rc` => <1.3.0), while
	-- lazy.nvim retains it on the upper bound; the exact upper prerelease therefore matches here but not in lazy.nvim.
	local tilde_pre = range("~1.2.3-alpha")
	assert(tilde_pre:has("1.2.9-alpha"), "tilde prerelease lower range failed")
	assert(tilde_pre:has("1.3.0-alpha"), "Neovim clears prerelease on ~ upper bound")
	assert(not tilde_pre:has("1.3.0"), "tilde upper accepted stable release with prerelease lower")
	local caret_pre = range("^1.2.3-alpha")
	assert(caret_pre:has("1.2.9-alpha"), "caret prerelease lower range failed")
	assert(caret_pre:has("2.0.0-alpha"), "Neovim clears prerelease on ^ upper bound")
	assert(not caret_pre:has("2.0.0"), "caret upper accepted stable release with prerelease lower")

	-- String candidates use strict full-semver parsing; only an optional v/V prefix is accepted.
	local caret = range("^1.2.3")
	assert(caret:has("1.2.3") and caret:has("v1.2.3") and caret:has("V1.2.3"), "valid string candidates rejected")
	for _, bad in ipairs({
		"1.2.3junk",
		"1.2.3.4",
		"1.2",
		" 1.2.3",
		"1.02.3",
		"abc123",
		"1.2.4-alpha",
	}) do
		assert(not caret:has(bad), "non-strict string candidate accepted: " .. bad)
	end
	assert(not caret:has(42) and not caret:has(nil), "non-version candidates should be false")
	assert(caret:has(vim.version.parse("1.2.3")), "Version object candidate rejected")

	-- Version tokens have at most three components, even when wildcards are involved.
	for _, bad in ipairs({ "1.2.3.*", "1.2.*.*", "*.*.*.*" }) do
		local ok = pcall(range, bad)
		assert(not ok, "over-long wildcard range accepted: " .. bad)
	end

	-- "<" / "<=" have no lower-bound prerelease, so stable candidates below the bound match.
	local strict_lt = range("<1.2.3-alpha")
	assert(strict_lt:has("1.2.2"), "strict upper bound rejected stable version")
	assert(
		not strict_lt:has("1.2.3-alpha") and not strict_lt:has("1.2.2-alpha"),
		"strict upper bound accepted prerelease"
	)
	local inclusive_le = range("<=1.2.3-alpha")
	assert(inclusive_le:has("1.2.2"), "inclusive upper bound rejected stable version")
	assert(inclusive_le:has("1.2.3-alpha"), "inclusive upper bound rejected its own prerelease")
	assert(not inclusive_le:has("1.2.3-beta"), "inclusive upper bound accepted another prerelease")
end)

---------------------------------------------------------------------------
test("compile: function cond and enabled treat nil as disabled", function()
	local a = new_dir("verdict-cond-nil")
	local b = new_dir("verdict-enabled-nil")
	local c = new_dir("verdict-truthy")
	local compiled = yap.compile({
		{
			dir = a,
			name = "verdict-cond-nil",
			cond = function()
				return nil
			end,
		},
		{
			dir = b,
			name = "verdict-enabled-nil",
			enabled = function()
				return nil
			end,
		},
		{
			dir = c,
			name = "verdict-truthy",
			cond = function()
				return 1
			end,
			enabled = function()
				return "yes"
			end,
		},
	})
	local enabled_ok, cond_ok = require("yap.plan").resolve_verdicts(compiled.registry, "/tmp/yap-unused")
	assert(cond_ok["verdict-cond-nil"] == false, "cond returning nil stayed enabled")
	assert(enabled_ok["verdict-enabled-nil"] == false, "enabled returning nil stayed enabled")
	assert(enabled_ok["verdict-truthy"] == true and cond_ok["verdict-truthy"] == true, "truthy verdict lost")
end)

test("startup: eager managed start package with keys restores declared rhs", function()
	local repo = make_repo("start-keys-managed", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-start-keys"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "demo", lazy = true } }, opts)
	yap.sync()
	yap.setup({ { url = "file://" .. repo, name = "demo" } }, opts)
	yap.sync()
	assert(vim.fn.isdirectory(vim.fs.joinpath(pack_dir, "start/demo")) == 1, "not installed under start/")

	run_child(
		"start-keys",
		("yap.setup({ { url = 'file://%s', name = 'demo', lazy = false, keys = { { '<F6>', rhs = function() vim.g.start_key_rhs = (vim.g.start_key_rhs or 0) + 1 end } } } }, { pack_dir = %q })"):format(
			repo,
			pack_dir
		),
		table.concat({
			"local map = vim.fn.maparg('<F6>', 'n', false, true)",
			"assert(map.callback ~= nil or map.rhs ~= nil, 'declared key mapping missing: ' .. vim.inspect(map))",
			"assert(map.desc ~= 'yap: load on key', 'trigger map stayed installed: ' .. tostring(map.desc))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F6>', true, false, true), 'mx', false)",
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.start_key_rhs == 1, 'rhs count ' .. tostring(vim.g.start_key_rhs))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F6>', true, false, true), 'mx', false)",
			"assert(vim.g.start_key_rhs == 2, 'declared rhs did not stay mapped')",
			"assert(vim.g.demo_plugin == 1, 'second press reloaded plugin')",
		}, "\n"),
		nil,
		15000
	)
end)

test("startup: lazy=false module triggers run config exactly once", function()
	local single = new_dir("module-single")
	local array = new_dir("module-array")
	write(vim.fs.joinpath(single, "plugin/plugin.lua"), "vim.g.mod_single_plugin = (vim.g.mod_single_plugin or 0) + 1\n")
	write(vim.fs.joinpath(single, "lua/modone.lua"), "return { value = 'one' }\n")
	write(vim.fs.joinpath(array, "plugin/plugin.lua"), "vim.g.mod_array_plugin = (vim.g.mod_array_plugin or 0) + 1\n")
	write(vim.fs.joinpath(array, "lua/modtwo.lua"), "return { value = 'two' }\n")
	write(vim.fs.joinpath(array, "lua/modthree.lua"), "return { value = 'three' }\n")
	run_child(
		"module-config-once",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'mod-single', lazy = false, module = 'modone', config = function() vim.g.mod_single_config = (vim.g.mod_single_config or 0) + 1 end },"):format(
				single
			),
			("  { dir = %q, name = 'mod-array', lazy = false, module = { 'modtwo', 'modthree' }, config = function() vim.g.mod_array_config = (vim.g.mod_array_config or 0) + 1 end },"):format(
				array
			),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.mod_single_plugin == 1, 'single plugin count ' .. tostring(vim.g.mod_single_plugin))",
			"assert(vim.g.mod_single_config == 1, 'single config count ' .. tostring(vim.g.mod_single_config))",
			"assert(vim.g.mod_array_plugin == 1, 'array plugin count ' .. tostring(vim.g.mod_array_plugin))",
			"assert(vim.g.mod_array_config == 1, 'array config count ' .. tostring(vim.g.mod_array_config))",
		}, "\n")
	)
end)

test("startup: event fired during init replays to the plugin handler", function()
	local dir = new_dir("init-event")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_event_plugin = (vim.g.init_event_plugin or 0) + 1",
			"local g = vim.api.nvim_create_augroup('YapInitEventGroup', { clear = true })",
			"vim.api.nvim_create_autocmd('User', { group = g, pattern = 'YapInitEvent', callback = function(ev)",
			"  vim.g.init_event_handler = (vim.g.init_event_handler or 0) + 1",
			"  vim.g.init_event_data = ev.data",
			"end })",
		}, "\n")
	)
	run_child(
		"init-event",
		table.concat({
			("yap.setup({ { dir = %q, name = 'init-event', event = 'User YapInitEvent' } })"):format(dir),
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapInitEvent', data = { k = 1 } })",
		}, "\n"),
		table.concat({
			"assert(vim.g.init_event_plugin == 1, 'plugin count ' .. tostring(vim.g.init_event_plugin))",
			"assert(vim.g.init_event_handler == 1, 'handler count ' .. tostring(vim.g.init_event_handler))",
			"assert(vim.g.init_event_data and vim.g.init_event_data.k == 1, 'replay data lost')",
		}, "\n")
	)
end)

test("startup: key fired during init replays after plugin files exist", function()
	local dir = new_dir("init-key")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_key_plugin = (vim.g.init_key_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapInitKeyPluginCmd', function() vim.g.init_key_cmd_ran = true end, { force = true })",
		}, "\n")
	)
	run_child(
		"init-key",
		table.concat({
			("yap.setup({ { dir = %q, name = 'init-key', keys = { { '<F6>', rhs = function()"):format(dir),
			"  vim.g.init_key_rhs = (vim.g.init_key_rhs or 0) + 1",
			"  vim.g.init_key_saw_plugin = vim.g.init_key_plugin",
			"  vim.g.init_key_saw_cmd = vim.fn.exists(':YapInitKeyPluginCmd')",
			"end } } } })",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F6>', true, false, true), 'mx', false)",
		}, "\n"),
		table.concat({
			"assert(vim.g.init_key_plugin == 1, 'plugin count ' .. tostring(vim.g.init_key_plugin))",
			"assert(vim.g.init_key_rhs == 1, 'rhs count ' .. tostring(vim.g.init_key_rhs))",
			"assert(vim.g.init_key_saw_plugin == 1, 'rhs ran before plugin files: ' .. tostring(vim.g.init_key_saw_plugin))",
			"assert(vim.g.init_key_saw_cmd == 2, 'rhs ran before plugin command existed: ' .. tostring(vim.g.init_key_saw_cmd))",
		}, "\n"),
		nil,
		15000
	)
end)

test("startup: colorscheme during init sources plugin files before colors file", function()
	local dir = new_dir("init-colorscheme")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_color_plugin = (vim.g.init_color_plugin or 0) + 1",
			"vim.g.init_color_order = (vim.g.init_color_order or '') .. 'P'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(dir, "colors/initcolor.lua"),
		table.concat({
			"vim.g.init_color_file = (vim.g.init_color_file or 0) + 1",
			"vim.g.init_color_order = (vim.g.init_color_order or '') .. 'C'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(dir, "after/plugin/plugin.lua"),
		table.concat({
			"vim.g.init_color_after = (vim.g.init_color_after or 0) + 1",
			"vim.g.init_color_order = (vim.g.init_color_order or '') .. 'A'",
		}, "\n")
	)
	run_child(
		"init-colorscheme",
		table.concat({
			("yap.setup({ { dir = %q, name = 'init-color', lazy = true, config = function()"):format(dir),
			"  vim.g.init_color_config = (vim.g.init_color_config or 0) + 1",
			"  vim.g.init_color_order = (vim.g.init_color_order or '') .. 'c'",
			"end } })",
			"local ok, err = pcall(vim.cmd, 'colorscheme initcolor')",
			"assert(ok, tostring(err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.init_color_plugin == 1, 'plugin count ' .. tostring(vim.g.init_color_plugin))",
			"assert(vim.g.init_color_file == 1, 'colors file count ' .. tostring(vim.g.init_color_file))",
			"assert(vim.g.init_color_after == 1, 'after count ' .. tostring(vim.g.init_color_after))",
			"assert(vim.g.init_color_config == 1, 'config count ' .. tostring(vim.g.init_color_config))",
			"local order = vim.g.init_color_order or ''",
			"assert(order == 'PCAc', 'order ' .. order)",
		}, "\n")
	)
end)

test("startup: colorscheme during init loads managed opt plugin before colors file", function()
	local repo = new_dir("init-color-managed-src")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(
		vim.fs.joinpath(repo, "plugin/plugin.lua"),
		table.concat({
			"vim.g.managed_init_color_plugin = (vim.g.managed_init_color_plugin or 0) + 1",
			"vim.g.managed_init_color_order = (vim.g.managed_init_color_order or '') .. 'P'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(repo, "colors/managedinitcolor.lua"),
		table.concat({
			"vim.g.managed_init_color_file = (vim.g.managed_init_color_file or 0) + 1",
			"vim.g.managed_init_color_order = (vim.g.managed_init_color_order or '') .. 'C'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(repo, "after/plugin/plugin.lua"),
		table.concat({
			"vim.g.managed_init_color_after = (vim.g.managed_init_color_after or 0) + 1",
			"vim.g.managed_init_color_order = (vim.g.managed_init_color_order or '') .. 'A'",
		}, "\n")
	)
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "initial" }, repo)
	local pack_dir = vim.fs.joinpath(new_dir("pack-init-color-managed"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "managed-color", lazy = true } }, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))

	run_child(
		"init-color-managed",
		table.concat({
			("yap.setup({ { url = 'file://%s', name = 'managed-color', lazy = true, config = function()"):format(repo),
			"  vim.g.managed_init_color_config = (vim.g.managed_init_color_config or 0) + 1",
			"  vim.g.managed_init_color_order = (vim.g.managed_init_color_order or '') .. 'c'",
			("end } }, { pack_dir = %q })"):format(pack_dir),
			"local ok, err = pcall(vim.cmd, 'colorscheme managedinitcolor')",
			"assert(ok, tostring(err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.managed_init_color_plugin == 1, 'plugin count ' .. tostring(vim.g.managed_init_color_plugin))",
			"assert(vim.g.managed_init_color_file == 1, 'colors count ' .. tostring(vim.g.managed_init_color_file))",
			"assert(vim.g.managed_init_color_after == 1, 'after count ' .. tostring(vim.g.managed_init_color_after))",
			"assert(vim.g.managed_init_color_config == 1, 'config count ' .. tostring(vim.g.managed_init_color_config))",
			"local order = vim.g.managed_init_color_order or ''",
			"assert(order == 'PCAc', 'order ' .. order)",
		}, "\n")
	)
end)

test("startup: missing managed plugin recovers after sync and reload", function()
	local repo = make_repo("reload-recover", { { tag = "v1.0.0", value = "one" } })
	local pack_dir = vim.fs.joinpath(new_dir("pack-reload-recover"), "pack", "yap")
	run_child(
		"reload-recover",
		table.concat({
			"vim.g.reload_recover_notes = ''",
			"vim.notify = function(msg) vim.g.reload_recover_notes = vim.g.reload_recover_notes .. tostring(msg) .. '\\n' end",
			("yap.setup({ { url = 'file://%s', name = 'demo', config = function() vim.g.reload_recover_config = (vim.g.reload_recover_config or 0) + 1 end } }, { pack_dir = %q })"):format(
				repo,
				pack_dir
			),
		}, "\n"),
		table.concat({
			"assert(vim.g.reload_recover_config == nil, 'missing plugin config ran')",
			"assert((vim.g.reload_recover_notes or ''):find('not installed'), 'missing warning absent: ' .. tostring(vim.g.reload_recover_notes))",
			"local report = yap.sync()",
			"assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))",
			"yap.reload()",
			"assert(vim.g.demo_plugin == 1, 'plugin count ' .. tostring(vim.g.demo_plugin))",
			"assert(vim.g.reload_recover_config == 1, 'config count ' .. tostring(vim.g.reload_recover_config))",
		}, "\n")
	)
end)

test("startup: reload preserves plugin mapping when yap mapping had desc=nil", function()
	local dir = new_dir("reload-key-desc")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.reload_key_plugin = (vim.g.reload_key_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapReloadKeyLoad', function() vim.g.reload_key_cmd = true end, { force = true })",
			"vim.keymap.set('n', '<F5>', function() vim.g.reload_key_plugin_map = (vim.g.reload_key_plugin_map or 0) + 1 end)",
		}, "\n")
	)
	run_child(
		"reload-key-desc",
		("yap.setup({ { dir = %q, name = 'reload-key-desc', cmd = 'YapReloadKeyLoad', keys = { { '<F5>', rhs = 'ihi' } } } })"):format(
			dir
		),
		table.concat({
			"vim.cmd('YapReloadKeyLoad')",
			"assert(vim.g.reload_key_plugin == 1, 'plugin did not load')",
			("yap.reload({ { dir = %q, name = 'reload-key-desc', cmd = 'YapReloadKeyLoad' } })"):format(dir),
			"local map = vim.fn.maparg('<F5>', 'n', false, true)",
			"assert(map.callback ~= nil, 'reload deleted plugin mapping: ' .. vim.inspect(map))",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F5>', true, false, true), 'mx', false)",
			"assert(vim.g.reload_key_plugin_map == 1, 'plugin mapping did not run')",
		}, "\n")
	)
end)

test("startup: reload does not rerun init or re-emit VeryLazy", function()
	local dir = new_dir("reload-once")
	run_child(
		"reload-once",
		"",
		table.concat({
			"vim.g.reload_init_count = 0",
			"vim.g.reload_vl_count = 0",
			"vim.api.nvim_create_autocmd('User', { pattern = 'VeryLazy', callback = function() vim.g.reload_vl_count = vim.g.reload_vl_count + 1 end })",
			("yap.setup({ { dir = %q, name = 'reload-once', lazy = true, init = function() vim.g.reload_init_count = vim.g.reload_init_count + 1 end } })"):format(
				dir
			),
			"yap.reload()",
			"assert(vim.g.reload_init_count == 1, 'init count ' .. tostring(vim.g.reload_init_count))",
			"assert(vim.g.reload_vl_count == 1, 'VeryLazy count ' .. tostring(vim.g.reload_vl_count))",
		}, "\n")
	)
end)

test("startup: startup reload cancels disabled pending config", function()
	local dir = new_dir("reload-pending-disabled")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.reload_pending_plugin = (vim.g.reload_pending_plugin or 0) + 1\n"
	)
	run_child(
		"reload-pending-disabled",
		table.concat({
			"yap_pending = nil",
			"vim.g.reload_pending_old = 0",
			"vim.g.reload_pending_new = 0",
			("yap.setup({ { dir = %q, name = 'reload-pending', config = function() vim.g.reload_pending_old = vim.g.reload_pending_old + 1 end } })"):format(
				dir
			),
			("yap.reload({ { dir = %q, name = 'reload-pending', cond = false, config = function() vim.g.reload_pending_new = vim.g.reload_pending_new + 1 end } })"):format(
				dir
			),
		}, "\n"),
		table.concat({
			"assert(vim.g.reload_pending_old == 0, 'old pending config ran')",
			"assert(vim.g.reload_pending_new == 0, 'new disabled config ran')",
		}, "\n")
	)
end)

test("startup: local plugin sharing id with managed package skips managed manifest after/plugin", function()
	local repo = new_dir("local-same-id-src")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(
		vim.fs.joinpath(repo, "plugin/plugin.lua"),
		"vim.g.managed_same_plugin = (vim.g.managed_same_plugin or 0) + 1\n"
	)
	write(
		vim.fs.joinpath(repo, "after/plugin/managed.lua"),
		"vim.g.managed_same_after = (vim.g.managed_same_after or 0) + 1\n"
	)
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "initial" }, repo)
	local pack_dir = vim.fs.joinpath(new_dir("pack-local-same-id"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "same-id", lazy = true } }, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))

	local local_dir = new_dir("local-same-id")
	write(
		vim.fs.joinpath(local_dir, "plugin/plugin.lua"),
		"vim.g.local_same_plugin = (vim.g.local_same_plugin or 0) + 1\n"
	)
	write(
		vim.fs.joinpath(local_dir, "after/plugin/local.lua"),
		"vim.g.local_same_after = (vim.g.local_same_after or 0) + 1\n"
	)
	run_child(
		"local-same-id",
		("yap.setup({ { dir = %q, name = 'same-id', event = 'User LocalSameId' } }, { pack_dir = %q })"):format(
			local_dir,
			pack_dir
		),
		table.concat({
			"vim.api.nvim_exec_autocmds('User', { pattern = 'LocalSameId' })",
			"assert(vim.g.local_same_plugin == 1, 'local plugin count ' .. tostring(vim.g.local_same_plugin))",
			"assert(vim.g.local_same_after == 1, 'local after count ' .. tostring(vim.g.local_same_after))",
			"assert(vim.g.managed_same_after == nil, 'managed manifest after file was used')",
		}, "\n")
	)
end)

test("startup: missing local plugin warns, fails and recovers on reload", function()
	local missing_dir = vim.fs.joinpath(new_dir("local-missing"), "gone")
	run_child(
		"local-missing",
		"",
		table.concat({
			"vim.g.local_missing_notes = ''",
			"vim.notify = function(msg) vim.g.local_missing_notes = vim.g.local_missing_notes .. tostring(msg) .. '\\n' end",
			("yap.setup({ { dir = %q, name = 'local-missing', config = function() vim.g.local_missing_config = (vim.g.local_missing_config or 0) + 1 end } })"):format(
				missing_dir
			),
			"assert(vim.g.local_missing_config == nil, 'missing local config ran')",
			"assert((vim.g.local_missing_notes or ''):find('not installed'), 'missing local warning absent: ' .. tostring(vim.g.local_missing_notes))",
			("vim.fn.mkdir(%q .. '/plugin', 'p')"):format(missing_dir),
			("vim.fn.writefile({ 'vim.g.local_missing_plugin = (vim.g.local_missing_plugin or 0) + 1' }, %q .. '/plugin/plugin.lua')"):format(
				missing_dir
			),
			"yap.reload()",
			"assert(vim.g.local_missing_plugin == 1, 'recovered plugin count ' .. tostring(vim.g.local_missing_plugin))",
			"assert(vim.g.local_missing_config == 1, 'recovered config count ' .. tostring(vim.g.local_missing_config))",
		}, "\n")
	)
end)

test("startup: local ft dependency sources before eager dependent", function()
	local dep = new_dir("local-ft-dep-order")
	local parent = new_dir("local-ft-parent-order")
	write(vim.fs.joinpath(dep, "plugin/plugin.lua"), "vim.g.local_ft_order = (vim.g.local_ft_order or '') .. 'D'\n")
	write(vim.fs.joinpath(parent, "plugin/plugin.lua"), "vim.g.local_ft_order = (vim.g.local_ft_order or '') .. 'P'\n")
	run_child(
		"local-ft-dep-order",
		table.concat({
			"vim.cmd('enew | setfiletype yapftdeporder')",
			"yap.setup({",
			("  { dir = %q, name = 'ft-order-parent', dependencies = { 'ft-order-dep' }, config = function() vim.g.local_ft_config = (vim.g.local_ft_config or '') .. 'P' end },"):format(
				parent
			),
			("  { dir = %q, name = 'ft-order-dep', ft = 'yapftdeporder', config = function() vim.g.local_ft_config = (vim.g.local_ft_config or '') .. 'D' end },"):format(
				dep
			),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.local_ft_order == 'DP', 'source order ' .. tostring(vim.g.local_ft_order))",
			"assert(vim.g.local_ft_config == 'DP', 'config order ' .. tostring(vim.g.local_ft_config))",
		}, "\n")
	)
end)

test("startup: ft trigger patterns support comma lists and globs", function()
	local comma = new_dir("ft-pattern-comma")
	local glob = new_dir("ft-pattern-glob")
	local other = new_dir("ft-pattern-other")
	write(vim.fs.joinpath(comma, "plugin/plugin.lua"), "vim.g.ft_comma_loaded = (vim.g.ft_comma_loaded or 0) + 1\n")
	write(vim.fs.joinpath(glob, "plugin/plugin.lua"), "vim.g.ft_glob_loaded = (vim.g.ft_glob_loaded or 0) + 1\n")
	write(vim.fs.joinpath(other, "plugin/plugin.lua"), "vim.g.ft_other_loaded = (vim.g.ft_other_loaded or 0) + 1\n")
	run_child(
		"ft-patterns",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'ft-comma', ft = 'lua,vim' },"):format(comma),
			("  { dir = %q, name = 'ft-glob', ft = 'lua*' },"):format(glob),
			("  { dir = %q, name = 'ft-other', ft = 'python*' },"):format(other),
			"})",
		}, "\n"),
		table.concat({
			"vim.bo.filetype = 'lua'",
			"assert(vim.g.ft_comma_loaded == 1, 'comma ft list did not match: ' .. tostring(vim.g.ft_comma_loaded))",
			"assert(vim.g.ft_glob_loaded == 1, 'glob ft did not match: ' .. tostring(vim.g.ft_glob_loaded))",
			"assert(vim.g.ft_other_loaded == nil, 'unrelated glob matched')",
		}, "\n")
	)
end)

test("startup: event replay attaches data to the triggering event", function()
	local dir = new_dir("event-replay-data")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.replay_data_plugin = (vim.g.replay_data_plugin or 0) + 1",
			"local g = vim.api.nvim_create_augroup('YapReplayDataGroup', { clear = true })",
			"vim.api.nvim_create_autocmd('BufReadPost', { group = g, pattern = '*', callback = function(ev)",
			"  vim.g.replay_data_seen = ev.data",
			"end })",
		}, "\n")
	)
	run_child(
		"event-replay-data",
		("yap.setup({ { dir = %q, name = 'event-replay-data', event = 'BufReadPost' } })"):format(dir),
		table.concat({
			"vim.api.nvim_exec_autocmds('BufReadPost', { pattern = '*', data = { k = 42 }, modeline = false })",
			"assert(vim.g.replay_data_plugin == 1, 'plugin count ' .. tostring(vim.g.replay_data_plugin))",
			"local data = vim.g.replay_data_seen",
			"assert(type(data) == 'table' and data.k == 42, 'triggering event data lost: ' .. vim.inspect(data))",
		}, "\n")
	)
end)

test("startup: local plugin path with glob and source magic characters loads files", function()
	local dir = new_dir("path-$HOME#hash%pct,comma[1]{a}")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.special_plugin = (vim.g.special_plugin or 0) + 1\n")
	write(vim.fs.joinpath(dir, "ftdetect/plugin.lua"), "vim.g.special_ftdetect = (vim.g.special_ftdetect or 0) + 1\n")
	write(vim.fs.joinpath(dir, "after/plugin/plugin.lua"), "vim.g.special_after = (vim.g.special_after or 0) + 1\n")
	run_child(
		"special-path",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'special-path', event = 'User YapSpecialPath', config = function() vim.g.special_config = (vim.g.special_config or 0) + 1 end },"):format(
				dir
			),
			"})",
		}, "\n"),
		table.concat({
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapSpecialPath' })",
			"assert(vim.g.special_plugin == 1, 'plugin count ' .. tostring(vim.g.special_plugin))",
			"assert(vim.g.special_ftdetect == 1, 'ftdetect count ' .. tostring(vim.g.special_ftdetect))",
			"assert(vim.g.special_after == 1, 'after/plugin count ' .. tostring(vim.g.special_after))",
			"assert(vim.g.special_config == 1, 'config count ' .. tostring(vim.g.special_config))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal dir missing from runtimepath')"):format(
				dir
			),
		}, "\n")
	)
end)

test("startup: lazy ft trigger sources ftdetect from a special-character path", function()
	local dir = new_dir("ftdetect-special-$HOME#h%p,comma[1]{a}")
	write(
		vim.fs.joinpath(dir, "ftdetect/plugin.lua"),
		"vim.filetype.add({ extension = { yapftspecial = 'yapftspecial' } })\n"
	)
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.special_ft_plugin = (vim.g.special_ft_plugin or 0) + 1\n")
	write(vim.fs.joinpath(dir, "after/plugin/plugin.lua"), "vim.g.special_ft_after = (vim.g.special_ft_after or 0) + 1\n")
	local target = vim.fs.joinpath(TMP, "ftdetect-special-target.yapftspecial")
	write(target, "x")
	run_child(
		"ftdetect-special",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'ftdetect-special', ft = 'yapftspecial', config = function() vim.g.special_ft_config = (vim.g.special_ft_config or 0) + 1 end },"):format(
				dir
			),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.bo.filetype == 'yapftspecial', 'filetype ' .. tostring(vim.bo.filetype))",
			"assert(vim.g.special_ft_plugin == 1, 'plugin count ' .. tostring(vim.g.special_ft_plugin))",
			"assert(vim.g.special_ft_after == 1, 'after count ' .. tostring(vim.g.special_ft_after))",
			"assert(vim.g.special_ft_config == 1, 'config count ' .. tostring(vim.g.special_ft_config))",
		}, "\n"),
		{ target }
	)
end)

test("startup: deferred local rtp batching escapes comma and env paths", function()
	local special = new_dir("batch-special-$HOME#h%p,comma[1]{a}")
	local plain = new_dir("batch-plain")
	vim.fn.mkdir(vim.fs.joinpath(special, "after"), "p")
	local function rtp_escape(path)
		return (path:gsub("\\", "\\\\"):gsub("([,%[%]{}*?$])", "\\%1"))
	end
	local expected_prefix = table.concat({
		rtp_escape(special),
		rtp_escape(special .. "/after"),
		rtp_escape(plain),
	}, ",")
	run_child(
		"batch-special-rtp",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'batch-special', priority = 100 },"):format(special),
			("  { dir = %q, name = 'batch-plain', priority = 10 },"):format(plain),
			"})",
			"vim.g.rtp_after_setup = vim.o.runtimepath",
		}, "\n"),
		table.concat({
			("local expected = %q"):format(expected_prefix),
			"assert(",
			"  vim.g.rtp_after_setup:sub(1, #expected) == expected,",
			"  'escaped rtp prefix ' .. vim.g.rtp_after_setup",
			")",
			"local paths = vim.api.nvim_list_runtime_paths()",
			("assert(vim.tbl_contains(paths, %q), 'literal special dir missing')"):format(special),
			("assert(vim.tbl_contains(paths, %q), 'literal special after dir missing')"):format(special .. "/after"),
			("assert(vim.tbl_contains(paths, %q), 'literal plain dir missing')"):format(plain),
		}, "\n")
	)
end)

test("startup: colorscheme during init sources plugin files from a comma/source-magic path", function()
	local dir = new_dir("init-color-special-#h%p,comma")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_special_color_plugin = (vim.g.init_special_color_plugin or 0) + 1",
			"vim.g.init_special_color_order = (vim.g.init_special_color_order or '') .. 'P'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(dir, "colors/specialcolor.lua"),
		table.concat({
			"vim.g.init_special_color_file = (vim.g.init_special_color_file or 0) + 1",
			"vim.g.init_special_color_order = (vim.g.init_special_color_order or '') .. 'C'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(dir, "after/plugin/plugin.lua"),
		table.concat({
			"vim.g.init_special_color_after = (vim.g.init_special_color_after or 0) + 1",
			"vim.g.init_special_color_order = (vim.g.init_special_color_order or '') .. 'A'",
		}, "\n")
	)
	run_child(
		"init-color-special",
		table.concat({
			("yap.setup({ { dir = %q, name = 'init-color-special', lazy = true, config = function()"):format(dir),
			"  vim.g.init_special_color_config = (vim.g.init_special_color_config or 0) + 1",
			"  vim.g.init_special_color_order = (vim.g.init_special_color_order or '') .. 'c'",
			"end } })",
			"local ok, err = pcall(vim.cmd, 'colorscheme specialcolor')",
			"assert(ok, tostring(err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.init_special_color_plugin == 1, 'plugin count ' .. tostring(vim.g.init_special_color_plugin))",
			"assert(vim.g.init_special_color_file == 1, 'colors file count ' .. tostring(vim.g.init_special_color_file))",
			"assert(vim.g.init_special_color_after == 1, 'after count ' .. tostring(vim.g.init_special_color_after))",
			"assert(vim.g.init_special_color_config == 1, 'config count ' .. tostring(vim.g.init_special_color_config))",
			"local order = vim.g.init_special_color_order or ''",
			"assert(order == 'PCAc', 'order ' .. order)",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'dir missing after colorscheme restore')"):format(
				dir
			),
		}, "\n")
	)
end)

test("startup: silent suppresses init, config, enabled and cond warnings", function()
	local quiet = new_dir("silent-hooks")
	local loud = new_dir("loud-hooks")
	write(vim.fs.joinpath(quiet, "plugin/plugin.lua"), "vim.g.silent_hooks_plugin = true\n")
	write(vim.fs.joinpath(loud, "plugin/plugin.lua"), "vim.g.loud_hooks_plugin = true\n")
	run_child(
		"silent-hooks",
		table.concat({
			"vim.g.silent_hook_notes = ''",
			"vim.notify = function(msg) vim.g.silent_hook_notes = vim.g.silent_hook_notes .. tostring(msg) .. '\\n' end",
			"yap.setup({",
			("  { dir = %q, name = 'silent-hooks', silent = true, init = function() error('init boom') end, config = function() error('config boom') end },"):format(
				quiet
			),
			("  { dir = %q, name = 'silent-enabled', silent = true, lazy = true, enabled = function() error('enabled boom') end },"):format(
				quiet
			),
			("  { dir = %q, name = 'silent-cond', silent = true, lazy = true, cond = function() error('cond boom') end },"):format(
				quiet
			),
			("  { dir = %q, name = 'loud-enabled', lazy = true, enabled = function() error('enabled boom') end },"):format(
				loud
			),
			("  { dir = %q, name = 'loud-cond', lazy = true, cond = function() error('cond boom') end },"):format(loud),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.silent_hooks_plugin == true, 'silent plugin files did not load')",
			"local notes = vim.g.silent_hook_notes or ''",
			"assert(not notes:find('failed for silent%-hooks'), 'silent plugin warned: ' .. notes)",
			"assert(not notes:find('failed for silent%-enabled'), 'silent enabled warned: ' .. notes)",
			"assert(not notes:find('failed for silent%-cond'), 'silent cond warned: ' .. notes)",
			"assert(notes:find('enabled hook failed for loud%-enabled'), 'loud enabled warning missing: ' .. notes)",
			"assert(notes:find('cond hook failed for loud%-cond'), 'loud cond warning missing: ' .. notes)",
		}, "\n")
	)
end)

test("startup: module=false auto-require reports an explicit error", function()
	local dir = new_dir("auto-require-disabled")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.auto_require_disabled_loaded = (vim.g.auto_require_disabled_loaded or 0) + 1\n"
	)
	write(vim.fs.joinpath(dir, "lua/disabledmod.lua"), "return { value = 'disabled' }\n")
	run_child(
		"auto-require-disabled",
		("yap.setup({ { dir = %q, name = 'auto-require-disabled', lazy = true, module = false } })"):format(dir),
		table.concat({
			"local ok, err = pcall(require, 'disabledmod')",
			"assert(not ok, 'module=false plugin module loaded')",
			"assert(tostring(err):find('module = false', 1, true), 'explicit error missing: ' .. tostring(err))",
			"assert(tostring(err):find('auto-require-disabled', 1, true), 'plugin id missing: ' .. tostring(err))",
			"assert(vim.g.auto_require_disabled_loaded == nil, 'module=false plugin files were sourced')",
		}, "\n")
	)
end)

test("startup: auto-require discovers C modules under lua/", function()
	local so_dir = new_dir("auto-require-so")
	write(
		vim.fs.joinpath(so_dir, "plugin/plugin.lua"),
		"vim.g.auto_require_so_loaded = (vim.g.auto_require_so_loaded or 0) + 1\n"
	)
	write(vim.fs.joinpath(so_dir, "lua/cmodule.so"), "not a real shared object\n")
	local dll_dir = new_dir("auto-require-dll")
	write(
		vim.fs.joinpath(dll_dir, "plugin/plugin.lua"),
		"vim.g.auto_require_dll_loaded = (vim.g.auto_require_dll_loaded or 0) + 1\n"
	)
	write(vim.fs.joinpath(dll_dir, "lua/dllmodule.dll"), "not a real shared object\n")
	run_child(
		"auto-require-c",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'auto-require-so', lazy = true },"):format(so_dir),
			("  { dir = %q, name = 'auto-require-dll', lazy = true },"):format(dll_dir),
			"})",
		}, "\n"),
		table.concat({
			"local ok_so, err_so = pcall(require, 'cmodule')",
			"assert(not ok_so, 'fake C module unexpectedly loaded')",
			"assert(vim.g.auto_require_so_loaded == 1, 'require of .so module did not load plugin: ' .. tostring(err_so))",
			"local ok_dll, err_dll = pcall(require, 'dllmodule')",
			"assert(not ok_dll, 'fake DLL module unexpectedly loaded')",
			"assert(vim.g.auto_require_dll_loaded == 1, 'require of .dll module did not load plugin: ' .. tostring(err_dll))",
		}, "\n")
	)
end)

test("startup: init callback sees event, command, filetype, key and colorscheme triggers", function()
	local event_dir = new_dir("init-cb-event")
	write(
		vim.fs.joinpath(event_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_cb_event_plugin = (vim.g.init_cb_event_plugin or 0) + 1",
			"local g = vim.api.nvim_create_augroup('YapInitCbEventGroup', { clear = true })",
			"vim.api.nvim_create_autocmd('User', { group = g, pattern = 'YapInitCbEvent', callback = function(ev)",
			"  vim.g.init_cb_event_handler = (vim.g.init_cb_event_handler or 0) + 1",
			"  vim.g.init_cb_event_data = ev.data",
			"end })",
		}, "\n")
	)
	local ft_dir = new_dir("init-cb-ft")
	write(
		vim.fs.joinpath(ft_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_cb_ft_plugin = (vim.g.init_cb_ft_plugin or 0) + 1",
			"local g = vim.api.nvim_create_augroup('YapInitCbFtGroup', { clear = true })",
			"vim.api.nvim_create_autocmd('FileType', { group = g, pattern = 'yapinitcbft', callback = function()",
			"  vim.g.init_cb_ft_handler = (vim.g.init_cb_ft_handler or 0) + 1",
			"end })",
		}, "\n")
	)
	local key_dir = new_dir("init-cb-key")
	write(
		vim.fs.joinpath(key_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_cb_key_plugin = (vim.g.init_cb_key_plugin or 0) + 1",
			"vim.api.nvim_create_user_command('YapInitCbKeyPluginCmd', function() end, { force = true })",
		}, "\n")
	)
	local color_dir = new_dir("init-cb-color")
	write(
		vim.fs.joinpath(color_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_cb_color_plugin = (vim.g.init_cb_color_plugin or 0) + 1",
			"vim.g.init_cb_color_order = (vim.g.init_cb_color_order or '') .. 'P'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(color_dir, "colors/initcbcolor.lua"),
		table.concat({
			"vim.g.init_cb_color_file = (vim.g.init_cb_color_file or 0) + 1",
			"vim.g.init_cb_color_order = (vim.g.init_cb_color_order or '') .. 'C'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(color_dir, "after/plugin/plugin.lua"),
		table.concat({
			"vim.g.init_cb_color_after = (vim.g.init_cb_color_after or 0) + 1",
			"vim.g.init_cb_color_order = (vim.g.init_cb_color_order or '') .. 'A'",
		}, "\n")
	)
	write(vim.fs.joinpath(color_dir, "lua/initcbmod.lua"), "return { value = 'ok' }\n")
	run_child(
		"init-cb-triggers",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'init-cb-event', event = 'User YapInitCbEvent', config = function() vim.g.init_cb_event_config = (vim.g.init_cb_event_config or 0) + 1 end, init = function()"):format(
				event_dir
			),
			"    vim.api.nvim_exec_autocmds('User', { pattern = 'YapInitCbEvent', data = { k = 5 } })",
			"  end },",
			("  { dir = %q, name = 'init-cb-ft', ft = 'yapinitcbft', config = function() vim.g.init_cb_ft_config = (vim.g.init_cb_ft_config or 0) + 1 end, init = function()"):format(
				ft_dir
			),
			"    vim.bo.filetype = 'yapinitcbft'",
			"  end },",
			("  { dir = %q, name = 'init-cb-key', keys = { { '<F6>', rhs = function()"):format(key_dir),
			"    vim.g.init_cb_key_rhs = (vim.g.init_cb_key_rhs or 0) + 1",
			"    vim.g.init_cb_key_saw_plugin = vim.g.init_cb_key_plugin",
			"    vim.g.init_cb_key_saw_cmd = vim.fn.exists(':YapInitCbKeyPluginCmd')",
			"  end } }, config = function() vim.g.init_cb_key_config = (vim.g.init_cb_key_config or 0) + 1 end, init = function()",
			"    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F6>', true, false, true), 'mx', false)",
			"  end },",
			("  { dir = %q, name = 'init-cb-color', lazy = false, config = function()"):format(color_dir),
			"    vim.g.init_cb_color_config = (vim.g.init_cb_color_config or 0) + 1",
			"    vim.g.init_cb_color_order = (vim.g.init_cb_color_order or '') .. 'c'",
			"  end, init = function()",
			"    vim.cmd('colorscheme initcbcolor')",
			"    vim.g.init_cb_color_module = require('initcbmod').value",
			"  end },",
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.init_cb_event_plugin == 1, 'event plugin ' .. tostring(vim.g.init_cb_event_plugin))",
			"assert(vim.g.init_cb_event_handler == 1, 'event handler ' .. tostring(vim.g.init_cb_event_handler))",
			"assert(vim.g.init_cb_event_data and vim.g.init_cb_event_data.k == 5, 'event data lost')",
			"assert(vim.g.init_cb_event_config == 1, 'event config ' .. tostring(vim.g.init_cb_event_config))",
			"assert(vim.g.init_cb_ft_plugin == 1, 'ft plugin ' .. tostring(vim.g.init_cb_ft_plugin))",
			"assert(vim.g.init_cb_ft_handler == 1, 'ft handler replayed twice: ' .. tostring(vim.g.init_cb_ft_handler))",
			"assert(vim.g.init_cb_ft_config == 1, 'ft config ' .. tostring(vim.g.init_cb_ft_config))",
			"assert(vim.g.init_cb_key_plugin == 1, 'key plugin ' .. tostring(vim.g.init_cb_key_plugin))",
			"assert(vim.g.init_cb_key_rhs == 1, 'key rhs ' .. tostring(vim.g.init_cb_key_rhs))",
			"assert(vim.g.init_cb_key_saw_plugin == 1, 'key rhs before plugin files')",
			"assert(vim.g.init_cb_key_saw_cmd == 2, 'key rhs before plugin command')",
			"assert(vim.g.init_cb_key_config == 1, 'key config ' .. tostring(vim.g.init_cb_key_config))",
			"assert(vim.g.init_cb_color_plugin == 1, 'color plugin ' .. tostring(vim.g.init_cb_color_plugin))",
			"assert(vim.g.init_cb_color_file == 1, 'color file ' .. tostring(vim.g.init_cb_color_file))",
			"assert(vim.g.init_cb_color_after == 1, 'color after ' .. tostring(vim.g.init_cb_color_after))",
			"assert(vim.g.init_cb_color_config == 1, 'color config ' .. tostring(vim.g.init_cb_color_config))",
			"assert(vim.g.init_cb_color_module == 'ok', 'color module require ' .. tostring(vim.g.init_cb_color_module))",
			"assert(vim.g.init_cb_color_order == 'PCAc', 'color order ' .. tostring(vim.g.init_cb_color_order))",
		}, "\n")
	)
end)

test("startup: init-time colorscheme prefers an active start package and sources it once", function()
	local repo = new_dir("start-color-src")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(vim.fs.joinpath(repo, "plugin/plugin.lua"), "vim.g.start_color_plugin = (vim.g.start_color_plugin or 0) + 1\n")
	write(
		vim.fs.joinpath(repo, "colors/sharedstartcolor.lua"),
		"vim.g.start_color_file = (vim.g.start_color_file or 0) + 1\n"
	)
	write(
		vim.fs.joinpath(repo, "after/plugin/plugin.lua"),
		"vim.g.start_color_after = (vim.g.start_color_after or 0) + 1\n"
	)
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "initial" }, repo)
	local pack_dir = vim.fs.joinpath(new_dir("pack-start-color-active"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	yap.setup({ { url = "file://" .. repo, name = "start-color", lazy = false } }, opts)
	local report = yap.sync()
	assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))

	local lazy = new_dir("aa-lazy-color-dup")
	write(vim.fs.joinpath(lazy, "plugin/plugin.lua"), "vim.g.lazy_dup_loaded = true\n")
	write(vim.fs.joinpath(lazy, "colors/sharedstartcolor.lua"), "vim.g.lazy_dup_color = true\n")
	run_child(
		"start-color-active",
		table.concat({
			("yap.setup({ { url = 'file://%s', name = 'start-color', lazy = false }, { dir = %q, name = 'aa-lazy-color-dup', lazy = true } }, { pack_dir = %q })"):format(
				repo,
				lazy,
				pack_dir
			),
			"local ok, err = pcall(vim.cmd, 'colorscheme sharedstartcolor')",
			"assert(ok, tostring(err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.start_color_plugin == 1, 'start plugin count ' .. tostring(vim.g.start_color_plugin))",
			"assert(vim.g.start_color_file == 1, 'start color count ' .. tostring(vim.g.start_color_file))",
			"assert(vim.g.start_color_after == 1, 'start after count ' .. tostring(vim.g.start_color_after))",
			"assert(vim.g.lazy_dup_loaded == nil, 'lazy duplicate plugin loaded')",
			"assert(vim.g.lazy_dup_color == nil, 'lazy duplicate color won')",
		}, "\n")
	)
end)

test("startup: startup require during init sources plugin/ and runs dependency config first", function()
	local dep = new_dir("init-require-dep")
	write(
		vim.fs.joinpath(dep, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_req_seq = (vim.g.init_req_seq or '') .. 'dp'",
			"vim.g.init_req_dep_plugin = (vim.g.init_req_dep_plugin or 0) + 1",
		}, "\n")
	)
	local root = new_dir("init-require-root")
	write(
		vim.fs.joinpath(root, "plugin/plugin.lua"),
		table.concat({
			"vim.g.init_req_seq = (vim.g.init_req_seq or '') .. 'rp'",
			"vim.g.init_req_root_plugin = (vim.g.init_req_root_plugin or 0) + 1",
		}, "\n")
	)
	write(vim.fs.joinpath(root, "lua/initreqmod.lua"), "return { value = 'root' }\n")
	write(vim.fs.joinpath(root, "lua/initreqother.lua"), "return { value = 'other' }\n")
	run_child(
		"init-require-order",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'init-req-dep', lazy = true, config = function()"):format(dep),
			"    vim.g.init_req_seq = (vim.g.init_req_seq or '') .. 'dc'",
			"    vim.g.init_req_dep_config = (vim.g.init_req_dep_config or 0) + 1",
			"  end },",
			("  { dir = %q, name = 'init-req-root', lazy = true, module = 'initreqmod', dependencies = { 'init-req-dep' }, config = function()"):format(
				root
			),
			"    vim.g.init_req_seq = (vim.g.init_req_seq or '') .. 'rc'",
			"    vim.g.init_req_root_config = (vim.g.init_req_root_config or 0) + 1",
			"  end, init = function()",
			"    vim.g.init_req_mod = require('initreqmod').value",
			"    vim.g.init_req_other = require('initreqother').value",
			"  end },",
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.init_req_mod == 'root', 'module value ' .. tostring(vim.g.init_req_mod))",
			"assert(vim.g.init_req_other == 'other', 'hidden module value ' .. tostring(vim.g.init_req_other))",
			"assert(vim.g.init_req_dep_plugin == 1, 'dep plugin ' .. tostring(vim.g.init_req_dep_plugin))",
			"assert(vim.g.init_req_root_plugin == 1, 'root plugin ' .. tostring(vim.g.init_req_root_plugin))",
			"assert(vim.g.init_req_dep_config == 1, 'dep config ' .. tostring(vim.g.init_req_dep_config))",
			"assert(vim.g.init_req_root_config == 1, 'root config ' .. tostring(vim.g.init_req_root_config))",
			"assert(vim.g.init_req_seq == 'dpdcrprc', 'order ' .. tostring(vim.g.init_req_seq))",
		}, "\n")
	)
end)

test("startup: startup command proxy works with exists guards and :command without bang", function()
	local dir = new_dir("cmd-proxy-guards")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.cb_proxy_plugin = (vim.g.cb_proxy_plugin or 0) + 1",
			"if vim.fn.exists(':YapCbProxyGuard') == 0 then",
			"  vim.api.nvim_create_user_command('YapCbProxyGuard', function(c)",
			"    local calls = vim.g.cb_proxy_calls or {}",
			"    table.insert(calls, c.args)",
			"    vim.g.cb_proxy_calls = calls",
			"  end, { nargs = '*' })",
			"end",
			"if vim.fn.exists(':YapCbProxyPlain') == 0 then",
			"  vim.cmd([[command YapCbProxyPlain let g:cb_proxy_plain = get(g:, 'cb_proxy_plain', 0) + 1]])",
			"end",
		}, "\n")
	)
	run_child(
		"cmd-proxy-guards",
		table.concat({
			("yap.setup({ { dir = %q, name = 'cb-proxy', cmd = { 'YapCbProxyGuard', 'YapCbProxyPlain' }, init = function()"):format(
				dir
			),
			"  vim.cmd('YapCbProxyGuard one')",
			"end } })",
			"vim.cmd('YapCbProxyGuard two')",
			"vim.cmd('YapCbProxyPlain')",
		}, "\n"),
		table.concat({
			"assert(vim.g.cb_proxy_plugin == 1, 'plugin count ' .. tostring(vim.g.cb_proxy_plugin))",
			"local calls = vim.g.cb_proxy_calls or {}",
			"assert(#calls == 2 and calls[1] == 'one' and calls[2] == 'two', 'calls ' .. vim.inspect(calls))",
			"assert(vim.g.cb_proxy_plain == 1, 'plain command count ' .. tostring(vim.g.cb_proxy_plain))",
		}, "\n")
	)
end)

test("startup: deferred command failures warn at VimEnter", function()
	local dir = new_dir("cmd-proxy-fail")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.cb_proxy_fail_plugin = (vim.g.cb_proxy_fail_plugin or 0) + 1\n"
	)
	run_child(
		"cmd-proxy-fail",
		table.concat({
			"_G.__yap_cmdproxy_warnings = {}",
			"vim.notify = function(msg, level) table.insert(_G.__yap_cmdproxy_warnings, { msg = msg, level = level }) end",
			("yap.setup({ { dir = %q, name = 'cb-proxy-fail', cmd = 'YapCbProxyFailMissing' } })"):format(dir),
			"vim.cmd('YapCbProxyFailMissing arg')",
		}, "\n"),
		table.concat({
			"assert(vim.g.cb_proxy_fail_plugin == 1, 'plugin count ' .. tostring(vim.g.cb_proxy_fail_plugin))",
			"local found = false",
			"for _, w in ipairs(_G.__yap_cmdproxy_warnings or {}) do",
			"  if w.msg:find('deferred command failed', 1, true) and w.msg:find('YapCbProxyFailMissing', 1, true) and w.level == vim.log.levels.WARN then",
			"    found = true",
			"  end",
			"end",
			"assert(found, 'missing deferred command warning: ' .. vim.inspect(_G.__yap_cmdproxy_warnings))",
		}, "\n")
	)
end)

test("startup: shared command stub is removed before any route plugin sources files", function()
	local a = new_dir("shared-stub-a")
	write(
		vim.fs.joinpath(a, "plugin/plugin.lua"),
		table.concat({
			"vim.g.shared_stub_existed_at_source = vim.fn.exists(':YapSharedStubCmd')",
			"if vim.fn.exists(':YapSharedStubCmd') == 0 then",
			"  vim.api.nvim_create_user_command('YapSharedStubCmd', function() vim.g.shared_stub_source = 'A' end, {})",
			"end",
		}, "\n")
	)
	local b = new_dir("shared-stub-b")
	write(vim.fs.joinpath(b, "plugin/plugin.lua"), "vim.g.shared_stub_b_loaded = true\n")
	run_child(
		"shared-stub",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'shared-stub-a', cmd = 'YapSharedStubCmd', event = 'User YapSharedStubLoad' },"):format(a),
			("  { dir = %q, name = 'shared-stub-b', cmd = 'YapSharedStubCmd' },"):format(b),
			"})",
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"assert(vim.fn.exists(':YapSharedStubCmd') == 2, 'shared stub not installed')",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapSharedStubLoad' })",
		}, "\n"),
		table.concat({
			"assert(vim.g.shared_stub_existed_at_source == 0, 'stub existed at plugin source')",
			"vim.cmd('YapSharedStubCmd')",
			"assert(vim.g.shared_stub_source == 'A', 'plugin command not defined')",
			"assert(vim.g.shared_stub_b_loaded == nil, 'other route plugin loaded unexpectedly')",
		}, "\n")
	)
end)

test("startup: reload cleans disabled/removed pending loads and allows re-enable", function()
	local a = new_dir("pending-reload-a")
	local b = new_dir("pending-reload-b")
	local function write_plugin(dir, tag)
		write(
			vim.fs.joinpath(dir, "plugin/plugin.lua"),
			table.concat({
				("vim.g.pr_%s_plugin = (vim.g.pr_%s_plugin or 0) + 1"):format(tag, tag),
				("local g = vim.api.nvim_create_augroup('YapPr%sGroup', { clear = true })"):format(tag),
				("vim.api.nvim_create_autocmd('User', { group = g, pattern = 'YapPr%s', callback = function()"):format(
					tag:upper()
				),
				("  vim.g.pr_%s_handler = (vim.g.pr_%s_handler or 0) + 1"):format(tag, tag),
				"end })",
			}, "\n")
		)
	end
	write_plugin(a, "a")
	write_plugin(b, "b")
	run_child(
		"pending-reload",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'pr-a', event = 'User YapPrA', config = function() vim.g.pr_a_old = (vim.g.pr_a_old or 0) + 1 end },"):format(
				a
			),
			("  { dir = %q, name = 'pr-b', event = 'User YapPrB', config = function() vim.g.pr_b_old = (vim.g.pr_b_old or 0) + 1 end },"):format(
				b
			),
			"})",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapPrA' })",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapPrB' })",
			("yap.reload({ { dir = %q, name = 'pr-a', cond = false } })"):format(a),
			("vim.g.pr_a_rtp_after_disable = vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q)"):format(a),
			("vim.g.pr_b_rtp_after_remove = vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q)"):format(b),
			"yap.reload({",
			("  { dir = %q, name = 'pr-a', event = 'User YapPrA', config = function() vim.g.pr_a_new = (vim.g.pr_a_new or 0) + 1 end },"):format(
				a
			),
			("  { dir = %q, name = 'pr-b', event = 'User YapPrB', config = function() vim.g.pr_b_new = (vim.g.pr_b_new or 0) + 1 end },"):format(
				b
			),
			"})",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapPrA' })",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapPrB' })",
			("vim.g.pr_a_rtp_after_reenable = vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q)"):format(a),
		}, "\n"),
		table.concat({
			"assert(vim.g.pr_a_rtp_after_disable == false, 'disabled pending plugin rtp remained')",
			"assert(vim.g.pr_b_rtp_after_remove == false, 'removed pending plugin rtp remained')",
			"assert(vim.g.pr_a_rtp_after_reenable == true, 're-enabled plugin rtp missing')",
			"assert(vim.g.pr_a_old == nil and vim.g.pr_b_old == nil, 'old pending config ran')",
			"assert(vim.g.pr_a_new == 1, 'a config count ' .. tostring(vim.g.pr_a_new))",
			"assert(vim.g.pr_b_new == 1, 'b config count ' .. tostring(vim.g.pr_b_new))",
			"assert(vim.g.pr_a_plugin == 1, 'a plugin count ' .. tostring(vim.g.pr_a_plugin))",
			"assert(vim.g.pr_b_plugin == 1, 'b plugin count ' .. tostring(vim.g.pr_b_plugin))",
			"assert(vim.g.pr_a_handler == 1, 'a handler count ' .. tostring(vim.g.pr_a_handler))",
			"assert(vim.g.pr_b_handler == 1, 'b handler count ' .. tostring(vim.g.pr_b_handler))",
		}, "\n")
	)
end)

test("startup: reload removes normalized static key rhs maps", function()
	local dir = new_dir("key-reload-normalize")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.key_reload_norm_plugin = true\n")
	run_child(
		"key-reload-normalize",
		table.concat({
			("yap.setup({ { dir = %q, name = 'key-norm', event = 'User YapKeyNorm', keys = {"):format(dir),
			"  { '<F5>', rhs = '<Nop>' },",
			"  { '<F6>', rhs = '<C-h>' },",
			"} } })",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapKeyNorm' })",
			"assert(vim.fn.maparg('<F5>', 'n') ~= '', 'nop map missing before reload')",
			"assert(vim.fn.maparg('<F6>', 'n') ~= '', 'ctrl-h map missing before reload')",
			("yap.reload({ { dir = %q, name = 'key-norm' } })"):format(dir),
		}, "\n"),
		table.concat({
			"assert(vim.fn.maparg('<F5>', 'n') == '', 'normalized <Nop> map survived reload')",
			"assert(vim.fn.maparg('<F6>', 'n') == '', 'normalized <C-h> map survived reload')",
		}, "\n")
	)
end)

test("startup: disabled intermediate dependency does not load lazy descendants", function()
	local parent = new_dir("dep-skip-parent")
	local mid = new_dir("dep-skip-mid")
	local desc = new_dir("dep-skip-desc")
	write(vim.fs.joinpath(parent, "plugin/plugin.lua"), "vim.g.dep_skip_parent_plugin = true\n")
	write(vim.fs.joinpath(mid, "plugin/plugin.lua"), "vim.g.dep_skip_mid_plugin = true\n")
	write(vim.fs.joinpath(desc, "plugin/plugin.lua"), "vim.g.dep_skip_desc_plugin = true\n")
	run_child(
		"dep-skip-disabled-mid",
		table.concat({
			"yap.setup({",
			("  { dir = %q, name = 'dep-skip-parent', dependencies = { 'dep-skip-mid' }, config = function() vim.g.dep_skip_parent_config = true end },"):format(
				parent
			),
			("  { dir = %q, name = 'dep-skip-mid', cond = function() return false end, dependencies = { 'dep-skip-desc' } },"):format(
				mid
			),
			("  { dir = %q, name = 'dep-skip-desc', event = 'User YapDepSkipDesc', config = function() vim.g.dep_skip_desc_config = true end },"):format(
				desc
			),
			"})",
		}, "\n"),
		table.concat({
			"assert(vim.g.dep_skip_parent_plugin == true, 'parent plugin missing')",
			"assert(vim.g.dep_skip_parent_config == true, 'parent config missing')",
			"assert(vim.g.dep_skip_mid_plugin == nil, 'disabled intermediate plugin loaded')",
			"assert(vim.g.dep_skip_desc_plugin == nil, 'lazy descendant plugin loaded')",
			"assert(vim.g.dep_skip_desc_config == nil, 'lazy descendant config ran')",
		}, "\n")
	)
end)

test("startup: silent suppresses command dispatch warnings", function()
	local quiet = new_dir("silent-cmd-dispatch")
	local loud = new_dir("loud-cmd-dispatch")
	write(vim.fs.joinpath(quiet, "plugin/plugin.lua"), "vim.g.silent_cmd_plugin = true\n")
	write(vim.fs.joinpath(loud, "plugin/plugin.lua"), "vim.g.loud_cmd_plugin = true\n")
	run_child(
		"silent-cmd-dispatch",
		table.concat({
			"vim.g.cmd_dispatch_notes = ''",
			"vim.notify = function(msg) vim.g.cmd_dispatch_notes = vim.g.cmd_dispatch_notes .. tostring(msg) .. '\\n' end",
			"yap.setup({",
			("  { dir = %q, name = 'silent-cmd', cmd = 'YapSilentMissing', silent = true },"):format(quiet),
			("  { dir = %q, name = 'loud-cmd', cmd = 'YapLoudMissing' },"):format(loud),
			"})",
		}, "\n"),
		table.concat({
			"vim.api.nvim_exec_autocmds('CmdlineEnter', {})",
			"vim.cmd('YapSilentMissing')",
			"vim.cmd('YapLoudMissing')",
			"assert(vim.g.silent_cmd_plugin == true and vim.g.loud_cmd_plugin == true, 'plugins not loaded')",
			"local notes = vim.g.cmd_dispatch_notes or ''",
			"assert(not notes:find('YapSilentMissing', 1, true), 'silent command warned: ' .. notes)",
			"assert(notes:find('YapLoudMissing', 1, true), 'loud command warning missing: ' .. notes)",
		}, "\n")
	)
end)

test("startup: duplicate key bindings within one plugin are last-win", function()
	local dir = new_dir("key-dup-last-win")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.key_dup_plugin = (vim.g.key_dup_plugin or 0) + 1\n")
	run_child(
		"key-dup-last-win",
		table.concat({
			"vim.g.key_dup_notes = ''",
			"vim.notify = function(msg) vim.g.key_dup_notes = vim.g.key_dup_notes .. tostring(msg) .. '\\n' end",
			("yap.setup({ { dir = %q, name = 'key-dup', keys = {"):format(dir),
			"  { '<F5>', rhs = function() vim.g.key_dup_first = (vim.g.key_dup_first or 0) + 1 end, desc = 'first' },",
			"  { '<F5>', rhs = function() vim.g.key_dup_second = (vim.g.key_dup_second or 0) + 1 end, desc = 'second' },",
			"} } })",
		}, "\n"),
		table.concat({
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F5>', true, false, true), 'mx', false)",
			"assert(vim.g.key_dup_plugin == 1, 'plugin count ' .. tostring(vim.g.key_dup_plugin))",
			"assert(vim.g.key_dup_first == nil, 'first duplicate rhs ran')",
			"assert(vim.g.key_dup_second == 1, 'last duplicate rhs count ' .. tostring(vim.g.key_dup_second))",
			"assert(not (vim.g.key_dup_notes or ''):find('shared by multiple plugins', 1, true), 'unexpected warning')",
		}, "\n")
	)
end)

test("startup: eager local plugin with special path sources explicitly during init", function()
	local dir = new_dir("eager-special-$HOME#h%p,comma[1]{a}")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		"vim.g.eager_special_plugin = (vim.g.eager_special_plugin or 0) + 1\n"
	)
	write(
		vim.fs.joinpath(dir, "after/plugin/plugin.lua"),
		"vim.g.eager_special_after = (vim.g.eager_special_after or 0) + 1\n"
	)
	run_child(
		"eager-special-path",
		("yap.setup({ { dir = %q, name = 'eager-special', init = function() vim.g.eager_special_init = true end, config = function() vim.g.eager_special_config = (vim.g.eager_special_config or 0) + 1 end } })"):format(
			dir
		),
		table.concat({
			"assert(vim.g.eager_special_init == true, 'init did not run')",
			"assert(vim.g.eager_special_plugin == 1, 'plugin count ' .. tostring(vim.g.eager_special_plugin))",
			"assert(vim.g.eager_special_after == 1, 'after count ' .. tostring(vim.g.eager_special_after))",
			"assert(vim.g.eager_special_config == 1, 'config count ' .. tostring(vim.g.eager_special_config))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal dir missing from runtimepath')"):format(
				dir
			),
		}, "\n")
	)
end)

test("startup: eager managed package under special-character pack_dir sources once", function()
	local base = new_dir("eager-managed-special")
	local pack_dir = vim.fs.joinpath(base, "we,ird$HOME#%[]{}*?`tick", "pack", "yap")
	local pkg = vim.fs.joinpath(pack_dir, "start/demo")
	write(
		vim.fs.joinpath(pkg, "plugin/plugin.lua"),
		table.concat({
			"vim.g.ems_plugin = (vim.g.ems_plugin or 0) + 1",
			"local ok, mod = pcall(require, 'emsmod')",
			"vim.g.ems_req = ok and mod.v or tostring(mod)",
			"vim.g.ems_order = (vim.g.ems_order or '') .. 'P'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(pkg, "ftdetect/plugin.lua"),
		table.concat({
			"vim.g.ems_ftdetect = (vim.g.ems_ftdetect or 0) + 1",
			"vim.g.ems_order = (vim.g.ems_order or '') .. 'F'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(pkg, "after/plugin/plugin.lua"),
		table.concat({
			"vim.g.ems_after = (vim.g.ems_after or 0) + 1",
			"vim.g.ems_order = (vim.g.ems_order or '') .. 'A'",
		}, "\n")
	)
	write(vim.fs.joinpath(pkg, "lua/emsmod.lua"), "return { v = 'ok' }\n")
	-- No-config eager package under the same special pack_dir exercises the native fast-path guard too.
	local nocfg = vim.fs.joinpath(pack_dir, "start/nocfg")
	write(vim.fs.joinpath(nocfg, "plugin/plugin.lua"), "vim.g.ems_nocfg_plugin = (vim.g.ems_nocfg_plugin or 0) + 1\n")
	write(
		vim.fs.joinpath(nocfg, "ftdetect/plugin.lua"),
		"vim.g.ems_nocfg_ftdetect = (vim.g.ems_nocfg_ftdetect or 0) + 1\n"
	)
	write(vim.fs.joinpath(nocfg, "after/plugin/plugin.lua"), "vim.g.ems_nocfg_after = (vim.g.ems_nocfg_after or 0) + 1\n")
	run_child(
		"eager-managed-special",
		table.concat({
			"yap.setup({",
			"  { url = 'https://example.invalid/demo', name = 'demo', lazy = false, config = function()",
			"    vim.g.ems_config = (vim.g.ems_config or 0) + 1",
			"    vim.g.ems_config_saw = vim.g.ems_plugin .. ':' .. vim.g.ems_after",
			"    vim.g.ems_order = (vim.g.ems_order or '') .. 'c'",
			"  end },",
			"  { url = 'https://example.invalid/nocfg', name = 'nocfg', lazy = false },",
			("}, { pack_dir = %q })"):format(pack_dir),
		}, "\n"),
		table.concat({
			"assert(vim.g.ems_plugin == 1, 'plugin count ' .. tostring(vim.g.ems_plugin))",
			"assert(vim.g.ems_ftdetect == 1, 'ftdetect count ' .. tostring(vim.g.ems_ftdetect))",
			"assert(vim.g.ems_after == 1, 'after count ' .. tostring(vim.g.ems_after))",
			"assert(vim.g.ems_config == 1, 'config count ' .. tostring(vim.g.ems_config))",
			"assert(vim.g.ems_req == 'ok', 'plugin module require ' .. tostring(vim.g.ems_req))",
			"assert(vim.g.ems_config_saw == '1:1', 'config saw ' .. tostring(vim.g.ems_config_saw))",
			"assert(vim.g.ems_order == 'PFAc', 'order ' .. tostring(vim.g.ems_order))",
			"assert(vim.g.ems_nocfg_plugin == 1, 'nocfg plugin count ' .. tostring(vim.g.ems_nocfg_plugin))",
			"assert(vim.g.ems_nocfg_ftdetect == 1, 'nocfg ftdetect count ' .. tostring(vim.g.ems_nocfg_ftdetect))",
			"assert(vim.g.ems_nocfg_after == 1, 'nocfg after count ' .. tostring(vim.g.ems_nocfg_after))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal demo dir missing from runtimepath')"):format(
				pkg
			),
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal nocfg dir missing from runtimepath')"):format(
				nocfg
			),
		}, "\n")
	)
end)

test("startup: comma pack_dir managed packages source each file once", function()
	local base = new_dir("comma-pack-managed")
	local pack_dir = vim.fs.joinpath(base, "comma,root", "pack", "yap")
	local eager = vim.fs.joinpath(pack_dir, "start/eager")
	write(
		vim.fs.joinpath(eager, "plugin/plugin.lua"),
		table.concat({
			"vim.g.cpm_eager_plugin = (vim.g.cpm_eager_plugin or 0) + 1",
			"local ok, mod = pcall(require, 'cpmeager')",
			"vim.g.cpm_eager_req = ok and mod.v or tostring(mod)",
		}, "\n")
	)
	write(
		vim.fs.joinpath(eager, "ftdetect/plugin.lua"),
		"vim.g.cpm_eager_ftdetect = (vim.g.cpm_eager_ftdetect or 0) + 1\n"
	)
	write(vim.fs.joinpath(eager, "after/plugin/plugin.lua"), "vim.g.cpm_eager_after = (vim.g.cpm_eager_after or 0) + 1\n")
	write(vim.fs.joinpath(eager, "lua/cpmeager.lua"), "return { v = 'ok' }\n")
	local lazy = vim.fs.joinpath(pack_dir, "opt/lazy")
	write(
		vim.fs.joinpath(lazy, "plugin/plugin.lua"),
		table.concat({
			"vim.g.cpm_lazy_plugin = (vim.g.cpm_lazy_plugin or 0) + 1",
			"local ok, mod = pcall(require, 'cpmlazy')",
			"vim.g.cpm_lazy_req = ok and mod.v or tostring(mod)",
		}, "\n")
	)
	write(vim.fs.joinpath(lazy, "ftdetect/plugin.lua"), "vim.g.cpm_lazy_ftdetect = (vim.g.cpm_lazy_ftdetect or 0) + 1\n")
	write(vim.fs.joinpath(lazy, "after/plugin/plugin.lua"), "vim.g.cpm_lazy_after = (vim.g.cpm_lazy_after or 0) + 1\n")
	write(vim.fs.joinpath(lazy, "lua/cpmlazy.lua"), "return { v = 'ok' }\n")
	run_child(
		"comma-pack-managed",
		table.concat({
			"yap.setup({",
			"  { url = 'https://example.invalid/eager', name = 'eager', lazy = false, config = function()",
			"    vim.g.cpm_eager_config = (vim.g.cpm_eager_config or 0) + 1",
			"  end },",
			"  { url = 'https://example.invalid/lazy', name = 'lazy', event = 'User YapCPMLazy', config = function()",
			"    vim.g.cpm_lazy_config = (vim.g.cpm_lazy_config or 0) + 1",
			"  end },",
			("}, { pack_dir = %q })"):format(pack_dir),
		}, "\n"),
		table.concat({
			"assert(vim.g.cpm_eager_plugin == 1, 'eager plugin count ' .. tostring(vim.g.cpm_eager_plugin))",
			"assert(vim.g.cpm_eager_ftdetect == 1, 'eager ftdetect count ' .. tostring(vim.g.cpm_eager_ftdetect))",
			"assert(vim.g.cpm_eager_after == 1, 'eager after count ' .. tostring(vim.g.cpm_eager_after))",
			"assert(vim.g.cpm_eager_config == 1, 'eager config count ' .. tostring(vim.g.cpm_eager_config))",
			"assert(vim.g.cpm_eager_req == 'ok', 'eager module require ' .. tostring(vim.g.cpm_eager_req))",
			"vim.api.nvim_exec_autocmds('User', { pattern = 'YapCPMLazy' })",
			"assert(vim.g.cpm_lazy_plugin == 1, 'lazy plugin count ' .. tostring(vim.g.cpm_lazy_plugin))",
			"assert(vim.g.cpm_lazy_ftdetect == 1, 'lazy ftdetect count ' .. tostring(vim.g.cpm_lazy_ftdetect))",
			"assert(vim.g.cpm_lazy_after == 1, 'lazy after count ' .. tostring(vim.g.cpm_lazy_after))",
			"assert(vim.g.cpm_lazy_config == 1, 'lazy config count ' .. tostring(vim.g.cpm_lazy_config))",
			"assert(vim.g.cpm_lazy_req == 'ok', 'lazy module require ' .. tostring(vim.g.cpm_lazy_req))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal eager dir missing from runtimepath')"):format(
				eager
			),
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal lazy dir missing from runtimepath')"):format(
				lazy
			),
		}, "\n")
	)
end)

test("startup: init require handles special-character local and managed packages once", function()
	local local_dir = new_dir("init-req-local-$HOME#h%p,comma[1]{a}*?`tick")
	write(
		vim.fs.joinpath(local_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.irl_plugin = (vim.g.irl_plugin or 0) + 1",
			"local ok, mod = pcall(require, 'irlmod')",
			"vim.g.irl_req = ok and mod.v or tostring(mod)",
		}, "\n")
	)
	write(vim.fs.joinpath(local_dir, "ftdetect/plugin.lua"), "vim.g.irl_ftdetect = (vim.g.irl_ftdetect or 0) + 1\n")
	write(vim.fs.joinpath(local_dir, "after/plugin/plugin.lua"), "vim.g.irl_after = (vim.g.irl_after or 0) + 1\n")
	write(vim.fs.joinpath(local_dir, "lua/irlmod.lua"), "return { v = 'local' }\n")

	local base = new_dir("init-req-managed-special")
	local pack_dir = vim.fs.joinpath(base, "we,ird$HOME#%[]{}*?`tick", "pack", "yap")
	local opt_dir = vim.fs.joinpath(pack_dir, "opt/managed-opt")
	write(
		vim.fs.joinpath(opt_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.irm_opt_plugin = (vim.g.irm_opt_plugin or 0) + 1",
			"local ok, mod = pcall(require, 'irmopt')",
			"vim.g.irm_opt_req = ok and mod.v or tostring(mod)",
		}, "\n")
	)
	write(vim.fs.joinpath(opt_dir, "ftdetect/plugin.lua"), "vim.g.irm_opt_ftdetect = (vim.g.irm_opt_ftdetect or 0) + 1\n")
	write(vim.fs.joinpath(opt_dir, "after/plugin/plugin.lua"), "vim.g.irm_opt_after = (vim.g.irm_opt_after or 0) + 1\n")
	write(vim.fs.joinpath(opt_dir, "lua/irmopt.lua"), "return { v = 'opt' }\n")
	local start_dir = vim.fs.joinpath(pack_dir, "start/managed-start")
	write(
		vim.fs.joinpath(start_dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.irm_start_plugin = (vim.g.irm_start_plugin or 0) + 1",
			"local ok, mod = pcall(require, 'irmstart')",
			"vim.g.irm_start_req = ok and mod.v or tostring(mod)",
		}, "\n")
	)
	write(
		vim.fs.joinpath(start_dir, "ftdetect/plugin.lua"),
		"vim.g.irm_start_ftdetect = (vim.g.irm_start_ftdetect or 0) + 1\n"
	)
	write(
		vim.fs.joinpath(start_dir, "after/plugin/plugin.lua"),
		"vim.g.irm_start_after = (vim.g.irm_start_after or 0) + 1\n"
	)
	write(vim.fs.joinpath(start_dir, "lua/irmstart.lua"), "return { v = 'start' }\n")

	run_child(
		"init-require-special",
		table.concat({
			"yap.setup({",
			"  { dir = " .. string.format("%q", local_dir) .. ", name = 'local-req', lazy = true, module = 'irlmod',",
			"    init = function() vim.g.irl_initmod = require('irlmod').v end,",
			"    config = function() vim.g.irl_config = (vim.g.irl_config or 0) + 1 end },",
			"  { url = 'https://example.invalid/managed-opt', name = 'managed-opt', lazy = true, module = 'irmopt',",
			"    init = function() vim.g.irm_opt_initmod = require('irmopt').v end,",
			"    config = function() vim.g.irm_opt_config = (vim.g.irm_opt_config or 0) + 1 end },",
			"  { url = 'https://example.invalid/managed-start', name = 'managed-start', lazy = false, module = 'irmstart',",
			"    init = function() vim.g.irm_start_initmod = require('irmstart').v end,",
			"    config = function() vim.g.irm_start_config = (vim.g.irm_start_config or 0) + 1 end },",
			("}, { pack_dir = %q })"):format(pack_dir),
		}, "\n"),
		table.concat({
			"assert(vim.g.irl_initmod == 'local', 'local init module ' .. tostring(vim.g.irl_initmod))",
			"assert(vim.g.irl_plugin == 1, 'local plugin count ' .. tostring(vim.g.irl_plugin))",
			"assert(vim.g.irl_ftdetect == 1, 'local ftdetect count ' .. tostring(vim.g.irl_ftdetect))",
			"assert(vim.g.irl_after == 1, 'local after count ' .. tostring(vim.g.irl_after))",
			"assert(vim.g.irl_req == 'local', 'local plugin require ' .. tostring(vim.g.irl_req))",
			"assert(vim.g.irl_config == 1, 'local config count ' .. tostring(vim.g.irl_config))",
			"assert(vim.g.irm_opt_initmod == 'opt', 'opt init module ' .. tostring(vim.g.irm_opt_initmod))",
			"assert(vim.g.irm_opt_plugin == 1, 'opt plugin count ' .. tostring(vim.g.irm_opt_plugin))",
			"assert(vim.g.irm_opt_ftdetect == 1, 'opt ftdetect count ' .. tostring(vim.g.irm_opt_ftdetect))",
			"assert(vim.g.irm_opt_after == 1, 'opt after count ' .. tostring(vim.g.irm_opt_after))",
			"assert(vim.g.irm_opt_req == 'opt', 'opt plugin require ' .. tostring(vim.g.irm_opt_req))",
			"assert(vim.g.irm_opt_config == 1, 'opt config count ' .. tostring(vim.g.irm_opt_config))",
			"assert(vim.g.irm_start_initmod == 'start', 'start init module ' .. tostring(vim.g.irm_start_initmod))",
			"assert(vim.g.irm_start_plugin == 1, 'start plugin count ' .. tostring(vim.g.irm_start_plugin))",
			"assert(vim.g.irm_start_ftdetect == 1, 'start ftdetect count ' .. tostring(vim.g.irm_start_ftdetect))",
			"assert(vim.g.irm_start_after == 1, 'start after count ' .. tostring(vim.g.irm_start_after))",
			"assert(vim.g.irm_start_req == 'start', 'start plugin require ' .. tostring(vim.g.irm_start_req))",
			"assert(vim.g.irm_start_config == 1, 'start config count ' .. tostring(vim.g.irm_start_config))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal local dir missing from runtimepath')"):format(
				local_dir
			),
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal opt dir missing from runtimepath')"):format(
				opt_dir
			),
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal start dir missing from runtimepath')"):format(
				start_dir
			),
		}, "\n")
	)
end)

test("startup: init colorscheme for special-character managed and local plugins", function()
	local base = new_dir("init-color-managed-special")
	local pack_dir = vim.fs.joinpath(base, "we,ird,pack", "pack", "yap")
	local managed = vim.fs.joinpath(pack_dir, "opt/demo")
	write(
		vim.fs.joinpath(managed, "plugin/plugin.lua"),
		table.concat({
			"vim.g.cms_plugin = (vim.g.cms_plugin or 0) + 1",
			"vim.g.cms_order = (vim.g.cms_order or '') .. 'P'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(managed, "colors/cmcolor.lua"),
		table.concat({
			"vim.g.cms_color = (vim.g.cms_color or 0) + 1",
			"vim.g.cms_order = (vim.g.cms_order or '') .. 'C'",
		}, "\n")
	)
	write(
		vim.fs.joinpath(managed, "after/plugin/plugin.lua"),
		table.concat({
			"vim.g.cms_after = (vim.g.cms_after or 0) + 1",
			"vim.g.cms_order = (vim.g.cms_order or '') .. 'A'",
		}, "\n")
	)
	run_child(
		"init-color-managed-special",
		table.concat({
			"yap.setup({ { url = 'https://example.invalid/demo', name = 'demo', lazy = true, config = function()",
			"  vim.g.cms_config = (vim.g.cms_config or 0) + 1",
			"  vim.g.cms_order = (vim.g.cms_order or '') .. 'c'",
			"end } }, { pack_dir = " .. string.format("%q", pack_dir) .. " })",
			"local ok, err = pcall(vim.cmd, 'colorscheme cmcolor')",
			"assert(ok, tostring(err))",
		}, "\n"),
		table.concat({
			"assert(vim.g.cms_plugin == 1, 'plugin count ' .. tostring(vim.g.cms_plugin))",
			"assert(vim.g.cms_color == 1, 'color count ' .. tostring(vim.g.cms_color))",
			"assert(vim.g.cms_after == 1, 'after count ' .. tostring(vim.g.cms_after))",
			"assert(vim.g.cms_config == 1, 'config count ' .. tostring(vim.g.cms_config))",
			"assert(vim.g.cms_order == 'PCAc', 'order ' .. tostring(vim.g.cms_order))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal managed dir missing from runtimepath')"):format(
				managed
			),
		}, "\n")
	)

	-- A colorscheme whose native lookup fails for bracket/brace paths must still source plugin/ once and configure.
	local local_dir = new_dir("init-color-local-[1]{a},comma")
	write(vim.fs.joinpath(local_dir, "plugin/plugin.lua"), "vim.g.clf_plugin = (vim.g.clf_plugin or 0) + 1\n")
	write(vim.fs.joinpath(local_dir, "colors/clfailcolor.lua"), "vim.g.clf_color = (vim.g.clf_color or 0) + 1\n")
	write(vim.fs.joinpath(local_dir, "after/plugin/plugin.lua"), "vim.g.clf_after = (vim.g.clf_after or 0) + 1\n")
	run_child(
		"init-color-local-failing-special",
		table.concat({
			"yap.setup({ { dir = " .. string.format("%q", local_dir) .. ", name = 'clf', lazy = true, config = function()",
			"  vim.g.clf_config = (vim.g.clf_config or 0) + 1",
			"end } })",
			"local ok, err = pcall(vim.cmd, 'colorscheme clfailcolor')",
			"vim.g.clf_color_ok = ok and 1 or 0",
			"vim.g.clf_color_err = tostring(err)",
		}, "\n"),
		table.concat({
			"assert(vim.g.clf_plugin == 1, 'plugin count ' .. tostring(vim.g.clf_plugin))",
			"assert(vim.g.clf_after == 1, 'after count ' .. tostring(vim.g.clf_after))",
			"assert(vim.g.clf_config == 1, 'config count ' .. tostring(vim.g.clf_config))",
			"assert((vim.g.clf_color or 0) <= 1, 'color count ' .. tostring(vim.g.clf_color))",
			"assert(vim.g.clf_color_ok == 1 or tostring(vim.g.clf_color_err):find('E185', 1, true), 'unexpected colorscheme error: ' .. tostring(vim.g.clf_color_err))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal local dir missing from runtimepath')"):format(
				local_dir
			),
		}, "\n")
	)
end)

test("startup: eager local special path plugin requires its module and sources once", function()
	local dir = new_dir("eager-local-special-[1]{a},comma`tick")
	write(
		vim.fs.joinpath(dir, "plugin/plugin.lua"),
		table.concat({
			"vim.g.els_plugin = (vim.g.els_plugin or 0) + 1",
			"local ok, mod = pcall(require, 'elsmod')",
			"vim.g.els_req = ok and mod.v or tostring(mod)",
		}, "\n")
	)
	write(vim.fs.joinpath(dir, "ftdetect/plugin.lua"), "vim.g.els_ftdetect = (vim.g.els_ftdetect or 0) + 1\n")
	write(vim.fs.joinpath(dir, "after/plugin/plugin.lua"), "vim.g.els_after = (vim.g.els_after or 0) + 1\n")
	write(vim.fs.joinpath(dir, "lua/elsmod.lua"), "return { v = 'ok' }\n")
	run_child(
		"eager-local-special",
		("yap.setup({ { dir = %q, name = 'els', lazy = false, config = function() vim.g.els_config = (vim.g.els_config or 0) + 1; vim.g.els_saw = vim.g.els_plugin .. ':' .. vim.g.els_after end } })"):format(
			dir
		),
		table.concat({
			"assert(vim.g.els_plugin == 1, 'plugin count ' .. tostring(vim.g.els_plugin))",
			"assert(vim.g.els_ftdetect == 1, 'ftdetect count ' .. tostring(vim.g.els_ftdetect))",
			"assert(vim.g.els_after == 1, 'after count ' .. tostring(vim.g.els_after))",
			"assert(vim.g.els_config == 1, 'config count ' .. tostring(vim.g.els_config))",
			"assert(vim.g.els_req == 'ok', 'plugin require ' .. tostring(vim.g.els_req))",
			"assert(vim.g.els_saw == '1:1', 'config saw ' .. tostring(vim.g.els_saw))",
			("assert(vim.tbl_contains(vim.api.nvim_list_runtime_paths(), %q), 'literal dir missing from runtimepath')"):format(
				dir
			),
		}, "\n")
	)
end)

test("mainmod: get_main drains scandir handle on early match and detects C modules", function()
	local mainmod = require("yap.internal.mainmod")
	local dir = new_dir("mainmod-drain")
	write(vim.fs.joinpath(dir, "lua/alpha.lua"), "return {}\n")
	write(vim.fs.joinpath(dir, "lua/zeta.lua"), "return {}\n")
	write(vim.fs.joinpath(dir, "lua/cmain.so"), "x")
	write(vim.fs.joinpath(dir, "lua/dmain.dll"), "x")
	local uv = vim.uv
	local original = uv.fs_scandir_next
	local saw_nil = false
	uv.fs_scandir_next = function(handle)
		local name, t = original(handle)
		if name == nil then
			saw_nil = true
		end
		return name, t
	end
	local ok, res = pcall(mainmod.get_main, dir, "alpha")
	uv.fs_scandir_next = original
	assert(ok, tostring(res))
	assert(res == "alpha", "main result " .. tostring(res))
	assert(saw_nil, "scandir handle was not drained after early match")
	assert(mainmod.get_main(dir, "cmain") == "cmain", "C .so module not detected")
	assert(mainmod.get_main(dir, "dmain") == "dmain", "C .dll module not detected")

	-- A hidden file named ".lua" yields an empty topname; it must not be treated as a module or hide a real one.
	local empty_name = new_dir("mainmod-empty-name")
	write(vim.fs.joinpath(empty_name, "lua/.lua"), "return {}\n")
	write(vim.fs.joinpath(empty_name, "lua/foo.lua"), "return {}\n")
	assert(mainmod.get_main(empty_name, "demo") == "foo", "empty topname hid the only real module")
	local only_empty = new_dir("mainmod-only-empty")
	write(vim.fs.joinpath(only_empty, "lua/.lua"), "return {}\n")
	assert(mainmod.get_main(only_empty, "123") == nil, "empty topname returned as module name")
end)

test("compile: optional=false does not warn or consume the optional dedup slot", function()
	local spec_lib = require("yap.spec")
	local only_false = spec_lib.compile({ { "author/only-false", name = "only-false", optional = false } })
	assert(#only_false.diagnostics == 0, "optional=false warned: " .. vim.inspect(only_false.diagnostics))

	local compiled = spec_lib.compile({
		{ "author/opt-false", name = "opt-false", optional = false },
		{ "author/opt-true", name = "opt-true", optional = true },
		{ "author/opt-true2", name = "opt-true2", optional = true },
	})
	local warnings = {}
	for _, d in ipairs(compiled.diagnostics) do
		if d.id == "yap-020" and d.detail and d.detail:find("'optional'", 1, true) then
			warnings[#warnings + 1] = d
		end
	end
	assert(#warnings == 1, "expected exactly one optional warning: " .. vim.inspect(compiled.diagnostics))
	assert(warnings[1].detail:find("author/opt-true", 1, true), warnings[1].detail)
end)

test("compile: duplicate trigger declarations register each plugin once", function()
	local compiled = yap.compile({
		{
			"author/dup-routes",
			name = "dup-routes",
			event = { "User YapDupEvent", "User YapDupEvent" },
			ft = { "lua", "lua" },
			cmd = { "YapDupCmd", "YapDupCmd" },
			module = { "yapdupmod", "yapdupmod" },
		},
	})
	assert(vim.deep_equal(compiled.routes.cmds.YapDupCmd, { "dup-routes" }), vim.inspect(compiled.routes.cmds))
	assert(vim.deep_equal(compiled.routes.fts.lua, { "dup-routes" }), vim.inspect(compiled.routes.fts))
	assert(vim.deep_equal(compiled.routes.modules.yapdupmod, { "dup-routes" }), vim.inspect(compiled.routes.modules))
	local variants = compiled.routes.events.User or {}
	assert(#variants == 1 and vim.deep_equal(variants[1].ids, { "dup-routes" }), vim.inspect(variants))
end)

test("compile: unsupported-only specs with dependencies drop cleanly without dangling deps", function()
	local spec_lib = require("yap.spec")
	local compiled = spec_lib.compile({
		{ import = "my.plugins", dependencies = { "author/dep" } },
		{ specs = { { "author/x" } }, name = "ghost", dependencies = { { "author/dep2" } } },
		{ "author/keep", name = "keep" },
	})
	assert(vim.tbl_count(compiled.registry) == 1 and compiled.registry.keep, vim.inspect(compiled.registry))
	assert(
		compiled.registry.dep == nil and compiled.registry["dep2"] == nil and compiled.registry.ghost == nil,
		"dropped spec left dependency or ghost ids: " .. vim.inspect(vim.tbl_keys(compiled.registry))
	)
	local count = 0
	for _, d in ipairs(compiled.diagnostics) do
		if d.id == "yap-020" then
			count = count + 1
		end
	end
	assert(count == 2, "expected two yap-020 diagnostics: " .. vim.inspect(compiled.diagnostics))

	-- A source-less import/specs entry used as an inline dependency is skipped the same way.
	local nested = spec_lib.compile({
		{
			"author/parent",
			name = "parent",
			dependencies = { { import = "my.plugins" }, "author/real" },
		},
		{ "author/real", name = "real" },
	})
	assert(nested.registry.parent and nested.registry.real, vim.inspect(nested.registry))
	assert(vim.deep_equal(nested.registry.parent.after, { "real" }), vim.inspect(nested.registry.parent.after))
	assert(vim.tbl_count(nested.registry) == 2, "unsupported dependency registered a plugin")
	assert(#nested.diagnostics == 1 and nested.diagnostics[1].id == "yap-020", vim.inspect(nested.diagnostics))
end)

test("compile: local paths preserve literal env/glob characters and reject NUL before expansion", function()
	local spec_lib = require("yap.spec")
	local weird = "$HOME/$YAP_TEST_VAR#h%p[1]{a}*?x"
	local compiled = spec_lib.compile({
		{ src = "./" .. weird, name = "dot-rel" },
		{ src = "../" .. weird, name = "dotdot-rel" },
		{ dir = "./" .. weird, name = "dot-dir" },
		{ "author/devliteral", name = "devliteral", dev = "./" .. weird },
		{ "author/devpathliteral", name = "devpathliteral", dev_path = "../" .. weird },
	})
	for _, name in ipairs({ "dot-rel", "dotdot-rel", "dot-dir", "devliteral", "devpathliteral" }) do
		local entry = compiled.registry[name]
		assert(entry and entry.local_plugin == true, name .. " was not local: " .. vim.inspect(entry))
		assert(entry.dir:sub(-#weird) == weird, name .. " path expanded magic chars: " .. tostring(entry.dir))
		assert(not entry.dir:find("expanded", 1, true), name .. " expanded $YAP_TEST_VAR: " .. tostring(entry.dir))
	end

	local home = new_dir("local-path-home")
	with_env({ HOME = home, YAP_TEST_VAR = "expanded" }, function()
		local home_compiled = spec_lib.compile({
			{ src = "~/" .. weird, name = "home-rel" },
			{ "author/homedev", name = "homedev", dev = "~/" .. weird },
		})
		for _, name in ipairs({ "home-rel", "homedev" }) do
			local entry = home_compiled.registry[name]
			assert(
				entry and entry.dir == home .. "/" .. weird,
				name .. " home path mismatch: " .. tostring(entry and entry.dir)
			)
		end
	end)

	local function fails(spec)
		local ok, err = pcall(spec_lib.compile, { spec })
		assert(not ok, "expected NUL path rejection")
		local msg = tostring(err)
		assert(msg:find("NUL or control", 1, true), "unexpected diagnostic: " .. msg)
		assert(not msg:find("E976", 1, true), "raw Vim expansion error: " .. msg)
	end
	fails({ "~/foo\0bar", name = "nul-src" })
	fails({ dir = "~/foo\0bar", name = "nul-dir" })
	fails({ "author/nuldev", name = "nuldev", dev = "~/foo\0bar" })
end)

test("semver: prerelease .x identifiers and strict git tag selection", function()
	local semver = require("yap.internal.semver")
	local git = require("yap.git")
	local exact = semver.to_semver_range("1.2.3-alpha.x")
	assert(exact:has("1.2.3-alpha.x"), "prerelease .x did not match itself")
	assert(not exact:has("1.2.3-alpha"), "prerelease .x collapsed to alpha")
	local upper_x = semver.to_semver_range("1.2.3-alpha.X")
	assert(upper_x:has("1.2.3-alpha.x"), "uppercase bound .X did not match lowercase candidate")
	assert(not upper_x:has("1.2.3-alpha.X"), "uppercase candidate should not match lowercased bound")
	assert(semver.to_semver_range("1.2.x"):has("1.2.9"), "numeric wildcard core stopped working")

	local stable = semver.to_semver_range("^1.0.0")
	assert(
		git.best_tag({ "1.2.3junk", "01.0.0", "abc123", "release-2.0.0", "v1.0.0rc1", "v1.2.3" }, stable) == "v1.2.3",
		"strict best_tag did not choose the valid tag"
	)
	assert(
		git.best_tag({ "1.2.3junk", "01.0.0", "abc123", "release-2.0.0", "v1.0.0rc1" }, stable) == nil,
		"lenient tag accepted by best_tag"
	)
	assert(
		git.best_tag({ "1.2.3-alpha", "1.2.3-alpha.x" }, exact) == "1.2.3-alpha.x",
		"best_tag prerelease .x selection failed"
	)
end)

test("compile: rejects control bytes in trigger fields and setup fails without hanging", function()
	local spec_lib = require("yap.spec")
	local function fails(spec, needle)
		local ok, err = pcall(spec_lib.compile, { spec })
		assert(not ok, "expected failure for " .. vim.inspect(spec))
		local msg = tostring(err)
		assert(msg:find(needle, 1, true), ("%s not in %s"):format(needle, msg))
	end
	fails({ "author/a", event = "User Bad\0Ev" }, "NUL")
	fails({ "author/a", event = { "BufRead", "User Bad\1Ev" } }, "control")
	fails({ "author/a", event = { { event = "BufRead", pattern = "*.rs\0" } } }, "NUL")
	fails({ "author/a", event = { { event = "BufRead\0", pattern = "*.rs" } } }, "NUL")
	fails({ "author/a", event = { { event = { "BufRead", "BufNew\0File" } } } }, "NUL")
	fails({ "author/a", ft = "lua\0" }, "NUL")
	fails({ "author/a", ft = { "lua", "python\1" } }, "control")
	fails({ "author/a", cmd = "Bad\0Cmd" }, "NUL")
	fails({ "author/a", cmd = { "Good", "Bad\nCmd" } }, "control")
	fails({ "author/a", keys = "<F5>\0" }, "NUL")
	fails({ "author/a", keys = { { "<F5>", rhs = "x\0y" } } }, "NUL")
	fails({ "author/a", keys = { { "<F5>", desc = "bad\0desc" } } }, "NUL")
	fails({ "author/a", keys = { { "<F5>\0", rhs = "x" } } }, "NUL")
	fails({ "author/a", keys = { { "<F5>", mode = "n\0" } } }, "NUL")
	fails({ "author/a", keys = { { "<F5>", mode = { "n", "v\1" } } } }, "control")
	fails({ "author/a", keys = { { "<F5>", ft = "lua\0" } } }, "NUL")
	local ok_fn, err_fn = pcall(yap.compile, {
		{
			"author/fn",
			name = "fn",
			cmd = function()
				return "Bad\0Cmd"
			end,
		},
	})
	assert(not ok_fn and tostring(err_fn):find("NUL", 1, true), tostring(err_fn))

	run_child(
		"control-trigger-timeout",
		"",
		table.concat({
			"local ok, err = pcall(yap.setup, { { 'author/ctrl', name = 'ctrl', event = 'User Bad' .. string.char(0) .. 'Ev', keys = { { '<F5>' .. string.char(0), rhs = 'x' } } } })",
			"assert(not ok, 'setup accepted control trigger')",
			"assert(tostring(err):find('NUL', 1, true), tostring(err))",
		}, "\n"),
		nil,
		15000
	)
end)

test("compile: typed contract valid shapes and relaxed fast-path scalar types", function()
	local spec_lib = require("yap.spec")
	local compiled = spec_lib.compile({
		{
			"author/typed",
			name = "typed",
			lazy = true,
			priority = 10,
			silent = true,
			enabled = true,
			cond = function()
				return true
			end,
			event = {
				{ event = { "BufReadPost", "BufNewFile" }, pattern = { "*.rs", "*.toml" } },
				"User TypedEvent",
				"VeryLazy",
			},
			ft = { "lua", "python" },
			cmd = { "TypedCmdA", "TypedCmdB" },
			keys = {
				{
					lhs = "<F5>",
					rhs = "ihi",
					mode = { "n", "v" },
					desc = "typed",
					silent = true,
					nowait = false,
					noremap = true,
					remap = false,
					expr = false,
					script = false,
					replace_keycodes = false,
					unique = false,
					ft = { "lua" },
				},
				{ "<F6>", rhs = false },
				{ "<F7>", mode = "" },
				{ "<F8>", mode = {} },
			},
			dependencies = { "author/dep" },
			after = { "dep" },
			module = { "typed", "typed.sub" },
			init = function() end,
			opts = { x = 1 },
			config = true,
			main = "typed",
			build = { "echo one", function() end },
			branch = "main",
			tag = "v1.0.0",
			commit = "abcdef123456",
			version = "^1.0.0",
			data = { k = 1 },
		},
		{ "author/dep", name = "dep" },
	})
	local typed = compiled.registry.typed
	assert(typed and typed.pack_kind == "opt", "typed lazy spec missing")
	assert(type(typed.config) == "function" and typed.auto_main == true, "config=true did not desugar")
	assert(vim.tbl_contains(compiled.routes.fts.lua or {}, "typed"), "typed ft route missing")
	assert(vim.tbl_contains(compiled.routes.cmds.TypedCmdB or {}, "typed"), "typed cmd route missing")
	local has_verylazy = false
	for _, variant in ipairs(compiled.routes.events.VeryLazy or {}) do
		if variant.pattern == nil and vim.tbl_contains(variant.ids, "typed") then
			has_verylazy = true
		end
	end
	assert(has_verylazy, "VeryLazy route missing")
	local key_modes = {}
	for _, variant in ipairs(compiled.routes.keys["<F5>"] or {}) do
		key_modes[variant.mode] = variant
	end
	assert(
		key_modes.n and key_modes.v and key_modes.n.rhs == "ihi" and key_modes.n.desc == "typed",
		"typed key route wrong"
	)
	assert(compiled.routes.keys["<F6>"] == nil, "rhs=false key declaration registered a route")
	assert(
		#(compiled.routes.keys["<F7>"] or {}) == 1 and compiled.routes.keys["<F7>"][1].mode == "",
		"mode='' route wrong"
	)
	assert(compiled.routes.keys["<F8>"] == nil, "mode={} route should have no handler")

	local relaxed = spec_lib.compile({
		{
			"author/relaxed-options",
			name = "relaxed-options",
			init = 42,
			opts = 42,
			cond = "yes",
			enabled = 0,
			lazy = "no",
			submodules = "yes",
			priority = "high",
			main = 42,
			event = 42,
			ft = 42,
			cmd = 42,
			keys = 42,
		},
	})
	assert(relaxed.registry["relaxed-options"].priority == 50, "malformed priority did not fall back to 50")
	assert(relaxed.registry["relaxed-options"].pack_kind == "opt", "relaxed trigger fields must stay lazy")
	assert(next(relaxed.routes.events) == nil, "relaxed event types registered a route")
	assert(next(relaxed.routes.fts) == nil, "relaxed ft types registered a route")
	assert(next(relaxed.routes.cmds) == nil, "relaxed cmd types registered a route")
	assert(next(relaxed.routes.keys) == nil, "relaxed key types registered a route")

	-- Retained security/shape checks still fail after the fast-path relaxation.
	local function still_fails(spec, needle)
		local ok, err = pcall(spec_lib.compile, { spec })
		assert(not ok, "expected retained failure for " .. needle)
		assert(tostring(err):find(needle, 1, true), ("%s not in %s"):format(needle, tostring(err)))
	end
	still_fails({ "author/a", name = "bad*name" }, "glob")
	still_fails({ "author/a", name = "foo.yap-tmp-1-2" }, "reserved")
	still_fails({ "author/a", keys = { { "<F5>", mode = "n\0" } } }, "NUL")
	still_fails({ "author/a", keys = { { "<F5>", mode = "z" } } }, "invalid mode")
	still_fails({ "author/a", event = "NotAnEvent" }, "known Neovim event")
	still_fails({ "author/a", ft = { [1] = "lua", [3] = "python" } }, "sparse")
	still_fails({ "author/a", build = { cmd = "echo hi" } }, "map-shaped")
	still_fails({ "author/a", branch = "main~1" }, "revision expressions")
	still_fails({ "author/a", commit = "HEAD~1" }, "revision expressions")
	still_fails({ "author/a", version = "^1.0.0 || ^2.0.0" }, "semver range")
end)

test("compile: malformed function-trigger returns fail deterministically for every trigger field", function()
	local spec_lib = require("yap.spec")
	local expected = {
		event = {
			"event[1] must be a string, event list, or { event, pattern } table",
			"event[1] must not be empty",
		},
		ft = { "ft[1] must be a string", "ft[1] must not be empty" },
		cmd = { "cmd[1] must be a string", "cmd[1] must not be empty" },
		keys = { "keys[1] must be a string or an entry table", "keys[1] must not be empty" },
	}
	local malformed_values = { { 42, 1 }, { true, 1 }, { "", 2 } }
	for field, needles in pairs(expected) do
		for _, entry in ipairs(malformed_values) do
			local value, needle = entry[1], needles[entry[2]]
			local spec = { "author/" .. field .. "-fn", name = field .. "-fn" }
			spec[field] = function()
				return value
			end
			local ok, err = pcall(spec_lib.compile, { spec })
			assert(not ok, ("malformed %s function return %s was accepted"):format(field, tostring(value)))
			assert(tostring(err):find(needle, 1, true), ("%s not in %s"):format(needle, tostring(err)))
		end
	end

	-- Map-shaped returns are rejected by the retained shape checks for every field.
	local map_needles = {
		event = "must be a dense array of event specs",
		ft = "must be a string or array",
		cmd = "must be a string or array",
		keys = "must be a string or dense array of key entries",
	}
	for field, needle in pairs(map_needles) do
		local spec = { "author/" .. field .. "-map", name = field .. "-map" }
		spec[field] = function()
			return { foo = "bar" }
		end
		local ok, err = pcall(spec_lib.compile, { spec })
		assert(not ok, ("map-shaped %s function return was accepted"):format(field))
		assert(tostring(err):find(needle, 1, true), ("%s not in %s"):format(needle, tostring(err)))
	end

	-- nil/false/empty table mean "no trigger" and stay lazy, matching lazy.nvim.
	local empty = yap.compile({
		{
			"author/fn-empty-all",
			name = "fn-empty-all",
			event = function()
				return nil
			end,
			ft = function()
				return false
			end,
			cmd = function()
				return {}
			end,
			keys = function()
				return nil
			end,
		},
	})
	assert(empty.registry["fn-empty-all"].pack_kind == "opt", "empty function triggers must stay lazy")
	assert(next(empty.routes.events) == nil, "nil event function registered a route")
	assert(next(empty.routes.fts) == nil, "false ft function registered a route")
	assert(next(empty.routes.cmds) == nil, "empty cmd function registered a route")
	assert(next(empty.routes.keys) == nil, "nil keys function registered a route")

	-- Direct setup surfaces the same deterministic compile diagnostic and rolls back options.
	local pack_dir = vim.fs.joinpath(new_dir("relaxed-fn-setup"), "pack", "yap")
	local rtp_before, packpath_before = vim.o.runtimepath, vim.o.packpath
	local ok_setup, err_setup = pcall(yap.setup, {
		{
			"author/fn-setup-bad",
			name = "fn-setup-bad",
			cmd = function()
				return 42
			end,
		},
	}, { pack_dir = pack_dir })
	assert(not ok_setup, "setup accepted malformed cmd function return")
	assert(tostring(err_setup):find("cmd[1] must be a string", 1, true), tostring(err_setup))
	assert(vim.o.runtimepath == rtp_before, "failed setup changed runtimepath")
	assert(vim.o.packpath == packpath_before, "failed setup changed packpath")
end)

test("startup: malformed relaxed fast-path fields are ignored safely at runtime", function()
	local function make_plugin(label, plugin_script, module_script)
		local dir = new_dir(label)
		write(vim.fs.joinpath(dir, "plugin/plugin.lua"), plugin_script)
		if module_script then
			write(vim.fs.joinpath(dir, "lua/probe.lua"), module_script)
		end
		return dir
	end
	local init_dir = make_plugin("relaxed-init", "vim.g.relaxed_init_plugin = true\n")
	local opts_dir = make_plugin(
		"relaxed-opts",
		"vim.g.relaxed_opts_plugin = true\n",
		"return { setup = function() vim.g.relaxed_opts_auto_setup = true end }\n"
	)
	local opts_config_dir = make_plugin("relaxed-opts-config", "vim.g.relaxed_opts_config_plugin = true\n")
	local main_dir = make_plugin(
		"relaxed-main",
		"vim.g.relaxed_main_plugin = true\n",
		"return { setup = function(o) vim.g.relaxed_main_setup = o and o.x end }\n"
	)
	local cond_dir = make_plugin("relaxed-cond", "vim.g.relaxed_cond_plugin = true\n")
	local lazy_dir = make_plugin(
		"relaxed-lazy",
		"vim.g.relaxed_lazy_plugin = true\nvim.api.nvim_create_user_command('RelaxedLazyCmd', function() vim.g.relaxed_lazy_cmd_ran = true end, { force = true })\n"
	)
	local submodules_dir = make_plugin("relaxed-submodules", "vim.g.relaxed_submodules_plugin = true\n")
	local priority_dir = make_plugin("relaxed-priority", "vim.g.relaxed_priority_plugin = true\n")
	local triggers_dir = make_plugin("relaxed-triggers", "vim.g.relaxed_triggers_plugin = true\n")
	local mixed_dir = make_plugin(
		"relaxed-mixed",
		"vim.g.relaxed_mixed_plugin = true\nvim.api.nvim_create_user_command('RelaxedMixedCmd', function() vim.g.relaxed_mixed_cmd_ran = true end, { force = true })\n"
	)
	local pack_dir = vim.fs.joinpath(new_dir("relaxed-runtime-pack"), "pack", "yap")

	local pre = table.concat({
		"vim.g.relaxed_notes = ''",
		"vim.notify = function(msg) vim.g.relaxed_notes = vim.g.relaxed_notes .. tostring(msg) .. '\\n' end",
		"yap.setup({",
		("  { dir = %q, name = 'init-bad', lazy = false, init = 42, config = function() vim.g.relaxed_init_config = true end },"):format(
			init_dir
		),
		("  { dir = %q, name = 'opts-bad', lazy = false, opts = 42, main = 'optsbad' },"):format(opts_dir),
		("  { dir = %q, name = 'opts-config-bad', lazy = false, opts = 42, config = function(p, o) vim.g.relaxed_opts_config_arg = type(o) == 'table' and next(o) == nil end },"):format(
			opts_config_dir
		),
		("  { dir = %q, name = 'main-bad', lazy = false, opts = { x = 7 }, main = 42 },"):format(main_dir),
		("  { dir = %q, name = 'cond-bad', lazy = false, cond = 'yes', enabled = {}, config = function() vim.g.relaxed_cond_config = true end },"):format(
			cond_dir
		),
		("  { dir = %q, name = 'lazy-bad', lazy = 'no', cmd = 'RelaxedLazyCmd' },"):format(lazy_dir),
		("  { dir = %q, name = 'submodules-bad', lazy = false, submodules = 'yes' },"):format(submodules_dir),
		("  { dir = %q, name = 'priority-bad', lazy = false, priority = 'high', init = function(p) vim.g.relaxed_priority_init = p.priority end, config = function(p) vim.g.relaxed_priority_config = p.priority end },"):format(
			priority_dir
		),
		("  { dir = %q, name = 'triggers-bad', lazy = false, event = 42, ft = true, cmd = 42, keys = 42, init = function() vim.g.relaxed_triggers_init = true end, config = function() vim.g.relaxed_triggers_config = true end },"):format(
			triggers_dir
		),
		("  { dir = %q, name = 'mixed-bad', event = 42, ft = 42, cmd = 'RelaxedMixedCmd', keys = 42 },"):format(mixed_dir),
		("}, { pack_dir = %q })"):format(pack_dir),
	}, "\n")
	local body = table.concat({
		"local notes = vim.g.relaxed_notes or ''",
		"assert(notes == '', 'malformed relaxed fields emitted warnings: ' .. notes)",
		"assert(vim.g.relaxed_init_plugin == true and vim.g.relaxed_init_config == true, 'malformed init broke plugin/config')",
		"assert(vim.g.relaxed_opts_plugin == true and vim.g.relaxed_opts_auto_setup == nil, 'malformed opts triggered implicit config')",
		"assert(vim.g.relaxed_opts_config_plugin == true and vim.g.relaxed_opts_config_arg == true, 'config did not receive empty opts table')",
		"assert(vim.g.relaxed_main_plugin == true and vim.g.relaxed_main_setup == 7, 'malformed main did not fall back to auto main: ' .. tostring(vim.g.relaxed_main_setup))",
		"assert(vim.g.relaxed_cond_plugin == true and vim.g.relaxed_cond_config == true, 'malformed cond/enabled disabled plugin')",
		"assert(vim.g.relaxed_submodules_plugin == true, 'malformed submodules broke load')",
		"assert(vim.g.relaxed_priority_plugin == true and vim.g.relaxed_priority_init == 50 and vim.g.relaxed_priority_config == 50, 'malformed priority did not normalize to 50')",
		"assert(vim.g.relaxed_triggers_plugin == true and vim.g.relaxed_triggers_init == true and vim.g.relaxed_triggers_config == true, 'malformed triggers broke eager plugin/hooks')",
		"assert(vim.g.relaxed_lazy_plugin == nil, 'malformed lazy plugin loaded eagerly despite cmd trigger')",
		"assert(vim.g.relaxed_mixed_plugin == nil, 'malformed trigger sibling loaded eagerly despite cmd route')",
		"vim.cmd('RelaxedLazyCmd')",
		"assert(vim.g.relaxed_lazy_plugin == true and vim.g.relaxed_lazy_cmd_ran == true, 'cmd trigger on malformed lazy spec failed')",
		"vim.cmd('RelaxedMixedCmd')",
		"assert(vim.g.relaxed_mixed_plugin == true and vim.g.relaxed_mixed_cmd_ran == true, 'valid sibling cmd route lost after malformed scalar fields')",
	}, "\n")
	run_child("relaxed-fastpath-runtime", pre, body)
end)

test("compile: early key mode validation and lazy.nvim mode edge shapes", function()
	local spec_lib = require("yap.spec")
	local function fails(spec, needle)
		local ok, err = pcall(spec_lib.compile, { spec })
		assert(not ok, "expected mode failure: " .. vim.inspect(spec))
		assert(tostring(err):find(needle, 1, true), ("%s not in %s"):format(needle, tostring(err)))
	end
	fails({ "author/a", keys = { { "<F5>", mode = "z" } } }, "invalid mode")
	fails({ "author/a", keys = { { "<F5>", mode = "nv" } } }, "invalid mode")
	fails({ "author/a", keys = { { "<F5>", mode = " " } } }, "invalid mode")
	fails({ "author/a", keys = { { "<F5>", mode = { "n", "z" } } } }, "invalid mode")
	fails({ "author/a", keys = { { "<F5>", mode = { "n", 1 } } } }, "mode must be a string or string[]")
	fails({ "author/a", keys = { { "<F5>", mode = { [1] = "n", [3] = "v" } } } }, "mode must be a string or string[]")
	fails({ "author/a", keys = { { "<F5>", mode = 42 } } }, "mode must be a string or string[]")
	fails({ "author/a", keys = { { "<F5>", mode = true } } }, "mode must be a string or string[]")

	local allowed = spec_lib.compile({
		{
			"author/modes",
			name = "modes",
			keys = {
				{ "<F5>", mode = "" },
				{ "<F6>", mode = {} },
				{ "<F7>", mode = { "n", "v", "n" } },
				{ "<F8>", mode = "!" },
			},
		},
	})
	local f5 = allowed.routes.keys["<F5>"] or {}
	assert(#f5 == 1 and f5[1].mode == "", "mode='' route missing")
	assert(allowed.routes.keys["<F6>"] == nil, "mode={} must register no handler")
	assert(allowed.registry.modes.pack_kind == "opt", "mode={} plugin must stay lazy")
	local f7_modes = {}
	for _, variant in ipairs(allowed.routes.keys["<F7>"] or {}) do
		f7_modes[variant.mode] = true
	end
	assert(f7_modes.n and f7_modes.v, "mode array did not expand")
	local f7_count = 0
	for _ in pairs(f7_modes) do
		f7_count = f7_count + 1
	end
	assert(f7_count == 2, "duplicate mode array entries were not deduplicated")
	local f8 = allowed.routes.keys["<F8>"] or {}
	assert(#f8 == 1 and f8[1].mode == "!", "mode='!' route missing")
end)

test("startup: key mode = '' maps multi-mode and mode = {} installs no handler", function()
	local dir = new_dir("mode-edge")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.mode_edge_loaded = (vim.g.mode_edge_loaded or 0) + 1\n")
	run_child(
		"mode-edge",
		table.concat({
			("yap.setup({ { dir = %q, name = 'mode-edge', keys = { { '<F5>', mode = '' }, { '<F6>', mode = {} } } } })"):format(
				dir
			),
		}, "\n"),
		table.concat({
			"assert(vim.fn.maparg('<F5>', 'n') ~= '', 'mode=\"\" did not map normal')",
			"assert(vim.fn.maparg('<F5>', 'v') ~= '', 'mode=\"\" did not map visual')",
			"assert(vim.fn.maparg('<F5>', 'i') == '', 'mode=\"\" unexpectedly mapped insert')",
			"assert(vim.fn.maparg('<F6>', 'n') == '', 'mode={} installed a mapping')",
			"vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<F5>', true, false, true), 'mx', false)",
			"assert(vim.g.mode_edge_loaded == 1, 'mode=\"\" trigger did not load plugin')",
		}, "\n")
	)
end)

test("compile: early event validation accepts aliases, User patterns and VeryLazy; rejects unknown events", function()
	local spec_lib = require("yap.spec")
	local function fails(spec)
		local ok, err = pcall(spec_lib.compile, { spec })
		assert(not ok, "expected unknown event rejection: " .. vim.inspect(spec))
		assert(tostring(err):find("known Neovim event", 1, true), tostring(err))
	end
	fails({ "author/a", event = "NotAnEvent" })
	fails({ "author/a", event = "NotAnEvent *.rs" })
	fails({ "author/a", event = "bufreadpost" })
	fails({ "author/a", event = "Bufreadpost" })
	fails({ "author/a", event = { "BufReadPost", "NotAnEvent" } })
	fails({ "author/a", event = { { event = "NotAnEvent", pattern = "*.rs" } } })
	fails({ "author/a", event = { { event = { "BufReadPost", "NotAnEvent" } } } })
	fails({ "author/a", event = { { "NotAnEvent" } } })
	local compiled = spec_lib.compile({
		{
			"author/events",
			name = "events",
			event = {
				"BufRead",
				"BufCreate",
				"BufWrite",
				"VeryLazy",
				"User CustomEvent",
				"BufReadPre *.rs",
				{ event = { "BufReadPost", "User Inline" }, pattern = { "*.rs", "*.toml" } },
				{ "BufNewFile", "User Nested" },
			},
		},
	})
	local function has_event(event, pattern)
		for _, variant in ipairs(compiled.routes.events[event] or {}) do
			if variant.pattern == pattern and vim.tbl_contains(variant.ids, "events") then
				return true
			end
		end
		return false
	end
	assert(has_event("BufReadPost", nil), "BufRead alias not normalized")
	assert(has_event("BufAdd", nil), "BufCreate alias not normalized")
	assert(has_event("BufWritePre", nil), "BufWrite alias not normalized")
	assert(has_event("VeryLazy", nil), "VeryLazy synthetic event missing")
	assert(has_event("User", "CustomEvent"), "User custom pattern missing")
	assert(has_event("User", "Nested"), "nested User pattern missing")
	assert(has_event("User", "*.rs"), "inline User event with explicit pattern missing")
	assert(has_event("BufReadPre", "*.rs"), "event string pattern missing")
end)

test("compile: event validation is skipped when Neovim event APIs are unavailable", function()
	run_child(
		"event-validation-unavailable",
		"",
		table.concat({
			"local spec = require('yap.spec')",
			"local saved_api, saved_fn = vim.api, vim.fn",
			"vim.api, vim.fn = nil, nil",
			"local ok, compiled = pcall(spec.compile, { { 'author/custom', name = 'custom', event = 'NotAnEvent' } })",
			"vim.api, vim.fn = saved_api, saved_fn",
			"assert(ok, tostring(compiled))",
			"assert(compiled.registry.custom, 'compile failed without event APIs')",
		}, "\n")
	)
end)

test("compile: event fast path stays compatible with older Neovim event lists", function()
	run_child(
		"event-older-runtime",
		"",
		table.concat({
			"local spec = require('yap.spec')",
			"local saved_api, saved_fn = vim.api, vim.fn",
			"local calls = 0",
			"vim.api = setmetatable({ nvim_get_events = false }, { __index = saved_api })",
			"vim.fn = setmetatable({ getcompletion = function(_, kind) calls = calls + 1; return { 'BufModifiedSet' } end }, { __index = saved_fn })",
			"local function compile(event)",
			"  return pcall(spec.compile, { { 'author/a', name = 'a', event = event } })",
			"end",
			"local ok_common, err_common = compile('BufReadPost')",
			"assert(ok_common, tostring(err_common))",
			"assert(calls == 0, 'common event queried the runtime event list')",
			"local ok_missing, err_missing = compile('CmdAtom')",
			"assert(not ok_missing, 'event missing from older runtime was accepted')",
			"assert(tostring(err_missing):find('known Neovim event', 1, true), tostring(err_missing))",
			"assert(calls == 1, 'runtime event fallback call count: ' .. calls)",
			"local ok_old, err_old = compile('BufModifiedSet')",
			"assert(ok_old, tostring(err_old))",
			"assert(calls == 1, 'runtime event list was not cached: ' .. calls)",
			"vim.api, vim.fn = saved_api, saved_fn",
		}, "\n")
	)
end)

test("compile: dev root slashes, dev='' patterns, pack_dir views, SCP remotes and silent diagnostics", function()
	local spec_lib = require("yap.spec")
	local dev_root = new_dir("dev-root-slash")
	local slashed = spec_lib.compile({ { "author/foo", dev = true } }, { dev_root = dev_root .. "///" })
	assert(slashed.registry.foo.dir == dev_root .. "/foo", "dev_root trailing slash: " .. slashed.registry.foo.dir)
	local rooted = spec_lib.compile({ { "author/foo", dev = true } }, { dev_root = "/" })
	assert(rooted.registry.foo.dir == "/foo", "dev_root root: " .. rooted.registry.foo.dir)

	local pattern_root = new_dir("dev-empty-pattern")
	local empty_dev = spec_lib.compile(
		{ { "author/patterned", dev = "" } },
		{ dev = { path = pattern_root, patterns = { "author/" } } }
	)
	local patterned = empty_dev.registry.patterned
	assert(
		patterned.local_plugin == true and patterned.dir == pattern_root .. "/patterned",
		"dev='' blocked pattern match: " .. vim.inspect(patterned)
	)
	assert(patterned.dev == nil, "dev='' must normalize entry.dev to nil: " .. vim.inspect(patterned.dev))
	local absent_dev = spec_lib.compile({ { "author/plain", dev = "" } })
	assert(
		absent_dev.registry.plain.local_plugin == false and absent_dev.registry.plain.dev == nil,
		"dev='' did not behave as absent: " .. vim.inspect(absent_dev.registry.plain)
	)

	local pack_base = new_dir("packdir-function-trigger")
	local pack_dir = vim.fs.joinpath(pack_base, "pack", "yap")
	local seen_setup
	yap.setup({
		{
			"author/demo",
			name = "demo",
			lazy = false,
			event = function(plugin)
				seen_setup = plugin.dir
				return "User PackDirSetup"
			end,
		},
	}, { pack_dir = pack_dir .. "///" })
	assert(seen_setup == pack_dir .. "/start/demo", "setup function view pack_dir: " .. tostring(seen_setup))
	local seen_compile
	spec_lib.compile({
		{
			"author/demo2",
			name = "demo2",
			lazy = true,
			cmd = function(plugin)
				seen_compile = plugin.dir
				return "PackDirCompileCmd"
			end,
		},
	}, { pack_dir = pack_dir .. "/" })
	assert(seen_compile == pack_dir .. "/opt/demo2", "compile function view pack_dir: " .. tostring(seen_compile))
	local home = new_dir("packdir-home")
	with_env({ HOME = home }, function()
		local seen_home
		spec_lib.compile({
			{
				"author/demo3",
				name = "demo3",
				lazy = true,
				cmd = function(plugin)
					seen_home = plugin.dir
					return "PackDirHomeCmd"
				end,
			},
		}, { pack_dir = "~/custom/pack/yap/" })
		assert(seen_home == home .. "/custom/pack/yap/opt/demo3", "tilde pack_dir: " .. tostring(seen_home))
	end)

	local scp = spec_lib.compile({
		{ "git@github.com:author/repo.git", name = "scp-git" },
		{ "user@example.com:author/repo.git", name = "scp-user" },
		{ "example.com:author/repo.git", name = "scp-host" },
		{ "author/repo", name = "github-short" },
	})
	assert(scp.registry["scp-git"].src == "git@github.com:author/repo.git", scp.registry["scp-git"].src)
	assert(scp.registry["scp-user"].src == "user@example.com:author/repo.git", scp.registry["scp-user"].src)
	assert(scp.registry["scp-host"].src == "example.com:author/repo.git", scp.registry["scp-host"].src)
	assert(scp.registry["github-short"].src == "https://github.com/author/repo", scp.registry["github-short"].src)

	local quiet = spec_lib.compile({
		{ "author/quiet", name = "quiet", silent = true, import = "my.plugins" },
		{ import = "my.plugins2", silent = true },
		{ "author/quiet2", name = "quiet2", silent = true, optional = true },
		{ "author/quiet3", name = "quiet3", silent = true, keys = { { "<F5>", desc = "x", foo = 1 } } },
		{ "author/quiet4", name = "quiet4", silent = true, dir = "/tmp/x", build = "echo hi" },
		{ "author/quiet5", name = "quiet5", silent = true, after = { "nope" } },
		{ "author/quiet6", name = "quiet6", silent = true, dev = "" },
		{
			"author/quiet7",
			name = "quiet7",
			silent = true,
			cmd = function()
				error("boom")
			end,
		},
	})
	assert(#quiet.diagnostics == 0, "silent plugin emitted compile diagnostics: " .. vim.inspect(quiet.diagnostics))
	local loud = spec_lib.compile({ { "author/loud", name = "loud", optional = true } })
	assert(#loud.diagnostics == 1 and loud.diagnostics[1].id == "yap-020", vim.inspect(loud.diagnostics))
	local ok_err, err_msg = pcall(spec_lib.compile, {
		{ "author/bad", name = "bad", silent = true, cmd = "Bad\0Cmd" },
	})
	assert(not ok_err and tostring(err_msg):find("NUL", 1, true), tostring(err_msg))
end)

test("compile: duplicate key bindings within one plugin use the last declaration", function()
	local compiled = yap.compile({
		{
			"author/dup",
			name = "dup",
			keys = {
				{ "<F5>", rhs = "first", desc = "first" },
				{ "<F5>", rhs = "second", desc = "second" },
			},
		},
	})
	local variants = compiled.routes.keys["<F5>"] or {}
	assert(#variants == 1, "duplicate key left multiple variants: " .. vim.inspect(variants))
	assert(
		variants[1].rhs == "second" and variants[1].desc == "second" and vim.deep_equal(variants[1].ids, { "dup" }),
		"last duplicate declaration did not win: " .. vim.inspect(variants)
	)
	assert(#compiled.diagnostics == 0, "same-plugin duplicate warned: " .. vim.inspect(compiled.diagnostics))

	local equiv = yap.compile({
		{
			"author/dup2",
			name = "dup2",
			keys = {
				{ "<C-h>", rhs = "first" },
				{ "<c-H>", rhs = "second" },
			},
		},
	})
	local found = 0
	for _, list in pairs(equiv.routes.keys) do
		for _, variant in ipairs(list) do
			if vim.tbl_contains(variant.ids, "dup2") then
				found = found + 1
				assert(variant.rhs == "second", "equivalent lhs duplicate not last: " .. vim.inspect(variant))
			end
		end
	end
	assert(found == 1, "equivalent lhs duplicate left " .. found .. " variants")

	local dir = new_dir("dup-key-child")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.dup_key_plugin = true\n")
	run_child(
		"dup-key-child",
		table.concat({
			"yap.setup({ { dir = " .. ("%q"):format(dir) .. ", name = 'dup-key', keys = {",
			"  { '<F5>', rhs = 'first', desc = 'first' },",
			"  { '<F5>', rhs = 'second', desc = 'second' },",
			"} } })",
		}, "\n"),
		table.concat({
			"local map = vim.fn.maparg('<F5>', 'n', false, true)",
			"assert(map.desc == 'second', 'plan kept first duplicate mapping: ' .. tostring(map.desc))",
		}, "\n")
	)
end)

--------------------------------------------------------------------------
-- Opt-in rockspec / LuaRocks integration
--------------------------------------------------------------------------

local function make_fake_luarocks(label)
	local bin = new_dir(label .. "-bin")
	local fake = vim.fs.joinpath(bin, "luarocks")
	write(fake, table.concat({
		"#!/bin/sh",
		"{",
		"  printf 'cwd=%s\\n' \"$PWD\"",
		'  for arg in "$@"; do printf \'arg=%s\\n\' "$arg"; done',
		'} > "$FAKE_ROCK_LOG"',
		'if [ "${FAKE_ROCK_FAIL:-0}" = "1" ]; then',
		"  printf 'fake luarocks boom\\n' >&2",
		"  exit 7",
		"fi",
		"mkdir -p .yap-rocks/share/lua/5.1/fake .yap-rocks/lib/lua/5.1",
		'printf \'return { v = "%s" }\\n\' "${FAKE_ROCK_TAG:-one}" > .yap-rocks/share/lua/5.1/fakemod.lua',
		"printf 'return { nested = true }\\n' > .yap-rocks/share/lua/5.1/fake/init.lua",
		"printf 'not-a-real-so' > .yap-rocks/lib/lua/5.1/fakec.so",
	}, "\n") .. "\n")
	assert(vim.uv.fs_chmod(fake, 493), "could not make fake luarocks executable")
	local log = vim.fs.joinpath(new_dir(label .. "-log"), "log.txt")
	return bin, fake, log
end

local function fake_luarocks_env(bin, log, extra)
	local env = {
		PATH = bin .. ":" .. (vim.env.PATH or "/usr/bin:/bin"),
		FAKE_ROCK_LOG = log,
	}
	for k, v in pairs(extra or {}) do
		env[k] = v
	end
	return env
end

local function read_fake_luarocks_log(path)
	local cwd, args = nil, {}
	for _, line in ipairs(vim.fn.readfile(path)) do
		if line:sub(1, 4) == "cwd=" then
			cwd = line:sub(5)
		elseif line:sub(1, 4) == "arg=" then
			args[#args + 1] = line:sub(5)
		end
	end
	return cwd, args
end

test("rockspec: opt-in build runs fake luarocks with argv/cwd and materializes modules in special paths", function()
	local rockspec = require("yap.extras.rockspec")
	local dir = new_dir("rockspec-special,dir $ [x]")
	write(vim.fs.joinpath(dir, "demo-1.0-1.rockspec"), "rockspec_format = '3.0'\n")
	local bin, _, log = make_fake_luarocks("rockspec-ok")
	local cwd_before = vim.uv.cwd()
	with_env(fake_luarocks_env(bin, log, { FAKE_ROCK_TAG = "one" }), function()
		assert(rockspec.build({ name = "demo", dir = dir }) == true, "rockspec build failed")
	end)
	assert(vim.uv.cwd() == cwd_before, "rockspec build changed cwd")
	local cwd, args = read_fake_luarocks_log(log)
	assert(cwd == vim.uv.fs_realpath(dir), "cwd mismatch: " .. tostring(cwd))
	assert(
		vim.deep_equal(args, { "make", "demo-1.0-1.rockspec", "--tree", ".yap-rocks", "--deps-mode=none" }),
		"argv mismatch: " .. vim.inspect(args)
	)
	assert(read(vim.fs.joinpath(dir, "lua/fakemod.lua")):find('"one"', 1, true), "pure Lua module not exported")
	assert(read(vim.fs.joinpath(dir, "lua/fake/init.lua")):find("nested", 1, true), "nested module not exported")
	assert(read(vim.fs.joinpath(dir, "lua/fakec.so")) == "not-a-real-so", "C module not exported")
	assert(vim.uv.fs_stat(vim.fs.joinpath(dir, ".yap-rocks")) ~= nil, "LuaRocks tree was not kept")
end)

test("rockspec: missing/multiple rockspec selection and missing luarocks report actionable errors", function()
	local rockspec = require("yap.extras.rockspec")
	local dir = new_dir("rockspec-multi")
	write(vim.fs.joinpath(dir, "a-1.0-1.rockspec"), "")
	write(vim.fs.joinpath(dir, "b-1.0-1.rockspec"), "")
	local ok, err = pcall(rockspec.build, { name = "multi", dir = dir })
	assert(not ok and tostring(err):find("multiple rockspec", 1, true), tostring(err))
	assert(
		tostring(err):find("a-1.0-1.rockspec", 1, true) and tostring(err):find("b-1.0-1.rockspec", 1, true),
		tostring(err)
	)
	ok, err = pcall(rockspec.build, { name = "multi", dir = dir }, { rockspec = "../evil.rockspec" })
	assert(not ok and tostring(err):find("top-level filename", 1, true), tostring(err))
	local bin, _, log = make_fake_luarocks("rockspec-select")
	with_env(fake_luarocks_env(bin, log), function()
		assert(
			rockspec.build({ name = "multi", dir = dir }, { rockspec = "b-1.0-1.rockspec" }) == true,
			"selected rockspec build failed"
		)
	end)
	local _, args = read_fake_luarocks_log(log)
	assert(args[2] == "b-1.0-1.rockspec", "selected rockspec mismatch: " .. vim.inspect(args))

	local empty = new_dir("rockspec-none")
	ok, err = pcall(rockspec.build, { name = "none", dir = empty })
	assert(not ok and tostring(err):find("no *.rockspec", 1, true), tostring(err))

	local single = new_dir("rockspec-missing-tool")
	write(vim.fs.joinpath(single, "demo-1.0-1.rockspec"), "")
	local empty_bin = new_dir("rockspec-empty-bin")
	with_env({ PATH = empty_bin }, function()
		ok, err = pcall(rockspec.build, { name = "missing-tool", dir = single })
	end)
	assert(not ok and tostring(err):find("luarocks", 1, true), tostring(err))
	assert(tostring(err):find("not found", 1, true), tostring(err))
end)

test("rockspec: failure cleanup, offline/deps policy and module collision protection", function()
	local rockspec = require("yap.extras.rockspec")
	local dir = new_dir("rockspec-fail")
	write(vim.fs.joinpath(dir, "demo-1.0-1.rockspec"), "")
	local bin, _, log = make_fake_luarocks("rockspec-fail-tool")
	local cwd_before = vim.uv.cwd()
	with_env(fake_luarocks_env(bin, log, { FAKE_ROCK_FAIL = "1" }), function()
		local ok, err = pcall(rockspec.build, { name = "fail", dir = dir })
		assert(not ok and tostring(err):find("exit 7", 1, true), tostring(err))
		assert(tostring(err):find("fake luarocks boom", 1, true), tostring(err))
	end)
	assert(vim.uv.cwd() == cwd_before, "failed rockspec build changed cwd")
	assert(vim.uv.fs_lstat(vim.fs.joinpath(dir, ".yap-rocks")) == nil, "failed build left tree")
	assert(vim.uv.fs_lstat(vim.fs.joinpath(dir, "lua")) == nil, "failed build exported modules")

	local offline_dir = new_dir("rockspec-offline")
	write(vim.fs.joinpath(offline_dir, "demo-1.0-1.rockspec"), "")
	with_env(fake_luarocks_env(bin, log), function()
		assert(
			rockspec.build({ name = "offline", dir = offline_dir, offline = true }, { deps_mode = "all" }) == true,
			"offline rockspec build failed"
		)
	end)
	local _, offline_args = read_fake_luarocks_log(log)
	assert(
		offline_args[#offline_args] == "--deps-mode=none",
		"offline did not force deps-mode none: " .. vim.inspect(offline_args)
	)

	local online_dir = new_dir("rockspec-online-deps")
	write(vim.fs.joinpath(online_dir, "demo-1.0-1.rockspec"), "")
	with_env(fake_luarocks_env(bin, log), function()
		assert(
			rockspec.build({ name = "online", dir = online_dir }, { deps_mode = "one" }) == true,
			"online rockspec build failed"
		)
	end)
	local _, online_args = read_fake_luarocks_log(log)
	assert(online_args[#online_args] == "--deps-mode=one", "explicit deps mode not passed: " .. vim.inspect(online_args))

	local bad_dir = new_dir("rockspec-bad-deps")
	write(vim.fs.joinpath(bad_dir, "demo-1.0-1.rockspec"), "")
	local ok, err = pcall(rockspec.build, { name = "bad", dir = bad_dir }, { deps_mode = "network" })
	assert(not ok and tostring(err):find("deps_mode", 1, true), tostring(err))

	local collision_dir = new_dir("rockspec-collision")
	write(vim.fs.joinpath(collision_dir, "demo-1.0-1.rockspec"), "")
	write(vim.fs.joinpath(collision_dir, "lua/fakemod.lua"), "return { original = true }\n")
	with_env(fake_luarocks_env(bin, log), function()
		local ok_col, err_col = pcall(rockspec.build, { name = "collision", dir = collision_dir })
		assert(not ok_col and tostring(err_col):find("overwrite existing plugin file", 1, true), tostring(err_col))
	end)
	assert(
		read(vim.fs.joinpath(collision_dir, "lua/fakemod.lua")):find("original", 1, true),
		"collision overwrote plugin file"
	)
	assert(vim.uv.fs_lstat(vim.fs.joinpath(collision_dir, ".yap-rocks")) == nil, "collision failure left tree")
end)

test("rockspec: yap sync/update build preserves previous install on failure and exposes offline", function()
	local repo = new_dir("rockspec-yap-repo")
	sh({ "git", "init", "-q", "-b", "main" }, repo)
	sh({ "git", "config", "user.email", "yap@example.invalid" }, repo)
	sh({ "git", "config", "user.name", "yap tests" }, repo)
	write(vim.fs.joinpath(repo, "demo-1.0-1.rockspec"), "rockspec_format = '3.0'\n")
	write(vim.fs.joinpath(repo, "plugin/demo.lua"), "vim.g.rockspec_demo_plugin = true\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "v1" }, repo)
	sh({ "git", "tag", "v1.0.0" }, repo)
	write(vim.fs.joinpath(repo, "plugin/demo.lua"), "vim.g.rockspec_demo_plugin = 2\n")
	sh({ "git", "add", "-A" }, repo)
	sh({ "git", "commit", "-qm", "v2" }, repo)
	sh({ "git", "tag", "v1.1.0" }, repo)

	local pack_dir = vim.fs.joinpath(new_dir("rockspec-yap-pack"), "pack", "yap")
	local opts = setup_opts(pack_dir)
	local lock_path = vim.fs.joinpath(pack_dir, "yap-lock.json")
	local bin, _, log = make_fake_luarocks("rockspec-yap-tool")
	local seen_offline = {}
	local function build(plugin)
		seen_offline[#seen_offline + 1] = plugin.offline
		require("yap.extras.rockspec").build(plugin)
	end
	with_env(fake_luarocks_env(bin, log, { FAKE_ROCK_TAG = "one" }), function()
		yap.setup({
			{ url = "file://" .. repo, name = "rockspec-demo", version = "1.0.0", lazy = true, build = build },
		}, opts)
		local report = yap.sync()
		assert(#report.installed == 1 and #report.failed == 0, vim.inspect(report))
	end)
	local dir = vim.fs.joinpath(pack_dir, "opt/rockspec-demo")
	assert(seen_offline[1] == false, "online build did not see offline=false: " .. vim.inspect(seen_offline))
	assert(read(vim.fs.joinpath(dir, "lua/fakemod.lua")):find('"one"', 1, true), "installed module missing")
	local lock_v1 = read(lock_path)
	assert(vim.json.decode(lock_v1).plugins["rockspec-demo"] ~= nil, "lockfile entry missing")

	yap.setup({
		{ url = "file://" .. repo, name = "rockspec-demo", version = "1.1.0", lazy = true, build = build },
	}, opts)
	with_env(fake_luarocks_env(bin, log, { FAKE_ROCK_FAIL = "1" }), function()
		local failed = yap.update(nil, { force = true, offline = true, self = false })
		assert(#failed.failed == 1 and failed.failed[1].id == "rockspec-demo", vim.inspect(failed))
		local msg = tostring(failed.failed[1].err)
		assert(msg:find("build failed", 1, true) and msg:find("exit 7", 1, true), msg)
	end)
	assert(seen_offline[2] == true, "offline update build did not see offline=true: " .. vim.inspect(seen_offline))
	assert(read(vim.fs.joinpath(dir, "lua/fakemod.lua")):find('"one"', 1, true), "failed update replaced module")
	assert(read(lock_path) == lock_v1, "failed update rewrote lockfile")
	assert(read(vim.fs.joinpath(dir, "plugin/demo.lua")):find("true", 1, true), "failed update replaced checkout")

	with_env(fake_luarocks_env(bin, log, { FAKE_ROCK_TAG = "two" }), function()
		local updated = yap.update(nil, { force = true, offline = true, self = false })
		assert(#updated.updated == 1 and #updated.failed == 0, vim.inspect(updated))
	end)
	assert(read(vim.fs.joinpath(dir, "lua/fakemod.lua")):find('"two"', 1, true), "offline update module mismatch")
	assert(read(vim.fs.joinpath(dir, "plugin/demo.lua")):find("2", 1, true), "offline update checkout mismatch")
	local status = yap.status().plugins[1]
	assert(status.state == "ok", vim.inspect(status))
	local _, offline_args = read_fake_luarocks_log(log)
	assert(
		offline_args[#offline_args] == "--deps-mode=none",
		"offline yap update did not force none: " .. vim.inspect(offline_args)
	)
end)

test("rockspec: core startup does not require the opt-in module", function()
	local dir = new_dir("rockspec-core")
	write(vim.fs.joinpath(dir, "plugin/plugin.lua"), "vim.g.rockspec_core_plugin = true\n")
	run_child(
		"rockspec-core",
		"yap.setup({ { dir = " .. ("%q"):format(dir) .. ", name = 'rockspec-core' } })",
		table.concat({
			"assert(package.loaded['yap.extras.rockspec'] == nil, 'core loaded yap.extras.rockspec')",
			"assert(package.loaded['yap.extras'] == nil, 'core loaded yap.extras')",
			"local loaded = {}",
			"for name in pairs(package.loaded) do",
			"  if name == 'yap' or name:sub(1, 4) == 'yap.' then loaded[#loaded + 1] = name end",
			"end",
			"table.sort(loaded)",
			"assert(vim.deep_equal(loaded, { 'yap', 'yap.plan', 'yap.spec' }), 'unexpected yap modules at startup: ' .. vim.inspect(loaded))",
		}, "\n")
	)
end)

--------------------------------------------------------------------------
-- Runner (sequential, sharded, or cost-balanced parallel workers)
---------------------------------------------------------------------------

local SCRIPT = vim.fn.fnamemodify(source, ":p")
local DURATION_CACHE = vim.fs.joinpath(vim.fn.stdpath("cache"), "yap-test-durations.json")

local function die(msg)
	vim.api.nvim_err_writeln("yap tests: " .. tostring(msg))
	vim.fn.delete(TMP, "rf")
	vim.cmd("cq")
end

local function parse_runner_args(argv)
	local opts = {
		worker = false,
		indices = nil,
		shard = nil,
		jobs = nil,
		sequential = false,
		timings = false,
		fail_fast = false,
		no_cache = false,
	}
	local function fail(msg)
		error(msg, 0)
	end
	local i = 1
	local function value_for(flag)
		i = i + 1
		local v = argv[i]
		if v == nil then
			fail(flag .. " requires a value")
		end
		return v
	end
	while i <= #argv do
		local a = argv[i]
		if a == "--worker" then
			opts.worker = true
		elseif a == "--sequential" then
			opts.sequential = true
		elseif a == "--timings" then
			opts.timings = true
		elseif a == "--fail-fast" then
			opts.fail_fast = true
		elseif a == "--no-cache" then
			opts.no_cache = true
		elseif a == "--jobs" then
			local v = value_for(a)
			if not v:match("^%d+$") then
				fail("--jobs requires a positive integer")
			end
			local n = tonumber(v)
			if not n or n < 1 then
				fail("--jobs requires a positive integer")
			end
			opts.jobs = n
		elseif a == "--indices" then
			local v = value_for(a)
			if v == "" or not v:match("^[%d,]+$") or v:sub(1, 1) == "," or v:sub(-1) == "," or v:find(",,", 1, true) then
				fail("--indices expects comma-separated positive integers")
			end
			local map = {}
			for part in vim.gsplit(v, ",", { plain = true }) do
				local n = tonumber(part)
				if not n or n < 1 or n > #tests then
					fail(("--indices value %d is out of range 1..%d"):format(n or -1, #tests))
				end
				if map[n] then
					fail(("--indices contains duplicate index %d"):format(n))
				end
				map[n] = true
			end
			opts.indices = map
		elseif a == "--shard" then
			local v = value_for(a)
			local idx, total = v:match("^(%d+)/(%d+)$")
			if not idx then
				fail("--shard expects INDEX/TOTAL")
			end
			idx, total = tonumber(idx), tonumber(total)
			if not total or total < 1 then
				fail("--shard TOTAL must be a positive integer")
			end
			if not idx or idx < 1 or idx > total then
				fail(("--shard index %d is out of range 1..%d"):format(idx or -1, total))
			end
			opts.shard = { index = idx, total = total }
		else
			fail("unknown argument: " .. tostring(a))
		end
		i = i + 1
	end
	if opts.indices and opts.shard then
		fail("--indices and --shard cannot be combined")
	end
	return opts
end

local function configured_jobs(opts)
	local jobs = opts.jobs
	if not jobs then
		local raw = vim.env.YAP_TEST_JOBS
		if raw ~= nil and raw ~= "" then
			if not raw:match("^%d+$") then
				error("YAP_TEST_JOBS must be a positive integer", 0)
			end
			jobs = tonumber(raw)
			if not jobs or jobs < 1 then
				error("YAP_TEST_JOBS must be a positive integer", 0)
			end
		end
	end
	if not jobs then
		jobs = math.min(16, vim.uv.available_parallelism() or 4)
	end
	return math.max(1, jobs)
end

local function worker_timeout_ms()
	local raw = vim.env.YAP_TEST_WORKER_TIMEOUT_MS
	if raw == nil or raw == "" then
		return 300000
	end
	if not raw:match("^%d+$") then
		error("YAP_TEST_WORKER_TIMEOUT_MS must be a positive integer", 0)
	end
	local ms = tonumber(raw)
	if not ms or ms < 1 then
		error("YAP_TEST_WORKER_TIMEOUT_MS must be a positive integer", 0)
	end
	return ms
end

local function default_weight(name)
	if name:find("submodules are complete", 1, true) then
		return 12
	elseif name:find("partial", 1, true) or name:find("legacy", 1, true) then
		return 8
	elseif name:find("installer:", 1, true) then
		return 5
	elseif name:find("update: self-update", 1, true) then
		return 4
	elseif name:find("startup:", 1, true) then
		return 2
	end
	return 1
end

local MAX_CACHE_BYTES = 16 * 1024 * 1024

local function is_finite_positive(n)
	return type(n) == "number" and n == n and n > 0 and n < math.huge
end

local function is_finite_nonnegative(n)
	return type(n) == "number" and n == n and n >= 0 and n < math.huge
end

local function read_file_all(path, max_bytes)
	local fd = vim.uv.fs_open(path, "r", 438)
	if not fd then
		return nil
	end
	local stat = vim.uv.fs_fstat(fd)
	if not stat or type(stat.size) ~= "number" or stat.size < 0 or stat.size > max_bytes then
		vim.uv.fs_close(fd)
		return nil
	end
	local chunks = {}
	local offset = 0
	while offset < stat.size do
		local chunk = vim.uv.fs_read(fd, math.min(65536, stat.size - offset), offset)
		if not chunk or chunk == "" then
			vim.uv.fs_close(fd)
			return nil
		end
		chunks[#chunks + 1] = chunk
		offset = offset + #chunk
	end
	vim.uv.fs_close(fd)
	if offset ~= stat.size then
		return nil
	end
	return table.concat(chunks)
end

local function load_durations(no_cache)
	if no_cache then
		return {}
	end
	local raw = read_file_all(DURATION_CACHE, MAX_CACHE_BYTES)
	if not raw or raw == "" then
		return {}
	end
	local ok, decoded = pcall(vim.json.decode, raw)
	if not ok or type(decoded) ~= "table" then
		return {}
	end
	local durations = {}
	for name, value in pairs(decoded) do
		if type(name) == "string" and is_finite_positive(value) then
			durations[name] = value
		end
	end
	return durations
end

local STALE_LOCK_SECONDS = 60

local function lock_is_stale(st)
	if not st or type(st.mtime) ~= "table" or type(st.mtime.sec) ~= "number" then
		return false
	end
	return (os.time() - st.mtime.sec) > STALE_LOCK_SECONDS
end

local function same_file(a, b)
	if not a or not b or a.ino == nil or b.ino == nil or a.dev == nil or b.dev == nil then
		return false
	end
	return a.dev == b.dev and a.ino == b.ino
end

local function quarantine_stale_lock(lock_path, expected)
	local quarantine = ("%s.stale-%d-%d"):format(lock_path, vim.uv.os_getpid(), vim.uv.hrtime())
	if not vim.uv.fs_rename(lock_path, quarantine) then
		return false
	end
	local moved = vim.uv.fs_stat(quarantine)
	if same_file(moved, expected) then
		vim.uv.fs_unlink(quarantine)
		return true
	end
	-- We raced with the owner replacing the lock; put the newer lock back
	-- without clobbering anything that has appeared in the meantime. If the
	-- path was recreated, the displaced lock can no longer guard it, so drop
	-- the leftover file rather than leaving a stale temp behind.
	vim.uv.fs_link(quarantine, lock_path)
	vim.uv.fs_unlink(quarantine)
	return false
end

local function save_durations(results, no_cache)
	if no_cache then
		return
	end
	local dir = vim.fs.dirname(DURATION_CACHE)
	vim.fn.mkdir(dir, "p")
	local lock_path = DURATION_CACHE .. ".lock"
	local lock_fd
	local lock_stat
	local lock_token = ("%d-%d\n"):format(vim.uv.os_getpid(), vim.uv.hrtime())
	local deadline = vim.uv.hrtime() + 1000 * 1e6
	while not lock_fd do
		local fd, err = vim.uv.fs_open(lock_path, "wx", 384)
		if fd then
			lock_fd = fd
			if vim.uv.fs_write(fd, lock_token, 0) ~= #lock_token then
				lock_token = nil
			end
			lock_stat = vim.uv.fs_fstat(fd)
		elseif not err or not tostring(err):match("EEXIST") then
			return
		else
			local st = vim.uv.fs_stat(lock_path)
			local reclaimed = lock_is_stale(st) and quarantine_stale_lock(lock_path, st)
			if not reclaimed then
				if vim.uv.hrtime() >= deadline then
					return
				end
				vim.uv.sleep(5)
			end
		end
	end
	local function release()
		if lock_fd then
			pcall(vim.uv.fs_close, lock_fd)
			lock_fd = nil
		end
		if same_file(vim.uv.fs_stat(lock_path), lock_stat) then
			local owned = lock_token == nil or read_file_all(lock_path, 4096) == lock_token
			if owned then
				vim.uv.fs_unlink(lock_path)
			end
		end
	end
	local function cleanup_temps(keep_name)
		local base = vim.fs.basename(DURATION_CACHE)
		local prefix = base .. ".tmp-"
		local scan = vim.uv.fs_scandir(dir)
		if not scan then
			return
		end
		while true do
			local name = vim.uv.fs_scandir_next(scan)
			if not name then
				break
			end
			if name ~= keep_name and name:sub(1, #prefix) == prefix then
				vim.uv.fs_unlink(vim.fs.joinpath(dir, name))
			end
		end
	end
	-- Oversized/corrupt caches are ignored by load_durations; replacing them
	-- with the atomic rename below shrinks the cache instead of leaving it stuck.
	local durations = load_durations(false)
	for _, r in ipairs(results) do
		if type(r.name) == "string" and is_finite_positive(r.ms) then
			durations[r.name] = r.ms
		end
	end
	local data
	if next(durations) == nil then
		data = "{}\n"
	else
		local ok, encoded = pcall(vim.json.encode, durations, { sort_keys = true })
		if not ok or type(encoded) ~= "string" then
			cleanup_temps(nil)
			release()
			return
		end
		data = encoded .. "\n"
	end
	local tmp
	local tmp_fd
	for attempt = 1, 5 do
		tmp = ("%s.tmp-%d-%d-%d"):format(DURATION_CACHE, vim.uv.os_getpid(), vim.uv.hrtime(), attempt)
		local fd = vim.uv.fs_open(tmp, "wx", 384)
		if fd then
			tmp_fd = fd
			break
		end
	end
	if not tmp_fd then
		cleanup_temps(nil)
		release()
		return
	end
	cleanup_temps(vim.fs.basename(tmp))
	local write_ok = true
	local offset = 0
	while offset < #data do
		local written = vim.uv.fs_write(tmp_fd, data:sub(offset + 1), offset)
		if not written or written <= 0 then
			write_ok = false
			break
		end
		offset = offset + written
	end
	if write_ok then
		pcall(vim.uv.fs_fsync, tmp_fd)
	end
	local close_ok = vim.uv.fs_close(tmp_fd)
	if not write_ok or not close_ok or offset ~= #data then
		vim.uv.fs_unlink(tmp)
		cleanup_temps(nil)
		release()
		return
	end
	if not vim.uv.fs_rename(tmp, DURATION_CACHE) then
		vim.uv.fs_unlink(tmp)
	end
	cleanup_temps(nil)
	release()
end

local function selected_indices(opts)
	local selected = {}
	local count = 0
	if opts.indices then
		for idx in pairs(opts.indices) do
			selected[idx] = true
			count = count + 1
		end
	elseif opts.shard then
		for i = opts.shard.index, #tests, opts.shard.total do
			selected[i] = true
			count = count + 1
		end
	else
		for i = 1, #tests do
			selected[i] = true
			count = count + 1
		end
	end
	if count == 0 then
		error("selection matched no tests", 0)
	end
	return selected
end

local function run_tests(selected, opts, results, skipped)
	skipped = skipped or {}
	local aborted = false
	for idx, case in ipairs(tests) do
		if selected[idx] then
			if aborted then
				skipped[idx] = true
			else
				local t0 = vim.uv.hrtime()
				local ok, err = pcall(case.fn)
				local ms = (vim.uv.hrtime() - t0) / 1e6
				local result = {
					index = idx,
					name = case.name,
					ok = ok,
					ms = ms,
					err = ok and nil or tostring(err),
				}
				results[#results + 1] = result
				if opts.timings then
					print(("TIME %7.1fms  %s"):format(ms, case.name))
				end
				if not ok and opts.fail_fast then
					aborted = true
				end
			end
		end
	end
	return skipped
end

local function index_results(results)
	local by_index = {}
	for _, r in ipairs(results) do
		by_index[r.index] = r
	end
	return by_index
end

local function report_results(selected, by_index, skipped, failures)
	local passed, failed, skipped_count = 0, 0, 0
	for idx, case in ipairs(tests) do
		if selected[idx] then
			local r = by_index[idx]
			if r then
				if r.ok then
					passed = passed + 1
					print("PASS " .. case.name)
				else
					failed = failed + 1
					print("FAIL " .. case.name .. ": " .. tostring(r.err))
				end
			elseif skipped and skipped[idx] then
				skipped_count = skipped_count + 1
				print("SKIP " .. case.name)
			else
				failed = failed + 1
				local reason = failures and failures[idx] or "no worker result"
				print("FAIL " .. case.name .. ": " .. tostring(reason))
			end
		end
	end
	print(("\n%d passed, %d failed, %d skipped"):format(passed, failed, skipped_count))
	return failed
end

local function make_shards(indices, jobs, weights)
	local order = {}
	for i, idx in ipairs(indices) do
		order[i] = idx
	end
	table.sort(order, function(a, b)
		local wa = weights[tests[a].name] or default_weight(tests[a].name)
		local wb = weights[tests[b].name] or default_weight(tests[b].name)
		if wa ~= wb then
			return wa > wb
		end
		return a < b
	end)
	local shards = {}
	for i = 1, jobs do
		shards[i] = { indices = {}, weight = 0 }
	end
	for _, idx in ipairs(order) do
		local best = 1
		for j = 2, jobs do
			if shards[j].weight < shards[best].weight then
				best = j
			end
		end
		table.insert(shards[best].indices, idx)
		shards[best].weight = shards[best].weight + (weights[tests[idx].name] or default_weight(tests[idx].name))
	end
	for _, shard in ipairs(shards) do
		table.sort(shard.indices)
	end
	return shards
end

local function trim_output(text, limit)
	limit = limit or 2000
	text = tostring(text or ""):gsub("%s+$", "")
	if #text > limit then
		return text:sub(1, limit) .. "..."
	end
	return text
end

local function is_sequence(tbl)
	if type(tbl) ~= "table" then
		return false, 0
	end
	local max_index = 0
	for k in pairs(tbl) do
		if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
			return false, 0
		end
		if k > max_index then
			max_index = k
		end
	end
	for i = 1, max_index do
		if tbl[i] == nil then
			return false, 0
		end
	end
	return true, max_index
end

local function validate_worker_payload(payload, expected, opts)
	local ok, list = pcall(vim.json.decode, payload)
	if not ok then
		return nil, "invalid JSON: " .. tostring(list)
	end
	local is_seq, count = is_sequence(list)
	if not is_seq then
		return nil, "payload is not a list"
	end
	local seen = {}
	local validated = {}
	local has_failure = false
	for i = 1, count do
		local r = list[i]
		if type(r) ~= "table" then
			return nil, ("entry %d is not an object"):format(i)
		end
		local idx = r.index
		if type(idx) ~= "number" or idx < 1 or idx % 1 ~= 0 then
			return nil, ("entry %d has an invalid index"):format(i)
		end
		if not expected[idx] then
			return nil, ("unexpected test index %d"):format(idx)
		end
		if seen[idx] then
			return nil, ("duplicate test index %d"):format(idx)
		end
		seen[idx] = true
		if type(r.name) ~= "string" or r.name ~= tests[idx].name then
			return nil, ("name mismatch for test index %d"):format(idx)
		end
		if type(r.ok) ~= "boolean" then
			return nil, ("missing ok flag for test index %d"):format(idx)
		end
		if not is_finite_nonnegative(r.ms) then
			return nil, ("invalid duration for test index %d"):format(idx)
		end
		if r.ok then
			if r.err ~= nil and type(r.err) ~= "string" then
				return nil, ("invalid error field for test index %d"):format(idx)
			end
		else
			if type(r.err) ~= "string" then
				return nil, ("missing error for failed test index %d"):format(idx)
			end
			has_failure = true
		end
		validated[#validated + 1] = {
			index = idx,
			name = r.name,
			ok = r.ok,
			ms = r.ms,
			err = r.err,
		}
	end
	local missing = {}
	for idx in pairs(expected) do
		if not seen[idx] then
			missing[#missing + 1] = idx
		end
	end
	table.sort(missing)
	if #missing > 0 and not (opts.fail_fast and has_failure) then
		return nil, "missing results for indices: " .. table.concat(missing, ",")
	end
	return validated, missing, has_failure
end

local function extract_time_lines(stdout)
	local lines = {}
	for line in vim.gsplit(stdout or "", "\n", { plain = true }) do
		if line:sub(1, 5) == "TIME " then
			lines[#lines + 1] = line
		end
	end
	return lines
end

local function cleanup_worker_tmp(pid)
	if not pid then
		return
	end
	local path = vim.fs.joinpath(vim.fn.stdpath("cache"), "yap-tests-" .. tostring(pid))
	vim.fn.delete(path, "rf")
end

local WORKER_TERM_GRACE_NS = 500 * 1e6
local WORKER_REAP_TIMEOUT_MS = 2000

local function process_group_alive(pid)
	if type(pid) ~= "number" or pid <= 0 then
		return false
	end
	local ok, err = vim.uv.kill(-pid, 0)
	if ok == 0 then
		return true
	end
	if err and tostring(err):match("EPERM") then
		return true
	end
	return false
end

local function signal_worker_group(state, sig)
	if state.pid and state.pid > 0 then
		pcall(vim.uv.kill, -state.pid, sig)
	end
	if state.handle and not state.exited then
		pcall(function()
			state.handle:kill(sig)
		end)
	end
end

local function close_worker_io(state)
	if state.stdout_pipe then
		local pipe = state.stdout_pipe
		state.stdout_pipe = nil
		pcall(function()
			pipe:close()
		end)
	end
	if state.stderr_pipe then
		local pipe = state.stderr_pipe
		state.stderr_pipe = nil
		pcall(function()
			pipe:close()
		end)
	end
	if state.handle then
		local handle = state.handle
		state.handle = nil
		pcall(function()
			handle:close()
		end)
	end
end

local function start_worker(state, args, timeout_ms)
	local stdout = vim.uv.new_pipe(false)
	local stderr = vim.uv.new_pipe(false)
	state.stdout_pipe = stdout
	state.stderr_pipe = stderr
	state.stdout_chunks = {}
	state.stderr_chunks = {}
	state.stdout_eof = false
	state.stderr_eof = false
	local spawn_args = {}
	for i = 2, #args do
		spawn_args[#spawn_args + 1] = args[i]
	end
	-- detached=true calls setsid() in the child so the worker becomes a
	-- process-group leader; signalling -pid reaches its descendants too.
	local handle, err = vim.uv.spawn(args[1], {
		args = spawn_args,
		detached = true,
		stdio = { nil, stdout, stderr },
	}, function(code, signal)
		state.exited = true
		state.exit_code = code
		state.exit_signal = signal
	end)
	if not handle then
		state.stdout_pipe = nil
		state.stderr_pipe = nil
		pcall(function()
			stdout:close()
		end)
		pcall(function()
			stderr:close()
		end)
		return nil, err
	end
	state.handle = handle
	state.pid = handle:get_pid()
	state.deadline_ns = vim.uv.hrtime() + timeout_ms * 1e6
	local function capture(pipe, chunks, eof_key)
		pipe:read_start(function(_, data)
			if data then
				chunks[#chunks + 1] = data
			else
				state[eof_key] = true
				pcall(function()
					pipe:close()
				end)
			end
		end)
	end
	capture(stdout, state.stdout_chunks, "stdout_eof")
	capture(stderr, state.stderr_chunks, "stderr_eof")
	return true
end

local function run_parallel(opts, durations, selected, jobs, timeout_ms)
	local indices = {}
	for idx = 1, #tests do
		if selected[idx] then
			indices[#indices + 1] = idx
		end
	end
	jobs = math.max(1, math.min(jobs, #indices))
	local shards = make_shards(indices, jobs, durations)
	local results_by_index = {}
	local skipped = {}
	local failures = {}
	local worker_errors = {}
	local states = {}
	local spawned_pids = {}
	local active = 0
	local aborted = false

	local function mark_shard_skipped(state)
		for _, idx in ipairs(state.indices) do
			if not results_by_index[idx] and not failures[idx] then
				skipped[idx] = true
			end
		end
	end

	local function mark_shard_failed(state, reason)
		for _, idx in ipairs(state.indices) do
			if not results_by_index[idx] then
				failures[idx] = reason
			end
		end
	end

	local function request_termination(state)
		if state.group_gone or not state.pid then
			return
		end
		if state.exited and not process_group_alive(state.pid) then
			state.group_gone = true
			return
		end
		if state.terminated_at then
			return
		end
		signal_worker_group(state, 15)
		state.terminated_at = vim.uv.hrtime()
	end

	local function abort_others(current)
		if aborted then
			return
		end
		aborted = true
		for _, st in ipairs(states) do
			if st ~= current and not st.finished then
				if st.status == "running" then
					st.status = "cancelled"
					mark_shard_skipped(st)
					request_termination(st)
				elseif st.status == "pending" then
					st.status = "cancelled"
					st.finished = true
					mark_shard_skipped(st)
				end
			end
		end
	end

	local function on_worker_exit(state, res)
		if state.finished then
			return
		end
		state.finished = true
		active = active - 1
		state.time_lines = extract_time_lines(res.stdout)
		if state.status == "cancelled" then
			return
		end
		state.status = "done"
		local shard_idx = state.shard_idx
		if state.timed_out or res.code == 124 then
			worker_errors[#worker_errors + 1] = { shard = shard_idx, msg = "worker timed out" }
			mark_shard_failed(state, ("worker %d timed out"):format(shard_idx))
			if opts.fail_fast then
				abort_others(state)
			end
			return
		end
		local payload
		for line in vim.gsplit(res.stdout or "", "\n", { plain = true }) do
			local m = line:match("^__YAP_TEST_RESULTS__(.*)$")
			if m then
				payload = m
			end
		end
		local abnormal = (res.code ~= 0) or ((res.signal or 0) ~= 0)
		if not payload then
			local detail = trim_output(res.stderr ~= "" and res.stderr or res.stdout or "")
			local msg
			if abnormal then
				local suffix = detail ~= "" and (": " .. detail) or ""
				msg = ("worker crashed (code %s, signal %s)%s"):format(tostring(res.code), tostring(res.signal or 0), suffix)
			else
				msg = "worker produced no results" .. (detail ~= "" and (": " .. detail) or "")
			end
			worker_errors[#worker_errors + 1] = { shard = shard_idx, msg = msg }
			mark_shard_failed(state, ("worker %d failed"):format(shard_idx))
			if opts.fail_fast then
				abort_others(state)
			end
			return
		end
		local validated, missing, has_failure = validate_worker_payload(payload, state.expected, opts)
		if not validated then
			worker_errors[#worker_errors + 1] = { shard = shard_idx, msg = "invalid worker payload: " .. tostring(missing) }
			mark_shard_failed(state, ("worker %d invalid payload"):format(shard_idx))
			if opts.fail_fast then
				abort_others(state)
			end
			return
		end
		if abnormal and not has_failure then
			local detail = trim_output(res.stderr or res.stdout or "")
			local suffix = detail ~= "" and (": " .. detail) or ""
			worker_errors[#worker_errors + 1] = {
				shard = shard_idx,
				msg = ("worker exited with code %s without a failure result%s"):format(tostring(res.code), suffix),
			}
			mark_shard_failed(state, ("worker %d failed"):format(shard_idx))
			if opts.fail_fast then
				abort_others(state)
			end
			return
		end
		for _, r in ipairs(validated) do
			results_by_index[r.index] = r
		end
		for _, idx in ipairs(missing) do
			skipped[idx] = true
		end
		if has_failure and opts.fail_fast then
			abort_others(state)
		end
	end

	local function finalize_worker(state)
		local res = {
			code = state.exit_code,
			signal = state.exit_signal,
			stdout = table.concat(state.stdout_chunks or {}),
			stderr = table.concat(state.stderr_chunks or {}),
		}
		close_worker_io(state)
		on_worker_exit(state, res)
	end

	local function tick()
		local now = vim.uv.hrtime()
		for _, st in ipairs(states) do
			if not st.finished then
				if
					st.status == "running"
					and not st.exited
					and not st.timed_out
					and st.deadline_ns
					and now >= st.deadline_ns
				then
					st.timed_out = true
					request_termination(st)
					if opts.fail_fast then
						abort_others(st)
					end
				end
				if st.pid and not st.group_gone then
					if st.exited and not process_group_alive(st.pid) then
						st.group_gone = true
					else
						if (st.exited or st.timed_out or st.status == "cancelled") and not st.terminated_at then
							request_termination(st)
						end
						if st.terminated_at then
							if st.exited and not process_group_alive(st.pid) then
								st.group_gone = true
							elseif now - st.terminated_at >= WORKER_TERM_GRACE_NS and not st.kill_sent then
								signal_worker_group(st, 9)
								st.kill_sent = true
								st.kill_sent_at = now
							end
						end
					end
				end
				if st.pid and st.exited and st.group_gone and st.stdout_eof and st.stderr_eof and not st.finished then
					finalize_worker(st)
				end
			end
		end
		return active == 0
	end

	local base_args = { "nvim", "-l", SCRIPT, "--worker" }
	if opts.fail_fast then
		base_args[#base_args + 1] = "--fail-fast"
	end
	if opts.timings then
		base_args[#base_args + 1] = "--timings"
	end
	if opts.no_cache then
		base_args[#base_args + 1] = "--no-cache"
	end
	for shard_idx, shard in ipairs(shards) do
		local expected = {}
		for _, idx in ipairs(shard.indices) do
			expected[idx] = true
		end
		local state = {
			shard_idx = shard_idx,
			indices = shard.indices,
			expected = expected,
			status = "pending",
			finished = false,
			exited = false,
			timed_out = false,
			group_gone = false,
		}
		states[shard_idx] = state
		if aborted then
			state.status = "cancelled"
			state.finished = true
			mark_shard_skipped(state)
		else
			local args = {}
			for _, v in ipairs(base_args) do
				args[#args + 1] = v
			end
			args[#args + 1] = "--indices"
			args[#args + 1] = table.concat(shard.indices, ",")
			state.status = "running"
			active = active + 1
			local ok, started, err = pcall(start_worker, state, args, timeout_ms)
			if not ok or not started then
				state.status = "done"
				state.finished = true
				active = active - 1
				worker_errors[#worker_errors + 1] = {
					shard = shard_idx,
					msg = "failed to start worker: " .. tostring(ok and err or started),
				}
				mark_shard_failed(state, ("worker %d failed to start"):format(shard_idx))
				if opts.fail_fast then
					abort_others(state)
				end
			else
				spawned_pids[#spawned_pids + 1] = state.pid
			end
		end
	end
	local wait_ok = vim.wait(timeout_ms + 10000, tick, 5)
	if not wait_ok or active > 0 then
		local now = vim.uv.hrtime()
		for _, st in ipairs(states) do
			if not st.finished and st.pid then
				if st.status == "running" then
					st.timed_out = true
				end
				if not st.kill_sent then
					signal_worker_group(st, 9)
					st.kill_sent = true
					st.kill_sent_at = now
				end
				st.terminated_at = st.terminated_at or now
			end
		end
		vim.wait(WORKER_REAP_TIMEOUT_MS, tick, 5)
		for _, st in ipairs(states) do
			if not st.finished then
				if st.status == "running" then
					st.timed_out = true
				end
				local res = {
					code = st.exited and st.exit_code or 124,
					signal = st.exit_signal or 0,
					stdout = table.concat(st.stdout_chunks or {}),
					stderr = table.concat(st.stderr_chunks or {}),
				}
				close_worker_io(st)
				on_worker_exit(st, res)
			end
		end
	end
	for _, pid in ipairs(spawned_pids) do
		if process_group_alive(pid) then
			pcall(vim.uv.kill, -pid, 9)
			vim.wait(WORKER_REAP_TIMEOUT_MS, function()
				return not process_group_alive(pid)
			end, 5)
		end
		-- Never remove a worker's temporary tree while descendants are alive.
		if not process_group_alive(pid) then
			cleanup_worker_tmp(pid)
		end
	end
	table.sort(worker_errors, function(a, b)
		return a.shard < b.shard
	end)
	for _, e in ipairs(worker_errors) do
		print(("worker %d failed: %s"):format(e.shard, e.msg))
	end
	if opts.timings then
		for _, st in ipairs(states) do
			for _, line in ipairs(st.time_lines or {}) do
				print(line)
			end
		end
	end
	return results_by_index, skipped, failures
end

local function main()
	local ok_opts, opts = pcall(parse_runner_args, arg or {})
	if not ok_opts then
		die(opts)
	end
	local ok_jobs, jobs = pcall(configured_jobs, opts)
	if not ok_jobs then
		die(jobs)
	end
	local ok_timeout, timeout_ms = pcall(worker_timeout_ms)
	if not ok_timeout then
		die(timeout_ms)
	end
	local ok_selected, selected = pcall(selected_indices, opts)
	if not ok_selected then
		die(selected)
	end
	local durations = load_durations(opts.no_cache)
	if opts.worker or opts.sequential or opts.shard or jobs == 1 then
		local results = {}
		local skipped = {}
		run_tests(selected, opts, results, skipped)
		if opts.worker then
			local ok_encode, encoded = pcall(vim.json.encode, results)
			if not ok_encode or type(encoded) ~= "string" then
				vim.api.nvim_err_writeln("yap tests: failed to encode worker results")
				vim.fn.delete(TMP, "rf")
				vim.cmd("cq")
			end
			-- Neovim 0.12 routes `print()` in `-l` scripts to stderr; the parent worker parser reads stdout.
			io.write("__YAP_TEST_RESULTS__" .. encoded .. "\n")
			io.flush()
			vim.fn.delete(TMP, "rf")
			for _, r in ipairs(results) do
				if not r.ok then
					vim.cmd("cq")
				end
			end
			return
		end
		if not opts.shard then
			save_durations(results, opts.no_cache)
		end
		local failed = report_results(selected, index_results(results), skipped, nil)
		vim.fn.delete(TMP, "rf")
		if failed > 0 then
			vim.cmd("cq")
		end
		return
	end
	local results_by_index, skipped, failures = run_parallel(opts, durations, selected, jobs, timeout_ms)
	local flat_results = {}
	for _, r in pairs(results_by_index) do
		flat_results[#flat_results + 1] = r
	end
	save_durations(flat_results, opts.no_cache)
	local failed = report_results(selected, results_by_index, skipped, failures)
	vim.fn.delete(TMP, "rf")
	if failed > 0 then
		vim.cmd("cq")
	end
end

main()
