# 05 · Devices, execution and environments

[Delivery plan](machia-coordinated-development.md) · [Architecture](architecture.md) · [Decision register](decisions.md)

Requires 4.2 for shared dispatch. Extend crates/engine/src/keep_running.rs, managed.rs, device_stats.rs, cloud_client.rs, agent_accounts.rs, apps/zgx/src/windows_tray.rs, apps/zgx/ui/screens/settings/devices.luau, edge/src/device-room.ts and the existing crates/mobile, apps/android and apps/ios clients.

## 5.1 Keep working after close

Retain current keep-running default. Separate closing the window, tray quit, sleep, restart, offline and abrupt loss. Offer pause or eligible transfer on explicit quit. Persist checkpoints and show running, waiting and stale activity from desktop and mobile. Require device consent separately for sync, execution and interactive control.

**Prove** close the window during a run, reopen to the same attempt, then quit and transfer. Kill the source before acknowledgement and reconcile from the last synced state without two accepted owners.

## 5.2 Choose intelligence, compute and storage independently

Register capabilities, OS, tooling, project trust, isolation, load, power, readiness and costs. Configure authorised provider pools, contribution limits, reservations, revocation and personal usage reporting. Support existing local inference servers. Prefer requester capacity then authorised shared or enabled cloud capacity, otherwise wait. Respect provider delegation constraints. Never distribute a personal token as general device access. Allow opt-in contributed hardware with isolated accounts, containers or VMs appropriate to risk. Keep sensitive work on trusted hosts.

**Prove** dispatch a Windows build remotely with separate provider access. Under contention keep current tasks running, queue arrivals and offer alternatives unless machine policy decides. No owner priority. Withdraw a device and show recovery. Revoke a provider without exposing its credentials.

## 5.3 Prepare and move work

Use versioned environment definitions, approved setup, validation, native snapshot or image mechanisms, dependency caches and credential-free templates. On demand by default. Warm and predictive are optional. For authorised proactive preparation, stage a dependent environment without dispatching it. Transfer the workspace, verified base, instructions, evidence, remaining steps and safe session references. Resume natively or brief a new session explicitly. Switch automatically to an eligible fallback on unavailability unless configured otherwise. Proactive switching requires a rule.

**Prove** rebuild from definition on cache miss, invalidate an incompatible snapshot, resume on a second device and show any lost runtime state. A prepared dependent remains blocked. Meter compute and provider costs separately.

## 5.4 Control activity everywhere

Add tray, desktop and mobile pause, cancel and emergency stop. Fence new grants, propagate cancellation and show acknowledgements or unreachable hosts. Offer optional floating presence. Show active observation, recording, listening and control independently of normal notification preferences.

**Prove** stop across two hosts with one offline, reconnect and refuse stale writes. Display uncertain external effects until reconciled.
