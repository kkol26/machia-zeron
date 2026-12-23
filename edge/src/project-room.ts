/**
 * ProjectRoom — org-scoped Durable Object per multiplayer project (`proj1/{orgId}/{projectId}`).
 *
 * The URL identifies the room. Project membership controls room access.
 * Opaque board publications are enabled only in the disposable fixtures.
 */
import { createBlobStore, type BlobStore } from "./blobs";
import { decodeFrame, encodeFrame, FRAME, type FrameType } from "./chat-frames";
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
  type AppendOutcome,
} from "./chat-log";
import { AUTH_ORG_HEADER, AUTH_USER_HEADER, type Env } from "./env";
import { ProjectActivity } from "./project-activity";
import { ProjectCheckpoints } from "./project-checkpoints";
import { ProjectDecisions } from "./project-decisions";
import { ProjectGrants } from "./project-grants";
import { ProjectMembership, type ProjectPermission } from "./project-membership";
import { ProjectReceipts } from "./project-receipts";
import { ProjectRollout } from "./project-rollout";
import { PROJECT_ID_HEADER, PROJECT_ORG_HEADER } from "./project-route";
import { ProjectSymbols } from "./project-symbols";
import { readCapped } from "./read-capped";

const MAX_FRAME_BYTES = MAX_ROW_BYTES + 8192;
const MAX_CHECKPOINT_BYTES = 16 * 1024 * 1024;
const PRESENCE_TTL_MS = 30_000;
const QUOTA_WINDOW_MS = 60_000;
const QUOTA_MAX_PUSHES = 300;
const QUOTA_MAX_BYTES = 8 * 1024 * 1024;

interface SocketState {
  userId: string;
  device: string;
  ready?: boolean;
  revoked?: boolean;
}

interface QuotaWindow {
  since: number;
  pushes: number;
  bytes: number;
}

export class ProjectRoom implements DurableObject {
  private readonly ctx: DurableObjectState;
  private readonly blobs: BlobStore;
  private readonly membership: ProjectMembership;
  private readonly activity: ProjectActivity;
  private readonly decisions: ProjectDecisions;
  private readonly grants: ProjectGrants;
  private readonly checkpoints: ProjectCheckpoints;
  private readonly symbols: ProjectSymbols;
  private readonly receipts: ProjectReceipts;
  private readonly rollout: ProjectRollout;
  private readonly presence = new Map<string, number>();
  private readonly quotas = new Map<string, QuotaWindow>();

  constructor(ctx: DurableObjectState, _env: Env, private readonly fixture?: "legacy" | "membership") {
    this.ctx = ctx;
    const sql = ctx.storage.sql;
    ensureChatLog(sql);
    ctx.storage.transactionSync(() => {
      if (getMeta(sql, "projectBatchReceipts") === "1") return;
      sql.exec("CREATE TABLE IF NOT EXISTS project_batch_receipts (batch_id TEXT PRIMARY KEY, seq INTEGER NOT NULL)");
      // Existing rooms can still recover receipts for rows they have retained.
      sql.exec("INSERT OR IGNORE INTO project_batch_receipts SELECT batch_id, MIN(seq) FROM rows GROUP BY batch_id");
      setMeta(sql, "projectBatchReceipts", "1");
    });
    const enabled = fixture !== "legacy";
    this.membership = new ProjectMembership(ctx.storage, enabled);
    this.activity = new ProjectActivity(ctx.storage, enabled);
    this.decisions = new ProjectDecisions(ctx.storage, enabled);
    this.grants = new ProjectGrants(ctx.storage, enabled);
    this.checkpoints = new ProjectCheckpoints(ctx.storage, enabled);
    this.symbols = new ProjectSymbols(ctx.storage, enabled);
    this.receipts = new ProjectReceipts(ctx.storage, enabled);
    this.rollout = new ProjectRollout(ctx.storage, enabled);
    this.blobs = createBlobStore(sql);
    if (fixture === "legacy") ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const userId = request.headers.get(AUTH_USER_HEADER);
    const callerOrg = request.headers.get(AUTH_ORG_HEADER) || null;
    const orgId = request.headers.get(PROJECT_ORG_HEADER);
    const projectId = request.headers.get(PROJECT_ID_HEADER);
    if (!userId || !orgId || !projectId) return json({ error: "unauthenticated" }, 401);

    const sql = this.ctx.storage.sql;
    if (this.fixture === "legacy") {
      const boundOrg = getMeta(sql, "orgOwner");
      if (callerOrg !== orgId || (boundOrg && boundOrg !== orgId)) return json({ error: "forbidden" }, 403);
      if (!boundOrg) setMeta(sql, "orgOwner", orgId);
    } else {
      const response = await this.membership.route(url.pathname, request, { orgId, projectId },
        { userId, orgId: callerOrg },
        this.fixture === "membership" && orgId === "org-1" && callerOrg === orgId && userId === "user-a",
        () => {
          this.closeUnauthorizedSockets();
          this.revokeUnauthorizedState();
        },
      );
      if (response) return response;
    }

    // M2.5–M8 typed project coordination endpoints (membership-checked before dispatch).
    if (this.fixture !== "legacy") {
      const isOwner = this.membership.member(userId)?.role === "owner";
      const canBoardRead = this.allows(userId, "boardRead");
      const canBoardWrite = this.allows(userId, "boardWrite");
      const canPathsRead = this.allows(userId, "pathsRead");
      const canDecisionWrite = this.allows(userId, "decisionWrite");
      const canExecute = this.allows(userId, "executionRequest");
      const canSpend = this.allows(userId, "spend");
      const canIntegrate = this.allows(userId, "integrationRequest");
      const flags = this.rollout.flags();
      const rolloutResp = await this.rollout.route(
        url.pathname,
        request,
        userId,
        isOwner,
        canBoardRead,
        canBoardWrite,
        this.fixture === "membership",
      );
      if (rolloutResp) return rolloutResp;
      if (url.pathname === "/activity/publish" && request.method === "POST" && !flags.liveAwareness) {
        return json({ error: "live_awareness_disabled" }, 403);
      }
      if (url.pathname === "/symbols" && request.method === "POST" && !flags.symbolChecks) {
        return json({ error: "symbol_checks_disabled" }, 403);
      }
      if (
        url.pathname === "/grants/claim" &&
        request.method === "POST" &&
        !flags.sharedDispatch &&
        this.fixture !== "membership"
      ) {
        return json({ error: "shared_dispatch_disabled" }, 403);
      }
      const waveResponse =
        (await this.activity.route(url.pathname, request, projectId, userId, canPathsRead, canBoardWrite)) ??
        (await this.decisions.route(url.pathname, request, projectId, userId, isOwner, canBoardRead, canDecisionWrite)) ??
        (await this.grants.route(url.pathname, request, projectId, userId, this.membership.revision(), canBoardRead, canExecute, canSpend)) ??
        (await this.checkpoints.route(url.pathname, request, projectId, userId, isOwner, canBoardRead, canExecute || canBoardWrite)) ??
        (await this.symbols.route(url.pathname, request, projectId, userId, isOwner, canPathsRead, canBoardWrite)) ??
        (await this.receipts.route(url.pathname, request, projectId, userId, canBoardRead, canIntegrate, this.grants, this.activity, this.symbols));
      if (waveResponse) return waveResponse;
    }

    const permission = request.method === "POST" ? "boardWrite" : "boardRead";
    if (!this.allows(userId, permission)) return json({ error: "forbidden" }, 403);
    if (permission === "boardWrite" && !this.fixture) return json({ error: "publication_disabled" }, 403);
    const membershipRevision = this.membership.revision();
    const accessUnchanged = () => this.membership.revision() === membershipRevision && this.allows(userId, permission);

    if (url.pathname === "/ws") {
      if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") {
        return json({ error: "expected websocket" }, 426);
      }
      const device = url.searchParams.get("device") ?? "";
      const pair = new WebSocketPair();
      this.ctx.acceptWebSocket(pair[1]);
      const state: SocketState = { userId, device };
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
      if (!accessUnchanged()) return json({ error: "forbidden" }, 403);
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
        "cache-control": "no-store",
      });
      if (range !== null) {
        headers.set("content-range", `bytes ${range}-${size - 1}/${size}`);
      }
      const body = this.checkpointStream(range ?? 0, accessUnchanged)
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
      return new Response(body, { headers: { "content-type": "application/octet-stream", "cache-control": "no-store" } });
    }

    if (url.pathname === "/rows" && request.method === "POST") {
      const device = url.searchParams.get("device") ?? "";
      const batchId = url.searchParams.get("batchId") ?? "";
      if (batchId === "" || batchId.length > 128) {
        return json({ error: "bad_push" }, 400);
      }
      const payload = await readCapped(request, MAX_ROW_BYTES);
      if (!payload) return json({ error: "too_large" }, 413);
      if (!accessUnchanged()) return json({ error: "forbidden" }, 403);
      if (!this.admitQuota(device, payload.byteLength)) {
        return json({ error: "quota" }, 429);
      }
      const outcome = this.appendBatch(device, batchId, payload);
      if (!outcome.ok) {
        return json({ error: outcome.error }, outcome.error === "too_large" ? 413 : 400);
      }
      if (!outcome.dup) {
        for (const socket of this.ctx.getWebSockets()) {
          const s = socket.deserializeAttachment() as SocketState | null;
          if (!s?.ready || !this.socketAllowed(s)) continue;
          send(socket, FRAME.row, { seq: outcome.seq, device, batchId }, payload);
        }
      }
      return json({ batchId, seq: outcome.seq, dup: outcome.dup });
    }

    if (url.pathname === "/stats" && request.method === "GET") {
      this.sweepPresence();
      return json({
        ...logStats(sql),
        orgOwner: orgId,
        connectedSockets: this.ctx.getWebSockets().filter(socket => this.socketAllowed(socket.deserializeAttachment())).length,
        presence: Object.fromEntries(this.presence),
      });
    }

    return json({ error: "not_found" }, 404);
  }

  async webSocketMessage(ws: WebSocket, message: ArrayBuffer | string): Promise<void> {
    const state = ws.deserializeAttachment() as SocketState | null;
    if (!this.socketAllowed(state)) {
      this.revokeSocket(ws, state);
      return;
    }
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
    switch (frame.type) {
      case FRAME.hello:
        this.handleHello(ws, state, frame.header);
        return;
      case FRAME.rowsReq:
        this.handleRowsReq(ws, state, frame.header);
        return;
      case FRAME.push:
        if (!this.fixture || !this.allows(state.userId, "boardWrite")) {
          send(ws, FRAME.error, { code: "permission_denied", message: "board publication forbidden", batchId: frame.header.batchId });
          return;
        }
        this.handlePush(ws, state, frame.header, frame.payload);
        return;
      case FRAME.presence:
        if (this.fixture === "legacy") this.handlePresence(ws, state, frame.header, frame.payload);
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

  private allows(userId: string, permission: ProjectPermission): boolean {
    return this.fixture === "legacy" || this.membership.allows(userId, permission);
  }

  private socketAllowed(state: SocketState | null): state is SocketState {
    return !!state && !state.revoked && this.allows(state.userId, "boardRead");
  }

  private revokeSocket(ws: WebSocket, state: SocketState | null): void {
    if (state && !state.revoked) {
      ws.serializeAttachment({ ...state, revoked: true });
      this.presence.delete(state.device);
    }
    try {
      ws.close(1008, "project access revoked");
    } catch {
      // May already be closing.
    }
  }

  private closeUnauthorizedSockets(): void {
    for (const ws of this.ctx.getWebSockets()) {
      const state = ws.deserializeAttachment() as SocketState | null;
      if (!this.socketAllowed(state)) this.revokeSocket(ws, state);
    }
  }

  private revokeUnauthorizedState(): void {
    if (this.fixture === "legacy") return;
    const revoked = this.ctx.storage.sql
      .exec<{ user_id: string }>("SELECT user_id FROM project_member_revocations")
      .toArray();
    for (const row of revoked) {
      if (!this.membership.member(row.user_id)) {
        this.activity.revokeActor(row.user_id);
        this.grants.revokeActor(row.user_id);
      }
    }
  }

  private checkpointStream(start: number, mayRead: () => boolean): ReadableStream<Uint8Array> {
    const reader = this.blobs.stream(CHECKPOINT_BLOB, start).getReader();
    return new ReadableStream<Uint8Array>({
      async pull(controller) {
        if (!mayRead()) {
          controller.error(new Error("project access revoked"));
          await reader.cancel();
          return;
        }
        const next = await reader.read();
        if (!mayRead()) {
          controller.error(new Error("project access revoked"));
          await reader.cancel();
        } else if (next.done) controller.close();
        else controller.enqueue(next.value);
      },
      cancel: reason => reader.cancel(reason),
    }, { highWaterMark: 0 });
  }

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
    const outcome = this.appendBatch(state.device, batchId, payload);
    if (!outcome.ok) {
      send(ws, FRAME.error, { code: outcome.error, message: `push rejected: ${outcome.error}`, batchId });
      return;
    }
    if (!outcome.dup) {
      for (const socket of this.ctx.getWebSockets()) {
        if (socket === ws) continue;
        const peer = socket.deserializeAttachment() as SocketState | null;
        if (!peer?.ready || !this.socketAllowed(peer)) continue;
        send(socket, FRAME.row, { seq: outcome.seq, device: state.device, batchId }, payload);
      }
    }
    send(ws, FRAME.ack, { batchId, seq: outcome.seq, dup: outcome.dup });
  }

  private appendBatch(device: string, batchId: string, payload: Uint8Array): AppendOutcome {
    if (payload.byteLength === 0) return { ok: false, error: "empty" };
    if (payload.byteLength > MAX_ROW_BYTES) return { ok: false, error: "too_large" };
    const { storage } = this.ctx;
    return storage.transactionSync(() => {
      // Applied to both push transports. Receipts retain the original sequence
      // across checkpoint compaction, including when a device lost its ACK.
      const receipt = storage.sql.exec<{ seq: number }>(
        "SELECT seq FROM project_batch_receipts WHERE batch_id = ?", batchId
      ).toArray()[0];
      if (receipt) return { ok: true, seq: receipt.seq, dup: true };
      const outcome = appendRow(storage.sql, device, batchId, payload, Date.now());
      if (outcome.ok) {
        storage.sql.exec(
          "INSERT INTO project_batch_receipts (batch_id, seq) VALUES (?, ?)", batchId, outcome.seq
        );
      }
      return outcome;
    });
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
      if (!peer?.ready || !this.socketAllowed(peer)) continue;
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
  type: FrameType,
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
    headers: { "content-type": "application/json", "cache-control": "no-store" },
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
