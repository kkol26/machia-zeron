# 08 · Reuse the local development workflow

[Screen designs and walkthrough](screens.md)

[Single-player roadmap](README.md) · [Related multiplayer contracts](../machia%20multiplayer%20track/slice-02.md) · [Code map](../machia%20multiplayer%20track/architecture.md)

**Demonstration** — A second Machia change can repeat a proven build, review and verification sequence after interruption.

**Start in** resolve_pipeline_for in crates/proto/src/project_tasks.rs, task_runner.rs, ci_gate.rs and screens/shell/sdlc_matrix.luau.

## 8.1 Save a successful local sequence

**Requires** 5.3.

Save the commands that built and checked Machia, name the workflow and inspect it in chat or the matrix.

**Implementation**

Convert an observed run into versioned steps with working directory, inputs, dependencies, expected evidence and review points. Replace machine paths with project parameters and exclude credentials. Resolve the same definition from both surfaces.

**Recovery and exceptions**

Flag missing tools and unresolved parameters before launch. Editing creates a new version and leaves active attempts pinned.

**Prove** — Save a fixture workflow, change the check in chat and inspect the matrix. Verify the running attempt keeps its old definition and exports contain no secrets.

## 8.2 Run once with visible permissions

**Requires** 8.1, 4.2.

Preview commands, write scope and review requirements. Run once for a second change without enabling a schedule.

**Implementation**

Resolve effective permissions per step against project and harness constraints. Explain denied actions and keep required gates. Capture fresh results for the new revision. Treat commands imported from the repository as untrusted input.

**Recovery and exceptions**

If a command changes after review, present the changed command before execution under the applicable permission rules. Independently runnable checks can still finish.

**Prove** — Deny a write, edit a command and retry. Verify no denied action executes, required checks remain and restarting the app creates no recurring run.

## 8.3 Resume a partially executed workflow

**Requires** 8.2, 7.1, 4.3.

Resume from the first unresolved step and see why earlier evidence was reused or invalidated.

**Implementation**

Persist workflow version, run ID, step ID, input digest, attempt and observed effects. Validate retained outputs before reuse. Recompute downstream steps on input change. Delegate Git recovery to the integration operation.

**Recovery and exceptions**

Stop at an uncertain non-repeatable command until its effect can be reconciled. Cancellation remains durable.

**Prove** — Crash after build, after verification and after Git update. Repeat with a changed source tree. Verify only valid outputs are reused and the target advances once.

