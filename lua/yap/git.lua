--- Git plumbing for the installer. Supports both synchronous calls and parallel coroutine workers via vim.system.
--- Runtime startup never calls this module.
local M = {}

local uv = vim.uv
local git_version ---@type vim.Version?
local parallel_workers = setmetatable({}, { __mode = "k" })

-- Inherited Git variables can redirect object/index/config lookup or point at another worktree. Clear them so an
-- ambient shell cannot make a checkout appear dirty or fetch from the wrong repository. Ambient GIT_CONFIG_* entries
-- are also cleared; only the transport allowlist below is reconstructed for local/file-protocol tests.
local DANGEROUS_GIT_ENV = {
	"GIT_DIR",
	"GIT_WORK_TREE",
	"GIT_INDEX_FILE",
	"GIT_OBJECT_DIRECTORY",
	"GIT_ALTERNATE_OBJECT_DIRECTORIES",
	"GIT_NAMESPACE",
	"GIT_COMMON_DIR",
	"GIT_PREFIX",
	"GIT_SHALLOW_FILE",
	"GIT_GRAFT_FILE",
	"GIT_CONFIG_PARAMETERS",
	"GIT_CONFIG_GLOBAL",
	"GIT_CONFIG_SYSTEM",
	"GIT_CONFIG_NOSYSTEM",
}

local SAFE_GIT_CONFIG = {
	["protocol.file.allow"] = true,
	["protocol.ext.allow"] = true,
}

local function env()
	local raw = vim.fn.environ()
	local count = tonumber(raw.GIT_CONFIG_COUNT) or 0
	local safe = {}
	if count > 0 then
		for name, value in pairs(raw) do
			local suffix = name:match("^GIT_CONFIG_KEY_(%d+)$")
			local index = suffix and tonumber(suffix)
			if index and index >= 0 and index < count and SAFE_GIT_CONFIG[value:lower()] then
				safe[#safe + 1] = {
					index = index,
					key = value,
					value = raw["GIT_CONFIG_VALUE_" .. suffix] or "",
				}
			end
		end
		table.sort(safe, function(a, b)
			return a.index < b.index
		end)
	end
	local e = {}
	for name, value in pairs(raw) do
		if not vim.startswith(name, "GIT_CONFIG_") then
			e[name] = value
		end
	end
	for _, name in ipairs(DANGEROUS_GIT_ENV) do
		e[name] = nil
	end
	if #safe > 0 then
		e.GIT_CONFIG_COUNT = tostring(#safe)
		for i, entry in ipairs(safe) do
			e["GIT_CONFIG_KEY_" .. (i - 1)] = entry.key
			e["GIT_CONFIG_VALUE_" .. (i - 1)] = entry.value
		end
	end
	e.GIT_TERMINAL_PROMPT = "0"
	return e
end

---@param args string[]
---@param opts? { cwd?: string }
---@return { code: integer, stdout: string, stderr: string }
function M.run(args, opts)
	opts = opts or {}
	local cmd = vim.list_extend({ "git", "-c", "gc.auto=0" }, args)
	local sys_opts = {
		cwd = opts.cwd,
		text = true,
		env = env(),
		clear_env = true,
	}
	local co = coroutine.running()
	local res
	-- Only yield in yap's own parallel worker coroutines. Arbitrary coroutine callers (such as `:checkhealth` tasks)
	-- expect `status()` and friends to stay synchronous and cannot handle a raw `coroutine.yield()`.
	if co and parallel_workers[co] then
		local done = false
		vim.system(cmd, sys_opts, function(completed)
			res = completed
			done = true
			vim.schedule(function()
				if coroutine.status(co) == "suspended" then
					coroutine.resume(co)
				end
			end)
		end)
		if not done then
			coroutine.yield()
		end
	else
		res = vim.system(cmd, sys_opts):wait()
	end
	return {
		code = res.code or 1,
		stdout = (res.stdout or ""):gsub("\n+$", ""),
		stderr = (res.stderr or ""):gsub("\n+$", ""),
	}
end

--- Run zero-arg task functions concurrently across a bounded coroutine worker pool.
---@param tasks fun()[]
---@param limit? integer
function M.run_parallel(tasks, limit)
	local total = #tasks
	if total == 0 then
		return
	end
	local default_limit = math.min(16, math.max(4, 2 * (uv.available_parallelism() or 4)))
	local workers = math.min(total, limit or default_limit)
	local next_idx = 0
	local remaining = workers
	local first_err
	local cancelled = false

	for _ = 1, workers do
		local co = coroutine.create(function()
			while not cancelled do
				next_idx = next_idx + 1
				local idx = next_idx
				if idx > total then
					break
				end
				local ok, err = pcall(tasks[idx])
				if not ok and not first_err then
					first_err = err
				end
				if cancelled then
					break
				end
			end
			remaining = remaining - 1
		end)
		parallel_workers[co] = true
		local ok, err = coroutine.resume(co)
		if not ok and not first_err then
			first_err = err
		end
	end

	if remaining > 0 then
		local completed = vim.wait(300000, function()
			return remaining == 0
		end, 1)
		if not completed or remaining > 0 then
			cancelled = true
			error(("parallel git tasks timed out with %d worker(s) still running"):format(remaining), 0)
		end
	end
	if first_err then
		error(first_err, 0)
	end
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

-- Parsed once: `vim.version.parse` allocates, and the version is compared during update/sync setup.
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

--- Read a small metadata file without a stat: one bounded read is enough for HEAD/refs, and `fstat` only re-checks
--- the size for a file that filled the first chunk (packed-refs can be larger). Saves one syscall per read.
---@param path string
---@return string?
local function read_file(path)
	local fd = uv.fs_open(path, "r", 438)
	if not fd then
		return nil
	end
	local chunk = 4096
	local data = uv.fs_read(fd, chunk, 0)
	if data and #data == chunk then
		local stat = uv.fs_fstat(fd)
		if stat and stat.size > chunk then
			data = uv.fs_read(fd, stat.size, 0)
		end
	end
	uv.fs_close(fd)
	return data
end

---@param base string
---@param path string
---@return string
local function resolve_path(base, path)
	if path:sub(1, 1) == "/" then
		return path
	end
	return vim.fs.normalize(base .. "/" .. path)
end

--- Resolve a checkout's git dir and common dir, including worktree/submodule `.git` files and `commondir`.
---@param cwd string
---@return string? gitdir, string? commondir
local function git_dirs(cwd)
	local dotgit = cwd .. "/.git"
	local stat = uv.fs_lstat(dotgit)
	if stat and stat.type == "link" then
		stat = uv.fs_stat(dotgit)
	end
	local gitdir
	if stat and stat.type == "directory" then
		gitdir = dotgit
	elseif stat and stat.type == "file" then
		local data = read_file(dotgit)
		local line = data and data:match("^([^\n]*)")
		local path = line and line:match("^gitdir:%s*(.-)%s*$")
		if not path or path == "" then
			return nil, nil
		end
		gitdir = resolve_path(cwd, path)
	else
		return nil, nil
	end
	local commondir = gitdir
	local common = read_file(gitdir .. "/commondir")
	if common then
		local path = common:gsub("%s+$", "")
		if path ~= "" then
			commondir = resolve_path(gitdir, path)
		end
	end
	return gitdir, commondir
end

--- Validate an exact full Git ref name (`refs/...`), rejecting revision expressions and path traversal syntax.
---@param ref string
---@return boolean
local function valid_ref_name(ref)
	if type(ref) ~= "string" or ref == "" then
		return false
	end
	if ref:sub(1, 5) ~= "refs/" or ref:sub(-1) == "/" or ref:sub(-1) == "." then
		return false
	end
	if ref:find("//", 1, true) or ref:find("..", 1, true) or ref:find("@{", 1, true) then
		return false
	end
	for i = 1, #ref do
		local b = ref:byte(i)
		if
			b <= 32
			or b == 127
			or b == 126 -- ~
			or b == 94 -- ^
			or b == 58 -- :
			or b == 63 -- ?
			or b == 42 -- *
			or b == 91 -- [
			or b == 92 -- \
		then
			return false
		end
	end
	for part in ref:gmatch("[^/]+") do
		if part:sub(1, 1) == "." or part:sub(-5) == ".lock" then
			return false
		end
	end
	return true
end

---@param value any
---@return boolean
local function is_object_id(value)
	return type(value) == "string" and #value >= 4 and #value <= 64 and value:match("^%x+$") ~= nil
end

--- Resolve an exact full ref name to its commit SHA. Returns nil when the ref is invalid or missing.
---@param cwd string
---@param ref string
---@return string?
function M.ref_commit(cwd, ref)
	if not valid_ref_name(ref) then
		return nil
	end
	local res = M.run({ "rev-list", "-1", "--end-of-options", ref }, { cwd = cwd })
	if res.code ~= 0 or res.stdout == "" then
		return nil
	end
	return res.stdout
end

---@param text string
---@return boolean
local function config_is_partial(text)
	local section = ""
	local function check_value(key, raw_value)
		local value = raw_value:gsub("^%s+", ""):gsub("%s+$", "")
		value = value:gsub("%s*[#;].*$", "")
		if value:match('^".*"$') then
			value = value:sub(2, -2)
		end
		value = value:lower()
		key = key:lower()
		if section == "remote" then
			if key == "promisor" then
				return value == "true" or value == "yes" or value == "on" or value == "1"
			elseif key == "partialclonefilter" then
				return value ~= ""
					and value ~= "none"
					and value ~= "false"
					and value ~= "no"
					and value ~= "off"
					and value ~= "0"
			end
		elseif section == "extensions" and key == "partialclone" then
			return value ~= "" and value ~= "false" and value ~= "no" and value ~= "off" and value ~= "0"
		end
		return false
	end
	for line in text:gmatch("[^\n]+") do
		line = line:gsub("\r$", "")
		local trimmed = line:match("^%s*(.-)%s*$")
		if trimmed ~= "" and trimmed:sub(1, 1) ~= "#" and trimmed:sub(1, 1) ~= ";" then
			local rest = trimmed
			while rest:sub(1, 1) == "[" do
				local close
				local quote
				local i = 2
				while i <= #rest do
					local c = rest:sub(i, i)
					if quote then
						if c == "\\" then
							i = i + 1
						elseif c == quote then
							quote = nil
						end
					elseif c == '"' or c == "'" then
						quote = c
					elseif c == "]" then
						close = i
						break
					end
					i = i + 1
				end
				if not close then
					section = ""
					rest = ""
					break
				end
				local header = rest:sub(2, close - 1)
				local name = header:match('^%s*([^%s%."]+)')
				section = name and name:lower() or ""
				rest = rest:sub(close + 1):match("^%s*(.*)$")
			end
			if rest ~= "" and rest:sub(1, 1) ~= "#" and rest:sub(1, 1) ~= ";" then
				local key, eq, value = rest:match("^([^%s=]+)%s*(=?)(.*)$")
				if key and check_value(key, eq == "=" and value or "true") then
					return true
				end
			end
		end
	end
	return false
end

---@param pack_dir string
---@return boolean
local function has_promisor_pack(pack_dir)
	local handle = uv.fs_scandir(pack_dir)
	if not handle then
		return false
	end
	while true do
		local name = uv.fs_scandir_next(handle)
		if not name then
			return false
		end
		if name:sub(-9) == ".promisor" then
			return true
		end
	end
end

--- A partial clone can't be used as a local clone source: Git copies its promisor packs but not the promisor
--- config, so the clone has missing blobs and a checkout can leave an empty tree while still exiting 0. Detect
--- both the config markers and leftover `.promisor` packs (a checkout corrupted by older yap keeps the packs but
--- has lost the config), so callers can replace it with a complete clone.
---@param cwd string
---@return boolean
function M.is_partial(cwd)
	local _, commondir = git_dirs(cwd)
	if not commondir then
		return false
	end
	local config = read_file(commondir .. "/config")
	if config and config_is_partial(config) then
		return true
	end
	return has_promisor_pack(commondir .. "/objects/pack")
end

---@param cwd string
---@return boolean
local function has_alternates(cwd)
	local _, commondir = git_dirs(cwd)
	if not commondir then
		return false
	end
	local info = commondir .. "/objects/info"
	return uv.fs_lstat(info .. "/alternates") ~= nil or uv.fs_lstat(info .. "/http-alternates") ~= nil
end

---@param src string
---@param dest string
---@param opts? { existing?: string, worktree?: boolean } When `existing` is set, clone locally from an existing
---checkout (no network) if that checkout is complete. `worktree` checks the default branch out during the clone
---itself, skipping a separate checkout subprocess.
function M.clone(src, dest, opts)
	opts = opts or {}
	if opts.existing and not M.is_partial(opts.existing) then
		-- Local clone with hard-linked objects (Git's default for a same-filesystem source). Unlike `--shared`, the new
		-- repository keeps its objects after the old checkout is deleted, which the transactional swap requires. The
		-- origin is retargeted because the temporary directory no longer exists after the swap. A source that relies on
		-- objects/info/alternates or http-alternates would have that file copied into the clone, leaving it dependent on
		-- the old checkout or its alternate; use --no-local in that case so reachable objects are copied instead.
		local cmd = { "clone", "--quiet", "--no-checkout" }
		if has_alternates(opts.existing) then
			cmd[#cmd + 1] = "--no-local"
		end
		vim.list_extend(cmd, { opts.existing, dest })
		M.ok(cmd)
		-- `git clone <existing>` only fetches local branches/tags, not refs/remotes/origin/*. With --no-local (and
		-- alternates) objects reachable only from remote-tracking refs would be missing, breaking copy_remote_refs and
		-- later updates. Fetch those exact refs from the existing checkout before retargeting origin.
		local refs = M.run({ "for-each-ref", "--format=%(refname)", "refs/remotes/origin" }, { cwd = opts.existing })
		if refs.code == 0 and refs.stdout ~= "" then
			M.ok({
				"fetch",
				"--quiet",
				"--no-tags",
				"--no-write-fetch-head",
				"--force",
				"--",
				opts.existing,
				"+refs/remotes/origin/*:refs/remotes/origin/*",
			}, { cwd = dest })
		end
		local head = M.run({ "symbolic-ref", "--quiet", "refs/remotes/origin/HEAD" }, { cwd = opts.existing })
		if head.code == 0 and valid_ref_name(head.stdout) and vim.startswith(head.stdout, "refs/remotes/origin/") then
			M.run({ "symbolic-ref", "refs/remotes/origin/HEAD", head.stdout }, { cwd = dest })
		end
		M.ok({ "remote", "set-url", "origin", src }, { cwd = dest })
		return
	end

	-- Full object clone: no partial/promisor filter. Installs, offline updates and lockfile restores must not
	-- depend on lazy-fetching missing blobs from a remote that may later be offline.
	local cmd = { "clone", "--quiet" }
	if not opts.worktree then
		cmd[#cmd + 1] = "--no-checkout"
	end
	if vim.startswith(src, "file://") then
		cmd[#cmd + 1] = "--no-hardlinks"
	end
	vim.list_extend(cmd, { "--origin", "origin", src, dest })
	M.ok(cmd, { cwd = uv.cwd() })
end

---@param cwd string
function M.fetch(cwd)
	-- Never use --prune-tags: it deletes local-only tags in managed and self checkouts. --tags --force still
	-- fetches new remote tags and updates moved ones; tags deleted upstream remain stale locally as the tradeoff.
	local cmd = { "fetch", "--quiet", "--tags", "--force", "--prune" }
	if uv.fs_stat(cwd .. "/.gitmodules") then
		cmd[#cmd + 1] = "--recurse-submodules=yes"
	end
	cmd[#cmd + 1] = "origin"
	M.ok(cmd, { cwd = cwd })
end

---@param cwd string
---@param remote? string
---@return string?
function M.remote_url(cwd, remote)
	local res = M.run({ "remote", "get-url", "--", remote or "origin" }, { cwd = cwd })
	if res.code ~= 0 or res.stdout == "" then
		return nil
	end
	return res.stdout
end

---@param cwd string
---@param ref string
---@return string
function M.rev(cwd, ref)
	if type(ref) ~= "string" or ref == "" then
		error("invalid revision", 0)
	end
	local ok_ref = ref == "HEAD"
		or is_object_id(ref)
		or (ref:sub(1, 5) == "refs/" and valid_ref_name(ref))
		or (ref:sub(1, 5) ~= "refs/" and valid_ref_name("refs/" .. ref))
	if not ok_ref then
		error(("invalid revision %q: revision expressions are not allowed"):format(ref), 0)
	end
	return M.ok({ "rev-list", "-1", "--end-of-options", ref }, { cwd = cwd })
end

---@param dotgit string
---@param ref string
---@return string?
local function read_ref_sha(dotgit, ref)
	if not valid_ref_name(ref) then
		return nil
	end
	local loose = read_file(dotgit .. "/" .. ref)
	if loose then
		local sha = loose:match("^(%x+)")
		if sha and (#sha == 40 or #sha == 64) then
			return sha
		end
	end
	local packed = read_file(dotgit .. "/packed-refs")
	if packed then
		for line in packed:gmatch("[^\n]+") do
			local hash, name = line:match("^(%x+)%s+(%S+)$")
			if name == ref and (#hash == 40 or #hash == 64) then
				return hash
			end
		end
	end
	return nil
end

--- HEAD without spawning git for the common case. `status()` and a no-op `sync()` call this once per installed plugin,
--- where a subprocess each costs ~2-3 ms and dominates the operation. Ordinary checkouts store HEAD in `.git/HEAD`
--- and a branch in a loose ref (or packed-refs, Git's own fallback order); worktrees/submodules use a `.git` file and
--- fall back to `git rev-parse`. A missing/corrupt ref also falls back so the error stays Git's.
---
--- The expected-layout probe is the open itself: a `.git` file makes `.git/HEAD` unreadable (ENOTDIR), which is
--- exactly when the `git rev-parse` fallback is needed, so a separate `fs_stat(".git")` would only repeat the check.
---@param cwd string
---@return string
function M.head(cwd)
	local dotgit = cwd .. "/.git"
	local head = read_file(dotgit .. "/HEAD")
	if head then
		head = head:gsub("%s+$", "")
		local ref = head:match("^ref:%s*(.+)$")
		if ref then
			local sha = read_ref_sha(dotgit, ref)
			if sha then
				return sha
			end
		elseif head:match("^%x+$") and (#head == 40 or #head == 64) then
			return head
		end
	end
	return M.rev(cwd, "HEAD")
end

---@param cwd string
---@return string? branch, string? sha
local function read_origin_head(cwd)
	local dotgit = cwd .. "/.git"
	local sym = read_file(dotgit .. "/refs/remotes/origin/HEAD")
	if sym then
		local ref = sym:gsub("%s+$", ""):match("^ref:%s*(.+)$")
		local branch = ref and valid_ref_name(ref) and ref:match("^refs/remotes/origin/(.+)$")
		if branch then
			return branch, read_ref_sha(dotgit, ref)
		end
	end
	return nil, nil
end

---@param cwd string
---@return string
function M.default_branch(cwd)
	local branch = read_origin_head(cwd)
	if branch then
		return branch
	end
	local res = M.run({ "rev-parse", "--abbrev-ref", "origin/HEAD" }, { cwd = cwd })
	if res.code == 0 and res.stdout ~= "" and res.stdout ~= "origin/HEAD" then
		local name = res.stdout:gsub("^origin/", "")
		if valid_ref_name("refs/remotes/origin/" .. name) then
			return name
		end
	end
	for _, b in ipairs({ "main", "master" }) do
		if
			M.run({ "rev-parse", "--verify", "--quiet", "--end-of-options", "refs/remotes/origin/" .. b }, { cwd = cwd }).code
			== 0
		then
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
	local semver = require("yap.internal.semver")
	local ok, v = pcall(semver.parse_candidate_string, tag)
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
		-- commit. Only an exact object id is accepted, never a revision expression.
		if not is_object_id(opts.locked_rev) then
			error(
				("plugin %s: invalid locked revision %q (expected an object id)"):format(
					tostring(entry.id),
					tostring(opts.locked_rev)
				),
				0
			)
		end
		return M.rev(cwd, opts.locked_rev), opts.locked_rev:sub(1, 8)
	end

	if entry.commit then
		if not is_object_id(entry.commit) then
			error(
				("plugin %s: invalid commit %q (expected an object id, not a revision expression)"):format(
					tostring(entry.id),
					tostring(entry.commit)
				),
				0
			)
		end
		return M.rev(cwd, entry.commit), entry.commit:sub(1, 8)
	end
	if entry.tag then
		local sha = M.ref_commit(cwd, "refs/tags/" .. entry.tag)
		if not sha then
			error(("plugin %s: tag %q not found or not an exact tag name"):format(tostring(entry.id), tostring(entry.tag)), 0)
		end
		return sha, entry.tag
	end
	if entry.version then
		-- Compiled entries carry the raw range, not a parsed object: only resolution (installer/update) needs it.
		local range = require("yap.internal.semver").to_semver_range(entry.version, nil, entry.id)
		local tags = M.tags(cwd)
		local tag = M.best_tag(tags, range)
		if not tag then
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
		local sha = M.ref_commit(cwd, "refs/tags/" .. tag)
		if not sha then
			error(("plugin %s: tag %q is missing"):format(tostring(entry.id), tostring(tag)), 0)
		end
		return sha, tag
	end
	if entry.branch then
		local sha = M.ref_commit(cwd, "refs/remotes/origin/" .. entry.branch)
		if not sha then
			local branches = M.branches(cwd)
			error(
				("plugin %s: branch %q not found or not an exact branch name; available branches: %s"):format(
					tostring(entry.id),
					tostring(entry.branch),
					#branches == 0 and "(none)" or table.concat(branches, ", ")
				),
				0
			)
		end
		return sha, entry.branch
	end

	local fast_branch, fast_sha = read_origin_head(cwd)
	if fast_branch and fast_sha then
		return fast_sha, fast_branch
	end
	local branch = fast_branch or M.default_branch(cwd)
	if branch ~= "HEAD" then
		local sha = M.ref_commit(cwd, "refs/remotes/origin/" .. branch)
		if sha then
			return sha, branch
		end
	end
	-- Detached checkout with no usable remote default (a distributed fixture or a single-branch mirror): the current
	-- HEAD is still a valid answer for "latest recorded state".
	return M.head(cwd), "HEAD"
end

--- A checkout must contain every tracked file at HEAD. Git can exit 0 after failing to unpack missing blobs
--- (notably a local clone of a partial checkout loses its promisor config); diff catches missing files and
--- missing objects before a temporary checkout is swapped in or restored. Only deletions/missing objects count as
--- corruption: local modifications are preserved by update rather than treated as a broken checkout.
---@param cwd string
function M.verify(cwd)
	local res = M.run(
		{ "diff", "--quiet", "--no-ext-diff", "--no-textconv", "--diff-filter=D", "HEAD", "--" },
		{ cwd = cwd }
	)
	if res.code ~= 0 then
		local detail = res.stderr ~= "" and res.stderr or "tracked files are missing from the working tree"
		error(("checkout verification failed: %s"):format(detail), 0)
	end
end

--- Submodule init + helptags for a checked-out repository. Also used directly after a clone that already
--- materialized the working tree.
---@param cwd string
function M.post_checkout(cwd)
	M.verify(cwd)
	if uv.fs_stat(cwd .. "/.gitmodules") then
		M.ok({ "submodule", "update", "--init", "--recursive" }, { cwd = cwd })
	end
	M.helptags(cwd)
end

---@param cwd string
---@param rev string
function M.checkout(cwd, rev)
	M.ok({ "checkout", "--quiet", "--end-of-options", rev, "--" }, { cwd = cwd })
	M.post_checkout(cwd)
end

---@param cwd string
function M.helptags(cwd)
	local doc = cwd .. "/doc"
	-- `doc` must be a real directory inside the checkout: a symlink there could make us delete/write `tags` outside
	-- the repository. lstat rejects symlinks, and realpath containment rejects paths that resolve elsewhere.
	local stat = uv.fs_lstat(doc)
	if not stat or stat.type ~= "directory" then
		return
	end
	local root_real = uv.fs_realpath(cwd)
	local doc_real = uv.fs_realpath(doc)
	if not root_real or not doc_real then
		return
	end
	local prefix = root_real == "/" and "/" or (root_real .. "/")
	if not vim.startswith(doc_real, prefix) then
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
