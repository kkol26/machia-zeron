import { AUTH_ORG_HEADER, AUTH_USER_HEADER, type Env } from "./env";

const ID_RE = /^[A-Za-z0-9_.:-]{1,128}$/;

/**
 * Org-scoped route for multiplayer project task pool sync:
 *   /project-tasks/:orgId/:projectId/{ws,checkpoint,rows,stats}
 */
export function projectRoute(
  request: Request,
  env: Pick<Env, "PROJECT_ROOMS">,
  userId: string,
  callerOrgId?: string
): Promise<Response> | Response | undefined {
  const url = new URL(request.url);
  const parts = url.pathname.split("/").filter(Boolean);
  if (parts[0] !== "project-tasks") return;
  if (parts.length !== 4 || !parts[1] || !parts[2] || !parts[3]) {
    return new Response("not found", { status: 404 });
  }
  const [, orgId, projectId, route] = parts;
  if (!ID_RE.test(orgId) || !ID_RE.test(projectId)) {
    return new Response("not found", { status: 404 });
  }
  if (!callerOrgId || callerOrgId !== orgId) {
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
    };
    if (!routes[route]?.includes(request.method)) {
      return new Response("not found", { status: 404 });
    }
  }
  url.pathname = `/${route}`;
  const headers = new Headers(request.headers);
  headers.set(AUTH_USER_HEADER, userId);
  headers.set(AUTH_ORG_HEADER, orgId);
  const room = env.PROJECT_ROOMS.get(
    env.PROJECT_ROOMS.idFromName(`proj1/${orgId}/${projectId}`)
  );
  return room.fetch(new Request(url, { method: request.method, body: request.body, headers }));
}
