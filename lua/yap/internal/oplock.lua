--- Advisory pack-root operation lock for mutating installer operations (sync/update/clean). Kept separate from the
--- lockfile's own `<lockfile>.lock` so lockfile writes and operation serialization never contend on the same file.
local atomic = require("yap.internal.atomic")
local uv = vim.uv

local M = {}

local LOCK_NAME = ".yap-operation.lock"
local DEFAULT_TIMEOUT_MS = 5000
local DEFAULT_STALE_MS = 60000
local DEFAULT_POLL_MS = 10

---@param pack_dir string
---@return string
function M.lock_path(pack_dir)
	return pack_dir .. "/" .. LOCK_NAME
end

---@param lock_path string
---@return boolean
local function lock_owner_live(lock_path)
	local raw = atomic.read_all(lock_path)
	local pid = raw and tonumber(raw:match("^(%d+)"))
	if not pid or pid <= 0 then
		return true
	end
	if pid == uv.os_getpid() then
		return true
	end
	local ok, res, err = pcall(uv.kill, pid, 0)
	if not ok then
		return false
	end
	if res == 0 then
		return true
	end
	return tostring(err or ""):find("EPERM", 1, true) ~= nil
end

---@param lock_path string
---@param stale_ms integer
---@return boolean
local function lock_is_stale(lock_path, stale_ms)
	local st = uv.fs_stat(lock_path)
	if not st then
		return false
	end
	if st.mtime and st.mtime.sec then
		local age_ms = (os.time() - st.mtime.sec) * 1000
		if age_ms > stale_ms then
			return true
		end
	end
	return not lock_owner_live(lock_path)
end

---@param path string
---@param content string
---@return boolean ok
---@return string? err
local function write_content(path, content)
	local fd, open_err = uv.fs_open(path, "wx", 384)
	if not fd then
		return false, tostring(open_err or "cannot create lock file")
	end
	local offset = 0
	local write_err
	while offset < #content do
		local written, err = uv.fs_write(fd, content:sub(offset + 1), offset)
		if not written or written <= 0 then
			write_err = tostring(err or "short write")
			break
		end
		offset = offset + written
	end
	local closed, close_err = uv.fs_close(fd)
	if write_err or not closed then
		pcall(uv.fs_unlink, path)
		return false, write_err or tostring(close_err or "close failed")
	end
	return true
end

--- Acquire the pack-root operation lock. Returns a handle on success, or nil plus a reason on failure (including
--- timeout while another live process holds the lock). A lock left behind by a dead process or older than stale_ms
--- is reclaimed.
---@param pack_dir string
---@param opts? { timeout_ms?: integer, stale_ms?: integer, poll_ms?: integer }
---@return table? handle
---@return string? err
function M.acquire(pack_dir, opts)
	opts = opts or {}
	local timeout_ms = opts.timeout_ms or DEFAULT_TIMEOUT_MS
	local stale_ms = opts.stale_ms or DEFAULT_STALE_MS
	local poll_ms = opts.poll_ms or DEFAULT_POLL_MS
	local lock_path = M.lock_path(pack_dir)
	local parent = vim.fs.dirname(lock_path)
	if parent and parent ~= "" then
		local mkdir_ok, mkdir_err = pcall(vim.fn.mkdir, parent, "p")
		if not mkdir_ok then
			return nil, ("could not create pack directory %s: %s"):format(parent, tostring(mkdir_err))
		end
	end
	local content = ("%d\n"):format(uv.os_getpid())
	local deadline = uv.hrtime() + timeout_ms * 1e6
	while true do
		local ok, err = write_content(lock_path, content)
		if ok then
			return { path = lock_path, content = content, pid = uv.os_getpid() }
		end
		if not err:find("EEXIST", 1, true) then
			return nil, err
		end
		if lock_is_stale(lock_path, stale_ms) then
			pcall(uv.fs_unlink, lock_path)
		elseif uv.hrtime() >= deadline then
			return nil, ("timed out waiting for another yap process (lock %s)"):format(lock_path)
		else
			uv.sleep(poll_ms)
		end
		if uv.hrtime() >= deadline then
			return nil, ("timed out waiting for another yap process (lock %s)"):format(lock_path)
		end
	end
end

--- Release a lock handle. Only removes the file if it still records this handle's pid, so a stale reclaim by another
--- process cannot cause this release to delete that process's new lock.
---@param handle table?
---@return boolean
function M.release(handle)
	if type(handle) ~= "table" or type(handle.path) ~= "string" then
		return false
	end
	local raw = atomic.read_all(handle.path)
	if raw == nil then
		return true
	end
	if raw ~= handle.content then
		return false
	end
	local ok = pcall(uv.fs_unlink, handle.path)
	return ok
end

--- Run `fn` while holding the pack-root operation lock and always release it afterwards, including when `fn` raises.
---@param pack_dir string
---@param opts? { timeout_ms?: integer, stale_ms?: integer, poll_ms?: integer }
---@param fn fun(): any
---@return any
function M.with_lock(pack_dir, opts, fn)
	if type(opts) == "function" and fn == nil then
		fn, opts = opts, nil
	end
	local handle, err = M.acquire(pack_dir, opts)
	if not handle then
		error(("could not acquire yap operation lock for %s: %s"):format(pack_dir, tostring(err)), 0)
	end
	local ok, result = pcall(fn)
	M.release(handle)
	if not ok then
		error(result, 0)
	end
	return result
end

return M
