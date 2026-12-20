# 06 · Carry project decisions between chats

[Screen designs and walkthrough](screens.md)

[Single-player roadmap](README.md) · [Related multiplayer contracts](../machia%20multiplayer%20track/slice-03.md) · [Code map](../machia%20multiplayer%20track/architecture.md)

**Demonstration** — A fresh worker can explain a decision, locate its evidence and recognise when it is obsolete.

**Start in** sessions.rs, chat_persistence.rs, project_tasks.rs, fs_watch.rs and project task views.

## 6.1 Save a decision with its source

**Requires** 2.1.

Promote a correction into a project decision with scope, rationale and a link back to the turn.

**Implementation**

Persist a stable decision ID, source reference, applicable tasks or paths, status and superseding ID. Build a local lookup from explicit decisions, accepted plans and integration receipts. Keep conversational speculation out of accepted decisions.

**Recovery and exceptions**

Show conflicts side by side. Preserve the previous decision when superseded. If the source is unavailable, label the summary accordingly.

**Prove** — Record two incompatible target choices. Resolve in favour of the second. Reopen and verify both the current instruction and its history.

## 6.2 Give a new agent the relevant context

**Requires** 6.1, 2.2.

Preview what B will receive, pin a constraint and exclude irrelevant material before sending.

**Implementation**

Resolve current decisions by scope. Include the task goal, dependencies, actual base, relevant checks and source links within the adapter’s context budget. Show omissions and rebuild on provider change. Keep private context confined to its permitted session.

**Recovery and exceptions**

If pinned material exceeds capacity, show the excess and offer trimming. Never silently reinstate superseded guidance.

**Prove** — Switch providers twice after a long thread. Inspect fresh outgoing assignments for the correction and pinned evidence. Confirm excluded text is absent.

## 6.3 Explain what changed since the last review

**Requires** 6.2, 4.3.

Open a project summary showing ready work, blockers, changed files and decisions that need attention.

**Implementation**

Derive the view from task events, receipts and current repository observations. Link each claim to evidence. Reconcile external edits on focus and restart. Flag affected plans for review without restarting closed tasks.

**Recovery and exceptions**

Show unknown authorship when attribution is missing. Distinguish a stale check from a failed one.

**Prove** — Edit a reviewed file outside Machia while closed. Reopen and confirm the affected task is flagged, unrelated checks remain current and no worker starts.

