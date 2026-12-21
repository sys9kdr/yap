--- Lockfile persistence. The lockfile is intentionally small: identity, source, resolved revision, and the revision
--- constraint that produced it. It never records runtime state.
local M = {}

local uv = vim.uv

---@return table
function M.empty()
	return { version = 1, plugins = {} }
end

--- Read a small metadata file without a stat: one bounded read covers it, and only a file that filled the first
--- chunk pays for an `fstat` + full re-read. Saves one syscall per read on the normal path.
---@param fd integer
---@return string?
local function read_all(fd)
	local chunk = 4096
	local data, err = uv.fs_read(fd, chunk, 0)
	if not data then
		-- A directory opens fine on Linux but fails here with EISDIR; that
		-- must not read as an empty lockfile (see M.read).
		return nil, err
	end
	if data and #data == chunk then
		local stat = uv.fs_fstat(fd)
		if stat and stat.size > chunk then
			data = uv.fs_read(fd, stat.size, 0)
		end
	end
	return data
end

---@param path string
---@return table
function M.read(path)
	local fd, err = uv.fs_open(path, "r", 438)
	if not fd then
		-- Only a missing lockfile is "empty"; EACCES/EISDIR/etc. must not be
		-- read as zero entries and later overwritten as such.
		if err and err:find("ENOENT", 1, true) then
			return M.empty()
		end
		error(("could not read lockfile %s: %s"):format(path, tostring(err)), 0)
	end
	local raw, read_err = read_all(fd)
	uv.fs_close(fd)
	if read_err then
		error(("could not read lockfile %s: %s"):format(path, tostring(read_err)), 0)
	end
	if not raw or raw:match("^%s*$") then
		return M.empty()
	end
	local ok, decoded = pcall(vim.json.decode, raw)
	if not ok or type(decoded) ~= "table" then
		error(("invalid lockfile %s: %s"):format(path, tostring(decoded)), 0)
	end
	if type(decoded.plugins) ~= "table" then
		decoded.plugins = {}
	end
	decoded.version = type(decoded.version) == "number" and decoded.version or 1
	return decoded
end

--- Write atomically: a crash or full disk must not truncate the previous lockfile.
---@param path string
---@param lock table
function M.write(path, lock)
	local tmp = path .. ".tmp-" .. tostring(uv.os_getpid())
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	local data = vim.json.encode(lock, { indent = "  ", sort_keys = true }) .. "\n"
	local fd = assert(uv.fs_open(tmp, "w", 438))
	-- fs_write returns the byte count: a short write (full disk) is truthy
	-- and must not be renamed over the previous lockfile.
	local ok, err = pcall(function()
		assert(uv.fs_write(fd, data) == #data, "short write")
	end)
	uv.fs_close(fd)
	if not ok then
		uv.fs_unlink(tmp)
		error(("could not write lockfile %s: %s"):format(path, tostring(err)), 0)
	end
	local ok, err = uv.fs_rename(tmp, path)
	if not ok then
		uv.fs_unlink(tmp)
		error(("could not write lockfile %s: %s"):format(path, tostring(err)), 0)
	end
end

return M
