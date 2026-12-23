/**
 * M8 — Idempotent delivery receipts and once-only dependent release tracking.
 *
 * Lost acknowledgements replay the exact existing receipt without creating a
 * second verified integration or releasing a dependent task twice.
 */
import type { ProjectActivity } from "./project-activity";
import type { ProjectGrants } from "./project-grants";
import type { ProjectSymbols } from "./project-symbols";
import { isStringArray, isValidId, paginate, readJsonObject, waveError, waveJson } from "./project-util";

export type DeliveryStatus = "pending" | "verifying" | "verified" | "disputed" | "rejected" | "unconfirmed";

type ReceiptRow = {
  operation_key: string;
  project_id: string;
  repository: string;
  target_ref: string;
  task_id: string;
  track_id: string;
  grant_fence: number;
  previous_revision: string;
  candidate_revision: string;
  resulting_revision: string | null;
  actor_id: string;
  device_id: string;
  status: DeliveryStatus;
  verification_evidence: string;
  dispute_reason: string | null;
  created_at_ms: number;
  updated_at_ms: number;
};

type DependentReleaseRow = {
  prerequisite_task_id: string;
  dependent_task_id: string;
  verified_revision: string;
  released_at_ms: number;
};

function parseEvidence(raw: string): string[] {
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed.filter((x): x is string => typeof x === "string") : [];
  } catch {
    return [];
  }
}

function toView(row: ReceiptRow) {
  return {
    operationKey: row.operation_key,
    projectId: row.project_id,
    repository: row.repository,
    targetRef: row.target_ref,
    taskId: row.task_id,
    trackId: row.track_id,
    grantFence: row.grant_fence,
    previousRevision: row.previous_revision,
    candidateRevision: row.candidate_revision,
    ...(row.resulting_revision ? { resultingRevision: row.resulting_revision } : {}),
    actorId: row.actor_id,
    deviceId: row.device_id,
    status: row.status,
    verificationEvidence: parseEvidence(row.verification_evidence),
    ...(row.dispute_reason ? { disputeReason: row.dispute_reason } : {}),
    createdAtMs: row.created_at_ms,
    updatedAtMs: row.updated_at_ms,
  };
}

export class ProjectReceipts {
  private readonly sql: SqlStorage;

  constructor(private readonly storage: DurableObjectStorage, enabled = true) {
    this.sql = storage.sql;
    if (!enabled) return;
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS project_delivery_receipts (
        operation_key TEXT PRIMARY KEY,
        project_id TEXT NOT NULL,
        repository TEXT NOT NULL,
        target_ref TEXT NOT NULL,
        task_id TEXT NOT NULL,
        track_id TEXT NOT NULL,
        grant_fence INTEGER NOT NULL,
        previous_revision TEXT NOT NULL,
        candidate_revision TEXT NOT NULL,
        resulting_revision TEXT,
        actor_id TEXT NOT NULL,
        device_id TEXT NOT NULL,
        status TEXT NOT NULL,
        verification_evidence TEXT NOT NULL,
        dispute_reason TEXT,
        created_at_ms INTEGER NOT NULL,
        updated_at_ms INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS project_dependent_releases (
        prerequisite_task_id TEXT NOT NULL,
        dependent_task_id TEXT NOT NULL,
        verified_revision TEXT NOT NULL,
        released_at_ms INTEGER NOT NULL,
        PRIMARY KEY (prerequisite_task_id, dependent_task_id, verified_revision)
      );
    `);
  }

  async route(
    path: string,
    request: Request,
    projectId: string,
    userId: string,
    canRead: boolean,
    canIntegrate: boolean,
    grants: ProjectGrants,
    activity: ProjectActivity,
    symbols: ProjectSymbols,
  ): Promise<Response | undefined> {
    const url = new URL(request.url);
    const now = Date.now();

    if (path === "/receipts" && request.method === "GET") {
      if (!canRead) return waveError("forbidden", 403);
      const taskFilter = url.searchParams.get("taskId");
      const statusFilter = url.searchParams.get("status");
      let rows = this.sql.exec<ReceiptRow>(
        "SELECT * FROM project_delivery_receipts ORDER BY updated_at_ms DESC",
      ).toArray();
      if (taskFilter) rows = rows.filter(r => r.task_id === taskFilter);
      if (statusFilter) rows = rows.filter(r => r.status === statusFilter);
      return waveJson(paginate(rows.map(toView), url.searchParams.get("cursor"), url.searchParams.get("limit")));
    }

    if (path === "/receipts" && request.method === "POST") {
      if (!canIntegrate) return waveError("forbidden", 403);
      const body = await readJsonObject(request, 32_768);
      if (
        !body ||
        !isValidId(body.operationKey) ||
        !isValidId(body.repository) ||
        typeof body.targetRef !== "string" || !body.targetRef.trim() ||
        !isValidId(body.taskId) ||
        !isValidId(body.trackId) ||
        typeof body.grantFence !== "number" || !Number.isInteger(body.grantFence) ||
        typeof body.previousRevision !== "string" || !body.previousRevision.trim() ||
        typeof body.candidateRevision !== "string" || !body.candidateRevision.trim() ||
        !isValidId(body.deviceId)
      ) {
        return waveError("bad_receipt", 400);
      }
      const unattended = body.unattended === true;
      const evidence = isStringArray(body.verificationEvidence) ? body.verificationEvidence : [];
      const resultingRevision = typeof body.resultingRevision === "string" && body.resultingRevision.trim()
        ? body.resultingRevision.trim()
        : null;
      const validStatuses: DeliveryStatus[] = ["pending", "verifying", "verified", "disputed", "rejected", "unconfirmed"];
      const requestedStatus: DeliveryStatus = validStatuses.includes(body.status as DeliveryStatus)
        ? (body.status as DeliveryStatus)
        : "pending";
      const opKey = body.operationKey;
      const repository = body.repository;
      const targetRef = body.targetRef.trim();
      const previousRevision = body.previousRevision.trim();
      const taskId = body.taskId;
      const trackId = body.trackId;
      const fence = body.grantFence;
      const candidate = body.candidateRevision.trim();
      const deviceId = body.deviceId;
      const disputeReason = typeof body.disputeReason === "string" ? body.disputeReason.slice(0, 512) : null;
      const settledPaths = isStringArray(body.settledPaths) ? body.settledPaths : undefined;

      return this.storage.transactionSync(() => {
        const existing = this.sql.exec<ReceiptRow>(
          "SELECT * FROM project_delivery_receipts WHERE operation_key = ?",
          opKey,
        ).toArray()[0];
        if (existing) {
          if (existing.candidate_revision !== candidate) {
            return waveError("operation_key_conflict", 409, "different candidate revision for existing operation key");
          }
          return waveJson({ receipt: toView(existing), dup: true });
        }

        if (unattended && !grants.hasActiveUnattendedGrant(taskId, trackId, now)) {
          return waveError("unattended_grant_required", 403);
        }
        if (requestedStatus === "verified" && !grants.isFenceValid(taskId, trackId, fence, userId, now)) {
          return waveError("stale_or_invalid_grant_fence", 409);
        }
        if (requestedStatus === "verified" && !resultingRevision) {
          return waveError("missing_resulting_revision", 400);
        }

        this.sql.exec(
          `INSERT INTO project_delivery_receipts VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
          opKey,
          projectId,
          repository,
          targetRef,
          taskId,
          trackId,
          fence,
          previousRevision,
          candidate,
          resultingRevision,
          userId,
          deviceId,
          requestedStatus,
          JSON.stringify(evidence),
          disputeReason,
          now,
          now,
        );

        let settledScopesRetired = 0;
        let settledDeltasRetired = 0;
        if (requestedStatus === "verified") {
          settledScopesRetired = activity.retireByTarget(repository, targetRef, settledPaths);
          settledDeltasRetired = symbols.retireByTarget(repository, targetRef, settledPaths);
        }

        const saved = this.sql.exec<ReceiptRow>(
          "SELECT * FROM project_delivery_receipts WHERE operation_key = ?",
          opKey,
        ).one();
        return waveJson({
          receipt: toView(saved),
          dup: false,
          settledScopesRetired,
          settledDeltasRetired,
        }, 201);
      });
    }

    if (path === "/receipts/release-dependent" && request.method === "POST") {
      if (!canIntegrate) return waveError("forbidden", 403);
      const body = await readJsonObject(request, 8_192);
      if (
        !body ||
        !isValidId(body.prerequisiteTaskId) ||
        !isValidId(body.dependentTaskId) ||
        typeof body.verifiedRevision !== "string" || !body.verifiedRevision.trim()
      ) {
        return waveError("bad_release_dependent", 400);
      }
      const prereq = body.prerequisiteTaskId;
      const dep = body.dependentTaskId;
      const rev = body.verifiedRevision.trim();

      return this.storage.transactionSync(() => {
        const receipt = this.sql.exec<ReceiptRow>(
          "SELECT * FROM project_delivery_receipts WHERE task_id = ? AND resulting_revision = ? AND status = 'verified' LIMIT 1",
          prereq,
          rev,
        ).toArray()[0];
        if (!receipt) {
          return waveError("unverified_prerequisite", 409, "prerequisite has no verified receipt for this target revision");
        }
        const existing = this.sql.exec<DependentReleaseRow>(
          "SELECT * FROM project_dependent_releases WHERE prerequisite_task_id = ? AND dependent_task_id = ? AND verified_revision = ?",
          prereq,
          dep,
          rev,
        ).toArray()[0];
        if (existing) {
          return waveJson({
            prerequisiteTaskId: prereq,
            dependentTaskId: dep,
            verifiedRevision: rev,
            releasedAtMs: existing.released_at_ms,
            alreadyReleased: true,
          });
        }
        this.sql.exec(
          "INSERT INTO project_dependent_releases VALUES (?, ?, ?, ?)",
          prereq,
          dep,
          rev,
          now,
        );
        return waveJson({
          prerequisiteTaskId: prereq,
          dependentTaskId: dep,
          verifiedRevision: rev,
          releasedAtMs: now,
          alreadyReleased: false,
        }, 201);
      });
    }

    return undefined;
  }
}
