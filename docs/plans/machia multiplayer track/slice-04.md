# 04 · Multiplayer, identity and resource reconciliation

[Delivery plan](machia-coordinated-development.md) · [Architecture](architecture.md) · [Decision register](decisions.md)

Start [parallel M1 fixtures](prompts.md). Require M5 authority before shared execution, including 1.4, 2.2 and 4.2. Apply the [initiative and handover contract](initiatives.md). Use crates/sync/src/project_tasks.rs, crates/engine/src/lib.rs, crates/doc/src/project_tasks.rs, edge/src/project-route.ts, project-room.ts and project-room.test.ts.

## 4.1 See the same task after reconnect

Follow [native coordination](coordination.md) for M1, M2 and M2.5. Attach one ProjectTasksClient per active synced project to a separate approved board replica. Keep raw local set_sync_hook deltas and import_remote_bytes outside this path. Test idle expiry, ambiguity and intentional overlap in ordinary chats after membership enforcement. Persist cursors and unsent updates, suppress echoes and detach on sign-out. Resolve shared identity separately from local checkout paths. Authorise every route including checkpoints by current project membership. Share redacted summaries, observable tool activity, outputs and rules. Limit source visibility independently. Display stale and offline states.

**Prove** two accounts on different clients see one task after duplicate delivery, restart and rejoin. A third account cannot read or write it. Inspect exported bytes for private prompts, device paths and secrets. Leave local projects independent.

## 4.2 Admit and settle shared work exactly once in the project record

Exercise try_acquire_lease concurrently. Add server-side fenced grants outside the replicated document where required. Proposed authority is ProjectRoom. Acquire before admission snapshot, verify expiry, monotonic token and versions after asynchronous work, renew and reject stale owners at dispatch and integration. Deduplicate provider operations, reconcile after lost acknowledgements and enforce target permissions independently of clients. Offline changes stay provisional. Pause conflicts at safe boundaries. Show current owner and recovery status.

**Prove** race claims, delay a model beyond expiry, disconnect the former host and replay its finalisation. Expect one accepted run per track, one verified receipt and eventual recovery. Never imply that a disconnected process has stopped without acknowledgement.

## 4.3 Share code without requiring Git knowledge

Default to direct pushes to the configured shared target (normally main) for authorised collaborative or sync-enabled projects. No automatic per-task branches. Respect required reviews and protections. Offer alternative policies in Integration settings and natural language. Commit at coherent boundaries. Queue offline pushes and label them pending.

Order publication per repository and target across hosts. Fetch the latest tip before applying attributable changes, verify the resulting revision and publish only as a fast-forward. If another writer wins, refresh, reconcile and reverify before retrying. Never force-push over intervening work. Confirm remote inclusion before releasing shared code consumers.

**Prove** race two compatible changes from separate machines. Both land once on main with no task branches. Repeat with conflicting changes and a lost acknowledgement. Surface unresolved conflicts, retain both contributions and avoid duplicate commits.

Existing folders stay local until sync is wanted. Offer GitHub at onboarding and invite, guide provider-owned sign-in or user-completed registration, support joining without it for permitted collaboration. Prefer scoped authorisation. Keep storage provider replaceable. Pin remote identity and policy. Automatically group related tasks, update eligible PRs, keep unrelated changes separate and permit checked direct pushes under policy. An open PR stays pending. Reconcile actual target inclusion, including provider-confirmed squash results. Verify remote dependents fetch the necessary base.

**Prove** a non-connected teammate participates in a decision without accessing source. One PR carries two task receipts. Closing without merge cannot unblock a consumer. A second machine reads the accepted squash result.

## 4.4 Reconcile files and multiple repositories

Extend crates/engine/src/workspace_files.rs, repos.rs and apps/zgx/ui/ds/file_tree.luau with a versioned resource registry over normal directories. Offer provider recommendations when needed, remember approved rules and automate within them. Track persistent ID, logical path, provider ID, content hash, revision, availability and retrievability. Apply individual overrides, patterns, characteristics, folders and defaults within mandatory rules. Materialise dependencies on demand and migrate tracked assets deliberately. Keep temporary outputs task-scoped. Track code and asset references, repair only deterministic reversible changes under user policy.

**Prove** co-locate local, Git and external assets. Combine a rename and compatible edit, distinguish a copy, preserve divergent binaries and resolve grouped offline conflicts. Offer solo bulk local restore with a safety point. Report an unavailable historical asset. Track each target receipt separately when repo two fails after repo one succeeds.

## 4.5 Invite, govern and leave

Model optional organisations, workspaces, standalone membership, zero-to-many repositories and shared project resources. Owner is the only fixed role. Offer editable Member and Community Contributor permission presets. Support multiple owners, user-defined roles, project transfers and forks. Enforce configurable extra approvals for removing owners, transfers and deletion. Track dependencies on personal infrastructure and let organisations require shared ownership.

**Prove** remove a member, revoke access, providers and devices, preserve attribution, decisions, tools and project work, leave assignments unassigned and flag inaccessible external resources. No automatic private-data transfer or mandatory handover.
