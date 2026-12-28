# persistent-breakpoints.nvim

Keep nvim-dap breakpoints between Neovim sessions. This maintenance fork saves
ordinary breakpoints, conditions, hit counts, and log messages per working
directory. Reopen a file from the same project directory to restore its
breakpoints. Use optional [named profiles](#breakpoint-profiles) to keep
separate collections for different debugging tasks in the same project.

## Install and configure

Use Neovim 0.12.7 or 0.13.x with
[nvim-dap](https://github.com/mfussenegger/nvim-dap#installation).
With lazy.nvim, add this plugin spec.

```lua
{
  "abhi-k9/persistent-breakpoints.nvim",
  dependencies = { "mfussenegger/nvim-dap" },
  opts = {},
}
```

With another plugin manager, install both plugins and call
`require("persistent-breakpoints").setup({})` in your Neovim config. To change
the storage location, pass `save_dir` in the setup options. The default is
`vim.fn.stdpath("data") .. "/nvim_checkpoints"`.

## Try it

1. Start Neovim in your project directory and open a source file.
2. Place the cursor on a line and run `:PBToggleBreakpoint`. The plugin saves
   the breakpoint immediately. Run the command again to remove it.
3. Quit, start Neovim from the same directory, and run `:PBList`. Press
   Enter on a quickfix entry to open the file at its breakpoint.

The plugin sets no keymaps. Here are two optional mappings.

```lua
vim.keymap.set("n", "<F9>", "<cmd>PBToggleBreakpoint<CR>", { desc = "Toggle saved breakpoint" })
vim.keymap.set("n", "<leader>bp", "<cmd>PBProfiles<CR>", { desc = "Breakpoint profiles" })
```

## Breakpoint profiles

Your existing collection is **Default**. Keep using it without changing
your setup or migrating any files. Each project remembers its own active
and previous profiles. Run `:PBProfiles` to browse and manage them using
Neovim's built-in picker or your configured `vim.ui` provider.

Try this in a project with a saved breakpoint.

1. `:PBProfileSaveAs Startup` makes an independent copy of Default, including
   closed files and unresolved lines. `:PBProfileCreate Memory debugging`
   creates an empty collection. Both leave Default active.
2. `:PBProfileUse Startup` switches to the copy. Add a condition with `:PBEdit`.
3. `:PBProfileUse Memory debugging` gives you a clean slate. Add a breakpoint
   with `:PBToggleBreakpoint`. Edits save to the active profile automatically.
4. Quit and restart Neovim in the same project. `:PBProfileCurrent` shows
   `Memory debugging`. Open your file to see its sign. `:PBProfileInspect Startup`
   shows the other collection in quickfix without activating it.
5. `:PBProfilePrevious` returns to Startup. `:PBProfileDefault` brings back
   your original collection.

Use `:PBProfileSave` to capture direct DAP changes. `:PBProfileRename {name}`
renames the active named profile. `:PBProfileDelete {name}` asks before
deleting an inactive named profile. Enter names with spaces as written.
Default is permanent. Finish debugging before changing profiles.

Switching saves the source first. If DAP cannot restore the destination,
the plugin attempts to put the original signs back. Review `:PBList` and
export unsaved changes with `:PBExport {new-file}` before quitting.
See `:help persistent-breakpoints-profiles`
for the Lua API and [profile recovery](doc/reliability.md#profile-recovery-and-downgrade)
before restoring a backup or downgrading.

## Work with breakpoints

These commands, including list, diff and export, use the active profile.

| To… | Run |
| --- | --- |
| Set a condition or log message at the cursor | `:PBSetConditionalBreakpoint` or `:PBSetLogPoint` |
| Create or edit a breakpoint, including its hit count | `:PBEdit`. Delete a field's text to clear it. Press Escape to cancel the edit. |
| Find a breakpoint in any file in the project | `:PBList`. An unloaded file gets its breakpoints when you open it. |
| Move a saved breakpoint that the plugin couldn't place | In its file, put the cursor on the desired line and run `:PBEdit {saved-line}`. |
| Remove one unresolved breakpoint | `:PBRemoveUnresolved {saved-line}` in its file |
| Clear the active profile and live DAP signs | `:PBClearAllBreakpoints` |

Use a named file buffer to set breakpoints. Press Escape or Ctrl-C to discard
all answers. If the cursor, file, text, window, project, profile or target breakpoint
changes while you type, the plugin cancels the edit. Review the location and
start the command again. If DAP rejects a placement, a previously saved
breakpoint can appear as `[unresolved]`. After correcting the problem, retry
with `:lua require("persistent-breakpoints.api").load_breakpoints()`.

During nvim-dap's **Run to Cursor**, the plugin keeps the last project
snapshot and pauses edits until DAP restores the original signs. If you join
two lines with different
breakpoint fields, use `:PBEdit` on the joined line to choose the fields to
keep. The previous snapshot for that file remains available via `:PBExport`.

If a buffer changes names, the plugin checks the destination before transferring
breakpoints. A collision keeps both saved lists. Restore the source name with
`:file` or use `:saveas` with an unused path. See
[renames and copies](doc/reliability.md#renames-and-copies) for recovery.

The effective working directory selects one project for the whole editor.
During debugging, edits still belong to the original project. If saving that
project or loading the next one fails, **edits and clear are blocked**.
`:PBList`, `:PBDiff` and `:PBExport` still use the original project. Return
to its directory, or repair the problem and retry the switch with
`:lua require("persistent-breakpoints.api").load_breakpoints()`.

Leave the project lock in place while any editor is saving. A missing or
replaced lock during staging cancels publication.

If a save reports that another editor changed the store, keep the editor with
the rejected save open. Use `:PBDiff` to inspect changes and
`:PBExport {new-file}` to save a recovery copy before quitting. Choose a
private backup directory outside the repository. Exports include absolute
paths, conditions and log messages. Compare the export with the winning
store's `breakpoints` map to reconcile the changes.

See `:help persistent-breakpoints` for commands, setup options, and Lua API
examples. For storage details and upgrades, see the
[reliability and migration guide](doc/reliability.md).

## Find your way around the code

Follow one `:PBToggleBreakpoint` from the cursor to disk and back.

1. Neovim registers the command in [the Vimscript entry point](plugin/persistent-breakpoints.vim).
   It calls `toggle_breakpoint()` in the [public Lua API](lua/persistent-breakpoints/api.lua).
   Keymaps and integrations use that same function.
2. In [core.lua](lua/persistent-breakpoints/core.lua), `toggle()` checks the
   target and asks [debugger.lua](lua/persistent-breakpoints/debugger.lua)
   to toggle the sign. It checks the result in that buffer and passes the
   same sign list to [capture.lua](lua/persistent-breakpoints/capture.lua).
   Capture updates just that file in the active collection.
   [tracking.lua](lua/persistent-breakpoints/tracking.lua) checks renames
   before [records.lua](lua/persistent-breakpoints/records.lua) combines
   live and unresolved lines.
3. In [store.lua](lua/persistent-breakpoints/store.lua), `save()` checks that
   the breakpoint store still matches the bytes this editor last loaded or saved.
   It holds a lock through that check and the replacement, so a second editor
   with an older snapshot can detect the conflict.
4. On the next launch, [setup](lua/persistent-breakpoints/init.lua) calls
   `core.setup()`. It reads the project store and calls
   [restore.lua](lua/persistent-breakpoints/restore.lua) to reconcile loaded
   files. Buffer events retry saved lines as files open. To see how
   `:PBList` and `:PBDiff` present those snapshots, read
   [views.lua](lua/persistent-breakpoints/views.lua).

## Run the tests

The [contributor guide](CONTRIBUTING.md) covers the architecture, local
checks, and pull request workflow.

From the repository root, set `PLENARY_PATH` and `DAP_PATH` to the absolute
paths of your local dependency checkouts. To get fresh copies in a temporary
directory, run these commands in the same shell as the tests.

```sh
deps=$(mktemp -d)
git clone --depth 1 https://github.com/nvim-lua/plenary.nvim.git "$deps/plenary.nvim"
git clone --depth 1 https://github.com/mfussenegger/nvim-dap.git "$deps/nvim-dap"
export PLENARY_PATH="$deps/plenary.nvim" DAP_PATH="$deps/nvim-dap"
```

Run all suites on each supported Neovim version. Each uses a temporary store.

```sh
nvim --headless --noplugin -u NONE -l tests/run.lua
```

- For persistence and file errors, start with [store_spec.lua](tests/store_spec.lua).
- For switching, rollback and multi-editor profile tests, see [profiles_spec.lua](tests/profiles_spec.lua).
- For commands, sign movement, and restore events, start with [lifecycle_spec.lua](tests/lifecycle_spec.lua).
- For file identity, save-as and restart checks, see [rename_spec.lua](tests/rename_spec.lua).
- For scheduled changes during keyboard input, see [prompts_spec.lua](tests/prompts_spec.lua).
- For a conflict between two editors and recovery on restart, start with [recovery_spec.lua](tests/recovery_spec.lua).
