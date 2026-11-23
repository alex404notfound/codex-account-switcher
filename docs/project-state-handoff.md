# Project ownership during account handoff

The switcher changes the shared `CODEX_HOME/auth.json`. Desktop also persists project lists, sidebar state, and project migration checkpoints in `CODEX_HOME/.codex-global-state.json`. Changing the credential alone can expose the outgoing account's legacy project state to the incoming account.

## Local implementation evidence

Inspection of the installed macOS Desktop app, version **26.1103.60933**, build **25894**, established the following behavior. The evidence is the shipped JavaScript inside `/Applications/ChatGPT.app/Contents/Resources/app.asar`, not a real-account switch test:

- `.vite/build/early-bootstrap-133-68be35d8b32e1fce.js`, module `90908`, defines `electron-account-renderer-state-v1` as `{ owner, inactive }`. Each inactive owner stores `{ atoms, globals }`.
- The owner is the lowercase hexadecimal SHA-256 digest of the UTF-8 bytes of `JSON.stringify([userId, accountId])`. It is not the saved profile UUID or email address. The array order and compact JSON encoding matter.
- The same file's `GlobalState` implementation calls `selectRendererOwner(null)` at startup. When the ownership marker exists, it archives the current account's project globals and account-specific renderer atoms, clears the active projection, and later restores the newly authenticated owner's archive. Shared preference atoms remain shared.
- When the marker is absent, `selectRendererOwner` does nothing. The normal in-app account switch creates it in `beginRendererAccountSwitch(previousPrincipal)`. Replacing `auth.json` while Desktop is closed bypasses that initialization.
- `.vite/build/early-bootstrap-815-e030c49be4b9c405.js` migrates cached local projects to app-server projects and synchronizes thread memberships. Its migration checkpoint identity includes the host and Codex home. Correct account-specific renderer state is therefore needed before the target account starts using those cached projects.

Relevant globals include `local-projects`, `electron-saved-workspace-roots`, `active-workspace-roots`, `electron-workspace-root-labels`, `project-order`, `pinned-project-ids`, `selected-project`, and the project migration and thread assignment maps. Restoring only a project list would leave related sidebar and migration state inconsistent.

## Handoff rule

After Desktop exits and the outgoing credential has been checked against the active profile, prepare the native ownership marker before replacing the credential:

1. If no global-state file exists, leave it absent.
2. If a valid native ownership marker already exists, preserve it and all its archives unchanged. Desktop performs the owner transition itself on restart.
3. For legacy state without a marker, derive the outgoing account's native owner from its credential principal and add only `{ "owner": "<owner digest>", "inactive": {} }` under `electron-account-renderer-state-v1`.
4. Preserve all other JSON values. Atomically install the updated file using the same secure file-writing discipline as the credential store. Any read, parse, identity, or write failure stops the handoff before credentials change.

The switcher does not swap project lists, edit archived owners, relabel projects, move conversations, or create a second project archive. Desktop remains responsible for its schema and account transitions. A failed target verification or registry commit may leave the initialized marker in place: it still correctly names the outgoing owner, so reopening the restored original account selects its own state.

The state file's `.bak` is Desktop's fallback, not an independent account snapshot. History, session files, indexes, SQLite databases, WAL files, and the backup are outside this initialization's write scope.

## Boundaries and regression checks

First activation has no outgoing credential to identify an owner. It must not guess ownership from the selected target, an email, a profile UUID, or the presence of project paths. Existing native metadata remains authoritative. A missing state file needs no migration.

If nonempty legacy state exists but the outgoing user/account principal is unavailable, the handoff stops before replacing credentials. Empty state needs no migration. If the primary state file is missing, a valid Desktop `.bak` may seed the new primary without changing the backup; malformed primary state fails visibly. The principal is checked against the active profile again before writing, so an intervening CLI login cannot relabel the outgoing projects.

This integration depends on Desktop's native marker and hash contract. The installed build above supports it; older Desktop versions that ignore this marker are not proven to isolate projects by this change. Platform adapters still share the same handoff implementation, but local JavaScript inspection is evidence for the inspected macOS build only.

The fix prevents a missing ownership marker from carrying legacy projects into the next account. It cannot infer the original owners of projects already mixed by earlier switches, recreate deleted projects, or prove recovery of damaged history projections. Existing native archives must be retained so Desktop can restore the state it already knows about.

Use isolated synthetic account homes to cover:

- legacy A → B → A, with different projects and two accounts sharing an email;
- the exact native hash, including JSON string escaping;
- preservation of existing owner metadata, inactive archives, unknown JSON values, shared preferences, and history/index/WAL/backup bytes;
- first activation, absent global state, and already-owned state;
- malformed state, unavailable outgoing principal, failed atomic replacement, target verification failure, and registry commit failure;
- the actual installed Desktop `GlobalState` implementation, with synthetic files only, showing the legacy leak and the corrected native owner transition.

The last check validates the integration contract independently of a Swift reimplementation of the selector. A complete real-account handoff remains a manual acceptance test.

A local fixture executed the inspected app's actual `GlobalState` module (`26661`) and owner/hash module (`90908`) with synthetic JSON files. Without a marker, selecting B retained A's project, reproducing the leak. Adding the outgoing A marker allowed native startup and selection to preserve distinct A/B project lists, project order, sidebar atoms, a shared `thread-sort-key` preference, and inactive archives through A → B → A → B. Schema validation, logging, debounce, and unrelated import adapters were stubbed; the native owner selection, hashing, and file persistence code were unmodified. This is narrower than launching the complete Desktop app or testing real account authentication.
