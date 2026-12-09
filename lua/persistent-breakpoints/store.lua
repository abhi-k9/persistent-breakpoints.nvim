-- Bounded JSON storage with validation, optimistic concurrency and atomic replace.
local M, uv = {}, vim.uv
local LIMIT = 4 * 1024 * 1024

local function absolute(path)
	-- Store keys can come from POSIX, Windows drive or UNC paths. Validate the
	-- form without consulting the host filesystem or changing the filename.
	return type(path) == "string"
		and not path:find("%z")
		and (path:sub(1, 1) == "/" or path:match("^%a:[/\\]") or path:sub(1, 2) == "\\\\")
end

-- Build a fresh file map from decoded JSON or a live DAP snapshot. Copy only
-- fields a future session can restore. Sorting by line lets capture compare
-- snapshots even if DAP returned signs in a different order.
function M.validate(data)
	assert(type(data) == "table" and (not vim.islist(data) or next(data) == nil), "expected file map")
	local result = {}
	for path, list in pairs(data) do
		assert(absolute(path), "breakpoint filename must be absolute")
		assert(type(list) == "table" and (vim.islist(list) or next(list) == nil), "expected breakpoint list")
		result[path] = {}
		local lines = {}
		for _, bp in ipairs(list) do
			assert(
				type(bp) == "table"
					and type(bp.line) == "number"
					and bp.line >= 1
					and bp.line <= 2147483647
					and bp.line % 1 == 0
					and not lines[bp.line],
				"invalid/duplicate breakpoint line"
			)
			lines[bp.line] = true
			local item = { line = bp.line }
			for _, key in ipairs({ "condition", "hitCondition", "logMessage" }) do
				assert(bp[key] == nil or type(bp[key]) == "string", "invalid " .. key)
				item[key] = bp[key]
			end
			result[path][#result[path] + 1] = item
		end
		table.sort(result[path], function(a, b)
			return a.line < b.line
		end)
	end
	return result
end

local function read(path)
	-- Only a missing file counts as absent. An unreadable versioned file must
	-- stop the caller before it can import legacy data or save an empty map.
	local stat, err, code = uv.fs_lstat(path)
	if not stat then
		if code == "ENOENT" then
			return nil
		end
		error(err)
	end
	assert(stat.type == "file" and stat.size <= LIMIT, "store is not a bounded regular file: " .. path)
	local fd = assert(uv.fs_open(path, "r", 0))
	local ok, value = pcall(function()
		-- Recheck the opened file since the path may have changed after lstat.
		local opened = assert(uv.fs_fstat(fd))
		assert(opened.type == "file" and opened.size <= LIMIT and opened.ino == stat.ino, "store changed during read")
		local raw = assert(uv.fs_read(fd, opened.size, 0))
		assert(#raw == opened.size, "short store read")
		return raw
	end)
	local closed, close_err = uv.fs_close(fd)
	assert(ok, value)
	assert(closed, close_err)
	return value
end

local function write_all(fd, encoded)
	-- libuv can complete only part of a write. Advance by the actual byte
	-- count and flush the complete document before the caller closes it.
	local offset = 0
	while offset < #encoded do
		local written = assert(uv.fs_write(fd, encoded:sub(offset + 1), offset))
		assert(written > 0, "short store write")
		offset = offset + written
	end
	assert(uv.fs_fsync(fd))
end

-- Export the plain file map for recovery. Opening with "wx" protects an
-- existing backup if the user picks the same name twice.
function M.export(path, data)
	local encoded = vim.json.encode(data)
	local fd = assert(uv.fs_open(path, "wx", 384))
	local ok, err = pcall(write_all, fd, encoded)
	local closed, close_err = uv.fs_close(fd)
	if not ok or not closed then
		uv.fs_unlink(path)
		error(err or close_err)
	end
end

function M.identity(cwd)
	-- Resolve aliases for existing projects while preserving literal names
	-- such as "$PROJECT" when normalizing the path.
	return vim.fs.normalize(uv.fs_realpath(cwd) or cwd, { expand_env = false })
end

function M.new(directory, cwd)
	local root = M.identity(cwd)
	assert(absolute(root), "project root must be absolute")
	local legacy = cwd:gsub(vim.fn.has("win32") == 1 and "[:/\\]" or "/", "_")
	-- Hash the full root because replacing separators with underscores can
	-- give distinct projects the same legacy filename.
	local self = { root = root, path = directory .. "/v1-" .. vim.fn.sha256(root) .. ".json" }
	-- Remember the exact bytes from load or the last verified save. A missing
	-- versioned store also needs a legacy baseline until migration completes.
	local baseline, legacy_baseline, loaded = nil, nil, false

	local function read_current()
		local raw = read(self.path)
		if raw then
			local envelope = vim.json.decode(raw)
			assert(type(envelope) == "table" and envelope.version == 1 and envelope.root == root,
				"unknown schema or project identity")
			return M.validate(envelope.breakpoints), raw
		end
		-- Legacy names are inherently ambiguous. Never modify/delete that source.
		local old = read(directory .. "/" .. legacy .. ".json")
		return old and M.validate(vim.json.decode(old)) or {}, nil, old
	end

	-- Conflict previews need fresh disk data without accepting it as our baseline.
	function self.peek()
		local ok, data, raw, old = pcall(read_current)
		if not ok then
			return nil, tostring(data)
		end
		return data, nil, raw, old
	end

	-- Loading accepts the bytes as this editor's starting point. A failed
	-- load disables saving until a later load succeeds.
	function self.load()
		local data, err
		data, err, baseline, legacy_baseline = self.peek()
		loaded = data ~= nil
		self.legacy = legacy_baseline ~= nil
		return data, err
	end

	function self.save(data)
		if not loaded then
			return false, "store could not be loaded; repair it before saving"
		end
		local lock, temporary, fd
		local ok, err = pcall(function()
			local encoded = vim.json.encode({ version = 1, root = root, breakpoints = M.validate(data) })
			assert(#encoded <= LIMIT, "breakpoint store exceeds 4 MiB")
			local stat = uv.fs_lstat(directory)
			if not stat then
				vim.fn.mkdir(directory, "p", 448)
			end
			assert((uv.fs_lstat(directory) or {}).type == "directory", "store directory must not be a symlink")
			-- Hold the lock from the stale-writer check through rename and readback.
			-- Otherwise two editors could both validate against the same old bytes.
			lock = assert(uv.fs_open(self.path .. ".lock", "wx", 384))
			assert(
				read(self.path) == baseline,
				"store changed in another editor. Export with :PBExport <file> before quitting"
			)
			if baseline == nil then
				-- Until the first versioned save, another editor could still
				-- have edited the legacy file we imported.
				assert(
					read(directory .. "/" .. legacy .. ".json") == legacy_baseline,
					"legacy store changed during migration. Export with :PBExport <file> before quitting"
				)
			end
			local opened, path = uv.fs_mkstemp(self.path .. ".tmp-XXXXXX")
			assert(opened, path)
			fd, temporary = opened, path
			write_all(fd, encoded)
			local closed, close_err = uv.fs_close(fd)
			fd = nil
			assert(closed, close_err)
			-- A sibling can be renamed over the destination in one operation.
			-- Unlinking the old store first would lose it if the rename failed.
			assert(uv.fs_rename(temporary, self.path))
			temporary = nil
			assert(read(self.path) == encoded, "store verification failed")
			baseline = encoded
		end)
		-- Release only resources this save acquired. In particular, failure
		-- to acquire the lock leaves the other writer's lock file in place.
		if fd then
			uv.fs_close(fd)
		end
		if temporary then
			uv.fs_unlink(temporary)
		end
		if lock then
			uv.fs_close(lock)
			uv.fs_unlink(self.path .. ".lock")
		end
		return ok, not ok and tostring(err) or nil
	end
	return self
end

return M
