# Machia architecture and migration contract

[Roadmap](machia-coordinated-development.md) · [Product](product.md) · [Decisions](decisions.md)

Baseline inspected 14 December 2026 in the working tree, including pending edits. Paths below are relative to this document. Existing functionality and proposed contracts are distinguished so a slice can start without assuming future components exist.

**22 December update.** The baseline below is historical. Selection and delivery are separate in the local engine. Apply the [initiative contract](initiatives.md) to project state, model budgets, handover and execution authority. The transport client and room exist, but end-to-end project sync and distributed grants still need implementation and proof.

For current storage ownership, replica isolation, access checks, lifecycle and rollout, follow [native multiplayer coordination](coordination.md). Its M1 boundary supersedes any earlier suggestion to import shared rows into the runnable local document.

## Where to change the current system

| Current code | Observation and next boundary |
| --- | --- |
| [Protocol](../../../crates/proto/src/project_tasks.rs), [document](../../../crates/doc/src/project_tasks.rs) | TaskStatus is a tagged enum with Completed terminal. ProposalTrack, WorkflowPreset, completion rules and resolve_pipeline_for already exist. Extend persisted records additively and test missing fields. |
| [Startup](../../../crates/engine/src/lib.rs), [task host](../../../crates/engine/src/project_tasks.rs), [RPC](../../../crates/engine/src/rpc.rs) | Startup opens ProjectTasksHost and starts TaskManager and TaskRunner. RPC reaches select_attempt, which checks ID membership, sets Completed and emits TaskSettled. Make mutation eligibility a shared engine check. |
| [Runner](../../../crates/engine/src/task_runner.rs), [manager](../../../crates/engine/src/task_manager.rs) | Dependencies inspect completed IDs. Several legacy and matrix paths use auto_merge to complete. Worktree creation can fall back to the original path when isolation is optional. Audit all FullAccess call sites, manager cleanup and cancellation together. |
| [CI gate](../../../crates/engine/src/ci_gate.rs), [review](../../../crates/engine/src/task_review.rs) | Empty command lists pass the low-level gate and whitespace is skipped. aggregate_council calculates quorum over supplied verdicts. Validate effective requirements and expected slots before interpreting results. |
| [Sessions](../../../crates/engine/src/sessions.rs), [task tools](../../../crates/mcp/src/tools/tasks.rs), [harnesses](../../../crates/harness/src) | project_orchestrator_prompt recognises a chat ID prefix or title. Keep that surface, add intent-based intake for ordinary conversations and a non-recursive worker assignment. Existing native adapters execute first. |
| [Journal](../../../crates/engine/src/run_journal.rs), [chat checkpoint](../../../crates/engine/src/chat2_checkpoint.rs), [persistence](../../../crates/engine/src/chat_persistence.rs) | Replayable events and chat document transport do not reconstruct file bytes. Add the separate message → workspace revision mapping before exposing historical Run. |
| [Repos](../../../crates/engine/src/repos.rs), [diff sync](../../../crates/engine/src/diff_sync.rs), [watcher](../../../crates/engine/src/fs_watch.rs) | Reuse worktree creation, cleanup checks and shared watching. Diffs are observations. Capture immutable revisions and reconciliation evidence separately. |
| [Sync](../../../crates/sync/src/project_tasks.rs), [route](../../../edge/src/project-route.ts), [room](../../../edge/src/project-room.ts) | ProjectTasksClient and set_sync_hook/import_remote_bytes exist. No engine wiring call sites found in the inspected Rust tree. The room describes an org-scoped log relay. Trace runtime membership, cursors and attachment before enabling dispatch. |
| [Task store](../../../apps/zgx/ui/account/tasks.luau), [proposal](../../../apps/zgx/ui/ds/subtask_proposal.luau), [inspector](../../../apps/zgx/ui/ds/task_focus_view.luau), [matrix](../../../apps/zgx/ui/screens/shell/sdlc_matrix.luau) | Inspector currently offers “Select & merge”. Keep Luau surfaces and move everyone onto the same commands, derived state, pending indicators and subscriptions. |
| [Scheduled](../../../apps/zgx/ui/screens/shell/scheduled.luau), [provider scheduling](../../../crates/engine/src/self_schedule.rs), [background](../../../crates/engine/src/keep_running.rs) | Scheduled has ui.persist task state, provider wakeups have process lifetime and keep-running already defaults on. Reconcile UI state with durable execution and retain existing background behaviour. |
| [Preview](../../../crates/preview/src/lib.rs), [selection](../../../apps/zgx/ui/ds/selection_menu.luau), [comments](../../../apps/zgx/ui/screens/chat/comments.luau) | Preserve HTTP routing and existing selection interactions. Explicitly model capture, control grants and revision anchors before remote input. |

## Proposed data boundaries

Use stable IDs across devices. Names below describe responsibilities, not a mandatory table layout. Extend the current protocol and stores before introducing new infrastructure. Significant architectural substitutions go to Decisions.

| Record | Identity and invariants |
| --- | --- |
| Conversation → turn → branch | Provider-independent, private by default. Link visible content, parent, attachments, checkpoints and provider session references. A session may be replaced. A task can have multiple origins and outlive a chat. |
| Initiative ↔ task | Optional grouping with scope, deadlines, acceptance and milestones. One task represents one outcome. Track alternatives compete. Dependencies express deliverable prerequisites. Use separate links for duplicate, follow-up, experiment and reversal. |
| Task → track → attempt | Persist requester, intent, workflow snapshot, policy version, revision counter, active owner generation, required resource bases and candidate. Route private origins and device paths through private records. |
| Evidence → receipt | Key by exact evaluated revision, stage, workflow and reviewer identity. Integration records repository, target, previous revision, candidate, resulting revision, actor and operation key. An external delivery records its own equivalent proof. |
| Decision → proposal revision | Affected scopes, alternatives, rationale, participants, required policy, responses and final actor. New proposal invalidates stale votes. Approval never applies to a changed revision silently. |
| Event → effect → recovery point | Parent instruction, actor, grant, cause, target version, before/after refs, idempotency key, acknowledgement and possible compensation. Keep secrets and private reasoning out. |
| Resource → revision → binding | Logical identity survives moves. Physical paths and credentials are device-local. Track immutable hashes separately from provider references and available historical content. |
| Workflow → run → step/item | Snapshot inputs, expected effects, adapter capability, cost ceiling, attempts, output refs, retry limits and unresolved effects. Built-ins and extensions use the same validated operations. |

## Shared checkout scheduling

Reserve intended writes atomically per physical checkout before dispatch. Normalise paths, aliases and case according to the filesystem. Include rename endpoints, parent directory operations, shared generated files and repository-wide mutations. Separate files in one folder can run concurrently. A folder-wide claim covers descendants. Overlap queues only the conflicting work. Recheck actual scope before expansion and release reservations on settlement or safe cancellation.

These reservations coordinate cooperative writers. They cannot constrain an unrestricted shell or external editor. If disjoint writes cannot be established, serialise the affected writers. Check freshness before applying changes where supported. Detect unexpected edits, pause affected work, preserve versions and surface uncertainty. A Git worktree separates files but does not restrict machine access.

## Transition and recovery rules

1. Ingest a stable request once. Resolve visibility, operating mode, permissions and any assignment. Persist a private draft, isolated experiment or shared task according to intent. A retry returns its prior result.
2. Validate expected version, actor, current attempt, cancellation, conflicts and authority before mutation and again after awaits. Persist changes before publishing UI events. Rebuild derived state on reconnect.
3. Track task closure, board visibility, dependency conditions and execution evidence independently. A user can close a task immediately. Automatic closure checks the requested outcome. Notify settlement once. Selection can precede verification. Integration follows pending → integrating → conflict or receipt. A consumer requiring integrated code checks the target revision unless the requirement itself changes. Neither manual closure nor a discarded experiment supplies that revision.
4. For shared grants retain one current owner per operation with a renewable expiry and monotonically increasing fencing token. Offline computation cannot mint shared authority. Verify at the target or use an authorised integration service. Document merges alone cannot fence external writes.
5. Before a side effect record intent. After interruption reconcile with the destination. Do not repeat a send, payment, deployment or merge whose result is unknown. Present uncertain items separately. Multi-target changes track partial success and explicit compensation.
6. Check current authority even when replaying an old snapshot. Scope access at retrieval, prompt assembly, execution, artifact export and link resolution. Model recommendations, synced preferences and generated controls cannot grant privileges.
7. Cancel or revoke outstanding attempts before conflicting recovery. Compose undo from attributable effects. Preserve intervening work and record an inverse operation with its own audit trail.

## Interruption and recovery

Reuse [session controls and restart recovery](../../../crates/engine/src/sessions.rs), [journal markers](../../../crates/engine/src/run_journal.rs) and [the chat action](../../../apps/zgx/ui/screens/chat/store.luau). Keep the existing interrupt path for Stop and the existing steering path for redirection.

| Action | Required outcome |
| --- | --- |
| Steer | Deliver a correction through the supported harness path. Keep the task active. |
| Stop implementation | Record pause intent and use Zeron’s normal interrupt for the run and its managed background work. Preserve partial edits. Resume only on user direction. |
| Pause task | Suspend further scheduling at a safe boundary and retain progress. |
| Cancel task | End future execution and reassess dependencies. Preserve recoverable changes. Discard is a separate action. |
| Stop service | Target the selected preview or development server explicitly. Keep other sessions intact. |
| Emergency stop | Apply the wider scope selected in [5.4](slice-05.md). Report unconfirmed hosts. |

Track desired task state separately from observed execution. Persist the stop against the current attempt before interrupting its writers. Block new steps, retries, provider fallback and integration immediately. Show Stopping while awaiting acknowledgements. A queued interrupt or TaskSettled event alone cannot prove termination. Keep overlapping work blocked until the writer is known to have stopped or its write capability is revoked. Ignore stale results and protect a newer attempt from a delayed stop.

Leave process lifetime to the existing harness. Runtime-owned shells, servers and previews may exit with it. Do not add service detachment or machine-wide process cleanup. Refresh preview availability after Stop.

On unexpected interruption, reuse recover_stale and its existing defaults of three revival attempts in a 12-hour window. Expose configurable limits and automatic recovery. Before dispatch, reconcile user intent, current task and attempt, permissions, ownership, workspace changes, unanswered prompts and outstanding effects. Skip cancelled, closed, removed and deliberately stopped work. Revalidate on explicit resume. A provider change or host transfer follows existing policy only after these checks.

Persist requested, started, confirmed, failed or outcome unknown for consequential operations under Machia's control. Reconcile unknown results against Git or the external destination before retry or fallback. Reuse confirmed results. Retry only when safe. When an opaque command or missing receipt leaves uncertainty, pause the affected work and surface a decision. Recovery prompts alone cannot guarantee safe replay.

## Compatibility and release discipline

Ship readers and capability negotiation before new enum writers. Old readers that cannot represent an active task must be prevented from dispatching or rewriting it. Preserve existing IDs, dormant history, matrix overrides and custom stages. Reconcile uncertain legacy completions against Git, with no automatic historical reruns. Keep migrations resumable. Test stale desktop, mobile and edge peers.

Use independent rollout controls for new intake, integration, shared dispatch and external effects. To roll back, stop admission, fence active work, reconcile receipts and retain worktrees, evidence and history. Fall back to a compatible reader. Never re-enable unsafe completion by downgrading writers.
