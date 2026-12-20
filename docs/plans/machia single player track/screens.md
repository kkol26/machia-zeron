# Single-player screens and interactions

[Roadmap](README.md) · Proposed design for all 24 slices

Keep everyday work in chat. Use the existing Tasks board, graph and focused split for coordination. Open two new full-size views within the project when the user needs space for code or a running result. Keep the outer navigation unchanged.

## Walkthrough — build a revision badge for Machia

Ask for a plan in an ordinary project thread. Edit two tasks on the proposal. Start the plan and follow A from chat. Select its result and check why B is waiting. Review A against main and integrate it. B starts from the updated code. Launch B’s development build, annotate the badge and compare the correction. Approve the corrected result and retain the decision in the project.

## M1 · Existing Tasks board, graph and detail

[1.1–1.3](slice-01.md) · [Board](../../../apps/zgx/ui/screens/shell/tasks.luau) · [Focus](../../../apps/zgx/ui/ds/task_focus_view.luau) · [Dependency graph](../../../apps/zgx/ui/ds/task_graph.luau)

    Tasks / A · Expose revision                        Needs You
    Candidate 2   83bd104   Selected                   main · Pending integration
    Blocks B · Show revision badge                     [Open B]
    [View diff]  [Mark complete]                       More ▾

Keep the five columns. Use Needs You for a user decision and In progress for automated work. Put the waiting reason on B and the matching graph edge. Follow the edge to A. Use Select candidate in Task Focus and explain uncaptured results. Add Review changes in M2.

Mark complete closes A immediately. A can show “Done · main unchanged” while B offers Proceed anyway for that specific prerequisite. Place Stop, Resume, Cancel and Remove from board in the action menu when applicable.

**Screen test** — select in Task Focus, return to the board and restart. The card, Task Focus and graph agree on B’s waiting reason. No success message implies a merge.

## M2 · Inline proposal and workspace details

[2.1–2.3](slice-02.md) · [3.1–3.3](slice-03.md) · [Proposal](../../../apps/zgx/ui/ds/subtask_proposal.luau)

    Draft plan · 2 tasks                               [Edit]
    A   Expose revision          main                  Ready
    B   Show badge               Requires A            Waiting for A
    Checks   Engine tests + launch fixture             [Edit checks]
    Review   Before integration                        [Start plan]

Expand a row to edit scope, prerequisites and checks or start just that task. Highlight cycles on affected rows. After dispatch collapse to “1 running · 1 waiting” with Open tasks. A correction shows Queued until acknowledged. A simple question stays ordinary chat.

Expand Workspace on a task to see checkout, base, writers and excluded edits. On overlap show the owner and Open blocking task. M4 adds Run in isolation and candidate comparison here. If isolation fails show retry, cancel and permitted checkout choices.

**Screen test** — start A only, lose the reply and reopen from another thread. There is one A and B remains a draft.

## M2 · Review changes · new full-size view

[4.1–4.3](slice-04.md) · Open from chat or task detail when a candidate is available.

    A / Candidate 2 → main @ e314021                   [Run checks]
    Changed files      │ Proposed target diff        │ Checks and review
    project_tasks.rs   │ − previous lines            │ Engine tests   Passed
    rpc.rs             │ + proposed lines            │ Review         Required
    1 excluded edit    │                             │ B waits for main
                       │                             │ [Approve] [Integrate]

Show the proposed result against the actual destination. Keep excluded edits separately inspectable. Check rows open logs. Offer Resolve conflict for overlaps and Refresh comparison when the target moves. Explain unavailable actions. In automatic mode show remaining requirements. Integrate appears only with 4.3.

After success show the commit and affected tasks. If checkout refresh failed show “Updated main · B waiting for checkout” with recovery details.

**Screen test** — move main after approval. The old comparison remains identifiable and stale approval cannot advance the target.

## M3 · Run and compare · new full-size view

[5.1–5.3](slice-05.md) · Open Run revision from chat, task detail or Review changes.

    B / Development build · 915cd32       Ready        [Stop build]
    Live | Capture | Compare                           Feedback
    ┌──────────────────────────────────────┐           Badge · 915cd32
    │ Task inspector                 [1]   │           Shorten the hash…
    └──────────────────────────────────────┘           [Send to B]
    [Capture region]  [Build log]                      [Review changes]

Launch native Machia in a separate development window with a visible revision. Live brings it forward. Annotate a capture in the controlling app. Keep chat usable during compilation. Stop build affects only the owned process. Closing the view leaves the run reachable from its task.

Compare pairs old and corrected captures with revision labels and linked feedback. On failure label the last good capture and expose the new build log. Offer recapture if the view cannot be reproduced.

**Screen test** — send feedback on an old capture during a rebuild. Verify the original anchor survives. Stop the preview and continue typing in the controller.

## Contextual additions

| Milestone and entry | Interaction | Screen test |
| --- | --- | --- |
| M2 · [7.1](slice-07.md) · resumed task | Recovery notice shows last confirmed action and Inspect or safe retry. | Restart during a write. Show uncertainty without replaying it. |
| M3 · [6.1–6.2](slice-06.md) · message menu and proposal | Save decision opens a scoped editor. Context shows sources, pins and exclusions before dispatch. | Replace a decision and inspect what a fresh worker receives. |
| M4 · [6.3](slice-06.md) · Project Overview | Changes since last visit, blockers and decisions link to evidence. | External edits mark only related checks stale. |
| M4 · [7.2–7.3](slice-07.md) · turn menu | Branch from here opens an independent thread. Restore selected edits opens Review changes with a hunk picker. | Uncaptured turns offer history only. Restore one edit without losing later work. |
| M4 · [8.1–8.3](slice-08.md) · run result and [matrix](../../../apps/zgx/ui/screens/shell/sdlc_matrix.luau) | Save workflow, inspect steps and permissions, Run once or Resume. | Interrupt a run and see which steps repeat and why. |

## Navigation and design review

Back restores the originating turn or card, scroll position, keyboard focus and unsent text. On narrow screens use labelled tabs for adjacent panes, keeping revision and primary action visible. Pair status colours with text. Announce asynchronous changes without stealing focus.

Prototype the same example across four frames first. Show the draft plan, B waiting beside A’s selection, the target diff and the annotated build. Then test a moved target and a failed build. In every frame the user should be able to identify the current revision where applicable, what is waiting and what they can do next.

