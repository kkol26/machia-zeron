/**
 * Per-project rollout controls and server-validated `board_v1` cards.
 *
 * Keeps opaque board publication disabled on production rooms while offering
 * a strict, allowlisted typed endpoint for validated board cards gated by
 * `rollout.boardSync`.
 */
import { isValidId, paginate, readJsonObject, waveError, waveJson } from "./project-util";

export interface RolloutFlags {
  boardSync: boolean;
  liveAwareness: boolean;
  preTurnBriefing: boolean;
  symbolChecks: boolean;
  sharedDispatch: boolean;
  updatedAtMs: number;
}

type RolloutRow = {
  id: number;
  board_sync: number;
  live_awareness: number;
  pre_turn_briefing: number;
  symbol_checks: number;
  shared_dispatch: number;
  updated_at_ms: number;
};

type BoardCardRow = {
  card_id: string;
  title: string;
  status: string;
  version: number;
  updated_by: string;
  updated_at_ms: number;
};

const VALID_STATUSES = new Set([
  "pending",
  "queued",
  "running",
  "completed",
  "failed",
  "cancelled",
  "blocked",
]);

const ALLOWED_CARD_KEYS = new Set(["id", "title", "status", "version"]);
const MAX_TITLE_BYTES = 512;

function hasControlChar(text: string): boolean {
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code < 0x20 || code === 0x7f) return true;
  }
  return false;
}

function rowToFlags(row: RolloutRow | undefined): RolloutFlags {
  if (!row) {
    return {
      boardSync: false,
      liveAwareness: true,
      preTurnBriefing: true,
      symbolChecks: true,
      sharedDispatch: false,
      updatedAtMs: 0,
    };
  }
  return {
    boardSync: row.board_sync === 1,
    liveAwareness: row.live_awareness === 1,
    preTurnBriefing: row.pre_turn_briefing === 1,
    symbolChecks: row.symbol_checks === 1,
    sharedDispatch: row.shared_dispatch === 1,
    updatedAtMs: row.updated_at_ms,
  };
}

export class ProjectRollout {
  private readonly sql: SqlStorage;

  constructor(private readonly storage: DurableObjectStorage, enabled = true) {
    this.sql = storage.sql;
    if (!enabled) return;
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS project_rollout_flags (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        board_sync INTEGER NOT NULL DEFAULT 0,
        live_awareness INTEGER NOT NULL DEFAULT 1,
        pre_turn_briefing INTEGER NOT NULL DEFAULT 1,
        symbol_checks INTEGER NOT NULL DEFAULT 1,
        shared_dispatch INTEGER NOT NULL DEFAULT 0,
        updated_at_ms INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE IF NOT EXISTS project_board_cards (
        card_id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        status TEXT NOT NULL,
        version INTEGER NOT NULL,
        updated_by TEXT NOT NULL,
        updated_at_ms INTEGER NOT NULL
      );
    `);
  }

  flags(): RolloutFlags {
    const row = this.sql
      .exec<RolloutRow>("SELECT * FROM project_rollout_flags WHERE id = 1")
      .toArray()[0];
    return rowToFlags(row);
  }

  async route(
    path: string,
    request: Request,
    userId: string,
    isOwner: boolean,
    canRead: boolean,
    canWrite: boolean,
    isFixture: boolean,
  ): Promise<Response | undefined> {
    const url = new URL(request.url);
    const now = Date.now();

    if (path === "/rollout" && request.method === "GET") {
      if (!canRead) return waveError("forbidden", 403);
      return waveJson(this.flags());
    }

    if (path === "/rollout" && request.method === "PUT") {
      if (!isOwner) return waveError("forbidden", 403);
      const body = await readJsonObject(request, 4_096);
      if (!body) return waveError("bad_rollout", 400);
      const keys = ["boardSync", "liveAwareness", "preTurnBriefing", "symbolChecks", "sharedDispatch"] as const;
      for (const k of keys) {
        if (typeof body[k] !== "boolean") {
          return waveError("bad_rollout", 400, `missing or non-boolean field ${k}`);
        }
      }
      const boardSync = body.boardSync as boolean;
      const liveAwareness = body.liveAwareness as boolean;
      const preTurnBriefing = body.preTurnBriefing as boolean;
      const symbolChecks = body.symbolChecks as boolean;
      const sharedDispatch = body.sharedDispatch as boolean;
      this.sql.exec(
        `INSERT OR REPLACE INTO project_rollout_flags (
          id, board_sync, live_awareness, pre_turn_briefing, symbol_checks, shared_dispatch, updated_at_ms
        ) VALUES (1, ?, ?, ?, ?, ?, ?)`,
        boardSync ? 1 : 0,
        liveAwareness ? 1 : 0,
        preTurnBriefing ? 1 : 0,
        symbolChecks ? 1 : 0,
        sharedDispatch ? 1 : 0,
        now,
      );
      return waveJson(this.flags());
    }

    if (path === "/board/cards" && request.method === "GET") {
      if (!canRead) return waveError("forbidden", 403);
      const rows = this.sql
        .exec<BoardCardRow>("SELECT * FROM project_board_cards ORDER BY updated_at_ms DESC")
        .toArray()
        .map(r => ({
          id: r.card_id,
          title: r.title,
          status: r.status,
          version: r.version,
          updatedBy: r.updated_by,
          updatedAtMs: r.updated_at_ms,
        }));
      return waveJson(paginate(rows, url.searchParams.get("cursor"), url.searchParams.get("limit")));
    }

    if (path === "/board/cards" && request.method === "POST") {
      if (!canWrite) return waveError("forbidden", 403);
      if (!this.flags().boardSync && !isFixture) {
        return waveError("board_sync_disabled", 403, "enable boardSync in project rollout flags");
      }
      const body = await readJsonObject(request, 8_192);
      if (!body) return waveError("bad_board_card", 400);
      for (const k of Object.keys(body)) {
        if (!ALLOWED_CARD_KEYS.has(k)) {
          return waveError("disallowed_field", 400, `field '${k}' is not permitted in board_v1`);
        }
      }
      const id = body.id;
      const title = body.title;
      const status = body.status;
      const version = body.version;
      if (
        !isValidId(id) ||
        typeof title !== "string" ||
        title.trim().length === 0 ||
        new TextEncoder().encode(title).byteLength > MAX_TITLE_BYTES ||
        hasControlChar(title) ||
        typeof status !== "string" ||
        !VALID_STATUSES.has(status) ||
        typeof version !== "number" ||
        !Number.isInteger(version) ||
        version < 1
      ) {
        return waveError("bad_board_card", 400);
      }
      // Reject obvious absolute filesystem paths leaking into public card titles.
      if (/(?:^|\s)(?:\/[a-z]+\/|[A-Za-z]:\\)/.test(title)) {
        return waveError("private_path_rejected", 400, "board_v1 title must not contain local absolute paths");
      }

      const trimmedTitle = title.trim();
      return this.storage.transactionSync(() => {
        const existing = this.sql
          .exec<BoardCardRow>("SELECT * FROM project_board_cards WHERE card_id = ?", id)
          .toArray()[0];
        if (existing) {
          if (version <= existing.version) {
            return waveError(
              "version_conflict",
              409,
              `current version is ${existing.version}; retry with version ${existing.version + 1}`,
            );
          }
        }
        this.sql.exec(
          "INSERT OR REPLACE INTO project_board_cards VALUES (?, ?, ?, ?, ?, ?)",
          id,
          trimmedTitle,
          status,
          version,
          userId,
          now,
        );
        return waveJson(
          {
            id,
            title: trimmedTitle,
            status,
            version,
            updatedBy: userId,
            updatedAtMs: now,
          },
          existing ? 200 : 201,
        );
      });
    }

    return undefined;
  }
}
