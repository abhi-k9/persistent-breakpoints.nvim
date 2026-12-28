# Reliable breakpoint persistence

For installation, a first breakpoint, and an example key mapping, see the
[quick start](../README.md). For the command and Lua API reference inside
Neovim, run `:help persistent-breakpoints`.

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
commands. The store rejects relative filenames and embedded NUL bytes.

During any DAP session, cwd switching is deferred with a warning and edits still
belong to the original project. After termination/disconnect, a scheduled refresh
or subsequent buffer/directory event reconciles cwd. Failed saves and unreadable
destinations block edits, including clear, even if a debugger starts later.

### Named collections

The active profile owns the live signs, tracked buffers and unresolved queue.
Saving, clearing, listing, comparing and exporting all use this collection.
Inactive profiles are independent snapshots. A rename, copy or line edit in
one collection leaves the others at their saved paths and lines. A missing
source file keeps its records until explicitly cleared. Opening a matching
file after activation retries restoration.

Session files restore the workspace. When a session returns to a project,
the plugin loads that project's latest persisted selection. Restoring a
session in the same workspace keeps the current in-memory collection.

Create makes an empty collection. Save As copies the active collection,
including unloaded files. Both leave the current selection in place. Create,
rename and delete skip live sign enumeration. Copying and switching check for
untracked file breakpoints. Review them, then run `:PBProfileSave` to adopt
them if appropriate.
Profile changes pause during debugging. Ordinary edits and explicit saves
continue in the pinned project except during Run to Cursor.

On activation the plugin saves pending source edits, then rechecks both the
snapshot and index against disk under the project lock. It validates the
destination, stages the selection file and verifies the new DAP signs.
Lines beyond the file end stay unresolved. Only then does the plugin replace
the index and run load hooks. Workspace changes and explicit reloads also
verify signs before transferring ownership. If placement or publication
fails, the plugin tries to restore the original signs by buffer. If DAP also
fails during rollback, edits freeze to protect the saved source. Export,
close and restart before making more changes.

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
`store_breakpoints()` also adopts loaded buffers with live file breakpoints.
If a file opened with `:noautocmd` has saved entries, first call
`load_breakpoints()` to reconcile them. Inspect any live signs before doing
so because a live sign wins a same-line conflict.

Run to Cursor temporarily replaces signs across the project. Until DAP restores
them on stop or termination, the plugin pauses edits, automatic saves and
restoration. Lists, comparisons and exports use the last captured snapshot.
Save pending edits before starting a run if you plan to quit mid-run.

Restore matches entries by line and warns about field mismatches. A setter
can return normally even when no sign was placed. On startup or file open,
unplaced lines remain pending so a later save cannot erase them. If DAP
removes a sign and fails to place its replacement, the old fields remain
available for retry. Open `:PBList` and call `load_breakpoints()` after
correcting the problem. Retry the intended edit once the sign is back.

A load hook can open a second file. Restoration finishes the first file and checks
newly loaded buffers. Hook errors produce a warning. Nested plugin edits
are blocked until restoration finishes.

### Troubleshooting

| Symptom | Action |
| --- | --- |
| An edit reports that the target changed | Check the active window, file, cursor and working directory. Inspect the breakpoint again before retrying. Prompts discard all answers if another callback changes the buffer text, owner, live fields or unresolved source. |
| A line join produced conflicting signs | Identical signs collapse into one saved entry. For different fields, the plugin retains the last good snapshot of that file. Export it if you need both records, then run `:PBEdit` on the joined line. Other files can still save. |
| A breakpoint is marked `[unresolved]` | Open its file and run `:PBEdit {saved-line}` at a new location or `:PBRemoveUnresolved {saved-line}`. Later refreshes also retry lines when a file grows. |
| Neovim requests a named file buffer | Open the source file or save the unnamed buffer first. Quickfix, terminal and virtual URI buffers lack a persistent file target. |
| A reload failed during a temporary read error | Restore read access and retry. The previous successful load still supplies the comparison baseline. If another editor saved in the meantime, follow the recovery steps below. |
| The first load failed | Export any edits before closing. Back up and repair the store, then reopen the project. An editor with unsaved changes refuses to reload over them. |
| The picker reports a changed project or profile | Reopen `:PBProfiles` in the intended directory. Reloading or replacing a profile invalidates an outstanding confirmation. |
| A profile cannot activate | Check for a running debugger, untracked DAP signs, a conflicting editor, damaged JSON, a stale lock or denied writes. Inspect the destination with `:PBProfileInspect {name}`. |

## Storage and migration

By default each project uses `stdpath("data")/nvim_checkpoints/v1-<sha256-root>.json`.
The versioned document stores the project root and a map of source files.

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

Both `{}` and `[]` are accepted for empty collections. An empty versioned
store takes precedence over legacy data. The plugin rejects unknown schemas,
wrong roots, malformed entries, relative names, nonregular files and files
over 4 MiB. Use a private directory. The store file and its immediate
directory must both be free of symlinks. The plugin trusts parent directories.
New directories use POSIX mode 0700 and files 0600. Existing permissions and
Windows ACLs stay unchanged.

With no versioned file, the plugin checks the legacy filename for the original
working directory. A long directory name can exceed the filesystem limit when
flattened. In that case the plugin can still create a hashed store. The first
successful change writes the versioned copy and leaves the legacy bytes
untouched. A changed legacy file blocks migration. Review old records if
directory aliases or underscores in project names could have caused a collision.

### Profile files

The original v1 file remains Default. No index is required until the first
Create or Save As, which also writes a v1 Default if needed. With `<base>`
standing for the full v1 filename including `.json`, the siblings are

| File | Purpose |
| --- | --- |
| `<base>.profiles.json` | Version 1 index with canonical root, a revision token, names keyed by ID, active ID and optional previous ID |
| `<base>.profile-<id>.json` | Version 1 snapshot with an additional `profile` field matching its ID |
| `<base>.lock` | Shared writer lock for Default, all named snapshots and the index |

Default uses the ID `default`. Named IDs are 32 random hexadecimal digits.
Display names never form paths. A rename changes only metadata. Each index
change gets a fresh revision so a switch away and back still invalidates an
older editor. Startup reads only the index and selected file. Each document
has its own 4 MiB bound. A new snapshot is written before its index entry,
and a deleted entry is retired before unlinking the file. An interruption
can therefore leave an unreferenced snapshot. Preserve it for review.
If the first Create or Save As fails, the plugin removes newly written
snapshots whose bytes still match its own writes, including a newly
materialized Default. Existing stores and legacy data stay intact.

### Profile recovery and downgrade

1. If possible, use `:PBExport {new-file}` for unsaved edits. An export covers
   only the active snapshot. It contains sensitive paths and expressions.
2. Close all editors and privately back up the **entire** checkpoint directory.
   Restore the index and matching snapshot files together. Check each root,
   ID and version. Never replace a missing named file with an empty Default.
3. A corrupt index, invalid selection or missing selected file blocks loading.
   If the index itself disappears, an editor that loaded it rejects a reload.
   A fresh editor cannot distinguish its absence from an older installation
   and opens Default. Recover a missing index from backup before creating
   profiles. There is no automatic scan or import of orphan files.
4. Reopen the project. Check `:PBProfileCurrent`, `:PBProfiles` and `:PBList`.
   Reconcile exported entries with the matching profile's `breakpoints` map.

For a planned downgrade, save, select Default, close all editors and make
the backup above. Earlier v1 versions use Default only. Keep the siblings
for re-upgrade. Never mix versions in concurrent editors.

When upgrading, install one copy of the plugin and keep any custom `save_dir`.
Relative paths resolve at setup. Avoid running old and new versions together.
For rollback, close editors and back up the checkpoint directory before
restoring the old plugin. Review the versioned `breakpoints` map for later
edits missing from the legacy file. Keep both copies until you verify them.

## Failure recovery and multiple editors

Keep the editor open if a save fails. Changes remain in memory. Clear checks
for conflicts and verifies the temporary file before touching DAP. It then
verifies the signs are gone before publishing the empty snapshot. Failure
during either final step triggers the same rollback as a profile change.
After fixing a transient error, repeat the clear or retry a pending save with
`:lua require("persistent-breakpoints.api").store_breakpoints()`.

### Another editor saved first

Selection is shared on disk. Each editor keeps its own loaded selection
until it switches workspaces or explicitly reloads. For a clean snapshot,
`:lua require("persistent-breakpoints.api").reload_breakpoints()` adopts the
published selection. A stale editor cannot save over a renamed, deleted or
reselected profile. If you have pending changes, follow these steps.

1. In the editor with the rejected save, run `:PBDiff`. Quickfix shows the
   differences between disk and memory, including closed files. This preview
   preserves conflict detection. The comparison uses your loaded profile,
   even if the other editor selected a different one. If it was deleted,
   proceed directly to export.
2. Export the pending snapshot to a new file in an existing private backup
   directory. Keep it outside version control. Absolute paths, conditions,
   hit counts and log messages can contain sensitive details.

   ```vim
   :PBExport /path/to/backups/second\ editor.json
   ```

3. Wait for confirmation before quitting. If the name exists or writing fails,
   retry with a different path. Store and lock names are reserved. An export
   leaves the shared store and pending changes intact.
4. Close the editors and back up the winning store. Compare the export with
   its `breakpoints` field and reconcile changes manually. The export contains
   only the file map. The store also requires its version and project root.

### Corruption or interrupted writes

Back up malformed stores before repairing the JSON or restoring a reviewed
backup. Deleting a versioned file can expose old legacy state again. To clear
the active profile use `:PBClearAllBreakpoints`.

A writer holds `<base>.lock` while checking the last known bytes, writing
and flushing a temporary sibling, verifying it and renaming it over the
destination. After an interruption, close all relevant editors, back up the
directory and remove only confirmed stale `.lock` and `.tmp-*` files.
If the lock disappears or changes identity during staging, the writer
aborts publication and leaves any replacement lock alone. Export unsaved
edits with `:PBExport {new-file}`. Never remove a live lock. The filesystem
cannot make the identity check and the following rename a single operation.
The parent directory is not synced, so power loss can still lose a save.
Network shares and antivirus interference need local validation. See the
[test matrix](../CONTRIBUTING.md#checks) for automated coverage.
