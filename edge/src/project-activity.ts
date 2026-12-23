/**
 * M2.5 — Expiring scoped live-editing activity and collision checks.
 *
 * Warnings never grant reservations or execution authority.
 * Prototype and incognito scopes are never stored or broadcast as claims.
 */
import { isValidId, normalizeRepoPath, paginate, readJsonObject, waveError, waveJson } from "./project-util";

export type ScopeMode = "shared" | "bakeoff" | "prototype" | "incognito";
export type ScopeKind = "write" | "read" | "rename" | "delete" | "directory";

export type StoredScopeRow = {
  scope_id: string;
  project_id: string;
  repository: string;
  target_ref: string;
  base_revision: string;
  workspace_id: string;
  actor_id: string;
  session_id: string;
  task_id: string | null;
  group_id: string | null;
  track_id: string | null;
  mode: ScopeMode;
  kind: ScopeKind;
  attribution: string;
  path: string;
  isolated_worktree: number;
  generation: number;
  updated_at_ms: number;
  expires_at_ms: number;
  case_sensitive: number;
};

export interface ScopeView {
  scopeId: string;
  projectId: string;
  repository: string;
  targetRef: string;
  baseRevision: string;
  workspaceId: string;
  actorId: string;
  sessionId: string;
  taskId?: string;
  groupId?: string;
  trackId?: string;
  mode: ScopeMode;
  kind: ScopeKind;
  attribution: string;
  path: string;
  isolatedWorktree: boolean;
  generation: number;
  updatedAtMs: number;
  expiresAtMs: number;
}

export interface CollisionView {
  kind: "warnBoth" | "allowedIsolatedBakeoff" | "disjoint";
  path: string;
  peerScopeId: string;
  peerActorId: string;
  peerSessionId: string;
  peerTaskId?: string;
  reason: string;
  suggestedActions: string[];
  stale: boolean;
}

const DEFAULT_TTL_MS = 60_000;
const MAX_TTL_MS = 10 * 60_000;

function toView(row: StoredScopeRow): ScopeView {
  return {
    scopeId: row.scope_id,
    projectId: row.project_id,
    repository: row.repository,
    targetRef: row.target_ref,
    baseRevision: row.base_revision,
    workspaceId: row.workspace_id,
    actorId: row.actor_id,
    sessionId: row.session_id,
    ...(row.task_id ? { taskId: row.task_id } : {}),
    ...(row.group_id ? { groupId: row.group_id } : {}),
    ...(row.track_id ? { trackId: row.track_id } : {}),
    mode: row.mode,
    kind: row.kind,
    attribution: row.attribution,
    path: row.path,
    isolatedWorktree: row.isolated_worktree === 1,
    generation: row.generation,
    updatedAtMs: row.updated_at_ms,
    expiresAtMs: row.expires_at_ms,
  };
}

function pathsOverlap(a: string, b: string, aKind: ScopeKind, bKind: ScopeKind, caseSensitive: boolean): boolean {
  const na = caseSensitive ? a : a.toLowerCase();
  const nb = caseSensitive ? b : b.toLowerCase();
  if (na === nb) return true;
  if (aKind === "directory" && nb.startsWith(`${na}/`)) return true;
  if (bKind === "directory" && na.startsWith(`${nb}/`)) return true;
  return false;
}

function classifyCollision(a: StoredScopeRow, b: StoredScopeRow): CollisionView | undefined {
  if (a.scope_id === b.scope_id) return;
  if (a.repository !== b.repository || a.target_ref !== b.target_ref) return;
  if (a.kind === "read" && b.kind === "read") return;
  const caseSensitive = a.case_sensitive === 1 && b.case_sensitive === 1;
  if (!pathsOverlap(a.path, b.path, a.kind, b.kind, caseSensitive)) return;

  const sameBakeoff =
    a.mode === "bakeoff" &&
    b.mode === "bakeoff" &&
    a.group_id !== null &&
    a.group_id === b.group_id &&
    a.track_id !== null &&
    b.track_id !== null &&
    a.track_id !== b.track_id &&
    a.isolated_worktree === 1 &&
    b.isolated_worktree === 1 &&
    a.workspace_id !== b.workspace_id;

  if (sameBakeoff) {
    return {
      kind: "allowedIsolatedBakeoff",
      path: a.path,
      peerScopeId: b.scope_id,
      peerActorId: b.actor_id,
      peerSessionId: b.session_id,
      ...(b.task_id ? { peerTaskId: b.task_id } : {}),
      reason: "same bakeoff group with distinct tracks and verified isolated worktrees",
      suggestedActions: [],
      stale: false,
    };
  }

  return {
    kind: "warnBoth",
    path: a.path,
    peerScopeId: b.scope_id,
    peerActorId: b.actor_id,
    peerSessionId: b.session_id,
    ...(b.task_id ? { peerTaskId: b.task_id } : {}),
    reason:
      a.base_revision !== b.base_revision
        ? "overlapping scope on different base revisions"
        : "overlapping active scope on the same target",
    suggestedActions: ["createCheckpoint", "useIsolatedWorktree", "coordinateWithPeer"],
    stale: false,
  };
}

export class ProjectActivity {
  private readonly sql: SqlStorage;

  constructor(private readonly storage: DurableObjectStorage, enabled = true) {
    this.sql = storage.sql;
    if (!enabled) return;
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS project_scopes (
        scope_id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL,
        repository TEXT NOT NULL,
        target_ref TEXT NOT NULL,
        base_revision TEXT NOT NULL,
        workspace_id TEXT NOT NULL,
        actor_id TEXT NOT NULL,
        session_id TEXT NOT NULL,
        task_id TEXT,
        group_id TEXT,
        track_id TEXT,
        mode TEXT NOT NULL,
        kind TEXT NOT NULL,
        attribution TEXT NOT NULL,
        path TEXT NOT NULL,
        isolated_worktree INTEGER NOT NULL DEFAULT 0,
        generation INTEGER NOT NULL,
        updated_at_ms INTEGER NOT NULL,
        expires_at_ms INTEGER NOT NULL,
        case_sensitive INTEGER NOT NULL DEFAULT 1
      );
      CREATE INDEX IF NOT EXISTS idx_project_scopes_expires ON project_scopes (expires_at_ms);
      CREATE INDEX IF NOT EXISTS idx_project_scopes_target ON project_scopes (repository, target_ref);
    `);
  }

  private prune(now: number): void {
    this.sql.exec("DELETE FROM project_scopes WHERE expires_at_ms <= ?", now);
  }

  retireByTarget(repository: string, targetRef: string, paths?: string[]): number {
    const now = Date.now();
    this.prune(now);
    const rows = this.sql.exec<StoredScopeRow>(
      "SELECT * FROM project_scopes WHERE repository = ? AND target_ref = ?",
      repository,
      targetRef,
    ).toArray();
    let retired = 0;
    for (const row of rows) {
      if (!paths || paths.length === 0 || paths.includes(row.path)) {
        this.sql.exec("DELETE FROM project_scopes WHERE scope_id = ?", row.scope_id);
        retired += 1;
      }
    }
    return retired;
  }

  revokeActor(userId: string): void {
    this.sql.exec("DELETE FROM project_scopes WHERE actor_id = ?", userId);
  }

  async route(
    path: string,
    request: Request,
    projectId: string,
    userId: string,
    canRead: boolean,
    canWrite: boolean,
  ): Promise<Response | undefined> {
    const url = new URL(request.url);
    const now = Date.now();

    if (path === "/activity" && request.method === "GET") {
      if (!canRead) return waveError("forbidden", 403);
      this.prune(now);
      const repoFilter = url.searchParams.get("repository");
      const targetFilter = url.searchParams.get("targetRef");
      const trackFilter = url.searchParams.get("trackId");
      let rows = this.sql.exec<StoredScopeRow>("SELECT * FROM project_scopes ORDER BY updated_at_ms DESC").toArray();
      if (repoFilter) rows = rows.filter(r => r.repository === repoFilter);
      if (targetFilter) rows = rows.filter(r => r.target_ref === targetFilter);
      if (trackFilter) rows = rows.filter(r => !r.track_id || r.track_id === trackFilter);

      const warnings: CollisionView[] = [];
      for (let i = 0; i < rows.length; i++) {
        for (let j = i + 1; j < rows.length; j++) {
          const hit = classifyCollision(rows[i], rows[j]);
          if (hit && hit.kind === "warnBoth") warnings.push(hit);
        }
      }
      const page = paginate(rows.map(toView), url.searchParams.get("cursor"), url.searchParams.get("limit"));
      return waveJson({
        ...page,
        warnings,
        serverTimeMs: now,
        fresh: true,
      });
    }

    if (path === "/activity/publish" && request.method === "POST") {
      if (!canWrite) return waveError("forbidden", 403);
      const body = await readJsonObject(request, 16_384);
      if (!body) return waveError("bad_scope", 400);

      const mode = body.mode === "shared" || body.mode === "bakeoff" || body.mode === "prototype" || body.mode === "incognito"
        ? body.mode
        : undefined;
      if (!mode) return waveError("bad_mode", 400);
      // Incognito and prototype must never publish claims or appear in shared logs.
      if (mode === "incognito" || mode === "prototype") {
        return waveError("private_mode_no_publish", 403, "incognito and prototype scopes cannot publish claims");
      }

      const scopeId = body.scopeId;
      const repository = body.repository;
      const targetRef = body.targetRef;
      const baseRevision = body.baseRevision;
      const workspaceId = body.workspaceId;
      const sessionId = body.sessionId;
      const repoPath = normalizeRepoPath(body.path);
      const kind = body.kind === "write" || body.kind === "read" || body.kind === "rename" || body.kind === "delete" || body.kind === "directory"
        ? body.kind
        : "write";
      const generation = body.generation;
      const ttlRaw = typeof body.ttlMs === "number" ? body.ttlMs : DEFAULT_TTL_MS;
      const ttlMs = Math.min(MAX_TTL_MS, Math.max(1_000, Math.floor(ttlRaw)));

      if (
        !isValidId(scopeId) ||
        !isValidId(repository) ||
        typeof targetRef !== "string" || targetRef.length === 0 || targetRef.length > 256 ||
        typeof baseRevision !== "string" || baseRevision.length === 0 || baseRevision.length > 128 ||
        !isValidId(workspaceId) ||
        !isValidId(sessionId) ||
        !repoPath ||
        typeof generation !== "number" || !Number.isSafeInteger(generation) || generation < 1
      ) {
        return waveError("bad_scope", 400);
      }

      // Reject absolute paths leaking into opaque workspace IDs.
      if (workspaceId.includes("/") || workspaceId.includes("\\")) {
        return waveError("bad_workspace_id", 400);
      }

      const taskId = typeof body.taskId === "string" && isValidId(body.taskId) ? body.taskId : null;
      const groupId = typeof body.groupId === "string" && isValidId(body.groupId) ? body.groupId : null;
      const trackId = typeof body.trackId === "string" && isValidId(body.trackId) ? body.trackId : null;
      const attribution = typeof body.attribution === "string" ? body.attribution.slice(0, 32) : "unknown";
      const isolatedWorktree = body.isolatedWorktree === true ? 1 : 0;
      const caseSensitive = body.caseSensitive === false ? 0 : 1;

      return this.storage.transactionSync(() => {
        this.prune(now);
        const existing = this.sql.exec<StoredScopeRow>(
          "SELECT * FROM project_scopes WHERE scope_id = ?",
          scopeId,
        ).toArray()[0];
        if (existing) {
          if (existing.actor_id !== userId) return waveError("forbidden", 403);
          if (generation < existing.generation) {
            return waveJson({ ok: true, ignoredStaleGeneration: true, currentGeneration: existing.generation });
          }
        }
        const expiresAt = now + ttlMs;
        this.sql.exec(
          `INSERT OR REPLACE INTO project_scopes (
            scope_id, project_id, repository, target_ref, base_revision, workspace_id,
            actor_id, session_id, task_id, group_id, track_id, mode, kind, attribution,
            path, isolated_worktree, generation, updated_at_ms, expires_at_ms, case_sensitive
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
          scopeId, projectId, repository, targetRef, baseRevision, workspaceId,
          userId, sessionId, taskId, groupId, trackId, mode, kind, attribution,
          repoPath, isolatedWorktree, generation, now, expiresAt, caseSensitive,
        );
        const current = this.sql.exec<StoredScopeRow>(
          "SELECT * FROM project_scopes WHERE scope_id = ?",
          scopeId,
        ).one();
        const peers = this.sql.exec<StoredScopeRow>(
          "SELECT * FROM project_scopes WHERE scope_id != ? AND repository = ? AND target_ref = ?",
          scopeId, repository, targetRef,
        ).toArray();
        const collisions = peers
          .map(peer => classifyCollision(current, peer))
          .filter((c): c is CollisionView => c !== undefined);
        return waveJson({
          ok: true,
          scope: toView(current),
          collisions,
          serverTimeMs: now,
        });
      });
    }

    if (path === "/activity/drift" && request.method === "GET") {
      if (!canRead) return waveError("forbidden", 403);
      this.prune(now);
      const repository = url.searchParams.get("repository");
      const targetRef = url.searchParams.get("targetRef");
      const baseRevision = url.searchParams.get("baseRevision");
      if (!repository || !targetRef || !baseRevision) return waveError("bad_drift_query", 400);
      const rows = this.sql.exec<StoredScopeRow>(
        "SELECT * FROM project_scopes WHERE repository = ? AND target_ref = ? ORDER BY updated_at_ms DESC",
        repository,
        targetRef,
      ).toArray();
      const drifted = rows.filter(r => r.base_revision !== baseRevision);
      return waveJson({
        repository,
        targetRef,
        baseRevision,
        drifted: drifted.length > 0,
        activePeerPaths: Array.from(new Set(drifted.map(r => r.path))),
        latestPeerBase: drifted[0]?.base_revision ?? baseRevision,
        serverTimeMs: now,
      });
    }

    if (path === "/activity/release" && request.method === "POST") {
      if (!canWrite) return waveError("forbidden", 403);
      const body = await readJsonObject(request, 8_192);
      if (!body || !isValidId(body.scopeId)) return waveError("bad_release", 400);
      const generation = typeof body.generation === "number" && Number.isSafeInteger(body.generation)
        ? body.generation
        : 0;
      return this.storage.transactionSync(() => {
        const existing = this.sql.exec<StoredScopeRow>(
          "SELECT * FROM project_scopes WHERE scope_id = ?",
          body.scopeId,
        ).toArray()[0];
        if (!existing) return waveJson({ ok: true, released: false });
        if (existing.actor_id !== userId) return waveError("forbidden", 403);
        if (generation < existing.generation) {
          return waveJson({ ok: true, released: false, ignoredStaleRelease: true, currentGeneration: existing.generation });
        }
        this.sql.exec("DELETE FROM project_scopes WHERE scope_id = ?", existing.scope_id);
        return waveJson({ ok: true, released: true });
      });
    }

    return undefined;
  }
}
