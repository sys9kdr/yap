--- Git plumbing for the installer. All operations are synchronous on purpose: installation and update are explicit,
--- infrequent commands, and deterministic ordering is more valuable there than async complexity. Runtime startup never
--- calls this module.
local M = {}

local uv = vim.uv or vim.loop
local git_version ---@type vim.Version?

local function env()
	local e = vim.fn.environ()
	e.GIT_DIR, e.GIT_WORK_TREE = nil, nil
	e.GIT_TERMINAL_PROMPT = "0"
	return e
end

---@param args string[]
---@param opts? { cwd?: string }
---@return { code: integer, stdout: string, stderr: string }
function M.run(args, opts)
	opts = opts or {}
	local cmd = vim.list_extend({ "git", "-c", "gc.auto=0" }, args)
	local res = vim
		.system(cmd, {
			cwd = opts.cwd,
			text = true,
			env = env(),
			clear_env = true,
		})
		:wait()
	return {
		code = res.code or 1,
		stdout = (res.stdout or ""):gsub("\n+$", ""),
		stderr = (res.stderr or ""):gsub("\n+$", ""),
	}
end

---@param args string[]
---@param opts? { cwd?: string }
---@return string
function M.ok(args, opts)
	local res = M.run(args, opts)
	if res.code ~= 0 then
		local cmd = table.concat(args, " ")
		error(("git %s failed: %s"):format(cmd, res.stderr ~= "" and res.stderr or res.stdout), 0)
	end
	if res.stderr ~= "" then
		vim.schedule(function()
			vim.notify(res.stderr, vim.log.levels.WARN)
		end)
	end
	return res.stdout
end

---@return vim.Version
function M.version()
	if git_version then
		return git_version
	end
	local res = M.run({ "version" })
	if res.code ~= 0 then
		error("No `git` executable in PATH", 0)
	end
	git_version = vim.version.parse(res.stdout) --[[@as vim.Version]]
	if not git_version then
		error("Could not parse `git version` output: " .. res.stdout, 0)
	end
	return git_version
end

---@param src string
---@param dest string
---@param opts? { existing?: string } When set, clone locally from an existing checkout (no network).
function M.clone(src, dest, opts)
	opts = opts or {}
	if opts.existing then
		-- Local clone with hard-linked objects (Git's default for a same-filesystem source). Unlike `--shared`, the new
		-- repository keeps its objects after the old checkout is deleted, which the transactional swap requires. The
		-- origin is retargeted because the temporary directory no longer exists after the swap.
		M.ok({ "clone", "--quiet", "--no-checkout", opts.existing, dest })
		M.ok({ "remote", "set-url", "origin", src }, { cwd = dest })
		return
	end

	local v = M.version()
	local cmd = { "clone", "--quiet", "--no-checkout" }
	if vim.startswith(src, "file://") then
		cmd[#cmd + 1] = "--no-hardlinks"
	elseif v >= vim.version.parse("2.27") then
		-- Blobless clone: commit/tag metadata is complete (needed for semver resolution), file contents arrive lazily.
		cmd[#cmd + 1] = "--filter=blob:none"
	end
	vim.list_extend(cmd, { "--origin", "origin", src, dest })
	M.ok(cmd, { cwd = uv.cwd() })
end

---@param cwd string
function M.fetch(cwd)
	M.ok({ "fetch", "--quiet", "--tags", "--force", "--prune", "--recurse-submodules=yes", "origin" }, { cwd = cwd })
end

---@param cwd string
---@param ref string
---@return string
function M.rev(cwd, ref)
	return M.ok({ "rev-list", "-1", ref }, { cwd = cwd })
end

---@param path string
---@return string?
local function read_file(path)
	local fd = uv.fs_open(path, "r", 438)
	if not fd then
		return nil
	end
	local stat = uv.fs_fstat(fd)
	local data = stat and uv.fs_read(fd, stat.size, 0)
	uv.fs_close(fd)
	return data
end

--- HEAD without spawning git for the common case. `status()` and a no-op `sync()` call this once per installed plugin,
--- where a subprocess each costs ~2-3 ms and dominates the operation. Ordinary checkouts store HEAD in `.git/HEAD`
--- and a branch in a loose ref (or packed-refs, Git's own fallback order); worktrees/submodules use a `.git` file and
--- fall back to `git rev-parse`. A missing/corrupt ref also falls back so the error stays Git's.
---@param cwd string
---@return string
function M.head(cwd)
	local dotgit = cwd .. "/.git"
	local stat = uv.fs_stat(dotgit)
	if stat and stat.type == "directory" then
		local head = read_file(dotgit .. "/HEAD")
		if head then
			head = head:gsub("%s+$", "")
			local ref = head:match("^ref:%s*(.+)$")
			if ref then
				local loose = read_file(dotgit .. "/" .. ref)
				if loose then
					local sha = loose:match("^(%x+)")
					if sha and #sha == 40 then
						return sha
					end
				end
				local packed = read_file(dotgit .. "/packed-refs")
				if packed then
					for line in packed:gmatch("[^\n]+") do
						local hash, name = line:match("^(%x+)%s+(%S+)$")
						if name == ref and #hash == 40 then
							return hash
						end
					end
				end
			elseif head:match("^%x+$") then
				return head
			end
		end
	end
	return M.rev(cwd, "HEAD")
end

---@param cwd string
---@return string
function M.default_branch(cwd)
	local res = M.run({ "rev-parse", "--abbrev-ref", "origin/HEAD" }, { cwd = cwd })
	if res.code == 0 and res.stdout ~= "" and res.stdout ~= "origin/HEAD" then
		return (res.stdout:gsub("^origin/", ""))
	end
	for _, b in ipairs({ "main", "master" }) do
		if M.run({ "rev-parse", "--verify", "--quiet", "origin/" .. b }, { cwd = cwd }).code == 0 then
			return b
		end
	end
	return M.ok({ "rev-parse", "--abbrev-ref", "HEAD" }, { cwd = cwd })
end

---@param cwd string
---@return string[]
function M.branches(cwd)
	local def = M.default_branch(cwd)
	local out = M.ok({ "branch", "--remote", "--list", "--format=%(refname:short)", "--", "origin/**" }, { cwd = cwd })
	local res = {}
	for line in vim.gsplit(out, "\n") do
		local branch = line:match("^origin/(.+)$")
		if branch then
			local pos = branch == def and 1 or (#res + 1)
			table.insert(res, pos, branch)
		end
	end
	return res
end

---@param cwd string
---@return string[]
function M.tags(cwd)
	local out = M.ok({ "tag", "--list", "--sort=-v:refname" }, { cwd = cwd })
	return out == "" and {} or vim.split(out, "\n")
end

---@param tag string
---@return vim.Version?
local function parse_version(tag)
	local ok, v = pcall(vim.version.parse, tag)
	return ok and v or nil
end

--- Choose the greatest semver tag matching a range. Returns the tag name.
---@param tags string[]
---@param range vim.VersionRange
---@return string?
function M.best_tag(tags, range)
	local best, best_v
	for _, tag in ipairs(tags) do
		local v = parse_version(tag)
		if v and range:has(v) and (not best_v or v > best_v) then
			best, best_v = tag, v
		end
	end
	return best
end

--- Resolve the commit a spec should point at in `cwd`.
---@param entry table
---@param cwd string
---@param opts? { locked_rev?: string }
---@return string rev, string label
function M.resolve(entry, cwd, opts)
	opts = opts or {}
	if opts.locked_rev then
		-- Verify it still exists; a force-pushed remote should fail loudly instead of silently checking out another
		-- commit. `rev-list -1` works for a full hash.
		return M.rev(cwd, opts.locked_rev), opts.locked_rev:sub(1, 8)
	end

	if entry.commit then
		return M.rev(cwd, entry.commit), entry.commit:sub(1, 8)
	end
	if entry.tag then
		return M.rev(cwd, entry.tag), entry.tag
	end
	if entry.version_range then
		local tag = M.best_tag(M.tags(cwd), entry.version_range)
		if not tag then
			local tags = M.tags(cwd)
			local available = #tags == 0 and "(none)" or table.concat(tags, ", ")
			error(
				("plugin %s: no tag matches version %q; available tags: %s"):format(
					tostring(entry.id),
					tostring(entry.version),
					available
				),
				0
			)
		end
		return M.rev(cwd, tag), tag
	end
	if entry.branch then
		local ref = "origin/" .. entry.branch
		if M.run({ "rev-parse", "--verify", "--quiet", ref }, { cwd = cwd }).code ~= 0 then
			local branches = M.branches(cwd)
			error(
				("plugin %s: branch %q not found; available branches: %s"):format(
					tostring(entry.id),
					entry.branch,
					#branches == 0 and "(none)" or table.concat(branches, ", ")
				),
				0
			)
		end
		return M.rev(cwd, ref), entry.branch
	end

	local branch = M.default_branch(cwd)
	if
		branch ~= "HEAD" and M.run({ "rev-parse", "--verify", "--quiet", "origin/" .. branch }, { cwd = cwd }).code == 0
	then
		return M.rev(cwd, "origin/" .. branch), branch
	end
	-- Detached checkout with no usable remote default (a distributed fixture or a single-branch mirror): the current
	-- HEAD is still a valid answer for "latest recorded state".
	return M.head(cwd), "HEAD"
end

---@param cwd string
---@param rev string
function M.checkout(cwd, rev)
	M.ok({ "checkout", "--quiet", rev }, { cwd = cwd })
	local sub = { "submodule", "update", "--init", "--recursive" }
	if M.version() >= vim.version.parse("2.36") then
		sub[#sub + 1] = "--filter=blob:none"
	end
	M.ok(sub, { cwd = cwd })
	M.helptags(cwd)
end

---@param cwd string
function M.helptags(cwd)
	local doc = cwd .. "/doc"
	if not uv.fs_stat(doc) then
		return
	end
	vim.fn.delete(doc .. "/tags")
	pcall(vim.cmd.helptags, { doc, magic = { file = false } })
end

--- A worktree or checkout always has `.git` (a directory, or a file pointing at the real git dir). Checking it is
--- enough to distinguish "previous install" from an unrelated directory, and avoids one subprocess per plugin in the
--- no-op sync path. HEAD readability is reported separately by `status()`.
---@param cwd string
---@return boolean
function M.is_repo(cwd)
	return uv.fs_stat(cwd .. "/.git") ~= nil
end

return M
