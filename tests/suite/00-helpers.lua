--# selene: allow(undefined_variable)
--# selene: allow(unused_variable)
-- Concatenated with tests/suite/*.lua into one chunk by tests/run.lua; helpers share lexical scope.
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
