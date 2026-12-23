//! M5 — Execution authority gate and fence validation.
//!

use std::collections::BTreeMap;

use zeron_proto::multiplayer::{
    ExecutionGrant, FundingKind, GrantFunding, GrantStatus,
};

#[derive(Clone, Debug, Default, serde::Serialize, serde::Deserialize)]
pub struct SharedExecutionGate {
    grants: BTreeMap<String, ExecutionGrant>,
    fences: BTreeMap<String, u64>,
}

fn grant_key(task_id: &str, track_id: &str) -> String {
    format!("{task_id}\u{1f}{track_id}")
}

impl SharedExecutionGate {
    pub(crate) fn install(&mut self, grant: ExecutionGrant) -> Result<(), String> {
        let key = grant_key(&grant.task_id, &grant.track_id);
        if self.fences.get(&key).is_some_and(|old| *old > grant.fence) {
            return Err("stale room fence".into());
        }
        self.fences.insert(key.clone(), grant.fence);
        self.grants.insert(key, grant);
        Ok(())
    }

    pub(crate) fn forget(&mut self, grant: &ExecutionGrant) {
        let key = grant_key(&grant.task_id, &grant.track_id);
        if self.grants.get(&key).is_some_and(|g| g.grant_id == grant.grant_id && g.fence == grant.fence) {
            self.grants.remove(&key);
        }
    }

    /// Claim an exclusive grant for `(task_id, track_id)`.
    #[allow(clippy::too_many_arguments)]
    pub fn claim(
        &mut self,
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
        now_ms: i64,
    ) -> Result<ExecutionGrant, String> {
        if funding.kind == FundingKind::Personal && funding.account_owner != actor_id {
            return Err("cannot_charge_other_account: personal runs must use the participant's own account".into());
        }
        if let Some(ceiling) = funding.budget_ceiling_units
            && funding.spent_units >= ceiling
        {
            return Err("budget_exhausted".into());
        }

        let key = grant_key(task_id, track_id);
        self.expire_stale(now_ms);
        if let Some(existing) = self.grants.get_mut(&key)
            && existing.status == GrantStatus::Active
        {
            if !takeover {
                return Err(format!(
                    "already_claimed: task {task_id}/{track_id} is held by {} (fence {})",
                    existing.actor_id, existing.fence
                ));
            }
            existing.status = GrantStatus::Revoked;
        }

        let next_fence = self.fences.get(&key).copied().unwrap_or(0) + 1;
        self.fences.insert(key.clone(), next_fence);
        let grant = ExecutionGrant {
            grant_id: format!("grant-{task_id}-{track_id}-{next_fence}"),
            project_id: project_id.to_owned(),
            task_id: task_id.to_owned(),
            track_id: track_id.to_owned(),
            task_version,
            actor_id: actor_id.to_owned(),
            device_id: device_id.to_owned(),
            funding,
            fence: next_fence,
            membership_revision,
            status: GrantStatus::Active,
            issued_at_ms: now_ms,
            expires_at_ms: now_ms + lease_ms.max(1_000),
        };
        self.grants.insert(key, grant.clone());
        Ok(grant)
    }

    pub fn expire_stale(&mut self, now_ms: i64) {
        for grant in self.grants.values_mut() {
            if grant.status == GrantStatus::Active && grant.expires_at_ms <= now_ms {
                grant.status = GrantStatus::Expired;
            }
        }
    }

    /// Revalidate a fence before dispatch, after model calls, or at settlement.
    pub fn validate_fence(
        &mut self,
        task_id: &str,
        track_id: &str,
        fence: u64,
        actor_id: &str,
        now_ms: i64,
    ) -> Result<&ExecutionGrant, String> {
        self.expire_stale(now_ms);
        let key = grant_key(task_id, track_id);
        let grant = self
            .grants
            .get(&key)
            .ok_or_else(|| "grant_not_found".to_owned())?;
        if grant.status != GrantStatus::Active {
            return Err(format!("grant_inactive: status is {:?}", grant.status));
        }
        if grant.fence != fence {
            return Err("stale_fence: superseded by newer grant".into());
        }
        if grant.actor_id != actor_id {
            return Err("actor_mismatch".into());
        }
        Ok(grant)
    }

    pub fn has_unattended_grant(&mut self, task_id: &str, track_id: &str, now_ms: i64) -> bool {
        self.expire_stale(now_ms);
        let key = grant_key(task_id, track_id);
        let Some(grant) = self.grants.get(&key) else {
            return false;
        };
        grant.status == GrantStatus::Active
            && matches!(grant.funding.kind, FundingKind::Sponsored | FundingKind::Delegated)
            && grant
                .funding
                .budget_ceiling_units
                .is_none_or(|ceiling| grant.funding.spent_units < ceiling)
    }

    pub fn revoke_actor(&mut self, actor_id: &str) -> usize {
        let mut count = 0;
        for grant in self.grants.values_mut() {
            if grant.status == GrantStatus::Active && grant.actor_id == actor_id {
                grant.status = GrantStatus::Revoked;
                count += 1;
            }
        }
        count
    }

    pub fn settle(
        &mut self,
        task_id: &str,
        track_id: &str,
        fence: u64,
        actor_id: &str,
        now_ms: i64,
    ) -> Result<ExecutionGrant, String> {
        self.validate_fence(task_id, track_id, fence, actor_id, now_ms)?;
        let key = grant_key(task_id, track_id);
        let grant = self.grants.get_mut(&key).unwrap();
        grant.status = GrantStatus::Settled;
        Ok(grant.clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn personal(owner: &str) -> GrantFunding {
        GrantFunding {
            kind: FundingKind::Personal,
            account_owner: owner.into(),
            provider: "codex".into(),
            budget_ceiling_units: None,
            spent_units: 0,
        }
    }

    #[test]
    fn enforces_claim_race_expiry_takeover_and_funding_owner() {
        let mut gate = SharedExecutionGate::default();
        // Personal run cannot silently bill someone else
        assert!(gate
            .claim("p1", "t1", "main", 1, "b", "dev-b", personal("a"), 1, 10_000, false, 1000)
            .unwrap_err()
            .contains("cannot_charge_other_account"));

        let g1 = gate
            .claim("p1", "t1", "main", 1, "a", "dev-a", personal("a"), 1, 10_000, false, 1000)
            .unwrap();
        assert!(gate
            .claim("p1", "t1", "main", 1, "b", "dev-b", personal("b"), 1, 10_000, false, 1100)
            .is_err());

        // Expired lease rejects late settlement
        assert!(gate.settle("t1", "main", g1.fence, "a", 20_000).is_err());

        // Takeover issues a higher fence and rejects stale owner
        let g2 = gate
            .claim("p1", "t1", "main", 1, "b", "dev-b", personal("b"), 2, 10_000, true, 20_000)
            .unwrap();
        assert!(g2.fence > g1.fence);
        assert!(gate.validate_fence("t1", "main", g1.fence, "a", 21_000).is_err());
        assert!(gate.settle("t1", "main", g2.fence, "b", 21_000).is_ok());
    }
}
