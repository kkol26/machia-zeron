//! Always-on runtime bridges connecting `ProjectCoordination` to:
//! - filesystem / diff-sync edits (`on_checkout_files_changed`)
//! - background `ProjectRoom` reconciliation (`sync_once`, `spawn_sync_loop`)
//! - `TaskRunner` shared execution gating (`shared_dispatch_guard`)

use std::path::Path;
use std::time::Duration;

use serde_json::json;
use tokio_util::sync::CancellationToken;
use zeron_proto::multiplayer::{
    ContractWarning, DecisionRecord, DeliveryReceipt, EditScope, ExecutionGrant, ScopeAttribution,
    ScopeCollision, ScopeKind, ScopeMode, SymbolDelta,
};

use crate::auth::Auth;
use crate::coordination_client::CoordinationClient;
use crate::project_coordination::{ProjectCoordination, RolloutFlags};
use crate::scope_awareness::{is_excluded_path, normalize_repo_path};

#[derive(Clone, Debug, Default)]
pub struct EditBridgeOutcome {
    pub published_scopes: usize,
    pub skipped_paths: usize,
    pub collisions: Vec<ScopeCollision>,
    pub symbol_deltas: Vec<SymbolDelta>,
    pub contract_warnings: Vec<ContractWarning>,
}

#[derive(Clone, Debug, Default)]
pub struct SyncCycleOutcome {
    pub synced: bool,
    pub rollout_updated: bool,
    pub scopes_pulled: usize,
    pub decisions_pulled: usize,
    pub receipts_pulled: usize,
    pub error: Option<String>,
}

/// Bridge observed checkout edits (from `fs_watch` or `diff_sync`) directly
/// into `ProjectCoordination` and optionally publish to `ProjectRoom`.
#[allow(clippy::too_many_arguments)]
pub async fn on_checkout_files_changed(
    coord: &ProjectCoordination,
    project_id: &str,
    repository: &str,
    target_ref: &str,
    base_revision: &str,
    checkout_root: &Path,
    workspace_id: &str,
    actor_id: &str,
    session_id: &str,
    track_id: Option<&str>,
    mode: ScopeMode,
    attribution: ScopeAttribution,
    changed_paths: &[String],
    generation: u64,
    remote: Option<(&CoordinationClient, &Auth)>,
) -> Result<EditBridgeOutcome, String> {
    let mut outcome = EditBridgeOutcome::default();
    if !coord.is_attached(project_id) {
        return Ok(outcome);
    }
    if matches!(mode, ScopeMode::Incognito | ScopeMode::Prototype) {
        // Private modes never publish scopes or symbol deltas.
        outcome.skipped_paths = changed_paths.len();
        return Ok(outcome);
    }
    let flags = coord.rollout_flags(project_id)?;
    let now = chrono::Utc::now().timestamp_millis();

    for raw in changed_paths {
        let Ok(rel) = normalize_repo_path(raw) else {
            outcome.skipped_paths += 1;
            continue;
        };
        if is_excluded_path(&rel) {
            outcome.skipped_paths += 1;
            continue;
        }

        if flags.live_awareness {
            use sha2::{Digest, Sha256};
            let scope_id = format!("scope-{:x}", Sha256::digest(format!("{session_id}\0{rel}")));
            let scope = EditScope {
                scope_id: scope_id.clone(),
                project_id: project_id.to_owned(),
                repository: repository.to_owned(),
                target_ref: target_ref.to_owned(),
                base_revision: base_revision.to_owned(),
                workspace_id: workspace_id.to_owned(),
                actor_id: actor_id.to_owned(),
                session_id: session_id.to_owned(),
                task_id: None,
                group_id: None,
                track_id: track_id.map(str::to_owned),
                mode,
                kind: ScopeKind::Write,
                attribution,
                path: rel.clone(),
                isolated_worktree: false,
                generation,
                updated_at_ms: now,
                expires_at_ms: now + 60_000,
            };
            let (stored, collisions) = coord.publish_scope(project_id, scope)?;
            if stored {
                outcome.published_scopes += 1;
            }
            outcome.collisions.extend(collisions);

            if let Some((client, auth)) = remote {
                let payload = json!({
                    "scopeId": scope_id,
                    "repository": repository,
                    "targetRef": target_ref,
                    "baseRevision": base_revision,
                    "workspaceId": workspace_id,
                    "sessionId": session_id,
                    "mode": mode,
                    "attribution": attribution,
                    "trackId": track_id,
                    "path": rel,
                    "generation": generation,
                });
                if client.publish_scope(auth, &payload).await.is_err() {
                    let _ = coord.set_disconnected(project_id, true);
                }
            }
        }

        if flags.symbol_checks {
            let full = checkout_root.join(&rel);
            if !full.exists() {
                coord.remove_symbol_file(project_id, &rel)?;
            } else if let Ok(file) = full.canonicalize()
                && file.starts_with(checkout_root.canonicalize().map_err(|e| e.to_string())?)
                && file.metadata().is_ok_and(|m| m.is_file() && m.len() <= 2_000_000)
                && let Ok(source) = std::fs::read_to_string(&file)
            {
                let (_, deltas) = coord.refresh_symbol_file(
                    project_id,
                    repository,
                    target_ref,
                    base_revision,
                    track_id,
                    &[],
                    mode,
                    &rel,
                    &source,
                    generation,
                )?;
                if let Some((client, auth)) = remote {
                    for d in &deltas {
                        let payload = json!({
                            "deltaId": d.delta_id,
                            "repository": d.repository,
                            "targetRef": d.target_ref,
                            "baseRevision": d.base_revision,
                            "trackId": d.track_id,
                            "path": d.path,
                            "qualifiedName": d.qualified_name,
                            "changeKind": d.change_kind,
                            "signatureHashBefore": d.signature_hash_before,
                            "signatureHashAfter": d.signature_hash_after,
                            "visibility": d.visibility,
                            "confidence": d.confidence,
                            "generation": d.generation,
                        });
                        if client.publish_symbol_delta(auth, &payload).await.is_err() {
                            let _ = coord.set_disconnected(project_id, true);
                        }
                    }
                }
                outcome.symbol_deltas.extend(deltas);
            }
        }
    }

    if flags.symbol_checks {
        outcome.contract_warnings = coord.contract_warnings(project_id, actor_id, false, track_id)?;
    }

    Ok(outcome)
}

/// Pull rollout flags, active scopes, decisions, and delivery receipts from
/// `ProjectRoom` into the local durable `ProjectCoordination` store.
pub async fn sync_once(
    coord: &ProjectCoordination,
    project_id: &str,
    client: &CoordinationClient,
    auth: &Auth,
) -> SyncCycleOutcome {
    let mut outcome = SyncCycleOutcome::default();

    let result: Result<(), String> = async {
        let flags: RolloutFlags = serde_json::from_value(client.get_rollout(auth).await?)
            .map_err(|e| format!("rollout: {e}"))?;
        let (mut scopes, mut decisions, mut receipts) = tokio::try_join!(
            async { if client.paths_read { client.pages::<EditScope>(auth, "activity").await } else { Ok(Vec::new()) } },
            client.pages::<DecisionRecord>(auth, "decisions"),
            client.pages::<DeliveryReceipt>(auth, "receipts"),
        )?;
        for id in scopes.iter_mut().map(|s| &mut s.project_id)
            .chain(decisions.iter_mut().map(|d| &mut d.project_id))
            .chain(receipts.iter_mut().map(|r| &mut r.project_id)) {
            if id != client.project_id() { return Err("unexpected room identity".into()); }
            *id = project_id.to_owned();
        }
        let counts = (scopes.len(), decisions.len(), receipts.len());
        coord.import_room(project_id, flags, scopes, decisions, receipts)?;
        coord.mark_synced(project_id)?;
        (outcome.scopes_pulled, outcome.decisions_pulled, outcome.receipts_pulled) = counts;
        outcome.rollout_updated = true;
        outcome.synced = true;
        Ok(())
    }.await;
    if let Err(error) = result {
        outcome.error = Some(error);
        let _ = coord.set_disconnected(project_id, true);
    }
    outcome
}

/// Spawn a cancellable background reconciliation loop for an opted-in project.
pub fn spawn_sync_loop(
    coord: ProjectCoordination,
    project_id: String,
    client: CoordinationClient,
    auth: Auth,
    interval: Duration,
    cancel: CancellationToken,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let mut ticker = tokio::time::interval(interval.max(Duration::from_secs(1)));
        ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            tokio::select! {
                _ = cancel.cancelled() => break,
                _ = ticker.tick() => {
                    tokio::select! {
                        biased;
                        _ = cancel.cancelled() => break,
                        result = sync_once(&coord, &project_id, &client, &auth) => {
                            if let Some(error) = result.error {
                                tracing::warn!(%project_id, %error, "project coordination sync incomplete");
                            }
                        }
                    }
                }
            }
        }
    })
}

/// Guard checked by `TaskRunner` before dispatching a task.
/// - Local-only (unattached) projects return `Ok(None)` immediately.
/// - Attached projects with `shared_dispatch == false` return `Ok(None)`
///   (shared execution stays disabled until opted in).
/// - Attached projects with `shared_dispatch == true` require a valid active fenced grant.
pub fn shared_dispatch_guard(
    coord: &ProjectCoordination,
    project_id: &str,
    task_id: &str,
    track_id: &str,
    fence: Option<u64>,
    actor_id: &str,
) -> Result<Option<ExecutionGrant>, String> {
    if !coord.is_attached(project_id) {
        return Ok(None);
    }
    let flags = coord.rollout_flags(project_id)?;
    if !flags.shared_dispatch {
        return Ok(None);
    }
    let Some(fence) = fence else {
        return Err("shared_grant_required: acquire a fenced grant before shared dispatch".into());
    };
    let grant = coord.validate_grant_fence(project_id, task_id, track_id, fence, actor_id)?;
    Ok(Some(grant))
}

#[cfg(test)]
mod tests {
    use super::*;
    use zeron_proto::multiplayer::{FundingKind, GrantFunding};

    #[tokio::test]
    async fn partial_sync_preserves_last_confirmed_time() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let server = tokio::spawn(async move {
            loop {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut bytes = [0; 4096];
                let n = stream.read(&mut bytes).await.unwrap();
                let request = String::from_utf8_lossy(&bytes[..n]);
                let body = if request.contains("/rollout ") {
                    json!(RolloutFlags::default())
                } else if request.contains("/receipts?") {
                    json!({"items":[{"invalid":true}],"total":1})
                } else {
                    json!({"items":[],"total":0})
                }.to_string();
                let response = format!("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{}",body.len(),body);
                stream.write_all(response.as_bytes()).await.unwrap();
            }
        });
        let dir = tempfile::tempdir().unwrap();
        let coord = ProjectCoordination::new(dir.path());
        coord.attach("test").unwrap();
        coord.mark_synced("test").unwrap();
        let before = coord.summary("test","actor",true,None).unwrap();
        let auth = Auth::new(crate::AuthConfig::new(&base,dir.path()));
        let client = CoordinationClient::new(&base,"org","test");
        let result = sync_once(&coord,"test",&client,&auth).await;
        server.abort();
        assert!(!result.synced && result.error.unwrap().contains("receipts"));
        let after = coord.summary("test","actor",true,None).unwrap();
        assert_eq!(before["lastConfirmedSyncMs"],after["lastConfirmedSyncMs"]);
        assert_eq!(after["disconnected"],true);
    }

    #[tokio::test]
    async fn edit_bridge_records_scope_refreshes_symbols_and_respects_rollout_kill_switches() {
        let dir = tempfile::tempdir().unwrap();
        let repo = dir.path().join("repo");
        std::fs::create_dir_all(repo.join("src")).unwrap();
        std::fs::write(repo.join("src/api.rs"), "pub fn login(u: &str) -> bool { true }").unwrap();
        std::fs::write(repo.join("src/app.rs"), "fn run() { api::login(\"a\"); }").unwrap();

        let coord = ProjectCoordination::new(&dir.path().join("coord"));
        coord.attach("proj-1").unwrap();

        let initial = on_checkout_files_changed(
            &coord, "proj-1", "repo-1", "main", "base", &repo,
            "ws-a", "alice", "sess-a", None, ScopeMode::Shared, ScopeAttribution::Chat,
            &["src/api.rs".into(), "src/app.rs".into(), ".env".into()], 1, None,
        )
        .await
        .unwrap();
        assert_eq!(initial.published_scopes, 2);
        assert_eq!(initial.skipped_paths, 1);

        // Signature change produces delta and warns src/app.rs
        std::fs::write(repo.join("src/api.rs"), "pub fn login(u: &str, t: &str) -> bool { true }").unwrap();
        let changed = on_checkout_files_changed(
            &coord, "proj-1", "repo-1", "main", "base", &repo,
            "ws-a", "alice", "sess-a", None, ScopeMode::Shared, ScopeAttribution::Chat,
            &["src/api.rs".into()], 2, None,
        )
        .await
        .unwrap();
        assert_eq!(changed.symbol_deltas.len(), 1);
        assert_eq!(changed.contract_warnings.len(), 1);
        assert_eq!(changed.contract_warnings[0].caller_path, "src/app.rs");

        // Disabling live_awareness and pre_turn_briefing stops both immediately
        coord
            .set_rollout_flags(
                "proj-1",
                RolloutFlags {
                    board_sync: false,
                    live_awareness: false,
                    pre_turn_briefing: false,
                    symbol_checks: false,
                    shared_dispatch: true,
                    updated_at_ms: 0,
                },
            )
            .unwrap();
        let suppressed = on_checkout_files_changed(
            &coord, "proj-1", "repo-1", "main", "base", &repo,
            "ws-a", "alice", "sess-a", None, ScopeMode::Shared, ScopeAttribution::Chat,
            &["src/api.rs".into()], 3, None,
        )
        .await
        .unwrap();
        assert_eq!(suppressed.published_scopes, 0);
        assert!(suppressed.symbol_deltas.is_empty());

        let brief = coord
            .pre_turn_briefing("proj-1", "bob", false, None, "login", &[], &Default::default())
            .unwrap()
            .unwrap();
        assert!(brief.rendered.is_empty());

        assert!(shared_dispatch_guard(&coord, "proj-1", "t1", "main", None, "alice").is_err());
        let grant = coord
            .claim_grant(
                "proj-1",
                "t1",
                "main",
                1,
                "alice",
                "dev-a",
                GrantFunding {
                    kind: FundingKind::Personal,
                    account_owner: "alice".into(),
                    provider: "codex".into(),
                    budget_ceiling_units: None,
                    spent_units: 0,
                },
                1,
                60_000,
                false,
            )
            .unwrap();
        assert!(shared_dispatch_guard(&coord, "proj-1", "t1", "main", Some(grant.fence), "alice").unwrap().is_some());
        // Unattached local-only project bypasses guard cleanly
        assert!(shared_dispatch_guard(&coord, "local-only", "t1", "main", None, "alice").unwrap().is_none());
    }
}
