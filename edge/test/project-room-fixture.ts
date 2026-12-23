import { authenticate } from "../src/auth";
import type { Env } from "../src/env";
import { projectRoute } from "../src/project-route";
import { ProjectRoom as Room } from "../src/project-room";

export class ProjectRoom extends Room {
  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env, "legacy");
  }
}

// This worker is only an entry point for local tests, with disposable identities.
export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const [route, orgId, projectId] = new URL(request.url).pathname.split("/").filter(Boolean);
    if (route !== "project-tasks" || env.AUTH_MODE !== "dev") {
      return new Response("not found", { status: 404 });
    }
    const auth = await authenticate(env, request);
    if (!auth) return new Response("unauthenticated", { status: 401 });
    // Exercise the real route's org check as well as the fixture membership gate.
    if (auth.orgId === orgId) {
      const member = orgId === "org-1" && auth.kind === "user" && (
        (projectId === "proj-1" && (auth.userId === "user-a" || auth.userId === "user-b")) ||
        (projectId === "proj-2" && auth.userId === "user-a")
      );
      if (!member) return new Response("forbidden", { status: 403 });
    }
    return (await projectRoute(request, env, auth.userId, auth.orgId, "legacy-fixture"))
      ?? new Response("not found", { status: 404 });
  },
};
