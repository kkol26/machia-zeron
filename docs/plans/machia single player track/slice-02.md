# 02 · Plan and steer from chat

[Screen designs and walkthrough](screens.md)

[Single-player roadmap](README.md) · [Related multiplayer contracts](../machia%20multiplayer%20track/slice-03.md) · [Code map](../machia%20multiplayer%20track/architecture.md)

**Demonstration** — Two ordinary conversations can plan, start and redirect one implementation without duplicate work.

**Start in** sessions.rs, crates/mcp/src/tools/tasks.rs, account/tasks.luau and ds/subtask_proposal.luau.

## 2.1 Turn a conversation into an editable plan

**Requires** 1.1.

Ask how sync works, then ask for a plan. Only the second creates a draft. Edit scope, dependencies, checks and review timing inline.

**Implementation**

Keep project_orchestrator_prompt for dedicated chats. Add intent handling for ordinary project chats. Persist draft ID, version, originating turn and stable node IDs separately from runnable tasks. Validate cycles and missing references before accepting edits.

**Recovery and exceptions**

Show the conflicting nodes. Keep incomplete drafts editable. Private discussions stay local and do not become shared summaries.

**Prove** — Ask a question, draft A → B, introduce a cycle, fix it and reopen. Assert zero worker calls and preserved edits.

## 2.2 Start exactly the approved work

**Requires** 2.1, 1.2 and 3.1 for writes.

Start A only or start the plan. Show which nodes are queued, waiting or still drafts. A direct request for a small edit can start without a planning ceremony.

**Implementation**

Use a durable submission ID and accepted draft version. Map nodes to task IDs before dispatch. Resume partial materialisation by ID. Send bounded assignments through existing adapters and prevent delegated prompts from recursively dispatching the same plan.

**Recovery and exceptions**

A stale card refreshes with the changed scope. A lost response resolves to the original tasks.

**Prove** — Drop the reply halfway through creating three tasks. Retry from chat and verify one task per accepted node, no calls for drafts and no recursive worker.

## 2.3 Steer the same task across threads

**Requires** 2.2, 1.3.

Open B’s waiting reason from another chat. Redirect A, pause it and resume from the revised instructions.

**Implementation**

Link turns and board actions to the same task command. Persist the instruction with a version and display pending versus acknowledged delivery. Invalidate affected approval and check evidence when scope changes.

**Recovery and exceptions**

If two tasks match, offer their titles and targets. If live steering is unavailable, queue the correction for the next attempt and disclose that.

**Prove** — Hide the card, steer from a second thread and reconnect. Verify the correction is delivered once and an obsolete result cannot replace it.

