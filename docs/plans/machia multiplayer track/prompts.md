# Two-agent multiplayer implementation

[Roadmap](machia-coordinated-development.md) · [Native coordination contract](coordination.md) · [Multiplayer slice](slice-04.md)

Start **A1 and B1 together**. Give each agent its own prompt below in a separate chat. Both work from the same baseline including these plans and current local changes. If using worktrees, verify the baseline includes uncommitted inputs. A clean checkout of HEAD alone may omit them. Leave unrelated changes and staging profiles untouched.

## A1 · Rust replica and execution isolation

```text
Implement the Rust side of Machia M1. Read docs/plans/machia multiplayer track/coordination.md and slice-04.md. Own crates/sync, crates/engine and Rust integration tests only. Agent B owns edge. Use the exact board_v1 fixture and existing chat2 transport. No vendor service, deployment, real user data or paid provider calls.

First write a failing two-client fixture using ProjectTasksClient::connect_via_transport and a test transport. Implement a separate allowlisted board document and SQLite-backed ChatDocSink. Scope state by account and stable project, never checkout path. Persist the cursor with applied data and pending batches with stable IDs before send. Recover after restart, checkpoint replacement and lost ACK. Preserve unsent edits and suppress inbound echoes. Expose a read-only engine board view for the fixture, with explicit attach and detach. Keep ordinary local tasks working.

Do not connect raw ProjectTasksHost snapshots or deltas to the room. Trace import_remote_bytes, SnapshotUpdated, TaskManager and TaskRunner. Prove a queued shared card with no assigned host cannot trigger triage, execution, retry, Git mutation or dependency release through normal events, recovery or direct claims. Include an ordinary local positive control. Inspect decoded outgoing data for seeded private fields.

Run cargo test --locked -p zeron-sync and cargo test --locked -p zeron-engine --lib -- project_tasks task_runner task_manager plus any new integration target. Report actual tests and counts, changed paths, remaining failures and how B can run the client against a local room. Leave production sync off. Do not edit B's files or the plan.
```

## B1 · ProjectRoom replay and access boundary

```text
Implement the edge side of Machia M1. Read docs/plans/machia multiplayer track/coordination.md and slice-04.md. Own edge/ only. Agent A owns Rust. Keep the existing project URLs, chat2 frames, checkpoint semantics and board_v1 fixture compatible. Use only disposable local identities and storage. No deployment, real data, paid integrations or changes to unrelated chat rooms.

First write workerd tests that exercise the actual ProjectRoom with two devices, not just the route mock. Cover WebSocket and HTTP delivery, duplicate batch IDs, lost ACK, ordered reconnect, checkpoint compaction, stale cursor recovery and pending independent edits. Check project isolation and rejection of unauthenticated or wrong-org callers under the current route. Provide an isolated test membership fixture for A and B and denial of a same-org third user. Keep fixture authority out of production. Do not relax the existing org check before M2.

Fix demonstrated room or routing defects within edge. Keep opaque board rows separate from execution authority. Assert that a queued card cannot create a grant. Document which validations still require M2 before any real sharing. Provide a reproducible local test endpoint or harness and exact startup, identity and reset instructions for A's joint test. Avoid production credentials and external service bindings.

From edge run npm run typecheck, npm run test:unit and npm run test:workerd. Report actual tests and counts, changed paths, remaining failures and any wire mismatch. Do not edit A's files or the plan.
```

## Join after each wave

A owns the combined demonstration and records the commands, baseline, observations and remaining gaps in the handoff. B fixes edge failures and verifies the server evidence. Keep the wire contract fixed within a wave. If a change is essential, agree on one example and its compatibility test before either side changes it. Only one agent edits shared definitions, manifests or lockfiles in a wave. A owns Rust definitions and B owns edge definitions unless the row below overrides this.

**M1 join prompt for A after B1 delivers the local harness**

```text
Run the two Rust clients against B's actual local ProjectRoom using separate temporary profiles. Repeat coordination.md M1 including a restart with unacknowledged work, compaction and duplicate replay. Verify matching decoded cards and stable identities, an empty acknowledged outbox, no private canaries and zero execution side effects. Check a local-only project still runs. Record any missing evidence. A mock-only pass does not close M1. Keep shared execution disabled.
```

## Follow-up prompts

After the preceding join passes, send each agent the common instruction and its column for the next row. These are separate implementation waves.

> Read coordination.md, initiatives.md and the relevant slice. Implement only your assigned column. Start with a failing fixture. Preserve local behaviour, use native Machia services, and run the relevant Rust, desktop or edge checks from the roadmap. Report commands, evidence, residual risks and the interface the other agent consumes. Keep new features opt-in until the joint demonstration passes.

| Wave | Agent A | Agent B | Joint demonstration |
| --- | --- | --- | --- |
| M2 | Own edge. Implement persistent project membership, single-use invites, revocation and permission checks on all room paths. Define the typed HTTP examples first. | Own Rust and desktop. Build Project Settings invitations, checkout binding, role presets, stale state and account teardown against stubbed examples. | Invite across orgs, deny a same-org outsider, revoke a live socket and reject offline replay. Inspect shared bytes. |
| M2.5 | Own engine, sync and Rust protocol. Attribute ordinary edits, implement the collision matrix, generation handling and local drift notices. | Own edge and desktop UI. Implement expiring scoped activity and show warnings with freshness using fixtures. | Two chats overlap without a task. Test isolated bakeoffs, shared checkouts, private modes and crash expiry. |
| M3 | Own edge and sync. Persist decision versions, audience, evidence and successor links. Rebuild authorised indexes after restart. | Own engine, protocol and UI. Link decisions to initiatives and revisions, show stale anchors and handle conflicting approvals. | Restore a decision in another chat, invalidate an anchor and retain the historical rationale. |
| M4 | Own engine, harness and protocol. Build one filtered context query service and budgeted pre-turn assembly. | Own MCP and desktop. Expose paginated read-only tools and inspectable source links using the agreed response fixture. | Switch providers, verify permissions and truncation, measure tool calls and tokens. |
| M5 | Own edge. Implement versioned grants, funding checks, fencing, renewals and receipt deduplication. | Own Rust and desktop. Gate triage, dispatch and settlement, show ownership and stop on lost authority. | Race claims, expire a delayed winner and reject its late result. |
| M6 | Own engine and sync. Capture and restore portable checkpoints and verify their base and digest. | Own edge and desktop. Authorise artifact access and show recoverability, takeover and missing data. | Lose a host mid-edit, resume elsewhere and fence the returning host. |
| M7 | Own syntax and engine. Incrementally index signatures and expose a local contract-change query with confidence and fallback. | Own sync, edge, harness and UI. Filter deltas per audience and track, deliver warnings by capability. | Detect a stale caller without leaking a sibling track or blocking an unrelated same-name symbol. |
| M8 | Own Rust and Git integration. Reconcile actual target inclusion, lost acknowledgements and dependent release. | Own edge and desktop. Deduplicate receipt operations and display pending, disputed and verified delivery. | Recover a lost acknowledgement with one verified integration and one observed dependent start. |
