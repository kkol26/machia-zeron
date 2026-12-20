# Machia Design Studio

Run from design/studio with Node 22 and npm. Install with `npm ci`, then use `npm run dev` and open http://127.0.0.1:5186/ in the Codex browser pane. The local Vite plugin provides the preview API, so keep the server running. The Elyx desktop app is optional.

## Add a screen

Copy a file in ../screens and name it `03-task-detail--01-waiting.elyx`. The first number and slug group the variants. Separate each variant with a double hyphen. Use two digits for ordering and export a frame named `screen`. Shared .elyx files without this naming pattern stay out of navigation.

Run `npm run check` for diagnostics. Saving an Elyx file refreshes the collection, including screens using shared imports. The server keeps the last successful PNG in memory during errors. Restarting clears that cache. Use trusted local designs only.

## Review

Use the screen list or arrows and select a variant. The URL fragment identifies the current frame. Double-click to switch between fit and actual size. Drag to pan when zoomed. The download button exports a PNG at the design resolution.

The included frames are design proposals for chat planning and Git review. Controls inside a frame are artwork. Edit the Elyx sources to change them. No task, build or Git operation runs from a preview.


## Workspace baseline

Open **Current Machia → Workspace** to see the Windows Project Orchestrator at 1600 × 852. The sample labels and solid dark surfaces stand in for local data and the live backdrop. The repository root elyx.json makes the existing Geist fonts and SVGs in apps/zgx available to Elyx. Keep the project structure intact.

The right library groups 00 as the current baseline, 01–79 as single-player designs (10–19 for 1.1, 20–29 for 1.2 and 30–39 for 1.3), 80–89 as components and 90–99 as foundations. Variants appear above the canvas. Each section can collapse independently. Double-click the canvas to inspect at 100% and drag to pan.

Start a new desktop screen from 00-machia--01-orchestrator.elyx. Import shell.elyx for navigation, title bar, thread bar and composer. Import cards.elyx for the approval card. The color reference and components use theme.elyx. Surface colors approximate composited pixels while ink and control colors follow the dark theme. Earlier chat planning and review concepts remain independent.

## Component variants

For a component, create one file such as `20-dependency-status.elyx`. Declare each state at the start of a line as `export wrongTarget = frame { ... }`. Use lower camel case. The studio renders each export by reference in source order. The URL includes the generated ordinal and state slug. Keep exports in order to preserve links. Shared imports have no numeric prefix. The existing double-hyphen screen format remains supported.
