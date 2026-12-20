# 04 · Verify and integrate the actual result

[Screen designs and walkthrough](screens.md)

[Single-player roadmap](README.md) · [Related multiplayer contracts](../machia%20multiplayer%20track/slice-01.md) · [Code map](../machia%20multiplayer%20track/architecture.md)

**Demonstration** — B reads A from the intended target after a crash, with unrelated local changes intact.

**Start in** ci_gate.rs, task_review.rs, task_runner.rs, repos.rs and the task proposal and inspector.

## 4.1 Prepare the target result

**Requires** 3.2, 1.2.

See source, destination, proposed diff, acceptance criteria and review mode before accepting a change.

**Implementation**

Resolve the target ref to its current tip. Apply the attributed delta to that tip in a disposable workspace. Pin the resulting tree, candidate, target tip and criteria version. Show the exact proposed diff. Offer review before integration by default for subjective work.

**Recovery and exceptions**

Conflicts open a resolution path. If B assumes unintegrated edits from A, hold B or independently extract and verify its change.

**Prove** — Start on a feature branch with an unrelated commit. Prepare a typo fix for main. Confirm the preview excludes the feature and the live index is untouched.

## 4.2 Bind checks and approval to the result

**Requires** 4.1.

See each required check, reviewer and failure log. Approve from chat or choose automatic integration when verified where permitted.

**Implementation**

Run commands against the prepared tree. Validate nonblank required checks and expected reviewer slots before aggregate_council. Store command, environment identity, result, logs and approval against the prepared inputs. Distinguish no checks requested from passed.

**Recovery and exceptions**

A changed tree, target, policy or criterion invalidates affected evidence. A missing reviewer remains visible. Offer retry for failed checks and preserve earlier results.

**Prove** — Exercise empty commands, missing reviewers, timeout and stale approval. Change one file after approval. Verify no old approval authorises the new result.

## 4.3 Advance the target and release B once

**Requires** 4.2, 1.3.

Integrate, inspect the resulting commit and follow B to its actual starting revision.

**Implementation**

Persist operation ID, expected tip and intended commit before a conditional Git update. Respect checked-out branch safety. Record the observed outcome durably, then wake dependents. Check B’s materialised base contains A before handing control to its worker.

**Recovery and exceptions**

On restart inspect ref history and intended commit before retrying. Reprepare on drift. If checkout refresh is unsafe, expose the mismatch and hold affected writers. Never reset user changes.

**Prove** — Double-click, crash after ref update and replay completion. Assert one commit and one B attempt reading A’s field. Repeat with a moved ref, conflict and dirty checked-out target.

