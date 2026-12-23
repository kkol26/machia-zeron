import { AUTH_ORG_HEADER, AUTH_USER_HEADER, type Env } from "./env";

const ID_RE = /^[A-Za-z0-9_.:-]{1,128}$/;
export const PROJECT_ORG_HEADER = "x-zeron-project-org";
export const PROJECT_ID_HEADER = "x-zeron-project-id";

/**
 * Org-scoped route for multiplayer project task pool sync:
 *   /project-tasks/:orgId/:projectId/{ws,checkpoint,rows,stats}
 */
export function projectRoute(
  request: Request,
  env: Pick<Env, "PROJECT_ROOMS">,
  userId: string,
  callerOrgId?: string,
  mode: "membership" | "legacy-fixture" = "membership"
): Promise<Response> | Response | undefined {
  const url = new URL(request.url);
  const parts = url.pathname.split("/").filter(Boolean);
  if (parts[0] !== "project-tasks") return;
  if (parts.length < 4 || parts.length > 6 || !parts[1] || !parts[2] || !parts[3]) {
    return new Response("not found", { status: 404 });
  }
  const [, orgId, projectId, ...subparts] = parts;
  const route = subparts.join("/");
  if (!ID_RE.test(orgId) || !ID_RE.test(projectId)) {
    return new Response("not found", { status: 404 });
  }
  if (mode === "legacy-fixture" && callerOrgId !== orgId) {
    return new Response(JSON.stringify({ error: "forbidden" }), {
      status: 403,
      headers: { "content-type": "application/json" },
    });
  }
  if (!env.PROJECT_ROOMS) {
    return new Response(JSON.stringify({ error: "unavailable" }), {
      status: 503,
      headers: { "content-type": "application/json" },
    });
  }
  if (route === "ws") {
    if (request.method !== "GET") return new Response("not found", { status: 404 });
    if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") {
      return new Response("expected websocket", { status: 426 });
    }
    const device = url.searchParams.get("device") ?? "";
    url.search = "";
    if (device) url.searchParams.set("device", device);
  } else {
    const routes: Record<string, string[]> = {
      checkpoint: ["GET", "POST"],
      rows: ["GET", "POST"],
      stats: ["GET"],
      access: ["GET"],
      initialize: ["POST"],
      provision: ["POST"],
      rollout: ["GET", "PUT"],
      "board/cards": ["GET", "POST"],
      invites: ["POST"],
      "invite-accept": ["POST"],
      members: ["GET"],
      roles: ["PUT"],
      "member-revoke": ["POST"],
      // M2.5–M8 wave routes
      activity: ["GET"],
      "activity/drift": ["GET"],
      "activity/publish": ["POST"],
      "activity/release": ["POST"],
      initiatives: ["GET", "POST"],
      decisions: ["GET", "POST"],
      "decisions/vote": ["POST"],
      "decisions/anchor": ["POST"],
      grants: ["GET"],
      "grants/claim": ["POST"],
      "grants/renew": ["POST"],
      "grants/validate": ["POST"],
      "grants/settle": ["POST"],
      "grants/release": ["POST"],
      checkpoints: ["GET", "POST"],
      symbols: ["GET", "POST"],
      receipts: ["GET", "POST"],
      "receipts/release-dependent": ["POST"],
    };
    const isCheckpointItem =
      request.method === "GET" &&
      subparts[0] === "checkpoints" &&
      (subparts.length === 2 || (subparts.length === 3 && subparts[2] === "artifact")) &&
      ID_RE.test(subparts[1]);
    if (!isCheckpointItem && (!Object.hasOwn(routes, route) || !routes[route].includes(request.method))) {
      return new Response("not found", { status: 404 });
    }
  }
  url.pathname = `/${route}`;
  const headers = new Headers(request.headers);
  headers.set(AUTH_USER_HEADER, userId);
  headers.set(AUTH_ORG_HEADER, callerOrgId ?? "");
  headers.set(PROJECT_ORG_HEADER, orgId);
  headers.set(PROJECT_ID_HEADER, projectId);
  headers.delete("authorization");
  url.searchParams.delete("token");
  const room = env.PROJECT_ROOMS.get(
    env.PROJECT_ROOMS.idFromName(`proj1/${orgId}/${projectId}`)
  );
  // Node's Request implementation also needs duplex when forwarding a stream.
  const init: RequestInit & { duplex: "half" } = { method: request.method, headers, body: request.body, duplex: "half" };
  return room.fetch(new Request(url, init));
}
