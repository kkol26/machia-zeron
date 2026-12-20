# Machia settings navigation

## Global Settings

- **App** — General, Appearance, Activity, Notifications, Voice, Shortcuts, Appshots, About
- **Agents** — Providers, Devices, Autonomy, MCP, Browsing, History, Archived, Cloud
- **Code** — Projects, Files, Tasks, Git
- **Customize** — Plugins, Themes, Templates
- **Account** — Profile, Members, Billing

Cloud and Billing remain conditional on account availability. Commit credit moved from General to Git. Projects remains the directory of projects and their devices. Files contains editor and file tree defaults.

## Project Settings

- **Project** — General, Context
- **Code** — Tasks, Git
- **Tools** — Bots, Workflows, Documents, Commands, Sources
- **Team** — Members, Sharing when project-level sharing is supported

The project toolbar contains **New chat**, **Task board**, and **Settings**. Archived chats and Usage have their own pages in Project Settings. General contains inline name editing, the icon picker, the local folder reveal action, and device details. Context edits guidance for task planning and review. The project Git page shows the connected repository, delivery preference, and pull-request entry points.

## Tasks

- Planning
- Queue
- Autonomy at project scope
- Workspace
- Stages
- Review
- Completed tasks

**Workflows** are reusable processes such as bug triage and stay in the project Tools menu. **Stages** in Tasks configures how an individual task runs through implementation and checks.

## Defaults

- **Code → Tasks → Workspace** selects Current checkout or Isolated workspace. Worktree paths and setup stay internal. Parallel implementations and plans with multiple editing stages use isolation.
- **Code → Git → Delivery** selects Direct commit or Merge from a branch. Delivery is local and requires approval of the verified candidate.
- **Agents → Autonomy** sets the global access mode for task implementers. Project Tasks can override it. Each selected harness must support the mode.
- Workspace, Git delivery, and implementer access can inherit or be set independently. New settings default to isolated edits, direct delivery, and the existing implementer access mode.
