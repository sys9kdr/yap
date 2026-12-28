--# selene: allow(undefined_variable)
-- Concatenated with tests/suite/*.lua into one chunk by tests/run.lua; helpers share lexical scope.
--------------------------------------------------------------------------
-- Runner (sequential, sharded, or cost-balanced parallel workers)
---------------------------------------------------------------------------

local SCRIPT = vim.fn.fnamemodify(source, ":p")
local DURATION_CACHE = vim.fs.joinpath(vim.fn.stdpath("cache"), "yap-test-durations.json")

local function die(msg)
	vim.api.nvim_err_writeln("yap tests: " .. tostring(msg))
	vim.fn.delete(TMP, "rf")
	vim.cmd("cq")
end

local function parse_runner_args(argv)
	local opts = {
		worker = false,
		indices = nil,
		shard = nil,
		jobs = nil,
		sequential = false,
		timings = false,
		fail_fast = false,
		no_cache = false,
	}
	local function fail(msg)
		error(msg, 0)
	end
	local i = 1
	local function value_for(flag)
		i = i + 1
		local v = argv[i]
		if v == nil then
			fail(flag .. " requires a value")
		end
		return v
	end
	while i <= #argv do
		local a = argv[i]
		if a == "--worker" then
			opts.worker = true
		elseif a == "--sequential" then
			opts.sequential = true
		elseif a == "--timings" then
			opts.timings = true
		elseif a == "--fail-fast" then
			opts.fail_fast = true
		elseif a == "--no-cache" then
			opts.no_cache = true
		elseif a == "--jobs" then
			local v = value_for(a)
			if not v:match("^%d+$") then
				fail("--jobs requires a positive integer")
			end
			local n = tonumber(v)
			if not n or n < 1 then
				fail("--jobs requires a positive integer")
			end
			opts.jobs = n
		elseif a == "--indices" then
			local v = value_for(a)
			if v == "" or not v:match("^[%d,]+$") or v:sub(1, 1) == "," or v:sub(-1) == "," or v:find(",,", 1, true) then
				fail("--indices expects comma-separated positive integers")
			end
			local map = {}
			for part in vim.gsplit(v, ",", { plain = true }) do
				local n = tonumber(part)
				if not n or n < 1 or n > #tests then
					fail(("--indices value %d is out of range 1..%d"):format(n or -1, #tests))
				end
				if map[n] then
					fail(("--indices contains duplicate index %d"):format(n))
				end
				map[n] = true
			end
			opts.indices = map
		elseif a == "--shard" then
			local v = value_for(a)
			local idx, total = v:match("^(%d+)/(%d+)$")
			if not idx then
				fail("--shard expects INDEX/TOTAL")
			end
			idx, total = tonumber(idx), tonumber(total)
			if not total or total < 1 then
				fail("--shard TOTAL must be a positive integer")
			end
			if not idx or idx < 1 or idx > total then
				fail(("--shard index %d is out of range 1..%d"):format(idx or -1, total))
			end
			opts.shard = { index = idx, total = total }
		else
			fail("unknown argument: " .. tostring(a))
		end
		i = i + 1
	end
	if opts.indices and opts.shard then
		fail("--indices and --shard cannot be combined")
	end
	return opts
end

local function configured_jobs(opts)
	local jobs = opts.jobs
	if not jobs then
		local raw = vim.env.YAP_TEST_JOBS
		if raw ~= nil and raw ~= "" then
			if not raw:match("^%d+$") then
				error("YAP_TEST_JOBS must be a positive integer", 0)
			end
			jobs = tonumber(raw)
			if not jobs or jobs < 1 then
				error("YAP_TEST_JOBS must be a positive integer", 0)
			end
		end
	end
	if not jobs then
		jobs = math.min(16, vim.uv.available_parallelism() or 4)
	end
	return math.max(1, jobs)
end

local function worker_timeout_ms()
	local raw = vim.env.YAP_TEST_WORKER_TIMEOUT_MS
	if raw == nil or raw == "" then
		return 300000
	end
	if not raw:match("^%d+$") then
		error("YAP_TEST_WORKER_TIMEOUT_MS must be a positive integer", 0)
	end
	local ms = tonumber(raw)
	if not ms or ms < 1 then
		error("YAP_TEST_WORKER_TIMEOUT_MS must be a positive integer", 0)
	end
	return ms
end

local function default_weight(name)
	if name:find("submodules are complete", 1, true) then
		return 12
	elseif name:find("partial", 1, true) or name:find("legacy", 1, true) then
		return 8
	elseif name:find("installer:", 1, true) then
		return 5
	elseif name:find("update: self-update", 1, true) then
		return 4
	elseif name:find("startup:", 1, true) then
		return 2
	end
	return 1
end

local MAX_CACHE_BYTES = 16 * 1024 * 1024

local function is_finite_positive(n)
	return type(n) == "number" and n == n and n > 0 and n < math.huge
end

local function is_finite_nonnegative(n)
	return type(n) == "number" and n == n and n >= 0 and n < math.huge
end

local function read_file_all(path, max_bytes)
	local fd = vim.uv.fs_open(path, "r", 438)
	if not fd then
		return nil
	end
	local stat = vim.uv.fs_fstat(fd)
	if not stat or type(stat.size) ~= "number" or stat.size < 0 or stat.size > max_bytes then
		vim.uv.fs_close(fd)
		return nil
	end
	local chunks = {}
	local offset = 0
	while offset < stat.size do
		local chunk = vim.uv.fs_read(fd, math.min(65536, stat.size - offset), offset)
		if not chunk or chunk == "" then
			vim.uv.fs_close(fd)
			return nil
		end
		chunks[#chunks + 1] = chunk
		offset = offset + #chunk
	end
	vim.uv.fs_close(fd)
	if offset ~= stat.size then
		return nil
	end
	return table.concat(chunks)
end

local function load_durations(no_cache)
	if no_cache then
		return {}
	end
	local raw = read_file_all(DURATION_CACHE, MAX_CACHE_BYTES)
	if not raw or raw == "" then
		return {}
	end
	local ok, decoded = pcall(vim.json.decode, raw)
	if not ok or type(decoded) ~= "table" then
		return {}
	end
	local durations = {}
	for name, value in pairs(decoded) do
		if type(name) == "string" and is_finite_positive(value) then
			durations[name] = value
		end
	end
	return durations
end

local STALE_LOCK_SECONDS = 60

local function lock_is_stale(st)
	if not st or type(st.mtime) ~= "table" or type(st.mtime.sec) ~= "number" then
		return false
	end
	return (os.time() - st.mtime.sec) > STALE_LOCK_SECONDS
end

local function same_file(a, b)
	if not a or not b or a.ino == nil or b.ino == nil or a.dev == nil or b.dev == nil then
		return false
	end
	return a.dev == b.dev and a.ino == b.ino
end

local function quarantine_stale_lock(lock_path, expected)
	local quarantine = ("%s.stale-%d-%d"):format(lock_path, vim.uv.os_getpid(), vim.uv.hrtime())
	if not vim.uv.fs_rename(lock_path, quarantine) then
		return false
	end
	local moved = vim.uv.fs_stat(quarantine)
	if same_file(moved, expected) then
		vim.uv.fs_unlink(quarantine)
		return true
	end
	-- We raced with the owner replacing the lock; put the newer lock back
	-- without clobbering anything that has appeared in the meantime. If the
	-- path was recreated, the displaced lock can no longer guard it, so drop
	-- the leftover file rather than leaving a stale temp behind.
	vim.uv.fs_link(quarantine, lock_path)
	vim.uv.fs_unlink(quarantine)
	return false
end

local function save_durations(results, no_cache)
	if no_cache then
		return
	end
	local dir = vim.fs.dirname(DURATION_CACHE)
	vim.fn.mkdir(dir, "p")
	local lock_path = DURATION_CACHE .. ".lock"
	local lock_fd
	local lock_stat
	local lock_token = ("%d-%d\n"):format(vim.uv.os_getpid(), vim.uv.hrtime())
	local deadline = vim.uv.hrtime() + 1000 * 1e6
	while not lock_fd do
		local fd, err = vim.uv.fs_open(lock_path, "wx", 384)
		if fd then
			lock_fd = fd
			if vim.uv.fs_write(fd, lock_token, 0) ~= #lock_token then
				lock_token = nil
			end
			lock_stat = vim.uv.fs_fstat(fd)
		elseif not err or not tostring(err):match("EEXIST") then
			return
		else
			local st = vim.uv.fs_stat(lock_path)
			local reclaimed = lock_is_stale(st) and quarantine_stale_lock(lock_path, st)
			if not reclaimed then
				if vim.uv.hrtime() >= deadline then
					return
				end
				vim.uv.sleep(5)
			end
		end
	end
	local function release()
		if lock_fd then
			pcall(vim.uv.fs_close, lock_fd)
			lock_fd = nil
		end
		if same_file(vim.uv.fs_stat(lock_path), lock_stat) then
			local owned = lock_token == nil or read_file_all(lock_path, 4096) == lock_token
			if owned then
				vim.uv.fs_unlink(lock_path)
			end
		end
	end
	local function cleanup_temps(keep_name)
		local base = vim.fs.basename(DURATION_CACHE)
		local prefix = base .. ".tmp-"
		local scan = vim.uv.fs_scandir(dir)
		if not scan then
			return
		end
		while true do
			local name = vim.uv.fs_scandir_next(scan)
			if not name then
				break
			end
			if name ~= keep_name and name:sub(1, #prefix) == prefix then
				vim.uv.fs_unlink(vim.fs.joinpath(dir, name))
			end
		end
	end
	-- Oversized/corrupt caches are ignored by load_durations; replacing them
	-- with the atomic rename below shrinks the cache instead of leaving it stuck.
	local durations = load_durations(false)
	for _, r in ipairs(results) do
		if type(r.name) == "string" and is_finite_positive(r.ms) then
			durations[r.name] = r.ms
		end
	end
	local data
	if next(durations) == nil then
		data = "{}\n"
	else
		local ok, encoded = pcall(vim.json.encode, durations, { sort_keys = true })
		if not ok or type(encoded) ~= "string" then
			cleanup_temps(nil)
			release()
			return
		end
		data = encoded .. "\n"
	end
	local tmp
	local tmp_fd
	for attempt = 1, 5 do
		tmp = ("%s.tmp-%d-%d-%d"):format(DURATION_CACHE, vim.uv.os_getpid(), vim.uv.hrtime(), attempt)
		local fd = vim.uv.fs_open(tmp, "wx", 384)
		if fd then
			tmp_fd = fd
			break
		end
	end
	if not tmp_fd then
		cleanup_temps(nil)
		release()
		return
	end
	cleanup_temps(vim.fs.basename(tmp))
	local write_ok = true
	local offset = 0
	while offset < #data do
		local written = vim.uv.fs_write(tmp_fd, data:sub(offset + 1), offset)
		if not written or written <= 0 then
			write_ok = false
			break
		end
		offset = offset + written
	end
	if write_ok then
		pcall(vim.uv.fs_fsync, tmp_fd)
	end
	local close_ok = vim.uv.fs_close(tmp_fd)
	if not write_ok or not close_ok or offset ~= #data then
		vim.uv.fs_unlink(tmp)
		cleanup_temps(nil)
		release()
		return
	end
	if not vim.uv.fs_rename(tmp, DURATION_CACHE) then
		vim.uv.fs_unlink(tmp)
	end
	cleanup_temps(nil)
	release()
end

local function selected_indices(opts)
	local selected = {}
	local count = 0
	if opts.indices then
		for idx in pairs(opts.indices) do
			selected[idx] = true
			count = count + 1
		end
	elseif opts.shard then
		for i = opts.shard.index, #tests, opts.shard.total do
			selected[i] = true
			count = count + 1
		end
	else
		for i = 1, #tests do
			selected[i] = true
			count = count + 1
		end
	end
	if count == 0 then
		error("selection matched no tests", 0)
	end
	return selected
end

local function run_tests(selected, opts, results, skipped)
	skipped = skipped or {}
	local aborted = false
	for idx, case in ipairs(tests) do
		if selected[idx] then
			if aborted then
				skipped[idx] = true
			else
				local t0 = vim.uv.hrtime()
				local ok, err = pcall(case.fn)
				local ms = (vim.uv.hrtime() - t0) / 1e6
				local result = {
					index = idx,
					name = case.name,
					ok = ok,
					ms = ms,
					err = ok and nil or tostring(err),
				}
				results[#results + 1] = result
				if opts.timings then
					print(("TIME %7.1fms  %s"):format(ms, case.name))
				end
				if not ok and opts.fail_fast then
					aborted = true
				end
			end
		end
	end
	return skipped
end

local function index_results(results)
	local by_index = {}
	for _, r in ipairs(results) do
		by_index[r.index] = r
	end
	return by_index
end

local function report_results(selected, by_index, skipped, failures)
	local passed, failed, skipped_count = 0, 0, 0
	for idx, case in ipairs(tests) do
		if selected[idx] then
			local r = by_index[idx]
			if r then
				if r.ok then
					passed = passed + 1
					print("PASS " .. case.name)
				else
					failed = failed + 1
					print("FAIL " .. case.name .. ": " .. tostring(r.err))
				end
			elseif skipped and skipped[idx] then
				skipped_count = skipped_count + 1
				print("SKIP " .. case.name)
			else
				failed = failed + 1
				local reason = failures and failures[idx] or "no worker result"
				print("FAIL " .. case.name .. ": " .. tostring(reason))
			end
		end
	end
	print(("\n%d passed, %d failed, %d skipped"):format(passed, failed, skipped_count))
	return failed
end

local function make_shards(indices, jobs, weights)
	local order = {}
	for i, idx in ipairs(indices) do
		order[i] = idx
	end
	table.sort(order, function(a, b)
		local wa = weights[tests[a].name] or default_weight(tests[a].name)
		local wb = weights[tests[b].name] or default_weight(tests[b].name)
		if wa ~= wb then
			return wa > wb
		end
		return a < b
	end)
	local shards = {}
	for i = 1, jobs do
		shards[i] = { indices = {}, weight = 0 }
	end
	for _, idx in ipairs(order) do
		local best = 1
		for j = 2, jobs do
			if shards[j].weight < shards[best].weight then
				best = j
			end
		end
		table.insert(shards[best].indices, idx)
		shards[best].weight = shards[best].weight + (weights[tests[idx].name] or default_weight(tests[idx].name))
	end
	for _, shard in ipairs(shards) do
		table.sort(shard.indices)
	end
	return shards
end

local function trim_output(text, limit)
	limit = limit or 2000
	text = tostring(text or ""):gsub("%s+$", "")
	if #text > limit then
		return text:sub(1, limit) .. "..."
	end
	return text
end

local function is_sequence(tbl)
	if type(tbl) ~= "table" then
		return false, 0
	end
	local max_index = 0
	for k in pairs(tbl) do
		if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
			return false, 0
		end
		if k > max_index then
			max_index = k
		end
	end
	for i = 1, max_index do
		if tbl[i] == nil then
			return false, 0
		end
	end
	return true, max_index
end

local function validate_worker_payload(payload, expected, opts)
	local ok, list = pcall(vim.json.decode, payload)
	if not ok then
		return nil, "invalid JSON: " .. tostring(list)
	end
	local is_seq, count = is_sequence(list)
	if not is_seq then
		return nil, "payload is not a list"
	end
	local seen = {}
	local validated = {}
	local has_failure = false
	for i = 1, count do
		local r = list[i]
		if type(r) ~= "table" then
			return nil, ("entry %d is not an object"):format(i)
		end
		local idx = r.index
		if type(idx) ~= "number" or idx < 1 or idx % 1 ~= 0 then
			return nil, ("entry %d has an invalid index"):format(i)
		end
		if not expected[idx] then
			return nil, ("unexpected test index %d"):format(idx)
		end
		if seen[idx] then
			return nil, ("duplicate test index %d"):format(idx)
		end
		seen[idx] = true
		if type(r.name) ~= "string" or r.name ~= tests[idx].name then
			return nil, ("name mismatch for test index %d"):format(idx)
		end
		if type(r.ok) ~= "boolean" then
			return nil, ("missing ok flag for test index %d"):format(idx)
		end
		if not is_finite_nonnegative(r.ms) then
			return nil, ("invalid duration for test index %d"):format(idx)
		end
		if r.ok then
			if r.err ~= nil and type(r.err) ~= "string" then
				return nil, ("invalid error field for test index %d"):format(idx)
			end
		else
			if type(r.err) ~= "string" then
				return nil, ("missing error for failed test index %d"):format(idx)
			end
			has_failure = true
		end
		validated[#validated + 1] = {
			index = idx,
			name = r.name,
			ok = r.ok,
			ms = r.ms,
			err = r.err,
		}
	end
	local missing = {}
	for idx in pairs(expected) do
		if not seen[idx] then
			missing[#missing + 1] = idx
		end
	end
	table.sort(missing)
	if #missing > 0 and not (opts.fail_fast and has_failure) then
		return nil, "missing results for indices: " .. table.concat(missing, ",")
	end
	return validated, missing, has_failure
end

local function extract_time_lines(stdout)
	local lines = {}
	for line in vim.gsplit(stdout or "", "\n", { plain = true }) do
		if line:sub(1, 5) == "TIME " then
			lines[#lines + 1] = line
		end
	end
	return lines
end

local function cleanup_worker_tmp(pid)
	if not pid then
		return
	end
	local path = vim.fs.joinpath(vim.fn.stdpath("cache"), "yap-tests-" .. tostring(pid))
	vim.fn.delete(path, "rf")
end

local WORKER_TERM_GRACE_NS = 500 * 1e6
local WORKER_REAP_TIMEOUT_MS = 2000

local function process_group_alive(pid)
	if type(pid) ~= "number" or pid <= 0 then
		return false
	end
	local ok, err = vim.uv.kill(-pid, 0)
	if ok == 0 then
		return true
	end
	if err and tostring(err):match("EPERM") then
		return true
	end
	return false
end

local function signal_worker_group(state, sig)
	if state.pid and state.pid > 0 then
		pcall(vim.uv.kill, -state.pid, sig)
	end
	if state.handle and not state.exited then
		pcall(function()
			state.handle:kill(sig)
		end)
	end
end

local function close_worker_io(state)
	if state.stdout_pipe then
		local pipe = state.stdout_pipe
		state.stdout_pipe = nil
		pcall(function()
			pipe:close()
		end)
	end
	if state.stderr_pipe then
		local pipe = state.stderr_pipe
		state.stderr_pipe = nil
		pcall(function()
			pipe:close()
		end)
	end
	if state.handle then
		local handle = state.handle
		state.handle = nil
		pcall(function()
			handle:close()
		end)
	end
end

local function start_worker(state, args, timeout_ms)
	local stdout = vim.uv.new_pipe(false)
	local stderr = vim.uv.new_pipe(false)
	state.stdout_pipe = stdout
	state.stderr_pipe = stderr
	state.stdout_chunks = {}
	state.stderr_chunks = {}
	state.stdout_eof = false
	state.stderr_eof = false
	local spawn_args = {}
	for i = 2, #args do
		spawn_args[#spawn_args + 1] = args[i]
	end
	-- detached=true calls setsid() in the child so the worker becomes a
	-- process-group leader; signalling -pid reaches its descendants too.
	local handle, err = vim.uv.spawn(args[1], {
		args = spawn_args,
		detached = true,
		stdio = { nil, stdout, stderr },
	}, function(code, signal)
		state.exited = true
		state.exit_code = code
		state.exit_signal = signal
	end)
	if not handle then
		state.stdout_pipe = nil
		state.stderr_pipe = nil
		pcall(function()
			stdout:close()
		end)
		pcall(function()
			stderr:close()
		end)
		return nil, err
	end
	state.handle = handle
	state.pid = handle:get_pid()
	state.deadline_ns = vim.uv.hrtime() + timeout_ms * 1e6
	local function capture(pipe, chunks, eof_key)
		pipe:read_start(function(_, data)
			if data then
				chunks[#chunks + 1] = data
			else
				state[eof_key] = true
				pcall(function()
					pipe:close()
				end)
			end
		end)
	end
	capture(stdout, state.stdout_chunks, "stdout_eof")
	capture(stderr, state.stderr_chunks, "stderr_eof")
	return true
end

local function run_parallel(opts, durations, selected, jobs, timeout_ms)
	local indices = {}
	for idx = 1, #tests do
		if selected[idx] then
			indices[#indices + 1] = idx
		end
	end
	jobs = math.max(1, math.min(jobs, #indices))
	local shards = make_shards(indices, jobs, durations)
	local results_by_index = {}
	local skipped = {}
	local failures = {}
	local worker_errors = {}
	local states = {}
	local spawned_pids = {}
	local active = 0
	local aborted = false

	local function mark_shard_skipped(state)
		for _, idx in ipairs(state.indices) do
			if not results_by_index[idx] and not failures[idx] then
				skipped[idx] = true
			end
		end
	end

	local function mark_shard_failed(state, reason)
		for _, idx in ipairs(state.indices) do
			if not results_by_index[idx] then
				failures[idx] = reason
			end
		end
	end

	local function request_termination(state)
		if state.group_gone or not state.pid then
			return
		end
		if state.exited and not process_group_alive(state.pid) then
			state.group_gone = true
			return
		end
		if state.terminated_at then
			return
		end
		signal_worker_group(state, 15)
		state.terminated_at = vim.uv.hrtime()
	end

	local function abort_others(current)
		if aborted then
			return
		end
		aborted = true
		for _, st in ipairs(states) do
			if st ~= current and not st.finished then
				if st.status == "running" then
					st.status = "cancelled"
					mark_shard_skipped(st)
					request_termination(st)
				elseif st.status == "pending" then
					st.status = "cancelled"
					st.finished = true
					mark_shard_skipped(st)
				end
			end
		end
	end

	local function on_worker_exit(state, res)
		if state.finished then
			return
		end
		state.finished = true
		active = active - 1
		state.time_lines = extract_time_lines(res.stdout)
		if state.status == "cancelled" then
			return
		end
		state.status = "done"
		local shard_idx = state.shard_idx
		if state.timed_out or res.code == 124 then
			worker_errors[#worker_errors + 1] = { shard = shard_idx, msg = "worker timed out" }
			mark_shard_failed(state, ("worker %d timed out"):format(shard_idx))
			if opts.fail_fast then
				abort_others(state)
			end
			return
		end
		local payload
		for line in vim.gsplit(res.stdout or "", "\n", { plain = true }) do
			local m = line:match("^__YAP_TEST_RESULTS__(.*)$")
			if m then
				payload = m
			end
		end
		local abnormal = (res.code ~= 0) or ((res.signal or 0) ~= 0)
		if not payload then
			local detail = trim_output(res.stderr ~= "" and res.stderr or res.stdout or "")
			local msg
			if abnormal then
				local suffix = detail ~= "" and (": " .. detail) or ""
				msg = ("worker crashed (code %s, signal %s)%s"):format(tostring(res.code), tostring(res.signal or 0), suffix)
			else
				msg = "worker produced no results" .. (detail ~= "" and (": " .. detail) or "")
			end
			worker_errors[#worker_errors + 1] = { shard = shard_idx, msg = msg }
			mark_shard_failed(state, ("worker %d failed"):format(shard_idx))
			if opts.fail_fast then
				abort_others(state)
			end
			return
		end
		local validated, missing, has_failure = validate_worker_payload(payload, state.expected, opts)
		if not validated then
			worker_errors[#worker_errors + 1] = { shard = shard_idx, msg = "invalid worker payload: " .. tostring(missing) }
			mark_shard_failed(state, ("worker %d invalid payload"):format(shard_idx))
			if opts.fail_fast then
				abort_others(state)
			end
			return
		end
		if abnormal and not has_failure then
			local detail = trim_output(res.stderr or res.stdout or "")
			local suffix = detail ~= "" and (": " .. detail) or ""
			worker_errors[#worker_errors + 1] = {
				shard = shard_idx,
				msg = ("worker exited with code %s without a failure result%s"):format(tostring(res.code), suffix),
			}
			mark_shard_failed(state, ("worker %d failed"):format(shard_idx))
			if opts.fail_fast then
				abort_others(state)
			end
			return
		end
		for _, r in ipairs(validated) do
			results_by_index[r.index] = r
		end
		for _, idx in ipairs(missing) do
			skipped[idx] = true
		end
		if has_failure and opts.fail_fast then
			abort_others(state)
		end
	end

	local function finalize_worker(state)
		local res = {
			code = state.exit_code,
			signal = state.exit_signal,
			stdout = table.concat(state.stdout_chunks or {}),
			stderr = table.concat(state.stderr_chunks or {}),
		}
		close_worker_io(state)
		on_worker_exit(state, res)
	end

	local function tick()
		local now = vim.uv.hrtime()
		for _, st in ipairs(states) do
			if not st.finished then
				if
					st.status == "running"
					and not st.exited
					and not st.timed_out
					and st.deadline_ns
					and now >= st.deadline_ns
				then
					st.timed_out = true
					request_termination(st)
					if opts.fail_fast then
						abort_others(st)
					end
				end
				if st.pid and not st.group_gone then
					if st.exited and not process_group_alive(st.pid) then
						st.group_gone = true
					else
						if (st.exited or st.timed_out or st.status == "cancelled") and not st.terminated_at then
							request_termination(st)
						end
						if st.terminated_at then
							if st.exited and not process_group_alive(st.pid) then
								st.group_gone = true
							elseif now - st.terminated_at >= WORKER_TERM_GRACE_NS and not st.kill_sent then
								signal_worker_group(st, 9)
								st.kill_sent = true
								st.kill_sent_at = now
							end
						end
					end
				end
				if st.pid and st.exited and st.group_gone and st.stdout_eof and st.stderr_eof and not st.finished then
					finalize_worker(st)
				end
			end
		end
		return active == 0
	end

	local base_args = { "nvim", "-l", SCRIPT, "--worker" }
	if opts.fail_fast then
		base_args[#base_args + 1] = "--fail-fast"
	end
	if opts.timings then
		base_args[#base_args + 1] = "--timings"
	end
	if opts.no_cache then
		base_args[#base_args + 1] = "--no-cache"
	end
	for shard_idx, shard in ipairs(shards) do
		local expected = {}
		for _, idx in ipairs(shard.indices) do
			expected[idx] = true
		end
		local state = {
			shard_idx = shard_idx,
			indices = shard.indices,
			expected = expected,
			status = "pending",
			finished = false,
			exited = false,
			timed_out = false,
			group_gone = false,
		}
		states[shard_idx] = state
		if aborted then
			state.status = "cancelled"
			state.finished = true
			mark_shard_skipped(state)
		else
			local args = {}
			for _, v in ipairs(base_args) do
				args[#args + 1] = v
			end
			args[#args + 1] = "--indices"
			args[#args + 1] = table.concat(shard.indices, ",")
			state.status = "running"
			active = active + 1
			local ok, started, err = pcall(start_worker, state, args, timeout_ms)
			if not ok or not started then
				state.status = "done"
				state.finished = true
				active = active - 1
				worker_errors[#worker_errors + 1] = {
					shard = shard_idx,
					msg = "failed to start worker: " .. tostring(ok and err or started),
				}
				mark_shard_failed(state, ("worker %d failed to start"):format(shard_idx))
				if opts.fail_fast then
					abort_others(state)
				end
			else
				spawned_pids[#spawned_pids + 1] = state.pid
			end
		end
	end
	local wait_ok = vim.wait(timeout_ms + 10000, tick, 5)
	if not wait_ok or active > 0 then
		local now = vim.uv.hrtime()
		for _, st in ipairs(states) do
			if not st.finished and st.pid then
				if st.status == "running" then
					st.timed_out = true
				end
				if not st.kill_sent then
					signal_worker_group(st, 9)
					st.kill_sent = true
					st.kill_sent_at = now
				end
				st.terminated_at = st.terminated_at or now
			end
		end
		vim.wait(WORKER_REAP_TIMEOUT_MS, tick, 5)
		for _, st in ipairs(states) do
			if not st.finished then
				if st.status == "running" then
					st.timed_out = true
				end
				local res = {
					code = st.exited and st.exit_code or 124,
					signal = st.exit_signal or 0,
					stdout = table.concat(st.stdout_chunks or {}),
					stderr = table.concat(st.stderr_chunks or {}),
				}
				close_worker_io(st)
				on_worker_exit(st, res)
			end
		end
	end
	for _, pid in ipairs(spawned_pids) do
		if process_group_alive(pid) then
			pcall(vim.uv.kill, -pid, 9)
			vim.wait(WORKER_REAP_TIMEOUT_MS, function()
				return not process_group_alive(pid)
			end, 5)
		end
		-- Never remove a worker's temporary tree while descendants are alive.
		if not process_group_alive(pid) then
			cleanup_worker_tmp(pid)
		end
	end
	table.sort(worker_errors, function(a, b)
		return a.shard < b.shard
	end)
	for _, e in ipairs(worker_errors) do
		print(("worker %d failed: %s"):format(e.shard, e.msg))
	end
	if opts.timings then
		for _, st in ipairs(states) do
			for _, line in ipairs(st.time_lines or {}) do
				print(line)
			end
		end
	end
	return results_by_index, skipped, failures
end

local function main()
	local ok_opts, opts = pcall(parse_runner_args, arg or {})
	if not ok_opts then
		die(opts)
	end
	local ok_jobs, jobs = pcall(configured_jobs, opts)
	if not ok_jobs then
		die(jobs)
	end
	local ok_timeout, timeout_ms = pcall(worker_timeout_ms)
	if not ok_timeout then
		die(timeout_ms)
	end
	local ok_selected, selected = pcall(selected_indices, opts)
	if not ok_selected then
		die(selected)
	end
	local durations = load_durations(opts.no_cache)
	if opts.worker or opts.sequential or opts.shard or jobs == 1 then
		local results = {}
		local skipped = {}
		run_tests(selected, opts, results, skipped)
		if opts.worker then
			local ok_encode, encoded = pcall(vim.json.encode, results)
			if not ok_encode or type(encoded) ~= "string" then
				vim.api.nvim_err_writeln("yap tests: failed to encode worker results")
				vim.fn.delete(TMP, "rf")
				vim.cmd("cq")
			end
			-- Neovim 0.12 routes `print()` in `-l` scripts to stderr; the parent worker parser reads stdout.
			io.write("__YAP_TEST_RESULTS__" .. encoded .. "\n")
			io.flush()
			vim.fn.delete(TMP, "rf")
			for _, r in ipairs(results) do
				if not r.ok then
					vim.cmd("cq")
				end
			end
			return
		end
		if not opts.shard then
			save_durations(results, opts.no_cache)
		end
		local failed = report_results(selected, index_results(results), skipped, nil)
		vim.fn.delete(TMP, "rf")
		if failed > 0 then
			vim.cmd("cq")
		end
		return
	end
	local results_by_index, skipped, failures = run_parallel(opts, durations, selected, jobs, timeout_ms)
	local flat_results = {}
	for _, r in pairs(results_by_index) do
		flat_results[#flat_results + 1] = r
	end
	save_durations(flat_results, opts.no_cache)
	local failed = report_results(selected, results_by_index, skipped, failures)
	vim.fn.delete(TMP, "rf")
	if failed > 0 then
		vim.cmd("cq")
	end
end

main()
