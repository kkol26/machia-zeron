/**
 * M7 — Minimal authorized symbol deltas.
 *
 * The full symbol graph stays strictly local. ProjectRoom stores only
 * minimal contract deltas filtered by audience and isolated track ID.
 */
import { audienceAllows, isStringArray, isValidId, normalizeRepoPath, paginate, readJsonObject, waveError, waveJson } from "./project-util";

type SymbolDeltaRow = {
  delta_id: string;
  project_id: string;
  repository: string;
  target_ref: string;
  base_revision: string;
  track_id: string | null;
  audience: string;
  path: string;
  qualified_name: string;
  change_kind: string;
  signature_hash_before: string | null;
  signature_hash_after: string | null;
  visibility: string;
  confidence: string;
  generation: number;
  updated_at_ms: number;
};

function parseAudience(raw: string): string[] {
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed.filter((x): x is string => typeof x === "string") : [];
  } catch {
    return [];
  }
}

function toView(row: SymbolDeltaRow) {
  return {
    deltaId: row.delta_id,
    projectId: row.project_id,
    repository: row.repository,
    targetRef: row.target_ref,
    baseRevision: row.base_revision,
    ...(row.track_id ? { trackId: row.track_id } : {}),
    audience: parseAudience(row.audience),
    path: row.path,
    qualifiedName: row.qualified_name,
    changeKind: row.change_kind,
    ...(row.signature_hash_before ? { signatureHashBefore: row.signature_hash_before } : {}),
    ...(row.signature_hash_after ? { signatureHashAfter: row.signature_hash_after } : {}),
    visibility: row.visibility,
    confidence: row.confidence,
    generation: row.generation,
    updatedAtMs: row.updated_at_ms,
  };
}

export class ProjectSymbols {
  private readonly sql: SqlStorage;

  constructor(private readonly storage: DurableObjectStorage, enabled = true) {
    this.sql = storage.sql;
    if (!enabled) return;
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS project_symbol_deltas (
        delta_id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL,
        repository TEXT NOT NULL,
        target_ref TEXT NOT NULL,
        base_revision TEXT NOT NULL,
        track_id TEXT,
        audience TEXT NOT NULL,
        path TEXT NOT NULL,
        qualified_name TEXT NOT NULL,
        change_kind TEXT NOT NULL,
        signature_hash_before TEXT,
        signature_hash_after TEXT,
        visibility TEXT NOT NULL,
        confidence TEXT NOT NULL,
        generation INTEGER NOT NULL,
        updated_at_ms INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_symbol_deltas_target ON project_symbol_deltas (repository, target_ref);
    `);
  }

  retireByTarget(repository: string, targetRef: string, paths?: string[]): number {
    const rows = this.sql.exec<SymbolDeltaRow>(
      "SELECT * FROM project_symbol_deltas WHERE repository = ? AND target_ref = ?",
      repository,
      targetRef,
    ).toArray();
    let retired = 0;
    for (const row of rows) {
      if (!paths || paths.length === 0 || paths.includes(row.path)) {
        this.sql.exec("DELETE FROM project_symbol_deltas WHERE delta_id = ?", row.delta_id);
        retired += 1;
      }
    }
    return retired;
  }

  async route(
    path: string,
    request: Request,
    projectId: string,
    userId: string,
    isOwner: boolean,
    canRead: boolean,
    canWrite: boolean,
  ): Promise<Response | undefined> {
    const url = new URL(request.url);
    const now = Date.now();

    if (path === "/symbols" && request.method === "GET") {
      if (!canRead) return waveError("forbidden", 403);
      const repoFilter = url.searchParams.get("repository");
      const targetFilter = url.searchParams.get("targetRef");
      const trackFilter = url.searchParams.get("trackId");
      const pathFilter = url.searchParams.get("path");
      let rows = this.sql.exec<SymbolDeltaRow>(
        "SELECT * FROM project_symbol_deltas ORDER BY updated_at_ms DESC",
      ).toArray().filter(r => audienceAllows(parseAudience(r.audience), userId, isOwner));

      // Keep isolated bakeoff track deltas invisible to other tracks.
      if (trackFilter) {
        rows = rows.filter(r => r.track_id === null || r.track_id === trackFilter);
      } else {
        rows = rows.filter(r => r.track_id === null);
      }
      if (repoFilter) rows = rows.filter(r => r.repository === repoFilter);
      if (targetFilter) rows = rows.filter(r => r.target_ref === targetFilter);
      if (pathFilter) rows = rows.filter(r => r.path === pathFilter);
      return waveJson(paginate(rows.map(toView), url.searchParams.get("cursor"), url.searchParams.get("limit")));
    }

    if (path === "/symbols" && request.method === "POST") {
      if (!canWrite) return waveError("forbidden", 403);
      const body = await readJsonObject(request, 32_768);
      if (body?.mode === "incognito") {
        return waveError("private_mode_no_publish", 403);
      }
      const repoPath = normalizeRepoPath(body?.path);
      if (
        !body ||
        !isValidId(body.deltaId) ||
        !isValidId(body.repository) ||
        typeof body.targetRef !== "string" || !body.targetRef.trim() ||
        typeof body.baseRevision !== "string" || !body.baseRevision.trim() ||
        !repoPath ||
        typeof body.qualifiedName !== "string" || !body.qualifiedName.trim() ||
        typeof body.changeKind !== "string" ||
        typeof body.generation !== "number" || !Number.isSafeInteger(body.generation) || body.generation < 1
      ) {
        return waveError("bad_symbol_delta", 400);
      }
      const validKinds = ["added", "removed", "signatureChanged", "visibilityChanged"];
      if (!validKinds.includes(body.changeKind)) {
        return waveError("bad_change_kind", 400);
      }
      const trackId = typeof body.trackId === "string" && isValidId(body.trackId) ? body.trackId : null;
      const audience = isStringArray(body.audience) ? body.audience : [];
      const visibility = body.visibility === "public" || body.visibility === "internal" || body.visibility === "private"
        ? body.visibility
        : "private";
      const confidence = body.confidence === "exact" || body.confidence === "heuristic" || body.confidence === "fileOnly"
        ? body.confidence
        : "heuristic";
      const sigBefore = typeof body.signatureHashBefore === "string" ? body.signatureHashBefore.slice(0, 128) : null;
      const sigAfter = typeof body.signatureHashAfter === "string" ? body.signatureHashAfter.slice(0, 128) : null;

      const generation = body.generation;
      const qualifiedName = body.qualifiedName.trim().slice(0, 256);
      return this.storage.transactionSync(() => {
        const existing = this.sql.exec<SymbolDeltaRow>(
          "SELECT * FROM project_symbol_deltas WHERE delta_id = ?",
          body.deltaId,
        ).toArray()[0];
        if (existing && generation < existing.generation) {
          return waveJson({ ok: true, ignoredStaleGeneration: true });
        }
        this.sql.exec(
          `INSERT OR REPLACE INTO project_symbol_deltas VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
          body.deltaId,
          projectId,
          body.repository,
          body.targetRef,
          body.baseRevision,
          trackId,
          JSON.stringify(audience),
          repoPath,
          qualifiedName,
          body.changeKind,
          sigBefore,
          sigAfter,
          visibility,
          confidence,
          generation,
          now,
        );
        const saved = this.sql.exec<SymbolDeltaRow>(
          "SELECT * FROM project_symbol_deltas WHERE delta_id = ?",
          body.deltaId,
        ).one();
        return waveJson(toView(saved), existing ? 200 : 201);
      });
    }

    return undefined;
  }
}
