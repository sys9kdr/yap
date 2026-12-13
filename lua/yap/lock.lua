--- Lockfile persistence. The lockfile is intentionally small: identity, source, resolved revision, and the revision
--- constraint that produced it. It never records runtime state.
local M = {}

local uv = vim.uv

---@return string
function M.default_path()
	return vim.fs.joinpath(vim.fn.stdpath("config"), "yap-lock.json")
end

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
	local data = uv.fs_read(fd, chunk, 0)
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
	local fd = uv.fs_open(path, "r", 438)
	if not fd then
		return M.empty()
	end
	local raw = read_all(fd)
	uv.fs_close(fd)
	if not raw or raw == "" then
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
	local tmp = path .. ".tmp"
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	local data = vim.json.encode(lock, { indent = "  ", sort_keys = true }) .. "\n"
	local fd = assert(uv.fs_open(tmp, "w", 438))
	assert(uv.fs_write(fd, data))
	assert(uv.fs_close(fd))
	local ok, err = uv.fs_rename(tmp, path)
	if not ok then
		uv.fs_unlink(tmp)
		error(("could not write lockfile %s: %s"):format(path, tostring(err)), 0)
	end
end

return M
