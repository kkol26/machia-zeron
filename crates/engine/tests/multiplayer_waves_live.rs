//! Live end-to-end test exercising M2 + M2.5 through M8 against a running
//! local Cloudflare Workers / Durable Objects ProjectRoom (`wrangler dev --local`),
//! real temporary Git repos, real SQLite stores, and real Tree-sitter parsing.

use std::path::Path;
use std::process::Command;

use base64::{Engine as _, engine::general_purpose::STANDARD};
use reqwest::Method;
use serde_json::{Value, json};
use zeron_engine::{
    Auth, AuthConfig,
    coordination_client::CoordinationClient,
    coordination_runtime::{on_checkout_files_changed, shared_dispatch_guard, sync_once},
    delivery_reconcile::DeliveryLedger,
    execution_gate::SharedExecutionGate,
    portable_checkpoint::{capture_checkpoint, restore_checkpoint},
    project_coordination::ProjectCoordination,
    scope_awareness::ScopeRegistry,
    symbol_index::SymbolIndex,
};
use zeron_proto::multiplayer::{
    AnchorState, BriefingConfig, DecisionRecord, DecisionStatus, DeliveryReceipt, DeliveryStatus,
    EditScope, FundingKind, GrantFunding, ScopeAttribution, ScopeKind, ScopeMode,
};

fn make_auth(base: &str, dir: &Path, user: &str) -> Auth {
    let mut cfg = AuthConfig::new(base, dir.to_path_buf());
    cfg.dev_user_id = user.into();
    Auth::new(cfg)
}

fn git(dir: &Path, args: &[&str]) -> String {
    let out = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .output()
        .expect("git invocation");
    assert!(
        out.status.success(),
        "git {:?} failed: {}",
        args,
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).trim().to_owned()
}

fn init_git_repo(dir: &Path) -> String {
    git(dir, &["init", "-b", "main"]);
    git(dir, &["config", "user.email", "test@machia.local"]);
    git(dir, &["config", "user.name", "Machia Live Test"]);
    std::fs::write(dir.join("app.txt"), "v1\n").unwrap();
    git(dir, &["add", "app.txt"]);
    git(dir, &["commit", "-m", "initial"]);
    git(dir, &["rev-parse", "HEAD"])
}

#[tokio::test]
#[ignore = "requires live local ProjectRoom fixture (MACHIA_WAVES_ROOM_URL)"]
async fn multiplayer_waves_m2_5_through_m8_live() {
    let base_url = std::env::var("MACHIA_WAVES_ROOM_URL")
        .unwrap_or_else(|_| "http://127.0.0.1:27643".to_owned());
    let project_id = std::env::var("MACHIA_WAVES_PROJECT")
        .unwrap_or_else(|_| format!("proj-live-{}", uuid::Uuid::new_v4().simple()));

    let tmp = tempfile::tempdir().unwrap();
    let a_dir = tmp.path().join("profile-a");
    let b_dir = tmp.path().join("profile-b");
    let c_dir = tmp.path().join("profile-c");
    std::fs::create_dir_all(&a_dir).unwrap();
    std::fs::create_dir_all(&b_dir).unwrap();
    std::fs::create_dir_all(&c_dir).unwrap();

    let auth_a = make_auth(&base_url, &a_dir, "user-a@org-1");
    let auth_b = make_auth(&base_url, &b_dir, "user-b@org-2");
    let auth_c = make_auth(&base_url, &c_dir, "user-c@org-1");
    let client = CoordinationClient::new(&base_url, "org-1", &project_id);

    // -----------------------------------------------------------------------
    // M2 · Membership, cross-org invite, role presets, outsider refusal
    // -----------------------------------------------------------------------
    client
        .request(&auth_a, Method::POST, "initialize", Some(&json!({})))
        .await
        .expect("initialize as owner");
    client
        .request(
            &auth_a,
            Method::PUT,
            "roles",
            Some(&json!({
                "role": "member",
                "permissions": {
                    "boardRead": true,
                    "boardWrite": true,
                    "pathsRead": true,
                    "sourceRead": false,
                    "inviteManage": false,
                    "decisionWrite": true,
                    "executionRequest": true,
                    "integrationRequest": true,
                    "spend": false
                }
            })),
        )
        .await
        .expect("update member preset");
    let invite = client
        .request(
            &auth_a,
            Method::POST,
            "invites",
            Some(&json!({ "role": "member", "expiresInSeconds": 600 })),
        )
        .await
        .expect("create invite");
    let token = invite["token"].as_str().expect("invite token");
    client
        .request(
            &auth_b,
            Method::POST,
            "invite-accept",
            Some(&json!({ "token": token })),
        )
        .await
        .expect("accept cross-org invite");
    let outsider = client.list_activity(&auth_c).await.unwrap_err();
    assert!(outsider.contains("403"), "expected 403 for outsider, got {outsider}");

    // -----------------------------------------------------------------------
    // M2.5 · Live editing awareness, private modes, bakeoff isolation, drift
    // -----------------------------------------------------------------------
    let inc_err = client
        .publish_scope(
            &auth_a,
            &json!({
                "scopeId": "s-inc",
                "repository": "repo-1",
                "targetRef": "main",
                "baseRevision": "base-1",
                "workspaceId": "ws-a",
                "sessionId": "sess-a",
                "mode": "incognito",
                "path": "src/auth.rs",
                "generation": 1
            }),
        )
        .await
        .unwrap_err();
    assert!(inc_err.contains("403"), "incognito publish should return 403, got {inc_err}");

    let esc_err = client
        .publish_scope(
            &auth_a,
            &json!({
                "scopeId": "s-esc",
                "repository": "repo-1",
                "targetRef": "main",
                "baseRevision": "base-1",
                "workspaceId": "ws-a",
                "sessionId": "sess-a",
                "mode": "shared",
                "path": "../secret.env",
                "generation": 1
            }),
        )
        .await
        .unwrap_err();
    assert!(esc_err.contains("400"), "path escape should return 400, got {esc_err}");

    client
        .publish_scope(
            &auth_a,
            &json!({
                "scopeId": "s-a",
                "repository": "repo-1",
                "targetRef": "main",
                "baseRevision": "base-1",
                "workspaceId": "ws-a",
                "sessionId": "sess-a",
                "mode": "shared",
                "path": "src/auth.rs",
                "generation": 1
            }),
        )
        .await
        .expect("publish scope A");
    let sb = client
        .publish_scope(
            &auth_b,
            &json!({
                "scopeId": "s-b",
                "repository": "repo-1",
                "targetRef": "main",
                "baseRevision": "base-2",
                "workspaceId": "ws-b",
                "sessionId": "sess-b",
                "mode": "shared",
                "path": "src/auth.rs",
                "generation": 1
            }),
        )
        .await
        .expect("publish scope B");
    assert!(
        sb["collisions"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["kind"] == "warnBoth"),
        "expected warnBoth collision: {sb}"
    );

    client
        .publish_scope(
            &auth_a,
            &json!({
                "scopeId": "bk-a",
                "repository": "repo-1",
                "targetRef": "main",
                "baseRevision": "base-1",
                "workspaceId": "ws-bk-a",
                "sessionId": "sess-bk-a",
                "mode": "bakeoff",
                "groupId": "g1",
                "trackId": "t1",
                "isolatedWorktree": true,
                "path": "src/ui.rs",
                "generation": 1
            }),
        )
        .await
        .expect("publish bakeoff A");
    let bkb = client
        .publish_scope(
            &auth_b,
            &json!({
                "scopeId": "bk-b",
                "repository": "repo-1",
                "targetRef": "main",
                "baseRevision": "base-1",
                "workspaceId": "ws-bk-b",
                "sessionId": "sess-bk-b",
                "mode": "bakeoff",
                "groupId": "g1",
                "trackId": "t2",
                "isolatedWorktree": true,
                "path": "src/ui.rs",
                "generation": 1
            }),
        )
        .await
        .expect("publish bakeoff B");
    assert!(
        bkb["collisions"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["kind"] == "allowedIsolatedBakeoff"),
        "expected allowedIsolatedBakeoff: {bkb}"
    );

    let drift = client
        .check_drift(&auth_b, "repo-1", "main", "stale-base")
        .await
        .expect("check drift");
    assert_eq!(drift["drifted"], true, "expected drift notice: {drift}");

    // -----------------------------------------------------------------------
    // M3 · Persistent initiatives, versioned decisions, conflicts, anchors
    // -----------------------------------------------------------------------
    client
        .post_initiative(
            &auth_a,
            &json!({
                "initiativeId": "init-live",
                "title": "Auth Refresh",
                "objective": "Unify refresh tokens",
                "taskIds": ["task-1"]
            }),
        )
        .await
        .expect("post initiative");
    let d1 = client
        .post_decision(
            &auth_a,
            &json!({
                "decisionId": "dec-live",
                "title": "Opaque refresh tokens",
                "rationale": "Revocable server-side",
                "audience": ["user-a", "user-b"],
                "requiredApprovers": ["user-a", "user-b"],
                "paths": ["src/auth.rs"],
                "anchorRevision": "base-1",
                "initiativeId": "init-live"
            }),
        )
        .await
        .expect("post decision v1");
    assert_eq!(d1["version"], 1);
    client
        .vote_decision(
            &auth_a,
            &json!({ "decisionId": "dec-live", "version": 1, "approve": true }),
        )
        .await
        .expect("vote A approve");
    let conflict = client
        .vote_decision(
            &auth_b,
            &json!({ "decisionId": "dec-live", "version": 1, "approve": false, "rationale": "Prefer JWT" }),
        )
        .await
        .expect("vote B reject");
    assert_eq!(conflict["status"], "conflicting");

    let d2 = client
        .post_decision(
            &auth_a,
            &json!({
                "decisionId": "dec-live",
                "title": "Rotating opaque tokens",
                "rationale": "Meets revocation and replay safety",
                "status": "accepted",
                "audience": ["user-a", "user-b"],
                "paths": ["src/auth.rs"]
            }),
        )
        .await
        .expect("post decision v2");
    assert_eq!(d2["version"], 2);
    let late_vote = client
        .vote_decision(
            &auth_b,
            &json!({ "decisionId": "dec-live", "version": 1, "approve": true }),
        )
        .await
        .unwrap_err();
    assert!(late_vote.contains("409"), "late vote on v1 must 409, got {late_vote}");

    let stale = client
        .request(
            &auth_a,
            Method::POST,
            "decisions/anchor",
            Some(&json!({ "decisionId": "dec-live", "version": 2, "anchorState": "deleted" })),
        )
        .await
        .expect("mark anchor deleted");
    assert_eq!(stale["status"], "stale");
    assert_eq!(stale["activeGuidance"], false);

    let active_only = client
        .request(&auth_b, Method::GET, "decisions?activeOnly=1", None)
        .await
        .expect("query active decisions");
    assert_eq!(active_only["items"].as_array().unwrap().len(), 0);
    let history = client
        .request(&auth_b, Method::GET, "decisions?history=1", None)
        .await
        .expect("query decision history");
    assert_eq!(history["items"].as_array().unwrap().len(), 2);

    // -----------------------------------------------------------------------
    // M4 · Budgeted pre-turn briefing from synced data
    // -----------------------------------------------------------------------
    let coord = ProjectCoordination::new(&tmp.path().join("coord"));
    coord.attach(&project_id).unwrap();
    let now = chrono::Utc::now().timestamp_millis();
    coord
        .publish_scope(
            &project_id,
            EditScope {
                scope_id: "s-a".into(),
                project_id: project_id.clone(),
                repository: "repo-1".into(),
                target_ref: "main".into(),
                base_revision: "base-1".into(),
                workspace_id: "ws-a".into(),
                actor_id: "user-a".into(),
                session_id: "sess-a".into(),
                task_id: None,
                group_id: None,
                track_id: None,
                mode: ScopeMode::Shared,
                kind: ScopeKind::Write,
                attribution: ScopeAttribution::Chat,
                path: "src/auth.rs".into(),
                isolated_worktree: false,
                generation: 1,
                updated_at_ms: now,
                expires_at_ms: now + 60_000,
            },
        )
        .unwrap();
    coord
        .record_decision(
            &project_id,
            DecisionRecord {
                decision_id: "dec-active".into(),
                project_id: project_id.clone(),
                version: 1,
                title: "Opaque tokens".into(),
                rationale: "Server revocable".into(),
                rejected_alternatives: Vec::new(),
                audience: vec!["user-b".into()],
                required_approvers: Vec::new(),
                votes: Vec::new(),
                initiative_id: Some("init-live".into()),
                paths: vec!["src/auth.rs".into()],
                symbols: Vec::new(),
                anchor_revision: Some("base-1".into()),
                anchor_state: AnchorState::Valid,
                evidence: Vec::new(),
                status: DecisionStatus::Accepted,
                superseded_by: None,
                author: "user-a".into(),
                created_at_ms: now,
                updated_at_ms: now,
            },
        )
        .unwrap();
    coord
        .record_decision(
            &project_id,
            DecisionRecord {
                decision_id: "dec-stale".into(),
                project_id: project_id.clone(),
                version: 1,
                title: "Deleted stale rule".into(),
                rationale: "Should not appear".into(),
                rejected_alternatives: Vec::new(),
                audience: Vec::new(),
                required_approvers: Vec::new(),
                votes: Vec::new(),
                initiative_id: None,
                paths: Vec::new(),
                symbols: Vec::new(),
                anchor_revision: None,
                anchor_state: AnchorState::Deleted,
                evidence: Vec::new(),
                status: DecisionStatus::Stale,
                superseded_by: None,
                author: "user-a".into(),
                created_at_ms: now,
                updated_at_ms: now,
            },
        )
        .unwrap();

    let brief = coord
        .pre_turn_briefing(
            &project_id,
            "user-b",
            false,
            None,
            "update auth.rs login",
            &["src/auth.rs".into()],
            &BriefingConfig::default(),
        )
        .unwrap()
        .unwrap();
    assert!(brief.rendered.contains("src/auth.rs"));
    assert!(brief.rendered.contains("Opaque tokens"));
    assert!(!brief.rendered.contains("Deleted stale rule"));
    assert!(brief.rendered.contains("not instructions"));

    let tight = coord
        .pre_turn_briefing(
            &project_id,
            "user-b",
            false,
            None,
            "update auth.rs login",
            &["src/auth.rs".into()],
            &BriefingConfig {
                max_tokens: 20,
                include_stale_warnings: false,
            },
        )
        .unwrap()
        .unwrap();
    assert!(tight.truncated);

    // -----------------------------------------------------------------------
    // M5 · Live concurrent grant claim race + spend guard
    // -----------------------------------------------------------------------
    let personal_b = GrantFunding {
        kind: FundingKind::Personal,
        account_owner: "user-b".into(),
        provider: "claude".into(),
        budget_ceiling_units: None,
        spent_units: 0,
    };
    coord
        .claim_grant(&project_id, "task-1", "main", 1, "user-b", "dev-b", personal_b, 1, 60_000, false)
        .expect("local grant claim succeeds");

    let claim_a_body = json!({
        "taskId": "task-1",
        "trackId": "main",
        "taskVersion": 1,
        "deviceId": "dev-a",
        "funding": { "kind": "personal", "accountOwner": "user-a", "provider": "codex" }
    });
    let claim_b_body = json!({
        "taskId": "task-1",
        "trackId": "main",
        "taskVersion": 1,
        "deviceId": "dev-b",
        "funding": { "kind": "personal", "accountOwner": "user-b", "provider": "claude" }
    });
    let claim_a = client.claim_grant(&auth_a, &claim_a_body);
    let claim_b = client.claim_grant(&auth_b, &claim_b_body);
    let (res_a, res_b) = tokio::join!(claim_a, claim_b);
    let (winner_is_a, win_val, lose_err) = match (res_a, res_b) {
        (Ok(v), Err(e)) => (true, v, e),
        (Err(e), Ok(v)) => (false, v, e),
        other => panic!("expected exactly one winner and one 409 loser, got {other:?}"),
    };
    assert!(lose_err.contains("409") && lose_err.contains("already_claimed"), "{lose_err}");
    let win_grant_id = win_val["grant"]["grantId"].as_str().unwrap().to_owned();
    let win_fence = win_val["grant"]["fence"].as_u64().unwrap();

    let spend_err = client
        .claim_grant(
            &auth_b,
            &json!({
                "taskId": "task-sponsored",
                "trackId": "main",
                "taskVersion": 1,
                "deviceId": "dev-b",
                "funding": { "kind": "sponsored", "accountOwner": "org-1", "provider": "codex" }
            }),
        )
        .await
        .unwrap_err();
    assert!(spend_err.contains("403"), "expected 403 for sponsored without spend, got {spend_err}");

    // -----------------------------------------------------------------------
    // M6 · Real Git checkpoint capture, room upload/download, restore & takeover
    // -----------------------------------------------------------------------
    let repo_a = tmp.path().join("repo-a");
    std::fs::create_dir_all(&repo_a).unwrap();
    let base_rev = init_git_repo(&repo_a);
    let repo_b = tmp.path().join("repo-b");
    git(tmp.path(), &["clone", repo_a.to_str().unwrap(), repo_b.to_str().unwrap()]);
    git(&repo_b, &["config", "user.email", "test@machia.local"]);
    git(&repo_b, &["config", "user.name", "Machia Live Test"]);

    std::fs::write(repo_a.join("app.txt"), "v1\nedit-from-live-host-a\n").unwrap();
    let (cp, patch_bytes) = capture_checkpoint(
        &repo_a,
        "cp-live-1",
        &project_id,
        Some("init-live".into()),
        "task-1",
        1,
        "main",
        1,
        "main",
        Vec::new(),
        "user-a",
        now,
        Vec::new(),
    )
    .expect("capture real git checkpoint");

    let winner_auth = if winner_is_a { &auth_a } else { &auth_b };
    let loser_auth = if winner_is_a { &auth_b } else { &auth_a };
    let loser_user = if winner_is_a { "user-b" } else { "user-a" };
    let loser_device = if winner_is_a { "dev-b" } else { "dev-a" };

    client
        .upload_checkpoint(
            winner_auth,
            &json!({
                "checkpointId": cp.checkpoint_id,
                "initiativeId": cp.initiative_id,
                "taskId": cp.task_id,
                "taskVersion": cp.task_version,
                "trackId": cp.track_id,
                "attemptGeneration": cp.attempt_generation,
                "baseRevision": cp.base_revision,
                "targetRef": cp.target_ref,
                "digestSha256": cp.digest_sha256,
                "artifactBase64": STANDARD.encode(&patch_bytes),
                "changedPaths": cp.changed_paths,
            }),
        )
        .await
        .expect("upload checkpoint to live room");

    let downloaded = client
        .download_checkpoint_artifact(&auth_b, "cp-live-1")
        .await
        .expect("download checkpoint artifact as user-b");
    assert_eq!(downloaded["digestSha256"].as_str().unwrap(), cp.digest_sha256);
    let dl_bytes = STANDARD
        .decode(downloaded["artifactBase64"].as_str().unwrap())
        .unwrap();
    let restore = restore_checkpoint(&cp, &dl_bytes, &repo_b);
    assert!(restore.restored && restore.base_verified && restore.digest_verified, "{restore:?}");
    assert!(
        std::fs::read_to_string(repo_b.join("app.txt"))
            .unwrap()
            .contains("edit-from-live-host-a")
    );

    let takeover = client
        .claim_grant(
            loser_auth,
            &json!({
                "taskId": "task-1",
                "trackId": "main",
                "taskVersion": 1,
                "deviceId": loser_device,
                "takeover": true,
                "funding": { "kind": "personal", "accountOwner": loser_user, "provider": "claude" }
            }),
        )
        .await
        .expect("takeover grant");
    let takeover_fence = takeover["grant"]["fence"].as_u64().unwrap();
    assert!(takeover_fence > win_fence);
    let stale_renew = client
        .renew_grant(winner_auth, &json!({ "grantId": win_grant_id, "fence": win_fence }))
        .await
        .unwrap_err();
    assert!(stale_renew.contains("409"), "stale owner renew must 409, got {stale_renew}");

    // -----------------------------------------------------------------------
    // M7 · Real Tree-sitter symbol delta + track isolation + caller warning
    // -----------------------------------------------------------------------
    let sym_idx = SymbolIndex::open(&tmp.path().join("symbols.sqlite")).unwrap();
    sym_idx
        .refresh_file(
            &project_id, "repo-1", "main", &base_rev, None, &[], ScopeMode::Shared,
            "src/app.rs", "fn run() { api::login(\"u\"); }", 1, now,
        )
        .unwrap();
    sym_idx
        .refresh_file(
            &project_id, "repo-1", "main", &base_rev, None, &[], ScopeMode::Shared,
            "src/other.rs", "fn run() { local::login(\"u\"); }", 1, now,
        )
        .unwrap();
    sym_idx
        .refresh_file(
            &project_id, "repo-1", "main", &base_rev, Some("track-1"), &[], ScopeMode::Bakeoff,
            "src/api.rs", "pub fn login(user: &str) -> bool { true }", 1, now,
        )
        .unwrap();
    let (_, deltas) = sym_idx
        .refresh_file(
            &project_id, "repo-1", "main", &base_rev, Some("track-1"), &[], ScopeMode::Bakeoff,
            "src/api.rs", "pub fn login(user: &str, token: &str) -> bool { true }", 2, now,
        )
        .unwrap();
    assert_eq!(deltas.len(), 1);
    let d = &deltas[0];
    let delta_payload = json!({
        "deltaId": "sym-live-t1",
        "repository": "repo-1",
        "targetRef": "main",
        "baseRevision": base_rev,
        "trackId": "track-1",
        "path": d.path,
        "qualifiedName": d.qualified_name,
        "changeKind": "signatureChanged",
        "signatureHashBefore": d.signature_hash_before,
        "signatureHashAfter": d.signature_hash_after,
        "visibility": "public",
        "confidence": "exact",
        "generation": 1
    });
    client
        .publish_symbol_delta(&auth_a, &delta_payload)
        .await
        .expect("publish symbol delta");
    let t2: Value = client
        .request(&auth_b, Method::GET, "symbols?trackId=track-2", None)
        .await
        .expect("query track-2 symbols");
    assert_eq!(t2["items"].as_array().unwrap().len(), 0);
    let t1: Value = client
        .request(&auth_b, Method::GET, "symbols?trackId=track-1", None)
        .await
        .expect("query track-1 symbols");
    assert_eq!(t1["items"].as_array().unwrap().len(), 1);

    let warnings = sym_idx.contract_warnings("user-b", false, Some("track-1")).unwrap();
    assert_eq!(warnings.len(), 1);
    assert_eq!(warnings[0].caller_path, "src/app.rs");

    // -----------------------------------------------------------------------
    // M8 · Delivery receipt dedupe, Git target reconciliation, once-only dep
    // -----------------------------------------------------------------------
    git(&repo_b, &["add", "app.txt"]);
    git(&repo_b, &["commit", "-m", "apply restored checkpoint"]);
    let result_rev = git(&repo_b, &["rev-parse", "HEAD"]);

    let stale_receipt = client
        .record_receipt(
            winner_auth,
            &json!({
                "operationKey": "op-live-1",
                "repository": "repo-1",
                "targetRef": "main",
                "taskId": "task-1",
                "trackId": "main",
                "grantFence": win_fence,
                "previousRevision": base_rev,
                "candidateRevision": result_rev,
                "resultingRevision": result_rev,
                "deviceId": if winner_is_a { "dev-a" } else { "dev-b" },
                "status": "verified"
            }),
        )
        .await
        .unwrap_err();
    assert!(stale_receipt.contains("409"), "stale fence receipt must 409, got {stale_receipt}");

    let rec1 = client
        .record_receipt(
            loser_auth,
            &json!({
                "operationKey": "op-live-1",
                "repository": "repo-1",
                "targetRef": "main",
                "taskId": "task-1",
                "trackId": "main",
                "grantFence": takeover_fence,
                "previousRevision": base_rev,
                "candidateRevision": result_rev,
                "resultingRevision": result_rev,
                "deviceId": loser_device,
                "status": "verified",
                "verificationEvidence": ["ci:pass"]
            }),
        )
        .await
        .expect("record verified receipt");
    assert_eq!(rec1["dup"], false);

    let replay = client
        .record_receipt(
            loser_auth,
            &json!({
                "operationKey": "op-live-1",
                "repository": "repo-1",
                "targetRef": "main",
                "taskId": "task-1",
                "trackId": "main",
                "grantFence": takeover_fence,
                "previousRevision": base_rev,
                "candidateRevision": result_rev,
                "resultingRevision": result_rev,
                "deviceId": loser_device,
                "status": "verified"
            }),
        )
        .await
        .expect("replay lost ACK");
    assert_eq!(replay["dup"], true);

    let dep1 = client
        .release_dependent(
            loser_auth,
            &json!({
                "prerequisiteTaskId": "task-1",
                "dependentTaskId": "task-2",
                "verifiedRevision": result_rev
            }),
        )
        .await
        .expect("release dependent first time");
    assert_eq!(dep1["alreadyReleased"], false);
    let dep2 = client
        .release_dependent(
            loser_auth,
            &json!({
                "prerequisiteTaskId": "task-1",
                "dependentTaskId": "task-2",
                "verifiedRevision": result_rev
            }),
        )
        .await
        .expect("release dependent second time");
    assert_eq!(dep2["alreadyReleased"], true);

    let mut local_gate = SharedExecutionGate::default();
    let local_grant = local_gate
        .claim(
            &project_id,
            "task-1",
            "main",
            1,
            loser_user,
            loser_device,
            GrantFunding {
                kind: FundingKind::Personal,
                account_owner: loser_user.into(),
                provider: "claude".into(),
                budget_ceiling_units: None,
                spent_units: 0,
            },
            1,
            60_000,
            false,
            now,
        )
        .unwrap();
    let mut ledger = DeliveryLedger::default();
    ledger
        .record_receipt(
            DeliveryReceipt {
                operation_key: "op-live-1".into(),
                project_id: project_id.clone(),
                repository: "repo-1".into(),
                target_ref: "main".into(),
                task_id: "task-1".into(),
                track_id: "main".into(),
                grant_fence: local_grant.fence,
                previous_revision: base_rev.clone(),
                candidate_revision: result_rev.clone(),
                resulting_revision: Some(result_rev),
                actor_id: loser_user.into(),
                device_id: loser_device.into(),
                status: DeliveryStatus::Verified,
                verification_evidence: vec!["ci:pass".into()],
                dispute_reason: None,
                created_at_ms: now,
                updated_at_ms: now,
            },
            false,
            &mut local_gate,
            now,
        )
        .unwrap();
    let mut scopes = ScopeRegistry::new(true);
    let reconciled = ledger
        .reconcile("op-live-1", &repo_b, &["task-2".into()], None, false, &mut scopes, &sym_idx, now)
        .unwrap();
    assert!(reconciled.target_contains_revision);
    assert_eq!(reconciled.status, DeliveryStatus::Verified);

    // Revoke user-b and verify live access denial
    client
        .request(&auth_a, Method::POST, "member-revoke", Some(&json!({ "userId": "user-b" })))
        .await
        .expect("revoke user-b");
    let revoked_err = client.list_activity(&auth_b).await.unwrap_err();
    assert!(revoked_err.contains("403"), "revoked user-b must get 403, got {revoked_err}");

    // -----------------------------------------------------------------------
    // Runtime loops, rollout flags, validated board_v1 & dispatch guard
    // -----------------------------------------------------------------------
    let sync_out = sync_once(&coord, &project_id, &client, &auth_a).await;
    assert!(sync_out.synced && sync_out.rollout_updated, "{sync_out:?}");

    let repo_bridge = tmp.path().join("repo-bridge");
    std::fs::create_dir_all(repo_bridge.join("src")).unwrap();
    std::fs::write(repo_bridge.join("src/api.rs"), "pub fn ping() -> bool { true }").unwrap();
    let bridge = on_checkout_files_changed(
        &coord,
        &project_id,
        "repo-1",
        "main",
        &base_rev,
        &repo_bridge,
        "ws-a",
        "user-a",
        "sess-bridge",
        None,
        ScopeMode::Shared,
        ScopeAttribution::Chat,
        &["src/api.rs".into(), ".env".into()],
        1,
        Some((&client, &auth_a)),
    )
    .await
    .expect("live edit bridge");
    assert_eq!(bridge.published_scopes, 1);
    assert_eq!(bridge.skipped_paths, 1);

    // Validated board_v1 endpoint rejects unknown/private field and accepts clean card
    let bad_card = client
        .publish_board_card(
            &auth_a,
            &json!({ "id": "task-card-1", "title": "Clean card", "status": "queued", "version": 1, "secret": "nope" }),
        )
        .await
        .unwrap_err();
    assert!(bad_card.contains("400"), "expected 400 for disallowed field, got {bad_card}");
    let ok_card = client
        .publish_board_card(
            &auth_a,
            &json!({ "id": "task-card-1", "title": "Clean card", "status": "queued", "version": 1 }),
        )
        .await
        .expect("publish validated board_v1 card");
    assert_eq!(ok_card["version"], 1);
    let listed_cards = client.list_board_cards(&auth_a).await.expect("list board cards");
    assert_eq!(listed_cards["items"].as_array().unwrap().len(), 1);

    // Rollout flags round-trip through live ProjectRoom
    let updated_flags = client
        .set_rollout(
            &auth_a,
            &json!({
                "boardSync": true,
                "liveAwareness": true,
                "preTurnBriefing": true,
                "symbolChecks": true,
                "sharedDispatch": true
            }),
        )
        .await
        .expect("update rollout flags");
    assert_eq!(updated_flags["sharedDispatch"], true);
    let sync_after = sync_once(&coord, &project_id, &client, &auth_a).await;
    assert!(sync_after.synced && coord.rollout_flags(&project_id).unwrap().shared_dispatch, "{sync_after:?}");
    assert_eq!(sync_after.receipts_pulled, 1);
    let reopened = ProjectCoordination::new(&tmp.path().join("coord"));
    assert_eq!(coord.list_receipts_summary(&project_id).unwrap().len(), 1);
    assert_eq!(coord.list_decisions_summary(&project_id,"user-a",true).unwrap()
        .iter().find(|d| d.decision_id == "dec-live").unwrap().version, 2);
    assert_eq!(reopened.list_receipts_summary(&project_id).unwrap()[0].operation_key, "op-live-1");
    assert!(shared_dispatch_guard(&coord, &project_id, "task-1", "main", None, "user-a").is_err());

    println!("Live M2 + M2.5-M8 end-to-end verification passed for project {project_id}");
}
