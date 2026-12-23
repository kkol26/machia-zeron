# Machia M1 local ProjectRoom

Start the fixture from `edge` with the edge dependencies installed. Use a new temporary state directory for each acceptance run. In PowerShell:

```powershell
$env:WRANGLER_SEND_METRICS = 'false'
$m1State = Join-Path ([System.IO.Path]::GetTempPath()) ('machia-m1-room-' + [guid]::NewGuid())
npx.cmd --no-install wrangler dev --local --config wrangler.m1-project-room.jsonc --ip 127.0.0.1 --port 27641 --persist-to $m1State
```

Wait for Wrangler to report that it is ready. For a reset, stop the process and run the same commands to allocate fresh storage. Preserve that directory only when testing server restart with existing room state. This config runs the actual SQLite-backed `ProjectRoom` with the existing `projectRoute`.

| Profile | Project | Token | Device |
| --- | --- | --- | --- |
| A | `org-1/proj-1` | `user-a@org-1` | `dev-a` |
| B | `org-1/proj-1` | `user-b@org-1` | `dev-b` |
| Isolation control | `org-1/proj-2` | `user-a@org-1` | `dev-a` |
| Same-org denial control | `org-1/proj-1` | `user-c@org-1` | `dev-c` |
| Wrong-org denial control | `org-1/proj-1` | `user-a@org-2` | `dev-a` |

The base URL is `http://127.0.0.1:27641`. HTTP calls use the `Authorization: Bearer <token>` header. The WebSocket URL uses `ws://127.0.0.1:27641/project-tasks/org-1/proj-1/ws?device=dev-a&token=user-a@org-1`. The usual chat2 hello, row replay, push and ACK frames apply.

Get stats using `GET /project-tasks/org-1/proj-1/stats` and verify `headSeq` and `rowCount` are zero at the start. To compact, send the board's raw Loro snapshot in `POST /project-tasks/org-1/proj-1/checkpoint?seqCovered=<seq>`, with the base64-encoded frontier bytes in `x-chat2-frontier`. The body must cover the stated sequence. A stale client can read the checkpoint sequence and frontier in the chat2 state, fetch the snapshot from the checkpoint URL, and then request subsequent rows.

Run the focused edge checks with `npm run test:workerd -- test/workerd/project-room.workerd.test.ts`.

## Before real sharing

M1 exercises fixture-only membership and existing org-scoped routing. M2 needs persistent project membership attached to authenticated identities, invite acceptance and revocation, and current authorization on every HTTP request, WebSocket admission, live frame and broadcast. Production currently trusts opaque board payloads. Before sharing real data, validate the published schema and permissible content at a trusted boundary, including checkpoints and retained history, and reject unverifiable uploads.

The project relay retains batch IDs and original sequences for the lifetime of the room to acknowledge replays after compaction. Existing rooms can backfill receipts for rows still present during upgrade. Plan retention together with the supported replay horizon before real sharing. Board rows, checkpoints and batch receipts carry no execution authority.
