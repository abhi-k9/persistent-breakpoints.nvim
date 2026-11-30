# Persistent breakpoints: maintenance fork

Persists nvim-dap breakpoints per canonical working directory. Requires Neovim
0.12+ and nvim-dap. This fork preserves ordinary, conditional, hit-count and
logpoint fields with validated, atomic storage and conflict detection.

```lua
require("persistent-breakpoints").setup({
  save_dir = vim.fn.stdpath("data") .. "/nvim_checkpoints",
})
```

The public API remains `persistent-breakpoints.api`: `toggle_breakpoint`,
`set_conditional_breakpoint`, `set_log_point`, `clear_all_breakpoints`,
`breakpoints_changed_in_current_buffer`, `store_breakpoints`,
`load_breakpoints`, and `reload_breakpoints`. Operations return save success
where relevant. `snapshot()` returns a recovery map and owned store filename.
`on_load_breakpoint` is supported. Loading follows BufReadPost, BufWinEnter,
SessionLoadPost and DirChanged automatically; legacy `load_breakpoints_event`
and `always_reload` options are no longer needed. `perf_record`/`print_perf_data`
and internal utils/inmemory/config modules are retired.

## Working with saved breakpoints

| Command | Action |
| --- | --- |
| `:PBList` | Open the project's breakpoints in quickfix, sorted by file and line. Entries show all configured fields and mark unloaded files or unresolved lines. Press Enter to jump. |
| `:PBEdit` | Create or edit the breakpoint at the cursor. Each prompt starts with its current value. Clear a field by deleting its text. Escape cancels the entire edit. |
| `:PBEdit {saved-line}` | Move an unresolved breakpoint from that line in the current file to the cursor. The prompts start with the saved fields. Accepting them replaces any breakpoint at the cursor. |
| `:PBRemoveUnresolved {saved-line}` | Remove one unresolved breakpoint from the current file. |
| `:PBDiff` | Preview differences between the saved project and this editor in quickfix. Each changed line shows its disk and memory values. Use `:PBExport {new-file}` to keep a recovery copy. |

To replace all fields at the cursor from a mapping, call the Lua setter. Omitted
fields are cleared. An empty table sets an ordinary breakpoint.

```lua
require("persistent-breakpoints.api").set_breakpoint({
  condition = "x > 0",
  hitCondition = "5",
  logMessage = "x={x}",
})
```

See [reliability, migration and recovery](doc/reliability.md) before upgrading.
Original legacy stores are retained, never overwritten. Conflicts require review;
run `:PBExport <file>` in the rejected editor before closing to save its breakpoint
map to a new JSON file. No background polling or tool
installation occurs.

Tests use temporary directories and installed dependencies:

```sh
PLENARY_PATH=/path/to/plenary.nvim DAP_PATH=/path/to/nvim-dap \
  nvim --headless --noplugin -u NONE -l tests/run.lua
```

The lifecycle suite uses real DAP signs and controlled adapter boundaries.
Native Windows/macOS filesystem and live debuggee validation remain manual.
Upstream's MIT license remains in LICENSE.
