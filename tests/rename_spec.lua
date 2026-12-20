-- Each run gets a new DAP instance and a normal Neovim shutdown. Read the
-- versioned JSON from the parent so an in-memory snapshot cannot mask a loss.
local assert = require("luassert")
local Store = require("persistent-breakpoints.store")

describe("breakpoint file identity", function()
	local root, store, a, b, saved
	local function run(code)
		local script = root .. "/editor.lua"
		vim.fn.writefile(
			vim.split([[
			vim.opt.rtp:prepend(vim.env.PB_CHECKOUT)
			vim.opt.rtp:append(vim.env.DAP_PATH)
			require("persistent-breakpoints").setup({ save_dir = "store" })
			local api = require("persistent-breakpoints.api")
			local dap = require("dap")
			local function points()
				local buf = vim.api.nvim_get_current_buf()
				return require("dap.breakpoints").get(buf)[buf] or {}
			end
		]] .. code, "\n"),
			script
		)
		local result = vim.system(
			{ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-n", "-l", script },
			{ cwd = root, env = { PB_CHECKOUT = vim.fn.getcwd() }, text = true }
		):wait(5000)
		assert.equals(0, result.code, result.stderr)
		return result.stderr
	end

	local function disk()
		return vim.json.decode(vim.fn.readfile(store.path)[1]).breakpoints
	end

	before_each(function()
		root = vim.fn.tempname() .. " project"
		vim.fn.mkdir(root, "p")
		a, b = root .. "/a.py", root .. "/b.py"
		vim.fn.writefile({ "a1", "a2" }, a)
		vim.fn.writefile({ "b1", "b2" }, b)
		store = Store.new(root .. "/store", root)
		assert(store.load())
		saved = {
			[a] = { { line = 1, condition = "A" } },
			[b] = { { line = 2, condition = "B" } },
		}
		assert(store.save(saved))
	end)

	after_each(function()
		vim.fn.delete(root, "rf")
	end)

	it("does not let an unnamed buffer claim a saved path with raw signs", function()
		run([[
			dap.set_breakpoint("scratch")
			vim.cmd("file b.py")
			api.load_breakpoints()
			assert(not api.store_breakpoints())
			assert(#points() == 1 and points()[1].condition == "scratch")
		]])
		assert.same(saved, disk())
		run([[
			vim.cmd.edit("b.py")
			assert(#points() == 1 and points()[1].condition == "B")
		]])
	end)

	it("requires reconciliation before edits or adoption after a missed read event", function()
		run([[
			vim.cmd("noautocmd edit b.py")
			assert(#points() == 0)
			assert(not api.toggle_breakpoint())
			assert(#points() == 0)
			dap.set_breakpoint("new")
			assert(not api.store_breakpoints())
			assert(api.load_breakpoints())
			assert(api.store_breakpoints())
		]])
		table.insert(saved[b], 1, { line = 1, condition = "new" })
		assert.same(saved, disk())
	end)

	it("protects the unopened destination on quit and restores both files in a fresh editor", function()
		local bytes = vim.fn.readblob(store.path)
		local messages = run([[
			vim.cmd.edit("a.py")
			assert(vim.fn.bufloaded("b.py") == 0)
			vim.cmd("file b.py")
			vim.cmd.qa()
		]])
		assert.matches("a.py.-b.py.-:file", messages)
		assert.same(bytes, vim.fn.readblob(store.path))
		assert.same(saved, disk())
		assert.same({ "b1", "b2" }, vim.fn.readfile(b))
		assert.same({ "a1", "a2" }, vim.fn.readfile(a))
		run([[
			vim.cmd.edit("b.py")
			assert(#points() == 1 and points()[1].line == 2 and points()[1].condition == "B")
			vim.cmd.edit("a.py")
			assert(#points() == 1 and points()[1].line == 1 and points()[1].condition == "A")
		]])
	end)

	it("keeps overlapping fields and unresolved lines separate across refresh, export and unload", function()
		saved[a][2] = { line = 3, hitCondition = "5", logMessage = "late A" }
		saved[b] = { { line = 1, condition = "B", hitCondition = "2" }, { line = 4, logMessage = "late B" } }
		assert(store.save(saved))
		run([[
			vim.cmd.edit("a.py")
			vim.cmd("file b.py")
			vim.api.nvim_buf_set_lines(0, -1, -1, false, { "third", "fourth" })
			vim.api.nvim_exec_autocmds("SessionLoadPost", {})
			assert(not api.store_breakpoints())
			assert(not api.reload_breakpoints())
			assert(not api.remove_unresolved(3))
			assert(not api.set_breakpoint({ condition = "wrong" }))
			assert(#points() == 1 and points()[1].condition == "A")
			api.export_snapshot("backup.json")
			vim.cmd("bwipeout!")
			vim.cmd.edit("b.py")
			assert(#points() == 1 and points()[1].condition == "B")
		]])
		assert.same(saved, vim.json.decode(vim.fn.readfile(root .. "/backup.json")[1]))
		assert.same(saved, disk())
	end)

	it("keeps surviving source signs isolated when Neovim reuses the renamed buffer", function()
		run([[
			vim.cmd.edit("a.py")
			vim.cmd("file b.py")
			vim.cmd("edit!")
			assert(not api.store_breakpoints())
			vim.cmd.enew()
			vim.cmd("bunload b.py")
			vim.cmd.edit("b.py")
			assert(not api.store_breakpoints())
			vim.cmd("bwipeout")
			vim.cmd.edit("b.py")
			assert(api.store_breakpoints())
			assert(#points() == 1 and points()[1].condition == "B")
		]])
		assert.same(saved, disk())
	end)

	it("retains existing records through forced save-as and a write to a missing saved path", function()
		for _, remove in ipairs({ false, true }) do
			if remove then
				assert(vim.uv.fs_unlink(b))
			end
			run([[
				vim.cmd.edit("a.py")
				vim.cmd("saveas! b.py")
				assert(not api.store_breakpoints())
			]])
			assert.same(saved, disk())
		end
	end)

	it("checks saved identities even after a filesystem move with buffer events suppressed", function()
		assert(vim.uv.fs_unlink(b))
		run([[
			vim.cmd.edit("a.py")
			assert(vim.uv.fs_rename("a.py", "b.py"))
			vim.cmd("noautocmd file b.py")
			assert(not api.store_breakpoints())
			vim.cmd.edit("other.py")
			assert(api.set_breakpoint({ logMessage = "unrelated" }))
		]])
		saved[root .. "/other.py"] = { { line = 1, logMessage = "unrelated" } }
		assert.same(saved, disk())
	end)

	it("distinguishes a new copy from a filesystem move and leaves the source of a copy intact", function()
		saved[a][2] = { line = 8, logMessage = "pending" }
		assert(store.save(saved))
		run([[
			vim.cmd.edit("a.py")
			vim.cmd("file new.py")
			assert(not api.store_breakpoints())
			vim.cmd("file a.py")
			vim.cmd("saveas copy.py")
			assert(api.store_breakpoints())
			assert(api.set_breakpoint({ condition = "copy" }))
		]])
		local copy = root .. "/copy.py"
		saved[copy] = { { line = 1, condition = "copy" }, saved[a][2] }
		assert.same(saved, disk())
		run([[
			vim.cmd.edit("copy.py")
			assert(vim.uv.fs_rename("copy.py", "moved.py"))
			vim.cmd("file moved.py")
			assert(api.store_breakpoints())
		]])
		saved[root .. "/moved.py"], saved[copy] = saved[copy], nil
		assert.same(saved, disk())
	end)

	it("blocks an existing file without records and a saved path reached through a directory alias", function()
		vim.fn.writefile({ "other" }, root .. "/other.py")
		run([[
			vim.cmd.edit("a.py")
			vim.cmd("file other.py")
			assert(not api.store_breakpoints())
			vim.cmd("file a.py")
			assert(api.store_breakpoints())
		]])
		assert.same(saved, disk())
		assert(vim.uv.fs_symlink(root, root .. "/alias", { dir = true }))
		assert(vim.uv.fs_unlink(b))
		run([[
			vim.cmd.edit("a.py")
			vim.cmd("saveas alias/b.py")
			assert(not api.store_breakpoints())
		]])
		assert.same(saved, disk())
	end)

	it("rejects adoption of raw signs after renaming an untracked buffer over a saved file", function()
		vim.fn.writefile({ "raw" }, root .. "/raw.py")
		run([[
			vim.cmd.edit("raw.py")
			dap.set_breakpoint("raw")
			vim.cmd("file b.py")
			assert(not api.store_breakpoints())
			assert(not api.breakpoints_changed_in_current_buffer())
		]])
		assert.same(saved, disk())
	end)

	it("keeps the winner's newly claimed destination when the stale editor confirms a move", function()
		local target = root .. "/moved.py"
		local winner = vim.deepcopy(saved)
		winner[target] = { { line = 1, condition = "winner" } }
		local script = root .. "/winner.lua"
		vim.fn.writefile({
			"vim.opt.rtp:prepend(vim.env.PB_CHECKOUT)",
			'local store = require("persistent-breakpoints.store").new("store", vim.fn.getcwd())',
			"local map = assert(store.load())",
			'map[vim.fn.getcwd() .. "/moved.py"] = { { line = 1, condition = "winner" } }',
			"assert(store.save(map))",
		}, script)
		local messages = run([[
			vim.cmd.edit("a.py")
			assert(vim.uv.fs_rename("a.py", "moved.py"))
			vim.cmd("file moved.py")
			local result = vim.system({ vim.v.progpath, "-u", "NONE", "-i", "NONE", "-l", "winner.lua" }):wait()
			assert(result.code == 0, result.stderr)
			assert(not api.store_breakpoints())
			api.export_snapshot("stale.json")
		]])
		assert.matches("another editor", messages)
		assert.same(winner, disk())
		assert.same(saved[a], vim.json.decode(vim.fn.readfile(root .. "/stale.json")[1])[target])
	end)

	it("protects the owner during debugging and a failed switch, then permits recovery", function()
		vim.fn.mkdir(root .. "/other")
		run([[
			vim.cmd.edit("a.py")
			dap.sessions()[98765] = {}
			vim.cmd("file b.py")
			vim.cmd.cd("other")
			assert(not api.toggle_breakpoint())
			assert(not api.store_breakpoints())
			dap.sessions()[98765] = nil
			assert(not api.load_breakpoints())
			assert(#points() == 1 and points()[1].condition == "A")
			vim.cmd.cd("..")
			vim.cmd("file a.py")
			assert(api.store_breakpoints())
			vim.cmd.cd("other")
			assert(vim.tbl_isempty(api.snapshot()))
		]])
		assert.same(saved, disk())
	end)
end)
