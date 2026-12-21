-- Drive the real command line. CmdlineEnter distinguishes consecutive input()
-- calls, and the scheduled callback runs while Neovim waits for each answer.
local assert = require("luassert")

describe("interactive breakpoint targets", function()
	local dap = require("dap")
	local Store = require("persistent-breakpoints.store")
	local cwd = vim.fn.getcwd()
	local api, root, file, buf, store, group
	local answers, on_prompt, failure, count
	local original = { line = 1, condition = "original", hitCondition = "2", logMessage = "trace" }

	before_each(function()
		root = vim.fn.tempname()
		vim.fn.mkdir(root .. "/other", "p")
		vim.api.nvim_set_current_dir(root)
		file = root .. "/one.lua"
		vim.fn.writefile({ "one", "two", "three" }, file)
		vim.cmd.edit(file)
		buf = vim.api.nvim_get_current_buf()
		store = Store.new(root .. "/store", root)
		assert(store.load())
		assert(store.save({ [file] = { original, { line = 9, condition = "pending" } } }))
		for _, module in ipairs({ "core", "views", "api" }) do
			package.loaded["persistent-breakpoints." .. module] = nil
		end
		api = require("persistent-breakpoints.api")
		require("persistent-breakpoints.core").setup({ save_dir = root .. "/store" })
		vim.cmd.runtime("plugin/persistent-breakpoints.vim")

		group = vim.api.nvim_create_augroup("test_prompt", { clear = true })
		vim.api.nvim_create_autocmd("CmdlineEnter", {
			group = group,
			pattern = "@",
			callback = function()
				vim.schedule(function()
					count = count + 1
					if on_prompt then
						local ok, err = pcall(on_prompt, count)
						if not ok then
							failure = err
						end
					end
					local keys = answers[count] or "<Esc>"
					vim.api.nvim_feedkeys(vim.keycode(keys), "t", false)
				end)
			end,
		})
	end)

	after_each(function()
		vim.api.nvim_del_augroup_by_id(group)
		vim.api.nvim_del_augroup_by_name("persistent_breakpoints")
		dap.clear_breakpoints()
		vim.cmd("silent! tabonly!")
		vim.cmd("silent! only!")
		vim.cmd("silent! %bwipeout!")
		vim.api.nvim_set_current_dir(cwd)
		vim.fn.delete(root, "rf")
	end)

	local function input(operation, keys, change)
		answers, on_prompt, failure, count = keys, change, nil, 0
		local result = operation()
		assert.is_nil(failure)
		assert.equals(#keys, count)
		return result
	end

	local function live()
		return require("dap.breakpoints").get(buf)[buf] or {}
	end

	for _, command in ipairs({ "PBEdit", "PBSetConditionalBreakpoint", "PBSetLogPoint" }) do
		it("cancels " .. command .. " when the cursor moves during any prompt", function()
			local before = vim.fn.readblob(store.path)
			local keys = {}
			for index = 1, command == "PBEdit" and 3 or 1 do
				vim.api.nvim_win_set_cursor(0, { 1, 0 })
				keys[index] = "<C-U>replacement<CR>"
				input(
					function()
						vim.cmd(command)
					end,
					keys,
					function(step)
						if step == index then
							vim.api.nvim_win_set_cursor(0, { 2, 0 })
						end
					end
				)
				assert.same(before, vim.fn.readblob(store.path))
				assert.equals(1, #live())
				assert.equals("original", live()[1].condition)
			end
		end)
	end

	it("rejects an edit if the active profile changed during input", function()
		assert(api.save_profile_as("Copy"))
		local before = api.snapshot()
		assert.is_false(input(api.edit_breakpoint, { "<C-U>other<CR>" }, function()
			assert(api.use_profile("Copy"))
		end))
		assert.equals("Copy", api.active_profile())
		assert.same(before, api.snapshot())
		assert.same(before, api.profile_snapshot("Default"))
	end)

	local changes = {
		["buffer replacement"] = function()
			vim.api.nvim_set_current_buf(vim.api.nvim_create_buf(true, false))
		end,
		["rename"] = function()
			vim.api.nvim_buf_set_name(buf, root .. "/renamed.lua")
		end,
		["wipeout"] = function()
			vim.api.nvim_buf_delete(buf, { force = true })
		end,
		["text change"] = function()
			vim.api.nvim_buf_set_lines(buf, 2, -1, false, { "changed" })
		end,
		["tab change"] = function()
			vim.cmd("tab split")
		end,
		["window closure"] = function()
			vim.cmd.close()
		end,
		["project change"] = function()
			vim.cmd.cd(root .. "/other")
		end,
		["round trip between projects"] = function()
			vim.cmd.cd(root .. "/other")
			vim.cmd.cd(root)
		end,
	}
	for label, change in pairs(changes) do
		it("rejects a " .. label .. " before asking the next question", function()
			if label == "window closure" then
				vim.cmd.split()
			end
			local before = vim.fn.readblob(store.path)
			assert.is_false(input(api.edit_breakpoint, { "<C-U>new<CR>" }, change))
			assert.same(before, vim.fn.readblob(store.path))
			for _, points in pairs(require("dap.breakpoints").get()) do
				for _, bp in ipairs(points) do
					assert.equals("original", bp.condition)
				end
			end
		end)
	end

	it("preserves intervening DAP changes at existing and empty targets", function()
		for line = 1, 2 do
			vim.api.nvim_win_set_cursor(0, { line, 0 })
			assert.is_false(input(api.set_log_point, { "ignored<CR>" }, function()
				dap.set_breakpoint("external")
			end))
			assert.equals("external", api.snapshot()[file][line].condition)
		end
	end)

	it("preserves a cancelled move and consumes a valid source once", function()
		local function move()
			return api.edit_breakpoint(9)
		end
		assert.is_false(input(move, { "<CR>", "<Esc>" }))
		assert.equals("pending", store.load()[file][2].condition)
		assert.is_true(input(move, { "<CR>", "5<CR>", "<CR>" }))
		assert.same({ { line = 1, condition = "pending", hitCondition = "5" } }, store.load()[file])
		assert.is_false(input(move, {}))
	end)

	it("does not place a stale unresolved entry", function()
		assert.is_false(input(function()
			return api.edit_breakpoint(9)
		end, { "<CR>" }, function()
			assert.is_true(api.remove_unresolved(9))
		end))
		assert.same({ original }, store.load()[file])
	end)

	it("discards partial answers on Escape and Ctrl-C and accepts intentional empty fields", function()
		for _, key in ipairs({ "<Esc>", "<C-C>" }) do
			assert.is_false(input(api.edit_breakpoint, { "<C-U>wrong<CR>", key }))
			assert.is_false(input(api.set_conditional_breakpoint, { key }))
			assert.is_false(input(api.set_log_point, { key }))
			assert.same(original, store.load()[file][1])
		end
		assert.is_false(input(api.set_conditional_breakpoint, { "<CR>" }))
		assert.is_false(input(api.set_log_point, { "<CR>" }))
		assert.is_true(input(api.edit_breakpoint, { "<CR>", "<C-U><CR>", "<CR>" }))
		assert.same({ line = 1, condition = "original", logMessage = "trace" }, store.load()[file][1])
		assert.is_true(input(api.edit_breakpoint, { "<C-U><CR>", "<CR>", "<C-U><CR>" }))
		assert.same({ line = 1 }, store.load()[file][1])
		vim.api.nvim_win_set_cursor(0, { 2, 0 })
		assert.is_true(input(function()
			return api.set_conditional_breakpoint(true)
		end, { "<CR>", ">=5<CR>" }))
		assert.same({ line = 2, hitCondition = ">=5" }, store.load()[file][2])
	end)
end)
