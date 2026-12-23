# Machia M2 local project membership

Start from `edge` with its dependencies installed. The fixture stores each project's members, role presets, invite digests, and membership revision in the real ProjectRoom SQLite database. It uses disposable accounts and loopback traffic.

```powershell
$env:WRANGLER_SEND_METRICS = 'false'
$m2State = Join-Path ([System.IO.Path]::GetTempPath()) ('machia-m2-room-' + [guid]::NewGuid())
node .\node_modules\wrangler\bin\wrangler.js dev --local --config wrangler.m2-project-room.jsonc --ip 127.0.0.1 --port 27643 --persist-to $m2State
```

Stop the server and allocate a new state directory for a fresh fixture. Reuse the directory when checking persistence across a restart. Other project IDs in the same fixture namespace have independent storage.

| Profile | Bearer | Device |
| --- | --- | --- |
| Owner | `user-a@org-1` | `dev-a` |
| Invitee | `user-b@org-2` | `dev-b` |
| Same-org outsider | `user-c@org-1` | `dev-c` |

The fixture base path is `http://127.0.0.1:27643/project-tasks/org-1/proj-1`. Use `Authorization: Bearer <token>` for HTTP. Use the existing WebSocket query parameters `device` and `token`. The home organization in the URL identifies the room. Requests and live delivery use the authenticated account's current project membership.

## HTTP examples

```typescript
type EditableRole = "member" | "communityContributor"
type Role = "owner" | EditableRole
type Permissions = {
  boardRead: boolean; boardWrite: boolean; pathsRead: boolean; sourceRead: boolean
  inviteManage: boolean; decisionWrite: boolean; executionRequest: boolean
  integrationRequest: boolean; spend: boolean
}
type Member = { userId: string; orgId: string | null; role: Role; permissions: Permissions }
type Access = {
  project: { orgId: string; projectId: string }
  revision: number
  member: Member
  roles: { role: Role; permissions: Permissions }[]
}
type Invite = { token: string; role: EditableRole; expiresAt: number }
type ErrorBody = { error: string }
```

| Request | Body example | Success |
| --- | --- | --- |
| `POST /initialize` | None or `{}` | 200 `Access`, fixture Owner bootstrap |
| `GET /access` | None | 200 `Access` for the caller |
| `GET /members` | None | 200 `{ members: Member[], revision: number }`, Owner only |
| `POST /invites` | `{"role":"member","expiresInSeconds":600}` | 201 `Invite` |
| `POST /invite-accept` | `{"token":"<returned token>"}` | 200 `Access` for the accepting account |
| `PUT /roles` | `{ role: EditableRole, permissions: Permissions }` | 200 `Access`, Owner only |
| `POST /member-revoke` | `{"userId":"user-b"}` | 200 `{ ok: true, revision: number }`, Owner only |

The member preset initially has board read and write. Community Contributor starts with board read only. All nine permission booleans are required for updates. Owner's preset is fixed. Delegating a preset through an invite requires `inviteManage` and every permission in the selected preset. Invite expiry accepts 60–86400 seconds and returns a Unix millisecond timestamp. The authenticated recipient consumes an invite once. An invite predating a user's revocation cannot restore their membership.

Invalid request values return 400, unauthenticated requests return 401, and insufficient permissions return 403. Invalid, expired or consumed invitations return 410 `{"error":"invite_unavailable"}`. Reacceptance with a different live invitation while already enrolled returns 409 `{"error":"already_member"}`. WebSocket revocation closes the connection with code 1008 and reason `project access revoked`.

## Demonstration

1. Initialize as Owner, check the same-org outsider receives 403 from `/access`, `/rows`, and the WebSocket upgrade, then create an invite.
2. Accept as the invitee from `org-2`. Confirm the returned role and checkout-independent project ID. Repeat the same invitation and confirm 410.
3. Connect both Rust clients using the existing ProjectRoom transport. Publish a `board_v1` card and confirm live delivery. Inspect decoded rows, checkpoints and replica outboxes against the permitted fields.
4. Revoke the invitee while connected. Expect the socket to close, all board reads and writes to return 403, and the same previously accepted batch ID to be denied on offline replay. The Owner can continue reading and publishing.

```powershell
npm.cmd run typecheck
npm.cmd run test:unit -- src/project-room.test.ts
npm.cmd run test:workerd -- test/workerd/project-membership.workerd.test.ts test/workerd/project-room.workerd.test.ts --maxWorkers=2
```

From the repository root, run the joint test once per fresh room. Set `MACHIA_M2_PROJECT` to a new project ID to repeat the test on the same fixture server.

```powershell
$env:ZERON_PROJECT_SHARING = '1'
$env:MACHIA_M2_ROOM_URL = 'http://127.0.0.1:27643'
cargo test --locked -p zeron-engine --lib project_sharing -- --include-ignored --nocapture
$env:MACHIA_WAVES_ROOM_URL = $env:MACHIA_M2_ROOM_URL
cargo test --locked -p zeron-engine --test multiplayer_waves_live -- --ignored
```

The binding test uses a temporary Git checkout and a separate room. It checks initial sync, grant contention, takeover, publication of a tracked edit, exclusion of a private file and unlinking. The waves test pulls the room twice and reopens the local store to check receipt persistence and decision versions.

Shared dispatch defaults to off. Once enabled, the runner claims a personal grant for the task on the main track and renews it during execution. A disconnected binding keeps queued work waiting. Imported cards remain separate from executable tasks. A receipt observed in another client's room can appear in integration queries, but local dependency release still requires target verification.

The desktop checks use `cargo check --locked --manifest-path apps/zgx/Cargo.toml` from the repository root and `zgx test ui 'the project settings'` from `apps/zgx`.

The joint run passed all three selected Rust tests on the M1 working tree at `3986c5c` with M2 applied. The live test decoded the relayed row and downloaded checkpoint, checked the acknowledged outbox, and verified that revocation closed an open socket with code 1008, denied an offline edit, and cleared the revoked replica. The sign-out control cleared the owner's cached cards. The focused edge runs passed four unit tests and eight workerd tests. The desktop settings harness passed three tests, including opening Sharing for the selected checkout with a stubbed host.

The full edge unit run passed 300 of 311 tests. The 11 shell-dependent failures reproduced on Windows at clean HEAD during M1. The full workerd run passed 440 of 442 tests, with both failures in the organization invitations suite. The ordering failure also reproduced on clean HEAD.

The main worker disables fixture bootstrap and opaque board publication through HTTP and WebSockets. The local fixture allows synthetic Loro payloads so Rust clients can exercise access and revocation. Real sharing needs a trusted project provisioning path and validation of permissible upload content, checkpoints and retained history. Project membership and preset flags provide no execution grants.
