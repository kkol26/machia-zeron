# Machia coordinated development plan

Updated 22 December 2026 · Proposed delivery roadmap · 9 initiatives and 41 vertical slices

**Local regression milestone.** Ask for a change in an ordinary local chat, steer it, run and annotate the result, verify it, integrate it into the actual Git target, then branch or restore an earlier turn after restarting Machia. No account, cloud deployment, second machine or new agent harness is required.

**Current priority · Multiplayer.** Start [two parallel M1 assignments](prompts.md) under the [native coordination contract](coordination.md). Build live editing awareness and symbol intelligence inside Machia.

## Multiplayer delivery order

These milestones order the multiplayer work across the existing slices. The detailed slice numbers remain stable. The [initiative and handover contract](initiatives.md) defines the shared state, authority and acceptance scenarios.

| Milestone | Demonstration | Existing slices |
| --- | --- | --- |
| M1 · See one board | Two test clients converge after restart, compaction and duplicate delivery. Imported rows trigger zero execution. Keep isolated until M2. | 4.1 |
| M2 · Control project access | Invite across organisations, revoke live access, deny outsiders and inspect exported bytes. | 4.1, 4.5 |
| M2.5 · See live edits | Two ordinary chats detect overlap without creating tasks. Isolated tracks avoid false warnings and stale activity expires. | 3, 4.1 |
| M3 · Persist initiatives | Reconstruct intent, decisions, task graph and last recoverable code from another chat after abrupt shutdown. | 3, 4.1 |
| M4 · Coordinate from any chat | Switch providers with a bounded briefing and permission-checked queries. Keep private history separate. | 1.5, 3 |
| M5 · Authorise execution | Two users race to claim one task. Only the authorised winner runs on their own account. | 2.2, 4.2, 5 |
| M6 · Transfer work | A teammate resumes a checkpoint on another machine and subscription. Fence a returning stale host. | 4.2, 5 |
| M7 · Check changing contracts | Detect a changed signature, warn affected callers and coordinate reservations while unrelated edits continue. | 3, 4 |
| M8 · Recover delivery | Reconcile a lost acknowledgement, one verified integration and one dependent start. Resume unattended work only under an active grant. | 1.4, 4.2, 5, 9 |

## Read the plan

- [Product specification](product.md) describes the experience, including work outside development.
- [Decision register](decisions.md) groups Q1–137 and records which earlier assumptions changed.
- [Architecture and migration](architecture.md) links the inspected code, data boundaries, authority, recovery and compatibility rules.
- The initiative plans below give each slice an entry point, deliverable and observable test. Their numbers describe proposed work, not completion status.

## Delivery sequence

| Initiative | Start when | Demonstration that closes the initiative |
| --- | --- | --- |
| [01 · Local change](slice-01.md) | Existing task pool | A real local app changes from chat, a dependent reads the integrated result, and a historical branch leaves the original intact. |
| [02 · Workflows and governance](slice-02.md) | The local verification and intake paths exist | Edit workflow and authority visually or conversationally, compare candidates and recover a partially executed automation. |
| [03 · Project intelligence](slice-03.md) | Task intake and enforceable grants exist | Two conversations combine compatible requests, expose a disagreement and continue unrelated work. |
| [04 · Multiplayer and resources](slice-04.md) | Start isolated reconnect now. Shared execution requires M5 authority checks. | Two accounts on separate machines reconcile work, maintain private context and integrate once under current authority. |
| [05 · Distributed execution](slice-05.md) | Shared dispatch is fenced | Quit a host, resume on another and stop activity with visible acknowledgements and cost. |
| [06 · Prototypes, review and release](slice-06.md) | Local preview exists, remote operation uses 4.2 and 5.3 | Compare an alternative, review remotely, incorporate part and authorise a deployment. |
| [07 · Assistant and personal work](slice-07.md) | Checkpoints, durable runs and decisions exist | Use Machia without a code project, teach a workflow, handle absence and undo a chain of changes. |
| [08 · Programmable workspace](slice-08.md) | Typed workflows, skills and permissions exist | Build, share and uninstall a project tool, then initialise another project from a template. |
| [09 · Organisation and recovery](slice-09.md) | Identity, history and library contracts exist | Export, recover and update a project without disclosing another team's data. Explain resource use and model selection. |

The order sets release priorities. Start common capabilities in the first slice that needs them. For example, capture revision evidence in 01, reuse it for comparative scoring in 02 and extend it to guest review in 06. Do not wait for the full workflow editor to ship local verification. Do not turn on remote execution just because two boards agree.

## Local regression checklist, in merge order

Use the following local slices as the regression checklist. Apply the [interruption and recovery contract](architecture.md#interruption-and-recovery) across the existing slices. Keep Zeron’s default Stop behaviour.

| Slice | What lands together | Release check |
| --- | --- | --- |
| 1.1 | Selection command, eligibility, lifecycle guards, persistence, inspector state and regression tests | No Git mutation, false completion or release of a code dependency after selection or restart |
| 1.2 | Current checkout, parallel write coordination and turn checkpoints | Disjoint edits run together. Overlap waits. Failed isolation asks before switching to direct edits |
| 1.3 | Workflow evidence, review findings and correction loops | A correction that breaks tests cannot reuse old approval |
| 1.4 | Local target integration and crash recovery | Git and the dependent workspace independently confirm the accepted revision |
| 1.5 | Ordinary intake, proposals, native and private modes, Stop and Resume | Register once, pause the right writers and require explicit resume after Stop |
| 1.6 | Run, comments and evidence | Steer a previewed revision, verify the result and exercise native Stop |
| 1.7 | Conversation branches, selective restore, context editor and decision preservation | Restore an earlier version safely. Switch providers in a long thread and recover pins and current decisions |

### First regression to write

Create A and B in a temporary repository. Give A a successful candidate whose file contents differ from the target. Queue B with a code prerequisite on A. Subscribe to task events, select A through the normal RPC, reopen the document and tick the runner. Assert the selected attempt persists, the target is unchanged, no success settlement fires and B has no attempt. Repeat with an explicit dependency and a manager-added prerequisite. After 1.4, integrate A, then assert B reads the actual accepted file contents.

Trace the desktop action from [inspector](../../../apps/zgx/ui/ds/task_focus_view.luau) through [Luau store](../../../apps/zgx/ui/account/tasks.luau), [desktop host](../../../apps/zgx/src/tasks.rs), [RPC](../../../crates/engine/src/rpc.rs) and [task host](../../../crates/engine/src/project_tasks.rs). Keep the [typed client](../../../crates/client/src/project_tasks.rs) and [method contract](../../../crates/rpc/src/lib.rs) aligned. Audit [runner](../../../crates/engine/src/task_runner.rs) and [manager](../../../crates/engine/src/task_manager.rs) independently of the button. See [01](slice-01.md) for failure cases.

## How to ship each slice

1. Reproduce the current failure or missing journey with a fixture. Record the pre-change state, owner and meaningful evidence.
2. Change the smallest complete path across storage, commands, execution and visible controls. Support existing data, event consumers and clients. Expose a reason and recovery action for blocked work.
3. Test the positive path plus interruption, stale state, access denial and recovery where applicable. Verify real artifacts or external state independently of UI labels. Include permission and privacy fixtures before introducing new data sharing.
4. Show the result in the originating surface. Record test commands, failures and unavailable evidence. Update the slice status only after the demonstration passes. Keep a safe disable or rollback path.

### Verification entry points

Run relevant tests for each implementation PR. These are planned checks, not a report that the current tree passes.

- From the repository root run `cargo test -p zeron-proto -p zeron-doc -p zeron-engine -p zeron-sync`. Use focused test filters while iterating. Include real temporary repositories and deterministic harness fixtures.
- Use [the desktop CI wrapper](../../../scripts/ci/test-zgx.sh) in its supported shell with `rust`, `tests` and `ui` modes. Follow [zgx CI](../../../.github/workflows/zgx-tests.yml) for the Luau CLI. Cover [chat tasks](../../../apps/zgx/ui/tests/chat_tasks.test.luau), [workspace tasks](../../../apps/zgx/ui/tests/tasks_workspace.test.luau) and [comments](../../../apps/zgx/ui/tests/chat_comments.test.luau). Report pre-existing exclusions separately.
- In [edge](../../../edge/package.json), run `npm run test:unit` and `npm run test:workerd` for changes to project routes, grants, reconnects and preview access. Exercise real desktop and mobile clients separately.
- Before rollout, run a real-provider smoke test and a two-machine pilot. Record the exact provider, OS and client capabilities tested.

## Multiplayer pilot and rollback

Use one opt-in project. Two developers request an API change, dependent client work, an unrelated fix and an overlapping prototype. Add a compatible request and a conflicting requirement. Force reviewer rejection, concurrent claims, a lost acknowledgement, disconnection, a moving Git target and recovery after integration. Have a third, unauthorised account attempt access. Verify project visibility and receipt identity on both clients and compare the actual dependent checkout with Git.

**Exit criteria.** No unregistered managed write, stale approval, duplicate accepted integration, private transcript disclosure or blocked queue after recovery. Native and private opt-outs remain functional. Independent work continues. Users can explain delays and resolve them from their original surface. Compare elapsed time, calls, tokens, available cost, false blocks, missed overlaps, retries, human interventions and abandoned work with a single-agent baseline. Log unknown measurements explicitly.

Before expanding rollout, document project setup, workflow migration, provider limitations, shared permissions and recovery. If an invariant fails, stop new dispatch, fence running operations, preserve worktrees and history, reconcile external receipts and resume only with compatible readers and writers.

## Areas still to explore

The [open questions and research plan](open.md) identifies the evidence needed and which slice first depends on it. Resolve legacy compatibility, harness write boundaries and safe Git updates first. Later decisions include offline authority, storage guarantees, provider delegation, guest privacy, mobile parity, distribution and commercial terms. No example cost, timeout or capacity is a fixed product requirement.
