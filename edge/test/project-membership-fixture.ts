import { authenticate } from "../src/auth";
import type { Env } from "../src/env";
import { ProjectRoom } from "../src/project-room";
import { projectRoute } from "../src/project-route";

export class MembershipFixtureRoom extends ProjectRoom {
  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env, "membership");
  }
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    if (env.AUTH_MODE !== "dev") return new Response("not found", { status: 404 });
    const auth = await authenticate(env, request);
    if (!auth) return Response.json({ error: "unauthenticated" }, { status: 401 });
    if (auth.kind !== "user") return Response.json({ error: "forbidden" }, { status: 403 });
    return (await projectRoute(request, env, auth.userId, auth.orgId))
      ?? new Response("not found", { status: 404 });
  },
};
