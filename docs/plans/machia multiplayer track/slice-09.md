# 09 · Organisation operations, recovery and optimisation

[Delivery plan](machia-coordinated-development.md) · [Architecture](architecture.md) · [Decision register](decisions.md)

Build on identity, history, library and telemetry in 4.5, 7.4 and 8.3. Start with crates/update/src/transaction.rs, crates/engine/src/update_trial.rs, instance_lock.rs, run_journal.rs and apps/zgx/ui/screens/settings. Add organisation capabilities incrementally, without delaying local use.

## 9.1 Reuse knowledge safely across projects

Resolve organisation, workspace, project and personal policy with source and lock indicators. Discover reusable services and related efforts only within authorised visibility. Share tools, templates, approved trust, budgets and intelligence at the correct scope. Leave standalone collaboration available.

**Prove** an engineer can discover an authorised notification service. A second engineer cannot infer a restricted project from search, costs, recommendations or citations. Revocation invalidates cached access.

## 9.2 Measure and improve Auto

Expose user timings and deeper event diagnostics by task, workflow, stage, reviewer, host and provider. Record queues, setup, tokens, cost, latency, retries, interruptions, rollbacks, satisfaction and acceptance. Compare like workloads, show sample size and uncertainty, separate observer effects from measured results. Personal and team learning are scoped. Invite voluntary contribution of minimal aggregate outcomes independently of account creation. Keep public benchmarking separate from the pilot.

**Prove** explain a slow run and change its rule. Declining contribution sends no optional performance samples. An unmetered subscription never appears free by inference.

## 9.3 Control storage, export and recover a project

Show usage by category, configurable retention, pinned versions and cleanup preview. Reclaim rebuildable caches first. Verify remote copies before evicting local data. Preserve unique work unless deliberately discarded or covered by an approved policy. Mark unavailable checkpoints honestly. Support active, hibernated, archived and deleted states. Preserve production by default. Export portable definitions, permitted content, manifests, history and readable Markdown/JSON. Reconnect services after import. Design storage and authority interfaces for future self-hosting.

**Prove** on a second offline installation restore a self-contained project without credentials or others' private data. List missing external assets. Recover a pinned turn after cleanup. Archive without interrupting production.

## 9.4 Diagnose and repair Machia

Show breakdowns and redacted advanced diagnostics. Allow conversational investigation, bounded reconnect, verified cache/index rebuild and disabling a crash-looping extension with notice. Ask before destructive reset. Provide independent troubleshooting startup. Support update channels, policy, migration checks, permission diffs, automatic recovery points and rollback where supported. Test extension adaptations before applying under user policy. Preserve the shipped layout. Onboarding stores intentions in memory. Suggest interface changes as use evolves and offer guided or demonstrated help.

**Prove** corrupt a disposable index, interrupt migration, break an extension and restore startup without losing history or silently expanding privileges. Verify an onboarding answer alone does not move controls.
