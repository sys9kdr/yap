--- Transactional installer. Every clone/checkout happens in a temporary sibling directory; the final package directory
--- is replaced with a rename only after the new checkout is complete. A failed update therefore leaves the previous
--- installation untouched.
local atomic = require("yap.internal.atomic")
local git = require("yap.git")
local locklib = require("yap.lock")
local oplock = require("yap.internal.oplock")
local pathlib = require("yap.internal.path")

local uv = vim.uv
local M = {}

local tmp_counter = 0

--- Plugin ids in deterministic sorted order, computed here (and cached per compiled plan) because only the
--- installer, status and clean consume it — compile must not sort on the startup path.
local order_cache = setmetatable({}, { __mode = "k" })

---@param compiled table
---@return string[]
local function ordered_ids(compiled)
	local cached = order_cache[compiled]
	if cached then
		return cached
	end
	local ids = {}
	for id in pairs(compiled.registry) do
		ids[#ids + 1] = id
	end
	table.sort(ids)
	order_cache[compiled] = ids
	return ids
end

--- Installation follows the same enabled/cond verdicts as loading: an inert plugin is neither fetched nor updated.
---@param compiled table
---@param id string
---@return boolean
local function active(compiled, id)
	return not (
		(compiled.enabled_ok and compiled.enabled_ok[id] == false) or (compiled.cond_ok and compiled.cond_ok[id] == false)
	)
end

---@param opts table
---@return string
local function pack_dir(opts)
	return assert(opts.pack_dir, "installer: opts.pack_dir is required")
end

---@param opts table
---@return string
local function lock_path(opts)
	local path = opts.lock_path
	assert(type(path) == "string" and path ~= "", "installer: opts.lock_path is required")
	return path
end

---@param opts table
---@return { timeout_ms?: integer, stale_ms?: integer }
local function op_lock_opts(opts)
	return {
		timeout_ms = opts.lock_timeout_ms or opts.operation_lock_timeout_ms,
		stale_ms = opts.lock_stale_ms or opts.operation_lock_stale_ms,
	}
end

---@param entry table
---@param opts table
---@return string
function M.install_path(entry, opts)
	if not locklib.valid_id(entry.id) then
		error(("invalid plugin id %q"):format(tostring(entry.id)), 0)
	end
	return vim.fs.joinpath(pack_dir(opts), entry.pack_kind, entry.id)
end

---@param entry table
---@param opts table
---@return string
local function other_kind_path(entry, opts)
	local other = entry.pack_kind == "start" and "opt" or "start"
	return vim.fs.joinpath(pack_dir(opts), other, entry.id)
end

---@return string
local function suffix()
	tmp_counter = tmp_counter + 1
	return ("%d-%d"):format(uv.os_getpid(), tmp_counter)
end

---@param path string
---@return boolean
local function exists(path)
	return uv.fs_stat(path) ~= nil
end

---@param path string
local function rm(path)
	pathlib.rm(path)
end

--- Is `pid` another live process? Own-pid leftovers are safe to clean because this process is not concurrently
--- swapping its own checkout; other live pids may be mid-install/update and must be left alone.
---@param pid integer?
---@return boolean
local function other_live_pid(pid)
	if type(pid) ~= "number" or pid <= 0 then
		return false
	end
	if pid == uv.os_getpid() then
		return false
	end
	local ok, res, err = pcall(uv.kill, pid, 0)
	if not ok then
		return false
	end
	if res == 0 then
		return true
	end
	-- EPERM means the process exists but belongs to another user; ESRCH (or any other error) means it is gone.
	return tostring(err or ""):find("EPERM", 1, true) ~= nil
end

---@param msg string
local function progress(msg)
	if #vim.api.nvim_list_uis() == 0 then
		return
	end
	pcall(vim.api.nvim_echo, { { msg } }, false, { kind = "progress", source = "yap", title = "yap", status = "running" })
end

---@param entries table[]
---@param action string
---@param opts table
---@param ui? { items?: table[], failures?: table[] }
---@return boolean
local function confirm(entries, action, opts, ui)
	if opts.confirm_ui == true and opts.confirm ~= false and #vim.api.nvim_list_uis() > 0 then
		local ok, accepted =
			pcall(require("yap.internal.confirm_ui").confirm, action, (ui and ui.items) or entries, ui and ui.failures)
		if ok then
			return accepted
		end
	end
	if opts.confirm ~= true or #vim.api.nvim_list_uis() == 0 then
		return true
	end
	local lines = {}
	for _, entry in ipairs(entries) do
		if entry.old_rev then
			lines[#lines + 1] = ("%s  %s -> %s"):format(entry.id, entry.old_rev:sub(1, 8), entry.new_rev:sub(1, 8))
		else
			lines[#lines + 1] = ("%s  from %s"):format(entry.id, entry.src)
		end
	end
	local text = table.concat(lines, "\n")
	local choice = vim.fn.confirm(("yap: %s?\n\n%s"):format(action, text), "&Yes\n&No", 1, "Question")
	return choice == 1
end

--- Recover crash-left backups and remove only yap's generated temporary/backup directories. A backup whose final
--- destination is missing is restored before any temp cleanup so a crash between rename(dest, backup) and
--- rename(temp, dest) does not destroy the previous installation. Entries owned by another live pid are skipped:
--- they may be an in-flight swap whose destination is transiently absent.
---@param opts table
local function clean_temps(opts)
	for _, kind in ipairs({ "start", "opt" }) do
		local dir = vim.fs.joinpath(pack_dir(opts), kind)
		local handle = uv.fs_scandir(dir)
		if handle then
			local temps = {}
			local backups = {}
			while true do
				local name = uv.fs_scandir_next(handle)
				if not name then
					break
				end
				local base, tag, pid, seq = atomic.parse_temp_name(name)
				if base then
					local full = vim.fs.joinpath(dir, name)
					local live = other_live_pid(pid)
					if tag == "tmp" then
						if not live then
							temps[#temps + 1] = full
						end
					else
						local group = backups[base]
						if not group then
							group = { live = false, paths = {} }
							backups[base] = group
						end
						if live then
							group.live = true
						else
							group.paths[#group.paths + 1] = { path = full, pid = pid or 0, seq = seq or 0 }
						end
					end
				end
			end
			for base, group in pairs(backups) do
				local dest = vim.fs.joinpath(dir, base)
				local list = group.paths
				table.sort(list, function(a, b)
					if a.pid ~= b.pid then
						return a.pid < b.pid
					end
					if a.seq ~= b.seq then
						return a.seq < b.seq
					end
					return a.path < b.path
				end)
				if not group.live then
					if not exists(dest) then
						-- Restore the highest numeric backup suffix; if restore fails keep backups rather than deleting them.
						local restore = table.remove(list)
						if restore then
							pcall(vim.fn.mkdir, dir, "p")
							uv.fs_rename(restore.path, dest)
						end
					end
					if exists(dest) then
						for _, backup in ipairs(list) do
							pcall(rm, backup.path)
						end
					end
				elseif exists(dest) then
					-- Another live pid owns a backup for this base. Only its own entry is in flight; dead backups can
					-- still be discarded when the destination is present. If the destination is missing, leave dead
					-- backups for a later run instead of racing the live swap with a restore.
					for _, backup in ipairs(list) do
						pcall(rm, backup.path)
					end
				end
			end
			for _, temp in ipairs(temps) do
				pcall(rm, temp)
			end
		end
	end
end

---@param entry table
---@param opts table
---@return string
local function temp_path(entry, opts)
	local dest = M.install_path(entry, opts)
	return dest .. ".yap-tmp-" .. suffix()
end

--- Prepare a fresh checkout of `entry` at `rev` in a temporary directory.
---@param entry table
---@param opts table
---@param o { locked_rev?: string, offline?: boolean, existing?: string }
---@return { temp: string, rev: string, label: string }
local function prepare(entry, opts, o)
	o = o or {}
	if o.offline and not o.existing then
		error(("plugin %s is not installed and cannot be installed offline"):format(entry.id), 0)
	end
	if o.offline and o.existing and git.is_partial(o.existing) then
		error(("plugin %s is a partial checkout and cannot be repaired offline"):format(entry.id), 0)
	end
	local temp = temp_path(entry, opts)
	rm(temp)
	-- Resolve in the existing checkout, not in the clone made from it: a clone whose source HEAD is detached (the
	-- normal state after checking out a tag) has no `origin/HEAD`, so resolving there loses the default branch.
	local rev, label
	if o.existing then
		local ok, err = pcall(function()
			rev, label = git.resolve(entry, o.existing, { locked_rev = o.locked_rev })
		end)
		if not ok then
			rm(temp)
			error(err, 0)
		end
	end
	local ok, err = pcall(function()
		if o.existing then
			git.clone(entry.src, temp, { existing = o.existing })
		else
			-- An unconstrained fresh install takes whatever the default branch points at, so let the clone itself
			-- materialize that tree instead of spawning a separate checkout subprocess.
			local plain = not o.locked_rev and not entry.commit and not entry.tag and not entry.version and not entry.branch
			git.clone(entry.src, temp, { worktree = plain })
			rev, label = git.resolve(entry, temp, { locked_rev = o.locked_rev })
			if plain then
				git.post_checkout(temp)
			else
				git.checkout(temp, rev)
			end
		end
		if o.existing then
			git.checkout(temp, rev)
		end
	end)
	if not ok then
		rm(temp)
		error(err, 0)
	end
	return { temp = temp, rev = rev, label = label }
end
--- Replace `dest` with `temp`, restoring the old directory if the rename fails.
---@param temp string
---@param dest string
local function swap(temp, dest)
	vim.fn.mkdir(vim.fs.dirname(dest), "p")
	local backup = dest .. ".yap-old-" .. suffix()
	local had_old = exists(dest)
	if had_old then
		local ok, err = uv.fs_rename(dest, backup)
		if not ok then
			rm(temp)
			error(("could not move old plugin %s aside: %s"):format(dest, tostring(err)), 0)
		end
	end
	local ok, err = uv.fs_rename(temp, dest)
	if not ok then
		if had_old then
			uv.fs_rename(backup, dest)
		end
		rm(temp)
		error(("could not move new plugin into %s: %s"):format(dest, tostring(err)), 0)
	end
	if had_old then
		rm(backup)
	end
end

---@param cwd string
---@return string?
local function origin_url(cwd)
	local res = git.run({ "remote", "get-url", "origin" }, { cwd = cwd })
	return res.code == 0 and res.stdout ~= "" and res.stdout or nil
end

---@param cwd string
---@param src string
---@return boolean
local function origin_matches(cwd, src)
	return origin_url(cwd) == src
end

--- Does `path` look like the checkout yap recorded in `data`? A lock entry alone is not enough: the directory must
--- still be a git checkout whose origin matches the locked source, so a foreign repository at the other package-kind
--- path is preserved instead of being moved or deleted.
---@param path string
---@param data table?
---@return boolean
local function managed_checkout(path, data)
	if type(data) ~= "table" or type(data.src) ~= "string" or data.src == "" then
		return false
	end
	if not exists(path) or not git.is_repo(path) then
		return false
	end
	return origin_matches(path, data.src)
end

--- Copy remote-tracking refs from an existing checkout to its local clone. `git clone <existing>` maps local branches to
--- origin/*, so without this the swapped checkout keeps stale origin/<default> refs and the next offline update can
--- resolve an older revision.
---@param from string
---@param to string
local function copy_remote_refs(from, to)
	local res = git.run({ "for-each-ref", "--format=%(refname) %(objectname)", "refs/remotes/origin" }, { cwd = from })
	if res.code == 0 and res.stdout ~= "" then
		for line in vim.gsplit(res.stdout, "\n", { plain = true }) do
			local ref, sha = line:match("^(%S+)%s+(%x+)$")
			if ref and sha then
				git.ok({ "update-ref", ref, sha }, { cwd = to })
			end
		end
	end
	local head = git.run({ "symbolic-ref", "--quiet", "refs/remotes/origin/HEAD" }, { cwd = from })
	if head.code == 0 and head.stdout ~= "" then
		git.run({ "symbolic-ref", "refs/remotes/origin/HEAD", head.stdout }, { cwd = to })
	end
end

---@param entry table
---@param data table
---@param rev string
local function update_lock_entry(entry, data, rev)
	data.src = entry.src
	data.rev = rev
	data.version = entry.version and tostring(entry.version) or nil
	data.branch = entry.branch
	data.tag = entry.tag
	data.commit = entry.commit
	data.pin = entry.pin and true or nil
end

---@param entry table
---@param data table?
---@param rev string
---@return boolean
local function lock_entry_matches(entry, data, rev)
	if not data then
		return false
	end
	local want_version = entry.version and tostring(entry.version) or nil
	local want_pin = entry.pin and true or nil
	return data.src == entry.src
		and data.rev == rev
		and data.version == want_version
		and data.branch == entry.branch
		and data.tag == entry.tag
		and data.commit == entry.commit
		and data.pin == want_pin
end

--- Does the existing checkout HEAD satisfy the revision constraint declared in the spec? Used before repairing lock
--- metadata so sync never records a newly changed version/tag/commit/branch constraint that the checkout violates.
---@param entry table
---@param path string
---@param head string
---@return boolean
local function head_satisfies_constraint(entry, path, head)
	if not entry.commit and not entry.tag and not entry.version and not entry.branch then
		return true
	end
	local ok, satisfied = pcall(function()
		if entry.commit then
			return git.rev(path, entry.commit) == head
		elseif entry.tag then
			return git.rev(path, "refs/tags/" .. entry.tag) == head
		elseif entry.version then
			local res = git.run({ "tag", "--points-at", head }, { cwd = path })
			if res.code ~= 0 or res.stdout == "" then
				return false
			end
			local range = require("yap.internal.semver").to_semver_range(entry.version, nil, entry.id)
			return git.best_tag(vim.split(res.stdout, "\n"), range) ~= nil
		elseif entry.branch then
			return git.rev(path, "refs/remotes/origin/" .. entry.branch) == head
		end
		return true
	end)
	return ok and satisfied == true
end

---@param failures table[]
---@param id string
---@param fn function
local function pcall_write(failures, id, fn)
	local ok, err = pcall(fn)
	if not ok then
		failures[#failures + 1] = { id = id, err = tostring(err) }
		return false
	end
	return true
end

---@param root string
---@param broken? table<string, string>
---@param failures table[]
local function rebuild_manifest(root, broken, failures)
	local manifestlib = require("yap.internal.manifest")
	return pcall_write(failures, "manifest", function()
		manifestlib.rebuild(root, broken)
	end)
end

---@param path string
---@param lock table
---@param failures table[]
local function write_lock(path, lock, failures)
	return pcall_write(failures, "lockfile", function()
		locklib.write(path, lock)
	end)
end

---@param temp string
---@param name string
---@return boolean
local function module_in_temp(temp, name)
	if type(name) ~= "string" or name == "" or name:find("[^%w_%./%-]") then
		return false
	end
	local rel = name:gsub("%.", "/")
	if rel:find("//", 1, true) or rel:sub(1, 1) == "/" or rel:sub(-1) == "/" then
		return false
	end
	for segment in (rel .. "/"):gmatch("([^/]*)/") do
		if segment == "" or segment == "." or segment == ".." then
			return false
		end
	end
	for _, root in ipairs({ temp .. "/lua/", temp .. "/after/lua/" }) do
		if
			uv.fs_stat(root .. rel .. ".lua")
			or uv.fs_stat(root .. rel .. "/init.lua")
			or uv.fs_stat(root .. rel .. ".so")
			or uv.fs_stat(root .. rel .. ".dll")
		then
			return true
		end
	end
	return false
end

---@param temp string
---@param before table<string, any>
local function clear_temp_modules(temp, before)
	local changed = {}
	for name, value in pairs(package.loaded) do
		if before[name] ~= value and module_in_temp(temp, name) then
			changed[name] = true
		end
	end
	for name, value in pairs(before) do
		if package.loaded[name] ~= value and module_in_temp(temp, name) then
			changed[name] = true
		end
	end
	for name in pairs(changed) do
		package.loaded[name] = before[name]
	end
end

---@param entry table
---@param temp string Fresh checkout the build must run in.
---@param opts? table Installer options (exposes `offline` to build functions).
---@return boolean ok
---@return string? err
local function run_build(entry, temp, opts)
	-- Local checkouts are user-managed: compile warns when an explicit build is declared and the installer never runs
	-- builds for them. Managed plugins with build = nil auto-detect lazy.nvim's build.lua / build/init.lua in the fresh
	-- checkout; build = false (or an explicit empty list) disables that.
	if entry.local_plugin or entry.build == false then
		return true
	end
	local build_spec = entry.build
	if build_spec == nil then
		if uv.fs_stat(temp .. "/build.lua") then
			build_spec = "build.lua"
		elseif uv.fs_stat(temp .. "/build/init.lua") then
			build_spec = "build/init.lua"
		else
			return true
		end
	end
	local build = require("yap.internal.build")
	--- Source the temporary checkout's runtime files if a `:` build command is not defined yet. The plugin is not on
	--- 'runtimepath' under its final name during installation, so the command cannot exist on a fresh install.
	--- Sourcing plugin/ftdetect code can create commands, mappings, autocommands, globals or start jobs; those global
	--- side effects are intentional (a `:` build command may be defined by plugin/) and cannot be undone safely in
	--- general. We do restore 'runtimepath' and unload Lua modules resolved from the temporary checkout afterwards.
	local prepared = false
	local original_rtp = vim.o.runtimepath
	local function ensure_prepared()
		if prepared then
			return
		end
		prepared = true
		pathlib.prepend_rtp(temp)
		if vim.fn.isdirectory(temp .. "/after") == 1 then
			pathlib.append_rtp(temp .. "/after")
		end
		local escaped = pathlib.glob_escape(temp)
		for _, pattern in ipairs({ "/plugin/**/*.{lua,vim}", "/ftdetect/*.{lua,vim}" }) do
			for _, file in ipairs(vim.fn.glob(escaped .. pattern, true, true)) do
				pcall(pathlib.safe_source, file)
			end
		end
	end
	local loaded_before = {}
	for name, value in pairs(package.loaded) do
		loaded_before[name] = value
	end
	-- Match the plugin table lazy.nvim hands to build functions/files, with `dir` pointing at the temporary checkout.
	local lazy = entry.lazy
	if lazy == nil then
		lazy = entry.inline_dep == true or not entry.eager
	end
	local plugin_view = {
		name = entry.id,
		dir = temp,
		url = entry.src,
		lazy = lazy,
		opts = entry.opts,
		main = entry.main,
		pkg = entry.pkg,
		dev = entry.dev,
		dev_path = entry.dev_path,
		priority = entry.priority,
		branch = entry.branch,
		tag = entry.tag,
		commit = entry.commit,
		version = entry.version,
		pin = entry.pin,
		enabled = entry.enabled,
		cond = entry.cond,
		silent = entry.silent,
		after = entry.after,
		build = entry.build,
		offline = (opts and opts.offline) == true,
		module = entry.module,
		data = entry.data,
		config = entry.spec and entry.spec.config,
		init = entry.init,
		event = entry.spec and entry.spec.event,
		cmd = entry.spec and entry.spec.cmd,
		ft = entry.spec and entry.spec.ft,
		keys = entry.spec and entry.spec.keys,
		dependencies = entry.dependencies,
		spec = entry,
		prepare = ensure_prepared,
	}
	local sync_ok, ok, err = pcall(build.run_sync, build_spec, plugin_view)
	if not sync_ok then
		ok, err = false, ok
	end
	pcall(clear_temp_modules, temp, loaded_before)
	if prepared then
		vim.o.runtimepath = original_rtp
	end
	if not ok then
		return false, tostring(err)
	end
	return true
end

---@param names? string[]
---@return table<string, boolean>?
local function name_filter(names)
	if not names then
		return nil
	end
	local set = {}
	for _, name in ipairs(names) do
		set[name] = true
	end
	return set
end

--- Synchronize the on-disk state with the specifications: install missing plugins, repair lock metadata, move a
--- plugin when its eager/lazy placement changed, and remove stale temporary directories. Existing revisions are not
--- advanced here; use `update` for that.
---@param compiled table
---@param opts table
---@return table report
local function sync_impl(compiled, opts)
	opts = opts or {}
	local root = pack_dir(opts)
	local lock = locklib.read(lock_path(opts))
	-- A missing or unreadable lockfile reads as an empty table, so nothing can be pending a write before an entry is
	-- updated; the former `not exists(lock_path) and ...` could therefore never be true.
	local lock_dirty = false
	local manifestlib = require("yap.internal.manifest")
	local manifest_dirty = not exists(manifestlib.path(root))
	local registry = compiled.registry
	clean_temps(opts)

	local installs = {} ---@type table[]
	local existing = {} ---@type table[]
	local failures = {} ---@type table[]
	local relocations = {} ---@type table[]
	local reloc_by_id = {}

	local source_changed = {}
	for _, id in ipairs(ordered_ids(compiled)) do
		local entry = registry[id]
		if entry and not entry.local_plugin and active(compiled, id) then
			local path = M.install_path(entry, opts)
			local path_exists = exists(path)
			local data = lock.plugins[id]
			local installed = path_exists and git.is_repo(path)
			local changed = data ~= nil and data.src ~= entry.src
			local other = other_kind_path(entry, opts)
			local skip = false
			local check_path = path

			-- Never replace a plain (non-git) directory unless a lockfile entry proves yap installed it.
			if path_exists and not installed and data == nil then
				failures[#failures + 1] = { id = id, err = "install path exists and is not a yap-managed checkout" }
				skip = true
			end

			-- A lockless existing checkout can only be adopted when its origin matches the declared source.
			if not skip and installed and data == nil and not origin_matches(path, entry.src) then
				failures[#failures + 1] = {
					id = id,
					err = "existing checkout origin does not match declared source",
				}
				skip = true
			end

			-- A plugin that changed start/opt placement can be moved without a network round trip. Only move a
			-- checkout recorded in the lockfile whose origin still matches that entry; leave foreign directories
			-- alone. Defer the rename until after confirmation/validation so cancelling or failing leaves both
			-- directories and the manifest untouched.
			if not skip and not path_exists and exists(other) and not changed and git.is_repo(other) then
				if managed_checkout(other, data) then
					local reloc = { entry = entry, from = other, to = path }
					relocations[#relocations + 1] = reloc
					reloc_by_id[id] = reloc
					installed = true
					check_path = other
				else
					failures[#failures + 1] = {
						id = id,
						err = "install path exists at the other package kind and is not yap-managed",
					}
					skip = true
				end
			end

			if not skip then
				-- An existing partial/promisor checkout is a legacy install that cannot be locally cloned safely (and
				-- may already have missing working-tree files); reinstall it as a full clone at its locked revision.
				local partial = installed and data ~= nil and data.src == entry.src and git.is_partial(check_path)

				if changed then
					source_changed[id] = true
					installs[#installs + 1] = entry
				elseif not installed or partial then
					installs[#installs + 1] = entry
				else
					-- Existing install: check lock metadata against HEAD without reinstalling.
					existing[#existing + 1] = entry
				end
			end
		end
	end
	if #installs > 0 or #relocations > 0 then
		local confirm_entries = {}
		local ui_items = {}
		for _, entry in ipairs(installs) do
			confirm_entries[#confirm_entries + 1] = entry
			ui_items[#ui_items + 1] = { id = entry.id, src = entry.src, install = true }
		end
		for _, reloc in ipairs(relocations) do
			confirm_entries[#confirm_entries + 1] = reloc.entry
			ui_items[#ui_items + 1] = {
				id = reloc.entry.id,
				relocate = { from = reloc.from, to = reloc.to },
			}
		end
		local action
		if #installs > 0 and #relocations > 0 then
			action = ("Install %d plugin(s) and relocate %d"):format(#installs, #relocations)
		elseif #installs > 0 then
			action = ("Install %d plugin(s)"):format(#installs)
		else
			action = ("Relocate %d plugin(s)"):format(#relocations)
		end
		if not confirm(confirm_entries, action, opts, { items = ui_items, failures = failures }) then
			return { installed = {}, repaired = {}, failed = {}, cancelled = true }
		end
	end

	table.sort(installs, function(a, b)
		return a.id < b.id
	end)
	local prep_results = {}
	if #installs > 0 then
		git.version()
		local tasks = {}
		for i, entry in ipairs(installs) do
			local data = lock.plugins[entry.id] or {}
			local locked_rev = (not source_changed[entry.id] and data.src == entry.src) and data.rev or nil
			tasks[i] = function()
				progress(("yap: installing %s"):format(entry.id))
				local ok, prep = pcall(prepare, entry, opts, { locked_rev = locked_rev, offline = opts.offline })
				prep_results[i] = { ok = ok, res = prep }
			end
		end
		git.run_parallel(tasks)
	end

	local installed = {}
	for i, entry in ipairs(installs) do
		local r = prep_results[i]
		if not r then
			failures[#failures + 1] = { id = entry.id, err = "preparation did not complete" }
		elseif r.ok then
			local prep = r.res
			local build_ok, built, build_err = pcall(run_build, entry, prep.temp, opts)
			if build_ok and built then
				local swap_ok, swap_err = pcall(swap, prep.temp, M.install_path(entry, opts))
				if swap_ok then
					local reloc = reloc_by_id[entry.id]
					if reloc and exists(reloc.from) then
						rm(reloc.from)
					end
					if source_changed[entry.id] then
						local other = other_kind_path(entry, opts)
						local old_data = lock.plugins[entry.id]
						if managed_checkout(other, old_data) then
							rm(other)
						end
					end
					local data = lock.plugins[entry.id] or {}
					update_lock_entry(entry, data, prep.rev)
					lock.plugins[entry.id] = data
					lock_dirty = true
					manifest_dirty = true
					installed[#installed + 1] = entry.id
				else
					rm(prep.temp)
					failures[#failures + 1] = { id = entry.id, err = tostring(swap_err) }
				end
			else
				rm(prep.temp)
				failures[#failures + 1] = {
					id = entry.id,
					err = "build failed: " .. tostring(build_ok and build_err or built),
				}
			end
		else
			failures[#failures + 1] = { id = entry.id, err = tostring(r.res) }
		end
	end

	-- Verify existing installs and repair lock metadata only when missing or stale. A checkout whose HEAD differs
	-- from its locked revision is a mismatch (update is responsible for advancing it), and a newly changed
	-- version/tag/commit/branch constraint is recorded only if HEAD actually satisfies it.
	local repaired = {}
	local broken
	for _, entry in ipairs(existing) do
		local reloc = reloc_by_id[entry.id]
		local path = reloc and reloc.from or M.install_path(entry, opts)
		local ok, head = pcall(git.head, path)
		if ok and head then
			local data = lock.plugins[entry.id]
			local entry_failed = false
			if not lock_entry_matches(entry, data, head) then
				if data and data.rev and data.rev ~= head then
					entry_failed = true
					failures[#failures + 1] = {
						id = entry.id,
						err = ("lock mismatch: checkout HEAD %s does not match locked revision %s"):format(
							head:sub(1, 8),
							data.rev:sub(1, 8)
						),
					}
				elseif not head_satisfies_constraint(entry, path, head) then
					entry_failed = true
					failures[#failures + 1] = {
						id = entry.id,
						err = ("checkout HEAD %s does not satisfy the declared revision constraint"):format(head:sub(1, 8)),
					}
				else
					data = data or {}
					update_lock_entry(entry, data, head)
					lock.plugins[entry.id] = data
					lock_dirty = true
					manifest_dirty = true
					repaired[#repaired + 1] = entry.id
				end
			end
			if reloc and not entry_failed then
				pcall(vim.fn.mkdir, vim.fs.dirname(reloc.to), "p")
				local moved, move_err = uv.fs_rename(reloc.from, reloc.to)
				if moved then
					manifest_dirty = true
				else
					failures[#failures + 1] = {
						id = entry.id,
						err = ("move failed: %s"):format(tostring(move_err)),
					}
				end
			end
		else
			broken = broken or {}
			broken[entry.id] = tostring(head)
			manifest_dirty = true
			failures[#failures + 1] = { id = entry.id, err = tostring(head) }
		end
	end

	if manifest_dirty then
		rebuild_manifest(root, broken, failures)
	end
	if lock_dirty then
		write_lock(lock_path(opts), lock, failures)
	end
	if #installed > 0 then
		require("yap.internal.diag").info(("installed %d plugin(s)"):format(#installed))
	end
	for _, f in ipairs(failures) do
		require("yap.internal.diag").warn(("install failed for %s: %s"):format(f.id, f.err))
	end
	return { installed = installed, repaired = repaired, failed = failures }
end

--- Update plugins. Preparation is done in parallel first (fetch + resolve, plus temporary checkout only when a revision
--- changed); the old directories are replaced only after the user confirms (or immediately with `force`).
--- `target = "lockfile"` pins to the recorded revision, which is how you revert an update.
---@param compiled table
---@param names string[]?
---@param opts table
---@return table report
local function update_impl(compiled, names, opts)
	opts = opts or {}
	local root = pack_dir(opts)
	local filter = name_filter(names)
	local lock = locklib.read(lock_path(opts))
	local manifestlib = require("yap.internal.manifest")
	local registry = compiled.registry
	local selflib = require("yap.internal.self")
	local lock_dirty = false
	local manifest_dirty = false
	clean_temps(opts)
	-- yap itself, when installed as a git clone, is updated in place alongside the plugins only when the caller opts in
	-- with `self = true` (default off). Skipped for `target = "lockfile"`: a revert run must not advance anything.
	local self_entry = opts.self == true and opts.target ~= "lockfile" and selflib.detect(opts) or nil
	if filter then
		local unknown = {}
		for id in pairs(filter) do
			if not registry[id] and not (self_entry and id == "yap") then
				unknown[#unknown + 1] = id
			end
		end
		if #unknown > 0 then
			table.sort(unknown)
			error("yap.update: unknown plugin(s): " .. table.concat(unknown, ", "), 0)
		end
	end

	local candidates = {} ---@type table[]
	local unchanged = {}
	for _, id in ipairs(ordered_ids(compiled)) do
		local entry = registry[id]
		if entry and not entry.local_plugin and active(compiled, id) and (not filter or filter[id]) then
			if entry.pin and not opts.force_pin then
				unchanged[#unchanged + 1] = id
			else
				candidates[#candidates + 1] = entry
			end
		end
	end

	local results = {}
	local self_result ---@type table?
	local pending_relocs = {}
	local tasks = {}
	if #candidates > 0 or (self_entry and (not filter or filter["yap"])) then
		git.version()
	end
	if #candidates > 0 then
		for i, entry in ipairs(candidates) do
			local id = entry.id
			local data = lock.plugins[id] or {}
			local locked
			local missing_lock = false
			if opts.target == "lockfile" then
				locked = data.rev
				if not locked then
					missing_lock = true
				end
			end
			local path = M.install_path(entry, opts)
			local other = other_kind_path(entry, opts)
			local path_exists = exists(path)
			local is_installed = path_exists and git.is_repo(path)
			local check_path = path
			local fail_err
			if path_exists and not is_installed and data.src == nil then
				fail_err = "install path exists and is not a yap-managed checkout"
			end
			if not fail_err and not is_installed and exists(other) and git.is_repo(other) then
				if data.src == entry.src and managed_checkout(other, data) then
					-- Defer the move until after validation and confirmation; operations below use the old location.
					pending_relocs[id] = { entry = entry, from = other, to = path }
					is_installed = true
					check_path = other
				elseif data.src == nil then
					fail_err = "install path exists at the other package kind and is not yap-managed"
				end
			end
			if not fail_err and is_installed and data.src == nil and not origin_matches(check_path, entry.src) then
				fail_err = "existing checkout origin does not match declared source"
			end
			local source_switched = is_installed and data.src ~= nil and data.src ~= entry.src
			-- Legacy partial checkouts are always replaced by a fresh full clone, even at the same revision.
			local partial = is_installed and git.is_partial(check_path)

			tasks[i] = function()
				if fail_err then
					results[i] = { kind = "fail", err = fail_err }
					return
				end
				if missing_lock then
					results[i] = { kind = "fail", err = ("plugin %s has no lockfile revision to revert to"):format(id) }
					return
				end
				if not is_installed or source_switched then
					local ok, prep = pcall(prepare, entry, opts, { offline = opts.offline, locked_rev = locked })
					if ok then
						results[i] = {
							kind = "change",
							entry = entry,
							temp = prep.temp,
							new_rev = prep.rev,
							label = prep.label,
							install = not is_installed,
							old_rev = source_switched and select(2, pcall(git.head, check_path)) or nil,
						}
					else
						results[i] = { kind = "fail", err = tostring(prep) }
					end
					return
				end

				local ok, res_or_err = pcall(function()
					if not opts.offline then
						progress(("yap: fetching %s"):format(id))
						git.fetch(check_path)
					end
					local old_rev = git.head(check_path)
					local new_rev, label = git.resolve(entry, check_path, { locked_rev = locked })
					if new_rev == old_rev and not partial then
						-- Explicit updates verify the existing working tree; a checkout with missing/corrupt tracked files
						-- falls through to a fresh local clone/checkout repair. No-op sync stays verification-free.
						if pcall(git.verify, check_path) then
							return { kind = "unchanged", old_rev = old_rev }
						end
					end
					if partial and opts.offline then
						error(("plugin %s is a partial checkout and needs an online reinstall"):format(id), 0)
					end
					local temp = temp_path(entry, opts)
					rm(temp)
					local clone_ok, clone_err = pcall(function()
						git.clone(entry.src, temp, { existing = check_path })
						copy_remote_refs(check_path, temp)
						git.checkout(temp, new_rev)
					end)
					if not clone_ok then
						rm(temp)
						error(clone_err, 0)
					end
					return {
						kind = "change",
						entry = entry,
						temp = temp,
						old_rev = old_rev,
						new_rev = new_rev,
						label = label,
					}
				end)
				if ok then
					results[i] = res_or_err
				else
					if res_or_err and tostring(res_or_err):find("no tag matches") then
						progress(("yap: skipping %s (%s)"):format(id, tostring(res_or_err)))
					end
					results[i] = { kind = "fail", err = tostring(res_or_err) }
				end
			end
		end
	end
	if self_entry and (not filter or filter["yap"]) then
		tasks[#tasks + 1] = function()
			progress("yap: checking yap itself")
			-- A failed self-check must not abort the plugin updates running in the same pool.
			local ok, res = pcall(selflib.check, self_entry.dir, opts)
			self_result = ok and res or { state = "failed", err = tostring(res) }
		end
	end
	if #tasks > 0 then
		git.run_parallel(tasks)
	end
	if self_result and self_result.state == "failed" then
		require("yap.internal.diag").warn(("yap self-update check failed: %s"):format(tostring(self_result.err)))
	end

	local changes = {} ---@type table[]
	local failures = {} ---@type table[]
	local unchanged_relocs = {} ---@type table[]
	for i, entry in ipairs(candidates) do
		local r = results[i]
		if not r then
			failures[#failures + 1] = { id = entry.id, err = "preparation did not complete" }
		elseif r.kind == "unchanged" then
			unchanged[#unchanged + 1] = entry.id
			local data = lock.plugins[entry.id]
			local reloc = pending_relocs[entry.id]
			if not lock_entry_matches(entry, data, r.old_rev) then
				data = data or {}
				update_lock_entry(entry, data, r.old_rev)
				lock.plugins[entry.id] = data
				lock_dirty = true
				if not reloc then
					manifest_dirty = true
				end
			end
			if reloc then
				unchanged_relocs[#unchanged_relocs + 1] = { id = entry.id, reloc = reloc }
			end
		elseif r.kind == "change" then
			changes[#changes + 1] = r
		else
			failures[#failures + 1] = { id = entry.id, err = r.err }
		end
	end

	local function apply_unchanged_relocs()
		for _, item in ipairs(unchanged_relocs) do
			local reloc = item.reloc
			pcall(vim.fn.mkdir, vim.fs.dirname(reloc.to), "p")
			local moved, move_err = uv.fs_rename(reloc.from, reloc.to)
			if moved then
				manifest_dirty = true
			else
				failures[#failures + 1] = {
					id = item.id,
					err = ("move failed: %s"):format(tostring(move_err)),
				}
			end
		end
	end

	local self_change = self_result ~= nil and self_result.state == "update-available" and self_result or nil
	local self_report = self_result

	if #changes == 0 and not self_change then
		apply_unchanged_relocs()
		if manifest_dirty or not exists(manifestlib.path(root)) then
			rebuild_manifest(root, nil, failures)
		end
		if lock_dirty then
			write_lock(lock_path(opts), lock, failures)
		end
		for _, f in ipairs(failures) do
			require("yap.internal.diag").warn(("update failed for %s: %s"):format(f.id, f.err))
		end
		return { updated = {}, unchanged = unchanged, failed = failures, installed = {}, self = self_report }
	end

	local wants_confirm = opts.confirm == true or (opts.confirm_ui == true and opts.confirm ~= false)
	if opts.force ~= true and wants_confirm then
		local action = "Update"
		for _, c in ipairs(changes) do
			if not c.install then
				action = "Update"
				break
			end
			action = "Install"
		end
		local items = vim.tbl_map(function(c)
			return { id = c.entry.id, old_rev = c.old_rev, new_rev = c.new_rev }
		end, changes)
		local ui_items = {}
		for i, c in ipairs(changes) do
			ui_items[i] = {
				id = c.entry.id,
				old_rev = c.old_rev,
				new_rev = c.new_rev,
				label = c.label,
				src = c.entry.src,
				install = c.install,
			}
		end
		if self_change then
			items[#items + 1] = { id = "yap (itself)", old_rev = self_change.old, new_rev = self_change.new }
			ui_items[#ui_items + 1] = {
				id = "yap (itself)",
				old_rev = self_change.old,
				new_rev = self_change.new,
				self_update = true,
			}
		end
		local ok = confirm(
			items,
			("%s %d plugin(s)"):format(action, #items),
			vim.tbl_extend("force", opts, { confirm = true }),
			{ items = ui_items, failures = failures }
		)
		if not ok then
			for _, c in ipairs(changes) do
				rm(c.temp)
			end
			if manifest_dirty or not exists(manifestlib.path(root)) then
				rebuild_manifest(root, nil, failures)
			end
			if lock_dirty then
				write_lock(lock_path(opts), lock, failures)
			end
			for _, f in ipairs(failures) do
				require("yap.internal.diag").warn(("update failed for %s: %s"):format(f.id, f.err))
			end
			return {
				updated = {},
				unchanged = unchanged,
				failed = failures,
				installed = {},
				cancelled = true,
				self = self_report and { state = "cancelled" } or nil,
			}
		end
	end

	local updated = {}
	local installed = {}
	local dirty = false
	for _, c in ipairs(changes) do
		local built, build_err = run_build(c.entry, c.temp, opts)
		if not built then
			failures[#failures + 1] = { id = c.entry.id, err = "build failed: " .. tostring(build_err) }
			rm(c.temp)
		else
			local path = M.install_path(c.entry, opts)
			local reloc = pending_relocs[c.entry.id]
			local old_data = lock.plugins[c.entry.id]
			local ok, err = pcall(function()
				swap(c.temp, path)
				if reloc and exists(reloc.from) then
					rm(reloc.from)
				end
				if old_data and old_data.src ~= nil and old_data.src ~= c.entry.src then
					local other = other_kind_path(c.entry, opts)
					if managed_checkout(other, old_data) then
						rm(other)
					end
				end
				local data = lock.plugins[c.entry.id] or {}
				update_lock_entry(c.entry, data, c.new_rev)
				lock.plugins[c.entry.id] = data
			end)
			if ok then
				dirty = true
				manifest_dirty = true
				if c.install then
					installed[#installed + 1] = c.entry.id
				else
					updated[#updated + 1] = { id = c.entry.id, rev = c.new_rev, label = c.label }
				end
			else
				failures[#failures + 1] = { id = c.entry.id, err = tostring(err) }
				rm(c.temp)
			end
		end
	end

	apply_unchanged_relocs()

	if self_change then
		local ok, old_or_err, new =
			pcall(selflib.apply, self_entry.dir, self_change.branch, self_change.old, self_change.new)
		if ok then
			self_report = { state = "updated", old = old_or_err, new = new }
			require("yap.internal.diag").info(
				("yap updated itself %s..%s; restart Neovim to apply"):format(
					tostring(old_or_err):sub(1, 8),
					tostring(new):sub(1, 8)
				)
			)
		else
			self_report = { state = "failed", err = tostring(old_or_err) }
			require("yap.internal.diag").warn(("yap self-update failed: %s"):format(tostring(old_or_err)))
		end
	end

	if dirty or manifest_dirty or not exists(manifestlib.path(root)) then
		rebuild_manifest(root, nil, failures)
	end
	if dirty or lock_dirty then
		write_lock(lock_path(opts), lock, failures)
	end
	for _, f in ipairs(failures) do
		require("yap.internal.diag").warn(("update failed for %s: %s"):format(f.id, f.err))
	end
	if #installed > 0 then
		require("yap.internal.diag").info(("installed %d plugin(s)"):format(#installed))
	end
	if #updated > 0 then
		require("yap.internal.diag").info(("updated %d plugin(s)"):format(#updated))
	end
	return { updated = updated, unchanged = unchanged, failed = failures, installed = installed, self = self_report }
end

--- Remove managed plugins that are no longer declared. Only lockfile entries are eligible; arbitrary directories under
--- the yap package root are never touched.
---@param compiled table
---@param opts table
---@return table report
local function clean_impl(compiled, opts)
	opts = opts or {}
	local root = pack_dir(opts)
	local lock = locklib.read(lock_path(opts))
	local wanted = {}
	for id, entry in pairs(compiled.registry) do
		if not entry.local_plugin then
			wanted[id] = true
		end
	end

	local candidates = {}
	for id in pairs(lock.plugins) do
		if not wanted[id] then
			candidates[#candidates + 1] = id
		end
	end
	table.sort(candidates)

	if opts.dry_run then
		return { removed = {}, would_remove = candidates, failed = {}, dry_run = true }
	end

	local removed = {}
	local failures = {}
	for _, id in ipairs(candidates) do
		local entry = { id = id, pack_kind = "start" }
		for _, kind in ipairs({ "start", "opt" }) do
			entry.pack_kind = kind
			local path = M.install_path(entry, opts)
			if exists(path) then
				rm(path)
			end
		end
		lock.plugins[id] = nil
		removed[#removed + 1] = id
	end
	if #removed > 0 then
		write_lock(lock_path(opts), lock, failures)
		rebuild_manifest(root, nil, failures)
	end
	for _, f in ipairs(failures) do
		require("yap.internal.diag").warn(("clean failed for %s: %s"):format(f.id, f.err))
	end
	return { removed = removed, failed = failures }
end

---@param dir string
---@return { name: string, path: string, type: string? }[]
local function scan_package_dir(dir)
	local entries = {}
	local handle = uv.fs_scandir(dir)
	if not handle then
		return entries
	end
	while true do
		local name, t = uv.fs_scandir_next(handle)
		if not name then
			break
		end
		local full = vim.fs.joinpath(dir, name)
		if t == nil then
			local st = uv.fs_stat(full)
			t = st and st.type or nil
		end
		entries[#entries + 1] = { name = name, path = full, type = t }
	end
	return entries
end

--- Serialize mutating installer work under the pack root's advisory operation lock; read-only status never locks.
---@param compiled table
---@param opts table
---@return table report
function M.sync(compiled, opts)
	opts = opts or {}
	return oplock.with_lock(pack_dir(opts), op_lock_opts(opts), function()
		return sync_impl(compiled, opts)
	end)
end

---@param compiled table
---@param names string[]?
---@param opts table
---@return table report
function M.update(compiled, names, opts)
	opts = opts or {}
	return oplock.with_lock(pack_dir(opts), op_lock_opts(opts), function()
		return update_impl(compiled, names, opts)
	end)
end

---@param compiled table
---@param opts table
---@return table report
function M.clean(compiled, opts)
	opts = opts or {}
	return oplock.with_lock(pack_dir(opts), op_lock_opts(opts), function()
		return clean_impl(compiled, opts)
	end)
end

--- Structured status: no network, no git fetch. `mismatch` means the checkout's HEAD differs from the locked revision.
---@param compiled table
---@param opts table
---@return table
function M.status(compiled, opts)
	local root = pack_dir(opts)
	local lockfile = lock_path(opts)
	local lock = locklib.read(lockfile)
	local plugins = {}
	local missing, mismatch, unmanaged, errors = {}, {}, {}, {}
	local wanted = {}
	local warnings = {}

	for _, id in ipairs(ordered_ids(compiled)) do
		local entry = compiled.registry[id]
		if entry and not entry.local_plugin then
			wanted[id] = true
			local path = M.install_path(entry, opts)
			local data = lock.plugins[id]
			local info = {
				id = id,
				src = entry.src,
				dir = path,
				lazy = not entry.eager,
				kind = entry.pack_kind,
				installed = exists(path),
			}
			if info.installed then
				local is_repo = git.is_repo(path)
				local ok, head = false, nil
				if is_repo then
					ok, head = pcall(git.head, path)
				end
				info.rev = ok and head or nil
				info.locked_rev = data and data.rev or nil
				info.state = "ok"
				if not is_repo or not ok then
					-- A directory that exists but is not a readable git checkout (foreign dir, interrupted install,
					-- deleted objects). Avoid letting git walk up into an enclosing repository.
					info.state = "error"
					info.error = not is_repo and "not a git checkout" or tostring(head)
					errors[#errors + 1] = id
				elseif not data then
					info.state = "unmanaged"
					unmanaged[#unmanaged + 1] = id
				elseif data.src ~= entry.src then
					info.state = "mismatch"
					info.error = ("lock source %s does not match declared source %s"):format(
						tostring(data.src),
						tostring(entry.src)
					)
					mismatch[#mismatch + 1] = id
				elseif info.locked_rev and info.rev and info.locked_rev ~= info.rev then
					info.state = "mismatch"
					mismatch[#mismatch + 1] = id
				elseif not info.locked_rev then
					info.state = "unlocked"
					unmanaged[#unmanaged + 1] = id
				end
			else
				info.state = "missing"
				missing[#missing + 1] = id
			end
			plugins[#plugins + 1] = info
		elseif entry then
			local installed = exists(entry.dir)
			if not installed then
				missing[#missing + 1] = id
			end
			plugins[#plugins + 1] = {
				id = id,
				src = entry.src,
				dir = entry.dir,
				lazy = not entry.eager,
				kind = "local",
				installed = installed,
				state = installed and "local" or "missing",
			}
		end
	end

	local stale = {}
	for id, data in pairs(lock.plugins) do
		if not wanted[id] then
			stale[#stale + 1] = { id = id, src = data.src, rev = data.rev }
		end
	end
	table.sort(stale, function(a, b)
		return a.id < b.id
	end)

	local manifestlib = require("yap.internal.manifest")
	local manifest_path = manifestlib.path(root)
	local manifest
	if not exists(manifest_path) then
		warnings[#warnings + 1] = {
			kind = "manifest-missing",
			path = manifest_path,
			message = "manifest is missing; run :YapSync to rebuild it",
		}
	else
		manifest = manifestlib.read(root)
		if not manifest then
			warnings[#warnings + 1] = {
				kind = "manifest-invalid",
				path = manifest_path,
				message = "manifest is invalid or unreadable",
			}
		end
	end

	local actual = {}
	local dir_warnings = {}
	for _, kind in ipairs({ "start", "opt" }) do
		local dir = vim.fs.joinpath(root, kind)
		for _, item in ipairs(scan_package_dir(dir)) do
			local base, tag = atomic.parse_temp_name(item.name)
			if base then
				dir_warnings[#dir_warnings + 1] = {
					kind = tag == "tmp" and "temp-leftover" or "backup-leftover",
					id = base,
					path = item.path,
					message = tag == "tmp" and ("leftover temporary directory for %s"):format(base)
						or ("leftover backup directory for %s"):format(base),
				}
			elseif item.type == "directory" or item.type == "link" then
				actual[item.name] = item.path
				if not lock.plugins[item.name] and not wanted[item.name] then
					dir_warnings[#dir_warnings + 1] = {
						kind = "orphan-dir",
						id = item.name,
						path = item.path,
						message = ("package directory %s is neither declared nor recorded in the lockfile"):format(item.name),
					}
				end
			end
		end
	end
	table.sort(dir_warnings, function(a, b)
		if a.kind ~= b.kind then
			return a.kind < b.kind
		end
		return a.path < b.path
	end)
	vim.list_extend(warnings, dir_warnings)

	if manifest then
		local manifest_plugins = manifest.plugins or {}
		local missing_entries = {}
		for id in pairs(actual) do
			if not manifest_plugins[id] then
				missing_entries[#missing_entries + 1] = id
			end
		end
		table.sort(missing_entries)
		for _, id in ipairs(missing_entries) do
			warnings[#warnings + 1] = {
				kind = "manifest-stale",
				id = id,
				path = actual[id],
				message = ("installed plugin %s is missing from the manifest"):format(id),
			}
		end
		local absent_entries = {}
		for id, entry in pairs(manifest_plugins) do
			if not actual[id] then
				absent_entries[#absent_entries + 1] = { id = id, kind = entry.kind or "start" }
			end
		end
		table.sort(absent_entries, function(a, b)
			return a.id < b.id
		end)
		for _, item in ipairs(absent_entries) do
			local kind = item.kind == "opt" and "opt" or "start"
			warnings[#warnings + 1] = {
				kind = "manifest-stale",
				id = item.id,
				path = vim.fs.joinpath(root, kind, item.id),
				message = ("manifest lists %s but its package directory is absent"):format(item.id),
			}
		end
	end

	-- yap itself as an ordinary checkout: report (offline) by default so `:YapStatus` shows whether an update is pending.
	-- Read-only, so this stays on unless the caller explicitly disables it with `self = false`.
	local selflib = require("yap.internal.self")
	local self_entry = opts.self ~= false and selflib.detect(opts) or nil
	local self_state
	if self_entry then
		local ok, res = pcall(selflib.state, self_entry.dir)
		self_state = ok and res or { id = "yap", dir = self_entry.dir, state = "error", error = tostring(res) }
	end

	return {
		pack_dir = root,
		lock_path = lockfile,
		plugins = plugins,
		missing = missing,
		mismatch = mismatch,
		unmanaged = unmanaged,
		errors = errors,
		stale = stale,
		warnings = warnings,
		self = self_state,
		summary = {
			total = #plugins,
			installed = #vim.tbl_filter(function(p)
				return p.installed
			end, plugins),
			missing = #missing,
			mismatch = #mismatch,
			errors = #errors,
			stale = #stale,
			warnings = #warnings,
		},
	}
end

return M
