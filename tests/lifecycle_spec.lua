-- Exercise Neovim events with real nvim-dap signs. Each example owns a
-- temporary project and store so cursor moves, buffer names and cwd are real.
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
		vim.notify = function(msg)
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
		for _, event in ipairs({ "event_terminated", "event_exited", "disconnect" }) do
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
		local concurrent = other.load()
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
		assert.same({ { line = 1, condition = "new" }, { line = 2, hitCondition = "5" },
			{ line = 4, condition = "live" } }, disk.load()[path])
		assert.matches("keeping live breakpoint fields", table.concat(notices))
	end)

	it("finishes restore and returns the cursor when a load hook raises", function()
		local buf = buffer("hook.lua")
		local path = root .. "/hook.lua"
		local saved = { { line = 2 }, { line = 4 } }
		local disk = seed({ [path] = saved })
		reset()
		local calls = {}
		api.setup({ directory = root .. "/store", on_load_breakpoint = function(_, _, line)
			calls[#calls + 1] = line
			if line == 2 then error("test hook") end
		end })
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
		local disk = seed({ [path] = { { line = 2 }, { line = 7, condition = "old" }, { line = 8 } },
			[hidden] = { { line = 1, logMessage = "x={x}" } } })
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
		vim.fn.input = function(opts) return opts.default end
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
		local function count() calls = calls + 1 return {} end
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
			if calls == 1 then return nil, "injected flush failure" end
			return fsync(fd)
		end
		local ok, err = pcall(function()
			assert.is_true(api.changed())
			assert.equals(0, calls)
			assert.is_false(api.toggle())
			assert.is_true(api.changed())
			for _ = 1, 10 do assert.is_true(api.changed()) end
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
		vim.fn.input = function(opts)
			table.insert(defaults, opts.default)
			if #defaults == 2 then return "4" end
			return opts.default
		end
		vim.cmd.PBEdit()
		assert.same({ "x", "2", "trace" }, defaults)
		assert.same({ line = 1, condition = "x", hitCondition = "4", logMessage = "trace" }, api.snapshot()[path][1])
		vim.fn.input = function(opts)
			if opts.default == "4" then return opts.cancelreturn end
			return ""
		end
		vim.cmd.PBEdit()
		assert.equals("x", api.snapshot()[path][1].condition)
		vim.fn.input = function(opts) return opts.default == "trace" and "" or opts.default end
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

	it("switches project stores and restores the old project's breakpoints", function()
		local buf = buffer("a.cpp")
		api.toggle()
		vim.fn.mkdir(root .. "/other", "p")
		vim.api.nvim_set_current_dir(root .. "/other")
		assert.equals(0, #points(buf))
		vim.api.nvim_set_current_dir(root)
		assert.equals(1, #points(buf))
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
