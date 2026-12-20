# 03 · Protect the working checkout

[Screen designs and walkthrough](screens.md)

[Single-player roadmap](README.md) · [Related multiplayer contracts](../machia%20multiplayer%20track/slice-01.md) · [Code map](../machia%20multiplayer%20track/architecture.md)

**Demonstration** — Two agents and the developer can work in one repository without silently incorporating each other’s edits.

**Start in** repos.rs, fs_watch.rs, diff_sync.rs, task_runner.rs and harness adapters.

## 3.1 Register writers before the first edit

**Requires** 1.2.

Display checkout, base, dirty paths and active writers on the task. Read-only work can proceed while a writer runs.

**Implementation**

Resolve the repository and canonical checkout before granting write access. Record base HEAD, index, working files and relevant untracked state. Use one writer when scope is unknown. Allow disjoint writers only where scope can be enforced. Apply this to direct chat and delegates.

**Recovery and exceptions**

Queue overlaps with an owner link. Reconcile orphaned claims with actual process state on restart. Never assume a timeout stopped a writer.

**Prove** — Race writers on the same Windows path with different casing. Verify one waits, a reader proceeds and unrelated staged content stays staged.

## 3.2 Capture an attributable candidate

**Requires** 3.1.

Inspect just A’s change and see excluded edits before selection. Capture a finished legacy attempt only when its baseline is recoverable.

**Implementation**

Compare before and after bytes, file modes, deletions and new paths. Build a retained Git tree or commit using a private index. Link base, attempt and turn to the result. Watcher events trigger reinspection. Preserve original staging.

**Recovery and exceptions**

For mixed ownership, show the conflicting hunks and offer separation or recapture. Exclude secrets and generated outputs from automatic capture. Mark incomplete snapshots explicitly.

**Prove** — Change a tracked file externally during A, add an untracked note and rename a file. Verify the candidate contains only attributed edits and remains readable after branch movement.

## 3.3 Isolate competing implementations on request

**Requires** 3.2.

Choose an isolated experiment or two competing candidates. Show their locations and compare their diffs against the same starting point.

**Implementation**

Use create_worktree for requested isolation. Pin base and record ownership before launch. Keep permissions independent from checkout choice. Retain unmerged work until integrated or explicitly discarded.

**Recovery and exceptions**

On creation failure offer retry, cancel or explicit use of the current checkout where compatible. Never fall back silently. Block cleanup of dirty or active workspaces.

**Prove** — Force creation failure and assert zero writes to the original. Restart with two candidates, select one and confirm the other remains recoverable.

