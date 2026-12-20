# 08 · Programmable interface and reusable environments

[Delivery plan](machia-coordinated-development.md) · [Architecture](architecture.md) · [Decision register](decisions.md)

Build on 2.1–2.4. Reuse apps/zgx/ui/ds, screens/shell/library.luau, screens/shell/sidebar.luau, screens/plugins, apps/zgx/src/plugins and crates/plugin-guard. Keep the default Luau interface available.

## 8.1 Save a generated interface

Compose typed tables, forms, graphs, comparisons, timeline, layout and action primitives over live data. Keep instructions as text. Offer contextual pin, save, share, location and scope controls. Separate visibility from project, selected-project, account, device and session scope. Shared means discoverable in the library. Project defaults require permission. Existing settings must support natural language and visual edits in both directions. A custom toggle needs enforceable behaviour.

**Prove** save a dependency table as a private project view, publish a copy, duplicate it and create a release-freeze setting. Leaving the project removes its contributions. Sharing grants no extra access.

## 8.2 Replace a surface without losing the original

Support contribution, modification and replacement across navigation, task cards, editor, layout, cursor, toolbars, commands and settings. Provide permissioned project APIs, bindings, events, preview, executable tools and isolated extensions. Resolve incompatible contributions with a decision. Preserve built-ins beneath replacements. Support version rollback, disable, uninstall, reset and safe startup independent of extensions.

**Prove** build a quest editor over real fixture data, preview and share it, change the data schema and flag affected tools. Replace the sidebar while another extension contributes to it. Recover from a crashing extension.

## 8.3 Package a project into a template

Store code-dependent shared definitions alongside source where appropriate, app-managed policies and library metadata separately, personal overrides privately and machine bindings locally. Define version references and precedence per asset. Export starter code, skills, workflows, tools, views, architecture guidance, optional rules, setup definitions and onboarding after review. Exclude credentials, private history and live assignments. Support personal, team and organisation sharing, optional upstream proposals and explicitly managed inheritance.

**Prove** initialise a second project from a template on another machine. Preview an upstream change against local edits without replacing local code. Publish no private data. Keep marketplace distribution a later option.
