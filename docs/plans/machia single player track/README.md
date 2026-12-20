# Build multiplayer Machia from local Machia

[Screen designs and walkthrough](screens.md) · [Implementation and validation](implementation.md)

Proposed priorities for one developer, one machine, one repository and several conversations or agents. The [coordinated plan](../machia%20multiplayer%20track/machia-coordinated-development.md) owns the detailed contracts. This track picks the parts we need to use Machia for its own development.

## Delivery map

Eight proposed initiatives, each split into three independently testable behaviours. Numbers group related work. Follow the milestones below for implementation order.

| Initiative | Demonstration |
| --- | --- |
| [01 · Trust the task board](slice-01.md) | A chosen implementation survives restart and B waits for the right result. |
| [02 · Plan and steer from chat](slice-02.md) | Two ordinary conversations can plan, start and redirect one implementation without duplicate work. |
| [03 · Protect the working checkout](slice-03.md) | Two agents and the developer can work in one repository without silently incorporating each other’s edits. |
| [04 · Verify and integrate the actual result](slice-04.md) | B reads A from the intended target after a crash, with unrelated local changes intact. |
| [05 · Review Machia inside Machia](slice-05.md) | Correct a running development build while the controlling session stays available. |
| [06 · Carry project decisions between chats](slice-06.md) | A fresh worker can explain a decision, locate its evidence and recognise when it is obsolete. |
| [07 · Recover and branch local work](slice-07.md) | An earlier turn can run independently and selected edits can return without losing newer work. |
| [08 · Reuse the local development workflow](slice-08.md) | A second Machia change can repeat a proven build, review and verification sequence after interruption. |

### Milestones

1. **Trust the queue** — 1.1 → 1.2 → 1.3. Land the selection and scheduler guards together. Use synthetic evidence for the positive case until Git delivery exists.
2. **Build a change from chat** — 2.1 and 3.1 can start together. Then 2.2 → 2.3 and 3.2 → 4.1 → 4.2 → 4.3. Add 7.1 alongside integration. Run A → B in a fixture repository before using Machia’s own checkout.
3. **Review Machia inside Machia** — 5.1 → 5.2 → 5.3. Start 6.1 → 6.2 alongside this work. Run the graduation test below. This is the earliest point to begin the multiplayer assignment.
4. **Repeat and recover** — 3.3 → 7.2 → 7.3 for experiments, 6.3 for project status and 8.1 → 8.2 → 8.3 for repeated builds. Exercise all three paths on the next multiplayer change.

### Shared test setup

Use a temporary Git repository with main and a feature branch, a runnable fixture, a staged user edit, an unstaged edit and an untracked note. Give A a unique field to add and B a check that reads it from disk. Log the actual checkout, starting commit and number of worker calls. Compare the index, file bytes and refs before and after each test. Repeat with automatic and manual review. Keep non-repository chats usable throughout.

For each slice, exercise the user action in the desktop UI, assert the durable engine outcome and reopen the project. Include the failure case in the slice. Record the fixture revision, commands, observed outcome and remaining gaps in the implementation PR. Treat these plans as proposed until those results exist.

## First PR — keep dependent work waiting

Start with [1.1](../machia%20multiplayer%20track/slice-01.md). Write the failing A → B test first. A adds a field to a local fixture. B needs to read it from the target. Select A, restart, then let the scheduler run. B must still be waiting, with a visible reason.

- Replace the completion and TaskSettled in project_tasks.rs select_attempt with a version-checked selection of an immutable candidate. Carry the expected version and revision through the client and RPC. Reject stale choices and explain missing revisions.
- Label the action “Select candidate”. Show pending integration. Preserve the dependency through cleanup and automatic completion paths. Keep integration unavailable until the target update exists.
- Keep Mark complete immediate. Closing A must leave B waiting unless the user explicitly waives the dependency. Test both paths and late worker replies.

This PR prevents a wrong start. The first useful milestone needs the positive path below too.

## First usable milestone — build one change across two chats

1. **Plan and steer** (small parts of 1.5 and 3.1). Turn a conversation into editable draft tasks with dependencies and a link back to the decision. Start A explicitly. Show what is running, what is waiting and why. Let the user redirect or stop it. Reuse the project task view.
2. **Protect the checkout** (1.2). Identify the base, writer and exact result. Allow concurrent reading. Queue overlapping writes or isolate them. Detect external edits and leave unrelated work untouched.
3. **Check and integrate** (1.3–1.4). Show the diff and check results against the proposed target result. If the target moves, recompute and recheck. Record the actual target update before releasing B. Recover a crash between Git success and recording success without applying twice.
4. **Review Machia from Machia** (1.6–1.7, narrow parts of 2.1 and 3.2). Run a separate development build of the candidate while the controlling app stays usable. Attach feedback to that revision. Save the repeatable build and check commands. Reopen the decision, diff, checks and next action after restart. Branch from an earlier turn without overwriting the original.

## Graduation test

Use the local portion of [4.1](../machia%20multiplayer%20track/slice-04.md) as the first real assignment. In one chat, ask A to expose task revision information through the engine. In another, queue B to display it in the task view. Keep an unrelated edit open. Select A, restart, verify B is waiting, then integrate A. B must start once against the updated target. Launch B’s build, request a correction and verify the corrected revision. Return to the original turn and confirm its history and the unrelated edit survived.

Move into actual reconnect work when this succeeds without copying context between chats, manually repairing task state or switching the controlling app to an unverified build.

## What crosses the boundary

| Bring into local work | Leave for multiplayer |
| --- | --- |
| Stable task, attempt and revision IDs, stale-write checks, duplicate-safe retries | Network replication, participant identity and shared admission |
| Local writer coordination, external edit detection and explicit Git target | Cross-device file reconciliation and multiple repositories |
| A concise record of decisions, checks and outcomes linked to source turns | Transcript sharing, invitations and organisation permissions |
| Restart recovery and repeatable local checks | Remote execution, always-on workers, workflow designer and browser review |

Keep draft planning lightweight. Expand automation when repeated local work shows which steps are worth saving.

