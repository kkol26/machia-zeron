# 07 · Machia assistant, memory and everyday work

[Delivery plan](machia-coordinated-development.md) · [Architecture](architecture.md) · [Decision register](decisions.md)

Use 1.7, 2.3 and 3.3. Start in crates/engine/src/home_index.rs, desktop_notify.rs, workspace_search.rs, transcript_history.rs and apps/zgx/ui/ds/command_palette.luau. Reuse the existing assistant area and Home. The assistant is named Machia.

## 7.1 Navigate work from Home

Group recovery results in Home, the unified inbox and activity history. Link each result to its originating task. Show automatic resumes, transfers, blocked input, exhausted retries and uncertain external effects. Verify one actionable decision per unresolved operation across restart and device sync.

Provide private personal tasks, recurring work, a unified actionable inbox and briefings across authorised scopes. Reuse decision cards, deep links and read state on mobile. Route once by active surface, bundle routine events and honour silent, digest and focus rules. Infer availability and commitments from permitted context. Suggest absence arrangements, delegation, preparation and return summaries. No authority expansion from a calendar event. External integrations respond only when addressed by default. Support configured channels, linked identities and scoped commands, including voice where supported.

**Prove** a week away triggers an approved profile. A deadline conflict surfaces, the same decision clears on two devices and personal briefing never discloses another team's data.

## 7.2 Keep conversations and memory independent of providers

Reuse the [context editor](slice-01.md) and [knowledge retrieval](slice-03.md). Distinguish excluding a memory from this conversation from editing or deleting it in Settings. Test that a provider switch respects both conversation exclusions and provider-specific memory restrictions.

Picker changes primary agent, mentions invite contributors and invited agents can address each other within limits. Show collapsible parallel results by default, a group thread or debate as requested. Offer consensus without forcing it. Restore authorised context across switches using durable transcript, references and bounded summaries. Settings → Memory exposes source, scope, provider boundaries, learning, history, search, edit, delete and export. Learn low-impact preferences. Confirm shared or authority changes. Use scoped evidence for project knowledge, never speculative private discussion.

**Prove** switch A → B → A during a long plan. Retain decisions without repeating tool effects. Incognito offers isolated private, persistent private or explicit promotion. On close offer preservation or discard. Test exclusion from ordinary history, search, telemetry and learning without losing required shared records.

## 7.3 Search, invoke and teach Machia

Extend the command popup to authorised internal and external semantic and keyword search. Add global shortcut and tray cursor with explicit selection, multi-select, region, right-click contextual actions and escape. Contextual access after permission, ambient opt-in per app. Offer guide, visible control, independent session and Watch what I do. Convert demonstrated intent and narration into an editable workflow with parameters and safe deterministic replacements. Release control for intervention, omit sensitive input, prompt to resume with a scoped “don't ask again” choice and reassess state.

**Prove** teach a report from fixture data, test its generated workflow and rerun with another month. Take control midway and verify changed state, capture exclusion and stop behaviour. Revoke a connector and confirm stale search results cannot disclose data.

## 7.4 Explain and undo a chain of activity

Provide searchable browser-like history for meaningful activity, grouping low-level events. Link triggers, policy versions, actor, parent actions, costs and affected resources. Explain decisions from recorded evidence. Edit a rule inline with conversational and visual controls. Snapshot before major changes. Undo a causal chain selectively with preview, safety point and current permissions. Expose irreversible effects.

**Prove** reverse a file reorganisation, extension change and downstream tasks from one instruction while preserving a teammate's later edit. Do not replay messages or deployments on branch or regeneration.
