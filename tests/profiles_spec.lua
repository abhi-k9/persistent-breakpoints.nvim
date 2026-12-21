-- Use the public API with real buffers and nvim-dap. Every case starts from
-- a separate project. Failure injection changes just one boundary at a time.
local assert = require("luassert")
local dap = require("dap")
local Store = require("persistent-breakpoints.store")
local cwd = vim.fn.getcwd()

describe("project profiles", function()
	local api, root, dir, file, buf, originals, events
	local fields = { condition = "sample", hitCondition = "5", logMessage = "trace" }
	local function replace(t, key, value)
		local old = t[key]
		table.insert(originals, function()
			t[key] = old
		end)
		t[key] = value
		return old
	end
	local function start(hook)
		dap.clear_breakpoints()
		for _, module in ipairs({ "api", "core", "views" }) do
			package.loaded["persistent-breakpoints." .. module] = nil
		end
		api = require("persistent-breakpoints.api")
		require("persistent-breakpoints").setup({ save_dir = dir, on_load_breakpoint = hook })
		vim.cmd.runtime("plugin/persistent-breakpoints.vim")
	end
	local function points(target)
		target = target or buf
		return require("dap.breakpoints").get(target)[target] or {}
	end
	local function select_line(n)
		vim.api.nvim_win_set_cursor(0, { n, 0 })
	end
	before_each(function()
		originals, events = {}, {}
		root = vim.fn.tempname()
		vim.fn.mkdir(root .. "/other", "p")
		vim.cmd.cd(root)
		dir, file = root .. "/store", root .. "/one.lua"
		vim.fn.writefile({ "first", "second", "third" }, file)
		vim.cmd.edit(file)
		buf = vim.api.nvim_get_current_buf()
		replace(vim, "notify", function() end)
		start()
		vim.api.nvim_create_autocmd("User", {
			group = vim.api.nvim_create_augroup("profile_test", { clear = true }),
			pattern = "PBProfileChanged",
			callback = function(ev)
				events[#events + 1] = ev.data
			end,
		})
	end)
	after_each(function()
		for i = #originals, 1, -1 do
			originals[i]()
		end
		vim.api.nvim_del_augroup_by_name("profile_test")
		vim.api.nvim_del_augroup_by_name("persistent_breakpoints")
		dap.sessions()[98765] = nil
		dap.listeners.before.event_stopped["dap.run_to_cursor"] = nil
		dap.clear_breakpoints()
		vim.cmd("silent! tabonly!")
		vim.cmd("silent! only!")
		vim.cmd("silent! %bwipeout!")
		vim.api.nvim_set_current_dir(cwd)
		vim.fn.delete(root, "rf")
	end)

	it("leaves new and default-only projects index-free and returns detached values", function()
		assert.equals("Default", api.active_profile())
		assert.same({ { name = "Default", active = true, default = true, previous = false } }, api.list_profiles())
		assert.is_nil(vim.uv.fs_stat(dir))
		assert.is_false(api.previous_profile())
		assert.is_false(api.use_profile("missing"))
		assert.is_false(api.create_profile("Default"))
		assert.is_true(api.set_breakpoint(fields))
		assert.equals(1, #vim.fn.readdir(dir))
		local rows = api.list_profiles()
		rows[1].name = "wrong"
		local copy = api.profile_snapshot("Default")
		copy[file][1].line = 9
		assert.equals("Default", api.active_profile())
		assert.equals(1, api.snapshot()[file][1].line)
	end)

	it("keeps create, save-as, previous, rename, delete and active-only clear independent", function()
		assert.is_true(api.set_breakpoint(fields))
		local saved, path = api.snapshot()
		local bytes = vim.fn.readblob(path)
		assert.is_true(api.create_profile("Empty"))
		assert.is_true(api.save_profile_as("Memory debugging"))
		assert.equals("Default", api.active_profile())
		assert.same({}, api.profile_snapshot("Empty"))
		assert.same(saved, api.profile_snapshot("Memory debugging"))
		assert.is_true(api.use_profile("Empty"))
		assert.same({ action = "use", active = "Empty" }, events[#events])
		assert.equals(0, #points())
		assert.is_true(api.previous_profile())
		assert.equals("Default", api.active_profile())
		assert.is_true(api.use_profile("Memory debugging"))
		assert.is_true(api.rename_profile("Memory debugging", "雪"))
		assert.is_false(api.delete_profile("雪"))
		assert.is_false(api.rename_profile("雪", "empty"))
		assert.is_true(api.rename_profile("Empty", "Startup"))
		assert.is_true(api.delete_profile("Startup"))
		assert.is_nil(api.profile_snapshot("Startup"))
		assert.equals("雪", api.active_profile())
		start()
		assert.equals("雪", api.active_profile())
		assert.equals("trace", points()[1].logMessage)
		vim.cmd.PBClearAllBreakpoints()
		assert.same({}, api.profile_snapshot("雪"))
		assert.is_true(api.previous_profile())
		assert.equals("Default", api.active_profile())
		assert.same(saved, api.snapshot())
		assert.same(bytes, vim.fn.readblob(path))
		assert.is_true(api.delete_profile("雪"))
		assert.is_false(api.previous_profile())
	end)

	it("copies moved signs, hidden and unloaded files, and unresolved records independently", function()
		local other = root .. "/other.lua"
		local missing = root .. "/missing.lua"
		local store = Store.new(dir, root)
		assert(store.load())
		assert(store.save({
			[file] = { { line = 1, condition = "keep" }, { line = 8, hitCondition = "9" } },
			[other] = { { line = 1, logMessage = "hidden" } },
			[missing] = { { line = 1 } },
		}))
		start()
		vim.fn.writefile({ "test" }, other)
		vim.cmd.edit(other)
		local hidden = vim.api.nvim_get_current_buf()
		vim.api.nvim_set_current_buf(buf)
		vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "added" })
		assert(api.save_profile_as("Copy"))
		local copy = api.profile_snapshot("Copy")
		assert.equals(2, copy[file][1].line)
		assert.equals(8, copy[file][2].line)
		assert.is_true(api.remove_unresolved(8))
		assert.is_true(api.use_profile("Copy"))
		vim.api.nvim_exec_autocmds("SessionLoadPost", {})
		assert.equals("hidden", points(hidden)[1].logMessage)
		assert.equals(2, points()[1].line)
		assert.equals(0, vim.fn.bufloaded(missing))
		assert.same(copy, api.snapshot())
		assert.is_true(api.remove_unresolved(8))
		vim.api.nvim_buf_delete(hidden, { unload = true })
		vim.fn.delete(other)
		assert(api.default_profile())
		assert.is_nil(api.snapshot()[file][2])
		assert.equals("hidden", api.snapshot()[other][1].logMessage)
		assert(api.use_profile("Copy"))
		assert.equals(0, vim.fn.bufloaded(other))
		assert.equals("hidden", api.snapshot()[other][1].logMessage)
	end)

	it("transfers only active records on a confirmed rename or save-as", function()
		assert(api.set_breakpoint(fields))
		assert(api.save_profile_as("Before"))
		local moved = root .. "/moved.lua"
		assert(vim.uv.fs_rename(file, moved))
		vim.cmd.file(moved)
		assert(api.save_profile())
		vim.cmd("saveas copy.lua")
		assert(api.save_profile())
		local active = api.snapshot()
		assert.is_nil(active[file])
		assert.same(active[moved], active[root .. "/copy.lua"])
		assert.same({ [file] = active[moved] }, api.profile_snapshot("Before"))
		assert(api.use_profile("Before"))
		assert.equals(0, #points())
		assert.is_truthy(api.snapshot()[file])
	end)

	it("keeps unsaved edits exportable and rejects activation on a failed source write", function()
		assert(api.create_profile("Empty"))
		assert(api.use_profile("Empty"))
		assert(api.toggle_breakpoint())
		local _, path = api.snapshot()
		local bytes = vim.fn.readblob(path)
		local fsync = replace(vim.uv, "fs_fsync", function()
			return nil, "flush failed"
		end)
		select_line(2)
		assert.is_false(api.set_breakpoint(fields))
		assert.is_false(api.default_profile())
		assert.equals("Empty", api.active_profile())
		assert.equals(2, #points())
		assert.same(bytes, vim.fn.readblob(path))
		vim.uv.fs_fsync = fsync
		vim.cmd("PBExport recovered.json")
		assert.same(api.snapshot(), vim.json.decode(vim.fn.readfile("recovered.json")[1]))
		assert(api.default_profile())
		assert.equals("trace", api.profile_snapshot("Empty")[file][2].logMessage)
	end)

	it("keeps callback data and private filenames out of restore and write errors", function()
		assert(api.set_breakpoint(fields))
		assert(api.save_profile_as("Saved"))
		assert(api.use_profile("Saved"))
		local notices = {}
		replace(vim, "notify", function(msg)
			notices[#notices + 1] = msg
		end)
		start(function(bp)
			error(file .. bp.condition)
		end)
		replace(vim.uv, "fs_fsync", function()
			return nil, file .. fields.condition
		end)
		assert.is_false(api.toggle_breakpoint())
		local messages = table.concat(notices)
		assert.matches("on_load_breakpoint failed", messages)
		assert.matches("PBExport", messages)
		assert.is_nil(messages:find(fields.condition, 1, true))
		assert.is_nil(messages:find(root, 1, true))
	end)

	it("rejects corrupted destinations and preserves Default during repair", function()
		assert(api.toggle_breakpoint())
		assert(api.save_profile_as("Broken"))
		assert(api.use_profile("Broken"))
		local _, path = api.snapshot()
		local bytes = vim.fn.readfile(path)
		assert(api.default_profile())
		vim.fn.writefile({ "{broken" }, path)
		assert.is_nil(api.profile_snapshot("Broken"))
		assert.is_false(api.use_profile("Broken"))
		assert.is_false(api.delete_profile("Broken"))
		assert.equals(1, #points())
		assert.equals("Default", api.active_profile())
		assert.same({ "{broken" }, vim.fn.readfile(path))
		vim.fn.writefile(bytes, path)
		assert(api.use_profile("Broken"))
		vim.fn.delete(path)
		start()
		assert.is_nil(api.active_profile())
		assert.is_false(api.clear_all_breakpoints())
		assert.is_false(api.default_profile())
		assert.is_nil(vim.uv.fs_stat(path))
		vim.fn.writefile(bytes, path)
		assert(api.reload_breakpoints())
		assert.equals("Broken", api.active_profile())
		assert.equals(1, #points())
	end)

	it("rolls back partial placement and index publication without firing hooks or events", function()
		assert(api.set_breakpoint(fields))
		select_line(2)
		assert(api.toggle_breakpoint())
		assert(api.save_profile_as("Two"))
		assert(api.toggle_breakpoint())
		local calls = 0
		start(function()
			calls = calls + 1
			assert.is_false(api.default_profile())
		end)
		local saved, path = api.snapshot()
		local index = path .. ".profiles.json"
		local raw = vim.fn.readblob(index)
		local count = #events
		local function failed()
			assert.is_false(api.use_profile("Two"))
			assert.equals("Default", api.active_profile())
			assert.equals(1, #points())
			assert.equals("sample", points()[1].condition)
			assert.same(saved, api.snapshot())
			assert.same(raw, vim.fn.readblob(index))
			assert.equals(count, #events)
			assert.equals(1, calls)
		end
		local set = dap.set_breakpoint
		replace(dap, "set_breakpoint", function(...)
			if vim.fn.line(".") == 2 then
				error("injected placement failure")
			end
			return set(...)
		end)
		failed()
		dap.set_breakpoint = function(...)
			if vim.fn.line(".") ~= 2 then
				return set(...)
			end
		end
		failed()
		dap.set_breakpoint = set
		local rename = vim.uv.fs_rename
		replace(vim.uv, "fs_rename", function(from, to)
			if to == index then
				return nil, "injected publish failure"
			end
			return rename(from, to)
		end)
		failed()
		vim.uv.fs_rename = rename
		assert(api.use_profile("Two"))
		assert.equals(3, calls)
		assert.equals(2, #points())
	end)

	it("preserves an unplaced named breakpoint across startup, save and retry", function()
		assert(api.set_breakpoint(fields))
		assert(api.save_profile_as("Startup"))
		assert(api.use_profile("Startup"))
		local saved = api.snapshot()
		local calls = 0
		local set = replace(dap, "set_breakpoint", function() end)
		start(function()
			calls = calls + 1
		end)
		assert.equals(0, #points())
		assert(api.save_profile())
		assert.same(saved, Store.new(dir, root).load())
		assert.equals(0, calls)
		dap.set_breakpoint = set
		assert(api.load_breakpoints())
		assert.equals(1, calls)
		assert.equals("sample", points()[1].condition)
	end)

	it("keeps a failed deferred placement when an unopened file is edited", function()
		assert(api.create_profile("Deferred"))
		assert(api.use_profile("Deferred"))
		assert(api.set_breakpoint(fields))
		assert(api.default_profile())
		vim.cmd.enew()
		vim.api.nvim_buf_delete(buf, { force = true })
		assert(api.use_profile("Deferred"))
		local set = replace(dap, "set_breakpoint", function() end)
		vim.cmd.edit(file)
		buf = vim.api.nvim_get_current_buf()
		assert.equals(0, #points())
		dap.set_breakpoint = set
		select_line(2)
		assert(api.toggle_breakpoint())
		assert.equals(2, #Store.new(dir, root).load()[file])
		assert(api.load_breakpoints())
		assert.equals(2, #points())
	end)

	it("keeps an unresolved source when DAP silently rejects its replacement", function()
		assert(api.create_profile("Pending"))
		assert(api.use_profile("Pending"))
		local disk = Store.new(dir, root)
		assert(disk.load())
		local saved = { [file] = { { line = 99, logMessage = "missing" } } }
		assert(disk.save(saved))
		assert(api.reload_breakpoints())
		replace(dap, "set_breakpoint", function() end)
		assert.is_false(api.set_breakpoint(fields, 99))
		assert.same(saved, api.snapshot())
		assert.same(saved, disk.load())
	end)

	it("keeps the previous sign recoverable after DAP removed it but failed to replace it", function()
		assert(api.create_profile("Editing"))
		assert(api.use_profile("Editing"))
		assert(api.set_breakpoint(fields))
		local saved = api.snapshot()
		-- Exercise real nvim-dap's remove-before-place implementation.
		local place = replace(vim.fn, "sign_place", function()
			return -1
		end)
		assert.is_false(api.set_breakpoint({ condition = "replacement" }))
		assert.equals(0, #points())
		assert.same(saved, api.snapshot())
		assert(api.save_profile())
		assert.same(saved, Store.new(dir, root).load())
		select_line(2)
		assert.is_false(api.toggle_breakpoint())
		vim.fn.sign_place = place
		assert(api.load_breakpoints())
		assert.equals("sample", points()[1].condition)
		assert.equals(1, #points())
	end)

	it("rolls a failed workspace activation back to the original named collection", function()
		assert(api.create_profile("Source"))
		assert(api.use_profile("Source"))
		assert(api.set_breakpoint(fields))
		local original = api.snapshot()
		vim.cmd.cd(root .. "/other")
		assert(api.create_profile("Destination"))
		assert(api.use_profile("Destination"))
		select_line(2)
		assert(api.toggle_breakpoint())
		local target = api.snapshot()
		vim.cmd.cd(root)
		local count = #events
		local set = dap.set_breakpoint
		replace(dap, "set_breakpoint", function(...)
			if vim.fn.line(".") ~= 2 then
				return set(...)
			end
		end)
		vim.cmd.cd(root .. "/other")
		assert.equals("Source", api.active_profile())
		assert.equals("sample", points()[1].condition)
		assert.is_false(api.clear_all_breakpoints())
		assert.equals(count, #events)
		assert.same(original, api.snapshot())
		assert.same(target, Store.new(dir, root .. "/other").load())
		dap.set_breakpoint = set
		assert(api.load_breakpoints())
		assert.equals("Destination", api.active_profile())
		assert.equals(2, points()[1].line)
		assert.same(target, api.snapshot())
	end)

	it("publishes a clear only when DAP and storage both accept it", function()
		assert(api.set_breakpoint(fields))
		assert(api.save_profile_as("Clearable"))
		assert(api.use_profile("Clearable"))
		local saved, path = api.snapshot()
		local bytes = vim.fn.readblob(path)
		local function rejected()
			assert.is_false(api.clear_all_breakpoints())
			assert.same(bytes, vim.fn.readblob(path))
			assert.same(saved, api.snapshot())
			assert.equals(1, #points())
			assert.equals("sample", points()[1].condition)
		end
		local clear = replace(dap, "clear_breakpoints", function() end)
		rejected()
		dap.clear_breakpoints = function()
			clear()
			error("clear interrupted")
		end
		rejected()
		dap.clear_breakpoints = clear
		local rename = vim.uv.fs_rename
		replace(vim.uv, "fs_rename", function(from, to)
			if to == path then
				return nil, "publication failed"
			end
			return rename(from, to)
		end)
		rejected()
		vim.uv.fs_rename = rename
		assert(api.clear_all_breakpoints())
		assert.same({}, Store.new(dir, root).load())
		assert.equals(0, #points())
		assert.same(saved, api.profile_snapshot("Default"))
	end)

	it("keeps the loaded owner when the index disappears on reload", function()
		local _, path = api.snapshot()
		assert(api.create_profile("Selected"))
		assert(api.use_profile("Selected"))
		assert(api.toggle_breakpoint())
		local index = path .. ".profiles.json"
		local saved = vim.fn.readfile(index, "b")
		vim.fn.delete(index)
		assert.is_false(api.reload_breakpoints())
		assert.is_false(api.clear_all_breakpoints())
		assert.equals("Selected", api.active_profile())
		assert.equals(1, #points())
		vim.fn.writefile(saved, index, "b")
		assert(api.default_profile())
		assert.equals(0, #points())
	end)

	it("keeps raw signs until explicit adoption, including an empty project", function()
		assert(api.create_profile("Blank"))
		dap.set_breakpoint("raw")
		assert.is_false(api.use_profile("Blank"))
		assert.equals("raw", points()[1].condition)
		assert(api.save_profile())
		assert(api.use_profile("Blank"))
		assert.equals(0, #points())
		assert(api.default_profile())
		assert.equals("raw", points()[1].condition)
	end)

	it("retains the active collection through debugging and failed workspace changes", function()
		assert(api.create_profile("Pinned"))
		assert(api.use_profile("Pinned"))
		assert(api.toggle_breakpoint())
		local dest = Store.new(dir, root .. "/other")
		vim.fn.writefile({ "{invalid" }, dest.path)
		dap.sessions()[98765] = { children = {}, set_breakpoints = function() end }
		vim.cmd.cd(root .. "/other")
		assert.is_false(api.default_profile())
		assert.is_false(api.delete_profile("Pinned"))
		assert.is_true(api.save_profile())
		dap.listeners.before.event_stopped["dap.run_to_cursor"] = function() end
		assert.is_false(api.save_profile())
		assert.is_false(api.create_profile("bad"))
		dap.listeners.before.event_stopped["dap.run_to_cursor"] = nil
		dap.sessions()[98765] = nil
		dap.listeners.after.event_terminated.persistent_breakpoints()
		local refreshed = false
		vim.schedule(function()
			refreshed = true
		end)
		assert(vim.wait(1000, function()
			return refreshed
		end))
		assert.is_false(api.save_profile())
		assert.is_false(api.default_profile())
		assert.is_false(api.clear_all_breakpoints())
		assert.equals(1, #points())
		assert.equals("Pinned", api.active_profile())
		vim.fn.delete(dest.path)
		assert(api.load_breakpoints())
		assert.equals("Default", api.active_profile())
		assert.equals(0, #points())
		vim.cmd.cd(root)
		assert.equals("Pinned", api.active_profile())
		assert.equals(1, #points())
	end)

	it("checks the actual persisted selection across independent editors and a stale save", function()
		assert(api.toggle_breakpoint())
		assert(api.save_profile_as("Startup"))
		assert(api.use_profile("Startup"))
		local script = root .. "/child.lua"
		-- Each invocation loads a separate runtime and DAP instance. A writer
		-- never shares a Lua baseline with the parent.
		local function child(code)
			local header = [[
				vim.opt.rtp:prepend(vim.env.PB_CHECKOUT)
				vim.opt.rtp:append(vim.env.DAP_PATH)
				require("persistent-breakpoints").setup({save_dir="store"})
				vim.cmd.edit("one.lua")
				local api=require("persistent-breakpoints.api")
				local function point()
					return require("dap.breakpoints").get()[vim.api.nvim_get_current_buf()][1]
				end
			]]
			vim.fn.writefile(vim.split(header .. code, "\n"), script)
			local result = vim.system(
				{ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-n", "-l", script },
				{ cwd = root, env = { PB_CHECKOUT = cwd }, text = true }
			):wait(5000)
			assert.equals(0, result.code, result.stderr)
		end
		child([[
			assert(api.active_profile()=="Startup" and point().line==1)
			assert(api.set_breakpoint({condition="child",hitCondition="2",logMessage="sample"}))
			assert(api.default_profile())
		]])
		assert.is_false(api.save_profile())
		assert.is_false(api.clear_all_breakpoints())
		assert.is_false(api.rename_profile("Startup", "Clobber"))
		local set = dap.set_breakpoint
		local reject = true
		replace(dap, "set_breakpoint", function(...)
			if reject then
				reject = false
				return
			end
			return set(...)
		end)
		assert.is_false(api.reload_breakpoints())
		assert.equals("Startup", api.active_profile())
		assert.equals(1, #points())
		assert(api.reload_breakpoints())
		assert.equals("Default", api.active_profile())
		assert(api.previous_profile())
		assert.equals("child", points()[1].condition)
		child([[
			assert(api.active_profile()=="Startup")
			assert(point().hitCondition=="2" and point().logMessage=="sample")
			assert(api.previous_profile())
			assert(api.delete_profile("Startup"))
		]])
		select_line(2)
		assert.is_false(api.toggle_breakpoint())
		assert.is_false(api.default_profile())
		assert.is_false(api.reload_breakpoints())
		vim.cmd("PBExport pending.json")
		assert.equals(2, #vim.json.decode(vim.fn.readfile("pending.json")[1])[file])
		child([[
			assert(api.active_profile()=="Default")
			assert(#api.list_profiles()==1 and point().condition==nil)
		]])
	end)

	it("freezes recovery data when the debugger fails during both activation and rollback", function()
		assert(api.set_breakpoint(fields))
		local saved = api.snapshot()
		assert(api.save_profile_as("Copy"))
		replace(dap, "set_breakpoint", function()
			error("injected")
		end)
		local ok, err = api.use_profile("Copy")
		assert.is_false(ok)
		assert.matches("rollback incomplete", err)
		assert.equals("Default", api.active_profile())
		assert.is_false(api.clear_all_breakpoints())
		assert.is_false(api.toggle_breakpoint())
		vim.api.nvim_exec_autocmds("VimLeavePre", {})
		assert.same(saved, Store.new(dir, root).load())
		vim.cmd("PBExport intact.json")
		assert.same(saved, vim.json.decode(vim.fn.readfile("intact.json")[1]))
	end)

	it("skips DAP scans for metadata changes and checks raw signs before copying or switching", function()
		assert(api.set_breakpoint(fields))
		local other = root .. "/raw.lua"
		vim.fn.writefile({ "raw" }, other)
		vim.cmd.edit(other)
		dap.set_breakpoint("external")
		local bps = require("dap.breakpoints")
		local get, reads = bps.get, 0
		replace(bps, "get", function(...)
			reads = reads + 1
			return get(...)
		end)
		assert(api.create_profile("Temporary"))
		assert(api.rename_profile("Temporary", "Renamed"))
		assert(api.create_profile("Empty"))
		assert(api.delete_profile("Renamed"))
		assert.equals(0, reads)
		assert.is_false(api.save_profile_as("Partial"))
		assert.is_false(api.use_profile("Empty"))
		assert.equals(2, reads)
		assert(api.save_profile())
		assert(api.save_profile_as("Complete"))
		assert.equals("external", api.profile_snapshot("Complete")[other][1].condition)
	end)

	it("reads only the index and selected snapshot on startup and no files on a buffer refresh", function()
		assert(api.toggle_breakpoint())
		for i = 1, 8 do
			assert(api.save_profile_as("Group " .. i))
		end
		assert(api.use_profile("Group 2"))
		local read, reads = vim.uv.fs_read, 0
		replace(vim.uv, "fs_read", function(...)
			reads = reads + 1
			return read(...)
		end)
		start()
		assert.equals(2, reads)
		for _ = 1, 25 do
			require("persistent-breakpoints").setup()
			vim.api.nvim_exec_autocmds("BufWinEnter", { buffer = buf })
			assert.equals(9, #api.list_profiles())
		end
		assert.equals(2, reads)
		assert.equals(1, #points())
	end)

	it("keeps command arguments as data and inspects inactive records without switching", function()
		assert(api.set_breakpoint(fields))
		vim.cmd("PBProfileCreate Empty | let g:pb_injected=1")
		assert.is_nil(vim.g.pb_injected)
		assert.equals(1, #api.list_profiles())
		vim.cmd("PBProfileCreate Memory debugging")
		vim.cmd("PBProfileSaveAs Test's copy")
		vim.cmd("PBProfileUse Memory debugging")
		vim.cmd("PBProfileRename 雪 2")
		vim.cmd.PBProfileCurrent()
		vim.cmd.PBProfileSave()
		vim.cmd("PBProfileInspect Test's copy")
		assert.matches("%[inactive%]", vim.fn.getqflist()[1].text)
		assert.equals("雪 2", api.active_profile())
		assert.equals(0, #points())
		vim.cmd.cclose()
		vim.cmd.PBProfileDefault()
		assert.equals(1, #points())
		vim.cmd.PBProfilePrevious()
		assert.equals("雪 2", api.active_profile())
		local choice
		replace(vim.ui, "select", function(items, _, cb)
			cb(items[choice])
		end)
		vim.cmd("PBProfileDelete Test's copy")
		choice = 1
		vim.cmd("PBProfileDelete Test's copy")
		assert.equals(3, #api.list_profiles())
		choice = 2
		vim.cmd("PBProfileDelete Test's copy")
		assert.equals(2, #api.list_profiles())
	end)

	it("drives the built-in picker, including cancellation, with keyboard input", function()
		local function pick(keys)
			vim.api.nvim_feedkeys(vim.keycode(keys), "t", false)
			vim.cmd.PBProfiles()
		end
		assert(api.toggle_breakpoint())
		pick("1<CR>Skip<Esc>")
		assert.equals(1, #api.list_profiles())
		pick("3<CR>Memory debugging<CR>")
		assert.equals("Default", api.active_profile())
		assert.equals(2, #api.list_profiles())
		pick("5<CR>2<CR>")
		assert.equals("Memory debugging", api.active_profile())
		assert.equals(1, #points())
	end)

	it("asks for confirmation only for an existing inactive named profile", function()
		assert(api.create_profile("Selected"))
		assert(api.use_profile("Selected"))
		local prompts = 0
		replace(vim.ui, "select", function(_, _, cb)
			prompts = prompts + 1
			cb(nil)
		end)
		vim.cmd("PBProfileDelete Default")
		vim.cmd("PBProfileDelete Selected")
		vim.cmd("PBProfileDelete Missing")
		assert.equals(0, prompts)
		assert(api.default_profile())
		vim.cmd("PBProfileDelete Selected")
		assert.equals(1, prompts)
		assert.equals(2, #api.list_profiles())
	end)

	it("cancels delayed picker input and confirmations across owner changes", function()
		local answer, confirm
		replace(vim.ui, "input", function(_, cb)
			answer = cb
		end)
		replace(vim.ui, "select", function(items, opts, cb)
			if opts.format_item then
				assert.equals("Default (active)", opts.format_item(items[4]))
				cb(items[1])
			else
				confirm = cb
			end
		end)
		vim.cmd.PBProfiles()
		answer(nil)
		assert.equals(1, #api.list_profiles())
		vim.cmd.PBProfiles()
		answer("Startup")
		vim.cmd("PBProfileDelete Startup")
		assert(api.rename_profile("Startup", "Moved"))
		assert(api.create_profile("Startup"))
		confirm("Delete")
		assert.equals(3, #api.list_profiles())
		vim.cmd.PBProfiles()
		vim.cmd.cd(root .. "/other")
		vim.cmd.cd(root)
		answer("Late")
		assert.equals(3, #api.list_profiles())
	end)

	it("isolates local directories, tab changes and session refreshes", function()
		assert(api.create_profile("Local"))
		assert(api.use_profile("Local"))
		assert(api.toggle_breakpoint())
		vim.cmd.split()
		vim.cmd.lcd(root .. "/other")
		assert.equals("Default", api.active_profile())
		assert(api.create_profile("Separate"))
		assert(api.use_profile("Separate"))
		vim.cmd.close()
		assert.equals("Local", api.active_profile())
		vim.cmd.tabnew()
		vim.cmd.tcd(root .. "/other")
		assert.equals("Separate", api.active_profile())
		vim.cmd.tabclose()
		vim.api.nvim_exec_autocmds("SessionLoadPost", {})
		assert.equals("Local", api.active_profile())
		assert.equals(1, #points())
	end)

	it("restores a real saved workspace with its latest persisted selection", function()
		assert(api.set_breakpoint(fields))
		assert(api.save_profile_as("Rendering"))
		local session = root .. "/Session.vim"
		local options = vim.o.sessionoptions
		vim.o.sessionoptions = "buffers,curdir"
		vim.cmd.mksession(session)
		vim.o.sessionoptions = options
		-- Session files restore the workspace. A stale session must never
		-- overwrite the newer profile selection from the project store.
		assert(api.use_profile("Rendering"))
		select_line(2)
		assert(api.toggle_breakpoint())
		vim.cmd.cd(root .. "/other")
		vim.cmd.enew()
		assert.equals("Default", api.active_profile())
		vim.cmd.source(session)
		assert.equals("Rendering", api.active_profile())
		assert.equals(2, #points(vim.fn.bufnr(file)))
		assert.equals(1, #api.profile_snapshot("Default")[file])
	end)
end)
