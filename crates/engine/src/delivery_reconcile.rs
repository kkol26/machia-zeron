//! M8 — Delivery recovery, Git target reconciliation, and once-only dependent release.
//!
//! Reconciles lost acknowledgements against the actual Git target and local
//! receipt ledger, guarantees at most one verified receipt per operation key
//! and one dependent release per verified target revision, retires settled
//! scopes and symbol deltas, and refuses unattended resumption without an
//! active delegated/sponsored grant.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::process::Command;

use zeron_proto::multiplayer::{
    DeliveryReceipt, DeliveryStatus, DependentRelease, ReconcileOutcome,
};

use crate::execution_gate::SharedExecutionGate;
use crate::scope_awareness::ScopeRegistry;
use crate::symbol_index::SymbolIndex;

/// Check whether `target_ref` in `repo` contains `candidate_revision`.
pub fn git_target_contains(
    repo: &Path,
    target_ref: &str,
    candidate_revision: &str,
) -> Result<bool, String> {
    let output = Command::new("git")
        .arg("-C")
        .arg(repo)
        .args(["merge-base", "--is-ancestor", candidate_revision, target_ref])
        .output()
        .map_err(|e| format!("git merge-base failed: {e}"))?;
    match output.status.code() {
        Some(0) => Ok(true),
        Some(1) => Ok(false),
        _ => Err(String::from_utf8_lossy(&output.stderr).trim().to_owned()),
    }
}

#[derive(Default, serde::Serialize, serde::Deserialize)]
pub struct DeliveryLedger {
    receipts: BTreeMap<String, DeliveryReceipt>,
    released: BTreeSet<String>,
    // Room observations are visible to queries but cannot authorize local release.
    #[serde(default)]
    observed: BTreeMap<String, DeliveryReceipt>,
}

fn release_key(prereq: &str, dep: &str, rev: &str) -> String {
    format!("{prereq}\u{1f}{dep}\u{1f}{rev}")
}

impl DeliveryLedger {
    pub fn record_receipt(
        &mut self,
        receipt: DeliveryReceipt,
        unattended: bool,
        gate: &mut SharedExecutionGate,
        now_ms: i64,
    ) -> Result<(DeliveryReceipt, bool), String> {
        if let Some(existing) = self.receipts.get(&receipt.operation_key) {
            if existing.candidate_revision != receipt.candidate_revision {
                return Err("operation_key_conflict: different candidate revision".into());
            }
            return Ok((existing.clone(), true));
        }
        if unattended && !gate.has_unattended_grant(&receipt.task_id, &receipt.track_id, now_ms) {
            return Err("unattended_grant_required: no active delegated or sponsored grant".into());
        }
        if receipt.status == DeliveryStatus::Verified {
            gate.validate_fence(
                &receipt.task_id,
                &receipt.track_id,
                receipt.grant_fence,
                &receipt.actor_id,
                now_ms,
            )?;
        }
        self.receipts
            .insert(receipt.operation_key.clone(), receipt.clone());
        Ok((receipt, false))
    }

    /// Reconcile a delivery receipt (including lost ACKs) against actual Git
    /// target state, retire settled scopes & symbol deltas, and release
    /// eligible dependents at most once.
    #[allow(clippy::too_many_arguments)]
    pub fn reconcile(
        &mut self,
        operation_key: &str,
        repo: &Path,
        dependents: &[String],
        settled_paths: Option<&[String]>,
        disconnected_worker: bool,
        scopes: &mut ScopeRegistry,
        symbols: &SymbolIndex,
        now_ms: i64,
    ) -> Result<ReconcileOutcome, String> {
        let receipt = self
            .receipts
            .get_mut(operation_key)
            .ok_or_else(|| "receipt_not_found".to_owned())?;

        if disconnected_worker && receipt.status == DeliveryStatus::Pending {
            receipt.status = DeliveryStatus::Unconfirmed;
            receipt.updated_at_ms = now_ms;
            return Ok(ReconcileOutcome {
                operation_key: operation_key.to_owned(),
                status: DeliveryStatus::Unconfirmed,
                target_contains_revision: false,
                duplicate_ack_recovered: false,
                settled_scopes_retired: 0,
                settled_deltas_retired: 0,
                released_dependents: Vec::new(),
                reason: Some("worker disconnected before confirmation".into()),
            });
        }

        let check_rev = receipt
            .resulting_revision
            .clone()
            .unwrap_or_else(|| receipt.candidate_revision.clone());
        let contains = git_target_contains(repo, &receipt.target_ref, &check_rev)?;
        let already_verified = receipt.status == DeliveryStatus::Verified;

        if !contains {
            if receipt.status == DeliveryStatus::Verified {
                receipt.status = DeliveryStatus::Disputed;
                receipt.dispute_reason =
                    Some("verified receipt revision not present on target ref".into());
                receipt.updated_at_ms = now_ms;
            }
            return Ok(ReconcileOutcome {
                operation_key: operation_key.to_owned(),
                status: receipt.status,
                target_contains_revision: false,
                duplicate_ack_recovered: false,
                settled_scopes_retired: 0,
                settled_deltas_retired: 0,
                released_dependents: Vec::new(),
                reason: receipt.dispute_reason.clone(),
            });
        }

        receipt.status = DeliveryStatus::Verified;
        if receipt.resulting_revision.is_none() {
            receipt.resulting_revision = Some(check_rev.clone());
        }
        receipt.updated_at_ms = now_ms;

        let settled_scopes_retired =
            scopes.retire_by_target(&receipt.repository, &receipt.target_ref, settled_paths);
        let settled_deltas_retired =
            symbols.retire_by_target(&receipt.repository, &receipt.target_ref, settled_paths)?;

        let mut released_dependents = Vec::new();
        for dep in dependents {
            let key = release_key(&receipt.task_id, dep, &check_rev);
            let already_released = !self.released.insert(key);
            released_dependents.push(DependentRelease {
                prerequisite_task_id: receipt.task_id.clone(),
                dependent_task_id: dep.clone(),
                verified_revision: check_rev.clone(),
                released_at_ms: now_ms,
                already_released,
            });
        }

        Ok(ReconcileOutcome {
            operation_key: operation_key.to_owned(),
            status: DeliveryStatus::Verified,
            target_contains_revision: true,
            duplicate_ack_recovered: already_verified,
            settled_scopes_retired,
            settled_deltas_retired,
            released_dependents,
            reason: None,
        })
    }

    pub(crate) fn observe(&mut self, receipt: DeliveryReceipt) -> Result<(), String> {
        let key = &receipt.operation_key;
        for old in [self.receipts.get(key), self.observed.get(key)].into_iter().flatten() {
            if old.candidate_revision != receipt.candidate_revision || old.task_id != receipt.task_id
                || old.track_id != receipt.track_id || old.repository != receipt.repository
                || old.target_ref != receipt.target_ref {
                return Err("conflicting room receipt".into());
            }
        }
        if self.observed.get(key).is_none_or(|r| r.updated_at_ms <= receipt.updated_at_ms) {
            self.observed.insert(key.clone(), receipt);
        }
        Ok(())
    }

    pub fn list(&self) -> Vec<DeliveryReceipt> {
        let mut rows = self.observed.clone();
        for (key, local) in &self.receipts {
            if rows.get(key).is_none_or(|remote| remote.updated_at_ms <= local.updated_at_ms) {
                rows.insert(key.clone(), local.clone());
            }
        }
        rows.into_values().collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use zeron_proto::multiplayer::{FundingKind, GrantFunding};

    fn git(dir: &Path, args: &[&str]) -> String {
        let out = Command::new("git").arg("-C").arg(dir).args(args).output().unwrap();
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8_lossy(&out.stdout).trim().to_owned()
    }

    #[test]
    fn reconciles_lost_ack_verifies_git_target_and_releases_dependent_once() {
        let dir = tempfile::tempdir().unwrap();
        git(dir.path(), &["init", "-b", "main"]);
        git(dir.path(), &["config", "user.email", "t@m.local"]);
        git(dir.path(), &["config", "user.name", "T"]);
        std::fs::write(dir.path().join("f.rs"), "pub fn a() {}").unwrap();
        git(dir.path(), &["add", "f.rs"]);
        git(dir.path(), &["commit", "-m", "base"]);
        let base = git(dir.path(), &["rev-parse", "HEAD"]);
        std::fs::write(dir.path().join("f.rs"), "pub fn a(x: i32) {}").unwrap();
        git(dir.path(), &["add", "f.rs"]);
        git(dir.path(), &["commit", "-m", "cand"]);
        let cand = git(dir.path(), &["rev-parse", "HEAD"]);

        let mut gate = SharedExecutionGate::default();
        let grant = gate
            .claim(
                "p1",
                "task-a",
                "main",
                1,
                "user-a",
                "dev-a",
                GrantFunding {
                    kind: FundingKind::Personal,
                    account_owner: "user-a".into(),
                    provider: "codex".into(),
                    budget_ceiling_units: None,
                    spent_units: 0,
                },
                1,
                60_000,
                false,
                100,
            )
            .unwrap();

        let mut ledger = DeliveryLedger::default();
        let receipt = DeliveryReceipt {
            operation_key: "op-1".into(),
            project_id: "p1".into(),
            repository: "repo-1".into(),
            target_ref: "main".into(),
            task_id: "task-a".into(),
            track_id: "main".into(),
            grant_fence: grant.fence,
            previous_revision: base,
            candidate_revision: cand.clone(),
            resulting_revision: Some(cand),
            actor_id: "user-a".into(),
            device_id: "dev-a".into(),
            status: DeliveryStatus::Verified,
            verification_evidence: vec!["ci:ok".into()],
            dispute_reason: None,
            created_at_ms: 150,
            updated_at_ms: 150,
        };

        // Unattended rejected without sponsored/delegated grant
        assert!(ledger.record_receipt(receipt.clone(), true, &mut gate, 200).is_err());

        // Accepted once, replay returns dup=true
        let (_, dup1) = ledger.record_receipt(receipt.clone(), false, &mut gate, 200).unwrap();
        let (_, dup2) = ledger.record_receipt(receipt, false, &mut gate, 210).unwrap();
        assert!(!dup1);
        assert!(dup2);

        let mut scopes = ScopeRegistry::new(true);
        let symbols = SymbolIndex::open(&dir.path().join("sym.sqlite")).unwrap();

        let out1 = ledger
            .reconcile("op-1", dir.path(), &["task-b".into()], None, false, &mut scopes, &symbols, 300)
            .unwrap();
        assert_eq!(out1.status, DeliveryStatus::Verified);
        assert!(out1.target_contains_revision);
        assert!(!out1.released_dependents[0].already_released);

        // Second reconciliation recovers ACK and does NOT re-release task-b
        let out2 = ledger
            .reconcile("op-1", dir.path(), &["task-b".into()], None, false, &mut scopes, &symbols, 310)
            .unwrap();
        assert!(out2.duplicate_ack_recovered);
        assert!(out2.released_dependents[0].already_released);
    }
}
