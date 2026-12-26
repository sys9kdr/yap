--- Small filesystem helpers for lockfile/manifest persistence: full reads and unique-temp atomic writes that do
--- not follow an attacker-controlled fixed temp path and never rename a partial write over the old file.
local uv = vim.uv
local M = {}

local counter = 0

---@param path string
---@return string
function M.tmp_path(path)
	counter = counter + 1
	return ("%s.tmp-%d-%d-%d"):format(path, uv.os_getpid(), counter, uv.hrtime() % 1000000000)
end

--- Recognize only yap's generated temp/backup suffixes (`<id>.yap-tmp-<pid>-<n>` / `.yap-old-...`), not arbitrary
--- plugin ids that merely contain those substrings. The owner pid is returned so cleanup can leave another live
--- process's in-flight swap alone.
---@param name string
---@return string? base
---@return "tmp"|"old"|nil kind
---@return integer? pid
function M.parse_temp_name(name)
	local base, pid = name:match("^(.-)%.yap%-tmp%-(%d+)%-%d+$")
	if base and base ~= "" then
		return base, "tmp", tonumber(pid)
	end
	base, pid = name:match("^(.-)%.yap%-old%-(%d+)%-%d+$")
	if base and base ~= "" then
		return base, "old", tonumber(pid)
	end
	return nil, nil
end

--- Read the entire file at `path` (or nil when it cannot be opened). Reads in chunks so files larger than the first
--- buffer are not truncated.
---@param path string
---@return string?
function M.read_all(path)
	local fd = uv.fs_open(path, "r", 438)
	if not fd then
		return nil
	end
	local chunks = {}
	local offset = 0
	local chunk_size = 65536
	while true do
		local chunk = uv.fs_read(fd, chunk_size, offset)
		if not chunk or chunk == "" then
			break
		end
		chunks[#chunks + 1] = chunk
		offset = offset + #chunk
		if #chunk < chunk_size then
			break
		end
	end
	uv.fs_close(fd)
	return table.concat(chunks)
end

---@param fd integer
---@param data string
---@return boolean ok
---@return string? err
local function write_all(fd, data)
	local offset = 0
	while offset < #data do
		local written, err = uv.fs_write(fd, data:sub(offset + 1), offset)
		if not written or written <= 0 then
			return false, err or "short write"
		end
		offset = offset + written
	end
	return true
end

--- Write `data` to `path` atomically. Returns true on success; on failure the previous file is untouched and the
--- temporary file is removed.
---@param path string
---@param data string
---@return boolean ok
---@return string? err
function M.write(path, data)
	local parent = vim.fs.dirname(path)
	if parent and parent ~= "" then
		local ok, err = pcall(vim.fn.mkdir, parent, "p")
		if not ok then
			return false, ("could not create directory %s: %s"):format(parent, tostring(err))
		end
	end
	local tmp = M.tmp_path(path)
	local fd, open_err = uv.fs_open(tmp, "w", 438)
	if not fd then
		return false, ("could not open temporary file %s: %s"):format(tmp, tostring(open_err))
	end
	local ok, err = pcall(function()
		local written, werr = write_all(fd, data)
		if not written then
			error(werr or "short write", 0)
		end
		-- Best-effort durability; fsync failure is not fatal on filesystems that do not support it.
		pcall(uv.fs_fsync, fd)
	end)
	local closed, close_err = uv.fs_close(fd)
	if not ok or not closed then
		uv.fs_unlink(tmp)
		return false, tostring(err or close_err)
	end
	local renamed, rename_err = uv.fs_rename(tmp, path)
	if not renamed then
		uv.fs_unlink(tmp)
		return false, tostring(rename_err)
	end
	return true
end

return M
