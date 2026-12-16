# Reliable breakpoint persistence

For installation, a first breakpoint, and an example key mapping, see the
[quick start](../README.md). For the command and Lua API reference inside
Neovim, run `:help persistent-breakpoints`. The [upstream audit](upstream-audit.md)
records the original findings and sources.

## Lifecycle and debugger contract

Setup reads the working directory's store and restores breakpoints in loaded
files. BufReadPost and BufWinEnter reconcile the affected buffer. SessionLoadPost
checks all loaded buffers. Restoration waits for Neovim to load a file, and
repeated events reuse the in-memory state for the current project.

Mapped changes save immediately. Writes and unloads capture moved signs and
renames in the affected tracked buffer. At exit, one scan captures the final
positions across the project. Unchanged state skips the disk write. External
renames of unopened files cannot be inferred. Only `line`, `condition`,
`hitCondition` and `logMessage` persist. Adapter IDs, verification results and
buffer numbers are transient.

The plugin uses public DAP setters and clear operations to notify active
adapters. [debugger.lua](../lua/persistent-breakpoints/debugger.lua) uses
`dap.breakpoints.get()` to read structured fields. It also checks nvim-dap's
`dap.run_to_cursor` listener to recognize temporary signs. Test both contracts
when upgrading DAP. Support for conditions, hit counts and log messages depends
on the adapter.

The effective working directory, including a window- or tab-local directory,
owns the store. Realpath canonicalizes existing roots, without globally
lowercasing case-sensitive volumes. Aliases realpath cannot unify may produce
separate stores. Windows drive/UNC and unusual filenames never enter shell
commands; relative persisted filenames and NUL are rejected.

During any DAP session, cwd switching is deferred with a warning and edits still
belong to the original project. After termination/disconnect, a scheduled refresh
or subsequent buffer/directory event reconciles cwd. Failed saves and unreadable
destinations block edits, including clear, even if a debugger starts later.

### Renames and copies

A breakpoint belongs to a file path. Neovim keeps the buffer number and its
live signs when you change the name. The plugin checks both file identities
and saved records before it accepts that change.

- When the original file disappears and its identity matches the destination,
  the plugin moves the records. A new, unwritten buffer can also move between
  two unused names.
- `:saveas new.py` copies the live and unresolved breakpoints after the write
  succeeds. The original file keeps its last saved list. A bare `:file new.py`
  while the original still exists waits for a write to that new file.
- An existing destination, a different file identity, or saved records at
  the destination can make the transfer ambiguous. This includes unopened
  files, missing files with saved records, and paths through symlinks.
  Even `:saveas!` cannot replace another file's saved breakpoints.

On a warning, check both paths in `:PBList`. The plugin keeps both lists and
leaves live signs alone. Edits to that buffer, explicit project saves, reloads
and project switches can fail until you resolve the name. Other files can
still save. `:PBExport` includes the last accepted records for the conflicting
files. Review any later live DAP edits separately before closing the buffer.

Return to the original working directory if needed. Use `:file a.py` to put
the original name back or `:saveas unused.py` to create a separate copy.
To work on the destination itself, first preserve any unsaved text, then
wipe the renamed buffer with `:bwipeout` and open the destination from disk.
Reloading with `:edit!` or unloading with `:bunload` can retain the old signs.

### Recover a failed project switch

Suppose you change from A to B and the warning names A as the owner. DAP still
shows A's signs. `:PBList`, `:PBDiff` and `:PBExport` use A's last snapshot,
including any changes awaiting a successful write. Opening more files in B
doesn't retry the damaged store. Edits, reload and explicit saves return false.

1. Export pending changes to a new file. For a conflict in A, review the
   differences and follow the multiple-editor recovery steps below.
2. To keep working in A, return to its directory. Review any direct DAP edits.
   To adopt untracked file breakpoints, call `store_breakpoints()` there.
3. To enter B, fix the reported error first. Back up malformed files before
   repairing them. In B, run
   `:lua require("persistent-breakpoints.api").load_breakpoints()`.
   A directory or session refresh also retries. If signs changed during
   recovery, return to A to review them before replacing them.

On a failed **initial** load there is no previous project. You can still use
live breakpoints and export them. Saving and clearing fail until the store
loads successfully. Export unsaved edits before restarting.

### Using nvim-dap directly

Restoring a file or editing it through this plugin starts tracking its buffer.
For direct DAP calls in a new file, call
`require("persistent-breakpoints.api").breakpoints_changed_in_current_buffer()`
to start tracking and save immediately. In tracked buffers, writes, unloads,
exit and project snapshots can capture direct DAP or DAP UI edits. Calling
`store_breakpoints()` also adopts buffers with live file breakpoints.

Run to Cursor temporarily replaces signs across the project. Until DAP restores
them on stop or termination, the plugin pauses edits, automatic saves and
restoration. Lists, comparisons and exports use the last captured snapshot.
Save pending edits before starting a run if you plan to quit mid-run.

Restore matches live and saved breakpoints by line. A live breakpoint wins a
field mismatch and the plugin warns. Each placement reselects the target
buffer, even if a load hook opens another file. Hook errors produce a warning.
The plugin rejects nested edits during restoration.

### Troubleshooting

| Symptom | Action |
| --- | --- |
| An edit reports that the target changed | Check the active window, file, cursor and working directory. Inspect the breakpoint again before retrying. Prompts discard all answers if another callback changes the buffer text, owner, live fields or unresolved source. |
| A line join produced conflicting signs | Identical signs collapse into one saved entry. For different fields, the plugin retains the last good snapshot of that file. Export it if you need both records, then run `:PBEdit` on the joined line. Other files can still save. |
| A breakpoint is marked `[unresolved]` | Open its file and run `:PBEdit {saved-line}` at a new location or `:PBRemoveUnresolved {saved-line}`. Later refreshes also retry lines when a file grows. |
| Neovim requests a named file buffer | Open the source file or save the unnamed buffer first. Quickfix, terminal and virtual URI buffers lack a persistent file target. |
| A reload failed during a temporary read error | Restore read access and retry. The previous successful load still supplies the comparison baseline. If another editor saved in the meantime, follow the recovery steps below. |
| The first load failed | Export any edits before closing. Back up and repair the store, then reopen the project. An editor with unsaved changes refuses to reload over them. |

## Storage and migration

Storage is `stdpath("data")/nvim_checkpoints/v1-<sha256-root>.json`:

```json
{
  "version": 1,
  "root": "/absolute/canonical/project",
  "breakpoints": {
    "/absolute/source.cpp": [
      {"line": 42, "condition": "x > 0", "hitCondition": ">= 5", "logMessage": "x={x}"}
    ]
  }
}
```

Empty maps/lists may encode as `[]`; both empty representations are accepted.
Absent, empty and explicit clear differ: absent state can import legacy data;
an existing versioned empty store always takes precedence. Unknown schema,
wrong root, malformed fields/lines, relative names, symlink/nonregular files
and files over 4 MiB are rejected.

When no versioned store exists, the cwd-derived legacy JSON is read/validated.
The first successful mutation writes and verifies the new copy. **Legacy bytes
are never rewritten or removed.** A changed legacy source during migration
rejects saving. Old filename collisions cannot be disambiguated: inspect imported
markers when projects had colliding names. Other cwd aliases and custom legacy
`save_dir` overrides require manual review; no speculative scan imports other
projects. The plugin retains `setup({save_dir = ...})` for custom storage. A relative directory is resolved against the effective cwd at setup. Update old
Lazy overrides to the fork owner; do not install both repositories. Do not mix old/new editors during migration.

When updating an older configuration, remove `load_breakpoints_event` and
`always_reload`. Setup registers the restore events automatically. The old
`perf_record` and `print_perf_data` functions and the internal `utils`,
`inmemory`, and `config` modules have been retired. Use
`persistent-breakpoints.api` for integrations.

The deprecated Ex commands `:PBLoad`, `:PBReload`, and `:PBStore` have been
removed. Setup handles routine loading and saving. For mappings that need an
explicit operation, call `load_breakpoints()`, `reload_breakpoints()`, or
`store_breakpoints()`, respectively, from `require("persistent-breakpoints.api")`.

For rollback, close editors, back up the checkpoint directory, restore the
previous config/lockfile and run `:Lazy restore`. Legacy originals remain usable.
New edits exist only in versioned files: review and copy the `breakpoints` map
to the appropriate backed-up legacy JSON to retain them. Never blindly overwrite
an ambiguous legacy filename; retain new files until rollback is verified.

## Failure recovery and multiple editors

New directories use POSIX 0700 and files 0600. Existing permissions and Windows
ACLs are not rewritten. Store-file symlinks are rejected; a symlink at the writable
directory blocks saving. Parent directories are trusted user storage, not a
sandbox against a process running as the same OS user.

Saving exclusively creates `<store>.lock` and compares the current bytes with
this editor's baseline. The writer flushes and closes a unique sibling file,
reads it back and verifies its bytes. Only then does it rename that file over
the destination and advance the baseline. A failed write or verification leaves
the previous file in place. The lock covers the comparison through the rename.

Conflicts, corruption and permission failures warn and retain unsaved memory.
Later changes/writes/exit retry transient failures. Dirty state is never silently
reloaded or blindly merged with another editor's clear. Manual retry:
`:lua require("persistent-breakpoints.api").store_breakpoints()`.

If a clear fails, live breakpoints stay active. Retry the clear after resolving the
storage error. Project names containing literal environment references such as
`$PROJECT` now get their own store. If an older version expanded the name,
inspect the old project's snapshot before moving any breakpoints. Its store may
also contain breakpoints from the directory with the expanded name.

After a conflict, use `:PBDiff` in the rejected editor to inspect additions,
removals and field changes. It compares the pending snapshot with a fresh read of
the owned store, including entries for unloaded files. The comparison leaves the
save baseline intact, so a later save still detects the conflict.

In the editor whose save was rejected, run `:PBExport <file>` before quitting.
Choose a new filename in an existing directory where you keep backups. File
completion is available, including for paths with spaces.

```vim
:PBExport /path/to/backups/second\ editor.json
```

Wait for the export confirmation. If the name exists or writing fails, keep the
editor open and retry with a writable, unused filename. Exporting leaves the
shared store and the editor's pending changes intact.

The JSON is the file-to-breakpoints map returned by `snapshot()`. It includes
current sign positions in tracked buffers, their condition, hit count and log
message fields, and retained entries for unloaded files. The second Lua return
value is the owned store filename. After closing the relevant editors, compare
the export with the winning store's `breakpoints` field and reconcile manually.

Corrupt files are not automatically deleted or replaced by empty maps: back up,
repair JSON or restore a reviewed backup. Deleting versioned files can expose
older legacy state again. Use `:PBClearAllBreakpoints` to clear the owned project's state.

Interrupted writers may leave `.lock` / `.tmp-*` siblings. They are never stolen
or imported automatically. Stop all relevant editors, back up and inspect the
directory, then remove only stale lock/temp files. File fsync is performed, but
parent-directory fsync is not: power-loss durability is not guaranteed.
Network shares and Windows antivirus/rename interference require native testing.

## Validation and limitations

Tests use temporary directories, never real user stores. Storage coverage includes
all fields, first run/clear, migration preservation, malformed/truncated JSON,
schema/path validation, Unicode/drive/UNC paths, injected permissions and I/O
failures, partial writes, symlinks, stale writers and stale locks. Lifecycle tests
use real DAP signs/setters for breakpoint edits, restart-like reinitialization,
late/session loads, multiple files, renames, switches, clear and adapter notification.

The recovery suite tests two concurrent editors and checks the winning store
from a third process. A separate quit test counts scans and checks moved signs.
CI runs the full suite on Linux and storage tests on Windows and macOS. The
Windows suite skips the symlink case when privileges may differ. The debugger
tests use simulated sessions. Network shares, power loss and live debuggees
require separate validation. See the [test matrix](../CONTRIBUTING.md#checks).
