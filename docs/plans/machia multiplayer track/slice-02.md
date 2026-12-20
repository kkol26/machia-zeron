# 02 · Workflows, verification, skills and governance

[Delivery plan](machia-coordinated-development.md) · [Architecture](architecture.md) · [Decision register](decisions.md)

Build on 1.3–1.5. Start with crates/proto/src/project_tasks.rs (WorkflowPreset, WorkflowTrack, ProposalStageOverride, resolve_pipeline_for), apps/zgx/ui/screens/shell/sdlc_matrix.luau, ds/subtask_proposal.luau, ds/model_picker.luau, crates/harness/src/skills.rs and crates/engine/src/credentials.rs.

## 2.1 Describe, inspect and run the same workflow

Compile a request into typed stages with inputs, outputs, conditions, loops, parallel work, failure routes and reusable subflows. Render and edit the same version in the matrix and proposal. Keep free-text instructions. Preserve custom stages, thresholds and loop budgets on migration. Allow inspect, duplicate, customise and restore built-ins without bypassing core enforcement. Personal workflows are private. Task overrides beat personal and team defaults within mandatory constraints. Automatically adapt scope and verification up or down under user rules and mark fixed blocks.

**Prove** a spoken three-reviewer request round-trips through visual edits and restart. Compare planned and actual calls, skipped stages and retries on a legacy workflow. Quick fix uses relevant checks, Standard an independent review, High assurance required specialists and explicit approval, Prototype promotion only.

## 2.2 See and change effective authority

Compile natural language into versioned rules and editable permission tables with sources, locks, conflicts, expiry and scope. Keep workflow and autonomy separate. Offer Observe, Assisted, Autonomous, Unattended and custom profiles. Govern tools, services, file access, deployment, spend, machine and task grants. Keep external effects subject to policy and consequential actions subject to approval unless preauthorised. Never grant ambiguous expansions. Walk through unresolved questions sequentially, skipping obsolete ones. Show the final changes. Use secure local credentials, optional vaults and external secret managers. Give agents narrowly scoped operations without embedding secrets in context.

**Prove** “give full access” leaves production and spending unchanged until resolved. A personal override cannot weaken a mandatory rule. Expire a task grant mid-run and reject the next unauthorised operation. Restore settings under current permissions.

## 2.3 Run once, automate later and resume safely

Use the existing Scheduled surface in apps/zgx/ui/screens/shell/scheduled.luau. Distinguish engine workflow state from provider-local wakeups in crates/engine/src/self_schedule.rs. A workflow runs manually or as a tool. An automation binds a schedule, resource change, integration event, device, availability or predicate. Execute code, templates and queries directly. Invoke inference for ambiguity or adaptive work. Expose inserted steps, expected calls and costs. Persist per-item progress and external receipts. Suggest saving repeated work and tested deterministic replacements. Obtain approval for optimising an established workflow. Auto-repair verified reversible failures within policy, retain history and escalate changed intent.

**Prove** a normal report uses zero inference, an unfamiliar invoice adds one extraction step, and a parent invokes two child workflows. Interrupt a simulated 50-recipient send after 32 successes. Reconcile unknown results, resume only missing items and show why. Reject recursive subflows without bounds.

## 2.4 Reuse skills across harnesses

Preserve slant guidance and workflow overrides when mapping to composable always, contextual or manual skills. Discover repository instruction files, SKILL.md, provider rules, MCP and plugin packages. Expose provenance, why applied, conflicts and supporting scripts. Untrusted content stays data. Restricted, session, project, organisation and publisher trust cannot silently expand permissions.

**Prove** a Rust task retrieves relevant guidance on two harnesses. A newly requested network capability requires approval even for an inherited trusted package. An external comment cannot install a skill.

## 2.5 Compare and synthesise implementations

Auto chooses eligible harness/model combinations by stage using cost, speed, quality, availability, evidence and caps. Respect explicit selections and suggest alternatives. Auto Experiment is opt-in from chat or matrix. Separate attempt count, repeated model, family diversity and approach. Single writes once, Consult combines plans with one writer, Compare isolates tracks. Map saved work councils to Consult and independent multi-model work to Compare. Keep prescribed Single, Parallel specialist and Council reviews. Show measured evidence, subjective assessments, weights, user scoring, blind comparison and cost. Accept free-text selection, synthesis, further attempts or rejection.

**Prove** three attempts on one model stay separate. A winning score cannot bypass checks. A hybrid result is a fresh candidate with fresh evidence. Never spend user capacity on hidden experiments.
