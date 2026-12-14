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

## Explicit local conversation sharing (macOS)

Project and renderer ownership remain isolated. Sharing local conversations does not require removing the renderer marker, rewriting account archives, or mutating the thread creator fields in SQLite or rollout headers.

Codex's [app-server protocol](https://github.com/openai/codex/blob/main/codex-rs/app-server/README.md#local-history-by-account) supports unscoped local `thread/list` discovery. The switcher's **Shared Local Chats** page uses the active home, enumerates scoped and unscoped results with their own cursors, and renders the union of local top-level threads without storing a new history index. It validates that rollouts are inside the local session/archived-session directories. No account-scoped renderer data or remote host is queried.

The inspected Desktop CLI 0.174.0-alpha.17 rejects resuming some originals when the current user/workspace differs. For these, the page offers an explicit **Continue here** action. It verifies the active profile and source thread, calls native `thread/fork` with `excludeTurns: true`, then opens the new thread via the Desktop `codex://threads/<uuid>` deep link. It never calls `turn/start` or alters original creator metadata. A fork is a new independently evolving chat, not a synchronized copy or a way to bypass the original resume policy. Future messages are processed by the current active account in the normal way.

An isolated integration probe with the installed CLI, a synthetic account-A rollout and synthetic account-B credentials confirmed that the scoped list omitted A, the unscoped list included A, and the native fork persisted a new ID visible in B's scoped list while retaining A's original file. The synthetic backend was unreachable (loopback port 9); no real accounts or messages were involved. Desktop UI and real-account usage still require user acceptance testing.

Desktop's separate discovery cache at `CODEX_HOME/sqlite/codex.db` contains `local_thread_catalog` rows for both local and ChatGPT-hosted threads. Cloud rows use `host_id = chatgpt:<accountId>:<userId>` and `source_kind = chatgpt`; they are not saved local rollouts. The switcher reads only cached titles for verified registered principals, joining optional project names through the matching account/user/project backing metadata in `state_5.sqlite`. Both databases are opened read-only, and missing-candidate rows are excluded. Cloud titles are displayed separately from forkable local threads; a confirmed owner-account switch is required when the selected original belongs to another account. No cloud transcript fetching, reassignment, or synchronization occurs.

The per-chat **Continue Here** action uses the installed Desktop's conversation read route at `https://chatgpt.com/backend-api/conversation/<uuid>`. It verifies the actual bearer principal against the selected source host, uses only that owner's saved profile, performs a bounded first-party HTTPS GET with redirects disabled, and never changes the active login. A 401 permits one native credential-refresh attempt in the source home, and other denials fail closed. The parser walks only the current message branch and retains visible user/assistant text; internal system/developer messages, hidden reasoning, tool calls, alternate branches, and files are excluded. It writes structured `messages.json`, a human-readable local preview, and `record.json` under a new UUID in private Application Support. The manifest is committed last. Subsequent selections reuse that synchronized-local thread ID rather than re-fetching, overwriting or duplicating its newer local history. Other cloud conversations are not read. The endpoint is an inspected Desktop implementation detail, not a stable public export API; an incompatible response must fail visibly.

For native visibility, the switcher generates exactly one new, explicitly imported legacy-format local rollout using the copy UUID and a custom originator, keeping the user and assistant message roles as separate native events/response items instead of a single pasted prompt. The new import is intentionally unowned local history (`account_scoped: false`); it never edits creator fields, headers or content of any original thread. It atomically installs the new file without replacing an existing rollout, then uses native `thread/read`, `thread/name/set`, `project/create`, `thread/metadata/update` and scoped `thread/list` requests to register the copy in a separate local project whose workspace is private and empty. The returned project must have the expected local root and no cloud backing. The manifest records the native ID after successful verification. Retry reuses the same UUID and idempotency key, and never submits `turn/start`. A synthetic integration test with the installed CLI verified that both accounts could read the individual user and assistant messages, list the local thread and resume the same imported thread by ID. This depends on the legacy rollout reader of the installed version; the full Desktop sidebar may cache project assignments, so the switcher opens the direct native deep link. Live cloud retrieval needs an actual authenticated network and is not covered by the isolated offline tests. A read-only probe against the selected cloud chat returned HTTP 403 with an HTML Cloudflare response; the importer distinguishes this from JSON account-level denials and does not attempt to bypass it. Successful live retrieval has not been verified in that environment.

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
