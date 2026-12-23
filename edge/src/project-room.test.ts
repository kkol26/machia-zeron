import { describe, expect, it } from "vitest";
import { projectRoute } from "./project-route";
import { AUTH_ORG_HEADER, AUTH_USER_HEADER, type Env } from "./env";

function makeEnv(): { env: Pick<Env, "PROJECT_ROOMS">; calls: Array<{ name: string; url: string; headers: Headers }> } {
  const calls: Array<{ name: string; url: string; headers: Headers }> = [];
  const PROJECT_ROOMS = {
    idFromName(name: string) {
      return name as unknown as DurableObjectId;
    },
    get(id: DurableObjectId) {
      const name = String(id);
      return {
        async fetch(req: Request) {
          calls.push({ name, url: req.url, headers: new Headers(req.headers) });
          return new Response(JSON.stringify({ ok: true, room: name }), {
            status: 200,
            headers: { "content-type": "application/json" },
          });
        },
      } as unknown as DurableObjectStub;
    },
  } as unknown as DurableObjectNamespace;
  return { env: { PROJECT_ROOMS }, calls };
}

describe("projectRoute org-scoped multiplayer routing", () => {
  it("ignores unrelated paths", () => {
    const { env } = makeEnv();
    const res = projectRoute(new Request("https://edge.zeron.sh/chat2/c1/stats"), env, "u1", "org-1");
    expect(res).toBeUndefined();
  });

  it("rejects callers from another org with 403", async () => {
    const { env } = makeEnv();
    const res = await projectRoute(
      new Request("https://edge.zeron.sh/project-tasks/org-a/proj-1/stats"),
      env,
      "u1",
      "org-b",
      "legacy-fixture"
    );
    expect(res?.status).toBe(403);
  });

  it("routes cross-org membership operations with separate caller and project identities", async () => {
    const { env, calls } = makeEnv();
    const request = new Request("https://edge.zeron.sh/project-tasks/org-a/proj-1/invite-accept", {
      method: "POST",
      headers: { authorization: "Bearer synthetic", "x-zeron-project-org": "spoofed" },
      body: JSON.stringify({ token: "synthetic" }),
    });
    const res = await projectRoute(request, env, "u1", "org-b");
    expect(res?.status).toBe(200);
    expect(calls[0].headers.get(AUTH_ORG_HEADER)).toBe("org-b");
    expect(calls[0].headers.get("x-zeron-project-org")).toBe("org-a");
    expect(calls[0].headers.get("authorization")).toBeNull();
  });

  it("routes org members to proj1/{orgId}/{projectId} with auth headers", async () => {
    const { env, calls } = makeEnv();
    const res = await projectRoute(
      new Request("https://edge.zeron.sh/project-tasks/org-1/repo-abc/rows?after=3"),
      env,
      "user-42",
      "org-1"
    );
    expect(res?.status).toBe(200);
    expect(calls).toHaveLength(1);
    expect(calls[0].name).toBe("proj1/org-1/repo-abc");
    expect(new URL(calls[0].url).pathname).toBe("/rows");
    expect(calls[0].headers.get(AUTH_USER_HEADER)).toBe("user-42");
    expect(calls[0].headers.get(AUTH_ORG_HEADER)).toBe("org-1");
  });
});
