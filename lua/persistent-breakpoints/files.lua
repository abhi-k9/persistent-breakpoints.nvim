-- File primitives shared by snapshots, the profile index and recovery exports.
-- Only the store knows which files belong to the same project transaction.
local M, uv = {}, vim.uv
local LIMIT = 4 * 1024 * 1024
local FILE_MODE = 384 -- 0600
local DIRECTORY_MODE = 448 -- 0700

function M.read(path, legacy)
	-- Only a missing file counts as absent. An unreadable versioned file must
	-- stop the caller before it can import legacy data or save an empty map.
	local stat, err, code = uv.fs_lstat(path)
	if not stat then
		-- A deep cwd can exceed the filesystem's single-component limit
		-- when flattened. The hashed store still has a valid short name.
		if code == "ENOENT" or (legacy and code == "ENAMETOOLONG" and #vim.fs.basename(path) > 255) then
			return nil
		end
		error(err)
	end
	assert(stat.type == "file" and stat.size <= LIMIT, "store is not a bounded regular file: " .. path)
	local fd = assert(uv.fs_open(path, "r", 0))
	local ok, value = pcall(function()
		-- Recheck the opened file since the path may have changed after lstat.
		local opened = assert(uv.fs_fstat(fd))
		assert(
			opened.type == "file" and opened.size == stat.size and opened.dev == stat.dev and opened.ino == stat.ino,
			"store changed during read"
		)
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
	assert(type(path) == "string" and path ~= "" and not path:find("%z"), "invalid export path")
	local encoded = vim.json.encode(data)
	local fd = assert(uv.fs_open(path, "wx", FILE_MODE))
	local ok, err = pcall(write_all, fd, encoded)
	local closed, close_err = uv.fs_close(fd)
	if not ok or not closed then
		uv.fs_unlink(path)
		error(err or close_err)
	end
end

function M.check_directory(directory)
	local stat, err, code = uv.fs_lstat(directory)
	if not stat and code == "ENOENT" then
		return false
	end
	assert(stat, err)
	assert(stat.type == "directory", "store directory must not be a symlink")
	return true
end

-- All writers hold the lock through the stale-data check and replacement.
-- Only the process that acquired the lock may remove it.
function M.with_lock(directory, path, commit)
	if not M.check_directory(directory) then
		vim.fn.mkdir(directory, "p", DIRECTORY_MODE)
		assert(M.check_directory(directory), "cannot create store directory")
	end
	local lock = assert(uv.fs_open(path, "wx", FILE_MODE))
	-- A stale-lock recovery attempt may have moved our file while DAP was
	-- staging a change. Compare the open handle to the current directory entry.
	local function owns_lock()
		local held = uv.fs_fstat(lock)
		local current = uv.fs_lstat(path)
		return held and current and held.dev == current.dev and held.ino == current.ino
	end
	local ok, err = pcall(commit, owns_lock)
	local release = owns_lock()
	uv.fs_close(lock)
	if release then
		uv.fs_unlink(path)
	end
	if not ok then
		error(err, 0)
	end
end

-- Verify the closed sibling before rename. A failed read can still cancel
-- the operation here. Once rename succeeds the replacement is committed.
function M.replace(path, encoded, owns_lock, before_publish)
	assert(#encoded <= LIMIT, "breakpoint store exceeds 4 MiB")
	local fd, temporary = uv.fs_mkstemp(path .. ".tmp-XXXXXX")
	assert(fd, temporary)
	local ok, err = pcall(function()
		write_all(fd, encoded)
		local closed, close_err = uv.fs_close(fd)
		fd = nil
		assert(closed, close_err)
		assert(M.read(temporary) == encoded, "store verification failed")
		-- A profile switch can still abort here if DAP cannot stage the
		-- destination. No user hooks run inside this transaction.
		if before_publish then
			before_publish()
		end
		assert(owns_lock(), "project lock changed in another editor")
		assert(uv.fs_rename(temporary, path))
	end)
	if not ok then
		if fd then
			uv.fs_close(fd)
		end
		uv.fs_unlink(temporary)
		error(err, 0)
	end
end

return M
