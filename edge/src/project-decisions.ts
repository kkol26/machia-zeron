/**
 * M3 — Persistent initiatives and versioned decision records.
 *
 * Superseded, stale, and conflicting decisions stay in history while being
 * flagged so callers exclude them from active instructions.
 */
import { audienceAllows, isStringArray, isValidId, normalizeRepoPath, paginate, readJsonObject, waveError, waveJson } from "./project-util";

export type DecisionStatus = "proposed" | "accepted" | "superseded" | "conflicting" | "stale";
export type AnchorState = "valid" | "renamed" | "deleted" | "revisionChanged" | "unknown";

type DecisionRow = {
  decision_id: string;
  version: number;
  project_id: string;
  title: string;
  rationale: string;
  rejected_alternatives: string;
  audience: string;
  required_approvers: string;
  initiative_id: string | null;
  paths: string;
  symbols: string;
  anchor_revision: string | null;
  anchor_state: AnchorState;
  evidence: string;
  status: DecisionStatus;
  superseded_by: string | null;
  author: string;
  created_at_ms: number;
  updated_at_ms: number;
};

type VoteRow = {
  decision_id: string;
  decision_version: number;
  actor_id: string;
  approve: number;
  rationale: string | null;
  voted_at_ms: number;
};

type InitiativeRow = {
  initiative_id: string;
  project_id: string;
  title: string;
  objective: string;
  creator: string;
  plan_version: number;
  status: string;
  requirements: string;
  constraints: string;
  success_criteria: string;
  unresolved_questions: string;
  next_actions: string;
  task_ids: string;
  decision_ids: string;
  audience: string;
  updated_at_ms: number;
};

function parseList(raw: string): string[] {
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed.filter((x): x is string => typeof x === "string") : [];
  } catch {
    return [];
  }
}

export class ProjectDecisions {
  private readonly sql: SqlStorage;

  constructor(private readonly storage: DurableObjectStorage, enabled = true) {
    this.sql = storage.sql;
    if (!enabled) return;
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS project_initiatives (
        initiative_id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL,
        title TEXT NOT NULL,
        objective TEXT NOT NULL,
        creator TEXT NOT NULL,
        plan_version INTEGER NOT NULL,
        status TEXT NOT NULL,
        requirements TEXT NOT NULL,
        constraints TEXT NOT NULL,
        success_criteria TEXT NOT NULL,
        unresolved_questions TEXT NOT NULL,
        next_actions TEXT NOT NULL,
        task_ids TEXT NOT NULL,
        decision_ids TEXT NOT NULL,
        audience TEXT NOT NULL,
        updated_at_ms INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS project_decisions (
        decision_id TEXT NOT NULL,
        version INTEGER NOT NULL,
        project_id TEXT NOT NULL,
        title TEXT NOT NULL,
        rationale TEXT NOT NULL,
        rejected_alternatives TEXT NOT NULL,
        audience TEXT NOT NULL,
        required_approvers TEXT NOT NULL,
        initiative_id TEXT,
        paths TEXT NOT NULL,
        symbols TEXT NOT NULL,
        anchor_revision TEXT,
        anchor_state TEXT NOT NULL,
        evidence TEXT NOT NULL,
        status TEXT NOT NULL,
        superseded_by TEXT,
        author TEXT NOT NULL,
        created_at_ms INTEGER NOT NULL,
        updated_at_ms INTEGER NOT NULL,
        PRIMARY KEY (decision_id, version)
      );
      CREATE TABLE IF NOT EXISTS project_decision_votes (
        decision_id TEXT NOT NULL,
        decision_version INTEGER NOT NULL,
        actor_id TEXT NOT NULL,
        approve INTEGER NOT NULL,
        rationale TEXT,
        voted_at_ms INTEGER NOT NULL,
        PRIMARY KEY (decision_id, decision_version, actor_id)
      );
    `);
  }

  private viewDecision(row: DecisionRow) {
    const votes = this.sql.exec<VoteRow>(
      "SELECT * FROM project_decision_votes WHERE decision_id = ? AND decision_version = ? ORDER BY voted_at_ms",
      row.decision_id,
      row.version,
    ).toArray().map(v => ({
      actorId: v.actor_id,
      decisionVersion: v.decision_version,
      approve: v.approve === 1,
      ...(v.rationale ? { rationale: v.rationale } : {}),
      votedAtMs: v.voted_at_ms,
    }));
    const activeGuidance = row.status === "accepted" && !row.superseded_by && row.anchor_state === "valid";
    return {
      decisionId: row.decision_id,
      projectId: row.project_id,
      version: row.version,
      title: row.title,
      rationale: row.rationale,
      rejectedAlternatives: parseList(row.rejected_alternatives),
      audience: parseList(row.audience),
      requiredApprovers: parseList(row.required_approvers),
      votes,
      ...(row.initiative_id ? { initiativeId: row.initiative_id } : {}),
      paths: parseList(row.paths),
      symbols: parseList(row.symbols),
      ...(row.anchor_revision ? { anchorRevision: row.anchor_revision } : {}),
      anchorState: row.anchor_state,
      evidence: parseList(row.evidence),
      status: row.status,
      ...(row.superseded_by ? { supersededBy: row.superseded_by } : {}),
      author: row.author,
      createdAtMs: row.created_at_ms,
      updatedAtMs: row.updated_at_ms,
      activeGuidance,
    };
  }

  private viewInitiative(row: InitiativeRow) {
    return {
      initiativeId: row.initiative_id,
      projectId: row.project_id,
      title: row.title,
      objective: row.objective,
      creator: row.creator,
      planVersion: row.plan_version,
      status: row.status,
      requirements: parseList(row.requirements),
      constraints: parseList(row.constraints),
      successCriteria: parseList(row.success_criteria),
      unresolvedQuestions: parseList(row.unresolved_questions),
      nextActions: parseList(row.next_actions),
      taskIds: parseList(row.task_ids),
      decisionIds: parseList(row.decision_ids),
      audience: parseList(row.audience),
      updatedAtMs: row.updated_at_ms,
    };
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

    if (path === "/initiatives" && request.method === "GET") {
      if (!canRead) return waveError("forbidden", 403);
      const rows = this.sql.exec<InitiativeRow>(
        "SELECT * FROM project_initiatives ORDER BY updated_at_ms DESC",
      ).toArray().filter(r => audienceAllows(parseList(r.audience), userId, isOwner));
      return waveJson(paginate(rows.map(r => this.viewInitiative(r)), url.searchParams.get("cursor"), url.searchParams.get("limit")));
    }

    if (path === "/initiatives" && request.method === "POST") {
      if (!canWrite) return waveError("forbidden", 403);
      const body = await readJsonObject(request, 65_536);
      if (!body || !isValidId(body.initiativeId) || typeof body.title !== "string" || !body.title.trim()) {
        return waveError("bad_initiative", 400);
      }
      const existing = this.sql.exec<InitiativeRow>(
        "SELECT * FROM project_initiatives WHERE initiative_id = ?",
        body.initiativeId,
      ).toArray()[0];
      const nextVersion = existing ? existing.plan_version + 1 : 1;
      const list = (key: string) => (isStringArray(body[key]) ? body[key] : []);
      this.sql.exec(
        `INSERT OR REPLACE INTO project_initiatives VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        body.initiativeId,
        projectId,
        body.title.trim().slice(0, 256),
        typeof body.objective === "string" ? body.objective.slice(0, 4096) : "",
        existing?.creator ?? userId,
        nextVersion,
        typeof body.status === "string" ? body.status : "active",
        JSON.stringify(list("requirements")),
        JSON.stringify(list("constraints")),
        JSON.stringify(list("successCriteria")),
        JSON.stringify(list("unresolvedQuestions")),
        JSON.stringify(list("nextActions")),
        JSON.stringify(list("taskIds")),
        JSON.stringify(list("decisionIds")),
        JSON.stringify(list("audience")),
        now,
      );
      const saved = this.sql.exec<InitiativeRow>(
        "SELECT * FROM project_initiatives WHERE initiative_id = ?",
        body.initiativeId,
      ).one();
      return waveJson(this.viewInitiative(saved), existing ? 200 : 201);
    }

    if (path === "/decisions" && request.method === "GET") {
      if (!canRead) return waveError("forbidden", 403);
      const activeOnly = url.searchParams.get("activeOnly") === "1";
      const includeHistory = url.searchParams.get("history") === "1";
      const initiativeFilter = url.searchParams.get("initiativeId");
      const all = this.sql.exec<DecisionRow>(
        "SELECT * FROM project_decisions ORDER BY decision_id ASC, version DESC",
      ).toArray();

      const filtered = all.filter(r => audienceAllows(parseList(r.audience), userId, isOwner));
      const latestOnly: DecisionRow[] = [];
      const seen = new Set<string>();
      for (const row of filtered) {
        if (!includeHistory && seen.has(row.decision_id)) continue;
        seen.add(row.decision_id);
        if (initiativeFilter && row.initiative_id !== initiativeFilter) continue;
        const view = this.viewDecision(row);
        if (activeOnly && !view.activeGuidance) continue;
        latestOnly.push(row);
      }
      return waveJson(
        paginate(
          latestOnly.map(r => this.viewDecision(r)),
          url.searchParams.get("cursor"),
          url.searchParams.get("limit"),
        ),
      );
    }

    if (path === "/decisions" && request.method === "POST") {
      if (!canWrite) return waveError("forbidden", 403);
      const body = await readJsonObject(request, 65_536);
      if (!body || !isValidId(body.decisionId) || typeof body.title !== "string" || !body.title.trim()) {
        return waveError("bad_decision", 400);
      }
      const rawPaths = isStringArray(body.paths) ? body.paths : [];
      const paths: string[] = [];
      for (const p of rawPaths) {
        const normalized = normalizeRepoPath(p);
        if (!normalized) return waveError("bad_path", 400);
        paths.push(normalized);
      }
      const list = (key: string) => (isStringArray(body[key]) ? body[key] : []);
      const supersedesId = typeof body.supersedesId === "string" && isValidId(body.supersedesId)
        ? body.supersedesId
        : null;
      const decisionId = body.decisionId;
      const decisionTitle = typeof body.title === "string" ? body.title.trim().slice(0, 256) : "";
      const rationale = typeof body.rationale === "string" ? body.rationale.slice(0, 8192) : "";
      const initiativeId = typeof body.initiativeId === "string" && isValidId(body.initiativeId) ? body.initiativeId : null;
      const anchorRevision = typeof body.anchorRevision === "string" ? body.anchorRevision.slice(0, 128) : null;
      const status: DecisionStatus =
        body.status === "accepted" || body.status === "proposed" ? body.status : "proposed";
      const rejected = list("rejectedAlternatives");
      const audience = list("audience");
      const approvers = list("requiredApprovers");
      const symbols = list("symbols");
      const evidence = list("evidence");

      return this.storage.transactionSync(() => {
        const latest = this.sql.exec<DecisionRow>(
          "SELECT * FROM project_decisions WHERE decision_id = ? ORDER BY version DESC LIMIT 1",
          decisionId,
        ).toArray()[0];
        const version = latest ? latest.version + 1 : 1;
        if (latest && latest.status !== "superseded") {
          this.sql.exec(
            "UPDATE project_decisions SET status = 'superseded', superseded_by = ?, updated_at_ms = ? WHERE decision_id = ? AND version = ?",
            `${decisionId}@v${version}`,
            now,
            decisionId,
            latest.version,
          );
        }
        if (supersedesId) {
          this.sql.exec(
            "UPDATE project_decisions SET status = 'superseded', superseded_by = ?, updated_at_ms = ? WHERE decision_id = ? AND superseded_by IS NULL",
            decisionId,
            now,
            supersedesId,
          );
        }
        this.sql.exec(
          `INSERT INTO project_decisions VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'valid', ?, ?, NULL, ?, ?, ?)`,
          decisionId,
          version,
          projectId,
          decisionTitle,
          rationale,
          JSON.stringify(rejected),
          JSON.stringify(audience),
          JSON.stringify(approvers),
          initiativeId,
          JSON.stringify(paths),
          JSON.stringify(symbols),
          anchorRevision,
          JSON.stringify(evidence),
          status,
          userId,
          now,
          now,
        );
        const saved = this.sql.exec<DecisionRow>(
          "SELECT * FROM project_decisions WHERE decision_id = ? AND version = ?",
          decisionId,
          version,
        ).one();
        return waveJson(this.viewDecision(saved), 201);
      });
    }

    if (path === "/decisions/vote" && request.method === "POST") {
      if (!canWrite) return waveError("forbidden", 403);
      const body = await readJsonObject(request, 8_192);
      if (
        !body ||
        !isValidId(body.decisionId) ||
        typeof body.version !== "number" || !Number.isInteger(body.version) || body.version < 1 ||
        typeof body.approve !== "boolean"
      ) {
        return waveError("bad_vote", 400);
      }
      const decisionId = body.decisionId;
      const version = body.version;
      const approve = body.approve;
      return this.storage.transactionSync(() => {
        const row = this.sql.exec<DecisionRow>(
          "SELECT * FROM project_decisions WHERE decision_id = ? AND version = ?",
          decisionId,
          version,
        ).toArray()[0];
        if (!row) return waveError("not_found", 404);
        if (!audienceAllows(parseList(row.audience), userId, isOwner)) return waveError("forbidden", 403);
        const latest = this.sql.exec<{ max_v: number }>(
          "SELECT MAX(version) AS max_v FROM project_decisions WHERE decision_id = ?",
          decisionId,
        ).one().max_v;
        if (latest !== version) {
          return waveError("stale_decision_version", 409, "votes on superseded versions are rejected");
        }
        this.sql.exec(
          "INSERT OR REPLACE INTO project_decision_votes VALUES (?, ?, ?, ?, ?, ?)",
          decisionId,
          version,
          userId,
          approve ? 1 : 0,
          typeof body.rationale === "string" ? body.rationale.slice(0, 1024) : null,
          now,
        );
        const votes = this.sql.exec<VoteRow>(
          "SELECT * FROM project_decision_votes WHERE decision_id = ? AND decision_version = ?",
          decisionId,
          version,
        ).toArray();
        const hasApprove = votes.some(v => v.approve === 1);
        const hasReject = votes.some(v => v.approve === 0);
        const required = parseList(row.required_approvers);
        let nextStatus: DecisionStatus = row.status;
        if (hasApprove && hasReject) {
          nextStatus = "conflicting";
        } else if (hasApprove && required.every(req => votes.some(v => v.actor_id === req && v.approve === 1))) {
          nextStatus = "accepted";
        }
        this.sql.exec(
          "UPDATE project_decisions SET status = ?, updated_at_ms = ? WHERE decision_id = ? AND version = ?",
          nextStatus,
          now,
          decisionId,
          version,
        );
        const updated = this.sql.exec<DecisionRow>(
          "SELECT * FROM project_decisions WHERE decision_id = ? AND version = ?",
          decisionId,
          version,
        ).one();
        return waveJson(this.viewDecision(updated));
      });
    }

    if (path === "/decisions/anchor" && request.method === "POST") {
      if (!canWrite) return waveError("forbidden", 403);
      const body = await readJsonObject(request, 8_192);
      const validStates: AnchorState[] = ["valid", "renamed", "deleted", "revisionChanged", "unknown"];
      if (
        !body ||
        !isValidId(body.decisionId) ||
        typeof body.version !== "number" || !Number.isInteger(body.version) ||
        !validStates.includes(body.anchorState as AnchorState)
      ) {
        return waveError("bad_anchor", 400);
      }
      const anchorState = body.anchorState as AnchorState;
      return this.storage.transactionSync(() => {
        const row = this.sql.exec<DecisionRow>(
          "SELECT * FROM project_decisions WHERE decision_id = ? AND version = ?",
          body.decisionId,
          body.version,
        ).toArray()[0];
        if (!row) return waveError("not_found", 404);
        const status: DecisionStatus = anchorState === "valid" ? row.status : "stale";
        this.sql.exec(
          "UPDATE project_decisions SET anchor_state = ?, status = ?, updated_at_ms = ? WHERE decision_id = ? AND version = ?",
          anchorState,
          status,
          now,
          row.decision_id,
          row.version,
        );
        const updated = this.sql.exec<DecisionRow>(
          "SELECT * FROM project_decisions WHERE decision_id = ? AND version = ?",
          row.decision_id,
          row.version,
        ).one();
        return waveJson(this.viewDecision(updated));
      });
    }

    return undefined;
  }
}
