# Machia product specification

[Roadmap](machia-coordinated-development.md) · [Decision register](decisions.md) · [Architecture](architecture.md)

Machia is the assistant and the collaborative environment. A person can use it without writing code, connecting a provider for storage or creating a Machia account. The same software supports a developer shipping a local change and a team coordinating work across machines.

In a shared project, open any authorised chat to ask what changed, continue an initiative or delegate a task. Show who is working, what can be recovered and whose account will run the next step. The Project Orchestrator is an optional overview. See [the onboarding handover](initiatives.md#what-a-teammate-sees) for the cross-provider experience.

## Start where the user already is

Open to the existing default layout. Onboarding can capture intent in memory. Introduce capabilities at relevant moments, propose personalisation and let people decline it. Home brings together the assistant, personal tasks, recent work and unified inbox. A project groups people, files, tools, knowledge and outcomes. It may have zero, one or several repositories. Organisations and workspaces are optional.

The command popup finds authorised conversations, files, settings, actions, people’s shared work and connected material. Invoke it from anywhere. A user can point at a screen region, ask for an explanation, start work, demonstrate a repeatable operation or build a tool. Revoking a connection removes access to its results.

## From a request to an outcome

1. Ask a question privately or plan naturally. A long conversation may produce several private initiative drafts. Keep rationale, requirements, dependencies and unresolved decisions accessible as context grows.
2. On go-ahead, register connected deliverables. Show a proposal with scope, shared brief, workflow, model choice, cost range, verification, resource needs, integration route and human checkpoints. An explicit request need not be confirmed twice.
3. Follow progress inline. Steer immediately from any authorised conversation or review. A compatible requirement joins current work. Inform both people. A different deliverable gets a linked task. A conflict pauses only affected work and appears in Decisions.
4. Open a task to enter its workspace. Opening a local folder respects its checkout. Run offers the available versions. Compare, annotate, request changes, try an alternative or invite somebody into a live review.
5. Inspect evidence against the actual revision. Subjective work includes planned human acceptance. Significant architectural deviations require approval. Integrate, deliver or publish only under applicable authority. Follow results back to the originating context.
6. Revisit any modifying turn. Preview, branch, restore a selection or undo the attributable operation. Keep the original and warn about unavailable data and non-reversible effects.

## What belongs on each surface

| Surface | User responsibility |
| --- | --- |
| Assistant and Home | Personal work, cross-project priorities, reminders, external connections, delegated decisions and daily catch-up |
| Project Orchestrator | Board, Timeline, Prototypes, Knowledge, Decisions by the board title and optional views. Show related live activity without disclosing private chats |
| Proposal and task inspector | Per-task workflow and autonomy changes, stage progress, cost, checkpoints, evidence, selection, Run, integration and recovery |
| Workflow editor and Scheduled | Design a reusable manual process, expose it as a tool, then optionally bind triggers. Use the same executable definition |
| Library | Discover and create personal or shared views, tools, dashboards, settings, workflows, skills, extensions and templates |
| Settings | Effective governance, agents, execution priorities, manual edits, storage, devices, budgets, memory, credentials, notification rules, updates and recovery |
| Mobile, tray and browser | Receive scoped updates, review, intervene and stop as authorised. Guests get only their explicitly shared material |

## Two shortcuts through the design

**A private experiment.** Start in incognito, choose isolated work, branch from a checkpoint and compare two approaches. Nothing enters the shared queue until promotion. Before closing, choose whether to preserve, export or discard. A normal project prototype instead appears in its tracker without claiming production scope.

**A non-development automation.** Demonstrate a report, identify inputs and exceptions, test the generated workflow and save it privately. Run by name or schedule. Use code for known transformations and inference for uncertain cases. On failure resume only outstanding items. Offer verified optimisations, explain what changed and preserve rollback.

## Visible configuration is a product contract

A natural language request produces structured, inspectable behaviour where the engine can enforce it. A dropdown, permission matrix, workflow block and chat instruction edit the same underlying setting. Keep prose instructions for judgement and style. Explain inherited restrictions and unsupported operations. Versions are recoverable under current permissions.

Show defaults before customisation. Offer to pin, save, share or automate when useful. A shared tool is discoverable without being automatically added to everyone's sidebar. A user's entire layout can change while the built-in experience remains recoverable.

## Defaults to reproduce in product tests

| Situation | Expected behaviour | Available change |
| --- | --- | --- |
| First launch | Preserve the default layout and allow local work. Capture optional onboarding interests for later suggestions | Sign in or decline, suppress suggestions, enable sync by category. Cloud execution is a separate opt-in |
| Ordinary request | Visible orchestration and autonomous Git within policy. Show proposed verification, checkpoints and integration route | Hide cards, turn off task orchestration or select a workflow and autonomy profile |
| Manual editor | Track and prepare for review. Opening a folder respects the existing checkout | Change mode globally or per project. Choose pause, shared editing or independent copy during a collision |
| Unresolved decision | Keep unaffected work moving. Show a recommendation and who can decide | Delegate, decide, override where permitted, defer or change the future rule explicitly |
| Scarce resources | Continue current assignments and queue newcomers | Configure reservations, ceilings, priorities or alternative hosts. Do not charge another provider silently |
| Agent unavailable | Fall back to an eligible authorised provider with a visible handoff | Ask first, set an ordered list, prohibit fallback or explicitly configure proactive switching |
| Routine notifications | Update the visible card, group related events and avoid duplicate interruptions | Per-event immediate, digest, activity only or hidden. Link availability to approved profiles. A hidden approval remains pending |
| Browser review | Triage external comments and preserve revision anchors | Grant steering expressly. Limit link duration, access, published versions and interaction |
| Background operation | Closing the window leaves authorised work running. Tray is the default presence | Explicit quit, optional floating presence and emergency stop. Observation and control stay visible |
| Recurring decisions | Recommend an automation based on repeated answers | Approve, edit, decline or suppress the suggestion. Do not expand authority from behaviour alone |

### Distinguish who can do what

An independent project starts with ordinary members and the Owner role. Both can invite, collaborate, integrate, override product disagreements and reverse work by default. Owners manage roles, mandatory rules, removals and shared billing. Require extra approval by default for owner removal, transfer and deletion. Let the project define stricter or different rules. Handle the last owner explicitly before departure. Preserve the departing person's shared contributions without retaining their personal provider or forcing reassignment.

For a new account, offer sync of preferences, skills, workflows, UI, conversations, memory and personal tasks. Leave source, generated artifacts and local documents unselected. Credentials use their own connection flow. A repository permission, device execution grant, remote-control grant and authority to charge a provider are separate choices.
