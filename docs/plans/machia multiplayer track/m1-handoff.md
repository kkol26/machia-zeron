# Machia multiplayer M1 handoff

The test baseline is commit `3986c5c54b16f8444f2a7ae4cccda9aae281b8ea` with the existing workspace changes and the A1 and B1 changes applied together. Production board attachment and shared execution remain disabled.

## Reproduce

Start a fresh loopback room from the [ProjectRoom fixture guide](../../../edge/test/project-room-fixture.md). The live test uses `org-1/proj-1`, the two fixture identities, and separate temporary Rust profile databases. Use a fresh room for each run.

From the repository root in PowerShell:

```powershell
$env:MACHIA_M1_ROOM_URL = 'http://127.0.0.1:27641'
cargo test --locked -p zeron-sync --test project_board_live -- --ignored --nocapture
cargo test --locked -p zeron-engine --lib -- project_tasks task_runner task_manager
cargo test --locked -p zeron-sync --features mock-server
```

From `edge`:

```powershell
npm run typecheck
npm run test:unit
npm run test:workerd
```

The recorded run used the same fixture on port `27642` with a new state directory and `MACHIA_M1_ROOM_URL=http://127.0.0.1:27642`.

## Evidence

- The [live Rust test](../../../crates/sync/tests/project_board_live.rs) passed 1/1 in 0.44 seconds. Two WebSocket clients exchanged the original card. B then reopened its local database with an independent edit, used HTTP to recover after compaction and lost the acknowledgement for its accepted batch. After a second compaction and restart, B replayed the identical batch ID and bytes. Both outboxes emptied and both profiles converged on two cards at cursor 3. The compaction snapshot downloaded from the room contained exactly the three permitted `board_v1` operations.
- Live stats reported head, sequence floor and checkpoint at 3, zero retained rows, and head 0 in the separate project. The same-org outsider and wrong-org identity received HTTP 403. The unauthenticated control received HTTP 401.
- The [engine isolation test](../../../crates/engine/src/task_runner.rs) seeds a private prompt, a private token and an absolute checkout path in the local task document. It decodes the published Loro payload and compares the entire projection to the four permitted fields. It checks the task event stream, recovery scans, direct claim and retry, dependency blocking, task and worker state, and Git status. A separate local-only project runs a mock worker through the scheduler and records a passed attempt and completed session.
- The [Rust board tests](../../../crates/sync/tests/project_board.rs) cover two-client delivery, conflict detection and explicit versioned retry, and rejection of a private field in retained history. All 3 passed. The full feature-enabled sync run passed 161 tests and ignored 13 live tests. The engine run passed all 16 selected tests.
- The featureless `cargo test --locked -p zeron-sync` is blocked by the existing integration targets that import the feature-gated `registry::mock_server`. The `mock-server` feature selects the full runnable suite.
- Edge typecheck passed. Focused ProjectRoom unit and workerd each passed 3/3. The full unit run passed 299/310, with all 11 Windows shell failures reproduced on clean HEAD. Full workerd passed 432/437 by default and 434/437 on retry with `--maxWorkers=2`. Clean HEAD reproduced chat relay and device nudge failures with the same worker limit. The public-card rate-limit test passed on its focused retry.
- The first live Rust run checked the checkpoint counter before B's HTTP pull finished. The retry waits for B's checkpoint and converged view before restarting it, and uses fresh room storage.

M2 still needs persistent authorization and trusted validation of uploaded content, checkpoint snapshots, and retained history. The fixture only uses synthetic identities and room membership.
