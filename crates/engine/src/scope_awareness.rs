//! M2.5 — Live editing awareness, path safety, collision matrix, and drift notices.
//!
//! Warnings never grant reservations or execution rights. Prototype scopes
//! receive local drift notices without publishing claims. Incognito scopes
//! never publish presence, scopes, decisions, or symbol deltas.

use std::collections::BTreeMap;

use zeron_proto::multiplayer::{
    DriftNotice, EditScope, ScopeAttribution, ScopeCollision, ScopeCollisionKind, ScopeKind,
    ScopeMode,
};

/// Normalise a repo-relative path, rejecting escapes, absolute paths, drive
/// letters, null bytes, and empty segments.
pub fn normalize_repo_path(raw: &str) -> Result<String, String> {
    if raw.is_empty() || raw.len() > 512 {
        return Err("path length out of bounds".into());
    }
    if raw.contains('\0') || raw.starts_with('/') || raw.starts_with('\\') {
        return Err("path must be repo-relative".into());
    }
    let bytes = raw.as_bytes();
    if bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
        return Err("absolute drive path rejected".into());
    }
    let parts: Vec<&str> = raw
        .split(['/', '\\'])
        .filter(|s| !s.is_empty() && *s != ".")
        .collect();
    if parts.is_empty() || parts.iter().any(|p| *p == "..") {
        return Err("path escape rejected".into());
    }
    Ok(parts.join("/"))
}

/// Exclude generated build outputs, secrets, and private workspaces before
/// capturing or publishing live editing metadata.
pub fn is_excluded_path(path: &str) -> bool {
    let lower = path.to_ascii_lowercase();
    let filename = lower.rsplit('/').next().unwrap_or(lower.as_str());
    if filename == ".env"
        || filename.starts_with(".env.")
        || filename.ends_with(".pem")
        || filename.ends_with(".key")
        || filename == "id_rsa"
        || filename == "credentials.json"
    {
        return true;
    }
    let excluded_prefixes = [
        ".git/",
        "target/",
        "node_modules/",
        ".zeron-staging/",
        ".next/",
        "dist/",
        "build/",
    ];
    excluded_prefixes.iter().any(|p| lower.starts_with(p))
        || lower.contains("/node_modules/")
        || lower.contains("/target/")
        || lower.contains("/.zeron-staging/")
}

/// Attribute an observed file modification based on active turn/worktree state.
/// A filesystem watcher alone can never prove the writer.
pub fn attribute_edit(
    known_chat_turn: bool,
    known_task_attempt: bool,
    confirmed_external_editor: bool,
) -> ScopeAttribution {
    if known_task_attempt {
        ScopeAttribution::Task
    } else if known_chat_turn {
        ScopeAttribution::Chat
    } else if confirmed_external_editor {
        ScopeAttribution::External
    } else {
        ScopeAttribution::Unknown
    }
}

fn paths_overlap(a: &EditScope, b: &EditScope, case_sensitive: bool) -> bool {
    let (ap, bp) = if case_sensitive {
        (a.path.clone(), b.path.clone())
    } else {
        (a.path.to_ascii_lowercase(), b.path.to_ascii_lowercase())
    };
    if ap == bp {
        return true;
    }
    if a.kind == ScopeKind::Directory && bp.starts_with(&format!("{ap}/")) {
        return true;
    }
    if b.kind == ScopeKind::Directory && ap.starts_with(&format!("{bp}/")) {
        return true;
    }
    false
}

/// Evaluate the M2.5 collision matrix between two scopes.
pub fn classify_collision(
    local: &EditScope,
    peer: &EditScope,
    case_sensitive: bool,
    now_ms: i64,
    disconnected: bool,
) -> ScopeCollisionKind {
    if local.scope_id == peer.scope_id
        || local.mode == ScopeMode::Incognito
        || peer.mode == ScopeMode::Incognito
    {
        return ScopeCollisionKind::Disjoint;
    }
    if peer.expires_at_ms <= now_ms {
        return ScopeCollisionKind::Disjoint;
    }
    if local.repository != peer.repository || local.target_ref != peer.target_ref {
        return ScopeCollisionKind::Disjoint;
    }
    if local.kind == ScopeKind::Read && peer.kind == ScopeKind::Read {
        return ScopeCollisionKind::Disjoint;
    }
    if !paths_overlap(local, peer, case_sensitive) {
        return ScopeCollisionKind::Disjoint;
    }
    if local.mode == ScopeMode::Prototype {
        let _ = disconnected;
        return ScopeCollisionKind::PrototypeDrift;
    }
    let same_bakeoff = local.mode == ScopeMode::Bakeoff
        && peer.mode == ScopeMode::Bakeoff
        && local.group_id.is_some()
        && local.group_id == peer.group_id
        && local.track_id.is_some()
        && peer.track_id.is_some()
        && local.track_id != peer.track_id
        && local.isolated_worktree
        && peer.isolated_worktree
        && local.workspace_id != peer.workspace_id;
    if same_bakeoff {
        ScopeCollisionKind::AllowedIsolatedBakeoff
    } else {
        ScopeCollisionKind::WarnBoth
    }
}

/// Local registry holding active scopes, stale-generation filtering, and
/// disconnected freshness state.
#[derive(Default, serde::Serialize, serde::Deserialize)]
pub struct ScopeRegistry {
    scopes: BTreeMap<String, EditScope>,
    case_sensitive: bool,
    disconnected: bool,
}

impl ScopeRegistry {
    pub fn new(case_sensitive: bool) -> Self {
        Self {
            scopes: BTreeMap::new(),
            case_sensitive,
            disconnected: false,
        }
    }

    pub(crate) fn disconnected(&self) -> bool {
        self.disconnected
    }

    pub fn set_disconnected(&mut self, disconnected: bool) {
        self.disconnected = disconnected;
    }

    /// Upsert a scope while dropping private modes, excluded paths, path
    /// escapes, and delayed older generations.
    pub fn record(&mut self, mut scope: EditScope, now_ms: i64) -> Result<bool, String> {
        if matches!(scope.mode, ScopeMode::Incognito | ScopeMode::Prototype) {
            // Private modes must never be stored as shared claims.
            return Ok(false);
        }
        let normalized = normalize_repo_path(&scope.path)?;
        if is_excluded_path(&normalized) {
            return Ok(false);
        }
        if scope.workspace_id.contains('/') || scope.workspace_id.contains('\\') {
            return Err("workspace_id must be opaque, not a filesystem path".into());
        }
        scope.path = normalized;
        self.prune_expired(now_ms);
        if let Some(existing) = self.scopes.get(&scope.scope_id)
            && scope.generation < existing.generation
        {
            return Ok(false);
        }
        self.scopes.insert(scope.scope_id.clone(), scope);
        Ok(true)
    }

    /// Release a scope only when the release generation is current or newer.
    pub fn release(&mut self, scope_id: &str, generation: u64) -> bool {
        let Some(existing) = self.scopes.get(scope_id) else {
            return false;
        };
        if generation < existing.generation {
            return false;
        }
        self.scopes.remove(scope_id);
        true
    }

    pub fn prune_expired(&mut self, now_ms: i64) -> usize {
        let before = self.scopes.len();
        self.scopes.retain(|_, s| s.expires_at_ms > now_ms);
        before - self.scopes.len()
    }

    pub fn retire_by_target(
        &mut self,
        repository: &str,
        target_ref: &str,
        paths: Option<&[String]>,
    ) -> usize {
        let before = self.scopes.len();
        self.scopes.retain(|_, s| {
            if s.repository != repository || s.target_ref != target_ref {
                return true;
            }
            match paths {
                Some(filter) if !filter.is_empty() => !filter.iter().any(|p| p == &s.path),
                _ => false,
            }
        });
        before - self.scopes.len()
    }

    pub fn active(&mut self, now_ms: i64) -> Vec<EditScope> {
        self.prune_expired(now_ms);
        self.scopes.values().cloned().collect()
    }

    pub fn collisions_for(&mut self, candidate: &EditScope, now_ms: i64) -> Vec<ScopeCollision> {
        self.prune_expired(now_ms);
        let mut out = Vec::new();
        for peer in self.scopes.values() {
            let kind = classify_collision(candidate, peer, self.case_sensitive, now_ms, self.disconnected);
            if kind == ScopeCollisionKind::Disjoint {
                continue;
            }
            let (reason, suggested_actions) = match kind {
                ScopeCollisionKind::WarnBoth => (
                    if candidate.base_revision != peer.base_revision {
                        "overlapping scope on different base revisions"
                    } else {
                        "overlapping active scope on the same target"
                    }
                    .to_owned(),
                    vec![
                        "createCheckpoint".into(),
                        "useIsolatedWorktree".into(),
                        "coordinateWithPeer".into(),
                    ],
                ),
                ScopeCollisionKind::AllowedIsolatedBakeoff => (
                    "same bakeoff group with distinct tracks and verified isolated worktrees".into(),
                    Vec::new(),
                ),
                ScopeCollisionKind::PrototypeDrift => (
                    "target advanced relative to prototype checkout".into(),
                    vec!["refreshBase".into(), "recheckBeforePromotion".into()],
                ),
                ScopeCollisionKind::Disjoint => unreachable!(),
            };
            out.push(ScopeCollision {
                kind,
                path: candidate.path.clone(),
                peer_scope_id: peer.scope_id.clone(),
                peer_actor_id: peer.actor_id.clone(),
                peer_session_id: peer.session_id.clone(),
                peer_task_id: peer.task_id.clone(),
                reason,
                suggested_actions,
                stale: self.disconnected,
            });
        }
        out
    }

    /// Build a local drift notice for a prototype checkout when the remote
    /// target has moved ahead of the local base revision.
    pub fn prototype_drift_notice(
        &self,
        project_id: &str,
        repository: &str,
        target_ref: &str,
        local_base_revision: &str,
        remote_head_revision: &str,
        changed_paths: Vec<String>,
        detected_at_ms: i64,
    ) -> Option<DriftNotice> {
        if local_base_revision == remote_head_revision {
            return None;
        }
        Some(DriftNotice {
            project_id: project_id.to_owned(),
            repository: repository.to_owned(),
            target_ref: target_ref.to_owned(),
            local_base_revision: local_base_revision.to_owned(),
            remote_head_revision: remote_head_revision.to_owned(),
            changed_paths,
            detected_at_ms,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(id: &str, actor: &str, path: &str, mode: ScopeMode, generation: u64) -> EditScope {
        EditScope {
            scope_id: id.into(),
            project_id: "proj-1".into(),
            repository: "repo-1".into(),
            target_ref: "main".into(),
            base_revision: "base-1".into(),
            workspace_id: format!("ws-{actor}"),
            actor_id: actor.into(),
            session_id: format!("sess-{actor}"),
            task_id: None,
            group_id: None,
            track_id: None,
            mode,
            kind: ScopeKind::Write,
            attribution: ScopeAttribution::Chat,
            path: path.into(),
            isolated_worktree: false,
            generation,
            updated_at_ms: 1000,
            expires_at_ms: 60_000,
        }
    }

    #[test]
    fn path_normalization_and_exclusions() {
        assert_eq!(normalize_repo_path("src\\auth/../auth/mod.rs").err().is_some(), true);
        assert!(normalize_repo_path("/etc/passwd").is_err());
        assert!(normalize_repo_path("C:\\secret\\a.rs").is_err());
        assert_eq!(normalize_repo_path("./src\\auth.rs").unwrap(), "src/auth.rs");
        assert!(is_excluded_path(".env.local"));
        assert!(is_excluded_path("target/debug/app"));
        assert!(!is_excluded_path("src/auth.rs"));
    }

    #[test]
    fn collision_matrix_covers_shared_bakeoff_prototype_incognito_and_expiry() {
        let mut reg = ScopeRegistry::new(false);
        assert!(reg.record(sample("s1", "a", "src/Auth.rs", ScopeMode::Shared, 2), 1000).unwrap());
        // Stale generation dropped
        assert!(!reg.record(sample("s1", "a", "src/other.rs", ScopeMode::Shared, 1), 1000).unwrap());
        assert!(!reg.release("s1", 1));
        // Private modes never recorded
        assert!(!reg.record(sample("p1", "a", "src/x.rs", ScopeMode::Prototype, 1), 1000).unwrap());
        assert!(!reg.record(sample("i1", "a", "src/x.rs", ScopeMode::Incognito, 1), 1000).unwrap());

        // Case-insensitive overlap warns both
        let b = sample("s2", "b", "src/auth.rs", ScopeMode::Shared, 1);
        let hits = reg.collisions_for(&b, 2000);
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].kind, ScopeCollisionKind::WarnBoth);

        // Prototype gets drift notice rather than claiming
        let proto = sample("proto", "b", "src/auth.rs", ScopeMode::Prototype, 1);
        let phits = reg.collisions_for(&proto, 2000);
        assert_eq!(phits[0].kind, ScopeCollisionKind::PrototypeDrift);

        // Same bakeoff group with distinct tracks and isolated worktrees allowed
        let mut ba = sample("ba", "a", "src/ui.rs", ScopeMode::Bakeoff, 1);
        ba.group_id = Some("g1".into());
        ba.track_id = Some("t1".into());
        ba.isolated_worktree = true;
        reg.record(ba, 2000).unwrap();

        let mut bb = sample("bb", "b", "src/ui.rs", ScopeMode::Bakeoff, 1);
        bb.group_id = Some("g1".into());
        bb.track_id = Some("t2".into());
        bb.isolated_worktree = true;
        let bhits = reg.collisions_for(&bb, 2000);
        assert_eq!(bhits.len(), 1);
        assert_eq!(bhits[0].kind, ScopeCollisionKind::AllowedIsolatedBakeoff);

        // Expired scope disappears
        assert!(reg.collisions_for(&b, 70_000).is_empty());
    }

    #[test]
    fn disconnected_marks_collisions_stale_and_attribution_does_not_guess() {
        let mut reg = ScopeRegistry::new(true);
        reg.record(sample("s1", "a", "src/a.rs", ScopeMode::Shared, 1), 1000).unwrap();
        reg.set_disconnected(true);
        let hits = reg.collisions_for(&sample("s2", "b", "src/a.rs", ScopeMode::Shared, 1), 2000);
        assert!(hits[0].stale);
        assert_eq!(attribute_edit(false, false, false), ScopeAttribution::Unknown);
        assert_eq!(attribute_edit(true, false, false), ScopeAttribution::Chat);
    }
}
