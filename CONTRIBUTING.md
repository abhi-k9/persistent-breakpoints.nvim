# Contributing to persistent-breakpoints.nvim

Start with the [toggle walkthrough](README.md#find-your-way-around-the-code).
The public integration points are `require("persistent-breakpoints").setup()`
and `require("persistent-breakpoints.api")`. The other Lua modules are internal.

## How a project moves between memory and disk

```mermaid
flowchart LR
    commands["Commands and Lua API"] --> core["core.lua<br/>Project for the effective cwd"]
    events["Buffer, directory and session events"] --> core
    core -->|Set or toggle| debugger["debugger.lua<br/>nvim-dap signs"]
    core --> capture["capture.lua<br/>Update the owned snapshot"]
    debugger -->|Verified live signs| capture
    capture -->|Check file identity| tracking["tracking.lua<br/>Moves and copies"]
    capture -->|Normalize live and pending lines| records["records.lua<br/>Breakpoint values"]
    core -->|Save snapshot| store["store.lua<br/>Validated project JSON"]
    store --> files["files.lua<br/>Bounded I/O, lock and replacement"]
    picker["profile_ui.lua<br/>Commands and picker"] --> commands
    core --> profiles["profiles.lua<br/>Validate and plan"]
    core --> project["project.lua<br/>Stage or roll back signs"]
    project --> store
    project --> restore
    store -->|Load files and lines| core
    core -->|Saved lines for a loaded buffer| restore["restore.lua<br/>Match by line and retry"]
    restore -->|Place missing signs| debugger
    core -->|Snapshot and disk preview| views["views.lua<br/>Quickfix lists"]
```

- **Ownership.** One editor owns one project at a time. Before switching,
  save the current project and read the destination. Active sessions defer
  the switch and pin edits to the original owner. A rejected save or unreadable
  destination freezes the old snapshot. Check `owns_edits()` before mutations,
  including automatic captures. Only `change_collection()` can finish the
  source save while switching. A retry compares live signs with the frozen
  snapshot before clearing DAP. Exercise both the retained and repaired states.
- **Interactive edits.** `input()` processes scheduled callbacks. Capture the
  target once in `core.edit_target()` and validate each answer in `api.lua`
  before asking another question or calling the setter. Keep partial answers
  out of DAP. The prompt tests use `CmdlineEnter` and scheduled keystrokes.
- **Capture.** `Capture.buffer()` reconciles one tracked file, retaining
  unplaced lines and checking renames. A direct edit reuses the verified
  buffer-local sign list. `Capture.all()` enumerates signs once for shutdown
  or a collection change. Its `replace` mode checks for unowned signs and
  `adopt` explicitly imports them. Capture never writes to disk.
- **Restoration.** Reuse an existing live sign on the same line and retain
  unresolved lines for the next refresh. The public DAP setter uses the
  current cursor and can fail silently. Check placements once per buffer
  on normal file loads. If a hook is configured, verify each sign before
  calling it because the hook can change subsequent placements.
- **Storage.** A successful load establishes the exact bytes used for conflict
  detection. A preview leaves those bytes alone. Hold the lock while checking
  them and replacing the verified temporary file. Keep malformed JSON and
  conflicting editor snapshots recoverable. Verify lock identity immediately
  before publishing a snapshot or index and before removing the lock.
  The replacement-writer case in `tests/store_spec.lua` moves a live lock
  in a temporary store to exercise this failure.

The [reliability guide](doc/reliability.md) covers migration, failure recovery
and the two nvim-dap internals that need compatibility tests.

### Follow a profile switch

1. `profile_ui.lua` passes strings directly to the public API. A picker
   callback retains a guard for the original owner, index and effective cwd.
   `profiles.lua` validates a request and prepares a new index without
   changing live state.
2. `core.change_profile()` checks debugger ownership and uses the same
   capture and save path as a workspace switch. Only the active collection
   owns tracking queues. Empty creation, rename and deletion skip DAP
   enumeration. Save As captures the source before copying.
3. `store.change()` rechecks the index and active bytes under the project
   lock. For activation, it validates the destination and prepares the new
   index file. Before publishing, it calls back into `project.lua` to stage
   and verify DAP signs through `restore.lua`. A failed stage or rename
   triggers rollback by buffer number. Reload and workspace changes use
   the same staging code. Clear uses the same pre-publication check and
   rollback around an empty snapshot.
4. After publication and lock release, core installs the owner, runs deferred
   load hooks and announces `User PBProfileChanged`. Keep user callbacks
   outside the lock. A listener may itself change the workspace.

## Development setup

Use Neovim 0.12.7 or 0.13.x. Follow the [test setup](README.md#run-the-tests)
to export `PLENARY_PATH` and `DAP_PATH` in your shell. Run commands from the
checkout root. To try the plugin manually with a disposable store, open
the README with the checkout first on the runtime path.

```sh
nvim -u NONE -i NONE --noplugin \
  --cmd 'lua vim.opt.rtp:prepend(vim.fn.getcwd())' \
  --cmd 'lua vim.opt.rtp:append(vim.env.DAP_PATH)' \
  -c 'runtime plugin/persistent-breakpoints.vim' \
  -c 'lua require("persistent-breakpoints").setup({save_dir=vim.fn.tempname()})' README.md
```

Try `:PBToggleBreakpoint`, insert a line above the sign and inspect `:PBList`.
To test restart behavior, run the recovery suite with its temporary projects.

## Checks

Use the StyLua and Lua Language Server versions pinned in the
[CI workflow](.github/workflows/ci.yml). Run these checks from the checkout.

```sh
stylua lua tests
stylua --check lua tests
lua-language-server --check=. --checklevel=Warning
nvim --headless --noplugin -u NONE -l tests/run.lua
git diff --check
```

For one suite, replace the path in this command with the desired spec.

```sh
nvim --headless --noplugin -u tests/minimal_init.lua \
  -c "lua require('plenary.busted').run('tests/store_spec.lua')"
```

Linux runs all suites on Neovim 0.12 and 0.13 against an older pinned DAP
revision and current upstream. Windows and macOS exercise storage on 0.13.
When the DAP jobs disagree, check structured enumeration and Run to Cursor
in [debugger.lua](lua/persistent-breakpoints/debugger.lua).

For a local comparison, use the same Neovim and DAP versions in both
checkouts. Run this command from each root, using the new script's absolute
path for a revision that predates it.

```sh
nvim --headless --noplugin -u NONE -i NONE -l tests/benchmark.lua
```

The script uses temporary projects and reports medians over 30 iterations.
It measures warm setup, restore, edits and switching for 10 and 5,000
breakpoints with ten live signs. On profile builds it adds eight copies and
checks resource counts across switches and session events. Compare timings
on the same machine. Only resource growth should fail the check.

## Pull requests

Branch from the fork's `main`. Include a reproduction and regression test for
a bug fix. Use a temporary project, restore any replaced functions, and count
calls for performance assertions so machine speed does not affect results.
Update [Neovim help](doc/persistent-breakpoints.txt) when commands, return
values or options change. Describe the user-visible behavior and the versions
tested in the pull request, then review the CI results.
