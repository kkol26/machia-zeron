//! M3 — Durable SQLite store for initiatives and versioned decisions.
//!
//! Preserves complete history across restarts, invalidates votes on superseded
//! versions, flags deleted/renamed anchors as stale, detects conflicting
//! approvals, and filters by audience.

use std::path::Path;
use std::sync::Mutex;

use rusqlite::{Connection, OptionalExtension, params};
use zeron_proto::multiplayer::{
    AnchorState, DecisionConflict, DecisionRecord, DecisionStatus, DecisionVote, InitiativeRecord,
};

fn err(e: impl std::fmt::Display) -> String {
    e.to_string()
}

fn audience_allows(audience: &[String], viewer: &str, is_owner: bool) -> bool {
    audience.is_empty() || is_owner || audience.iter().any(|u| u == viewer)
}

pub struct DecisionStore {
    db: Mutex<Connection>,
}

impl DecisionStore {
    pub fn open(path: &Path) -> Result<Self, String> {
        let conn = Connection::open(path).map_err(err)?;
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS initiatives (
                initiative_id TEXT PRIMARY KEY,
                project_id TEXT NOT NULL,
                json TEXT NOT NULL,
                updated_at_ms INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS decisions (
                decision_id TEXT NOT NULL,
                version INTEGER NOT NULL,
                project_id TEXT NOT NULL,
                json TEXT NOT NULL,
                updated_at_ms INTEGER NOT NULL,
                PRIMARY KEY (decision_id, version)
            );",
        )
        .map_err(err)?;
        Ok(Self {
            db: Mutex::new(conn),
        })
    }

    pub fn upsert_initiative(&self, mut record: InitiativeRecord) -> Result<InitiativeRecord, String> {
        let db = self.db.lock().map_err(err)?;
        let prev_version: Option<u32> = db
            .query_row(
                "SELECT json FROM initiatives WHERE initiative_id = ?1",
                params![record.initiative_id],
                |row| row.get::<_, String>(0),
            )
            .optional()
            .map_err(err)?
            .and_then(|j| serde_json::from_str::<InitiativeRecord>(&j).ok())
            .map(|r| r.plan_version);
        if let Some(prev) = prev_version {
            record.plan_version = prev + 1;
        } else if record.plan_version == 0 {
            record.plan_version = 1;
        }
        let json = serde_json::to_string(&record).map_err(err)?;
        db.execute(
            "INSERT OR REPLACE INTO initiatives VALUES (?1, ?2, ?3, ?4)",
            params![record.initiative_id, record.project_id, json, record.updated_at_ms],
        )
        .map_err(err)?;
        Ok(record)
    }

    pub fn list_initiatives(
        &self,
        project_id: &str,
        viewer: &str,
        is_owner: bool,
    ) -> Result<Vec<InitiativeRecord>, String> {
        let db = self.db.lock().map_err(err)?;
        let mut stmt = db
            .prepare("SELECT json FROM initiatives WHERE project_id = ?1 ORDER BY updated_at_ms DESC")
            .map_err(err)?;
        let rows = stmt
            .query_map(params![project_id], |r| r.get::<_, String>(0))
            .map_err(err)?;
        let mut out = Vec::new();
        for row in rows {
            let rec: InitiativeRecord = serde_json::from_str(&row.map_err(err)?).map_err(err)?;
            if audience_allows(&rec.audience, viewer, is_owner) {
                out.push(rec);
            }
        }
        Ok(out)
    }

    /// Record a new decision version, superseding any prior version and
    /// preserving full historical rationale.
    /// Replaying a room version must never create a new local decision version.
    pub(crate) fn import_version(&self, record: &DecisionRecord) -> Result<(), String> {
        let db = self.db.lock().map_err(err)?;
        db.execute(
            "INSERT INTO decisions VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(decision_id, version) DO UPDATE SET json=excluded.json,
             updated_at_ms=excluded.updated_at_ms WHERE excluded.updated_at_ms > decisions.updated_at_ms",
            params![record.decision_id, record.version, record.project_id,
                    serde_json::to_string(record).map_err(err)?, record.updated_at_ms],
        ).map_err(err)?;
        Ok(())
    }

    pub fn record_decision(&self, mut record: DecisionRecord) -> Result<DecisionRecord, String> {
        let db = self.db.lock().map_err(err)?;
        let prior_json: Option<String> = db
            .query_row(
                "SELECT json FROM decisions WHERE decision_id = ?1 ORDER BY version DESC LIMIT 1",
                params![record.decision_id],
                |r| r.get(0),
            )
            .optional()
            .map_err(err)?;
        if let Some(json) = prior_json {
            let mut prior: DecisionRecord = serde_json::from_str(&json).map_err(err)?;
            record.version = prior.version + 1;
            prior.status = DecisionStatus::Superseded;
            prior.superseded_by = Some(format!("{}@v{}", record.decision_id, record.version));
            prior.updated_at_ms = record.updated_at_ms;
            let updated_prior = serde_json::to_string(&prior).map_err(err)?;
            db.execute(
                "UPDATE decisions SET json = ?3, updated_at_ms = ?4 WHERE decision_id = ?1 AND version = ?2",
                params![prior.decision_id, prior.version, updated_prior, prior.updated_at_ms],
            )
            .map_err(err)?;
        } else {
            record.version = 1;
        }
        let json = serde_json::to_string(&record).map_err(err)?;
        db.execute(
            "INSERT INTO decisions VALUES (?1, ?2, ?3, ?4, ?5)",
            params![
                record.decision_id,
                record.version,
                record.project_id,
                json,
                record.updated_at_ms
            ],
        )
        .map_err(err)?;
        Ok(record)
    }

    /// Cast a vote on the latest decision version. Late votes on superseded
    /// versions are rejected; opposing votes transition status to `Conflicting`.
    pub fn vote(
        &self,
        decision_id: &str,
        version: u32,
        vote: DecisionVote,
    ) -> Result<(DecisionRecord, Option<DecisionConflict>), String> {
        let db = self.db.lock().map_err(err)?;
        let latest_version: u32 = db
            .query_row(
                "SELECT MAX(version) FROM decisions WHERE decision_id = ?1",
                params![decision_id],
                |r| r.get(0),
            )
            .map_err(err)?;
        if latest_version != version {
            return Err("stale decision version: votes on superseded versions are rejected".into());
        }
        let raw: String = db
            .query_row(
                "SELECT json FROM decisions WHERE decision_id = ?1 AND version = ?2",
                params![decision_id, version],
                |r| r.get(0),
            )
            .map_err(err)?;
        let mut rec: DecisionRecord = serde_json::from_str(&raw).map_err(err)?;
        rec.votes.retain(|v| v.actor_id != vote.actor_id);
        rec.updated_at_ms = vote.voted_at_ms;
        rec.votes.push(vote);

        let approving: Vec<String> = rec
            .votes
            .iter()
            .filter(|v| v.approve)
            .map(|v| v.actor_id.clone())
            .collect();
        let rejecting: Vec<String> = rec
            .votes
            .iter()
            .filter(|v| !v.approve)
            .map(|v| v.actor_id.clone())
            .collect();

        let conflict = if !approving.is_empty() && !rejecting.is_empty() {
            rec.status = DecisionStatus::Conflicting;
            Some(DecisionConflict {
                decision_id: rec.decision_id.clone(),
                version: rec.version,
                approving_actors: approving,
                rejecting_actors: rejecting,
                reason: "incompatible votes require resolution".into(),
            })
        } else {
            if !approving.is_empty()
                && rec
                    .required_approvers
                    .iter()
                    .all(|req| approving.iter().any(|a| a == req))
            {
                rec.status = DecisionStatus::Accepted;
            }
            None
        };

        let json = serde_json::to_string(&rec).map_err(err)?;
        db.execute(
            "UPDATE decisions SET json = ?3, updated_at_ms = ?4 WHERE decision_id = ?1 AND version = ?2",
            params![decision_id, version, json, rec.updated_at_ms],
        )
        .map_err(err)?;
        Ok((rec, conflict))
    }

    /// Verify decision file anchors against a checkout directory; missing files
    /// mark the decision `Stale` (`AnchorState::Deleted`) so it drops out of
    /// active instructions while remaining in history.
    pub fn revalidate_anchors(
        &self,
        project_id: &str,
        checkout_root: &Path,
        now_ms: i64,
    ) -> Result<usize, String> {
        let decisions = self.list_decisions(project_id, "", true, false, false)?;
        let db = self.db.lock().map_err(err)?;
        let mut stale_count = 0;
        for mut rec in decisions {
            if rec.paths.is_empty() {
                continue;
            }
            let missing = rec.paths.iter().any(|p| !checkout_root.join(p).exists());
            let next_anchor = if missing {
                AnchorState::Deleted
            } else {
                AnchorState::Valid
            };
            if next_anchor != rec.anchor_state {
                rec.anchor_state = next_anchor;
                if missing {
                    rec.status = DecisionStatus::Stale;
                    stale_count += 1;
                }
                rec.updated_at_ms = now_ms;
                let json = serde_json::to_string(&rec).map_err(err)?;
                db.execute(
                    "UPDATE decisions SET json = ?3, updated_at_ms = ?4 WHERE decision_id = ?1 AND version = ?2",
                    params![rec.decision_id, rec.version, json, now_ms],
                )
                .map_err(err)?;
            }
        }
        Ok(stale_count)
    }

    pub fn list_decisions(
        &self,
        project_id: &str,
        viewer: &str,
        is_owner: bool,
        active_only: bool,
        include_history: bool,
    ) -> Result<Vec<DecisionRecord>, String> {
        let db = self.db.lock().map_err(err)?;
        let mut stmt = db
            .prepare(
                "SELECT json FROM decisions WHERE project_id = ?1 ORDER BY decision_id ASC, version DESC",
            )
            .map_err(err)?;
        let rows = stmt
            .query_map(params![project_id], |r| r.get::<_, String>(0))
            .map_err(err)?;
        let mut seen = std::collections::BTreeSet::new();
        let mut out = Vec::new();
        for row in rows {
            let rec: DecisionRecord = serde_json::from_str(&row.map_err(err)?).map_err(err)?;
            if !audience_allows(&rec.audience, viewer, is_owner) {
                continue;
            }
            if !include_history && !seen.insert(rec.decision_id.clone()) {
                continue;
            }
            if active_only && !rec.is_active_guidance() {
                continue;
            }
            out.push(rec);
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn decision(id: &str, paths: Vec<&str>, status: DecisionStatus) -> DecisionRecord {
        DecisionRecord {
            decision_id: id.into(),
            project_id: "proj-1".into(),
            version: 1,
            title: "Use rotating tokens".into(),
            rationale: "Supports revocation".into(),
            rejected_alternatives: vec!["static tokens".into()],
            audience: vec!["user-a".into(), "user-b".into()],
            required_approvers: vec!["user-a".into(), "user-b".into()],
            votes: Vec::new(),
            initiative_id: Some("init-1".into()),
            paths: paths.into_iter().map(Into::into).collect(),
            symbols: Vec::new(),
            anchor_revision: Some("rev-1".into()),
            anchor_state: AnchorState::Valid,
            evidence: vec!["review-1".into()],
            status,
            superseded_by: None,
            author: "user-a".into(),
            created_at_ms: 100,
            updated_at_ms: 100,
        }
    }

    #[test]
    fn survives_restart_detects_conflicts_invalidates_stale_anchors_and_filters_audience() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("decisions.sqlite");
        let repo = dir.path().join("repo");
        std::fs::create_dir_all(repo.join("src")).unwrap();
        std::fs::write(repo.join("src/auth.rs"), "pub fn login() {}").unwrap();

        let store = DecisionStore::open(&db_path).unwrap();
        store
            .record_decision(decision("dec-1", vec!["src/auth.rs"], DecisionStatus::Proposed))
            .unwrap();
        store
            .vote(
                "dec-1",
                1,
                DecisionVote {
                    actor_id: "user-a".into(),
                    decision_version: 1,
                    approve: true,
                    rationale: None,
                    voted_at_ms: 200,
                },
            )
            .unwrap();
        let (_, conflict) = store
            .vote(
                "dec-1",
                1,
                DecisionVote {
                    actor_id: "user-b".into(),
                    decision_version: 1,
                    approve: false,
                    rationale: Some("prefer JWT".into()),
                    voted_at_ms: 210,
                },
            )
            .unwrap();
        assert!(conflict.is_some());

        // Supersede with v2 and verify late vote on v1 fails
        let v2 = store
            .record_decision(decision("dec-1", vec!["src/auth.rs"], DecisionStatus::Accepted))
            .unwrap();
        assert_eq!(v2.version, 2);
        assert!(store
            .vote(
                "dec-1",
                1,
                DecisionVote {
                    actor_id: "user-b".into(),
                    decision_version: 1,
                    approve: true,
                    rationale: None,
                    voted_at_ms: 220,
                },
            )
            .is_err());

        // Drop and reopen to prove durability
        drop(store);
        let reopened = DecisionStore::open(&db_path).unwrap();
        assert_eq!(reopened.list_decisions("proj-1", "user-b", false, true, false).unwrap().len(), 1);
        assert_eq!(reopened.list_decisions("proj-1", "outsider", false, false, false).unwrap().len(), 0);
        assert_eq!(reopened.list_decisions("proj-1", "user-b", false, false, true).unwrap().len(), 2);

        // Delete anchor file -> excluded from active guidance, kept in history
        std::fs::remove_file(repo.join("src/auth.rs")).unwrap();
        assert_eq!(reopened.revalidate_anchors("proj-1", &repo, 300).unwrap(), 1);
        assert!(reopened.list_decisions("proj-1", "user-b", false, true, false).unwrap().is_empty());
        assert_eq!(reopened.list_decisions("proj-1", "user-b", false, false, true).unwrap().len(), 2);
    }
}
