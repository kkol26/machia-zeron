//! Lifetime of an authenticated checkout binding and its fenced task runs.
use crate::{
    Auth,
    coordination_client::CoordinationClient,
    coordination_runtime::{on_checkout_files_changed, shared_dispatch_guard, spawn_sync_loop},
    project_coordination::ProjectCoordination,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{collections::BTreeSet, path::PathBuf, time::Duration};
use tokio_util::sync::CancellationToken;
use zeron_proto::multiplayer::{
    ExecutionGrant, FundingKind, GrantStatus, ScopeAttribution, ScopeMode,
};

#[derive(Clone)]
pub(crate) struct RoomSession {
    pub client: CoordinationClient,
    pub auth: Auth,
    pub account: String,
    pub org: String,
    pub device: String,
    pub owner: bool,
    pub writable: bool,
    pub cancel: CancellationToken,
}

impl RoomSession {
    pub fn active(&self) -> bool {
        !self.cancel.is_cancelled() && self.auth.user_id().as_deref() == Some(&self.account)
    }

    pub fn namespace(&self) -> String {
        format!(
            "{:x}",
            Sha256::digest(format!(
                "{}\0{}\0{}\0{}\0{}",
                self.auth.edge_url(),
                self.account,
                self.org,
                self.client.project_id(),
                self.client.paths_read
            ))
        )
    }
}

pub(crate) struct Binding {
    coord: ProjectCoordination,
    id: String,
    cancel: CancellationToken,
    sync: tokio::task::JoinHandle<()>,
    edits: Option<tokio::task::JoinHandle<()>>,
}

impl Drop for Binding {
    fn drop(&mut self) {
        self.cancel.cancel();
        self.sync.abort();
        if let Some(task) = &self.edits {
            task.abort();
        }
        self.coord.disconnect_room(&self.id);
    }
}

impl Binding {
    pub fn start(
        coord: ProjectCoordination,
        id: String,
        root: PathBuf,
        room: RoomSession,
    ) -> Result<Self, String> {
        coord.connect_room(&id, room.clone())?;
        let cancel = room.cancel.clone();
        let sync = spawn_sync_loop(
            coord.clone(),
            id.clone(),
            room.client.clone(),
            room.auth.clone(),
            Duration::from_secs(10),
            cancel.clone(),
        );
        let edits = room
            .client
            .paths_read
            .then(|| tokio::spawn(watch_edits(coord.clone(), id.clone(), root, room)));
        Ok(Self {
            coord,
            id,
            cancel,
            sync,
            edits,
        })
    }
}

async fn watch_edits(coord: ProjectCoordination, id: String, root: PathBuf, room: RoomSession) {
    let Ok(root) = root.canonicalize() else {
        return;
    };
    let (tx, mut rx) = tokio::sync::mpsc::channel(1024);
    let base = root.clone();
    let _watch = crate::fs_watch::FsWatchHub::global().watch(
        &root,
        notify::RecursiveMode::Recursive,
        move |event| {
            if !matches!(
                event.kind,
                notify::EventKind::Create(_)
                    | notify::EventKind::Modify(_)
                    | notify::EventKind::Remove(_)
            ) {
                return;
            }
            for path in &event.paths {
                if let Ok(rel) = path.strip_prefix(&base)
                    && let Some(rel) = rel.to_str()
                {
                    let rel = rel.replace('\\', "/");
                    if !crate::scope_awareness::is_excluded_path(&rel)
                        && !rel.split('/').any(|p| p.starts_with('.'))
                    {
                        if tx.try_send(rel).is_err() {
                            tracing::warn!("checkout edit queue full");
                        }
                    }
                }
            }
        },
    );
    let session = uuid::Uuid::new_v4().to_string();
    let mut generation = 0;
    while let Some(first) = rx.recv().await {
        tokio::time::sleep(Duration::from_millis(180)).await;
        let mut paths = BTreeSet::from([first]);
        while paths.len() < 256
            && let Ok(path) = rx.try_recv()
        {
            paths.insert(path);
        }
        if !room.active() {
            break;
        }
        let Ok(revision) = crate::task_git::tip(&root, None).await else {
            continue;
        };
        let target = crate::task_git::run(&root, None, &["symbolic-ref", "--short", "HEAD"])
            .await
            .unwrap_or_else(|_| "HEAD".into());
        // Only publish paths already tracked by Git. Never infer a chat from a disk event.
        let mut args = vec!["ls-files", "-z", "--"];
        args.extend(paths.iter().map(String::as_str));
        let Ok(tracked) = crate::task_git::run(&root, None, &args).await else {
            continue;
        };
        let tracked: BTreeSet<_> = tracked.split('\0').collect();
        let (shared, local): (Vec<_>, Vec<_>) = paths
            .into_iter()
            .partition(|p| room.writable && tracked.contains(p.as_str()));
        generation = (generation + 1).max(chrono::Utc::now().timestamp_millis() as u64);
        for (batch, publish) in [(shared, true), (local, false)] {
            if batch.is_empty() || !room.active() {
                continue;
            }
            if let Err(error) = on_checkout_files_changed(
                &coord,
                &id,
                room.client.project_id(),
                &target,
                &revision,
                &root,
                &session,
                &room.account,
                &session,
                None,
                ScopeMode::Shared,
                ScopeAttribution::External,
                &batch,
                generation,
                publish.then_some((&room.client, &room.auth)),
            )
            .await
            {
                tracing::warn!(%error,"checkout coordination failed");
            }
        }
    }
}

pub(crate) struct Lease {
    room: RoomSession,
    coord: ProjectCoordination,
    id: String,
    grant: ExecutionGrant,
}

impl Lease {
    pub async fn acquire(
        coord: &ProjectCoordination,
        id: &str,
        task: &str,
        version: u64,
        provider: &str,
    ) -> Result<Option<Self>, String> {
        let Some(room) = coord.room(id)? else {
            if coord.requires_room(id)? {
                return Err("shared project is disconnected".into());
            }
            shared_dispatch_guard(coord, id, task, "main", None, "")?;
            return Ok(None);
        };
        if !room.active() || !coord.rollout_flags(id)?.shared_dispatch {
            return Err("shared dispatch disabled".into());
        }
        let version = u32::try_from(version)
            .map_err(|_| "task version overflow")?
            .max(1);
        let payload = json!({"taskId":task,"trackId":"main","deviceId":room.device,"taskVersion":version,
            "funding":{"kind":"personal","accountOwner":room.account,"provider":provider}});
        let response = room.client.claim_grant(&room.auth, &payload).await?;
        let grant: ExecutionGrant =
            serde_json::from_value(response["grant"].clone()).map_err(|e| e.to_string())?;
        if grant.task_id != task
            || grant.track_id != "main"
            || grant.task_version != version
            || grant.actor_id != room.account
            || grant.device_id != room.device
            || grant.project_id != room.client.project_id()
            || grant.fence == 0
            || grant.funding.kind != FundingKind::Personal
            || grant.funding.account_owner != room.account
        {
            return Err("room returned a mismatched grant".into());
        }
        let lease = Self {
            room,
            coord: coord.clone(),
            id: id.into(),
            grant,
        };
        if let Err(e) = lease.validate(lease.grant.clone()) {
            lease.release().await;
            return Err(e);
        }
        Ok(Some(lease))
    }

    fn validate(&self, grant: ExecutionGrant) -> Result<(), String> {
        if grant.status != GrantStatus::Active
            || grant.expires_at_ms <= chrono::Utc::now().timestamp_millis()
            || !self.room.active()
        {
            return Err("expired or detached room grant".into());
        }
        self.coord.install_grant(&self.id, grant)?;
        shared_dispatch_guard(
            &self.coord,
            &self.id,
            &self.grant.task_id,
            "main",
            Some(self.grant.fence),
            &self.room.account,
        )?
        .ok_or("shared dispatch disabled")?;
        Ok(())
    }

    fn token(&self) -> Value {
        json!({"grantId":self.grant.grant_id,"fence":self.grant.fence,"deviceId":self.room.device})
    }

    fn check_reply(&self, response: Value) -> Result<ExecutionGrant, String> {
        let grant: ExecutionGrant =
            serde_json::from_value(response["grant"].clone()).map_err(|e| e.to_string())?;
        let mut expected = self.grant.clone();
        expected.expires_at_ms = grant.expires_at_ms;
        expected.status = grant.status;
        if grant != expected || !self.room.active() {
            return Err("execution authority changed".into());
        }
        Ok(grant)
    }

    pub async fn maintain(&self) -> Result<(), String> {
        let mut expiry = self.grant.expires_at_ms;
        loop {
            let remaining = expiry - chrono::Utc::now().timestamp_millis();
            if remaining <= 0 {
                return Err("room grant expired".into());
            }
            tokio::select! {
                _ = self.room.cancel.cancelled() => return Err("room detached".into()),
                _ = tokio::time::sleep(Duration::from_millis((remaining/3).max(1) as u64)) => {}
            }
            let renew = async {
                let reply = self
                    .room
                    .client
                    .renew_grant(&self.room.auth, &self.token())
                    .await?;
                let grant = self.check_reply(reply)?;
                expiry = grant.expires_at_ms;
                self.validate(grant)
            };
            tokio::select! {
                _ = self.room.cancel.cancelled() => return Err("room detached".into()),
                result = tokio::time::timeout(Duration::from_millis((remaining*2/3) as u64),renew) =>
                    result.map_err(|_| "grant renewal timed out")??,
            }
        }
    }

    pub async fn settle(&self) -> Result<(), String> {
        if !self.room.active() {
            return Err("room detached".into());
        }
        self.coord.validate_grant_fence(
            &self.id,
            &self.grant.task_id,
            "main",
            self.grant.fence,
            &self.room.account,
        )?;
        let reply = self
            .room
            .client
            .settle_grant(&self.room.auth, &self.token())
            .await?;
        if self.check_reply(reply)?.status != GrantStatus::Settled {
            return Err("unconfirmed settlement".into());
        }
        Ok(())
    }

    pub async fn release(&self) {
        if self.room.active() {
            let _ = self
                .room
                .client
                .request(
                    &self.room.auth,
                    reqwest::Method::POST,
                    "grants/release",
                    Some(&self.token()),
                )
                .await;
        }
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        self.coord.forget_grant(&self.id, &self.grant);
    }
}
