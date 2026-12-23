/**
 * M5 — Exclusive fenced execution grants outside the replicated CRDT.
 *
 * Only one active owner may hold a grant for a given (taskId, trackId).
 * Every renewal, validation, settlement, and takeover revalidates the
 * monotonic fence token, expiry, actor/device, funding, and membership.
 */
import { isValidId, paginate, readJsonObject, waveError, waveJson } from "./project-util";

export type FundingKind = "personal" | "delegated" | "sponsored";
export type GrantStatus = "active" | "released" | "expired" | "revoked" | "settled";

export type GrantRow = {
  grant_id: string;
  project_id: string;
  task_id: string;
  track_id: string;
  task_version: number;
  actor_id: string;
  device_id: string;
  funding_kind: FundingKind;
  account_owner: string;
  provider: string;
  budget_ceiling_units: number | null;
  spent_units: number;
  fence: number;
  membership_revision: number;
  status: GrantStatus;
  issued_at_ms: number;
  expires_at_ms: number;
};

const DEFAULT_LEASE_MS = 60_000;
const MAX_LEASE_MS = 15 * 60_000;

function toView(row: GrantRow) {
  return {
    grantId: row.grant_id,
    projectId: row.project_id,
    taskId: row.task_id,
    trackId: row.track_id,
    taskVersion: row.task_version,
    actorId: row.actor_id,
    deviceId: row.device_id,
    funding: {
      kind: row.funding_kind,
      accountOwner: row.account_owner,
      provider: row.provider,
      ...(row.budget_ceiling_units !== null ? { budgetCeilingUnits: row.budget_ceiling_units } : {}),
      spentUnits: row.spent_units,
    },
    fence: row.fence,
    membershipRevision: row.membership_revision,
    status: row.status,
    issuedAtMs: row.issued_at_ms,
    expiresAtMs: row.expires_at_ms,
  };
}

export class ProjectGrants {
  private readonly sql: SqlStorage;

  constructor(private readonly storage: DurableObjectStorage, enabled = true) {
    this.sql = storage.sql;
    if (!enabled) return;
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS project_grants (
        grant_id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL,
        task_id TEXT NOT NULL,
        track_id TEXT NOT NULL,
        task_version INTEGER NOT NULL,
        actor_id TEXT NOT NULL,
        device_id TEXT NOT NULL,
        funding_kind TEXT NOT NULL,
        account_owner TEXT NOT NULL,
        provider TEXT NOT NULL,
        budget_ceiling_units INTEGER,
        spent_units INTEGER NOT NULL DEFAULT 0,
        fence INTEGER NOT NULL,
        membership_revision INTEGER NOT NULL,
        status TEXT NOT NULL,
        issued_at_ms INTEGER NOT NULL,
        expires_at_ms INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS project_grant_fences (
        task_id TEXT NOT NULL,
        track_id TEXT NOT NULL,
        fence INTEGER NOT NULL,
        PRIMARY KEY (task_id, track_id)
      );
    `);
  }

  private nextFence(taskId: string, trackId: string): number {
    const cur = this.sql.exec<{ fence: number }>(
      "SELECT fence FROM project_grant_fences WHERE task_id = ? AND track_id = ?",
      taskId,
      trackId,
    ).toArray()[0]?.fence ?? 0;
    const next = cur + 1;
    this.sql.exec(
      "INSERT OR REPLACE INTO project_grant_fences VALUES (?, ?, ?)",
      taskId,
      trackId,
      next,
    );
    return next;
  }

  private expireStale(now: number): void {
    this.sql.exec(
      "UPDATE project_grants SET status = 'expired' WHERE status = 'active' AND expires_at_ms <= ?",
      now,
    );
  }

  revokeActor(userId: string): void {
    this.sql.exec(
      "UPDATE project_grants SET status = 'revoked' WHERE status = 'active' AND actor_id = ?",
      userId,
    );
  }

  /** Used by M6/M8 to verify a grant fence is still active and matches actor. */
  isFenceValid(taskId: string, trackId: string, fence: number, actorId: string, now = Date.now()): boolean {
    this.expireStale(now);
    const row = this.sql.exec<GrantRow>(
      "SELECT * FROM project_grants WHERE task_id = ? AND track_id = ? AND fence = ? AND status = 'active'",
      taskId,
      trackId,
      fence,
    ).toArray()[0];
    return !!row && row.actor_id === actorId && row.expires_at_ms > now;
  }

  /** Used by M8 to verify unattended execution has an active sponsored/delegated grant. */
  hasActiveUnattendedGrant(taskId: string, trackId: string, now = Date.now()): boolean {
    this.expireStale(now);
    const row = this.sql.exec<GrantRow>(
      `SELECT * FROM project_grants
       WHERE task_id = ? AND track_id = ? AND status = 'active'
         AND funding_kind IN ('sponsored', 'delegated')
         AND expires_at_ms > ?
         AND (budget_ceiling_units IS NULL OR spent_units < budget_ceiling_units)`,
      taskId,
      trackId,
      now,
    ).toArray()[0];
    return !!row;
  }

  async route(
    path: string,
    request: Request,
    projectId: string,
    userId: string,
    membershipRevision: number,
    canRead: boolean,
    canExecute: boolean,
    canSpend: boolean,
  ): Promise<Response | undefined> {
    const url = new URL(request.url);
    const now = Date.now();

    if (path === "/grants" && request.method === "GET") {
      if (!canRead) return waveError("forbidden", 403);
      this.expireStale(now);
      const taskFilter = url.searchParams.get("taskId");
      let rows = this.sql.exec<GrantRow>("SELECT * FROM project_grants ORDER BY issued_at_ms DESC").toArray();
      if (taskFilter) rows = rows.filter(r => r.task_id === taskFilter);
      return waveJson(paginate(rows.map(toView), url.searchParams.get("cursor"), url.searchParams.get("limit")));
    }

    if (path === "/grants/claim" && request.method === "POST") {
      if (!canExecute) return waveError("forbidden", 403);
      const body = await readJsonObject(request, 16_384);
      if (
        !body ||
        !isValidId(body.taskId) ||
        !isValidId(body.trackId) ||
        !isValidId(body.deviceId) ||
        typeof body.taskVersion !== "number" || !Number.isInteger(body.taskVersion) || body.taskVersion < 1
      ) {
        return waveError("bad_grant_claim", 400);
      }
      const funding = (body.funding ?? {}) as Record<string, unknown>;
      const fundingKind: FundingKind =
        funding.kind === "delegated" || funding.kind === "sponsored" ? funding.kind : "personal";
      if (fundingKind === "sponsored" && !canSpend) {
        return waveError("spend_forbidden", 403);
      }
      const accountOwner = typeof funding.accountOwner === "string" && funding.accountOwner.trim()
        ? funding.accountOwner.trim()
        : userId;
      // Personal runs can only charge the requesting user's own account.
      if (fundingKind === "personal" && accountOwner !== userId) {
        return waveError("cannot_charge_other_account", 403);
      }
      const provider = typeof funding.provider === "string" && funding.provider.trim()
        ? funding.provider.trim().slice(0, 64)
        : "unknown";
      const budgetCeiling = typeof funding.budgetCeilingUnits === "number" && Number.isFinite(funding.budgetCeilingUnits) && funding.budgetCeilingUnits >= 0
        ? Math.floor(funding.budgetCeilingUnits)
        : null;
      const leaseRaw = typeof body.leaseMs === "number" ? body.leaseMs : DEFAULT_LEASE_MS;
      const leaseMs = Math.min(MAX_LEASE_MS, Math.max(1_000, Math.floor(leaseRaw)));
      const takeover = body.takeover === true;

      const taskId = body.taskId;
      const trackId = body.trackId;
      const deviceId = body.deviceId;
      const taskVersion = body.taskVersion;

      return this.storage.transactionSync(() => {
        this.expireStale(now);
        const settled = this.sql.exec(
          "SELECT 1 FROM project_grants WHERE task_id = ? AND track_id = ? AND task_version >= ? AND status = 'settled' LIMIT 1",
          taskId, trackId, taskVersion,
        ).toArray();
        if (settled.length) return waveError("version_already_settled", 409);
        const active = this.sql.exec<GrantRow>(
          "SELECT * FROM project_grants WHERE task_id = ? AND track_id = ? AND status = 'active'",
          taskId,
          trackId,
        ).toArray()[0];
        if (active && !takeover) {
          return waveJson(
            {
              error: "already_claimed",
              currentGrant: toView(active),
            },
            409,
          );
        }
        if (active && takeover) {
          // Fence the returning stale host immediately.
          this.sql.exec("UPDATE project_grants SET status = 'revoked' WHERE grant_id = ?", active.grant_id);
        }
        const fence = this.nextFence(taskId, trackId);
        const grantId = `grant-${taskId}-${trackId}-${fence}`;
        this.sql.exec(
          `INSERT INTO project_grants VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, 'active', ?, ?)`,
          grantId,
          projectId,
          taskId,
          trackId,
          taskVersion,
          userId,
          deviceId,
          fundingKind,
          accountOwner,
          provider,
          budgetCeiling,
          fence,
          membershipRevision,
          now,
          now + leaseMs,
        );
        const created = this.sql.exec<GrantRow>("SELECT * FROM project_grants WHERE grant_id = ?", grantId).one();
        return waveJson({ grant: toView(created), fencedPreviousGrantId: active?.grant_id ?? null }, 201);
      });
    }

    if (path === "/grants/renew" && request.method === "POST") {
      if (!canExecute) return waveError("forbidden", 403);
      const body = await readJsonObject(request, 8_192);
      if (
        !body ||
        !isValidId(body.grantId) ||
        typeof body.fence !== "number" || !Number.isInteger(body.fence)
      ) {
        return waveError("bad_renew", 400);
      }
      const leaseRaw = typeof body.leaseMs === "number" ? body.leaseMs : DEFAULT_LEASE_MS;
      const leaseMs = Math.min(MAX_LEASE_MS, Math.max(1_000, Math.floor(leaseRaw)));
      const addSpent = typeof body.spentUnitsDelta === "number" && body.spentUnitsDelta >= 0
        ? Math.floor(body.spentUnitsDelta)
        : 0;

      return this.storage.transactionSync(() => {
        this.expireStale(now);
        const row = this.sql.exec<GrantRow>("SELECT * FROM project_grants WHERE grant_id = ?", body.grantId).toArray()[0];
        if (!row) return waveError("not_found", 404);
        if (row.actor_id !== userId || (body.deviceId !== undefined && body.deviceId !== row.device_id)) {
          return waveError("forbidden", 403);
        }
        if (row.membership_revision !== membershipRevision) return waveError("membership_changed", 409);
        if (row.status !== "active" || row.fence !== body.fence) {
          return waveError("stale_or_inactive_grant", 409);
        }
        const nextSpent = row.spent_units + addSpent;
        if (row.budget_ceiling_units !== null && nextSpent > row.budget_ceiling_units) {
          this.sql.exec("UPDATE project_grants SET status = 'revoked' WHERE grant_id = ?", row.grant_id);
          return waveError("budget_exhausted", 402);
        }
        const expiresAt = now + leaseMs;
        this.sql.exec(
          "UPDATE project_grants SET expires_at_ms = ?, spent_units = ? WHERE grant_id = ?",
          expiresAt,
          nextSpent,
          row.grant_id,
        );
        const updated = this.sql.exec<GrantRow>("SELECT * FROM project_grants WHERE grant_id = ?", row.grant_id).one();
        return waveJson({ grant: toView(updated) });
      });
    }

    if (path === "/grants/validate" && request.method === "POST") {
      if (!canRead) return waveError("forbidden", 403);
      const body = await readJsonObject(request, 8_192);
      if (
        !body ||
        !isValidId(body.taskId) ||
        !isValidId(body.trackId) ||
        typeof body.fence !== "number" || !Number.isInteger(body.fence)
      ) {
        return waveError("bad_validate", 400);
      }
      this.expireStale(now);
      const row = this.sql.exec<GrantRow>(
        "SELECT * FROM project_grants WHERE task_id = ? AND track_id = ? AND fence = ?",
        body.taskId,
        body.trackId,
        body.fence,
      ).toArray()[0];
      const valid = !!row && row.status === "active" && row.actor_id === userId && row.expires_at_ms > now;
      return waveJson({ valid, ...(row ? { grant: toView(row) } : {}) });
    }

    if (path === "/grants/settle" && request.method === "POST") {
      if (!canExecute) return waveError("forbidden", 403);
      const body = await readJsonObject(request, 8_192);
      if (
        !body ||
        !isValidId(body.grantId) ||
        typeof body.fence !== "number" || !Number.isInteger(body.fence)
      ) {
        return waveError("bad_settle", 400);
      }
      return this.storage.transactionSync(() => {
        this.expireStale(now);
        const row = this.sql.exec<GrantRow>("SELECT * FROM project_grants WHERE grant_id = ?", body.grantId).toArray()[0];
        if (!row) return waveError("not_found", 404);
        if (row.actor_id !== userId || (body.deviceId !== undefined && body.deviceId !== row.device_id)) {
          return waveError("forbidden", 403);
        }
        if (row.status === "settled" && row.fence === body.fence) {
          return waveJson({ grant: toView(row), dup: true });
        }
        if (row.membership_revision !== membershipRevision) return waveError("membership_changed", 409);
        if (row.status !== "active" || row.fence !== body.fence) {
          return waveError("stale_or_inactive_grant", 409);
        }
        this.sql.exec("UPDATE project_grants SET status = 'settled' WHERE grant_id = ?", row.grant_id);
        const updated = this.sql.exec<GrantRow>("SELECT * FROM project_grants WHERE grant_id = ?", row.grant_id).one();
        return waveJson({ grant: toView(updated), dup: false });
      });
    }

    if (path === "/grants/release" && request.method === "POST") {
      if (!canExecute) return waveError("forbidden", 403);
      const body = await readJsonObject(request, 8_192);
      if (!body || !isValidId(body.grantId) || typeof body.fence !== "number") {
        return waveError("bad_release", 400);
      }
      return this.storage.transactionSync(() => {
        const row = this.sql.exec<GrantRow>("SELECT * FROM project_grants WHERE grant_id = ?", body.grantId).toArray()[0];
        if (!row) return waveError("not_found", 404);
        if (row.actor_id !== userId || (body.deviceId !== undefined && body.deviceId !== row.device_id)) {
          return waveError("forbidden", 403);
        }
        if (row.fence !== body.fence || row.status !== "active") {
          return waveError("stale_or_inactive_grant", 409);
        }
        this.sql.exec("UPDATE project_grants SET status = 'released' WHERE grant_id = ?", row.grant_id);
        return waveJson({ ok: true, released: true });
      });
    }

    return undefined;
  }
}
