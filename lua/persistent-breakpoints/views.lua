-- Build quickfix entries from project snapshots so closed files can appear
-- alongside live breakpoints. Their filenames and line numbers are jump targets.
local core = require("persistent-breakpoints.core")
local M = {}

local function describe(bp)
	-- JSON quoting keeps a condition or log message with newlines on one row.
	local parts = {}
	for _, key in ipairs({ "condition", "hitCondition", "logMessage" }) do
		if bp[key] ~= nil then
			parts[#parts + 1] = key .. "=" .. vim.json.encode(bp[key])
		end
	end
	return #parts > 0 and table.concat(parts, "  ") or "breakpoint"
end

local function show(title, items, empty)
	vim.fn.setqflist({}, " ", { title = title, items = items })
	if #items > 0 then
		vim.cmd.copen()
	else
		vim.notify(empty)
	end
end

function M.list()
	local data = core.snapshot()
	-- Only loaded buffers have a restore queue. Looking them up by path lets
	-- us label closed files without loading them as a side effect.
	local loaded = {}
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) then
			loaded[vim.api.nvim_buf_get_name(buf)] = buf
		end
	end
	local items = {}
	for _, path in ipairs(vim.fn.sort(vim.tbl_keys(data))) do
		local buf = loaded[path]
		for _, bp in ipairs(data[path]) do
			local status = ""
			if not buf then
				status = "[unloaded] "
			elseif core.unresolved(buf, bp.line) then
				status = "[unresolved] "
			end
			items[#items + 1] = { filename = path, lnum = bp.line, text = status .. describe(bp) }
		end
	end
	show("Project breakpoints", items, "No project breakpoints")
end

function M.diff()
	local disk, err = core.disk_snapshot()
	if not disk then
		vim.notify("Cannot compare saved breakpoints: " .. err, vim.log.levels.ERROR)
		return false
	end
	local memory = core.snapshot()
	local files = {}
	-- Pair records by (path, line). Inserting from both snapshots preserves a
	-- line that was added on one side or removed from the other.
	for side, map in pairs({ disk = disk, memory = memory }) do
		for path, points in pairs(map) do
			local rows = files[path] or {}
			files[path] = rows
			for _, bp in ipairs(points) do
				local row = rows[bp.line] or {}
				row[side] = bp
				rows[bp.line] = row
			end
		end
	end
	local items = {}
	for _, path in ipairs(vim.fn.sort(vim.tbl_keys(files))) do
		local lines = vim.tbl_keys(files[path])
		table.sort(lines)
		for _, line in ipairs(lines) do
			local row = files[path][line]
			if not vim.deep_equal(row.disk, row.memory) then
				local before = row.disk and describe(row.disk) or "(absent)"
				local after = row.memory and describe(row.memory) or "(absent)"
				items[#items + 1] =
					{ filename = path, lnum = line, text = "disk: " .. before .. " | memory: " .. after }
			end
		end
	end
	show("Breakpoint differences (disk vs memory)", items, "Disk and memory breakpoints match")
	return true
end

return M
