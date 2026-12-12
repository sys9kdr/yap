--- Transactional installer. Every clone/checkout happens in a temporary sibling directory; the final package directory
--- is replaced with a rename only after the new checkout is complete. A failed update therefore leaves the previous
--- installation untouched.
local git = require("yap.git")
local locklib = require("yap.lock")

local uv = vim.uv or vim.loop
local M = {}

local tmp_counter = 0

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

---@param entry table
---@param opts table
---@return string
function M.install_path(entry, opts)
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
	vim.fs.rm(path, { recursive = true, force = true })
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
---@return boolean
local function confirm(entries, action, opts)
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

--- Remove only yap's own temporary/backup directories.
---@param opts table
local function clean_temps(opts)
	for _, kind in ipairs({ "start", "opt" }) do
		local dir = vim.fs.joinpath(pack_dir(opts), kind)
		local handle = uv.fs_scandir(dir)
		if handle then
			while true do
				local name = uv.fs_scandir_next(handle)
				if not name then
					break
				end
				if name:find("%.yap%-tmp%-") or name:find("%.yap%-old%-") then
					rm(vim.fs.joinpath(dir, name))
				end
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
			git.clone(entry.src, temp)
			rev, label = git.resolve(entry, temp, { locked_rev = o.locked_rev })
		end
		git.checkout(temp, rev)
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
	if entry.pin then
		data.pin = true
	end
end

---@param entry table
---@param temp string Fresh checkout the build must run in.
---@return boolean ok
---@return string? err
local function run_build(entry, temp)
	if not entry.build then
		return true
	end
	local build = require("yap.internal.build")
	--- Source the temporary checkout's runtime files if a `:` build command is not defined yet. The plugin is not on
	--- 'runtimepath' under its final name during installation, so the command cannot exist on a fresh install.
	local prepared = false
	local function ensure_prepared()
		if prepared then
			return
		end
		prepared = true
		vim.opt.rtp:prepend(temp)
		if vim.fn.isdirectory(temp .. "/after") == 1 then
			vim.opt.rtp:append(temp .. "/after")
		end
		for _, pattern in ipairs({ "/plugin/**/*.{lua,vim}", "/ftdetect/*.{lua,vim}" }) do
			local escaped = temp:gsub("[\\%[%]{}*?]", "\\%0")
			for _, file in ipairs(vim.fn.glob(escaped .. pattern, true, true)) do
				pcall(vim.cmd.source, file)
			end
		end
	end
	local ok, err = build.run_sync(entry.build, {
		name = entry.id,
		dir = temp,
		spec = entry,
		prepare = ensure_prepared,
	})
	if prepared then
		local keep = {}
		for _, p in ipairs(vim.opt.rtp:get()) do
			if p ~= temp and p ~= temp .. "/after" then
				keep[#keep + 1] = p
			end
		end
		vim.opt.rtp = keep
	end
	if not ok then
		return false, tostring(err)
	end
	return true
end

---@param entry table
---@param opts table
---@return boolean installed
local function installed_entry(entry, opts)
	local path = M.install_path(entry, opts)
	if not exists(path) then
		return false
	end
	return git.is_repo(path)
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
function M.sync(compiled, opts)
	opts = opts or {}
	local lock = locklib.read(opts.lock_path)
	local registry = compiled.registry
	clean_temps(opts)

	local installs = {} ---@type table[]
	local repairs = {} ---@type table[]
	local failures = {} ---@type table[]

	local source_changed = {}
	for _, id in ipairs(compiled.order or {}) do
		local entry = registry[id]
		if entry and not entry.local_plugin and active(compiled, id) then
			local path = M.install_path(entry, opts)
			local data = lock.plugins[id]
			local installed = installed_entry(entry, opts)
			-- A matching lock entry is the record that this checkout came from this source. Trust it here: probing
			-- the remote would add a Git subprocess per plugin to every no-op sync, and a checkout whose origin was
			-- rewritten behind yap's back is what update()'s source-change path handles.
			local changed = data ~= nil and data.src ~= entry.src
			local other = other_kind_path(entry, opts)

			-- A plugin that changed start/opt placement can be moved without a network round trip. Only when its
			-- source did not change: a stale checkout of another repository is not a valid install of this spec.
			if not exists(path) and exists(other) and not changed and git.is_repo(other) then
				vim.fn.mkdir(vim.fs.dirname(path), "p")
				local ok, err = uv.fs_rename(other, path)
				if not ok then
					failures[#failures + 1] = { id = id, err = ("move failed: %s"):format(tostring(err)) }
				end
				installed = installed_entry(entry, opts)
			end

			if changed then
				source_changed[id] = true
				installs[#installs + 1] = entry
			elseif not installed then
				installs[#installs + 1] = entry
			else
				-- Existing install: repair missing lock metadata from its own HEAD; never reinstall just for metadata.
				repairs[#repairs + 1] = entry
			end
		end
	end
	if #installs > 0 and not confirm(installs, ("Install %d plugin(s)"):format(#installs), opts) then
		return { installed = {}, repaired = {}, failed = {}, cancelled = true }
	end

	table.sort(installs, function(a, b)
		return a.id < b.id
	end)
	local installed = {}
	for _, entry in ipairs(installs) do
		local data = lock.plugins[entry.id] or {}
		local locked_rev = (not source_changed[entry.id] and data.src == entry.src) and data.rev or nil
		progress(("yap: installing %s"):format(entry.id))
		local ok, prep = pcall(prepare, entry, opts, { locked_rev = locked_rev })
		if ok then
			local built, build_err = run_build(entry, prep.temp)
			if built then
				swap(prep.temp, M.install_path(entry, opts))
				update_lock_entry(entry, data, prep.rev)
				lock.plugins[entry.id] = data
				installed[#installed + 1] = entry.id
			else
				rm(prep.temp)
				failures[#failures + 1] = { id = entry.id, err = "build failed: " .. tostring(build_err) }
			end
		else
			failures[#failures + 1] = { id = entry.id, err = tostring(prep) }
		end
	end

	-- Repair metadata for existing installs without touching their files.
	for _, entry in ipairs(repairs) do
		if installed_entry(entry, opts) then
			local data = lock.plugins[entry.id] or {}
			local path = M.install_path(entry, opts)
			local ok, head = pcall(git.head, path)
			if ok and head then
				update_lock_entry(entry, data, head)
				lock.plugins[entry.id] = data
			else
				failures[#failures + 1] = { id = entry.id, err = tostring(head) }
			end
		end
	end

	locklib.write(opts.lock_path, lock)
	if #installed > 0 then
		require("yap.internal.diag").info(("installed %d plugin(s)"):format(#installed))
	end
	for _, f in ipairs(failures) do
		require("yap.internal.diag").warn(("install failed for %s: %s"):format(f.id, f.err))
	end
	return { installed = installed, repaired = vim.tbl_map(function(e)
		return e.id
	end, repairs), failed = failures }
end

--- Update plugins. Preparation is done for every plugin first (fetch + temporary checkout); the old directories are
--- replaced only after the user confirms (or immediately with `force`). `target = "lockfile"` pins to the recorded
--- revision, which is how you revert an update.
---@param compiled table
---@param names string[]?
---@param opts table
---@return table report
function M.update(compiled, names, opts)
	opts = opts or {}
	local filter = name_filter(names)
	local lock = locklib.read(opts.lock_path)
	local registry = compiled.registry
	if filter then
		local unknown = {}
		for id in pairs(filter) do
			if not registry[id] then
				unknown[#unknown + 1] = id
			end
		end
		if #unknown > 0 then
			table.sort(unknown)
			error("yap.update: unknown plugin(s): " .. table.concat(unknown, ", "), 0)
		end
	end
	local changes = {} ---@type table[]
	local unchanged = {}
	local failures = {} ---@type table[]

	for _, id in ipairs(compiled.order or {}) do
		local entry = registry[id]
		if entry and not entry.local_plugin and active(compiled, id) and (not filter or filter[id]) then
			if entry.pin and not opts.force_pin then
				unchanged[#unchanged + 1] = id
			else
				local path = M.install_path(entry, opts)
				local data = lock.plugins[id] or {}
				local function locked_rev()
					local locked = opts.target == "lockfile" and data.rev or nil
					if opts.target == "lockfile" and not locked then
						error(("plugin %s has no lockfile revision to revert to"):format(id), 0)
					end
					return locked
				end
				if not installed_entry(entry, opts) then
					-- Not installed: update is often the first command on a fresh machine, so install it at the declared
					-- constraint (or the lockfile revision when reverting) instead of reporting it as unchanged.
					local ok, prep = pcall(function()
						return prepare(entry, opts, { offline = opts.offline, locked_rev = locked_rev() })
					end)
					if ok then
						changes[#changes + 1] = {
							entry = entry,
							temp = prep.temp,
							new_rev = prep.rev,
							label = prep.label,
							install = true,
						}
					else
						failures[#failures + 1] = { id = id, err = tostring(prep) }
					end
				else
					local ok, err = pcall(function()
						if data.src ~= entry.src then
							-- Switching sources: point the existing checkout at the new remote, then resolve from a clone.
							git.ok({ "remote", "set-url", "origin", entry.src }, { cwd = path })
						end
						if not opts.offline then
							progress(("yap: fetching %s"):format(id))
							git.fetch(path)
						end
						local old_rev = git.head(path)
						local prep = prepare(entry, opts, {
							existing = path,
							offline = opts.offline,
							locked_rev = locked_rev(),
						})
						if prep.rev == git.head(path) then
							rm(prep.temp)
							unchanged[#unchanged + 1] = id
						else
							changes[#changes + 1] = {
								entry = entry,
								temp = prep.temp,
								old_rev = old_rev,
								new_rev = prep.rev,
								label = prep.label,
							}
						end
					end)
					if not ok then
						if err and tostring(err):find("no tag matches") then
							progress(("yap: skipping %s (%s)"):format(id, tostring(err)))
						end
						failures[#failures + 1] = { id = id, err = tostring(err) }
					end
				end
			end
		end
	end

	if #changes == 0 then
		locklib.write(opts.lock_path, lock)
		for _, f in ipairs(failures) do
			require("yap.internal.diag").warn(("update failed for %s: %s"):format(f.id, f.err))
		end
		return { updated = {}, unchanged = unchanged, failed = failures, installed = {} }
	end

	if opts.force ~= true and opts.confirm ~= false then
		local action = "Update"
		for _, c in ipairs(changes) do
			if not c.install then
				action = "Update"
				break
			end
			action = "Install"
		end
		local ok = confirm(
			vim.tbl_map(function(c)
				return { id = c.entry.id, old_rev = c.old_rev, new_rev = c.new_rev }
			end, changes),
			("%s %d plugin(s)"):format(action, #changes),
			{ confirm = true }
		)
		if not ok then
			for _, c in ipairs(changes) do
				rm(c.temp)
			end
			return { updated = {}, unchanged = unchanged, failed = failures, installed = {}, cancelled = true }
		end
	end

	local updated = {}
	local installed = {}
	for _, c in ipairs(changes) do
		local built, build_err = run_build(c.entry, c.temp)
		if not built then
			failures[#failures + 1] = { id = c.entry.id, err = "build failed: " .. tostring(build_err) }
			rm(c.temp)
		else
			local path = M.install_path(c.entry, opts)
			local ok, err = pcall(function()
				swap(c.temp, path)
				local data = lock.plugins[c.entry.id] or {}
				update_lock_entry(c.entry, data, c.new_rev)
				lock.plugins[c.entry.id] = data
			end)
			if ok then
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

	locklib.write(opts.lock_path, lock)
	for _, f in ipairs(failures) do
		require("yap.internal.diag").warn(("update failed for %s: %s"):format(f.id, f.err))
	end
	if #installed > 0 then
		require("yap.internal.diag").info(("installed %d plugin(s)"):format(#installed))
	end
	if #updated > 0 then
		require("yap.internal.diag").info(("updated %d plugin(s)"):format(#updated))
	end
	return { updated = updated, unchanged = unchanged, failed = failures, installed = installed }
end

--- Remove managed plugins that are no longer declared. Only lockfile entries are eligible; arbitrary directories under
--- the yap package root are never touched.
---@param compiled table
---@param opts table
---@return table report
function M.clean(compiled, opts)
	local lock = locklib.read(opts.lock_path)
	local wanted = {}
	for id, entry in pairs(compiled.registry) do
		if not entry.local_plugin then
			wanted[id] = true
		end
	end

	local removed = {}
	for id in pairs(lock.plugins) do
		if not wanted[id] then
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
	end
	locklib.write(opts.lock_path, lock)
	return { removed = removed }
end

--- Structured status: no network, no git fetch. `mismatch` means the checkout's HEAD differs from the locked revision.
---@param compiled table
---@param opts table
---@return table
function M.status(compiled, opts)
	local lock = locklib.read(opts.lock_path)
	local plugins = {}
	local missing, mismatch, unmanaged, errors = {}, {}, {}, {}
	local wanted = {}

	for _, id in ipairs(compiled.order or {}) do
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
				local ok, head = pcall(git.head, path)
				info.rev = ok and head or nil
				info.locked_rev = data and data.rev or nil
				info.state = "ok"
				if not ok then
					-- A directory that exists but is not a readable git checkout (interrupted install, deleted objects).
					info.state = "error"
					info.error = tostring(head)
					errors[#errors + 1] = id
				elseif not data then
					info.state = "unmanaged"
					unmanaged[#unmanaged + 1] = id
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
			plugins[#plugins + 1] = {
				id = id,
				src = entry.src,
				dir = entry.dir,
				lazy = not entry.eager,
				kind = "local",
				installed = exists(entry.dir),
				state = exists(entry.dir) and "local" or "missing",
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

	return {
		plugins = plugins,
		missing = missing,
		mismatch = mismatch,
		unmanaged = unmanaged,
		errors = errors,
		stale = stale,
		summary = {
			total = #plugins,
			installed = #vim.tbl_filter(function(p)
				return p.installed
			end, plugins),
			missing = #missing,
			mismatch = #mismatch,
			errors = #errors,
			stale = #stale,
		},
	}
end

return M
