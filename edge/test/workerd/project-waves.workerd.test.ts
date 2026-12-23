import { env, runInDurableObject, SELF } from "cloudflare:test";
import { beforeEach, expect, it } from "vitest";

let projectId: string;
let root: string;

const a = "user-a@org-1";
const b = "user-b@org-2";
const c = "user-c@org-1";

const req = (
  route: string,
  user?: string,
  body?: unknown,
  method = body === undefined ? "GET" : "POST",
) =>
  SELF.fetch(`${root}/${route}`, {
    method,
    headers: {
      ...(user && { authorization: `Bearer ${user}` }),
      "content-type": "application/json",
    },
    ...(body !== undefined && { body: JSON.stringify(body) }),
  });

async function sha256Hex(bytes: Uint8Array): Promise<string> {
  const buf = new Uint8Array(bytes.byteLength);
  buf.set(bytes);
  const digest = await crypto.subtle.digest("SHA-256", buf);
  return Array.from(new Uint8Array(digest), x => x.toString(16).padStart(2, "0")).join("");
}

async function setupMembers() {
  expect((await req("initialize", a, {})).status).toBe(200);
  // Enable pathsRead, decisionWrite, executionRequest, integrationRequest on member preset.
  const roleRes = await req(
    "roles",
    a,
    {
      role: "member",
      permissions: {
        boardRead: true,
        boardWrite: true,
        pathsRead: true,
        sourceRead: false,
        inviteManage: false,
        decisionWrite: true,
        executionRequest: true,
        integrationRequest: true,
        spend: false,
      },
    },
    "PUT",
  );
  expect(roleRes.status).toBe(200);
  const inv = await (await req("invites", a, { role: "member", expiresInSeconds: 600 })).json<{ token: string }>();
  expect((await req("invite-accept", b, { token: inv.token })).status).toBe(200);
}

beforeEach(() => {
  projectId = `proj-waves-${crypto.randomUUID()}`;
  root = `https://project-m2.test/project-tasks/org-1/${projectId}`;
});

it("M2.5: enforces live edit collision matrix, bakeoff isolation, private modes, and stale generations", async () => {
  await setupMembers();

  // Private modes rejected
  expect(
    (
      await req("activity/publish", a, {
        scopeId: "s-inc",
        repository: "repo-1",
        targetRef: "main",
        baseRevision: "abc123",
        workspaceId: "ws-a",
        sessionId: "sess-a",
        mode: "incognito",
        path: "src/auth.rs",
        generation: 1,
      })
    ).status,
  ).toBe(403);

  // Path escape rejected
  expect(
    (
      await req("activity/publish", a, {
        scopeId: "s-esc",
        repository: "repo-1",
        targetRef: "main",
        baseRevision: "abc123",
        workspaceId: "ws-a",
        sessionId: "sess-a",
        mode: "shared",
        path: "../secret.env",
        generation: 1,
      })
    ).status,
  ).toBe(400);

  // Two shared writers on same path -> warnBoth
  const sa = await req("activity/publish", a, {
    scopeId: "s-a",
    repository: "repo-1",
    targetRef: "main",
    baseRevision: "abc123",
    workspaceId: "ws-a",
    sessionId: "sess-a",
    mode: "shared",
    path: "src/auth.rs",
    generation: 2,
  });
  expect(sa.status).toBe(200);
  const sb = await (
    await req("activity/publish", b, {
      scopeId: "s-b",
      repository: "repo-1",
      targetRef: "main",
      baseRevision: "def456",
      workspaceId: "ws-b",
      sessionId: "sess-b",
      mode: "shared",
      path: "src/auth.rs",
      generation: 1,
    })
  ).json<{ collisions: Array<{ kind: string }> }>();
  expect(sb.collisions).toHaveLength(1);
  expect(sb.collisions[0].kind).toBe("warnBoth");

  // Stale generation ignored
  const stale = await (
    await req("activity/publish", a, {
      scopeId: "s-a",
      repository: "repo-1",
      targetRef: "main",
      baseRevision: "abc123",
      workspaceId: "ws-a",
      sessionId: "sess-a",
      mode: "shared",
      path: "src/other.rs",
      generation: 1,
    })
  ).json<{ ignoredStaleGeneration?: boolean }>();
  expect(stale.ignoredStaleGeneration).toBe(true);

  // Same bakeoff group, distinct tracks, isolated worktrees -> allowedIsolatedBakeoff
  await req("activity/publish", a, {
    scopeId: "bk-a",
    repository: "repo-1",
    targetRef: "main",
    baseRevision: "abc123",
    workspaceId: "ws-bk-a",
    sessionId: "sess-bk-a",
    mode: "bakeoff",
    groupId: "g1",
    trackId: "t1",
    isolatedWorktree: true,
    path: "src/ui.rs",
    generation: 1,
  });
  const bkb = await (
    await req("activity/publish", b, {
      scopeId: "bk-b",
      repository: "repo-1",
      targetRef: "main",
      baseRevision: "abc123",
      workspaceId: "ws-bk-b",
      sessionId: "sess-bk-b",
      mode: "bakeoff",
      groupId: "g1",
      trackId: "t2",
      isolatedWorktree: true,
      path: "src/ui.rs",
      generation: 1,
    })
  ).json<{ collisions: Array<{ kind: string }> }>();
  expect(bkb.collisions.some(x => x.kind === "allowedIsolatedBakeoff")).toBe(true);

  // Outsider denied
  expect((await req("activity", c)).status).toBe(403);

  // Prototype drift query reports moved peer base without claiming scope
  const drift = await (
    await req("activity/drift?repository=repo-1&targetRef=main&baseRevision=old-base", b)
  ).json<{ drifted: boolean; activePeerPaths: string[] }>();
  expect(drift.drifted).toBe(true);
  expect(drift.activePeerPaths.length).toBeGreaterThan(0);
});

it("M3: persists initiatives & decisions, invalidates stale votes, flags anchors and conflicts", async () => {
  await setupMembers();

  const init = await req("initiatives", a, {
    initiativeId: "init-auth",
    title: "Auth refresh",
    objective: "Unify session refresh across clients",
    taskIds: ["task-1"],
  });
  expect(init.status).toBe(201);

  const d1 = await (
    await req("decisions", a, {
      decisionId: "dec-token",
      title: "Use opaque refresh tokens",
      rationale: "Revocable server-side",
      audience: ["user-a", "user-b"],
      requiredApprovers: ["user-a", "user-b"],
      paths: ["src/auth.rs"],
      anchorRevision: "rev-1",
      initiativeId: "init-auth",
    })
  ).json<{ version: number; status: string }>();
  expect(d1.version).toBe(1);
  expect(d1.status).toBe("proposed");

  // Approve by A, reject by B -> conflicting
  expect((await req("decisions/vote", a, { decisionId: "dec-token", version: 1, approve: true })).status).toBe(200);
  const conflict = await (
    await req("decisions/vote", b, { decisionId: "dec-token", version: 1, approve: false, rationale: "Need JWT" })
  ).json<{ status: string; activeGuidance: boolean }>();
  expect(conflict.status).toBe("conflicting");
  expect(conflict.activeGuidance).toBe(false);

  // New version supersedes v1 and rejects late vote on v1
  const d2 = await (
    await req("decisions", a, {
      decisionId: "dec-token",
      title: "Use rotating opaque tokens",
      rationale: "Meets revocation and replay safety",
      status: "accepted",
      paths: ["src/auth.rs"],
    })
  ).json<{ version: number; activeGuidance: boolean }>();
  expect(d2.version).toBe(2);
  expect(d2.activeGuidance).toBe(true);
  expect((await req("decisions/vote", b, { decisionId: "dec-token", version: 1, approve: true })).status).toBe(409);

  // Mark anchor deleted -> excluded from activeOnly
  const stale = await (
    await req("decisions/anchor", a, { decisionId: "dec-token", version: 2, anchorState: "deleted" })
  ).json<{ status: string; activeGuidance: boolean }>();
  expect(stale.status).toBe("stale");
  expect(stale.activeGuidance).toBe(false);

  const activeList = await (await req("decisions?activeOnly=1", b)).json<{ items: unknown[] }>();
  expect(activeList.items).toHaveLength(0);
  const historyList = await (await req("decisions?history=1", b)).json<{ items: unknown[] }>();
  expect(historyList.items).toHaveLength(2);
});

it("M5, M6, M7, M8: fenced grants, portable checkpoints, symbol track isolation, and once-only receipts", async () => {
  await setupMembers();

  // M5: race two claims -> only one winner
  const [c1, c2] = await Promise.all([
    req("grants/claim", a, {
      taskId: "task-1",
      trackId: "main",
      taskVersion: 1,
      deviceId: "dev-a",
      funding: { kind: "personal", accountOwner: "user-a", provider: "codex" },
    }),
    req("grants/claim", b, {
      taskId: "task-1",
      trackId: "main",
      taskVersion: 1,
      deviceId: "dev-b",
      funding: { kind: "personal", accountOwner: "user-b", provider: "claude" },
    }),
  ]);
  expect([c1.status, c2.status].sort()).toEqual([201, 409]);
  const winner = c1.status === 201 ? a : b;
  const winnerUser = winner === a ? "user-a" : "user-b";
  const loser = c1.status === 201 ? b : a;
  const loserDevice = loser === a ? "dev-a" : "dev-b";
  const grantBody = await (c1.status === 201 ? c1 : c2).json<{ grant: { grantId: string; fence: number } }>();

  // Loser cannot charge another account or claim sponsored without spend permission
  expect(
    (
      await req("grants/claim", b, {
        taskId: "task-2",
        trackId: "main",
        taskVersion: 1,
        deviceId: "dev-b",
        funding: { kind: "sponsored", accountOwner: "org-1", provider: "codex" },
      })
    ).status,
  ).toBe(403);

  // M6: portable checkpoint with SHA-256 digest verification
  const patchBytes = new TextEncoder().encode("diff --git a/src/a.rs b/src/a.rs\n");
  const digest = await sha256Hex(patchBytes);
  const badCp = await req("checkpoints", winner, {
    checkpointId: "cp-bad",
    taskId: "task-1",
    taskVersion: 1,
    trackId: "main",
    attemptGeneration: 1,
    baseRevision: "base-sha",
    targetRef: "main",
    digestSha256: "0".repeat(64),
    artifactBase64: btoa("diff --git a/src/a.rs b/src/a.rs\n"),
    changedPaths: ["src/a.rs"],
  });
  expect(badCp.status).toBe(422);

  const okCp = await req("checkpoints", winner, {
    checkpointId: "cp-1",
    taskId: "task-1",
    taskVersion: 1,
    trackId: "main",
    attemptGeneration: 1,
    baseRevision: "base-sha",
    targetRef: "main",
    digestSha256: digest,
    artifactBase64: btoa("diff --git a/src/a.rs b/src/a.rs\n"),
    changedPaths: ["src/a.rs"],
  });
  expect(okCp.status).toBe(201);
  const downloaded = await (await req("checkpoints/cp-1/artifact", loser)).json<{ digestSha256: string }>();
  expect(downloaded.digestSha256).toBe(digest);

  // M6 takeover fences old grant
  const takeover = await (
    await req("grants/claim", loser, {
      taskId: "task-1",
      trackId: "main",
      taskVersion: 1,
      deviceId: loserDevice,
      takeover: true,
      funding: { kind: "personal", accountOwner: loser === a ? "user-a" : "user-b", provider: "claude" },
    })
  ).json<{ grant: { grantId: string; fence: number }; fencedPreviousGrantId: string }>();
  expect(takeover.fencedPreviousGrantId).toBe(grantBody.grant.grantId);
  expect(takeover.grant.fence).toBeGreaterThan(grantBody.grant.fence);
  expect(
    (await req("grants/renew", winner, { grantId: grantBody.grant.grantId, fence: grantBody.grant.fence })).status,
  ).toBe(409);

  // M7: symbol deltas isolated by track
  expect(
    (
      await req("symbols", a, {
        deltaId: "sym-t1",
        repository: "repo-1",
        targetRef: "main",
        baseRevision: "base-sha",
        trackId: "track-1",
        path: "src/api.rs",
        qualifiedName: "api::login",
        changeKind: "signatureChanged",
        signatureHashBefore: "aaa",
        signatureHashAfter: "bbb",
        visibility: "public",
        confidence: "exact",
        generation: 1,
      })
    ).status,
  ).toBe(201);
  const track2 = await (await req("symbols?trackId=track-2", b)).json<{ items: unknown[] }>();
  expect(track2.items).toHaveLength(0);
  const track1 = await (await req("symbols?trackId=track-1", b)).json<{ items: unknown[] }>();
  expect(track1.items).toHaveLength(1);

  // M8: stale grant fence rejected for verified receipt; current fence accepted & deduped
  const staleReceipt = await req("receipts", winner, {
    operationKey: "op-1",
    repository: "repo-1",
    targetRef: "main",
    taskId: "task-1",
    trackId: "main",
    grantFence: grantBody.grant.fence,
    previousRevision: "base-sha",
    candidateRevision: "cand-sha",
    resultingRevision: "result-sha",
    deviceId: "dev-x",
    status: "verified",
  });
  expect(staleReceipt.status).toBe(409);

  const verifiedReceipt = await req("receipts", loser, {
    operationKey: "op-1",
    repository: "repo-1",
    targetRef: "main",
    taskId: "task-1",
    trackId: "main",
    grantFence: takeover.grant.fence,
    previousRevision: "base-sha",
    candidateRevision: "cand-sha",
    resultingRevision: "result-sha",
    deviceId: loserDevice,
    status: "verified",
    verificationEvidence: ["ci:pass"],
  });
  expect(verifiedReceipt.status).toBe(201);

  // Replay lost ACK -> exact dedupe
  const replay = await (
    await req("receipts", loser, {
      operationKey: "op-1",
      repository: "repo-1",
      targetRef: "main",
      taskId: "task-1",
      trackId: "main",
      grantFence: takeover.grant.fence,
      previousRevision: "base-sha",
      candidateRevision: "cand-sha",
      resultingRevision: "result-sha",
      deviceId: loserDevice,
      status: "verified",
    })
  ).json<{ dup: boolean }>();
  expect(replay.dup).toBe(true);

  // Dependent release fires once
  const dep1 = await (
    await req("receipts/release-dependent", loser, {
      prerequisiteTaskId: "task-1",
      dependentTaskId: "task-2",
      verifiedRevision: "result-sha",
    })
  ).json<{ alreadyReleased: boolean }>();
  expect(dep1.alreadyReleased).toBe(false);
  const dep2 = await (
    await req("receipts/release-dependent", loser, {
      prerequisiteTaskId: "task-1",
      dependentTaskId: "task-2",
      verifiedRevision: "result-sha",
    })
  ).json<{ alreadyReleased: boolean }>();
  expect(dep2.alreadyReleased).toBe(true);

  const claim = { taskId: "retry", trackId: "main", taskVersion: 1, deviceId: "dev-a" };
  const { grant } = await (await req("grants/claim", a, claim)).json<{ grant: { grantId: string; fence: number } }>();
  const token = { grantId: grant.grantId, fence: grant.fence, deviceId: claim.deviceId };
  expect((await req("grants/renew", a, { ...token, deviceId: "other" })).status).toBe(403);
  expect((await req("grants/renew", a, token)).status).toBe(200);
  expect((await req("grants/settle", a, token)).status).toBe(200);
  expect((await req("grants/settle", a, token)).status).toBe(200);
  expect((await req("grants/claim", a, claim)).status).toBe(409);
  expect((await req("grants/claim", a, { ...claim, taskVersion: 2 })).status).toBe(201);

  // Revocation cancels active grant
  expect((await req("member-revoke", a, { userId: "user-b" })).status).toBe(200);
  const rooms = env.MEMBERSHIP_TEST_ROOMS;
  const stub = rooms.get(rooms.idFromName(`proj1/org-1/${projectId}`));
  await runInDurableObject(stub, (_, state) => {
    const activeForB = state.storage.sql
      .exec<{ n: number }>("SELECT COUNT(*) AS n FROM project_grants WHERE actor_id = 'user-b' AND status = 'active'")
      .one().n;
    expect(activeForB).toBe(0);
  });
});

it("production provisioning, validated board_v1 cards, and per-project rollout flags", async () => {
  const prodProject = `proj-prod-${crypto.randomUUID()}`;
  const prodRoot = `https://project-m2-production.test/project-tasks/org-1/${prodProject}`;
  const prodReq = (
    route: string,
    user: string,
    body?: unknown,
    method = body === undefined ? "GET" : "POST",
  ) =>
    SELF.fetch(`${prodRoot}/${route}`, {
      method,
      headers: {
        authorization: `Bearer ${user}`,
        "content-type": "application/json",
      },
      ...(body !== undefined && { body: JSON.stringify(body) }),
    });

  // Cross-org caller cannot provision in org-1
  expect((await prodReq("provision", b, { projectName: "Alpha" })).status).toBe(403);

  // Fixture bootstrap stays disabled on production room
  expect((await prodReq("initialize", a, {})).status).toBe(403);

  // Same-org caller provisions once -> 201; second call -> 409
  const created = await prodReq("provision", a, { projectName: "Alpha" });
  expect(created.status).toBe(201);
  expect((await prodReq("provision", a, { projectName: "Alpha" })).status).toBe(409);

  // Default rollout keeps boardSync and sharedDispatch off
  const defaults = await (await prodReq("rollout", a)).json<{
    boardSync: boolean;
    liveAwareness: boolean;
    sharedDispatch: boolean;
  }>();
  expect(defaults).toMatchObject({ boardSync: false, liveAwareness: true, sharedDispatch: false });

  // Board card write blocked until boardSync enabled
  expect(
    (
      await prodReq("board/cards", a, {
        id: "task-1",
        title: "Ship login",
        status: "queued",
        version: 1,
      })
    ).status,
  ).toBe(403);

  // Shared dispatch blocked until sharedDispatch enabled
  expect(
    (
      await prodReq("grants/claim", a, {
        taskId: "task-1",
        trackId: "main",
        taskVersion: 1,
        deviceId: "dev-a",
        funding: { kind: "personal", accountOwner: "user-a", provider: "codex" },
      })
    ).status,
  ).toBe(403);

  // Non-owner cannot change rollout flags
  expect(
    (
      await prodReq(
        "rollout",
        c,
        {
          boardSync: true,
          liveAwareness: true,
          preTurnBriefing: true,
          symbolChecks: true,
          sharedDispatch: true,
        },
        "PUT",
      )
    ).status,
  ).toBe(403);

  // Owner enables boardSync
  expect(
    (
      await prodReq(
        "rollout",
        a,
        {
          boardSync: true,
          liveAwareness: false,
          preTurnBriefing: true,
          symbolChecks: true,
          sharedDispatch: false,
        },
        "PUT",
      )
    ).status,
  ).toBe(200);

  // Disabling liveAwareness blocks /activity/publish
  expect(
    (
      await prodReq("activity/publish", a, {
        scopeId: "s-off",
        repository: "repo-1",
        targetRef: "main",
        baseRevision: "base-1",
        workspaceId: "ws-a",
        sessionId: "sess-a",
        mode: "shared",
        path: "src/a.rs",
        generation: 1,
      })
    ).status,
  ).toBe(403);

  // Unknown/private fields rejected from board_v1
  expect(
    (
      await prodReq("board/cards", a, {
        id: "task-1",
        title: "Ship login",
        status: "queued",
        version: 1,
        prompt: "secret internal prompt",
      })
    ).status,
  ).toBe(400);

  // Absolute filesystem paths rejected
  expect(
    (
      await prodReq("board/cards", a, {
        id: "task-1",
        title: "Fix C:\\Users\\secret\\file.rs",
        status: "queued",
        version: 1,
      })
    ).status,
  ).toBe(400);

  // Valid card succeeds, stale version returns 409, bumped version succeeds
  expect(
    (
      await prodReq("board/cards", a, {
        id: "task-1",
        title: "Ship login",
        status: "queued",
        version: 1,
      })
    ).status,
  ).toBe(201);
  expect(
    (
      await prodReq("board/cards", a, {
        id: "task-1",
        title: "Stale edit",
        status: "queued",
        version: 1,
      })
    ).status,
  ).toBe(409);
  expect(
    (
      await prodReq("board/cards", a, {
        id: "task-1",
        title: "Ship login v2",
        status: "running",
        version: 2,
      })
    ).status,
  ).toBe(200);
  const cards = await (await prodReq("board/cards", a)).json<{ items: Array<{ version: number }> }>();
  expect(cards.items).toHaveLength(1);
  expect(cards.items[0].version).toBe(2);
});
