/**
 * M6 — Authorized portable checkpoint manifests & artifact bytes.
 *
 * Verifies SHA-256 digest on upload and download, checks audience membership,
 * and tracks recoverability independently of local Git refs.
 */
import { audienceAllows, isStringArray, isValidId, normalizeRepoPath, paginate, readJsonObject, sha256Hex, waveError, waveJson } from "./project-util";

type CheckpointRow = {
  checkpoint_id: string;
  project_id: string;
  initiative_id: string | null;
  task_id: string;
  task_version: number;
  track_id: string;
  attempt_generation: number;
  base_revision: string;
  candidate_revision: string | null;
  target_ref: string;
  digest_sha256: string;
  artifact_bytes_len: number;
  changed_paths: string;
  check_results: string;
  blockers: string;
  outstanding_effects: string;
  next_safe_action: string | null;
  audience: string;
  created_by: string;
  created_at_ms: number;
  recoverable: number;
};

const MAX_ARTIFACT_BYTES = 2 * 1024 * 1024;

function parseJson<T>(raw: string, fallback: T): T {
  try {
    return JSON.parse(raw) as T;
  } catch {
    return fallback;
  }
}

function decodeBase64Bytes(b64: string): Uint8Array | undefined {
  try {
    const bin = atob(b64);
    if (bin.length > MAX_ARTIFACT_BYTES) return;
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
  } catch {
    return;
  }
}

function encodeBase64Bytes(bytes: Uint8Array): string {
  let out = "";
  for (let i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
  return btoa(out);
}

function toView(row: CheckpointRow) {
  return {
    checkpointId: row.checkpoint_id,
    projectId: row.project_id,
    ...(row.initiative_id ? { initiativeId: row.initiative_id } : {}),
    taskId: row.task_id,
    taskVersion: row.task_version,
    trackId: row.track_id,
    attemptGeneration: row.attempt_generation,
    baseRevision: row.base_revision,
    ...(row.candidate_revision ? { candidateRevision: row.candidate_revision } : {}),
    targetRef: row.target_ref,
    digestSha256: row.digest_sha256,
    artifactBytesLen: row.artifact_bytes_len,
    changedPaths: parseJson<string[]>(row.changed_paths, []),
    checkResults: parseJson<string[]>(row.check_results, []),
    blockers: parseJson<string[]>(row.blockers, []),
    outstandingEffects: parseJson<unknown[]>(row.outstanding_effects, []),
    ...(row.next_safe_action ? { nextSafeAction: row.next_safe_action } : {}),
    audience: parseJson<string[]>(row.audience, []),
    createdBy: row.created_by,
    createdAtMs: row.created_at_ms,
    recoverable: row.recoverable === 1,
  };
}

export class ProjectCheckpoints {
  private readonly sql: SqlStorage;

  constructor(private readonly storage: DurableObjectStorage, enabled = true) {
    this.sql = storage.sql;
    if (!enabled) return;
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS project_checkpoints (
        checkpoint_id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL,
        initiative_id TEXT,
        task_id TEXT NOT NULL,
        task_version INTEGER NOT NULL,
        track_id TEXT NOT NULL,
        attempt_generation INTEGER NOT NULL,
        base_revision TEXT NOT NULL,
        candidate_revision TEXT,
        target_ref TEXT NOT NULL,
        digest_sha256 TEXT NOT NULL,
        artifact_bytes_len INTEGER NOT NULL,
        changed_paths TEXT NOT NULL,
        check_results TEXT NOT NULL,
        blockers TEXT NOT NULL,
        outstanding_effects TEXT NOT NULL,
        next_safe_action TEXT,
        audience TEXT NOT NULL,
        created_by TEXT NOT NULL,
        created_at_ms INTEGER NOT NULL,
        recoverable INTEGER NOT NULL DEFAULT 1
      );
      CREATE TABLE IF NOT EXISTS project_checkpoint_artifacts (
        checkpoint_id TEXT PRIMARY KEY,
        artifact_bytes BLOB NOT NULL
      );
    `);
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

    if (path === "/checkpoints" && request.method === "GET") {
      if (!canRead) return waveError("forbidden", 403);
      const taskFilter = url.searchParams.get("taskId");
      const trackFilter = url.searchParams.get("trackId");
      let rows = this.sql.exec<CheckpointRow>(
        "SELECT * FROM project_checkpoints ORDER BY created_at_ms DESC",
      ).toArray().filter(r => audienceAllows(parseJson<string[]>(r.audience, []), userId, isOwner));
      if (taskFilter) rows = rows.filter(r => r.task_id === taskFilter);
      if (trackFilter) rows = rows.filter(r => r.track_id === trackFilter);
      return waveJson(paginate(rows.map(toView), url.searchParams.get("cursor"), url.searchParams.get("limit")));
    }

    if (path === "/checkpoints" && request.method === "POST") {
      if (!canWrite) return waveError("forbidden", 403);
      const body = await readJsonObject(request, MAX_ARTIFACT_BYTES + 65_536);
      if (
        !body ||
        !isValidId(body.checkpointId) ||
        !isValidId(body.taskId) ||
        !isValidId(body.trackId) ||
        typeof body.taskVersion !== "number" || !Number.isInteger(body.taskVersion) || body.taskVersion < 1 ||
        typeof body.attemptGeneration !== "number" || !Number.isInteger(body.attemptGeneration) ||
        typeof body.baseRevision !== "string" || !body.baseRevision.trim() ||
        typeof body.targetRef !== "string" || !body.targetRef.trim() ||
        typeof body.digestSha256 !== "string" || !/^[a-f0-9]{64}$/i.test(body.digestSha256)
      ) {
        return waveError("bad_checkpoint", 400);
      }

      const rawPaths = isStringArray(body.changedPaths) ? body.changedPaths : [];
      const changedPaths: string[] = [];
      for (const p of rawPaths) {
        const normalized = normalizeRepoPath(p);
        if (!normalized) return waveError("bad_path", 400);
        changedPaths.push(normalized);
      }

      let artifactBytes: Uint8Array | undefined;
      if (typeof body.artifactBase64 === "string") {
        artifactBytes = decodeBase64Bytes(body.artifactBase64);
        if (!artifactBytes) return waveError("bad_artifact", 400);
        const actual = await sha256Hex(artifactBytes);
        if (actual.toLowerCase() !== body.digestSha256.toLowerCase()) {
          return waveError("digest_mismatch", 422);
        }
      }

      const list = (key: string) => (isStringArray(body[key]) ? body[key] : []);
      const effects = Array.isArray(body.outstandingEffects) ? body.outstandingEffects : [];
      const recoverable = artifactBytes !== undefined;

      const digestHex = body.digestSha256.toLowerCase();
      return this.storage.transactionSync(() => {
        this.sql.exec(
          `INSERT OR REPLACE INTO project_checkpoints VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
          body.checkpointId,
          projectId,
          typeof body.initiativeId === "string" && isValidId(body.initiativeId) ? body.initiativeId : null,
          body.taskId,
          body.taskVersion,
          body.trackId,
          body.attemptGeneration,
          body.baseRevision,
          typeof body.candidateRevision === "string" ? body.candidateRevision : null,
          body.targetRef,
          digestHex,
          artifactBytes?.byteLength ?? 0,
          JSON.stringify(changedPaths),
          JSON.stringify(list("checkResults")),
          JSON.stringify(list("blockers")),
          JSON.stringify(effects),
          typeof body.nextSafeAction === "string" ? body.nextSafeAction.slice(0, 512) : null,
          JSON.stringify(list("audience")),
          userId,
          now,
          recoverable ? 1 : 0,
        );
        if (artifactBytes !== undefined) {
          this.sql.exec(
            "INSERT OR REPLACE INTO project_checkpoint_artifacts VALUES (?, ?)",
            body.checkpointId,
            artifactBytes,
          );
        }
        const saved = this.sql.exec<CheckpointRow>(
          "SELECT * FROM project_checkpoints WHERE checkpoint_id = ?",
          body.checkpointId,
        ).one();
        return waveJson(toView(saved), 201);
      });
    }

    const match = /^\/checkpoints\/([A-Za-z0-9_.:-]{1,128})(\/artifact)?$/.exec(path);
    if (match && request.method === "GET") {
      if (!canRead) return waveError("forbidden", 403);
      const checkpointId = match[1];
      const wantsArtifact = match[2] === "/artifact";
      const row = this.sql.exec<CheckpointRow>(
        "SELECT * FROM project_checkpoints WHERE checkpoint_id = ?",
        checkpointId,
      ).toArray()[0];
      if (!row) return waveError("not_found", 404);
      if (!audienceAllows(parseJson<string[]>(row.audience, []), userId, isOwner)) {
        return waveError("forbidden", 403);
      }
      if (!wantsArtifact) return waveJson(toView(row));
      const art = this.sql.exec<{ artifact_bytes: ArrayBuffer }>(
        "SELECT artifact_bytes FROM project_checkpoint_artifacts WHERE checkpoint_id = ?",
        checkpointId,
      ).toArray()[0];
      if (!art) return waveError("artifact_unavailable", 404);
      const bytes = new Uint8Array(art.artifact_bytes);
      const actual = await sha256Hex(bytes);
      if (actual !== row.digest_sha256) {
        return waveError("artifact_corrupt", 500);
      }
      return waveJson({
        checkpointId,
        baseRevision: row.base_revision,
        digestSha256: row.digest_sha256,
        artifactBase64: encodeBase64Bytes(bytes),
      });
    }

    return undefined;
  }
}
