--- Self-update support. yap itself is often installed with a plain `git clone` into the package root, which makes it
--- an ordinary checkout: `:Yap update` fast-forwards it like any other plugin. Only a clean checkout on the default
--- branch is ever touched; anything else is reported and skipped.
local M = {}

local uv = vim.uv
local git = require("yap.git")

--- Directory of the yap repository this module was loaded from, or nil when running from a non-checkout source
--- (bytecode, zip, single-file distribution).
---@return string?
function M.detect_dir()
	local fn = require("yap.spec").compile
	if type(fn) ~= "function" then
		return nil
	end
	local info = debug.getinfo(fn, "S")
	local source = info and info.source
	if type(source) ~= "string" or not vim.startswith(source, "@") then
		return nil
	end
	return (source:sub(2):match("^(.*)[/\\]lua[/\\]yap[/\\][^/\\]+%.lua$"))
end

--- The self-update target: detected from the running module, or injected via `opts.self_dir` (tests). Returns nil when
--- the directory is not a git checkout or has no `origin`, which excludes development scratch trees without a remote.
---@param opts? { self_dir?: string, self_src?: string }
---@return { id: string, self: boolean, dir: string, src: string }?
function M.detect(opts)
	opts = opts or {}
	local dir = opts.self_dir or M.detect_dir()
	if not dir or not uv.fs_stat(dir .. "/lua/yap/init.lua") then
		return nil
	end
	local src = opts.self_src
	if not src then
		local ok, res = pcall(git.ok, { "remote", "get-url", "origin" }, { cwd = dir })
		src = ok and res ~= "" and res or nil
	end
	if not src then
		return nil
	end
	return { id = "yap", self = true, dir = dir, src = src }
end

--- Current branch name, or nil for a detached HEAD. Reads `.git/HEAD` like `git.head` and falls back to Git.
---@param dir string
---@return string?
local function current_branch(dir)
	local dotgit = dir .. "/.git"
	local stat = uv.fs_stat(dotgit)
	if stat and stat.type == "directory" then
		local fd = uv.fs_open(dotgit .. "/HEAD", "r", 438)
		if fd then
			-- Bounded read of a tiny metadata file: `fstat` only when the first chunk fills (see `git.read_file`).
			local data = uv.fs_read(fd, 4096, 0)
			if data and #data == 4096 then
				local stat2 = uv.fs_fstat(fd)
				if stat2 and stat2.size > 4096 then
					data = uv.fs_read(fd, stat2.size, 0)
				end
			end
			uv.fs_close(fd)
			local ref = data and data:gsub("%s+$", ""):match("^ref:%s*refs/heads/(.+)$")
			if ref then
				return ref
			end
		end
	end
	local res = git.run({ "symbolic-ref", "--quiet", "--short", "HEAD" }, { cwd = dir })
	return res.code == 0 and res.stdout ~= "" and res.stdout or nil
end

--- Offline inspection for `status()`: no fetch, only local refs and working-tree state.
---@param dir string
---@return table
function M.state(dir)
	local out = { id = "yap", dir = dir }
	local ok, err = pcall(function()
		local head = git.head(dir)
		out.rev = head
		local dirty = git.run({ "status", "--porcelain" }, { cwd = dir })
		if dirty.code ~= 0 then
			error(dirty.stderr ~= "" and dirty.stderr or "git status failed", 0)
		end
		if dirty.stdout ~= "" then
			out.state = "dirty"
			return
		end
		local branch = current_branch(dir)
		out.branch = branch
		local def = git.default_branch(dir)
		out.default_branch = def
		if not branch or branch ~= def then
			out.state = "off-branch"
			return
		end
		local remote = git.run(
			{ "rev-parse", "--quiet", "--verify", "--end-of-options", "refs/remotes/origin/" .. def },
			{ cwd = dir }
		)
		if remote.code ~= 0 or remote.stdout == "" then
			out.state = "no-remote-ref"
			return
		end
		out.remote_rev = remote.stdout
		out.state = remote.stdout == head and "up-to-date" or "behind"
	end)
	if not ok then
		out.state = "error"
		out.error = tostring(err)
	end
	return out
end

--- Network check for `update()`: fetch and decide whether a fast-forward is possible.
---@param dir string
---@param opts? { offline?: boolean }
---@return table
function M.check(dir, opts)
	opts = opts or {}
	if opts.offline then
		return { state = "skipped-offline" }
	end
	local st = M.state(dir)
	if st.state ~= "behind" and st.state ~= "up-to-date" then
		-- dirty / off-branch / error / no-remote-ref: never touch the checkout.
		return { state = "skipped-" .. st.state, reason = st.error }
	end
	git.fetch(dir)
	st = M.state(dir)
	if st.state == "up-to-date" then
		return { state = "up-to-date", rev = st.rev }
	end
	if st.state ~= "behind" then
		return { state = "skipped-" .. st.state, reason = st.error }
	end
	-- Only a true fast-forward: the current HEAD must be an ancestor of the fetched default branch.
	local ff = git.run(
		{ "merge-base", "--is-ancestor", "HEAD", "refs/remotes/origin/" .. st.default_branch },
		{ cwd = dir }
	)
	if ff.code ~= 0 then
		return { state = "skipped-diverged", old = st.rev, new = st.remote_rev }
	end
	return { state = "update-available", old = st.rev, new = st.remote_rev, branch = st.default_branch }
end

--- Move the checkout to the fetched default-branch tip. Assumes `check` reported `update-available`, and
--- revalidates the branch, cleanliness and HEAD before moving so a concurrent edit or branch switch is not clobbered.
---@param dir string
---@param branch string
---@param expected_old? string
---@return string old_rev, string new_rev
function M.apply(dir, branch, expected_old)
	if type(branch) ~= "string" or branch == "" then
		error("self-update aborted: missing branch", 0)
	end
	local current = current_branch(dir)
	if current ~= branch then
		error(("self-update aborted: checkout branch is %q, expected %q"):format(tostring(current), branch), 0)
	end
	local dirty = git.run({ "status", "--porcelain" }, { cwd = dir })
	if dirty.code ~= 0 then
		error(("self-update aborted: git status failed: %s"):format(dirty.stderr ~= "" and dirty.stderr or dirty.stdout), 0)
	end
	if dirty.stdout ~= "" then
		error("self-update aborted: working tree is no longer clean", 0)
	end
	local old = git.head(dir)
	if expected_old and old ~= expected_old then
		error(("self-update aborted: HEAD changed from %s to %s"):format(expected_old:sub(1, 8), old:sub(1, 8)), 0)
	end
	git.ok({ "merge", "--ff-only", "--quiet", "--end-of-options", "refs/remotes/origin/" .. branch }, { cwd = dir })
	git.helptags(dir)
	return old, git.head(dir)
end

return M
