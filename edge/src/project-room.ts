/**
 * ProjectRoom — org-scoped Durable Object per multiplayer project (`proj1/{orgId}/{projectId}`).
 *
 * Modeled on ChatRoom (`edge/src/chat-room.ts`): a dumb authenticated log relay
 * with zero `loro-wasm` imports. Any member authenticated to `orgId` can join
 * `/project-tasks/:orgId/:projectId/{ws,checkpoint,rows,stats}` to sync the
 * shared `project-tasks1` Loro CRDT document across teammates and devices.
 */
import { createBlobStore, type BlobStore } from "./blobs";
import { decodeFrame, encodeFrame, FRAME } from "./chat-frames";
import {
  appendRow,
  CHECKPOINT_BLOB,
  commitCheckpoint,
  ensureChatLog,
  FRONTIER_BLOB,
  getMeta,
  headSeq,
  logStats,
  MAX_ROW_BYTES,
  rowsAfter,
  setMeta,
} from "./chat-log";
import { AUTH_ORG_HEADER, AUTH_USER_HEADER, type Env } from "./env";
import { readCapped } from "./read-capped";

const MAX_FRAME_BYTES = MAX_ROW_BYTES + 8192;
const MAX_CHECKPOINT_BYTES = 16 * 1024 * 1024;
const PRESENCE_TTL_MS = 30_000;
const QUOTA_WINDOW_MS = 60_000;
const QUOTA_MAX_PUSHES = 300;
const QUOTA_MAX_BYTES = 8 * 1024 * 1024;

interface SocketState {
  userId: string;
  orgId: string;
  device: string;
  ready?: boolean;
}

interface QuotaWindow {
  since: number;
  pushes: number;
  bytes: number;
}

export class ProjectRoom implements DurableObject {
  private readonly ctx: DurableObjectState;
  private readonly blobs: BlobStore;
  private readonly presence = new Map<string, number>();
  private readonly quotas = new Map<string, QuotaWindow>();

  constructor(ctx: DurableObjectState, _env: Env) {
    this.ctx = ctx;
    ensureChatLog(ctx.storage.sql);
    this.blobs = createBlobStore(ctx.storage.sql);
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const userId = request.headers.get(AUTH_USER_HEADER);
    const orgId = request.headers.get(AUTH_ORG_HEADER);
    if (!userId || !orgId) return json({ error: "unauthenticated" }, 401);

    const sql = this.ctx.storage.sql;
    const boundOrg = getMeta(sql, "orgOwner");
    if (!boundOrg) setMeta(sql, "orgOwner", orgId);
    else if (boundOrg !== orgId) return json({ error: "forbidden" }, 403);

    if (url.pathname === "/ws") {
      if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") {
        return json({ error: "expected websocket" }, 426);
      }
      const device = url.searchParams.get("device") ?? "";
      const pair = new WebSocketPair();
      this.ctx.acceptWebSocket(pair[1]);
      const state: SocketState = { userId, orgId, device };
      pair[1].serializeAttachment(state);
      return new Response(null, { status: 101, webSocket: pair[0] });
    }

    if (url.pathname === "/checkpoint" && request.method === "POST") {
      const seqCovered = Number(url.searchParams.get("seqCovered") ?? "");
      if (!Number.isInteger(seqCovered) || seqCovered < 0) {
        return json({ error: "bad_seq_covered" }, 400);
      }
      const frontier = decodeBase64(request.headers.get("x-chat2-frontier") ?? "");
      if (frontier === undefined) return json({ error: "bad_frontier" }, 400);
      if (frontier.byteLength === 0 && seqCovered > 0) {
        return json({ error: "bad_frontier", message: "empty frontier on content checkpoint" }, 400);
      }
      const body = await readCapped(request, MAX_CHECKPOINT_BYTES);
      if (!body) return json({ error: "too_large" }, 413);
      const outcome = commitCheckpoint(sql, this.blobs, seqCovered, frontier, body, Date.now());
      if (!outcome.ok) return json({ error: outcome.error }, 409);
      return json({ ok: true, seqFloor: outcome.seqFloor, pruned: outcome.pruned });
    }

    if (url.pathname === "/checkpoint" && request.method === "GET") {
      const size = this.blobs.size(CHECKPOINT_BLOB);
      if (size === undefined) return json({ error: "not_found" }, 404);
      const range = parseRangeStart(request.headers.get("range"));
      if (range !== null && range >= size) {
        return new Response(null, { status: 416, headers: { "content-range": `bytes */${size}` } });
      }
      const headers = new Headers({
        "content-type": "application/octet-stream",
        "content-length": String(size - (range ?? 0)),
        "accept-ranges": "bytes",
        "x-chat2-checkpoint-seq": getMeta(sql, "checkpointSeq") ?? "0",
      });
      if (range !== null) {
        headers.set("content-range", `bytes ${range}-${size - 1}/${size}`);
      }
      const body = this.blobs
        .stream(CHECKPOINT_BLOB, range ?? 0)
        .pipeThrough(new FixedLengthStream(size - (range ?? 0)));
      return new Response(body, { status: range !== null ? 206 : 200, headers });
    }

    if (url.pathname === "/rows" && request.method === "GET") {
      const afterRaw = Number(url.searchParams.get("after") ?? "0");
      const after = Number.isInteger(afterRaw) && afterRaw >= 0 ? afterRaw : 0;
      const device = url.searchParams.get("device") ?? "";
      const exclude =
        url.searchParams.get("excludeOwn") === "1" && device !== "" ? device : undefined;
      const stats = logStats(sql);
      const frontier = this.blobs.get(FRONTIER_BLOB) ?? new Uint8Array(0);
      const frames: Uint8Array[] = [
        encodeFrame(
          FRAME.state,
          {
            headSeq: stats.headSeq,
            seqFloor: stats.seqFloor,
            checkpointSeq: stats.checkpointSeq,
            checkpointSize: stats.checkpointSize,
            rowCount: stats.rowCount,
            rowBytes: stats.rowBytes,
          },
          frontier
        ),
      ];
      for (const row of rowsAfter(sql, after, exclude)) {
        frames.push(
          encodeFrame(FRAME.row, { seq: row.seq, device: row.device, batchId: row.batchId }, row.bytes)
        );
      }
      frames.push(encodeFrame(FRAME.rowsDone, { headSeq: headSeq(sql) }));
      const total = frames.reduce((n, f) => n + 4 + f.length, 0);
      const body = new Uint8Array(total);
      const view = new DataView(body.buffer);
      let off = 0;
      for (const f of frames) {
        view.setUint32(off, f.length, true);
        body.set(f, off + 4);
        off += 4 + f.length;
      }
      return new Response(body, { headers: { "content-type": "application/octet-stream" } });
    }

    if (url.pathname === "/rows" && request.method === "POST") {
      const device = url.searchParams.get("device") ?? "";
      const batchId = url.searchParams.get("batchId") ?? "";
      if (batchId === "" || batchId.length > 128) {
        return json({ error: "bad_push" }, 400);
      }
      const payload = new Uint8Array(await request.arrayBuffer());
      if (!this.admitQuota(device, payload.byteLength)) {
        return json({ error: "quota" }, 429);
      }
      const outcome = appendRow(sql, device, batchId, payload, Date.now());
      if (!outcome.ok) {
        return json({ error: outcome.error }, outcome.error === "too_large" ? 413 : 400);
      }
      if (!outcome.dup) {
        for (const socket of this.ctx.getWebSockets()) {
          const s = socket.deserializeAttachment() as SocketState | null;
          if (!s?.ready) continue;
          send(socket, FRAME.row, { seq: outcome.seq, device, batchId }, payload);
        }
      }
      return json({ batchId, seq: outcome.seq, dup: outcome.dup });
    }

    if (url.pathname === "/stats" && request.method === "GET") {
      this.sweepPresence();
      return json({
        ...logStats(sql),
        orgOwner: boundOrg,
        connectedSockets: this.ctx.getWebSockets().length,
        presence: Object.fromEntries(this.presence),
      });
    }

    return json({ error: "not_found" }, 404);
  }

  async webSocketMessage(ws: WebSocket, message: ArrayBuffer | string): Promise<void> {
    if (typeof message === "string") {
      ws.close(1003, "binary frames only");
      return;
    }
    if (message.byteLength > MAX_FRAME_BYTES) {
      ws.close(1009, "frame too large");
      return;
    }
    const frame = decodeFrame(new Uint8Array(message));
    if (!frame) {
      send(ws, FRAME.error, { code: "bad_frame", message: "malformed frame" });
      return;
    }
    const state = ws.deserializeAttachment() as SocketState;
    switch (frame.type) {
      case FRAME.hello:
        this.handleHello(ws, state, frame.header);
        return;
      case FRAME.rowsReq:
        this.handleRowsReq(ws, state, frame.header);
        return;
      case FRAME.push:
        this.handlePush(ws, state, frame.header, frame.payload);
        return;
      case FRAME.presence:
        this.handlePresence(ws, state, frame.header, frame.payload);
        return;
      case FRAME.probe:
        send(ws, FRAME.probeOk, { headSeq: headSeq(this.ctx.storage.sql) });
        return;
      default:
        send(ws, FRAME.error, { code: "bad_frame", message: `unexpected type ${frame.type}` });
    }
  }

  async webSocketClose(): Promise<void> {}
  async webSocketError(): Promise<void> {}

  private handleHello(ws: WebSocket, state: SocketState, header: Record<string, unknown>): void {
    if (typeof header.device === "string" && header.device.length > 0) {
      state.device = header.device;
    }
    state.ready = true;
    ws.serializeAttachment(state);
    const sql = this.ctx.storage.sql;
    const stats = logStats(sql);
    const frontier = this.blobs.get(FRONTIER_BLOB) ?? new Uint8Array(0);
    send(
      ws,
      FRAME.state,
      {
        headSeq: stats.headSeq,
        seqFloor: stats.seqFloor,
        checkpointSeq: stats.checkpointSeq,
        checkpointSize: stats.checkpointSize,
        rowCount: stats.rowCount,
        rowBytes: stats.rowBytes,
      },
      frontier
    );
  }

  private handleRowsReq(ws: WebSocket, state: SocketState, header: Record<string, unknown>): void {
    if (!state.ready) {
      send(ws, FRAME.error, { code: "hello_first", message: "rows before hello" });
      return;
    }
    const after = typeof header.after === "number" && header.after >= 0 ? header.after : 0;
    const exclude = header.excludeOwn === true ? state.device : undefined;
    const sql = this.ctx.storage.sql;
    for (const row of rowsAfter(sql, after, exclude)) {
      send(ws, FRAME.row, { seq: row.seq, device: row.device, batchId: row.batchId }, row.bytes);
    }
    send(ws, FRAME.rowsDone, { headSeq: headSeq(sql) });
  }

  private handlePush(
    ws: WebSocket,
    state: SocketState,
    header: Record<string, unknown>,
    payload: Uint8Array
  ): void {
    const batchId = typeof header.batchId === "string" ? header.batchId : "";
    if (!state.ready || batchId === "" || batchId.length > 128) {
      send(ws, FRAME.error, { code: "bad_push", message: "hello first / malformed push", batchId });
      return;
    }
    if (!this.admitQuota(state.device, payload.byteLength)) {
      send(ws, FRAME.error, { code: "quota", message: "per-device push quota exceeded", batchId });
      return;
    }
    const outcome = appendRow(this.ctx.storage.sql, state.device, batchId, payload, Date.now());
    if (!outcome.ok) {
      send(ws, FRAME.error, { code: outcome.error, message: `push rejected: ${outcome.error}`, batchId });
      return;
    }
    if (!outcome.dup) {
      for (const socket of this.ctx.getWebSockets()) {
        if (socket === ws) continue;
        const peer = socket.deserializeAttachment() as SocketState | null;
        if (!peer?.ready) continue;
        send(socket, FRAME.row, { seq: outcome.seq, device: state.device, batchId }, payload);
      }
    }
    send(ws, FRAME.ack, { batchId, seq: outcome.seq, dup: outcome.dup });
  }

  private handlePresence(
    ws: WebSocket,
    state: SocketState,
    header: Record<string, unknown>,
    payload: Uint8Array
  ): void {
    if (!state.ready || state.device === "") return;
    const at = typeof header.at === "number" ? header.at : Date.now();
    this.presence.set(state.device, at);
    this.sweepPresence();
    for (const socket of this.ctx.getWebSockets()) {
      if (socket === ws) continue;
      const peer = socket.deserializeAttachment() as SocketState | null;
      if (!peer?.ready) continue;
      send(socket, FRAME.presence, { device: state.device, userId: state.userId, at }, payload);
    }
  }

  private sweepPresence(): void {
    const horizon = Date.now() - PRESENCE_TTL_MS;
    for (const [device, at] of this.presence) {
      if (at < horizon) this.presence.delete(device);
    }
  }

  private admitQuota(device: string, bytes: number): boolean {
    const now = Date.now();
    const key = device === "" ? "(unknown)" : device;
    let window = this.quotas.get(key);
    if (!window || now - window.since > QUOTA_WINDOW_MS) {
      window = { since: now, pushes: 0, bytes: 0 };
      this.quotas.set(key, window);
    }
    window.pushes += 1;
    window.bytes += bytes;
    return window.pushes <= QUOTA_MAX_PUSHES && window.bytes <= QUOTA_MAX_BYTES;
  }
}

function send(
  ws: WebSocket,
  type: number,
  header: Record<string, unknown>,
  payload?: Uint8Array
): void {
  try {
    ws.send(encodeFrame(type, header, payload));
  } catch {
    /* closing */
  }
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" },
  });
}

function decodeBase64(b64: string): Uint8Array | undefined {
  try {
    const bin = atob(b64);
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
  } catch {
    return undefined;
  }
}

function parseRangeStart(header: string | null): number | null {
  if (!header) return null;
  const m = /^bytes=(\d+)-$/.exec(header.trim());
  if (!m) return null;
  const n = Number(m[1]);
  return Number.isSafeInteger(n) && n >= 0 ? n : null;
}
