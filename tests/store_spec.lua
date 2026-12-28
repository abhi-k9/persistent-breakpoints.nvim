-- Test the on-disk format and save protocol with real files in a temporary
-- directory. Fresh Store instances model editors with independent baselines.
local assert = require("luassert")

describe("breakpoint storage", function()
	local Store = require("persistent-breakpoints.store")
	local root, dir, store, originals
	local points = {
		["/src/雪 space #%.cpp"] = {
			{ line = 2 },
			{ line = 3, condition = "x > 0", hitCondition = ">= 5", logMessage = "x={x}" },
		},
	}
	before_each(function()
		root = vim.fn.tempname()
		vim.fn.mkdir(root, "p")
		dir = root .. "/checkpoints"
		store = Store.new(dir, root)
		originals = {}
	end)
	after_each(function()
		for key, value in pairs(originals) do
			vim.uv[key] = value
		end
		vim.fn.delete(root, "rf")
	end)
	local function fault(key, callback)
		-- Replace one libuv operation so the test can fail at a specific stage
		-- of saving. after_each restores it even if an assertion fails.
		originals[key] = vim.uv[key]
		vim.uv[key] = callback
	end
	local function raw()
		-- Compare the stored text so re-encoding equivalent JSON still counts
		-- as a change when testing a rejected write.
		return table.concat(vim.fn.readfile(store.path), "\n")
	end
	local function seed()
		assert.same({}, store.load())
		assert.is_true(store.save(points))
	end

	it("initializes lazily and round-trips all fields without transient adapter state", function()
		assert.same({}, store.load())
		assert.equals(0, vim.fn.isdirectory(dir))
		local input = vim.deepcopy(points)
		input["/src/雪 space #%.cpp"][1].state = { id = 99, verified = false }
		assert.is_true(store.save(input))
		assert.same(points, Store.new(dir, root).load())
		assert.equals(1, vim.json.decode(raw()).version)
	end)
	it("distinguishes an absent store from an explicitly cleared store", function()
		seed()
		assert.is_true(store.save({}))
		assert.same({}, Store.new(dir, root).load())
	end)
	it("separates colliding legacy names and preserves native path strings", function()
		assert.is_not.equals(Store.new(dir, "/a_b/c").path, Store.new(dir, "/a/b_c").path)
		assert.is_not.equals(Store.new(dir, "C:/a_b/c").path, Store.new(dir, "C:/a/b_c").path)
		local input = { ["C:\\雪 space\\a.cpp"] = { { line = 1 } }, ["\\\\host\\share\\x.py"] = {} }
		assert.same(input, require("persistent-breakpoints.records").validate(input))
	end)
	it("keeps literal environment references in project directory names distinct", function()
		local previous = vim.env.PERSIST_BP_PROJECT
		vim.env.PERSIST_BP_PROJECT = "expanded"
		local literal = Store.new(dir, root .. "/$PERSIST_BP_PROJECT")
		local expanded = Store.new(dir, root .. "/expanded")
		vim.env.PERSIST_BP_PROJECT = previous
		assert.is_not.equals(expanded.path, literal.path)
	end)

	it("imports legacy fields without changing the original, including after clear", function()
		vim.fn.mkdir(dir, "p")
		local legacy = dir .. "/" .. root:gsub(vim.fn.has("win32") == 1 and "[:/\\]" or "/", "_") .. ".json"
		local text = vim.json.encode(points)
		vim.fn.writefile({ text }, legacy)
		assert.same(points, store.load())
		assert.equals(0, vim.fn.filereadable(store.path))
		assert.is_true(store.save(points))
		assert.same(points, Store.new(dir, root).load())
		assert.is_true(store.save({}))
		assert.same({}, Store.new(dir, root).load())
		assert.equals(text, table.concat(vim.fn.readfile(legacy), "\n"))
	end)
	it("blocks corrupt, truncated and unknown-schema stores without replacing them", function()
		seed()
		for _, text in ipairs({ "{", "null", '{"version":2}', '{"version":1,"breakpoints":[]}' }) do
			vim.fn.writefile({ text }, store.path)
			local reader = Store.new(dir, root)
			local state, err = reader.load()
			assert.is_nil(state)
			assert.is_string(err)
			assert.is_false(reader.save({}))
			assert.equals(text, raw())
		end
	end)
	it("rejects malformed breakpoint fields and relative traversal filenames", function()
		seed()
		local original = raw()
		for _, invalid in ipairs({
			{ ["../escape"] = {} },
			{ ["/x"] = { { line = 0 } } },
			{ ["/x"] = { { line = 1, condition = {} } } },
			{ ["/x"] = { { line = 1 }, { line = 1 } } },
		}) do
			assert.is_false(store.save(invalid))
			assert.equals(original, raw())
		end
	end)
	it("preserves the previous bytes on failed rename and permits a safe retry", function()
		seed()
		local original = raw()
		fault("fs_rename", function()
			return nil, "injected rename failure"
		end)
		assert.is_false(store.save({}))
		assert.equals(original, raw())
		assert.is_nil(vim.uv.fs_stat(store.path .. ".lock"))
		vim.uv.fs_rename = originals.fs_rename
		assert.is_true(store.save({}))
	end)
	it("cancels a clear before replacement if the staged bytes cannot be verified", function()
		seed()
		local original, open = raw(), vim.uv.fs_open
		fault("fs_open", function(path, flags, mode)
			if path:find(".tmp-", 1, true) and flags == "r" then
				return nil, "injected verification failure"
			end
			return open(path, flags, mode)
		end)
		assert.is_false(store.save({}))
		assert.equals(original, raw())
		assert.same({ vim.fn.fnamemodify(store.path, ":t") }, vim.fn.readdir(dir))
		vim.uv.fs_open = originals.fs_open
		assert.is_true(store.save({}))
	end)
	it("treats rename as the commit point and remembers the new bytes on retry", function()
		seed()
		local open, rename = vim.uv.fs_open, vim.uv.fs_rename
		local committed = false
		fault("fs_rename", function(from, to)
			local ok, err = rename(from, to)
			committed = ok and to == store.path
			return ok, err
		end)
		fault("fs_open", function(path, flags, mode)
			if committed and path == store.path and flags == "r" then
				return nil, "read after commit"
			end
			return open(path, flags, mode)
		end)
		assert.is_true(store.save({}))
		assert.is_true(committed)
		vim.uv.fs_open = originals.fs_open
		assert.same({}, Store.new(dir, root).load())
		assert.is_true(store.save(points))
	end)
	it("keeps stale-writer detection after a failed reload", function()
		seed()
		local other = Store.new(dir, root)
		assert.same(points, other.load())
		fault("fs_read", function()
			return nil, "transient read failure"
		end)
		assert.is_nil(store.load())
		vim.uv.fs_read = originals.fs_read
		assert.is_true(other.save({}))
		assert.is_false(store.save(points))
		assert.same({}, other.load())
	end)
	it("preserves previous bytes on write and fsync failures", function()
		seed()
		local original = raw()
		for _, key in ipairs({ "fs_write", "fs_fsync" }) do
			fault(key, function()
				return nil, "injected failure"
			end)
			assert.is_false(store.save({}))
			assert.equals(original, raw())
			vim.uv[key] = originals[key]
		end
	end)
	it("releases the export filename after a failed flush so recovery can be retried", function()
		local path = root .. "/backup.json"
		fault("fs_fsync", function()
			return nil, "injected flush failure"
		end)
		assert.has_error(function()
			Store.export(path, points)
		end)
		assert.is_nil(vim.uv.fs_lstat(path))
		vim.uv.fs_fsync = originals.fs_fsync
		Store.export(path, points)
		assert.same(points, vim.json.decode(vim.fn.readfile(path)[1]))
	end)
	it("finishes partial writes before committing", function()
		assert.same({}, store.load())
		local write = vim.uv.fs_write
		fault("fs_write", function(fd, text, offset)
			return write(fd, text:sub(1, 7), offset)
		end)
		assert.is_true(store.save(points))
		assert.same(points, Store.new(dir, root).load())
	end)
	it("detects stale writers instead of losing another editor's changes", function()
		seed()
		local other = Store.new(dir, root)
		assert.same(points, other.load())
		assert.is_true(store.save({}))
		assert.is_false(other.save(points))
		assert.same({}, Store.new(dir, root).load())
	end)
	it("aborts publication without unlinking a replacement writer's lock", function()
		seed()
		local lock = store.path .. ".lock"
		local saved = store.save({}, function()
			assert(vim.uv.fs_rename(lock, lock .. ".old"))
			assert.equals(0, vim.fn.writefile({ "replacement" }, lock))
		end)
		assert.is_false(saved)
		assert.same({ "replacement" }, vim.fn.readfile(lock))
		assert.same(points, store.load())
	end)

	it("does not steal a lock left by an interrupted writer", function()
		seed()
		local fd = assert(vim.uv.fs_open(store.path .. ".lock", "wx", 384))
		vim.uv.fs_close(fd)
		assert.is_false(store.save({}))
		assert.is_truthy(vim.uv.fs_stat(store.path .. ".lock"))
		assert.same(points, Store.new(dir, root).load())
	end)
	it("can initialize a hashed store when the legacy filename exceeds the filesystem limit", function()
		local deep = root .. ("/component"):rep(30)
		local nested = Store.new(dir, deep)
		assert.same({}, nested.load())
		assert.is_true(nested.save(points))
		assert.same(points, Store.new(dir, deep).load())
	end)

	local function symlink(target, path, flags)
		local linked, err, code = vim.uv.fs_symlink(target, path, flags)
		if not linked and vim.fn.has("win32") == 1 and (code == "EPERM" or code == "EACCES") then
			pending("Windows account lacks symlink privileges")
			return false
		end
		assert(linked, err)
		return true
	end

	it("rejects a redirected store directory on reads and writes", function()
		seed()
		local target = root .. "/moved"
		assert(vim.uv.fs_rename(dir, target))
		if not symlink(target, dir, { dir = true }) then
			return
		end
		assert.is_nil(store.peek())
		assert.is_nil(store.load())
		assert.is_false(store.save({}))
		assert.same(points, Store.new(target, root).load())
	end)

	it("rejects a file that changed size between inspection and open", function()
		seed()
		local fstat = vim.uv.fs_fstat
		fault("fs_fstat", function(fd)
			local stat = assert(fstat(fd))
			stat.size = stat.size - 1
			return stat
		end)
		local data, err = store.load()
		assert.is_nil(data)
		assert.matches("store changed during read", err)
	end)

	it("rejects store symlinks without touching their targets", function()
		vim.fn.mkdir(dir, "p")
		local target = root .. "/target"
		vim.fn.writefile({ "keep" }, target)
		if not symlink(target, store.path) then
			return
		end
		assert.is_nil(store.load())
		assert.is_false(store.save({}))
		assert.same({ "keep" }, vim.fn.readfile(target))
	end)
	it("treats denied reads as failures rather than empty stores", function()
		seed()
		local open = vim.uv.fs_open
		fault("fs_open", function(path, flags, mode)
			if path == store.path and flags == "r" then
				return nil, "EACCES: denied"
			end
			return open(path, flags, mode)
		end)
		assert.is_nil(store.load())
		assert.is_false(store.save({}))
	end)

	-- Keep profile filesystem coverage in the suite run on native Windows
	-- and macOS too. The callback here stands in for DAP staging.
	local Profiles = require("persistent-breakpoints.profiles")
	local function change(action, name, new_name)
		local plan, err = Profiles.plan(store.index, action, name, new_name)
		if not plan then
			return false, err
		end
		return store.change(plan, points, function() end)
	end

	it("validates portable names and never uses display text in a filename", function()
		seed()
		for _, name in ipairs({
			"",
			" ",
			"..",
			".",
			"../a",
			"a/b",
			"a\\b",
			"a:b",
			"a|b",
			"?",
			"*",
			"x<y",
			"a\nb",
			"a\0b",
			"end.",
			" trail",
			"trail ",
			"CON",
			"aux.txt",
			"nul",
			"prn",
			"com1",
			"com¹.txt",
			"LPT³",
			"LPT9.log",
			"DEFAULT",
			string.rep("x", 129),
			string.char(255),
			string.char(237, 160, 128),
			string.char(244, 144, 128, 128),
		}) do
			assert.is_false(change("create", name))
		end
		assert.equals(1, #vim.fn.readdir(dir))
		assert.is_true(change("create", "雪 Render"))
		assert.is_false(change("create", "雪 render"))
		assert.is_false(change("rename", "雪 Render", "雪 Render"))
		local id = Profiles.find(store.index, "雪 Render")
		assert.is_nil(Profiles.find(store.index, "default"))
		for _, path in ipairs(vim.fn.readdir(dir)) do
			assert.is_nil(path:find("Render", 1, true))
		end
		assert.is_true(change("rename", "雪 Render", "Memory debugging"))
		assert.equals(id, Profiles.find(store.index, "Memory debugging"))
		assert.same({}, store.inspect(id))
		assert.is_false(change("delete", "Default"))
		assert.is_false(change("rename", "Default", "Other"))
		assert.is_true(change("delete", "Memory debugging"))
		assert.equals(2, #vim.fn.readdir(dir))
	end)

	it("leaves no migration behind if the first profile cannot be published", function()
		vim.fn.mkdir(dir, "p")
		local legacy = dir .. "/" .. root:gsub(vim.fn.has("win32") == 1 and "[:/\\]" or "/", "_") .. ".json"
		vim.fn.writefile({ vim.json.encode(points) }, legacy)
		local original = vim.fn.readblob(legacy)
		local other = Store.new(dir, root)
		assert.same(points, other.load())
		assert.same(points, store.load())
		local rename = vim.uv.fs_rename
		for _, suffix in ipairs({ ".profile-", ".profiles.json" }) do
			fault("fs_rename", function(from, to)
				if to:find(suffix, 1, true) then
					return nil, "publication failed"
				end
				return rename(from, to)
			end)
			assert.is_false(change("save_as", "Copy"))
			vim.uv.fs_rename = rename
			assert.same(original, vim.fn.readblob(legacy))
			assert.equals(1, #vim.fn.readdir(dir))
			assert.is_true(other.verify())
			assert.is_true(store.verify())
		end
		assert.is_true(change("save_as", "Copy"))
		assert.same(points, store.inspect(Profiles.find(store.index, "Copy")))
		assert.is_false(other.verify())
	end)

	it("leaves independently changed bytes alone when undoing a first opt-in", function()
		assert(store.load())
		local rename = vim.uv.fs_rename
		fault("fs_rename", function(from, to)
			if to == store.path .. ".profiles.json" then
				vim.fn.writefile({ "external" }, store.path)
				return nil, "publication failed"
			end
			return rename(from, to)
		end)
		assert.is_false(change("create", "New"))
		assert.same({ "external" }, vim.fn.readfile(store.path))
		assert.equals(1, #vim.fn.readdir(dir))
		assert.is_false(store.save({}))
	end)

	it("keeps legacy records and isolates versioned profile contents by ID", function()
		vim.fn.mkdir(dir, "p")
		local legacy = dir .. "/" .. root:gsub(vim.fn.has("win32") == 1 and "[:/\\]" or "/", "_") .. ".json"
		vim.fn.writefile({ vim.json.encode(points) }, legacy)
		local original = vim.fn.readblob(legacy)
		assert.same(points, store.load())
		local default = store.path
		assert.is_true(change("save_as", "One"))
		assert.is_true(change("use", "One"))
		local named = store.path
		assert.is_not.equals(default, named)
		assert.is_false(change("delete", "One"))
		local native = { ["C:\\dir\\file.lua"] = { { line = 1 } }, ["\\\\host\\share\\file.lua"] = { { line = 4 } } }
		assert.is_true(store.save(native))
		assert.same(native, Store.new(dir, root).load())
		assert.same(points, store.inspect("default"))
		assert.is_true(change("default"))
		assert.same(points, store.peek())
		assert.same(original, vim.fn.readblob(legacy))
		vim.fn.writefile(vim.fn.readfile(default), named)
		assert.is_false(change("use", "One"))
		assert.same(points, store.load())
	end)

	it("rejects a stale selection even when another editor switches away and back", function()
		seed()
		local other = Store.new(dir, root)
		assert(other.load())
		assert.is_true(change("create", "One"))
		assert.is_false(other.save({}))
		assert(other.load())
		assert.is_true(change("use", "One"))
		assert.is_true(change("previous"))
		assert.is_false(other.save({}))
		assert.same(points, other.load())
		assert.is_true(other.save({}))
		assert.is_false(change("use", "One"))
		assert.equals("default", store.index.active)
	end)

	it("leaves retired snapshots alone if lock ownership changes after index publication", function()
		seed()
		assert.is_true(change("create", "One"))
		assert.is_true(change("use", "One"))
		local retired = store.path
		assert.is_true(change("default"))
		local lock, rename = store.path .. ".lock", vim.uv.fs_rename
		fault("fs_rename", function(from, to)
			local ok, err = rename(from, to)
			if ok and to == store.path .. ".profiles.json" then
				assert(rename(lock, lock .. ".old"))
				assert.equals(0, vim.fn.writefile({ "replacement" }, lock))
			end
			return ok, err
		end)
		local deleted, warning = change("delete", "One")
		assert.is_true(deleted)
		assert.is_truthy(vim.uv.fs_stat(retired))
		assert.matches("Unreferenced snapshot", warning)
		assert.same({ "replacement" }, vim.fn.readfile(lock))
		assert.same(points, store.load())
		assert.is_false(change("use", "One"))
	end)

	it("protects the index against lock contention, denied reads and failed publication", function()
		seed()
		local path = store.path .. ".profiles.json"
		assert.is_false(pcall(store.export, path, points))
		assert.is_true(change("create", "One"))
		local raw_index = vim.fn.readblob(path)
		vim.fn.writefile({ "held" }, store.path .. ".lock")
		assert.is_false(change("use", "One"))
		vim.fn.delete(store.path .. ".lock")
		local open, rename = vim.uv.fs_open, vim.uv.fs_rename
		fault("fs_open", function(name, flags, mode)
			if name == path and flags == "r" then
				return nil, "EACCES"
			end
			return open(name, flags, mode)
		end)
		assert.is_false(store.save({}))
		assert.is_nil(Store.new(dir, root).load())
		vim.uv.fs_open = open
		fault("fs_rename", function(from, to)
			if to == path then
				return nil, "injected failure"
			end
			return rename(from, to)
		end)
		for _, action in ipairs({ "use", "save_as", "rename", "delete" }) do
			assert.is_false(change(action, action == "save_as" and "Two" or "One", "New"))
			assert.same(raw_index, vim.fn.readblob(path))
			assert.same(points, store.load())
			assert.equals(3, #vim.fn.readdir(dir))
		end
	end)

	it("rejects damaged metadata and missing selected files without falling back to Default", function()
		seed()
		local path = store.path .. ".profiles.json"
		assert.is_true(change("create", "One"))
		assert.is_true(change("use", "One"))
		local index = vim.json.decode(vim.fn.readfile(path)[1])
		for _, bad in ipairs({
			{ root = "wrong" },
			{ version = 2 },
			{ active = "unknown" },
			{ previous = "unknown" },
			{ names = { default = "Default", ["../escape"] = "One" }, active = "../escape" },
			{ names = { default = "Default", [index.active] = "default" } },
		}) do
			vim.fn.writefile({ vim.json.encode(vim.tbl_extend("force", index, bad)) }, path)
			local reader = Store.new(dir, root)
			assert.is_nil(reader.load())
			assert.is_false(reader.save({}))
		end
		vim.fn.writefile({ vim.json.encode(index) }, path)
		vim.fn.delete(store.path)
		assert.is_nil(Store.new(dir, root).load())
		assert.is_false(store.save({}))
	end)
end)
