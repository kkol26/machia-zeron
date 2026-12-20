# 07 · Recover and branch local work

[Screen designs and walkthrough](screens.md)

[Single-player roadmap](README.md) · [Related multiplayer contracts](../machia%20multiplayer%20track/slice-01.md) · [Code map](../machia%20multiplayer%20track/architecture.md)

**Demonstration** — An earlier turn can run independently and selected edits can return without losing newer work.

**Start in** run_journal.rs, chat2_checkpoint.rs, chat_persistence.rs, repos.rs and task startup.

## 7.1 Reconcile interrupted attempts

**Requires** 1.3, 3.2.

After restart see what survived, what stopped and which actions need attention.

**Implementation**

Journal attempt generation, process identity, durable intent and last acknowledged effect. Reconcile before normal scheduling. Reattach when ownership is proven. Use 4.3 for Git effects once available.

**Recovery and exceptions**

For uncertain outcomes offer inspect or explicit retry. Never replay an unknown side effect or revive a paused attempt.

**Prove** — Terminate before dispatch, during a write and after cancellation. Restart twice and check for duplicate workers, lost changes and unwanted retries.

## 7.2 Branch from a historical turn

**Requires** 7.1, 5.1.

Choose an earlier turn, inspect its captured files and open an independent chat and workspace.

**Implementation**

Map turn boundaries to retained revision objects and context references. Fork from the selected boundary into explicit isolation. Copy applicable decisions as of the turn and identify later changes separately. Keep the original lineage accessible.

**Recovery and exceptions**

Show missing files or expired objects before launch. Offer transcript-only browsing for old turns without file evidence.

**Prove** — Branch after the original moves forward. Edit both branches, restart and launch each. Confirm independent histories and correct file contents.

## 7.3 Restore selected edits safely

**Requires** 7.2, 4.3.

Compare a historical result with current work and bring back just one change.

**Implementation**

Compute a three-way preview from the shared base. Capture current state first. Turn the chosen hunks into a new candidate and reuse review and integration. Retain references while a branch, pending operation or undo depends on them.

**Recovery and exceptions**

Pause on overlapping user edits. Explain unavailable historical bytes. Never rewrite the source conversation.

**Prove** — Restore one of two changes across a conflicting edit. Cancel once, then resolve. Verify the unrelated edit, original history and pre-restore state remain available.

