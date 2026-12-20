-- Exercise Neovim events with real nvim-dap signs. Each example owns a
-- temporary project and store so cursor moves, buffer names and cwd are real.
local assert = require("luassert")

describe("persistent breakpoint lifecycle", function()
	local dap = require("dap")
	local Store = require("persistent-breakpoints.store")
	local api, root, cwd, buffers, notices, notify, input
	local function buffer(name)
		local buf = vim.api.nvim_create_buf(true, false)
		buffers[#buffers + 1] = buf
		vim.api.nvim_buf_set_name(buf, root .. "/" .. name)
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b", "c", "d", "e" })
		vim.api.nvim_set_current_buf(buf)
		return buf
	end
	local function reset()
		-- Lua caches require() results. Drop the modules that hold the project
		-- state or a reference to it so the next setup reads the fixture's store.
		pcall(vim.api.nvim_del_augroup_by_name, "persistent_breakpoints")
		package.loaded["persistent-breakpoints.core"] = nil
		api = require("persistent-breakpoints.core")
		package.loaded["persistent-breakpoints.api"] = nil
		package.loaded["persistent-breakpoints.views"] = nil
	end
	before_each(function()
		pcall(vim.api.nvim_del_augroup_by_name, "persistent_breakpoints")
		cwd, root = vim.fn.getcwd(), vim.fn.tempname()
		vim.fn.mkdir(root, "p")
		vim.api.nvim_set_current_dir(root)
		buffers, notices = {}, {}
		notify = vim.notify
		input = vim.fn.input
		vim.notify = function(msg, ...)
			notices[#notices + 1] = msg
		end
		dap.clear_breakpoints()
		reset()
		api.setup({ directory = root .. "/store" })
		vim.cmd.runtime("plugin/persistent-breakpoints.vim")
	end)
	after_each(function()
		pcall(vim.api.nvim_del_augroup_by_name, "persistent_breakpoints")
		dap.sessions()[98765] = nil
		for _, event in ipairs({ "event_stopped", "event_terminated", "event_exited", "disconnect" }) do
			dap.listeners.after[event].persistent_breakpoints = nil
		end
		dap.clear_breakpoints()
		for _, buf in ipairs(buffers) do
			if vim.api.nvim_buf_is_valid(buf) then
				vim.api.nvim_buf_delete(buf, { force = true })
			end
		end
		vim.api.nvim_set_current_dir(cwd)
		vim.notify = notify
		vim.fn.input = input
		vim.fn.delete(root, "rf")
	end)
	local function points(buf)
		return require("dap.breakpoints").get()[buf] or {}
	end
	local function restart()
		-- Keep the buffers and disk contents across setup, but clear live signs
		-- so assertions observe what the plugin actually restored.
		dap.clear_breakpoints()
		reset()
		api.setup({ directory = root .. "/store" })
	end
	it("round-trips ordinary, conditional, hit-count and log breakpoints across initialization", function()
		local buf = buffer("雪 #%.cpp")
		for line, fields in ipairs({ {}, { "x>0" }, { nil, "5" }, { nil, nil, "x={x}" } }) do
			vim.api.nvim_win_set_cursor(0, { line, 0 })
			dap.set_breakpoint(fields[1], fields[2], fields[3])
			assert.is_true(api.changed())
		end
		restart()
		assert.equals(4, #points(buf))
		assert.equals("x>0", points(buf)[2].condition)
		assert.equals("5", points(buf)[3].hitCondition)
		assert.equals("x={x}", points(buf)[4].logMessage)
		vim.api.nvim_exec_autocmds("SessionLoadPost", {})
		assert.equals(4, #points(buf))
	end)
	it("keeps other files and tracks moved lines and renamed buffers", function()
		local first = buffer("a.py")
		api.toggle()
		local second = buffer("b.rs")
		api.toggle()
		vim.api.nvim_set_current_buf(first)
		vim.api.nvim_buf_set_lines(first, 0, 0, false, { "inserted" })
		vim.api.nvim_buf_set_name(first, root .. "/renamed.py")
		assert.is_true(api.save())
		local state = api.snapshot()
		assert.is_nil(state[root .. "/a.py"])
		assert.equals(2, state[root .. "/renamed.py"][1].line)
		assert.equals(1, #points(second))
		restart()
		assert.equals(2, points(first)[1].line)
	end)
	it("clears persisted state so reload and restart cannot resurrect it", function()
		local buf = buffer("a.sh")
		api.toggle()
		assert.is_true(api.clear())
		api.refresh()
		restart()
		assert.equals(0, #points(buf))
		assert.same({}, Store.new(root .. "/store", root).load())
	end)
	it("retains live breakpoints when another editor prevents a clear", function()
		local buf = buffer("keep.cpp")
		dap.set_breakpoint("x > 0", "5", "x={x}")
		assert.is_true(api.changed())
		local other = Store.new(root .. "/store", root)
		local concurrent = assert(other.load())
		concurrent[root .. "/other.cpp"] = { { line = 1 } }
		assert.is_true(other.save(concurrent))
		assert.is_false(api.clear())
		local bp = points(buf)[1]
		assert.equals("x > 0", bp.condition)
		assert.equals("5", bp.hitCondition)
		assert.equals("x={x}", bp.logMessage)
		assert.same(concurrent, other.load())
	end)

	it("restores files loaded after setup without duplicating session restoration", function()
		local path = root .. "/late.cpp"
		local disk = Store.new(root .. "/store", root)
		disk.load()
		assert.is_true(disk.save({ [path] = { { line = 2, hitCondition = "3" } } }))
		restart()
		vim.fn.writefile({ "a", "b" }, path)
		vim.cmd.edit({ args = { path }, magic = { file = false } })
		local buf = vim.api.nvim_get_current_buf()
		buffers[#buffers + 1] = buf
		assert.equals(2, points(buf)[1].line)
		vim.api.nvim_exec_autocmds("SessionLoadPost", {})
		assert.equals(1, #points(buf))
	end)
	local function seed(map)
		-- A separate store object has its own save baseline, like another editor.
		local disk = Store.new(root .. "/store", root)
		assert(disk.load())
		assert(disk.save(map))
		return disk
	end

	it("collapses equivalent signs after a join and drops the file after the last removal", function()
		local buf = buffer("join.lua")
		local path = vim.api.nvim_buf_get_name(buf)
		api.toggle()
		vim.api.nvim_win_set_cursor(0, { 2, 0 })
		api.toggle()
		vim.cmd("normal! ggJ")
		vim.api.nvim_exec_autocmds("BufWritePost", { buffer = buf })
		local disk = Store.new(root .. "/store", root)
		assert.same({ { line = 1 } }, disk.load()[path])
		assert.is_true(api.toggle())
		assert.same({}, disk.load())
	end)

	it("preserves both fields on a conflicting join and lets other files save and export", function()
		local buf = buffer("join.lua")
		local path = vim.api.nvim_buf_get_name(buf)
		api.set_breakpoint({ condition = "first" })
		vim.api.nvim_win_set_cursor(0, { 2, 0 })
		api.set_breakpoint({ logMessage = "second" })
		local saved = api.snapshot()[path]
		vim.cmd("normal! ggJ")
		vim.api.nvim_exec_autocmds("BufWritePost", { buffer = buf })
		assert.matches("conflicting signs", table.concat(notices))
		assert.is_false(api.reload())
		local other = buffer("other.lua")
		assert.is_true(api.toggle())
		local expected = { [path] = saved, [vim.api.nvim_buf_get_name(other)] = { { line = 1 } } }
		assert.same(expected, Store.new(root .. "/store", root).load())
		vim.cmd.PBList()
		assert.equals(3, #vim.fn.getqflist())
		vim.cmd.cclose()
		local export = root .. "/joined.json"
		require("persistent-breakpoints.api").export_snapshot(export)
		assert.same(expected, vim.json.decode(vim.fn.readfile(export)[1]))
		vim.api.nvim_set_current_buf(buf)
		assert.is_true(api.set_breakpoint({ condition = "resolved" }))
		assert.same({ { line = 1, condition = "resolved" } }, api.snapshot()[path])
	end)

	it("rejects special and URI buffers before toggles or single-field setters touch DAP", function()
		local real = buffer("real.lua")
		api.toggle()
		local public = require("persistent-breakpoints.api")
		vim.fn.input = function()
			return "x"
		end
		local function reject(buf)
			assert.is_false(public.toggle_breakpoint())
			assert.is_false(public.edit_breakpoint())
			assert.is_false(public.set_conditional_breakpoint())
			assert.is_false(public.set_log_point())
			assert.equals(0, #points(buf))
		end
		vim.cmd.PBList()
		reject(vim.api.nvim_get_current_buf())
		vim.cmd.cclose()
		local uri = buffer("virtual.lua")
		vim.api.nvim_buf_set_name(uri, "jdt://contents/example.class")
		reject(uri)
		vim.api.nvim_set_current_buf(real)
		assert.is_true(public.set_log_point())
		assert.same({ { line = 1, logMessage = "x" } }, api.snapshot()[root .. "/real.lua"])
	end)

	it("rejects invalid fields and saved lines before changing signs", function()
		local buf = buffer("invalid.lua")
		assert.is_true(api.toggle())
		local public = require("persistent-breakpoints.api")
		assert.has_error(function()
			-- Deliberately pass a non-string to exercise the runtime check.
			---@diagnostic disable-next-line: assign-type-mismatch
			public.set_breakpoint({ condition = false })
		end)
		for _, value in ipairs({ "missing", "0", "-1", "1.5" }) do
			assert.is_false(public.edit_breakpoint(value))
			assert.is_false(public.remove_unresolved(value))
		end
		assert.equals(1, #points(buf))
		assert.matches("positive saved line", table.concat(notices))
	end)

	it("reestablishes the restore target after a hook switches buffers and blocks nested mutations", function()
		local buf = buffer("hook-switch.lua")
		local other = buffer("untouched.lua")
		vim.api.nvim_set_current_buf(buf)
		local saved = { { line = 1 }, { line = 4, condition = "target" } }
		local disk = seed({ [root .. "/hook-switch.lua"] = saved })
		reset()
		local cleared, toggled
		api.setup({
			save_dir = root .. "/store",
			on_load_breakpoint = function(_, _, line)
				if line == 1 then
					vim.api.nvim_set_current_buf(other)
					cleared, toggled = api.clear(), api.toggle()
				end
			end,
		})
		assert.is_false(cleared)
		assert.is_false(toggled)
		assert.equals(0, #points(other))
		assert.equals(2, #points(buf))
		assert.is_true(api.store_all())
		assert.same(saved, disk.load()[root .. "/hook-switch.lua"])
	end)

	it("restores files opened by a load hook and respects new live fields on later lines", function()
		local buf = buffer("outer.lua")
		local outer, inner = root .. "/outer.lua", root .. "/inner.lua"
		vim.fn.writefile({ "inner" }, inner)
		local disk = seed({
			[outer] = { { line = 1 }, { line = 3, condition = "disk" } },
			[inner] = { { line = 1, hitCondition = "3" } },
		})
		reset()
		local calls = 0
		api.setup({
			save_dir = root .. "/store",
			on_load_breakpoint = function(_, target, line)
				calls = calls + 1
				if target == buf and line == 1 then
					vim.api.nvim_win_set_cursor(0, { 3, 0 })
					dap.set_breakpoint("live")
					vim.cmd("hide edit inner.lua")
					buffers[#buffers + 1] = vim.api.nvim_get_current_buf()
				end
			end,
		})
		assert.equals("live", points(buf)[2].condition)
		assert.equals("3", points(vim.fn.bufnr(inner))[1].hitCondition)
		assert.equals(2, calls)
		assert.is_true(api.store_all())
		assert.equals("live", disk.load()[outer][2].condition)
	end)

	it("keeps recovery exports out of the store and its lock", function()
		local public = require("persistent-breakpoints.api")
		local _, path = public.snapshot()
		vim.fn.mkdir(root .. "/store")
		for _, target in ipairs({ path, path .. ".lock", "store/../store/" .. vim.fs.basename(path) }) do
			assert.is_false(pcall(public.export_snapshot, target))
			assert.is_nil(vim.uv.fs_stat(target))
		end
	end)

	it("keeps Run to Cursor signs out of saves, snapshots and shutdown", function()
		seed({ [root .. "/late.lua"] = { { line = 3 } } })
		restart()
		local late
		local first = buffer("one.lua")
		api.set_breakpoint({ condition = "keep" })
		local second = buffer("two.lua")
		api.set_breakpoint({ hitCondition = "5" })
		local saved = api.snapshot()
		-- Use the real temporary-sign implementation with a transport stub.
		local previous = dap.session()
		dap.set_session({
			id = 98765,
			config = { name = "test" },
			children = {},
			stopped_thread_id = 1,
			set_breakpoints = function(_, _, done)
				if done then
					done()
				end
			end,
			_step = function() end,
		})
		local ok, err = pcall(function()
			vim.api.nvim_win_set_cursor(0, { 4, 0 })
			dap.run_to_cursor()
			assert.equals(0, #points(first))
			assert.equals(4, points(second)[1].line)
			assert.is_false(api.toggle())
			assert.is_false(api.clear())
			assert.is_false(api.store_all())
			late = buffer("late.lua")
			assert.equals(0, #points(late))
			vim.api.nvim_exec_autocmds("BufWritePost", { buffer = second })
			vim.api.nvim_exec_autocmds("VimLeavePre", {})
			assert.same(saved, api.snapshot())
			assert.same(saved, Store.new(root .. "/store", root).load())
		end)
		local restore = dap.listeners.before.event_stopped["dap.run_to_cursor"]
		if restore then
			restore()
		end
		dap.sessions()[98765] = nil
		dap.set_session(previous)
		assert(ok, err)
		dap.listeners.after.event_stopped.persistent_breakpoints()
		assert.is_true(vim.wait(1000, function()
			return #points(late) == 1
		end))
		assert.equals(3, points(late)[1].line)
		assert.equals("keep", points(first)[1].condition)
		assert.equals("5", points(second)[1].hitCondition)
		vim.api.nvim_set_current_buf(second)
		vim.api.nvim_win_set_cursor(0, { 4, 0 })
		assert.is_true(api.toggle())
		assert.equals(2, #api.snapshot()[root .. "/two.lua"])
	end)

	it("allows edits and reloads after a transient reload failure", function()
		buffer("retry.lua")
		api.toggle()
		local _, path = api.snapshot()
		local open = vim.uv.fs_open
		vim.uv.fs_open = function(name, flags, mode)
			if name == path and flags == "r" then
				return nil, "transient read error"
			end
			return open(name, flags, mode)
		end
		local ok, result = pcall(api.reload)
		vim.uv.fs_open = open
		assert(ok, result)
		assert.is_false(result)
		vim.api.nvim_win_set_cursor(0, { 2, 0 })
		assert.is_true(api.toggle())
		assert.is_true(api.reload())
		assert.equals(2, #api.snapshot()[root .. "/retry.lua"])
	end)

	it("scopes write and unload reads to one buffer and enumerates once for an explicit save", function()
		local first = buffer("first.lua")
		local second = buffer("second.lua")
		local bps = require("dap.breakpoints")
		local get, global, scoped = bps.get, 0, {}
		bps.get = function(buf)
			if buf then
				table.insert(scoped, buf)
			else
				global = global + 1
			end
			return get(buf)
		end
		local ok, err = pcall(function()
			api.snapshot()
			vim.api.nvim_exec_autocmds("BufWritePost", { buffer = first })
			assert.equals(0, global)
			assert.same({}, scoped)
			api.toggle()
			scoped = {}
			vim.api.nvim_exec_autocmds("BufWritePost", { buffer = second })
			vim.api.nvim_set_current_buf(first)
			vim.api.nvim_buf_delete(second, { unload = true, force = true })
			assert.same({ second, second }, scoped)
			assert.equals(0, global)
			assert.is_true(api.store_all())
			assert.equals(1, global)
		end)
		bps.get = get
		assert(ok, err)
	end)

	it("merges live and saved lines and preserves live fields on overlap", function()
		buffer("merge.lua")
		local path = root .. "/merge.lua"
		local disk = seed({ [path] = { { line = 2, hitCondition = "5" }, { line = 4, condition = "disk" } } })
		dap.set_breakpoint("new")
		vim.api.nvim_win_set_cursor(0, { 4, 0 })
		dap.set_breakpoint("live")
		reset()
		api.setup({ directory = root .. "/store" })
		vim.api.nvim_exec_autocmds("BufWritePost", { buffer = 0 })
		assert.same(
			{ { line = 1, condition = "new" }, { line = 2, hitCondition = "5" }, { line = 4, condition = "live" } },
			disk.load()[path]
		)
		assert.matches("keeping live breakpoint fields", table.concat(notices))
	end)

	it("finishes restore and returns the cursor when a load hook raises", function()
		local buf = buffer("hook.lua")
		local path = root .. "/hook.lua"
		local saved = { { line = 2 }, { line = 4 } }
		local disk = seed({ [path] = saved })
		reset()
		local calls = {}
		api.setup({
			directory = root .. "/store",
			on_load_breakpoint = function(_, _, line)
				calls[#calls + 1] = line
				if line == 2 then
					error("test hook")
				end
			end,
		})
		api.refresh()
		assert.is_true(api.save())
		assert.same({ 2, 4 }, calls)
		assert.same({ 1, 0 }, vim.api.nvim_win_get_cursor(0))
		assert.equals(2, #points(buf))
		assert.same(saved, disk.load()[path])
	end)

	it("lists, retains, moves and removes unresolved lines individually", function()
		local buf = buffer("a #.lua")
		local path, hidden = root .. "/a #.lua", root .. "/z %.lua"
		local disk = seed({
			[path] = { { line = 2 }, { line = 7, condition = "old" }, { line = 8 } },
			[hidden] = { { line = 1, logMessage = "x={x}" } },
		})
		restart()
		assert.equals(1, #points(buf))
		assert.is_true(api.toggle())
		assert.equals(4, #disk.load()[path])
		vim.cmd.PBList()
		local qf = vim.fn.getqflist()
		assert.equals(5, #qf)
		assert.equals(7, qf[3].lnum)
		assert.matches("unresolved", qf[3].text)
		assert.matches("old", qf[3].text)
		assert.matches("unloaded", qf[5].text)
		assert.matches("logMessage", qf[5].text)
		assert.equals(hidden, vim.api.nvim_buf_get_name(qf[5].bufnr))
		assert.is_false(vim.api.nvim_buf_is_loaded(qf[5].bufnr))
		vim.cmd.cclose()
		vim.api.nvim_win_set_cursor(0, { 3, 0 })
		vim.fn.input = function(opts)
			return opts.default
		end
		vim.cmd("PBEdit 7")
		vim.cmd("PBRemoveUnresolved 8")
		assert.same({ { line = 1 }, { line = 2 }, { line = 3, condition = "old" } }, disk.load()[path])
		assert.equals("x={x}", disk.load()[hidden][1].logMessage)
	end)

	it("retries unresolved lines when a file grows without resurrecting toggled lines", function()
		local buf = buffer("grow.lua")
		local path = root .. "/grow.lua"
		local disk = seed({ [path] = { { line = 1 }, { line = 6, hitCondition = "2" } } })
		restart()
		api.toggle()
		vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "new line" })
		vim.api.nvim_exec_autocmds("BufWinEnter", { buffer = buf })
		assert.equals(1, #points(buf))
		assert.equals(6, points(buf)[1].line)
		assert.same({ { line = 6, hitCondition = "2" } }, disk.load()[path])
	end)

	it("resolves a relative save directory before switching projects", function()
		buffer("relative.lua")
		reset()
		api.setup({ save_dir = "relative-store" })
		api.toggle()
		vim.api.nvim_buf_set_lines(0, 0, 0, false, { "moved" })
		vim.fn.mkdir(root .. "/other")
		vim.api.nvim_set_current_dir(root .. "/other")
		local _, owned = api.snapshot()
		assert.equals(Store.new(root .. "/relative-store", root .. "/other").path, owned)
		assert.equals(2, Store.new(root .. "/relative-store", root).load()[root .. "/relative.lua"][1].line)
	end)

	it("skips global scans for unrelated buffer events", function()
		local buf = buffer("unrelated.lua")
		local bps = require("dap.breakpoints")
		local get, list = bps.get, vim.api.nvim_list_bufs
		local calls = 0
		-- Count both possible scans. An unrelated buffer should trigger neither.
		local function count()
			calls = calls + 1
			return {}
		end
		bps.get, vim.api.nvim_list_bufs = count, count
		local ok, err = pcall(function()
			for _, event in ipairs({ "BufReadPost", "BufWinEnter" }) do
				vim.api.nvim_exec_autocmds(event, { buffer = buf })
			end
		end)
		bps.get, vim.api.nvim_list_bufs = get, list
		assert(ok, err)
		assert.equals(0, calls)
	end)

	it("skips unchanged writes and retries after a transient save failure", function()
		buffer("noop.lua")
		local fsync, calls = vim.uv.fs_fsync, 0
		vim.uv.fs_fsync = function(fd)
			calls = calls + 1
			if calls == 1 then
				return nil, "injected flush failure"
			end
			return fsync(fd)
		end
		local ok, err = pcall(function()
			assert.is_true(api.changed())
			assert.equals(0, calls)
			assert.is_false(api.toggle())
			assert.is_true(api.changed())
			for _ = 1, 10 do
				assert.is_true(api.changed())
			end
			assert.equals(2, calls)
		end)
		vim.uv.fs_fsync = fsync
		assert(ok, err)
	end)

	it("edits all fields, supports cancellation, and clears individual fields", function()
		buffer("edit.lua")
		local path = root .. "/edit.lua"
		local public = require("persistent-breakpoints.api")
		assert.is_true(public.set_breakpoint({ condition = "x", hitCondition = "2", logMessage = "trace" }))
		local defaults = {}
		local answer = function(opts)
			table.insert(defaults, opts.default)
			if #defaults == 2 then
				return "4"
			end
			return opts.default
		end
		vim.fn.input = function(opts)
			return answer(opts)
		end
		vim.cmd.PBEdit()
		assert.same({ "x", "2", "trace" }, defaults)
		assert.same({ line = 1, condition = "x", hitCondition = "4", logMessage = "trace" }, api.snapshot()[path][1])
		answer = function(opts)
			if opts.default == "4" then
				return opts.cancelreturn
			end
			return ""
		end
		vim.cmd.PBEdit()
		assert.equals("x", api.snapshot()[path][1].condition)
		answer = function(opts)
			return opts.default == "trace" and "" or opts.default
		end
		vim.cmd.PBEdit()
		assert.same({ line = 1, condition = "x", hitCondition = "4" }, api.snapshot()[path][1])
	end)

	it("previews added, removed and changed breakpoints without accepting a stale baseline", function()
		local buf = buffer("compare.lua")
		local path = root .. "/compare.lua"
		api.toggle()
		vim.api.nvim_win_set_cursor(0, { 3, 0 })
		api.toggle()
		local disk = seed({ [path] = { { line = 1, condition = "winner" }, { line = 2 } } })
		vim.cmd.PBDiff()
		local qf = vim.fn.getqflist()
		assert.equals(3, #qf)
		assert.equals(buf, qf[1].bufnr)
		assert.equals('disk: condition="winner" | memory: breakpoint', qf[1].text)
		assert.equals("disk: breakpoint | memory: (absent)", qf[2].text)
		assert.equals("disk: (absent) | memory: breakpoint", qf[3].text)
		vim.cmd.cclose()
		assert.is_false(api.toggle())
		assert.equals("winner", disk.load()[path][1].condition)
	end)

	it("orders differences across closed files and skips matching lines", function()
		local a, b, c = root .. "/a.lua", root .. "/b.lua", root .. "/c.lua"
		local shared = { line = 2, condition = "same", hitCondition = "4" }
		local disk = seed({
			[b] = { shared, { line = 4, logMessage = "ours" } },
			[c] = { { line = 7 } },
		})
		restart()
		assert(disk.save({
			[a] = { { line = 3 } },
			[b] = { shared, { line = 4, logMessage = "theirs" }, { line = 9 } },
		}))
		vim.cmd.PBDiff()
		local entries = {}
		for _, item in ipairs(vim.fn.getqflist()) do
			assert.is_false(vim.api.nvim_buf_is_loaded(item.bufnr))
			entries[#entries + 1] = { vim.api.nvim_buf_get_name(item.bufnr), item.lnum }
			buffers[#buffers + 1] = item.bufnr
		end
		vim.cmd.cclose()
		assert.same({ { a, 3 }, { b, 4 }, { b, 9 }, { c, 7 } }, entries)
	end)

	it("switches project stores and restores the old project's breakpoints", function()
		local buf = buffer("a.cpp")
		api.toggle()
		vim.fn.mkdir(root .. "/other", "p")
		vim.api.nvim_set_current_dir(root .. "/other")
		assert.equals(0, #points(buf))
		vim.api.nvim_set_current_dir(root)
		assert.equals(1, #points(buf))
	end)

	it("freezes the original store across every edit and keeps recovery available until repair", function()
		local public = require("persistent-breakpoints.api")
		local first = buffer("one.lua")
		local name = vim.api.nvim_buf_get_name(first)
		local other = root .. "/other"
		vim.fn.mkdir(other)
		local dest = Store.new(root .. "/store", other)
		assert.is_true(public.set_breakpoint({ condition = "keep" }))
		local original, path = public.snapshot()
		local bytes = vim.fn.readblob(path)
		vim.fn.writefile({ "{bad" }, dest.path)
		vim.cmd.cd(other)
		local second = buffer("other/two.lua")
		vim.fn.input = function()
			error("ownership must be checked before prompting")
		end
		for _, command in ipairs({
			"PBClearAllBreakpoints",
			"PBToggleBreakpoint",
			"PBSetConditionalBreakpoint",
			"PBSetLogPoint",
			"PBEdit",
			"PBRemoveUnresolved 1",
		}) do
			vim.cmd(command)
		end
		for _, operation in ipairs({
			public.clear_all_breakpoints,
			public.toggle_breakpoint,
			public.set_conditional_breakpoint,
			public.set_log_point,
			public.edit_breakpoint,
			public.breakpoints_changed_in_current_buffer,
			public.reload_breakpoints,
			public.store_breakpoints,
			api.save,
		}) do
			assert.is_false(operation())
		end
		assert.is_false(public.set_breakpoint({ condition = "wrong" }))
		assert.is_false(public.store_breakpoints(true))
		assert.is_false(public.remove_unresolved(1))
		assert.equals(0, #points(second))
		assert.equals("keep", points(first)[1].condition)
		assert.same(original, public.snapshot())
		assert.equals(path, select(2, public.snapshot()))
		assert.same(bytes, vim.fn.readblob(path))
		assert.same({ "{bad" }, vim.fn.readfile(dest.path))
		local messages = table.concat(notices)
		for _, part in ipairs({ other, ":PBExport", "load_breakpoints", "still belong to " .. root }) do
			assert.is_truthy(messages:find(part, 1, true))
		end
		vim.cmd.PBList()
		assert.equals(first, vim.fn.getqflist()[1].bufnr)
		vim.cmd.cclose()
		vim.cmd.PBDiff()
		assert.equals(0, #vim.fn.getqflist())
		vim.cmd("PBExport recovery.json")
		assert.same(original, vim.json.decode(vim.fn.readfile("recovery.json")[1]))

		-- Starting a debug session after the failure cannot grant edit rights.
		dap.sessions()[98765] = { children = {} }
		assert.is_false(public.load_breakpoints())
		assert.is_false(public.clear_all_breakpoints())
		dap.sessions()[98765] = nil
		vim.fn.writefile({ vim.json.encode({ version = 1, root = dest.root, breakpoints = {} }) }, dest.path)
		assert.is_true(public.load_breakpoints())
		assert.equals(0, #points(first))
		assert.is_true(public.toggle_breakpoint())
		assert.same({ [other .. "/two.lua"] = { { line = 1 } } }, dest.load())
		vim.cmd.cd(root)
		assert.same(bytes, vim.fn.readblob(path))
		assert.equals(original[name][1].condition, points(first)[1].condition)
	end)

	it("protects unresolved entries and rejects wrong identities and newer schemas in local directories", function()
		local buf = buffer("one.lua")
		local saved = { [root .. "/one.lua"] = { { line = 9, condition = "pending" } } }
		local source = seed(saved)
		restart()
		local dest = root .. "/other"
		vim.fn.mkdir(dest)
		local store = Store.new(root .. "/store", dest)
		local first = vim.api.nvim_get_current_win()
		vim.cmd.split()
		for _, envelope in ipairs({
			{ version = 2, root = dest, breakpoints = {} },
			{ version = 1, root = root, breakpoints = {} },
		}) do
			vim.fn.writefile({ vim.json.encode(envelope) }, store.path)
			vim.cmd.lcd(dest)
			assert.is_false(api.remove_unresolved(9))
			assert.is_false(api.set_breakpoint({}, 9))
			assert.is_false(api.clear())
			assert.same(saved, source.load())
			vim.cmd.lcd(root)
			assert.equals("pending", api.unresolved(buf, 9).condition)
		end
		vim.cmd.close()
		assert.equals(first, vim.api.nvim_get_current_win())
		vim.cmd.tabnew()
		vim.cmd.tcd(dest)
		assert.is_false(api.clear())
		vim.cmd.tabclose()
		assert.is_true(api.remove_unresolved(9))
		assert.same({}, source.load())
	end)

	it("retries a locked source without writing destination signs to it", function()
		local first = buffer("one.lua")
		api.toggle()
		local _, path = api.snapshot()
		local lock = path .. ".lock"
		vim.fn.writefile({ "busy" }, lock)
		vim.api.nvim_win_set_cursor(0, { 2, 0 })
		assert.is_false(api.set_breakpoint({ logMessage = "pending" }))
		vim.fn.mkdir(root .. "/other")
		vim.cmd.cd(root .. "/other")
		buffer("other/two.lua")
		assert.is_false(api.clear())
		assert.is_false(api.toggle())
		assert.equals(2, #points(first))
		local pending = api.snapshot()
		assert.equals("pending", pending[root .. "/one.lua"][2].logMessage)
		assert.equals(1, #Store.new(root .. "/store", root).load()[root .. "/one.lua"])
		vim.fn.delete(lock)
		vim.api.nvim_exec_autocmds("SessionLoadPost", {})
		assert.same(pending, Store.new(root .. "/store", root).load())
		assert.equals(0, #points(first))
		assert.same({}, api.snapshot())
	end)

	it("rejects changes after a missed directory event and preserves raw DAP edits during recovery", function()
		local buf = buffer("one.lua")
		assert.is_true(api.toggle())
		local saved = api.snapshot()
		local other = root .. "/other"
		vim.fn.mkdir(other)
		local dest = Store.new(root .. "/store", other)
		vim.fn.writefile({ "broken" }, dest.path)
		vim.cmd.cd({ args = { other }, mods = { noautocmd = true } })
		assert.is_false(api.clear())
		assert.is_false(api.refresh())
		dap.set_breakpoint("external")
		vim.api.nvim_exec_autocmds("BufWritePost", { buffer = buf })
		vim.fn.delete(dest.path)
		assert.is_false(api.refresh())
		assert.same(saved, api.snapshot())
		assert.same(saved, Store.new(root .. "/store", root).load())
		assert.equals("external", points(buf)[1].condition)
		vim.cmd.cd(root)
		assert.is_true(api.save())
		assert.equals("external", api.snapshot()[root .. "/one.lua"][1].condition)
	end)

	it("checks empty switches once and skips repeated reads of a failed destination on buffer events", function()
		local other = root .. "/other"
		vim.fn.mkdir(other)
		local store = Store.new(root .. "/store", root)
		vim.fn.mkdir(root .. "/store")
		vim.fn.writefile({ "broken" }, store.path)
		local bps = require("dap.breakpoints")
		local get, read, scans, reads = bps.get, vim.uv.fs_read, 0, 0
		bps.get = function(buf)
			if not buf then
				scans = scans + 1
			end
			return get(buf)
		end
		vim.uv.fs_read = function(...)
			reads = reads + 1
			return read(...)
		end
		local ok, err = pcall(function()
			vim.cmd.cd(other)
			assert.equals(1, scans)
			vim.cmd.cd(root)
			for i = 1, 5 do
				buffer("extra" .. i .. ".lua")
				assert.is_false(api.toggle())
			end
			assert.equals(2, scans)
			assert.equals(1, reads)
		end)
		bps.get, vim.uv.fs_read = get, read
		assert(ok, err)
	end)

	it("switches after a real unload without dropping unresolved records or adopting stray signs", function()
		local buf = buffer("unload.lua")
		local path = vim.api.nvim_buf_get_name(buf)
		local saved = { [path] = { { line = 2, condition = "live" }, { line = 8, hitCondition = "5" } } }
		local disk = seed(saved)
		restart()
		buffer("stay.lua")
		vim.api.nvim_buf_delete(buf, { unload = true, force = true })
		assert.is_true(api.store_all())
		vim.fn.mkdir(root .. "/other")
		vim.cmd.cd(root .. "/other")
		assert.is_true(api.refresh())
		assert.same(saved, disk.load())
		assert.same({}, api.snapshot())
	end)

	it("requires explicit adoption before replacing an untracked DAP sign", function()
		local buf = buffer("raw.lua")
		dap.set_breakpoint("raw")
		assert.is_false(api.reload())
		vim.fn.mkdir(root .. "/other")
		vim.cmd.cd(root .. "/other")
		assert.is_false(api.store_all())
		assert.equals("raw", points(buf)[1].condition)
		vim.cmd.cd(root)
		assert.is_true(api.store_all())
		vim.cmd.cd(root .. "/other")
		assert.equals(0, #points(buf))
		vim.cmd.cd(root)
		assert.equals("raw", points(buf)[1].condition)
	end)

	it("keeps debugger ownership through cwd changes only until the final disconnect", function()
		local first = buffer("one.lua")
		api.toggle()
		local _, path = api.snapshot()
		local other = root .. "/other"
		vim.fn.mkdir(other)
		dap.sessions()[98765] = { children = {}, set_breakpoints = function() end }
		vim.cmd.cd(other)
		local second = buffer("other/two.lua")
		assert.is_true(api.set_breakpoint({ hitCondition = "5" }))
		assert.equals(path, select(2, api.snapshot()))
		assert.equals("5", Store.new(root .. "/store", root).load()[other .. "/two.lua"][1].hitCondition)
		dap.sessions()[98765] = nil
		dap.listeners.after.disconnect.persistent_breakpoints()
		assert.is_false(api.clear())
		assert.is_true(vim.wait(1000, function()
			return #points(first) == 0 and #points(second) == 0
		end))
		assert.same({}, api.snapshot())
		assert.is_true(api.toggle())
	end)
	it("defers project switching during debugging and uses public DAP restore notifications", function()
		local buf = buffer("a.cpp")
		api.toggle()
		local requests = {}
		-- DAP's public setters broadcast to sessions. A recording session lets
		-- the test observe those calls without starting a debug adapter.
		dap.sessions()[98765] = {
			children = {},
			set_breakpoints = function(_, bps)
				requests[#requests + 1] = bps
			end,
		}
		dap.clear_breakpoints()
		reset()
		api.setup({ directory = root .. "/store" })
		assert.is_true(#requests >= 2)
		assert.equals(1, #points(buf))
		vim.fn.mkdir(root .. "/other", "p")
		vim.api.nvim_set_current_dir(root .. "/other")
		assert.equals(1, #points(buf))
		dap.sessions()[98765] = nil
		api.refresh()
		assert.equals(0, #points(buf))
	end)
	it("keeps unsaved edits in memory and refuses project switching after a conflict", function()
		local buf = buffer("a.cpp")
		api.toggle()
		local other = Store.new(root .. "/store", root)
		other.load()
		assert.is_true(other.save({}))
		vim.api.nvim_win_set_cursor(0, { 2, 0 })
		assert.is_false(api.toggle())
		assert.equals(2, #points(buf))
		vim.fn.mkdir(root .. "/other", "p")
		vim.api.nvim_set_current_dir(root .. "/other")
		assert.equals(2, #points(buf))
		assert.is_true(#notices > 0)
	end)
end)
