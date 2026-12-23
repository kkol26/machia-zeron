import { env, runInDurableObject, SELF } from "cloudflare:test";
import { beforeEach, expect, it } from "vitest";
import { decodeFrame, encodeFrame, FRAME } from "../../src/chat-frames";

let projectId: string;
let root: string;
beforeEach(() => {
  projectId = `proj-${crypto.randomUUID()}`;
  root = `https://project-m2.test/project-tasks/org-1/${projectId}`;
});
const a = "user-a@org-1";
const b = "user-b@org-2";
const c = "user-c@org-1";
const request = (route: string, user?: string, body?: unknown, method = body === undefined ? "GET" : "POST") =>
  SELF.fetch(`${root}/${route}`, {
    method,
    headers: { ...(user && { authorization: `Bearer ${user}` }), "content-type": "application/json" },
    ...(body !== undefined && { body: JSON.stringify(body) }),
  });

const headers = (identity: string) => ({ authorization: `Bearer ${identity}` });
// The first allowlisted board_v1 card from the M1 workerd fixture.
const boardRow = Uint8Array.from(
  atob("bG9ybwAAAAAAAAAAAAAAAPy/4dQABIwBAAEAAQEQAQEAAAAAAAAAAQEAAAAAAAUBAAABAAYBBAEAAAIQBnRhc2stYQhib2FyZF92MQAOAQQCAQACAQACAQsCAQEARgVEeyJpZCI6InRhc2stYSIsInRpdGxlIjoiVXBkYXRlIGxvZ2luIiwic3RhdHVzIjoicXVldWVkIiwidmVyc2lvbiI6MX0="),
  byte => byte.charCodeAt(0),
);

async function invite(role: "member" | "communityContributor" = "member") {
  const created = await request("invites", a, { role, expiresInSeconds: 600 });
  expect(created.status).toBe(201);
  return (await created.json<{ token: string }>()).token;
}

async function push(user: string, batchId: string) {
  return SELF.fetch(`${root}/rows?device=device&batchId=${batchId}`, { method: "POST", headers: headers(user), body: boardRow });
}

async function connect(user: string) {
  const response = await SELF.fetch(`${root}/ws?device=device`, {
    headers: { ...headers(user), upgrade: "websocket" },
  });
  expect(response.status).toBe(101);
  const socket = response.webSocket!;
  socket.binaryType = "arraybuffer";
  const frames: number[] = [];
  const ready = new Promise<void>(resolve => {
    socket.addEventListener("message", event => {
      const frame = decodeFrame(new Uint8Array(event.data as ArrayBuffer));
      if (frame) frames.push(frame.type);
      if (frame?.type === FRAME.state) resolve();
    });
  });
  const closed = new Promise<CloseEvent>(resolve => socket.addEventListener("close", resolve, { once: true }));
  socket.accept();
  socket.send(encodeFrame(FRAME.hello, { device: "device", cursor: 0 }).slice().buffer);
  await ready;
  return { socket, closed, frames };
}

it("admits a cross-org invite once and denies an unrelated same-org user", async () => {
  expect((await request("initialize", a, {})).status).toBe(200);
  expect((await request("access", c)).status).toBe(403);
  expect((await request("stats", c)).status).toBe(403);
  expect((await request("stats")).status).toBe(401);
  const token = await invite();
  const accepted = await request("invite-accept", b, { token });
  expect(accepted.status).toBe(200);
  expect(await accepted.json()).toMatchObject({
    project: { orgId: "org-1", projectId },
    member: { userId: "user-b", orgId: "org-2", role: "member" },
  });
  expect((await request("invite-accept", c, { token })).status).toBe(410);
  expect((await request("stats", b)).status).toBe(200);
});

it("expires stored invitations and admits only one of two concurrent acceptances", async () => {
  expect((await request("initialize", a, {})).status).toBe(200);
  const expired = await invite();
  const rooms = env.MEMBERSHIP_TEST_ROOMS;
  const stub = rooms.get(rooms.idFromName(`proj1/org-1/${projectId}`));
  await runInDurableObject(stub, (_, state) => {
    const stored = state.storage.sql.exec<{ token_digest: string }>("SELECT token_digest FROM project_invites").one();
    expect(stored.token_digest).not.toBe(expired);
    state.storage.sql.exec("UPDATE project_invites SET expires_at = 0");
  });
  expect((await request("invite-accept", b, { token: expired })).status).toBe(410);
  const token = await invite();
  const two = await Promise.all([request("invite-accept", b, { token }), request("invite-accept", c, { token })]);
  expect(two.map(result => result.status).sort()).toEqual([200, 410]);
  const members = await request("members", a);
  const before = await members.json<{ members: unknown[] }>();
  expect(before.members).toHaveLength(2);
  await runInDurableObject(stub, (_, state) => state.abort("simulated eviction")).catch(() => {});
  expect(await (await request("members", a)).json()).toEqual(before);
  expect((await request("invite-accept", "third@org-3", { token })).status).toBe(410);
});

it("closes a connected member, denies replay and keeps older invites revoked", async () => {
  expect((await request("initialize", a, {})).status).toBe(200);
  const token = await invite();
  expect((await request("invite-accept", b, { token })).status).toBe(200);
  const staleInvite = await invite();
  const live = await connect(b);
  expect((await push(a, "publisher")).status).toBe(200);
  await expect.poll(() => live.frames.includes(FRAME.row)).toBe(true);
  const checkpoint = await SELF.fetch(`${root}/checkpoint?seqCovered=1`, {
    method: "POST", headers: { ...headers(a), "x-chat2-frontier": "AQEC" }, body: boardRow,
  });
  expect(checkpoint.status).toBe(200);
  const download = await request("checkpoint", b);
  expect(download.status).toBe(200);
  expect(new Uint8Array(await download.arrayBuffer())).toEqual(boardRow);
  expect((await push(b, "prior-batch")).status).toBe(200);
  expect((await request("member-revoke", a, { userId: "user-b" })).status).toBe(200);
  expect((await live.closed).code).toBe(1008);
  const delivered = live.frames.length;
  expect((await push(a, "after-revoke")).status).toBe(200);
  expect(live.frames).toHaveLength(delivered);
  expect((await push(b, "prior-batch")).status).toBe(403);
  expect((await push(b, "offline-edit")).status).toBe(403);
  for (const route of ["rows?after=0", "stats", "checkpoint", "access"]) {
    expect((await request(route, b)).status).toBe(403);
  }
  expect((await request("checkpoint", b, {})).status).toBe(403);
  expect((await SELF.fetch(`${root}/ws?device=device`, { headers: { ...headers(b), upgrade: "websocket" } })).status).toBe(403);
  expect((await request("invite-accept", b, { token: staleInvite })).status).toBe(410);
  expect((await request("invite-accept", b, { token: await invite() })).status).toBe(200);
});

it("disables fixture bootstrap and opaque checkpoint and row uploads in the main room class", async () => {
  root = root.replace("project-m2.test", "project-m2-production.test");
  expect((await request("initialize", a, {})).status).toBe(403);
  const rooms = env.MEMBERSHIP_PRODUCTION_ROOMS;
  const stub = rooms.get(rooms.idFromName(`proj1/org-1/${projectId}`));
  // Provision an owner directly for this test and exercise the production class.
  await runInDurableObject(stub, (_, state) => {
    state.storage.sql.exec("INSERT INTO project_members VALUES ('user-a', 'org-1', 'owner')");
  });
  expect((await request("access", a)).status).toBe(200);
  const row = await push(a, "opaque");
  expect(row.status).toBe(403);
  expect(await row.json()).toEqual({ error: "publication_disabled" });
  const checkpoint = await SELF.fetch(`${root}/checkpoint?seqCovered=0`, {
    method: "POST", headers: headers(a), body: boardRow,
  });
  expect(checkpoint.status).toBe(403);
  const live = await connect(a);
  live.socket.send(encodeFrame(FRAME.push, { batchId: "opaque-ws" }, boardRow).slice().buffer);
  await expect.poll(() => live.frames.includes(FRAME.error)).toBe(true);
  expect(await (await request("stats", a)).json()).toMatchObject({ headSeq: 0, rowCount: 0 });
  live.socket.close();
});

it("updates bounded presets and makes permission reductions effective on open sockets", async () => {
  expect((await request("initialize", a, {})).status).toBe(200);
  expect((await request("invite-accept", b, { token: await invite("communityContributor") })).status).toBe(200);
  const access = await (await request("access", b)).json<{ member: { permissions: Record<string, boolean> } }>();
  const permissions = access.member.permissions;
  expect(permissions).toMatchObject({ boardRead: true, boardWrite: false, sourceRead: false });
  expect((await push(b, "read-only")).status).toBe(403);
  expect((await request("roles", a, { role: "owner", permissions }, "PUT")).status).toBe(400);
  expect((await request("roles", a, { role: "communityContributor", permissions: { ...permissions, arbitrary: true } }, "PUT")).status).toBe(400);
  expect((await request("member-revoke", a, { userId: "user-a" })).status).toBe(403);
  expect((await request("roles", b, { role: "communityContributor", permissions }, "PUT")).status).toBe(403);
  expect((await request("roles", a, { role: "communityContributor", permissions: { ...permissions, boardWrite: true } }, "PUT")).status).toBe(200);
  expect((await push(b, "now-writeable")).status).toBe(200);
  const live = await connect(b);
  expect((await request("roles", a, { role: "communityContributor", permissions: { ...permissions, boardRead: false } }, "PUT")).status).toBe(200);
  expect((await live.closed).reason).toBe("project access revoked");
  expect((await request("access", b)).status).toBe(200);
  expect((await request("rows", b)).status).toBe(403);
});
