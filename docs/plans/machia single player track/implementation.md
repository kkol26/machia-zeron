# Single-player implementation and validation

[Roadmap](README.md)

This checkout contains a partial implementation. The graduation exercise with two real conversations, an isolated second desktop and a corrected build remains open.

## Try the local path

1. In a project chat, explicitly request a draft task plan. Expand a card and use **Edit scope and checks**. Declare the files or directories that belong in the candidate. Use task IDs for dependencies. The first task can run while the others remain proposed.
2. In Task Focus, inspect the checkout, diff, check output and captured commit. **Select candidate** records a choice. A dependent task still needs a receipt for the selected revision on its target.
3. If the target moved, use **Project context → Prepare on target**. Leave the path field blank to replay the full delta, or list changed files. Review and select the new candidate separately. A task with model review evidence needs another reviewer pass.
4. **Verify candidate** runs the displayed shell commands locally in a temporary clone. Only approve trusted commands. **Approve and integrate** fast-forwards the clean current checkout or conditionally updates an idle target from the verified parent. Dirty checkouts and targets active in another worktree require attention before retrying. Opening the board can recover a missing receipt after Git has already succeeded.
5. **Project context** lists decisions for the task, lets you pin a decision first or exclude it from this task’s future assignments, preserves replacement history, and exposes the local preview controls for a selected revision. **Preview assignment decisions** shows the next worker’s decision text, omitted count and byte budget. **Refresh preview** reads the current run. **List local previews** exposes older revisions and their stop controls. **Request correction** records the run and revision and pauses the task. Resume to start a new attempt. **Branch** uses the retained candidate and the worker chat history through the last completed response at capture.
6. The board's **Project summary** lists task states, unmet dependencies, receipts and matching changes from the file watcher. **Save workflow** is available for a verified pipeline with check results. It saves a named preset in project settings without enabling a schedule.

## Coverage and limits

| Slice | Current behaviour | Remaining acceptance work |
| --- | --- | --- |
| 1 | Selection requires a version and revision. Worker writes check generation and active status. Populated cards render their action menus. | Exercise all runner topologies with real harness cancellation. The stop acknowledgement records the interrupt request and does not prove OS process exit. |
| 2 | Ordinary project prompts can request draft-only proposals. Repeated identical submissions with the same source turn resolve to existing nodes. Versioned edits and approvals validate dependencies. Paused tasks accept revised instructions. Imported project checks require review even when automatic queueing is enabled. | Drafts use the existing Proposed state. A missing source turn limits submission deduplication. Live cross-chat steering and delivery acknowledgement still need end-to-end coverage. |
| 3 | Git workers get detached worktrees from a pinned base by default. Named branches are opt-in. Direct writes to a busy checkout are refused with the owner identified. Private indexes retain scoped candidates under `refs/machia/candidates/`. | The writer registry is in memory and does not queue conflicting sessions or identify orphan processes after restart. Path filters cannot attribute edits by another writer within a declared file. There is no general secret scanner or automatic reconstruction of a legacy baseline. |
| 4 | Disposable verification, conditional ref updates, receipt reconciliation and worker ancestry checks run against Git. | Targets active in a different checkout require a separate safe update. Automatic integration remains an intent. A changed result with reviewer evidence needs a fresh review. |
| 5 | The preview controller builds both binaries in temporary output directories, starts owned children with separate home, profile and ports, and accepts revision-linked text feedback. | The control or view is entered manually. Live Machia window testing, region capture, historical annotations and visual comparison remain open. Preview ownership is in memory. |
| 6 | Decisions are local to the profile. Matching uses exact shared paths or whole-project scope. Replacements preserve prior text. Current decisions have an 8 KiB assignment budget. | Provider-specific budgets, turn-level navigation and historical comparisons across reviews remain open. |
| 7 | Interrupted local attempts are paused on document open. Candidate forks use a separate worktree. Three-way preparation can select whole files. A separate local RPC option prepares a whole-task reversal for review. | Process reattachment and arbitrary turn snapshots remain open. Reverting a model-reviewed change requires a fresh reviewer workflow. Git conflicts leave both checkouts untouched. |
| 8 | Portable command presets, explicit local verification and an input-keyed verification journal are available. Only successful checks with no observed checkout changes can be reused. | This journal covers candidate checks. General build artifact validation, complete workflow resumption and per-step policy controls remain open. |

## Execution defaults and deferred design

The task runner resolves `createTaskBranches` from the project override, then the global task settings, then false. The scope is task workers. An ordinary new task targets the branch observed at creation when a repository path is available. With no branch information the legacy target is main. Worker checkouts stay isolated either way. Each retained commit has a private ref so it remains available after a detached worker exits. A local approval still controls delivery.

A workflow track can expand into multiple independent model attempts. Each carries the original `workflowTrackId` and its own execution slot in `pairIndex`. A council stays together. For example, two competing models on track 7 plus one council on track 9 produce three worker slots with track IDs 7, 7 and 9. The board comparison and chat-side task pane are deferred for design. Settings screens are also deferred.

The worker journal supplies `usage.inputTokens`, `usage.outputTokens` and `usage.cachedInputTokens`. Input includes cache hits. Sum input and output once. Missing provider usage stays absent. If any report omits cache counts, the attempt's cache total is unknown. Accounting covers reported worker events, including retries. Separate reviewer and planner prompts, provider billing and API prices are outside this total.

A local `DeliverTaskAttempt` request with `prepareRevert: true`, `integrate: false`, empty commands, the original task ID, project ID, target, selected revision and expected version prepares a new inverse candidate. No file selection is accepted on this path. The original receipt remains available. Select, verify and approve the inverse separately. A repeated preparation resolves to the same reversal task. A verified reversal blocks pending dependencies on the original revision. Existing running workers are not automatically cancelled.

## Reproducible checks

The fixture creates temporary repositories with an initial commit on main and a feature branch or separate linked worktree. Commit IDs vary by run. Tests read the resulting ref and compare file contents, including staged bytes, unstaged edits and an untracked note. A simulated interruption drops the receipt after Git advances. Reconciliation runs twice before a single dependent claim. The same fixture then requests the reversal twice, verifies that both requests resolve to the same task, rejects approval without checks and applies the verified inverse. The dependent becomes blocked and the original feature checkout keeps its local edits.

The preview test uses real subprocesses of the Rust test binary, each with a temporary profile, engine lock and loopback TCP listener. It rejects a collision, terminates the first child and probes the second again while the controller lock remains held. This checks process ownership independently of GUI rendering. Preview builds and verification commands run with the local account’s privileges. Separate profiles do not sandbox untrusted code.

From the repository root, run the engine and compatibility tests.

```powershell
cargo test --locked -p zeron-engine --lib -- task ci_gate project_orchestrator sessions::tests worktree
cargo test --locked -p zeron-harness -p zeron-proto -p zeron-doc -p zeron-rpc --lib -- usage project_task
```

From `apps/zgx`, check the desktop and run the headless task fixtures.

```powershell
cargo check --locked --bin zeron-zgx
cargo test --locked --bin zeron-zgx tasks::tests
zgx test ui task
```

The targeted runs passed 73 engine, session and worktree tests, 17 harness, document, protocol and RPC tests, 3 desktop host tests and 17 desktop UI fixtures. The desktop binary check passed with warnings. The fixtures simulate the desktop host for check submission, preview controls, decision records and workflow saving. They do not launch a production provider or a second desktop.
