# 01 · Local change from chat to integrated commit

[Delivery plan](machia-coordinated-development.md) · [Architecture](architecture.md) · [Decision register](decisions.md)

Start here. Use one local Git fixture with an existing app, a runnable check, a tracked file, an untracked user edit and two tasks A → B. No account, cloud, second machine or new harness required. One repository per implementation in this milestone. Leave projects without a repository usable.

## 1.1 Select a candidate without releasing B

Include the [stop and recovery rules](architecture.md#interruption-and-recovery) in transition tests. Persist pause intent before sending interrupts. Race Stop, Cancel, restart and late completion against the same attempt. Neither command may be undone by a stale worker or automatic revival.

**First PR.** In `crates/engine/src/project_tasks.rs::select_attempt` check project, task version, current attempt and eligibility. Selecting a valid immutable revision records the selection and pending integration. Emit a change, withhold TaskSettled. Change `apps/zgx/ui/ds/task_focus_view.luau` from “Select & merge” to “Select candidate”. Propagate through `account/tasks.luau`, filters, labels, notifications, RPC and document persistence. Disable the integration affordance until 1.4.

Add one guarded transition API across selection, cancellation, resolution and every legacy and matrix completion path. Replace direct auto-merge completions with requests. In `task_runner.rs` and `task_manager.rs::cleanup_settled_edges` retain unsatisfied edges. A completed label alone cannot release a code dependency.

**Proposed cut within 1.1.** Ship the guard and regression before adding any ability to advance a ref. Today `AttemptRun` has a branch and optional worktree path but no immutable candidate field. Persist an optional candidate tree or commit ID and a monotonically increasing task version. Start with a fixture that has an identified candidate. For an existing attempt lacking a stable revision, show “Capture candidate” or an explicit unavailable reason. Never infer a frozen result from a branch name. Full turn capture follows in 1.2.

The current `SelectTaskAttempt` payload has only `projectId`, `taskId` and `attemptId`. Extend the typed client, Luau caller and RPC decoder with expected version and candidate identity. Check them inside the document mutation. Return the refreshed task or an actionable stale-state response. Negotiate support before accepting writes. An older caller must refresh or upgrade before selecting a versioned task. Do not substitute the latest version on its behalf.

**Completion belongs to the user.** Offer one-click Mark complete on the card and the equivalent chat instruction. Default to immediate closure with no justification, extra confirmation, forced review or merge. Record actor and time automatically. Stop scheduling follow-ups and prevent late results from reopening it. Show pending external effects independently. A user can complete A and explicitly tell B to proceed anyway in one action. Record the changed dependency without inventing integration evidence.

For automatic completion, check the requested outcome. A report delivered, prototype demonstrated or requested PR opened can complete the task. A consumer requiring code on a particular target still needs that revision unless the user changes the requirement.

Distinguish a prerequisite from a scheduling hold. Current manager cleanup removes cancelled entries from `manager_deps`. On cancellation release pure holds, reassess remaining dependencies against current evidence and use verified replacements. Ask only about unresolved consequences. Offer wait, redirect, adapt, proceed or cancel affected work.

**Board retention.** Preserve historical records. Allow Remove from board now or automatically after a user-set interval following completion. Keep removed work searchable in history. Suppress automatic reopening, retry, dispatch and attachment of new requests after removal, including after sync or restart. Restoring visibility alone never starts work. A similar request starts fresh unless the user explicitly chooses to reuse the history.

**Additional tests** close A in one click with pending checks, confirm B can be released explicitly without a fake receipt, then remove A by hand and by timer. Replay stale events and submit a similar request. A stays dormant. Test cancelled explicit and manager-added prerequisites with and without a verified replacement.

**Prove** in a temporary repo that selecting A leaves HEAD unchanged and B queued across restart. Reject unknown, failed and stale candidates. Cancel during review and deliver a late success. Reload old completed records without rerunning them. Run the same case through auto-merge and every legacy topology.

## 1.2 Coordinate writers in the current checkout

From a board proposal, pin the actual checkout, base, actor, workflow and attempt. Ordinary tasks and delegated agents share the selected checkout by default. Never create a worktree just to increase parallelism. Expose workspace preferences in settings and natural language. Reserve separate workspaces for explicit isolation, private experiments, divergent prototypes and competing candidates. Reuse `repos.rs::create_worktree` for local Git isolation.

If requested isolation fails, stop before writing and offer “Use current checkout”, retry or cancel. Show the path, pending changes and active writers. No silent fallback or automatic transfer. If direct editing would invalidate a private or competing run, offer an explicit change of mode first. Required security restrictions still apply.

Separate checkout choice from provider permissions. Offer explicit unrestricted machine access where supported and permitted. Replace unconditional FullAccess with the resolved grant. Review-only sessions stay read-only. Show any unsupported restriction and avoid dispatch under false assurances.

Coordinate parallel writers through the engine contract in [Architecture](architecture.md). Scope checkpoints and candidates to attributable edits. Preserve the user's index and staged, unstaged and untracked work. A working directory diff alone cannot identify who wrote a change.

Keep one recoverable checkpoint per modifying turn. Save the original state of affected files and their final changes, including additions, deletions and renames. Link the result to the message. Keep private routing local. No per-save journal or full environment snapshot is required.

On interruption leave partial edits in place, mark verification incomplete and offer inspect, resume or restore. On restart reconcile surviving files against the last reliable baseline. If attribution is uncertain, show the difference before undoing anything. Record known external effects and warn when file restore cannot reverse them. Defer intermediate milestones, named pins and deeper environment recovery beyond this first slice.

**Prove** two agents edit separate files in one checkout without creating a worktree. A third targeting the same file waits. Exercise a shared lockfile and an unexpected scope expansion. Restore one agent's checkpoint without losing the other's edits. Force isolation failure and confirm no direct edit before consent. Verify explicit full access, read-only review and retry without duplicate execution. Reopen after restart and reconstruct a committed edit plus an added file.

## 1.3 Verify what the user will receive

**Plan acceptance on the proposal card.** Infer criteria and evidence, asking only about materially different interpretations. Show an editable human review checkpoint for most work, especially subjective changes. Default to approval before integration for subjective work. Let the user select “Review before integration” or “Integrate when verified and notify me” on the proposal or later in chat, subject to mandatory rules. Persist the choice against the task. Direct push determines delivery method, independently of approval timing.

When waiting for a person, show Needs review on Kanban and an actionable card in each authorised originating chat. Offer preview, evidence, approve and integrate, request changes or allow automatic integration for this task. Bind approval to the candidate. In nonblocking mode, show the result with review available without leaving an integrated task in a waiting column.

Compare failures to a baseline where available. Distinguish regressions, existing failures, infrastructure problems, unavailable checks and unknown cause. Resolve obstacles within authority and budget. Allow an explicit authorised waiver for a specific revision and check unless mandatory rules prevent it. Retain the failed result, actor and waiver separately. Never count a waiver as a pass.

**Prove** a dashboard waits before publication, then approval from chat updates the board and integrates once. Changing the checkpoint to automatic removes the optional wait. A stale approval after steering cannot publish. Exercise a waived pre-existing failure and a mandatory check that remains blocking.

Resolve project, slant and card overrides before execution. Show required checks, expected reviewer slots, evidence and retry limits on the proposal. In `ci_gate.rs`, distinguish passed, failed, optional skipped, unconfigured and unavailable. Blank required commands, timeouts, missing diffs or reviewers and invalid verdicts remain unresolved. In `task_review.rs`, compare the full immutable candidate with its base including new files and commits. Supply bounded diffs, requirements, test results and read-only snapshot access. Flag truncation and require inspection of relevant omitted files.

Separate category from severity. Record file, location, evidence, suggested fix, reviewer and disposition. Deduplicate with sources. A validated blocker defeats majority or any-approve. Escalate disputes. Count expected slots before dispatch. Correct in the original session when possible. Invalidate affected evidence after any edit, re-enter the earliest required check even on direct review loops and share one bounded correction budget across nested loops.

**Prove** two approvals cannot outvote a blocker. Exercise absent specialist, unreadable diff and empty gate. Make correction two satisfy review but break CI and verify neither matrix nor legacy passes. Inspect failures and retry from Luau.

## 1.4 Integrate into the actual local target

Default to coherent commits in the current checkout. Never automatically create a task branch or switch the user's branch. Expose Integration in project settings and chat with target (normally main), commit timing, push policy and direct or PR delivery. Preserve manual edits unless explicitly included. In local-only mode a verified commit on the target is integration. For synced work see [4.3](slice-04.md).

When the open branch differs from the target, keep editing there. Prepare only the intended changes against the target without switching the checkout or publishing unrelated branch history. If separation is ambiguous, ask. Respect ongoing merges and rebases, offer recovery for detached HEAD, support initial commits and resolve nested repositories and submodules independently. No Git setup is required for ordinary file work.

**Prove** start on a feature branch with an unrelated commit and staged changes. Deliver a separate typo fix to main without publishing the feature or changing the checked-out branch. If B edits A's unverified implementation, hold B until A is ready unless B can be independently extracted and verified.

In a shared checkout construct the candidate from its base and attributable changes only. Avoid staging the entire tree or committing someone else's index. Serialize ref and index operations. If authorship is unclear, preserve the edits and ask. Verify the candidate independently of other unfinished edits. Test that integrating A leaves B's uncommitted changes and the user's staged content intact.

Add a proposed integration service beside `task_runner.rs`. Commit the immutable candidate. Prepare against latest target in isolation. On movement revalidate the resulting tree. Use an expected-old-ref check, respect checked-out branches and refuse unsafe updates to dirty workspaces. Preserve both revisions on conflict and offer refresh, resolve or cancel. Record operation intent before mutation and a receipt after checking Git. Reconcile on restart before retry. Manual and automatic requests share this path.

**Prove** a double click and a crash after Git success produce one integration. Move the target between validation and write, create a conflict, resolve it and verify B actually reads A from its new base. Check unrelated edits survive, including when the user checkout cannot safely advance. Keep unmerged work until integration or explicit discard.

## 1.5 Start and steer work from any ordinary chat

Expose immediate Stop, Resume, Inspect, Cancel and separate Discard on the task card. Stop the implementation and delegated writers, preserve the checkout and show outstanding acknowledgements. Distinguish steering from stopping. Test a crash between Stop and acknowledgement, a late child success and explicit resume after a manual edit. Extend [restart fixtures](../../../crates/engine/tests/cloud_killed_turn.rs) and [session tests](../../../crates/engine/tests/e2e.rs). Verify an unexpected crash can resume once, but an unanswered question, exhausted budget or deliberate stop stays paused.

Extend `sessions.rs`, `crates/mcp/src/tools/tasks.rs`, `rpc.rs`, `ds/subtask_proposal.luau` and the task store. Use existing adapters and private chat persistence. Route by intent across new turns, resume, steering, delegation and scheduled work. Workers inherit assignments. A stable request key prevents recursive registration or duplicate submission. Before the first managed write show the shareable brief, stages, verification and checkpoints. Respect automatic queue settings. Plan mode drafts only. Explicit go-ahead starts eligible work once.

Render one live outcome card in its origin with stage, wait reason, agent, findings, checks, diff, result, cancel, retry, decision and steering. Use board commands and subscriptions. Ordinary progress needs no inference. Provide global, project and conversation orchestration switches independent of card visibility. Native mode records file checkpoints without forcing a task. Private work stays out of project intake.

**Prove** a question creates zero tasks, a typo plus steering creates one and a second thread resumes it. Retry a lost response without duplication. Exercise a second harness, manual approval, hidden cards, native and private modes. Inspect public payloads for transcript leakage.

## 1.6 Run a revision and act on selected feedback

Exercise the existing Stop action during a preview. Verify partial edits remain, the task does not automatically resume and the UI reflects actual preview availability. If the server exited with the runtime, allow the user to run it again.

Extend `screens/panel/previews.luau`, `screens/chat/comments.luau`, `screens/files/comments.luau` and `crates/preview`. List local runnable versions, open from the selected workspace, pin target and revision to captured evidence. Route a selected element or region and comment into the active implementation. Distinguish a question from an edit. Mark old evidence stale after steering. Offer subjective acceptance when planned.

**Prove** a user can launch a fixture app, select a button, request a correction, see a new screenshot, verify and integrate without opening the board. A late comment on the previous revision retains its anchor.

## 1.7 Return to a turn without losing the original

### Edit the context of the next turn

Extend the [composer usage indicator](../../../apps/zgx/ui/ds/context_usage.luau) with Manage context. Show Machia-supplied sources, their origin, inclusion reason and estimated size where available. Separate provider-reported usage from estimates. Let users pin, unpin, exclude, restore and attach messages, files and previous chats by UI or conversation. Reuse [chat mentions](../../../crates/proto/src/chat_mentions.rs) and [read_chat](../../../crates/mcp/src/tools.rs). Preserve the transcript. Persist choices per conversation and copy them into a branch independently.

Apply exclusions to future Machia-supplied context. Explain when a resumed provider already holds earlier content and offer a fresh session with filtered history. Keep required governance visible and enforced. When pins exceed the available budget, identify partial or omitted material and let the user refine the selection.

### Carry decisions across provider switches

Reuse [sessions.rs](../../../crates/engine/src/sessions.rs) provider watermarks, fork and recovery paths and native compaction. Keep a small conversation record of confirmed decisions, explicit corrections, open questions and outstanding commitments with source turn IDs and supersession links. Reserve room for relevant current decisions and pins before filling the remaining replay budget with recent history. Keep private records separate from shared project knowledge. Avoid repeating tool effects or duplicating already delivered context.

**Prove** exceed HISTORY_REPLAY_CHARS with a fixture where an early correction replaces an older instruction. Switch A → B → A, compact where supported and recover into a fresh session. Inspect outgoing prompts for the current decision and pinned source, with excluded material omitted from fresh replay. Test oversized pins, unavailable usage, restart and independent branch edits.

Link `chat_persistence.rs`, `transcript_history.rs`, `run_journal.rs` and adapter session references to the file checkpoints from 1.2. Editing or regenerating forks automatically. Let users choose current, historical, alternative or detached workspace. Default restore to attributable conversation edits with selected-file and full-workspace alternatives. Take a safety checkpoint, preserve subsequent unrelated work and show ambiguous overlap before applying. An integrated reversal is new work with history.

**Milestone demo** on a clean account-free install, complete 1.5 → 1.2 → 1.6 → 1.3 → 1.4. Branch from the earlier turn, compare, restore only the relevant edits and reopen the app. Verify both histories, resulting files, task, receipts and dependent state. Repeat interrupted mid-turn and with a provider switch. Record elapsed time, calls and failures against a single-agent baseline.
