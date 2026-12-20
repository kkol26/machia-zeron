# 01 · Trust the task board

[Screen designs and walkthrough](screens.md)

[Single-player roadmap](README.md) · [Related multiplayer contracts](../machia%20multiplayer%20track/slice-01.md) · [Code map](../machia%20multiplayer%20track/architecture.md)

**Demonstration** — A chosen implementation survives restart and B waits for the right result.

**Start in** project_tasks.rs, task_runner.rs, task_manager.rs, rpc.rs and Task Focus.

## Component library

Use the existing board, Task Focus, graph and project settings. Each source file exports the component states shown in the studio. The preview links require the local studio server.

| Slice | Component | Placement and behaviour |
| --- | --- | --- |
| 1.1 | [Candidate control](http://127.0.0.1:5186/#10-candidate-control--01-ready.elyx) · [source](../../design/screens/10-candidate-control.elyx) | Task Focus outputs. Suppress duplicate writes while saving. Browsing candidate 1 leaves 2 selected. A stale request requires refresh and an unknown outcome requires reconciliation. |
| 1.1 | [Integration status](http://127.0.0.1:5186/#11-integration-status--01-pending.elyx) · [source](../../design/screens/11-integration-status.elyx) | Reuse in cards and detail. Selection of 83bd104 leaves main at e314021 and B queued across restart. Integrated is a reference state for verified evidence only. No integration action until 4.3. |
| 1.2 | [Dependency status](http://127.0.0.1:5186/#20-dependency-status--01-revision.elyx) · [source](../../design/screens/20-dependency-status.elyx) | Show the same reason on B and its graph edge. Distinguish a hold, delivery, target requirement and an explicit exception. |
| 1.2 | [Resolution](http://127.0.0.1:5186/#21-resolution--01-decision.elyx) · [source](../../design/screens/21-resolution.elyx) | Extend the conflict card for one affected dependency. Wait, redirect, proceed or cancel B. |
| 1.2 | [Prerequisite picker](http://127.0.0.1:5186/#22-prerequisite-picker--01-browse.elyx) · [source](../../design/screens/22-prerequisite-picker.elyx) | Redirect opens the picker. Reject cycles and unsuitable targets. Revalidate on submission. |
| 1.3 | [Task actions](http://127.0.0.1:5186/#30-task-actions--01-running.elyx) · [source](../../design/screens/30-task-actions.elyx) | Keep Mark complete immediately accessible on the card. Use the existing menu for Stop, Resume, Cancel and removal. Pending effects remain visible. |
| 1.3 | [Board retention](http://127.0.0.1:5186/#31-board-retention--01-manual.elyx) · [source](../../design/screens/31-board-retention.elyx) | Project settings. Manual removal by default. The example uses whole days for automatic removal. |
| 1.3 | [Removed tasks](http://127.0.0.1:5186/#32-removed-tasks--01-filter.elyx) · [source](../../design/screens/32-removed-tasks.elyx) | Board filter and history rows. Restore visibility without dispatch. |

## 1.1 Select a candidate without settling the task

**Requires** Existing attempt fixture.

Choose A’s second result. Show Selected and Waiting for integration beside its revision. B explains which target it needs.

**Implementation**

Start with a failing scheduler test. Add optional candidate object ID and task version to protocol and document. Pass both through tasks.select_attempt and check project, current version, attempt eligibility and immutable ID inside mutate_doc. Write selection and pending effect together. Publish a change without TaskSettled. Update task_focus_view and the task card. Keep the unused Inspector entry point from bypassing the engine guard.

**Recovery and exceptions**

A legacy attempt without a snapshot explains why selection is unavailable. Reject stale callers with refresh guidance. Hide integration until 4.3.

**Prove** — Select twice, restart and poll. HEAD stays put and B never starts. Reject failed, unknown and superseded attempts. Load a legacy completed task without dispatch.

## 1.2 Enforce dependencies in every runner

**Requires** 1.1 · ship with the selection guard.

A report can unblock a reader when delivered. A code consumer waits for the requested result on its target.

**Implementation**

Classify each edge as scheduling hold, delivered outcome or target revision. Evaluate before dispatch and again when claiming the attempt. Route legacy, matrix and auto_merge paths through the same eligibility check. Auto integration records intent until 4.3. Retain unsatisfied edges in cleanup_settled_edges.

**Recovery and exceptions**

Release pure holds on cancellation. Surface unresolved prerequisites with wait, redirect, proceed or cancel. Treat ambiguous old code dependencies as unresolved and explain why.

**Prove** — Exercise every runner topology with a synthetic receipt for the wrong target, then a valid receipt. Race two wakeups. Only one claims B. Cancel a manager prerequisite and verify the edge survives.

## 1.3 Close, stop and remove work deliberately

**Requires** 1.2.

Mark complete closes A immediately. A separate choice lets B proceed anyway. Stop pauses work. Cancel ends it. Remove from board hides history from the active list.

**Implementation**

Persist intent before interrupting the harness. Record actor, time, attempt generation and any explicit edge waiver. Reject late writes from obsolete generations. Preserve pending effects visibly. Support manual removal and optional timed removal after closure.

**Recovery and exceptions**

If an external effect already occurred, reconcile it without reopening the task. Restoring visibility never dispatches.

**Prove** — Race each action with late success and restart. Check closure alone leaves B waiting. Waive only B’s edge and confirm C still waits. Find removed work in history.


