# Native multiplayer coordination

[Roadmap](machia-coordinated-development.md) · [Two-agent implementation prompts](prompts.md) · [Initiatives](initiatives.md)

Machia builds and operates both capabilities. AgentMash and Cork are design references only. Both features must work without either vendor's API, SDK, CLI, credentials, subscription or hosted data. Use Machia's existing engine, sync transport, ProjectRoom and syntax infrastructure. No background model session is needed.

## M1 · Shared board without execution

The first demonstration uses two isolated, authorised test profiles with different checkout paths. A publishes a public task title. B sees it, disconnects, edits a different card and restarts. Reconnect after compaction, replay a duplicate and lose an acknowledgement. Both boards converge. Count **zero** triage calls, worker starts, provider requests, Git writes and dependency releases caused by imported state.

| State | Owner | Recovery and boundaries |
| --- | --- | --- |
| Local tasks, private history and attempts | Existing engine and ProjectTasksDoc | Preserve local operation and existing snapshots. Never upload the local document or its history. |
| Shared board, collaborative plans and decision views | Separate allowlisted Loro document per visibility boundary | Persist the approved projection only. Rebuild views from authorised events. A board field cannot approve work. |
| Replica, cursor, outbox and query indexes | Local SQLite per account and shared project | Commit inbound state and cursor together. Commit outbound edits and stable batch IDs together. Remove only on acknowledgement. |
| Membership, accepted decision versions, grants and receipts | ProjectRoom transactional storage | Validate typed operations against current permissions and versions. Opaque document updates cannot change authority. |
| Code and inclusion evidence | Git and configured target | Check actual target inclusion, revision and verification before releasing consumers. |

Keep the existing local snapshot and RPC interfaces. Supply a separate read-only board source to the UI. The current import_remote_bytes emits SnapshotUpdated and TaskRunner scans queued tasks on that event and on recovery. Keep shared rows outside runnable documents, including on restart, manual retry, lag recovery and direct claim calls. Gate shared triage and dispatch independently. A host device ID is routing metadata.

**Fixture contract v1.** Reuse the current project room transport and chat2 frames. Use synthetic IDs org-1, proj-1, dev-a, dev-b. In a fresh Loro document use root map board_v1, keyed by task ID, with JSON string values containing only these fields.

```json
{"id":"task-a","title":"Update login","status":"queued","version":1}
```

Use task-b for the independent edit. Validate IDs, shape, size and version before display. Treat status as display data. Test concurrent edits to one card separately and surface a conflict or require a versioned retry before accepting an authoritative change. Never infer approval from Loro merge order. Keep this fixture isolated until M2. For real sharing, validate the published schema and content at a trusted boundary, including checkpoints and retained history. Reject unverifiable uploads. Use separate feeds when audiences differ.

## M2 · Project access and revocation

Map each checkout to a stable shared project ID. Existing org-scoped URLs can identify a namespace during migration. Resolve membership from authenticated identity and project, independently of caller organisation. Preserve existing local-only projects. Owner remains the fixed role. Offer editable Member and Community Contributor presets. Separate board, path, source, invitation, decision, execution, integration and spending permissions.

Invite across organisations, accept once, expire unused invites and revoke a connected user. Check current rights on every read, write, subscription, replay, checkpoint, stats request and broadcast. Close revoked sockets, cancel queued sends and invalidate private caches on sign-out or access loss. A revoked offline copy cannot be recalled. Reject its replay. Deny an unrelated same-org user. Inspect decoded rows, snapshots, history, logs and outbox for seeded secrets, private text and absolute paths.

## M2.5 · Live editing awareness

Start locally with ordinary chats, including those without tasks. In opted-in projects publish only permitted metadata through ProjectRoom. Use fs_watch and diff_sync plus turn and worktree identity. A watcher alone cannot identify the writer. Mark ambiguous changes as external or unknown. Exclude generated files, secrets and private workspaces before capture.

Each scope has project, repository, target ref, base revision, opaque workspace ID, actor, session, optional task, group and track IDs, scope kind, normalised repo-relative path, generation and expiry. Compare repository and intended target across machines. Different base revisions can still collide. Reject path escapes. Respect repository case rules.

| Pair | Behaviour |
| --- | --- |
| Two shared writers on the same path | Warn both, offer a checkpoint or isolated copy. Keep disjoint work moving. |
| Same bakeoff group with distinct tracks and verified isolated worktrees | Allow overlap. Keep unselected changes and symbol deltas inside each track. |
| Different groups, shared checkout or unrelated target writer | Apply normal overlap rules. Never suppress a warning on group ID alone. |
| Prototype | Receive authorised target drift locally. Publish no claims. Refresh base and recheck before promotion. |
| Incognito | Publish no presence, scope, decision or symbol data. Exclude from shared summaries and logs. |

Refresh on active edits, release on commit, discard or completion, and expire abandoned scopes using server time. Ignore delayed generations and stale releases. After reconnect republish current activity only. Test crashes, duplicate events, idle expiry and checkout switches with a controlled clock. Mark disconnected views stale. A warning grants no reservation or execution right.

## M3–M4 · Decisions and context in every chat

Persist decision ID, version, rationale, audience, approvers, initiative, paths, optional symbols, anchor revision and evidence. Mark superseded versions with a successor ID. Flag invalid anchors as stale for review. Preserve history and exclude stale or superseded guidance from active instructions. Exercise a rename, deletion, conflicting approval and revocation across restart.

Before each turn in sessions.rs, rank authorised context by explicit mentions, expected paths and recent edits. Include owners, freshness and blockers first, then applicable decisions and contract changes. Start with a configurable combined ceiling around 1–2k tokens. Omit empty sections, indicate truncation and treat teammate text as attributed data. Apply the same visibility and track filters to paginated read-only MCP tools query_active_scopes, query_decisions, query_symbol_changes, query_project_dependencies and query_recent_integrations. Return explicit unavailable states until each source exists.

Prove a second provider can explain a decision and detect overlap without pasted history. Measure injected tokens, exploratory tool calls, time to first useful edit and false warnings against the same task without the briefing.

## M5–M8 · Execution, handover and symbol checks

- **M5** Acquire room authority before the admission snapshot. Bind the grant to project, task, track, version, actor, device, funding and expiry. Revalidate the monotonic fence after model calls and at renewal, dispatch, result acceptance and integration. Race two clients, expire the winner and reject late settlement. No offline shared starts.
- **M6** Resume only from a retrievable authorised checkpoint with its base and digest. Recover on a second account and reconcile uncertain external effects before retry. Follow [handover](initiatives.md).
- **M7** On open and checkout, build a local SQLite symbol index using supported Tree-sitter grammars. Refresh changed files and invalidate deleted entries. Track qualified name, path, signature hash, base and visibility. Share minimal authorised deltas only. Keep the graph local. Use language services or compiler evidence to confirm ambiguous references. Fall back to file warnings for unsupported languages.
- **M7 during a turn** Surface likely stale calls after writes. Steer where supported, otherwise queue the warning for the next safe boundary. Use pre-write checks only on capable harnesses. Verify a changed API, an unrelated same-name function, isolated bakeoff tracks and an unsupported language. Measure latency and false positives before enabling blocking policy.
- **M8** Recheck against the actual target, settle one verified receipt, refresh committed baselines and retire settled deltas. Replay a lost acknowledgement and observe one dependent start. A disconnected worker remains unconfirmed until reconciled.

## Rollout and fallback

Enable board sync, presence, briefing, symbol checks and shared dispatch independently per project. Start with disposable profiles. Disable dispatch first on ambiguity, reconcile running work, then detach affected feeds. Preserve private snapshots and unsent authorised work for review. Never replay private history to rebuild a shared replica. Test upgrades from a pre-sync local project and rollback with a pending outbox before expanding the pilot.
