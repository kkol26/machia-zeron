# Single-player test notes

**Recorded · 22 December 2026.** Base `3986c5c` plus local working-tree changes on Windows. [Roadmap](../machia%20multiplayer%20track/machia-coordinated-development.md) · [Acceptance criteria](README.md#optional-manual-check)

## Automated evidence

Run from the repository root.

```powershell
cargo test --locked -p zeron-engine --lib -- task ci_gate project_orchestrator sessions::tests worktree
Push-Location apps/zgx
try { zgx test ui task } finally { Pop-Location }
```

- **80 engine tests passed.** The extended `claim_race_allows_only_one_and_late_write_is_rejected` fixture creates separate proposals from two simulated chat IDs. B depends on A by task ID. After dropping and reopening the host and runner, A's version and full selected revision survive serialisation and B stays blocked. Git verification and integration advance main. Dropping the receipt and reconciling twice permits one claim for B. The reversal blocks the dependency again. A separate Git fixture checks staged, unstaged and untracked work.
- **22 desktop task fixtures passed.** Project summary now exposes the selected revision. A same-prefix receipt for a different revision and an exact receipt for the wrong target both keep B waiting. An exact receipt on main shows Ready. The coordinator model test mounts the settings panel directly and verifies model changes. It does not test navigation through the removed rail.
- These fixtures use a mock harness, temporary Git commits and a simulated desktop host. One claim is weaker evidence than observing a real worker start. The preview subprocess test does not run a second Machia GUI.
- Both development builds succeeded with warnings. Run `cargo build --locked -p zeron --bin zeron-engine` at the root and `cargo build --locked --bin zeron-zgx` under `apps/zgx`. These builds used the working tree. Launching a revision-specific preview is still pending.

## Live evidence · Windows, 22 December 2026

Both runs use Codex GPT-6.2-Sol in standalone Machia chats over the local engine. Chat A proposes revision evidence for ListProjectTasks. Chat B discovers the existing task through the project tools and proposes a dependent summary change. Each has its own proposal, worker and checkout. The manual run uses operator review. The automatic run adds a separate Codex reviewer stage and retains explicit Git approval.

### Manual review

- Isolated baseline `78bd1e564440c086a78ad75c5762f1737695d962`. The personal worktree has index tree `c9a0990f48077241aaaa53f48655a051187cbd08`, different staged and working bytes for the same file and an untracked note. The delivery checkout is on main.
- Chat `m0-engine` created `task-8b732f0d-40c7-4230-bd4e-e47fb8c4e056`. Attempt `att-122e3272-8fc3-4355-bc3f-e7a571f59054` changed only rpc.rs. The worker passed the focused response test, diff check and library check. The broader tests check failed because this fixture omitted edge/src/models/staging-v1.json and adapter_chaos_live uses Unix process groups. The delivery command list was empty.
- Selection persisted at version 4 across a desktop and engine restart. The desktop remained resident after CloseMainWindow and was force-stopped after matching its executable, PID and creation time. StopEngine returned success. Both chats reopened with matching original turn hashes. The board showed “Waiting for Expose revision…” and zero B attempts. Verification advanced A to version 5 without starting B.
- Approval recorded one verified receipt on main at `34fb4d8aa44c99299782dcbb950bad6a6b62c299`. The integration state was integrated while the task status remained needsHumanReview. Chat `m0-board` created `task-d4f3fe90-c7f6-4e6b-ac2f-a39fe4364341`. Its first attempt `att-d33c8691-d906-49fc-82b0-52c7db197d7a` started on that exact commit. The worker HEAD, recorded base and main matched and the worker source contained selected_revision_evidence.

### Stopping point

Manual B selected `6adb6ef5e9929d79c587fd0c0b0b4f161cca7fde`. The unchanged summary fixture failed at tasks_workspace.test.luau line 734 because the new text replaced existing details. Preserve the summary and add a separate evidence line in the correction.

Automatic review approved A in the separate profile. After engine restart, B still had zero attempts. One verified receipt advanced main to `48413bda37d0242372a956108f4a789ec15fb208`. B started once on that exact HEAD. Its provider hit a usage limit. The explicit retry was interrupted to limit usage. Both engines reported zero working sessions before shutdown.

Optional follow-up — finish automatic B, launch the isolated candidate previews, submit revision-linked corrections, verify the corrected builds and repeat the history and edit comparisons.

## Live procedure

Use a disposable development checkout with a separate profile. Preserve the controlling desktop, private staging data and existing edits. Record the starting HEAD and index, staged and unstaged file contents and an untracked note. Use a clean target separate from that dirty checkout.

1. In chat A request a revision detail for the selected result. Use the existing full revision and task version. Ask for the target and verified receipt status through the engine. In chat B request that detail in the board, depending on A's task ID. Keep the prompts, task IDs, provider, target and attempt IDs in the local run record.
2. Select A and restart before integration. Reopen both chats. Record B's visible wait reason and zero worker starts. Verify and approve A. Confirm one receipt and one B start. Read the delivered revision from B's actual checkout and compare against the target.
3. Build B's candidate in a separate preview. Keep the controlling session responsive. Request a revision-linked correction, verify the new revision and reopen the original turn. Compare history, index, unrelated files and note with the baseline. Repeat with manual and automatic review.
4. Record observed IDs, results and gaps here without private transcripts. Flag copied context, manual state repair, duplicated work, lost edits or switching the controller to an unverified build.
