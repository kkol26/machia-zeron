//! Unified SQLite-backed coordinator for multiplayer waves M2.5 through M8.
//!
//! Owned by `EngineCore` and kept strictly opt-in per project: local-only
//! projects never initialize a coordination room or change existing behavior.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};
use zeron_proto::multiplayer::{
    AnchorState, BriefingConfig, ContextQueryPage, ContractWarning, DecisionConflict,
    DecisionRecord, DecisionStatus, DecisionVote, DeliveryReceipt, DriftNotice, EditScope,
    ExecutionGrant, GrantFunding, InitiativeRecord, OutstandingEffect,
    PortableCheckpoint, ReconcileOutcome, RestoreOutcome, ScopeCollision, ScopeMode,
    SymbolConfidence, SymbolDelta, TurnBriefing,
};

use crate::context_briefing::{ContextSources, build_turn_briefing, paginate};
use crate::decision_store::DecisionStore;
use crate::delivery_reconcile::DeliveryLedger;
use crate::execution_gate::SharedExecutionGate;
use crate::portable_checkpoint::{capture_checkpoint, restore_checkpoint};
use crate::scope_awareness::ScopeRegistry;
use crate::symbol_index::SymbolIndex;

fn err(e: impl std::fmt::Display) -> String {
    e.to_string()
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

fn safe_dir_segment(raw: &str) -> String {
    raw.chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '_' })
        .collect()
}

/// Per-project feature flags controlling multiplayer rollout and kill switches.
#[derive(Clone, Debug, Eq, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RolloutFlags {
    pub board_sync: bool,
    pub live_awareness: bool,
    pub pre_turn_briefing: bool,
    pub symbol_checks: bool,
    pub shared_dispatch: bool,
    #[serde(default)]
    pub updated_at_ms: i64,
}

impl Default for RolloutFlags {
    fn default() -> Self {
        Self {
            board_sync: false,
            live_awareness: true,
            pre_turn_briefing: true,
            symbol_checks: true,
            shared_dispatch: false,
            updated_at_ms: 0,
        }
    }
}

struct ProjectState {
    remote: Option<crate::room_runtime::RoomSession>,
    project_id: String,
    db_path: PathBuf,
    scopes: ScopeRegistry,
    decisions: DecisionStore,
    gate: SharedExecutionGate,
    symbols: SymbolIndex,
    ledger: DeliveryLedger,
    rollout: RolloutFlags,
    checkpoints: BTreeMap<String, (PortableCheckpoint, Vec<u8>)>,
    last_confirmed_sync_ms: Option<i64>,
    attached: bool,
    audit_log: Vec<Value>,
}

impl ProjectState {
    fn open(root: &Path, project_id: &str) -> Result<Self, String> {
        let dir = root.join(safe_dir_segment(project_id));
        std::fs::create_dir_all(&dir).map_err(err)?;
        let db_path = dir.join("coordination.sqlite");
        let decisions = DecisionStore::open(&dir.join("decisions.sqlite"))?;
        let symbols = SymbolIndex::open(&dir.join("symbols.sqlite"))?;

        let conn = Connection::open(&db_path).map_err(err)?;
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS coord_kv (
                key TEXT PRIMARY KEY,
                json TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS coord_checkpoints (
                checkpoint_id TEXT PRIMARY KEY,
                manifest_json TEXT NOT NULL,
                patch_bytes BLOB NOT NULL
            );",
        )
        .map_err(err)?;

        let gate: SharedExecutionGate = load_kv(&conn, "gate")?.unwrap_or_default();
        let ledger: DeliveryLedger = load_kv(&conn, "ledger")?.unwrap_or_default();
        let scopes: ScopeRegistry = load_kv(&conn, "scopes")?.unwrap_or_else(|| ScopeRegistry::new(!cfg!(windows)));
        let rollout: RolloutFlags = load_kv(&conn, "rollout")?.unwrap_or_default();
        let last_confirmed_sync_ms: Option<i64> = load_kv(&conn, "last_sync_ms")?.flatten();
        let attached: bool = load_kv(&conn, "attached")?.unwrap_or(false);
        let audit_log: Vec<Value> = load_kv(&conn, "audit_log")?.unwrap_or_default();

        let mut checkpoints = BTreeMap::new();
        {
            let mut stmt = conn
                .prepare("SELECT checkpoint_id, manifest_json, patch_bytes FROM coord_checkpoints")
                .map_err(err)?;
            let rows = stmt
                .query_map([], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, Vec<u8>>(2)?,
                    ))
                })
                .map_err(err)?;
            for row in rows {
                let (id, manifest_json, patch) = row.map_err(err)?;
                if let Ok(cp) = serde_json::from_str::<PortableCheckpoint>(&manifest_json) {
                    checkpoints.insert(id, (cp, patch));
                }
            }
        }

        Ok(Self {
            remote: None,
            project_id: project_id.to_owned(),
            db_path,
            scopes,
            decisions,
            gate,
            symbols,
            ledger,
            rollout,
            checkpoints,
            last_confirmed_sync_ms,
            attached,
            audit_log,
        })
    }

    fn persist(&self) -> Result<(), String> {
        let mut db = Connection::open(&self.db_path).map_err(err)?;
        let conn = db.transaction().map_err(err)?;
        save_kv(&conn, "gate", &self.gate)?;
        save_kv(&conn, "ledger", &self.ledger)?;
        save_kv(&conn, "scopes", &self.scopes)?;
        save_kv(&conn, "rollout", &self.rollout)?;
        save_kv(&conn, "last_sync_ms", &self.last_confirmed_sync_ms)?;
        save_kv(&conn, "attached", &self.attached)?;
        save_kv(&conn, "audit_log", &self.audit_log)?;
        conn.commit().map_err(err)
    }

    fn persist_checkpoint(&self, cp: &PortableCheckpoint, patch: &[u8]) -> Result<(), String> {
        let conn = Connection::open(&self.db_path).map_err(err)?;
        let json = serde_json::to_string(cp).map_err(err)?;
        conn.execute(
            "INSERT OR REPLACE INTO coord_checkpoints VALUES (?1, ?2, ?3)",
            params![cp.checkpoint_id, json, patch],
        )
        .map_err(err)?;
        Ok(())
    }
}

fn load_kv<T: serde::de::DeserializeOwned>(conn: &Connection, key: &str) -> Result<Option<T>, String> {
    let raw: Option<String> = conn
        .query_row("SELECT json FROM coord_kv WHERE key = ?1", params![key], |r| r.get(0))
        .optional()
        .map_err(err)?;
    match raw {
        Some(s) => Ok(Some(serde_json::from_str(&s).map_err(err)?)),
        None => Ok(None),
    }
}

fn save_kv<T: serde::Serialize>(conn: &Connection, key: &str, value: &T) -> Result<(), String> {
    let json = serde_json::to_string(value).map_err(err)?;
    conn.execute(
        "INSERT OR REPLACE INTO coord_kv VALUES (?1, ?2)",
        params![key, json],
    )
    .map_err(err)?;
    Ok(())
}

/// Process-wide durable coordinator keyed by stable project ID.
#[derive(Clone)]
pub struct ProjectCoordination {
    root: PathBuf,
    projects: Arc<Mutex<BTreeMap<String, ProjectState>>>,
    bound: Arc<Mutex<std::collections::BTreeSet<String>>>,
}

impl ProjectCoordination {
    pub fn new(data_dir: &Path) -> Self {
        Self {
            root: data_dir.join("project-coordination"),
            projects: Arc::new(Mutex::new(BTreeMap::new())),
            bound: Arc::default(),
        }
    }

    // Losing a socket or signing out must not turn a queued shared run into a local run.
    pub(crate) fn set_bound(&self, id: &str, bound: bool) -> Result<(), String> {
        let mut bindings = self.bound.lock().map_err(err)?;
        if bound { bindings.insert(id.to_owned()); } else { bindings.remove(id); }
        Ok(())
    }

    pub(crate) fn requires_room(&self, id: &str) -> Result<bool, String> {
        Ok(self.bound.lock().map_err(err)?.contains(id))
    }

    pub(crate) fn connect_room(&self, id: &str, room: crate::room_runtime::RoomSession) -> Result<(), String> {
        let mut states = self.projects.lock().map_err(err)?;
        if states.get(id).is_some_and(|s| s.remote.is_some()) {
            return Err("A sharing session already owns this local project".into());
        }
        let mut state = ProjectState::open(&self.root.join(room.namespace()), id)?;
        state.attached = true;
        state.scopes.set_disconnected(true);
        state.remote = Some(room);
        states.insert(id.to_owned(), state);
        Ok(())
    }

    pub(crate) fn disconnect_room(&self, id: &str) {
        if let Ok(mut states) = self.projects.lock() {
            states.remove(id);
        }
    }

    pub(crate) fn room(&self, id: &str) -> Result<Option<crate::room_runtime::RoomSession>, String> {
        let states = self.projects.lock().map_err(err)?;
        Ok(states.get(id).and_then(|s| s.remote.clone()))
    }

    pub(crate) fn local_room_id(&self, remote: &str, account: &str) -> Result<Option<String>, String> {
        let states = self.projects.lock().map_err(err)?;
        let mut matches = states.iter().filter(|(_, s)| s.remote.as_ref().is_some_and(|r|
            r.client.project_id() == remote && r.account == account && r.active()));
        let id = matches.next().map(|(id, _)| id.clone());
        if matches.next().is_some() { return Err("Ambiguous project room".into()); }
        Ok(id)
    }

    pub(crate) fn remove_symbol_file(&self, id: &str, path: &str) -> Result<(), String> {
        self.with_existing(id, |s| s.symbols.remove_file(path))?;
        Ok(())
    }

    pub(crate) fn install_grant(&self, id: &str, grant: ExecutionGrant) -> Result<(), String> {
        self.with_existing(id, |s| {
            if s.scopes.disconnected() || !s.rollout.shared_dispatch ||
               !s.remote.as_ref().is_some_and(|r| r.active() && r.client.project_id() == grant.project_id && r.account == grant.actor_id) {
                return Err("shared dispatch unavailable".into());
            }
            s.gate.install(grant)
        })?.ok_or_else(|| "project detached".to_string())
    }

    pub(crate) fn forget_grant(&self, id: &str, grant: &ExecutionGrant) {
        if let Ok(mut states) = self.projects.lock()
            && let Some(s) = states.get_mut(id) {
            s.gate.forget(grant);
            let _ = s.persist();
        }
    }

    fn with_project<T>(
        &self,
        project_id: &str,
        f: impl FnOnce(&mut ProjectState) -> Result<T, String>,
    ) -> Result<T, String> {
        let mut map = self.projects.lock().map_err(err)?;
        if !map.contains_key(project_id) {
            let state = ProjectState::open(&self.root, project_id)?;
            map.insert(project_id.to_owned(), state);
        }
        let state = map.get_mut(project_id).expect("project inserted");
        let out = f(state)?;
        state.persist()?;
        Ok(out)
    }

    fn with_existing<T>(
        &self,
        project_id: &str,
        f: impl FnOnce(&mut ProjectState) -> Result<T, String>,
    ) -> Result<Option<T>, String> {
        let mut map = self.projects.lock().map_err(err)?;
        if !map.contains_key(project_id) {
            let dir = self.root.join(safe_dir_segment(project_id));
            if !dir.join("coordination.sqlite").exists() {
                return Ok(None);
            }
            let state = ProjectState::open(&self.root, project_id)?;
            map.insert(project_id.to_owned(), state);
        }
        let state = map.get_mut(project_id).expect("project loaded");
        if !state.attached {
            return Ok(None);
        }
        let out = f(state)?;
        state.persist()?;
        Ok(Some(out))
    }

    /// Opt a project into multiplayer coordination (M2.5–M8).
    pub fn attach(&self, project_id: &str) -> Result<(), String> {
        self.with_project(project_id, |s| {
            s.attached = true;
            Ok(())
        })
    }

    pub fn is_attached(&self, project_id: &str) -> bool {
        self.with_existing(project_id, |_| Ok(true))
            .ok()
            .flatten()
            .unwrap_or(false)
    }

    pub fn rollout_flags(&self, project_id: &str) -> Result<RolloutFlags, String> {
        self.with_project(project_id, |s| Ok(s.rollout.clone()))
    }

    pub fn set_rollout_flags(&self, project_id: &str, mut flags: RolloutFlags) -> Result<RolloutFlags, String> {
        self.with_project(project_id, |s| {
            if s.remote.is_none() { flags.updated_at_ms = now_ms(); }
            s.rollout = flags.clone();
            s.audit_log.push(json!({
                "kind": "rolloutUpdated",
                "projectId": s.project_id,
                "flags": flags,
                "atMs": flags.updated_at_ms,
            }));
            Ok(flags)
        })
    }

    /// Lightweight decision rows for interactive UI cards.
    pub fn list_decisions_summary(
        &self,
        project_id: &str,
        viewer: &str,
        is_owner: bool,
    ) -> Result<Vec<DecisionRecord>, String> {
        self.with_project(project_id, |s| {
            s.decisions.list_decisions(project_id, viewer, is_owner, false, false)
        })
    }

    pub fn list_scopes_summary(&self, project_id: &str) -> Result<Vec<EditScope>, String> {
        let now = now_ms();
        self.with_project(project_id, |s| Ok(s.scopes.active(now)))
    }

    pub fn list_receipts_summary(&self, project_id: &str) -> Result<Vec<DeliveryReceipt>, String> {
        self.with_project(project_id, |s| Ok(s.ledger.list()))
    }

    pub(crate) fn import_room(&self, project_id: &str, flags: RolloutFlags,
        scopes: Vec<EditScope>, decisions: Vec<DecisionRecord>, receipts: Vec<DeliveryReceipt>,
    ) -> Result<(), String> {
        self.with_existing(project_id, |s| {
            for scope in scopes { s.scopes.record(scope, now_ms())?; }
            for decision in decisions { s.decisions.import_version(&decision)?; }
            for receipt in receipts { s.ledger.observe(receipt)?; }
            if s.remote.is_none() || flags.updated_at_ms >= s.rollout.updated_at_ms { s.rollout = flags; }
            Ok(())
        })?.ok_or_else(|| "project detached".to_string())
    }

    pub fn mark_synced(&self, project_id: &str) -> Result<(), String> {
        self.with_project(project_id, |s| {
            s.scopes.set_disconnected(false);
            s.last_confirmed_sync_ms = Some(now_ms());
            Ok(())
        })
    }

    /// Detach a project while preserving private local history and checkpoints.
    pub fn detach(&self, project_id: &str) -> Result<(), String> {
        self.with_project(project_id, |s| {
            s.attached = false;
            Ok(())
        })
    }

    /// Revoke a user's active scopes and grants on sign-out or membership loss.
    pub fn revoke_actor(&self, project_id: &str, actor_id: &str) -> Result<(), String> {
        self.with_project(project_id, |s| {
            s.gate.revoke_actor(actor_id);
            s.audit_log.push(json!({
                "kind": "actorRevoked",
                "actorId": actor_id,
                "atMs": now_ms(),
            }));
            Ok(())
        })
    }

    // -----------------------------------------------------------------------
    // M2.5 · Live editing awareness
    // -----------------------------------------------------------------------

    pub fn publish_scope(
        &self,
        project_id: &str,
        scope: EditScope,
    ) -> Result<(bool, Vec<ScopeCollision>), String> {
        let now = now_ms();
        self.with_project(project_id, |s| {
            let collisions = s.scopes.collisions_for(&scope, now);
            let stored = s.scopes.record(scope, now)?;
            Ok((stored, collisions))
        })
    }

    pub fn release_scope(&self, project_id: &str, scope_id: &str, generation: u64) -> Result<bool, String> {
        self.with_project(project_id, |s| Ok(s.scopes.release(scope_id, generation)))
    }

    pub fn set_disconnected(&self, project_id: &str, disconnected: bool) -> Result<(), String> {
        self.with_project(project_id, |s| {
            s.scopes.set_disconnected(disconnected);
            if !disconnected {
                s.last_confirmed_sync_ms = Some(now_ms());
            }
            Ok(())
        })
    }

    pub fn prototype_drift(
        &self,
        project_id: &str,
        repository: &str,
        target_ref: &str,
        local_base_revision: &str,
        remote_head_revision: &str,
        changed_paths: Vec<String>,
    ) -> Result<Option<DriftNotice>, String> {
        self.with_project(project_id, |s| {
            Ok(s.scopes.prototype_drift_notice(
                project_id,
                repository,
                target_ref,
                local_base_revision,
                remote_head_revision,
                changed_paths,
                now_ms(),
            ))
        })
    }

    // -----------------------------------------------------------------------
    // M3 · Initiatives, decisions, overrides & anchor checks
    // -----------------------------------------------------------------------

    pub fn upsert_initiative(&self, project_id: &str, record: InitiativeRecord) -> Result<InitiativeRecord, String> {
        self.with_project(project_id, |s| s.decisions.upsert_initiative(record))
    }

    pub fn record_decision(&self, project_id: &str, record: DecisionRecord) -> Result<DecisionRecord, String> {
        self.with_project(project_id, |s| s.decisions.record_decision(record))
    }

    pub fn vote_decision(
        &self,
        project_id: &str,
        decision_id: &str,
        version: u32,
        vote: DecisionVote,
    ) -> Result<(DecisionRecord, Option<DecisionConflict>), String> {
        self.with_project(project_id, |s| s.decisions.vote(decision_id, version, vote))
    }

    /// Explicitly override a decision when allowed by governance.
    /// Blocks override when mandatory approval (`strict_consensus`) is set.
    pub fn override_decision(
        &self,
        project_id: &str,
        decision_id: &str,
        actor_id: &str,
        rationale: &str,
        strict_consensus: bool,
    ) -> Result<DecisionRecord, String> {
        self.with_project(project_id, |s| {
            let current = s
                .decisions
                .list_decisions(project_id, actor_id, true, false, false)?
                .into_iter()
                .find(|d| d.decision_id == decision_id)
                .ok_or_else(|| "decision_not_found".to_owned())?;
            if strict_consensus && !current.required_approvers.is_empty() {
                return Err("override_blocked: mandatory approval policy requires required approvers".into());
            }
            let mut next = current.clone();
            next.status = DecisionStatus::Accepted;
            next.anchor_state = AnchorState::Valid;
            next.author = actor_id.to_owned();
            next.rationale = format!("[override by {actor_id}] {rationale}");
            next.updated_at_ms = now_ms();
            next.votes.clear();
            let saved = s.decisions.record_decision(next)?;
            s.audit_log.push(json!({
                "kind": "decisionOverride",
                "decisionId": decision_id,
                "version": saved.version,
                "actorId": actor_id,
                "rationale": rationale,
                "atMs": saved.updated_at_ms,
            }));
            Ok(saved)
        })
    }

    pub fn revalidate_decision_anchors(&self, project_id: &str, checkout_root: &Path) -> Result<usize, String> {
        self.with_project(project_id, |s| {
            s.decisions.revalidate_anchors(project_id, checkout_root, now_ms())
        })
    }

    // -----------------------------------------------------------------------
    // M4 · Paginated read-only queries & pre-turn briefing
    // -----------------------------------------------------------------------

    pub fn query_active_scopes(
        &self,
        project_id: &str,
        track_id: Option<&str>,
        cursor: Option<&str>,
        limit: Option<usize>,
    ) -> Result<ContextQueryPage<EditScope>, String> {
        let now = now_ms();
        let res = self.with_existing(project_id, |s| {
            let items: Vec<EditScope> = s
                .scopes
                .active(now)
                .into_iter()
                .filter(|sc| match (track_id, sc.track_id.as_deref()) {
                    (Some(q), Some(t)) => q == t,
                    (None, Some(_)) => false,
                    _ => true,
                })
                .collect();
            Ok(paginate(&items, cursor, limit))
        })?;
        Ok(res.unwrap_or_else(|| {
            ContextQueryPage::unavailable("coordination room not attached for this project")
        }))
    }

    pub fn query_decisions(
        &self,
        project_id: &str,
        viewer: &str,
        is_owner: bool,
        active_only: bool,
        include_history: bool,
        cursor: Option<&str>,
        limit: Option<usize>,
    ) -> Result<ContextQueryPage<DecisionRecord>, String> {
        let res = self.with_existing(project_id, |s| {
            let items =
                s.decisions
                    .list_decisions(project_id, viewer, is_owner, active_only, include_history)?;
            Ok(paginate(&items, cursor, limit))
        })?;
        Ok(res.unwrap_or_else(|| {
            ContextQueryPage::unavailable("coordination room not attached for this project")
        }))
    }

    pub fn query_symbol_changes(
        &self,
        project_id: &str,
        viewer: &str,
        is_owner: bool,
        track_id: Option<&str>,
        path_filter: Option<&str>,
        cursor: Option<&str>,
        limit: Option<usize>,
    ) -> Result<ContextQueryPage<SymbolDelta>, String> {
        let res = self.with_existing(project_id, |s| {
            let items: Vec<SymbolDelta> = s
                .symbols
                .query_deltas(viewer, is_owner, track_id)?
                .into_iter()
                .filter(|d| path_filter.is_none_or(|p| d.path == p))
                .collect();
            Ok(paginate(&items, cursor, limit))
        })?;
        Ok(res.unwrap_or_else(|| {
            ContextQueryPage::unavailable("coordination room not attached for this project")
        }))
    }

    pub fn query_recent_integrations(
        &self,
        project_id: &str,
        status_filter: Option<&str>,
        cursor: Option<&str>,
        limit: Option<usize>,
    ) -> Result<ContextQueryPage<DeliveryReceipt>, String> {
        let res = self.with_existing(project_id, |s| {
            let items: Vec<DeliveryReceipt> = s
                .ledger
                .list()
                .into_iter()
                .filter(|r| {
                    status_filter.is_none_or(|st| {
                        serde_json::to_value(r.status)
                            .ok()
                            .and_then(|v| v.as_str().map(|s| s.eq_ignore_ascii_case(st)))
                            .unwrap_or(false)
                    })
                })
                .collect();
            Ok(paginate(&items, cursor, limit))
        })?;
        Ok(res.unwrap_or_else(|| {
            ContextQueryPage::unavailable("coordination room not attached for this project")
        }))
    }

    /// Build a budgeted pre-turn briefing if coordination is attached for `project_id`.
    #[allow(clippy::too_many_arguments)]
    pub fn pre_turn_briefing(
        &self,
        project_id: &str,
        viewer: &str,
        is_owner: bool,
        track_id: Option<&str>,
        prompt: &str,
        expected_paths: &[String],
        config: &BriefingConfig,
    ) -> Result<Option<TurnBriefing>, String> {
        let now = now_ms();
        self.with_existing(project_id, |s| {
            if !s.rollout.pre_turn_briefing {
                return Ok(TurnBriefing {
                    project_id: s.project_id.clone(),
                    rendered: String::new(),
                    estimated_tokens: 0,
                    max_tokens: config.max_tokens,
                    truncated: false,
                    omitted_count: 0,
                    items: Vec::new(),
                });
            }
            let scopes = s.scopes.active(now);
            let decisions = s.decisions.list_decisions(project_id, viewer, is_owner, true, false)?;
            let symbols = s.symbols.query_deltas(viewer, is_owner, track_id)?;
            let initiatives = s.decisions.list_initiatives(project_id, viewer, is_owner)?;
            let receipts = s.ledger.list();
            let src = ContextSources {
                project_id,
                viewer,
                is_owner,
                track_id,
                prompt,
                expected_paths,
                scopes: &scopes,
                decisions: &decisions,
                symbols: &symbols,
                initiatives: &initiatives,
                receipts: &receipts,
                now_ms: now,
            };
            Ok(build_turn_briefing(&src, config))
        })
    }

    // -----------------------------------------------------------------------
    // M5 · Fenced execution grants
    // -----------------------------------------------------------------------

    #[allow(clippy::too_many_arguments)]
    pub fn claim_grant(
        &self,
        project_id: &str,
        task_id: &str,
        track_id: &str,
        task_version: u32,
        actor_id: &str,
        device_id: &str,
        funding: GrantFunding,
        membership_revision: u64,
        lease_ms: i64,
        takeover: bool,
    ) -> Result<ExecutionGrant, String> {
        self.with_project(project_id, |s| {
            s.gate.claim(
                project_id,
                task_id,
                track_id,
                task_version,
                actor_id,
                device_id,
                funding,
                membership_revision,
                lease_ms,
                takeover,
                now_ms(),
            )
        })
    }

    pub fn validate_grant_fence(
        &self,
        project_id: &str,
        task_id: &str,
        track_id: &str,
        fence: u64,
        actor_id: &str,
    ) -> Result<ExecutionGrant, String> {
        self.with_project(project_id, |s| {
            s.gate
                .validate_fence(task_id, track_id, fence, actor_id, now_ms())
                .cloned()
        })
    }

    // -----------------------------------------------------------------------
    // M6 · Portable checkpoints
    // -----------------------------------------------------------------------

    #[allow(clippy::too_many_arguments)]
    pub fn capture_and_store_checkpoint(
        &self,
        project_id: &str,
        repo: &Path,
        checkpoint_id: &str,
        initiative_id: Option<String>,
        task_id: &str,
        task_version: u32,
        track_id: &str,
        attempt_generation: u64,
        target_ref: &str,
        outstanding_effects: Vec<OutstandingEffect>,
        created_by: &str,
        audience: Vec<String>,
    ) -> Result<PortableCheckpoint, String> {
        let (cp, patch) = capture_checkpoint(
            repo,
            checkpoint_id,
            project_id,
            initiative_id,
            task_id,
            task_version,
            track_id,
            attempt_generation,
            target_ref,
            outstanding_effects,
            created_by,
            now_ms(),
            audience,
        )?;
        self.with_project(project_id, |s| {
            s.persist_checkpoint(&cp, &patch)?;
            s.checkpoints.insert(cp.checkpoint_id.clone(), (cp.clone(), patch));
            Ok(cp)
        })
    }

    pub fn restore_stored_checkpoint(
        &self,
        project_id: &str,
        checkpoint_id: &str,
        target_worktree: &Path,
    ) -> Result<RestoreOutcome, String> {
        self.with_project(project_id, |s| {
            let Some((cp, patch)) = s.checkpoints.get(checkpoint_id) else {
                return Ok(RestoreOutcome {
                    restored: false,
                    checkpoint_id: checkpoint_id.to_owned(),
                    worktree_path: None,
                    base_verified: false,
                    digest_verified: false,
                    blocked_effects: Vec::new(),
                    reason: Some("checkpoint_unavailable".into()),
                });
            };
            Ok(restore_checkpoint(cp, patch, target_worktree))
        })
    }

    // -----------------------------------------------------------------------
    // M7 · Symbol intelligence
    // -----------------------------------------------------------------------

    #[allow(clippy::too_many_arguments)]
    pub fn refresh_symbol_file(
        &self,
        project_id: &str,
        repository: &str,
        target_ref: &str,
        base_revision: &str,
        track_id: Option<&str>,
        audience: &[String],
        mode: ScopeMode,
        path: &str,
        source: &str,
        generation: u64,
    ) -> Result<(SymbolConfidence, Vec<SymbolDelta>), String> {
        self.with_project(project_id, |s| {
            s.symbols.refresh_file(
                project_id,
                repository,
                target_ref,
                base_revision,
                track_id,
                audience,
                mode,
                path,
                source,
                generation,
                now_ms(),
            )
        })
    }

    pub fn contract_warnings(
        &self,
        project_id: &str,
        viewer: &str,
        is_owner: bool,
        track_id: Option<&str>,
    ) -> Result<Vec<ContractWarning>, String> {
        self.with_project(project_id, |s| s.symbols.contract_warnings(viewer, is_owner, track_id))
    }

    pub fn queue_turn_warning(
        &self,
        project_id: &str,
        turn_id: &str,
        warning: &ContractWarning,
    ) -> Result<(), String> {
        self.with_project(project_id, |s| s.symbols.queue_warning(turn_id, warning))
    }

    pub fn drain_turn_warnings(
        &self,
        project_id: &str,
        turn_id: &str,
    ) -> Result<Vec<ContractWarning>, String> {
        self.with_project(project_id, |s| s.symbols.drain_warnings(turn_id))
    }

    // -----------------------------------------------------------------------
    // M8 · Delivery recovery & target reconciliation
    // -----------------------------------------------------------------------

    pub fn record_receipt(
        &self,
        project_id: &str,
        receipt: DeliveryReceipt,
        unattended: bool,
    ) -> Result<(DeliveryReceipt, bool), String> {
        self.with_project(project_id, |s| {
            s.ledger.record_receipt(receipt, unattended, &mut s.gate, now_ms())
        })
    }

    pub fn reconcile_delivery(
        &self,
        project_id: &str,
        operation_key: &str,
        repo: &Path,
        dependents: &[String],
        settled_paths: Option<&[String]>,
        disconnected_worker: bool,
    ) -> Result<ReconcileOutcome, String> {
        self.with_project(project_id, |s| {
            s.ledger.reconcile(
                operation_key,
                repo,
                dependents,
                settled_paths,
                disconnected_worker,
                &mut s.scopes,
                &s.symbols,
                now_ms(),
            )
        })
    }

    /// Compact summary consumed by `ProjectSharing` and the desktop UI.
    pub fn summary(&self, project_id: &str, viewer: &str, is_owner: bool, track_id: Option<&str>) -> Result<Value, String> {
        let now = now_ms();
        let res = self.with_existing(project_id, |s| {
            let active_scopes = s.scopes.active(now);
            let mut scope_warnings = 0usize;
            for (i, a) in active_scopes.iter().enumerate() {
                for b in active_scopes.iter().skip(i + 1) {
                    if crate::scope_awareness::classify_collision(a, b, !cfg!(windows), now, false)
                        == zeron_proto::multiplayer::ScopeCollisionKind::WarnBoth
                    {
                        scope_warnings += 1;
                    }
                }
            }
            let decisions = s.decisions.list_decisions(project_id, viewer, is_owner, false, false)?;
            let stale_decisions = decisions
                .iter()
                .filter(|d| d.status == DecisionStatus::Stale || d.status == DecisionStatus::Conflicting)
                .count();
            let contract_warnings = s.symbols.contract_warnings(viewer, is_owner, track_id)?.len();
            let unconfirmed_receipts = s
                .ledger
                .list()
                .iter()
                .filter(|r| {
                    matches!(
                        r.status,
                        zeron_proto::multiplayer::DeliveryStatus::Unconfirmed
                            | zeron_proto::multiplayer::DeliveryStatus::Disputed
                    )
                })
                .count();
            Ok(json!({
                "projectId": s.project_id,
                "attached": true,
                "lastConfirmedSyncMs": s.last_confirmed_sync_ms,
                "disconnected": s.scopes.disconnected(),
                "scopeWarnings": scope_warnings,
                "activeScopes": active_scopes.len(),
                "staleDecisions": stale_decisions,
                "contractWarnings": contract_warnings,
                "unconfirmedReceipts": unconfirmed_receipts,
                "recoverableCheckpoints": s.checkpoints.len(),
                "rollout": s.rollout,
                "decisions": decisions.iter().take(20).collect::<Vec<_>>(),
            }))
        })?;
        Ok(res.unwrap_or_else(|| {
            json!({
                "projectId": project_id,
                "attached": false,
                "scopeWarnings": 0,
                "staleDecisions": 0,
                "contractWarnings": 0,
                "unconfirmedReceipts": 0,
                "recoverableCheckpoints": 0,
                "rollout": RolloutFlags::default(),
                "decisions": [],
            })
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use zeron_proto::multiplayer::{FundingKind, ScopeAttribution, ScopeKind};

    #[test]
    fn durable_coordinator_survives_restart_across_waves() {
        let dir = tempfile::tempdir().unwrap();
        let coord = ProjectCoordination::new(dir.path());
        coord.attach("proj-1").unwrap();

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

        coord
            .publish_scope(
                "proj-1",
                EditScope {
                    scope_id: "s1".into(),
                    project_id: "proj-1".into(),
                    repository: "repo-1".into(),
                    target_ref: "main".into(),
                    base_revision: "base".into(),
                    workspace_id: "ws-a".into(),
                    actor_id: "alice".into(),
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
                    updated_at_ms: now_ms(),
                    expires_at_ms: now_ms() + 60_000,
                },
            )
            .unwrap();

        // Reopen from disk and confirm durability
        drop(coord);
        let reopened = ProjectCoordination::new(dir.path());
        assert!(
            reopened
                .validate_grant_fence("proj-1", "t1", "main", grant.fence, "alice")
                .is_ok()
        );
        let brief = reopened
            .pre_turn_briefing(
                "proj-1",
                "bob",
                false,
                None,
                "touch auth.rs",
                &["src/auth.rs".into()],
                &BriefingConfig::default(),
            )
            .unwrap()
            .unwrap();
        assert!(brief.rendered.contains("src/auth.rs"));

        let summary = reopened.summary("proj-1", "bob", false, None).unwrap();
        assert_eq!(summary["activeScopes"], 1);
    }
}
