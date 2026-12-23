# 03 · Project intelligence and decisions

[Delivery plan](machia-coordinated-development.md) · [Architecture](architecture.md) · [Decision register](decisions.md)

Use [native coordination](coordination.md) for passive activity at M2.5, decision records at M3, context and MCP at M4 and symbol checks at M7. Start observation independently of execution grants. Build governed planning on 1.5 and 2.2. Extend crates/engine/src/task_manager.rs (triage_pending_batch, handle_scope_expansion, tasks_overlap, find_cycle_task_ids), project_tasks.rs and apps/zgx/ui/screens/shell/tasks.luau. Start local, then exercise concurrency in 4.2.

## 3.1 Plan across conversations without prematurely dispatching

Auto, Plan and Implement are accessible through chat or picker. Recognise planning naturally. Draft private specifications, decisions, unresolved questions, milestones, dependencies and proposed tasks. A conversation can span initiatives and vice versa. On go-ahead, register standalone outcomes and initiative work once, schedule prerequisites and show checkpoint types, verification, estimates and blocking scope on the card. Informational, decision, approval, demonstration and manual checkpoints affect only dependent work. Significant architectural deviations require approval with alternatives, migration, cost and plain-language impact.

**Prove** one planning conversation produces six editable initiatives and zero runs. Go-ahead schedules independent work. Declining a proposed database leaves unaffected work moving.

## 3.2 Coordinate from a shared evidence index

**Long-term retrieval.** Extend the conversation records from [1.7](slice-01.md) with searchable project evidence and authorised personal history. Retrieve relevant past decisions and verified findings even when the user has not attached the original thread. Rank applicable scope, explicit corrections and current evidence ahead of obsolete advice. Expose source links and inclusion reasons in Manage context. Recheck access before supplying excerpts. Invalidate cached excerpts on exclusion, deletion or revocation.

**Prove** a new thread recovers the agreed checkout policy from a previous planning conversation and links to the correction. A teammate receives only explicitly shared evidence. Remove access and verify the next fresh request contains no restricted excerpt.

Remove forced decomposition. One connected outcome keeps one session. Split independently verifiable deliverables and declare edges. Maintain scoped goals, components, contracts, decisions, actual paths and provenance. Supply only relevant authorised context to any chat. Central intelligence consolidates knowledge and handles events or scheduled maintenance with no idle inference loop. Recheck snapshot version, unknown edges and cycles after reasoning. Compare semantics even across different files. Reassess drift and external edits. Compatible additions update one existing outcome and notify both origins. Link duplicates and offer follow. Use the current checkout for ordinary work. Parallelise only disjoint writes and queue overlapping edits. Separate experimental workspaces can diverge on the same paths.

**Prove** keep authentication together, run dashboard and export independently, fold a colour request into a redesign, intercept incompatible API semantics across files and reject stale recommendations. A late instruction invalidates affected review evidence.

## 3.3 Resolve disagreements without sharing transcripts

Use TaskConflict and a versioned decision record. Surface a Decisions button beside the Kanban title, shared cards in the affected threads and a sequential queue grouped by response needed, waiting and resolved. Show evidence, options, free text, counterproposals and required approvals of the same version. Let authorised members explicitly override by default with notice and history. Respect stricter consensus and delegation rules. Support withdrawal, isolated alternatives, reminders and routing to people, roles or authorised intelligence. Resume precisely once.

**Prove** contradictory colours pause only the relevant scope. A counterproposal invalidates earlier votes. A new mandatory approval blocks override. Repeated answers can suggest an automation but never grant authority.

## 3.4 Coordinate external edits and explain changes

Connect crates/engine/src/fs_watch.rs and diff_sync.rs to grouped external activity. Exclude caches and separate Machia writes from observed edits. Global and project dropdowns cover observe, track and prepare for review (default), automatic review, fully managed and custom. Inactivity alone cannot authorise correction. Show a centred overlapping-writer decision to pause at a safe boundary, continue with checkpoints or use an independent copy. Reread after intervention. Hide routine prompts by preference without bypassing gates.

**Prove** a manual session yields one group and no surprise code edits. Explain the matched rule, change it conversationally and demonstrate the next overlap follows it. Give notice when reopening historical work. Never revive a task removed from the board without explicit user direction. Preserve integrated history and link later requirements, regressions and reversals.

## 3.5 Understand delivery at a glance

Keep Board and Timeline as defaults, plus Prototypes, Knowledge and Decisions. Offer optional roadmap, graph, calendar and workload views. Scrum, sprints and story points arrive through templates. Model deadlines, availability, dependencies and cost with ranges, confidence and missing data. Work backwards from a demo, highlight likely delays and propose reprioritisation.

**Prove** altering a prerequisite shifts dependent estimates and leaves a second initiative unchanged. Unavailable usage displays as unknown.
