-- Run from the checkout like tests/run.lua. Wall times are descriptive only.
dofile("tests/minimal_init.lua")
local Store = require("persistent-breakpoints.store")
local dap = require("dap")
local root, cwd = vim.fn.tempname(), vim.fn.getcwd()
local dir, a, b = root .. "/storage", root .. "/a", root .. "/b"
vim.fn.mkdir(a, "p")
vim.fn.mkdir(b, "p")
local file = a .. "/live.lua"
vim.fn.writefile(vim.fn["repeat"]({ "text" }, 12), file)
vim.cmd.cd(a)
vim.cmd.edit(file)
vim.api.nvim_win_set_cursor(0, { 12, 0 })

local function median(label, callback)
	local times = {}
	for i = 1, 30 do
		local t = vim.uv.hrtime()
		callback(i)
		times[i] = (vim.uv.hrtime() - t) / 1e6
	end
	table.sort(times)
	print(("%s %.3f ms"):format(label, (times[15] + times[16]) / 2))
end

local function footprint()
	local counts = {
		signs = 0,
		handlers = 0,
		buffers = #vim.api.nvim_list_bufs(),
		windows = #vim.api.nvim_list_wins(),
		mappings = #vim.api.nvim_get_keymap("n"),
		autocmds = #vim.api.nvim_get_autocmds({ group = "persistent_breakpoints" }),
		timers = 0,
		active_timers = 0,
	}
	for _, list in pairs(require("dap.breakpoints").get()) do
		counts.signs = counts.signs + #list
	end
	for _, listeners in pairs(dap.listeners.after) do
		if listeners.persistent_breakpoints then
			counts.handlers = counts.handlers + 1
		end
	end
	vim.uv.walk(function(handle)
		if handle:get_type() == "timer" then
			counts.timers = counts.timers + 1
			if handle:is_active() then
				counts.active_timers = counts.active_timers + 1
			end
		end
	end)
	return counts
end

local function measure(n)
	local map = {}
	for index = 1, n / 10 do
		local points = {}
		for line = 1, 10 do
			points[line] = { line = line, condition = "sample", hitCondition = "5", logMessage = "sample" }
		end
		map[index == 1 and file or a .. "/closed" .. index .. ".lua"] = points
	end
	local storage = dir .. n
	for _, path in ipairs({ a, b }) do
		local store = Store.new(storage, path)
		assert(store.load())
		assert(store.save(map))
	end
	local api, core
	local function init()
		dap.clear_breakpoints()
		for _, name in ipairs({ "core", "api", "views" }) do
			package.loaded["persistent-breakpoints." .. name] = nil
		end
		core = require("persistent-breakpoints.core")
		api = require("persistent-breakpoints.api")
		assert(core.setup({ save_dir = storage }))
	end
	print(n .. " records, 10 live")
	init()
	local initial = footprint()
	median("warm editor init + restore", init)
	assert(vim.deep_equal(initial, footprint()), "setup accumulated resources")
	median("toggle", function()
		assert(api.toggle_breakpoint())
	end)
	median("workspace change", function(i)
		vim.cmd.cd(i % 2 == 1 and b or a)
	end)
	median("reload + restore", function()
		assert(api.reload_breakpoints())
	end)
	median("save changed collection", function()
		dap.toggle_breakpoint()
		assert(api.store_breakpoints())
	end)
	-- The same script can measure the unmodified v1 baseline.
	if api.save_profile_as then
		for i = 1, 8 do
			assert(api.save_profile_as("Group " .. i))
		end
		assert(api.use_profile("Group 1"))
		median("init with 8 named profiles", init)
		median("named toggle", function()
			assert(api.toggle_breakpoint())
		end)
		median("named reload + restore", function()
			assert(api.reload_breakpoints())
		end)
		local before = footprint()
		median("activate", function(i)
			assert(api.use_profile(i % 2 == 1 and "Group 2" or "Group 1"))
			vim.api.nvim_exec_autocmds("SessionLoadPost", {})
		end)
		local after = footprint()
		print(vim.json.encode(after))
		assert(vim.deep_equal(before, after), vim.inspect(before))
		median("save named collection", function()
			dap.toggle_breakpoint()
			assert(api.save_profile())
		end)
	end
	vim.api.nvim_del_augroup_by_name("persistent_breakpoints")
end
measure(10)
measure(5000)
vim.cmd.cd(cwd)
vim.fn.delete(root, "rf")
