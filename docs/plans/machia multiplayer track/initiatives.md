# Initiatives and cross-provider handover

[Delivery order](machia-coordinated-development.md) · [Shared execution](slice-04.md) · [Execution hosts](slice-05.md)

Proposed contract for M1–M8. A project keeps the work available after its originating chat closes. Every authorised project chat can plan, inspect, steer or run work immediately within its permissions. The project overview and coordinator chat are optional shortcuts. No permanent model session or project owner's subscription is required.

## What a teammate sees

Kofi starts onboarding in Codex. The board links the plan, requirements, task owners, active agents, checks and PRs. Kofi's laptop disconnects. Sarah asks Claude in an existing project chat to finish onboarding. Machia resolves the initiative, asks her to disambiguate only if needed, and shows the last confirmed checkpoint, missing work, open questions, active hosts and account that would pay. Reading the brief does not claim a task.

Sarah accepts the available frontend task. Her host restores and verifies its checkpoint in a separate worktree. Claude resumes with the agreed API and tests. James can claim testing independently in Gemini. A live backend worker retains its grant even when Kofi's desktop goes offline. On return, Kofi can ask any chat for changes since his last seen event and inspect decisions, revisions and receipts.

## Durable records

| Record | Minimum content |
| --- | --- |
| Initiative | Stable project-scoped ID, creator, objective, approved requirements and clarifications, constraints, success criteria, plan version, unresolved questions, next actions and status |
| Links | Many chats may reference many initiatives. Link task IDs, dependencies, docs, designs, diagrams, skills, API contracts, evidence, reviews and PRs. Keep private source references local. |
| Decision | Scope, rationale, rejected alternatives, evidence, author, time and supersession link. Preserve history and surface incompatible decisions for resolution. |
| Activity | Ordered project events with actor, agent, task, attempt, host, operation ID and outcome. Record failures, checks, corrections and continuation notes. Distinguish proposed, running, interrupted, verified and integrated work. |
| Checkpoint | Initiative and task versions, attempt generation, base and candidate Git IDs, target, artifact references and digests, changed paths, check inputs/results, blockers, outstanding external effects and next safe action |
| Execution grant | User, authorised account reference, provider, device, scope, budget, expiry, generation and cancellation state. Keep credentials on the executing host. |

Existing local tasks remain usable without an initiative. Add optional links and stable IDs incrementally. Reuse task versions, attempts, receipts and the task graph. Never silently publish old local chats or migrate raw workspace documents into shared rooms.

## Context available in every chat

1. Include a compact brief of goals, rules, architecture, active initiatives, decisions, owners and blockers. Include the snapshot version and freshness.
2. Retrieve relevant tasks, evidence, discoveries, contracts, changed paths and conflicts for this turn. Refresh before a write or dispatch. Label any omitted context and provide links within the model's budget.
3. Offer tools to fetch authorised history, artifacts, logs and explicitly shared excerpts on demand. Rebuild context from records across providers. A proprietary session is optional.

Personal messages, credentials, local paths, preferences and unapproved reasoning stay private. Share structured work status automatically within an opted-in project. Promote text and artifacts deliberately to initiative or project scope. Check access at retrieval, export and subscription time. Redact before replication, including snapshots, deltas, logs and attachments. A summary must respect the visibility of its sources. A missing permission or artifact must be visible as a gap.

## Runtime and ownership

Use Rust for deterministic scheduling, dependency checks, conflict detection, notifications, retry journals and reconciliation. A host must be available to execute. Trigger model reasoning for planning, failure investigation, review or escalation only under a valid grant. Reuse existing worker turns to capture semantic summaries where possible.

| Operation | Authority and funding |
| --- | --- |
| Planning, questions and steering | The requesting participant's authorised provider account |
| Implementation, review or retry | The accepting participant's account or explicit standing delegation for that operation |
| Unattended project reasoning | Optional organisation-funded provider budget with permitted operations and spend limits |
| No authorised capacity | Persist the queue and explain what is waiting. Never fall back to the creator's account. |

Support personal, delegated and sponsored runs subject to provider capabilities. Optional contributions can restrict projects, hours, models, task classes, concurrency and measurable usage. Require explicit approval for work outside those bounds. Show account owner and reported usage by attempt, mark unavailable costs unknown and honour revocation. Never pool credentials.

## Synchronisation and recovery

- Follow [native coordination](coordination.md). Use separate Loro documents for approved collaborative content and views. ProjectRoom owns accepted decision versions and authority. SQLite stores local replicas and query indexes. Use transient heartbeats for presence. Give each project a membership-checked room, durable cursor, replay deduplication and pending outbox. Working offline can produce provisional changes.
- Keep exclusive execution grants and integration authority outside the CRDT. ProjectRoom serialises claims, increments fencing tokens and checks permissions, versions and expiry at dispatch, renewal and delivery. A disconnect proves neither cancellation nor expiry. Reject stale results and reconcile ambiguous external effects before retrying.
- Save the brief on plan edits, clarifications, decisions, discoveries, failures, checks, turn completion and compaction. Periodically capture scoped code independently of graceful shutdown. A local Git ref alone cannot restore work on another machine. Publish authorised commits or patches with their base and integrity digest before advertising a recoverable checkpoint.
- Display last confirmed sync, latest recoverable revision and any newer local-only work separately. If restoration fails, preserve both worktrees, explain the gap and offer the previous verified checkpoint. Never silently resume against a different base.
- Reserve overlapping paths with expiry, expose owners, exchange scoped agent messages and negotiate dependency order or contracts. Allow disjoint work. Recheck actual Git state and external edits at delivery. Verify the full selected revision on the intended target before releasing dependents.

## Acceptance and design references

Exercise abrupt loss mid-edit, stale lease replay, missing artifact, conflicting API decisions, revoked membership, exhausted budget and an already-running remote host. Inspect bytes as an unauthorised client. Demonstrate a second provider can explain the rationale and complete a task without copied prompts, shared credentials, duplicate execution acceptance or a second integration. Record actual provider calls and who paid.

Design references include [Cursor Projects](https://cursor.com/blog/projects-multiplayer) for shared context and handoffs, [Claude Projects](https://claude.com/resources/articles/projects-redesigned) for follow-through, [AgentMash](https://agentmash.dev/docs/protocol) for live events, [Cork](https://github.com/corkcli/cork) for write coordination and [Tanduna](https://tanduna.com/docs) for claimable briefs, allowed paths and review. Implement live awareness and symbol checks entirely in Machia with no AgentMash or Cork dependency.
