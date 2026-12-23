import { env, runInDurableObject, SELF } from "cloudflare:test";
import { expect, it } from "vitest";
import { decodeFrame, encodeFrame, FRAME, type Frame } from "../../src/chat-frames";

const a = "user-a@org-1";
const b = "user-b@org-1";
const bytes = (encoded: string) => Uint8Array.from(atob(encoded), byte => byte.charCodeAt(0));
// Loro 1.17 exports from fresh docs (peer 1 and peer 2, timestamp zero).
// Each has one board_v1 map entry containing the JSON string for its queued card.
// task-a: Update login, version 1. task-b: Update logout, version 1.
const updateA = bytes("bG9ybwAAAAAAAAAAAAAAAPy/4dQABIwBAAEAAQEQAQEAAAAAAAAAAQEAAAAAAAUBAAABAAYBBAEAAAIQBnRhc2stYQhib2FyZF92MQAOAQQCAQACAQACAQsCAQEARgVEeyJpZCI6InRhc2stYSIsInRpdGxlIjoiVXBkYXRlIGxvZ2luIiwic3RhdHVzIjoicXVldWVkIiwidmVyc2lvbiI6MX0=");
const snapshotA = bytes("bG9ybwAAAAAAAAAAAAAAAO21OWQAA9AAAABMT1JPAAABAAEBEAEBAAAAAAAAAAEBAAAAAAAFAQAAAQAGAQQBAAACEAZ0YXNrLWEIYm9hcmRfdjEADgEEAgEAAgEAAgELAgEBAEYFRHsiaWQiOiJ0YXNrLWEiLCJ0aXRsZSI6IlVwZGF0ZSBsb2dpbiIsInN0YXR1cyI6InF1ZXVlZCIsInZlcnNpb24iOjF9AAIAZnIBAQAAAgB2dgEBAgAAjACUAAMAywpHgwEAAAAFAAAADAAAAAAAAAAAAQAAAAAAAgB2dpYo1YetAAAAkwAAAExPUk8AAAEAAQZ0YXNrLWEERHsiaWQiOiJ0YXNrLWEiLCJ0aXRsZSI6IlVwZGF0ZSBsb2dpbiIsInN0YXR1cyI6InF1ZXVlZCIsInZlcnNpb24iOjF9AAEBAAAAAAAAAAAAAAABABnOKHIBAAAABQAAAAoAgAhib2FyZF92MQAKAIAIYm9hcmRfdjEraWmfagAAAAAAAAA=");
const updateB = bytes("bG9ybwAAAAAAAAAAAAAAAHHfzWkABI0BAAEAAQEQAQIAAAAAAAAAAQEAAAAAAAUBAAABAAYBBAEAAAIQBnRhc2stYghib2FyZF92MQAOAQQCAQACAQACAQsCAQEARwVFeyJpZCI6InRhc2stYiIsInRpdGxlIjoiVXBkYXRlIGxvZ291dCIsInN0YXR1cyI6InF1ZXVlZCIsInZlcnNpb24iOjF9");
const roomRequest = (route: string, token?: string, init?: RequestInit, project = "proj-1") => {
  const headers = new Headers(init?.headers);
  if (token) headers.set("authorization", `Bearer ${token}`);
  return SELF.fetch(`https://project.test/project-tasks/org-1/${project}/${route}`, { ...init, headers });
};

async function connect(device: string, token: string, cursor = 0) {
  const response = await roomRequest(
    `ws?device=${device}&token=${token}`, undefined, { headers: { upgrade: "websocket" } }
  );
  expect(response.status).toBe(101);
  const socket = response.webSocket!;
  socket.binaryType = "arraybuffer";
  const frames: Frame[] = [];
  let wake: (() => void) | undefined;
  socket.addEventListener("message", event => {
    const frame = decodeFrame(new Uint8Array(event.data as ArrayBuffer));
    if (frame) frames.push(frame);
    wake?.();
  });
  socket.accept();
  const next = async () => {
    while (!frames.length) await new Promise<void>(resolve => { wake = resolve; });
    return frames.shift()!;
  };
  const send = (type: Frame["type"], header: Record<string, unknown>, payload?: Uint8Array) => {
    socket.send(encodeFrame(type, header, payload).slice().buffer);
  };
  send(FRAME.hello, { device, cursor });
  const state = await next();
  expect(state.type).toBe(FRAME.state);
  return { socket, next, send, state };
}

async function readRows(response: Response) {
  expect(response.status).toBe(200);
  const body = await response.arrayBuffer();
  const view = new DataView(body);
  const frames: Frame[] = [];
  for (let offset = 0; offset < body.byteLength;) {
    const size = view.getUint32(offset, true);
    offset += 4;
    const frame = decodeFrame(new Uint8Array(body, offset, size));
    expect(frame).toBeDefined();
    frames.push(frame!);
    offset += size;
  }
  return frames;
}

it("replays the original ACK after compaction and delivers independent edits in sequence", async () => {
  const first = await connect("dev-a", a);
  const peer = await connect("dev-b", b);
  first.send(FRAME.push, { batchId: "batch-a" }, updateA);
  expect(await peer.next()).toMatchObject({
    type: FRAME.row, header: { seq: 1, device: "dev-a", batchId: "batch-a" }, payload: updateA,
  });
  // Pretend dev-a lost the ACK. The peer saw the row, but dev-a never reads the ACK.
  first.socket.close();
  peer.socket.close();

  const checkpoint = await roomRequest("checkpoint?seqCovered=1", a, {
    method: "POST", headers: { "x-chat2-frontier": "AQ==" }, body: snapshotA,
  });
  expect(await checkpoint.json()).toEqual({ ok: true, seqFloor: 1, pruned: 1 });
  const stale = await readRows(await roomRequest("rows?after=0&device=dev-b", b));
  expect(stale.map(frame => frame.type)).toEqual([FRAME.state, FRAME.rowsDone]);
  expect(stale[0]!.header).toMatchObject({ headSeq: 1, seqFloor: 1, checkpointSeq: 1, rowCount: 0 });
  expect(stale[0]!.payload).toEqual(bytes("AQ=="));
  const recovered = await roomRequest("checkpoint", b);
  expect(recovered.headers.get("x-chat2-checkpoint-seq")).toBe("1");
  expect(new Uint8Array(await recovered.arrayBuffer())).toEqual(snapshotA);
  const room = env.PROJECT_ROOMS.get(env.PROJECT_ROOMS.idFromName("proj1/org-1/proj-1"));
  await runInDurableObject(room, (_instance, state) => state.abort("simulated eviction")).catch(() => {});

  const restarted = await connect("dev-a", a);
  try {
    expect(restarted.state.header).toMatchObject({ headSeq: 1, seqFloor: 1 });
    restarted.send(FRAME.push, { batchId: "batch-a" }, updateA);
    expect(await restarted.next()).toMatchObject({
      type: FRAME.ack, header: { batchId: "batch-a", seq: 1, dup: true },
    });
    const pending = () => roomRequest("rows?device=dev-b&batchId=batch-b", b, {
      method: "POST", body: updateB,
    });
    // HTTP fallback delivers the independent card and a replay only acknowledges.
    const posted = await pending();
    expect(await posted.json()).toEqual({ batchId: "batch-b", seq: 2, dup: false });
    expect(await restarted.next()).toMatchObject({
      type: FRAME.row, header: { seq: 2, device: "dev-b", batchId: "batch-b" }, payload: updateB,
    });
    expect(await (await pending()).json()).toEqual({ batchId: "batch-b", seq: 2, dup: true });
    restarted.send(FRAME.push, { batchId: "batch-c" }, updateA);
    expect(await restarted.next()).toMatchObject({ type: FRAME.ack, header: { seq: 3, dup: false } });
    restarted.send(FRAME.rowsReq, { after: 1 });
    for (const seq of [2, 3]) {
      expect(await restarted.next()).toMatchObject({ type: FRAME.row, header: { seq } });
    }
    expect(await restarted.next()).toMatchObject({ type: FRAME.rowsDone, header: { headSeq: 3 } });
    const replay = await readRows(await roomRequest("rows?after=1&device=dev-b&excludeOwn=1", b));
    expect(replay.map(frame => frame.type)).toEqual([FRAME.state, FRAME.row, FRAME.rowsDone]);
    expect(replay[1]!.header).toEqual({ seq: 3, device: "dev-a", batchId: "batch-c" });
  } finally {
    restarted.socket.close();
  }
});

it("keeps the room isolated and keeps queued board cards outside grant authority", async () => {
  const isolated = await readRows(await roomRequest("rows", a, undefined, "proj-2"));
  expect(isolated.map(frame => frame.type)).toEqual([FRAME.state, FRAME.rowsDone]);
  expect(isolated[0]!.header).toMatchObject({ headSeq: 0, rowCount: 0 });
  const room = env.PROJECT_ROOMS.get(env.PROJECT_ROOMS.idFromName("proj1/org-1/proj-2"));
  const storageBoundary = () => runInDurableObject(room, (_instance, { storage }) => ({
    tables: storage.sql.exec("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name").toArray(),
    metadata: storage.sql.exec("SELECT key, value FROM meta ORDER BY key").toArray(),
  }));
  const before = await storageBoundary();
  const response = await roomRequest("rows?device=dev-a&batchId=queued", a, {
    method: "POST", body: updateA,
  }, "proj-2");
  expect(await response.json()).toEqual({ batchId: "queued", seq: 1, dup: false });
  expect((await roomRequest("grants", a, { method: "POST", body: updateA }, "proj-2")).status).toBe(404);
  expect(await storageBoundary()).toEqual(before);
  expect(before.tables.map(({ name }) => name)).toEqual(["blobs", "meta", "project_batch_receipts", "rows"]);
});

it("denies every room path to unauthenticated, wrong-org and fixture non-member identities", async () => {
  for (const [token, status] of [[undefined, 401], ["user-a@org-2", 403], ["user-c@org-1", 403]] as const) {
    for (const [route, init] of [
      ["ws", { headers: { upgrade: "websocket" } }],
      ["rows", {}],
      ["rows?device=dev-a&batchId=unauthorised", { method: "POST", body: updateA }],
      ["stats", {}],
      ["checkpoint", {}],
      ["checkpoint?seqCovered=0", { method: "POST", body: snapshotA }],
    ] as const) {
      expect((await roomRequest(route, token, init)).status).toBe(status);
    }
  }
  const repeatedSlash = await SELF.fetch("https://project.test/project-tasks//org-1/proj-1/rows", {
    headers: { authorization: "Bearer user-c@org-1" },
  });
  expect(repeatedSlash.status).toBe(403);
});
