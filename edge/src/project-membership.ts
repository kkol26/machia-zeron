import { getMeta, setMeta } from "./chat-log";
import { readCapped } from "./read-capped";

export const permissionKeys = [
  "boardRead", "boardWrite", "pathsRead", "sourceRead", "inviteManage",
  "decisionWrite", "executionRequest", "integrationRequest", "spend",
] as const;
export type ProjectPermission = typeof permissionKeys[number];
export type ProjectPermissions = Record<ProjectPermission, boolean>;
export type ProjectRole = "owner" | "member" | "communityContributor";
type EditableRole = Exclude<ProjectRole, "owner">;

interface Identity { userId: string; orgId: string | null }
interface Project { orgId: string; projectId: string }
interface Member extends Identity { role: ProjectRole; permissions: ProjectPermissions }
interface Preset { role: ProjectRole; permissions: ProjectPermissions }
interface Access { project: Project; revision: number; member: Member; roles: Preset[] }
type MemberRow = { user_id: string; org_id: string | null; role: ProjectRole };
type InviteRow = { issuer: string; role: EditableRole; expires_at: number; created_revision: number };

const roleNames = ["owner", "member", "communityContributor"] as const;
const editableRole = (role: unknown): role is EditableRole => role === "member" || role === "communityContributor";
const idPattern = /^[A-Za-z0-9_.:-]{1,128}$/;
const tokenPattern = /^[a-f0-9]{64}$/;

function defaultPermissions(role: ProjectRole): ProjectPermissions {
  return Object.fromEntries(permissionKeys.map(key => [
    key, role === "owner" || key === "boardRead" || (role === "member" && key === "boardWrite"),
  ])) as ProjectPermissions;
}

function parsePermissions(value: unknown): ProjectPermissions | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return;
  const keys = Object.keys(value);
  if (keys.length !== permissionKeys.length) return;
  const booleans = value as Record<string, unknown>;
  if (!permissionKeys.every(key => Object.hasOwn(booleans, key) && typeof booleans[key] === "boolean")) return;
  return value as ProjectPermissions;
}

async function digest(token: string): Promise<string> {
  const bytes = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token));
  return Array.from(new Uint8Array(bytes), byte => byte.toString(16).padStart(2, "0")).join("");
}

export function membershipJson(body: unknown, status = 200): Response {
  return Response.json(body, { status, headers: { "cache-control": "no-store" } });
}

export function membershipError(error: string, status: number): Response {
  return membershipJson({ error }, status);
}

async function readObject(request: Request): Promise<Record<string, unknown> | undefined> {
  try {
    const bytes = await readCapped(request, 8192);
    if (!bytes) return;
    const value = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes));
    if (value && typeof value === "object" && !Array.isArray(value)) return value;
  } catch {
    return;
  }
}

export class ProjectMembership {
  private readonly sql: SqlStorage;

  constructor(private readonly storage: DurableObjectStorage, enabled: boolean) {
    this.sql = storage.sql;
    if (!enabled) return;
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS project_members (
        user_id TEXT PRIMARY KEY, org_id TEXT, role TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS project_role_presets (
        role TEXT PRIMARY KEY, permissions TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS project_invites (
        token_digest TEXT PRIMARY KEY, issuer TEXT NOT NULL, role TEXT NOT NULL, expires_at INTEGER NOT NULL,
        created_revision INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS project_member_revocations (
        user_id TEXT PRIMARY KEY, revision INTEGER NOT NULL
      );
    `);
  }

  member(userId: string): Member | undefined {
    const row = this.sql.exec<MemberRow>(
      "SELECT user_id, org_id, role FROM project_members WHERE user_id = ?", userId,
    ).toArray()[0];
    if (!row) return;
    return this.memberFromRow(row);
  }

  allows(userId: string, permission: ProjectPermission): boolean {
    return this.member(userId)?.permissions[permission] === true;
  }

  private permissions(role: ProjectRole): ProjectPermissions {
    if (role === "owner") return defaultPermissions(role);
    const row = this.sql.exec<{ permissions: string }>(
      "SELECT permissions FROM project_role_presets WHERE role = ?", role,
    ).toArray()[0];
    return row ? JSON.parse(row.permissions) as ProjectPermissions : defaultPermissions(role);
  }

  private memberFromRow(row: MemberRow): Member {
    return { userId: row.user_id, orgId: row.org_id, role: row.role, permissions: this.permissions(row.role) };
  }

  revision(): number {
    return Number(getMeta(this.sql, "projectMembershipRevision") ?? "0");
  }

  private bumpRevision(): number {
    const next = this.revision() + 1;
    setMeta(this.sql, "projectMembershipRevision", String(next));
    return next;
  }

  private access(member: Member, project: Project): Access {
    return {
      project, revision: this.revision(), member,
      roles: roleNames.map(role => ({ role, permissions: this.permissions(role) })),
    };
  }

  private canInvite(user: string, role: EditableRole): boolean {
    const member = this.member(user);
    if (!member?.permissions.inviteManage) return false;
    // An invite manager can only delegate a preset contained in their own rights.
    const target = this.permissions(role);
    return permissionKeys.every(key => !target[key] || member.permissions[key]);
  }

  async route(
    path: string,
    request: Request,
    project: Project,
    actor: Identity,
    canBootstrap: boolean,
    membershipChanged: () => void,
  ): Promise<Response | undefined> {
    const method = request.method;
    if (path === "/initialize" && method === "POST") {
      await readObject(request);
      if (!canBootstrap) return membershipError("forbidden", 403);
      return this.storage.transactionSync(() => {
        if (!this.revision()) {
          this.sql.exec("INSERT INTO project_members VALUES (?, ?, 'owner')", actor.userId, actor.orgId);
          this.bumpRevision();
        }
        const member = this.member(actor.userId);
        return member?.role === "owner" ? membershipJson(this.access(member, project)) : membershipError("forbidden", 403);
      });
    }
    if (path === "/provision" && method === "POST") {
      if (!actor.orgId || actor.orgId !== project.orgId) return membershipError("forbidden", 403);
      const body = await readObject(request);
      const projectName = body?.projectName;
      if (typeof projectName !== "string" || projectName.trim().length === 0 || projectName.length > 128) {
        return membershipError("bad_project_name", 400);
      }
      return this.storage.transactionSync(() => {
        if (this.revision() > 0) return membershipError("already_provisioned", 409);
        this.sql.exec("INSERT INTO project_members VALUES (?, ?, 'owner')", actor.userId, actor.orgId);
        setMeta(this.sql, "projectName", projectName.trim());
        this.bumpRevision();
        const member = this.member(actor.userId)!;
        return membershipJson(this.access(member, project), 201);
      });
    }
    if (path === "/access" && method === "GET") {
      const member = this.member(actor.userId);
      return member ? membershipJson(this.access(member, project)) : membershipError("forbidden", 403);
    }
    if (path === "/members" && method === "GET") {
      if (this.member(actor.userId)?.role !== "owner") return membershipError("forbidden", 403);
      const members = this.sql.exec<MemberRow>("SELECT user_id, org_id, role FROM project_members ORDER BY user_id")
        .toArray().map(row => this.memberFromRow(row));
      return membershipJson({ members, revision: this.revision() });
    }
    if (path === "/invites" && method === "POST") {
      if (!this.allows(actor.userId, "inviteManage")) return membershipError("forbidden", 403);
      const body = await readObject(request);
      const role = body?.role;
      const ttl = body?.expiresInSeconds;
      if (!editableRole(role) || typeof ttl !== "number" || !Number.isInteger(ttl) || ttl < 60 || ttl > 86400) {
        return membershipError("bad_invite", 400);
      }
      const token = (crypto.randomUUID() + crypto.randomUUID()).replaceAll("-", "");
      const fingerprint = await digest(token);
      return this.storage.transactionSync(() => {
        if (!this.canInvite(actor.userId, role)) return membershipError("forbidden", 403);
        const now = Date.now();
        this.sql.exec("DELETE FROM project_invites WHERE expires_at <= ?", now);
        const count = this.sql.exec<{ total: number }>("SELECT COUNT(*) AS total FROM project_invites").one().total;
        if (count >= 100) return membershipError("invite_limit", 429);
        const expiresAt = now + ttl * 1000;
        this.sql.exec(
          "INSERT INTO project_invites VALUES (?, ?, ?, ?, ?)",
          fingerprint, actor.userId, role, expiresAt, this.revision(),
        );
        return membershipJson({ token, role, expiresAt }, 201);
      });
    }
    if (path === "/invite-accept" && method === "POST") {
      const body = await readObject(request);
      const token = body?.token;
      if (typeof token !== "string" || !tokenPattern.test(token)) return membershipError("invite_unavailable", 410);
      const fingerprint = await digest(token);
      return this.storage.transactionSync(() => {
        const invite = this.sql.exec<InviteRow>(
          "SELECT issuer, role, expires_at, created_revision FROM project_invites WHERE token_digest = ?", fingerprint,
        ).toArray()[0];
        const revokedAt = this.sql.exec<{ revision: number }>(
          "SELECT revision FROM project_member_revocations WHERE user_id = ?", actor.userId,
        ).toArray()[0]?.revision ?? 0;
        if (!invite || invite.expires_at <= Date.now() || invite.created_revision < revokedAt ||
            !this.canInvite(invite.issuer, invite.role)) {
          return membershipError("invite_unavailable", 410);
        }
        if (this.member(actor.userId)) return membershipError("already_member", 409);
        this.sql.exec("DELETE FROM project_invites WHERE token_digest = ?", fingerprint);
        this.sql.exec("INSERT INTO project_members VALUES (?, ?, ?)", actor.userId, actor.orgId, invite.role);
        this.bumpRevision();
        return membershipJson(this.access(this.member(actor.userId)!, project));
      });
    }
    if (path === "/roles" && method === "PUT") {
      if (this.member(actor.userId)?.role !== "owner") return membershipError("forbidden", 403);
      const body = await readObject(request);
      const role = body?.role;
      const permissions = parsePermissions(body?.permissions);
      if (!editableRole(role) || !permissions) return membershipError("bad_role", 400);
      const result = this.storage.transactionSync(() => {
        const member = this.member(actor.userId);
        if (member?.role !== "owner") return membershipError("forbidden", 403);
        this.sql.exec("INSERT OR REPLACE INTO project_role_presets VALUES (?, ?)", role, JSON.stringify(permissions));
        this.bumpRevision();
        return membershipJson(this.access(member, project));
      });
      if (result.ok) membershipChanged();
      return result;
    }
    if (path === "/member-revoke" && method === "POST") {
      if (this.member(actor.userId)?.role !== "owner") return membershipError("forbidden", 403);
      const body = await readObject(request);
      const userId = body?.userId;
      if (typeof userId !== "string" || !idPattern.test(userId)) return membershipError("bad_member", 400);
      const result = this.storage.transactionSync(() => {
        if (this.member(actor.userId)?.role !== "owner" || this.member(userId)?.role === "owner") {
          return membershipError("forbidden", 403);
        }
        if (!this.member(userId)) return membershipJson({ ok: true, revision: this.revision() });
        this.sql.exec("DELETE FROM project_invites WHERE issuer = ?", userId);
        this.sql.exec("DELETE FROM project_members WHERE user_id = ?", userId);
        const revision = this.bumpRevision();
        this.sql.exec("INSERT OR REPLACE INTO project_member_revocations VALUES (?, ?)", userId, revision);
        return membershipJson({ ok: true, revision });
      });
      if (result.ok) membershipChanged();
      return result;
    }
  }
}
