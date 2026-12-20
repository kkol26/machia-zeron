# Remaining design and research questions

[Roadmap](machia-coordinated-development.md) · [Established decisions](decisions.md)

These questions identify missing contracts or evidence. They do not reopen the product defaults or block unrelated slices.

| Resolve by | Question | Evidence or decision needed |
| --- | --- | --- |
| 1.1 | Which legacy statuses can each installed peer read safely? | Round-trip old records, verify fallback display and prevent unsafe old writers. Audit settlement consumers beyond the scheduler. |
| 1.2 | Which native harnesses can enforce scoped writes, pause and checkpoint partial turns? | Capability matrix per OS, provider and version. Demonstrate tool, shell, background subprocess and external editor boundaries. |
| 1.4 | Which local checkout states permit safe automatic integration? | Real Git tests for dirty, detached, linked, moved and nested repositories, hooks, filters, ignored files and crash windows. |
| 1.6–1.7 | What is durable across native previews, file renames and checkpoint retention? | Test evidence redaction, revision identity, rename versus copy, large binaries, concurrent writes and unavailable bytes. Verify the chosen approval timing survives restart and steering invalidates stale approval. |
| 2–3 | How are conflicting rule scopes, mandatory skill instructions, budgets and inferred preferences ordered? | Publish a precedence matrix and test contradictory rules, missing approvers, revoked grants and budget exhaustion. |
| 4 | Who resolves a last-owner departure, tied vote or branch policy that prevents rollback? | Specify recovery authority, quorum defaults and personal infrastructure migration without seizing personal resources. |
| 4–5 | What offline rights expire, and which external destinations can enforce fencing? | Partition and revocation rehearsal. Define degraded behaviour for providers without conditional writes or idempotency. |
| 4–6 | What are the provider and commercial limits? | Validate GitHub permissions, alternative Git hosts, AI subscription delegation, rate and retention limits, licensing, cloud billing, storage quotas and cost responsibility. Avoid assuming free white-label hosting or transferable subscriptions. |
| 5–7 | Which operations work on each desktop and mobile platform? | Measure safe sandbox choices, native capture, input, cross-OS build, sleep and wake, invitations, handoff and mobile parity. Define accessibility and keyboard alternatives. |
| 6–7 | What can guests and connected services see? | Test expired links, private frames, voice and recording consent, guest identity, search revocation and redaction. Decide if a persistent client portal is needed beyond revision links. |
| 7–9 | How do deletion, incognito, learning, auditing and export coexist? | Decide retention windows, data residency, encryption, key recovery, deletion propagation and contributor consent. Verify exported archives offline. |
| 8–9 | What extension and template distribution can be supported? | Specify API compatibility, signing, update channels, publisher trust, dependency revocation and safe rollback. Decide on a public registry and optional managed inheritance. |
| 9 | Which later products justify investment? | Use pilot evidence for self-hosted packaging, managed model downloads, a native agent harness, public benchmarking, commercial plans and custom snapshot storage. |

Before committing to dates, measure one local and one team run. Establish target tolerances for latency, false conflict rate, storage growth, model spend and recovery time from those results. No numerical targets from example cards are commitments.
