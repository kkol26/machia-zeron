# Machia Zuse workspace navigation in Zeron

Updated 2026-11-27. This note records the Zuse-inspired workspace navigation implemented in Zeron. It does not claim that the broader Machia feature migration is complete.

## Delivered

- A persistent 44-point outer rail stays beside the inner sidebar, including when the sidebar folds or settings replaces its contents. A 42-point drag region occupies the rail's title-bar area. The rail opens Home, Scheduled, Plugins settings, Hosts context in Devices settings, global Pull requests, normal Settings, and Profile. Mobile pairing is disabled with an explanation because Zeron has no pairing flow. The working-agent status shows the real count of chats marked working, or an unavailable dash while sessions load. Usage opens a popover backed by the connected agent-account data and can open Provider settings without changing the current route.
- The Home sidebar has independent, collapsible Chats, Bots, and Projects sections. Chats lists the existing non-project sessions by recent activity, offers a new-chat action, and has a selected scope control for including project chats. Bots shows an honest empty state because Zeron has no bot catalog. Projects use stable project IDs from `@account/sessions`; selecting one does not select or replace a chat. Existing add, edit, and context-menu project actions remain available.
- A selected project has a centered title, a horizontal 36-point toolbar, and a lower content region. Its first nine tools follow Zuse's order: Threads, Tasks, Model settings, Documents, Workflows, Commands, Sources, project Pull requests, and Settings. Overview and Git from Zeron's first pass remain available after those tools. Shortcuts can select or pin/unpin tools; pin choices persist. The row is horizontally scrollable and the shortcuts menu is scrollable and keyboard accessible.
- Threads lists real sessions for the selected project, creates a project-scoped chat, and opens a selected thread in the main workspace while retaining project context. Documents clearly describes its existing Files-in-workspace action and opens the companion Files panel when a project thread exists. Overview and Git continue to use available project metadata. Project Settings shows the project's path and device and opens its existing project editor.
- Tools without a project-scoped Zeron implementation show an explicit unavailable state. Tasks, Workflows, and Sources do not fabricate data; Model settings labels its link as global Provider settings; Commands labels its link as the global command palette; Pull requests distinguishes a missing repository from the unavailable PR integration. Files does not claim to embed a file tree in the sidebar.
- Scheduled replaces the Home sidebar and workspace, while preserving the selected project, project tool, chat route, drafts, runs, and pane state. Its sidebar has disabled Filter, Search, New task, and Pull request auto-fix controls with availability explanations, plus the requested “No scheduled tasks” empty state. The main page includes example ideas marked as examples, not scheduled jobs.
- Global Pull requests replaces the Home sidebar and workspace, expands the sidebar if it was folded, and does not apply the Home project's scope. It shows an unavailable state because Zeron has no global PR integration. The project Pull requests tool remains distinct.
- Plugins, Hosts, Settings, and Account use Zeron's existing settings routes while the outer rail remains visible. Home returns through settings overlays to the prior chat route. The chat page stays mounted behind destinations so its drafts, active run, selection, tabs, split panes, and companion panel survive.
- The sidebar fit calculation reserves the outer rail's width. The Home inner sidebar can still fold independently, and the toolbar provides horizontal scrolling plus its shortcuts menu at narrower widths.

## Differences and unavailable capabilities

- The attached screenshot shows Zuse's compact rail, project selector, centered project title, horizontal tool row, and lower project region. Those structural positions are retained. Current Zuse source defines nine primary project tools; Zeron keeps its existing Overview and Git tools after those nine, so the complete row can extend farther and scroll.
- Zeron has no scheduled-task backend, device-pairing flow, bot catalog, or global/project pull-request board. It also lacks project-scoped tasks, model settings, workflows, commands, and sources. The UI disables unavailable actions or explains the scope of adjacent global actions.
- Documents uses Zeron's existing companion Files surface rather than mounting a second file tree inside the sidebar.
- The Windows fixture could not be visually captured for this pass: computer-use activation failed twice for the returned Zeron window. No rendered screenshot is claimed as evidence for Scheduled, global Pull requests, Settings, collapsed-sidebar, or narrow-window appearance. Existing first-pass visual checks of Threads, Overview, and project switching are recorded in earlier task history, but they do not verify these new destinations.

## Verification

Focused UI checks run for this change:

- `zgx test apps/zgx/ui "persistent app rail"` — passed; checks rail persistence, its 44-point width, title drag region, control order, project-selector/title/toolbar/content positions, collapse, and narrow-width toolbar bounds.
- `zgx test apps/zgx/ui "project selection is independent"` — passed; covers a project with no chats, project switching, project thread context, and opening Files in the companion panel.
- `zgx test apps/zgx/ui "unselected initial project view"` — passed.
- `zgx test apps/zgx/ui "Scheduled and global pull requests"` — passed.
- `zgx test apps/zgx/ui "settings destinations preserve"` — passed; verifies the draft survives Plugins and Hosts and Mobile stays on Home with an unavailable control.
- `zgx test apps/zgx/ui "project toolbar shortcuts"` — passed; covers pin/unpin, keyboard navigation, lower-region selection, and Usage opening/closing without route changes.
- `zgx test apps/zgx/ui "a split:"` — 3 passed.
- `zgx test apps/zgx/ui "a plugin's page's panel opens as wide as a session's"` — passed.
- `zgx test apps/zgx/ui "an open panel stands beside settings"` — passed.
- `zgx test apps/zgx/ui "language"` — 3 passed for the touched locale strings.
- `git diff --check` — passed.

The focused `zgx check` invocation on individual Luau paths exits nonzero. It reports unresolved app-relative `@app` imports and type errors in shared UI dependencies. The destination renderer and plugin-route parser now guard their optional callbacks/captures; a filtered rerun reported no diagnostics at either changed site, but the overall check still fails on those resolution and shared-type errors. These static-check failures are reported rather than treated as passing. The UI test runner also prints a warning that `ds/sidebar.luau` requests a 10,000,000 ms duration.
