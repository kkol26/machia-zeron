//! Opt-in project membership and its account-scoped desktop cache.

use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, AtomicUsize, Ordering},
    },
    time::Duration,
};

use futures::future::BoxFuture;
use reqwest::{Method, StatusCode};
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use zeron_sync::{
    CheckpointFetcher, SyncError, UrlProvider,
    board::BoardReplica,
    chat_client::ChatTransport,
    project_tasks::{checkpoint_url, rows_url, ws_url},
};

use crate::{auth::Auth, shared_board::SharedBoard};

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq, PartialOrd, Ord)]
#[serde(rename_all = "camelCase")]
struct Room {
    org_id: String,
    project_id: String,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
enum Role {
    Owner,
    Member,
    CommunityContributor,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, Eq, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Permissions {
    board_read: bool,
    board_write: bool,
    paths_read: bool,
    source_read: bool,
    invite_manage: bool,
    decision_write: bool,
    execution_request: bool,
    integration_request: bool,
    spend: bool,
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Member {
    user_id: String,
    org_id: Option<String>,
    role: Role,
    permissions: Permissions,
}

#[derive(Deserialize, Serialize)]
struct Preset {
    role: Role,
    permissions: Permissions,
}

#[derive(Deserialize, Serialize)]
struct Access {
    project: Room,
    revision: u64,
    member: Member,
    roles: Vec<Preset>,
}

#[derive(Deserialize)]
#[serde(
    tag = "action",
    rename_all = "camelCase",
    rename_all_fields = "camelCase"
)]
enum Action {
    Refresh,
    Initialize {
        room: Room,
    },
    Bind {
        room: Room,
    },
    Accept {
        room: Room,
        token: String,
    },
    Invite {
        role: Role,
        expires_in_seconds: u32,
    },
    SetRole {
        role: Role,
        permissions: Permissions,
    },
    Revoke {
        user_id: String,
    },
    Unlink,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Request {
    checkout_id: String,
    #[serde(flatten)]
    action: Action,
}

type Failure = String;
type Key = (String, Room);

#[derive(Clone)]
pub(crate) struct ProjectSharing(Arc<Inner>);

struct Inner {
    root: PathBuf,
    http: reqwest::Client,
    generation: Arc<AtomicU64>,
    suspensions: AtomicUsize,
    live: Mutex<BTreeMap<Key, LiveBoard>>,
    commands: tokio::sync::Mutex<()>,
}

pub(crate) struct SharingSuspension<'a>(&'a AtomicUsize);

impl Drop for SharingSuspension<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

struct LiveBoard {
    permissions: Permissions,
    bindings: BTreeMap<String, crate::room_runtime::Binding>,
    board: SharedBoard,
    watch: tokio::task::AbortHandle,
}

impl Drop for LiveBoard {
    fn drop(&mut self) {
        self.watch.abort();
    }
}

fn message(error: impl std::fmt::Display) -> String {
    error.to_string()
}

fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
}

impl Room {
    fn validate(&self) -> Result<(), Failure> {
        if valid_id(&self.org_id) && valid_id(&self.project_id) {
            Ok(())
        } else {
            Err("Enter valid organization and project IDs.".into())
        }
    }
}

impl Inner {
    fn bindings(&self) -> Result<Connection, Failure> {
        std::fs::create_dir_all(&self.root).map_err(message)?;
        let db = Connection::open(self.root.join("checkout-bindings.sqlite")).map_err(message)?;
        db.execute_batch(
            "CREATE TABLE IF NOT EXISTS checkout_binding (
              account TEXT NOT NULL, checkout TEXT NOT NULL, org TEXT NOT NULL, project TEXT NOT NULL,
              PRIMARY KEY (account, checkout));",
        ).map_err(message)?;
        Ok(db)
    }

    fn resolve(&self, account: &str, checkout: &str) -> Result<Option<Room>, Failure> {
        self.bindings()?
            .query_row(
                "SELECT org, project FROM checkout_binding WHERE account = ?1 AND checkout = ?2",
                params![account, checkout],
                |r| {
                    Ok(Room {
                        org_id: r.get(0)?,
                        project_id: r.get(1)?,
                    })
                },
            )
            .optional()
            .map_err(message)
    }

    fn bind(&self, account: &str, checkout: &str, room: &Room) -> Result<(), Failure> {
        self.bindings()?.execute(
            "INSERT INTO checkout_binding VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT (account, checkout) DO UPDATE SET org = excluded.org, project = excluded.project",
            params![account, checkout, room.org_id, room.project_id],
        ).map_err(message)?;
        Ok(())
    }

    fn board_path(&self, room: &Room) -> PathBuf {
        self.root
            .join("boards")
            .join(format!("{}.sqlite", room.org_id))
    }

    fn invalidate(&self, key: &Key) -> Result<(), Failure> {
        let mut live = self.live.lock().map_err(message)?;
        if let Some(mut active) = live.remove(key) {
            active.board.invalidate().map_err(message)?;
        } else if self.board_path(&key.1).exists() {
            BoardReplica::open(&self.board_path(&key.1), &key.0, &key.1.project_id)?
                .invalidate()?;
        }
        Ok(())
    }
}

impl ProjectSharing {
    pub(crate) fn new(root: &Path) -> Self {
        Self(Arc::new(Inner {
            root: root.join("project-sharing"),
            http: reqwest::Client::builder()
                .redirect(reqwest::redirect::Policy::none())
                .timeout(Duration::from_secs(8))
                .build()
                .expect("project sharing HTTP client"),
            generation: Arc::default(),
            suspensions: AtomicUsize::new(0),
            live: Mutex::default(),
            commands: tokio::sync::Mutex::new(()),
        }))
    }

    pub(crate) fn enabled(auth: &Auth) -> bool {
        std::env::var("ZERON_PROJECT_SHARING").as_deref() == Ok("1")
            && reqwest::Url::parse(auth.edge_url()).is_ok_and(|url| {
                url.scheme() == "http"
                    && matches!(url.host_str(), Some("127.0.0.1" | "localhost" | "[::1]"))
            })
    }

    pub(crate) fn disconnect(&self) {
        self.0.generation.fetch_add(1, Ordering::SeqCst);
        if let Ok(mut live) = self.0.live.lock() {
            live.clear();
        }
    }

    pub(crate) fn suspend(&self) -> SharingSuspension<'_> {
        self.0.suspensions.fetch_add(1, Ordering::SeqCst);
        self.disconnect();
        SharingSuspension(&self.0.suspensions)
    }

    pub(crate) async fn signed_out(&self, account: &str) -> Result<(), Failure> {
        let _commands = self.0.commands.lock().await;
        let boards = self.0.root.join("boards");
        if !boards.exists() {
            return Ok(());
        }
        for entry in std::fs::read_dir(boards).map_err(message)? {
            let path = entry.map_err(message)?.path();
            if path.extension().is_some_and(|ext| ext == "sqlite") {
                BoardReplica::clear_account(&path, account)?;
            }
        }
        Ok(())
    }

    pub(crate) fn restore(&self, auth: Auth, device: String, workspace: crate::WorkspaceHost, coord: crate::project_coordination::ProjectCoordination) {
        if !Self::enabled(&auth) { return; }
        let weak = Arc::downgrade(&self.0);
        let mut changes = auth.watch_state();
        tokio::spawn(async move {
            let mut previous = None;
            loop {
                let Some(inner) = weak.upgrade() else {break};
                let sharing = ProjectSharing(inner);
                let current = auth.user_id();
                if current != previous {
                    if previous.is_some() {sharing.disconnect();}
                    previous = current.clone();
                    if let Some(account) = current && let Ok(spaces) = workspace.read_spaces() {
                        for space in spaces.into_iter().filter(|s| s.device_id == device) {
                            let checkout = space.checkout_id.as_ref().unwrap_or(&space.id);
                            if !matches!(sharing.0.resolve(&account,checkout),Ok(Some(_))) {continue;}
                            let id = space.repository_id.unwrap_or(space.id.clone());
                            let args = json!({"action":"refresh","checkoutId":checkout});
                            if let Err(error) = sharing.dispatch(&auth,&device,args,Some((coord.clone(),id,space.path.into()))).await {
                                tracing::warn!(%error,"could not restore project sharing");
                            }
                        }
                    }
                }
                drop(sharing);
                if changes.changed().await.is_err() {break;}
            }
        });
    }

    pub(crate) async fn dispatch(
        &self,
        auth: &Auth,
        device: &str,
        value: Value,
        runtime: Option<(crate::project_coordination::ProjectCoordination, String, PathBuf)>,
    ) -> Result<Value, Failure> {
        if !Self::enabled(auth) {
            return Ok(json!({"status":"disabled"}));
        }
        let request: Request = serde_json::from_value(value).map_err(message)?;
        if request.checkout_id.is_empty() || request.checkout_id.len() > 256 {
            return Err("A local project is required.".into());
        }
        let _commands = self.0.commands.lock().await;
        if self.0.suspensions.load(Ordering::SeqCst) != 0 {
            return Ok(json!({"status":"signedOut"}));
        }
        let Some(account) = auth.user_id() else {
            return Ok(json!({"status":"signedOut"}));
        };
        let binding = self.0.resolve(&account, &request.checkout_id)?;
        if let Some((coord,id,_)) = &runtime && binding.is_some() {
            coord.set_bound(id,true)?;
        }
        let room = match &request.action {
            Action::Initialize { room } | Action::Bind { room } | Action::Accept { room, .. } => {
                room.clone()
            }
            _ => match binding {
                Some(ref room) => room.clone(),
                None => return Ok(json!({"status":"local"})),
            },
        };
        room.validate()?;
        let edge = ProjectEdge {
            auth: auth.clone(),
            http: self.0.http.clone(),
            room: room.clone(),
            account: account.clone(),
            device: device.into(),
            generation: self.0.generation.clone(),
            epoch: self.0.generation.load(Ordering::SeqCst),
        };
        let key = (account.clone(), room.clone());
        if matches!(request.action, Action::Unlink) {
            self.0
                .bindings()?
                .execute(
                    "DELETE FROM checkout_binding WHERE account = ?1 AND checkout = ?2",
                    params![account, request.checkout_id],
                )
                .map_err(message)?;
            let used: bool = self.0.bindings()?.query_row(
                "SELECT EXISTS(SELECT 1 FROM checkout_binding WHERE account = ?1 AND org = ?2 AND project = ?3)",
                params![account, room.org_id, room.project_id], |r| r.get(0),
            ).map_err(message)?;
            if let Some(live) = self.0.live.lock().map_err(message)?.get_mut(&key) {
                live.bindings.remove(&request.checkout_id);
            }
            if !used {
                self.0.invalidate(&key)?;
            }
            if let Some((coord,id,_)) = &runtime {coord.set_bound(id,false)?;}
            return Ok(json!({"status":"local"}));
        }
        if binding.as_ref().is_some_and(|old| old != &room) {
            return Err("Disconnect this checkout before linking another shared project.".into());
        }
        let mut invite = None;
        let operation = match request.action {
            Action::Refresh | Action::Bind { .. } => edge.call(Method::GET, "access", None).await,
            Action::Initialize { .. } => edge.call(Method::POST, "initialize", None).await,
            Action::Accept { token, .. } => {
                edge.call(
                    Method::POST,
                    "invite-accept",
                    Some(json!({ "token": token })),
                )
                .await
            }
            Action::SetRole { role, permissions } => {
                if role == Role::Owner {
                    return Err("The Owner role is fixed.".into());
                }
                edge.call(
                    Method::PUT,
                    "roles",
                    Some(json!({ "role": role, "permissions": permissions })),
                )
                .await
            }
            Action::Invite {
                role,
                expires_in_seconds,
            } => {
                if role == Role::Owner {
                    return Err("Choose an editable role for the invitation.".into());
                }
                match edge
                    .call(
                        Method::POST,
                        "invites",
                        Some(json!({"role":role, "expiresInSeconds":expires_in_seconds})),
                    )
                    .await
                {
                    Ok(result) => {
                        invite = Some(result);
                        edge.call(Method::GET, "access", None).await
                    }
                    Err(error) => Err(error),
                }
            }
            Action::Revoke { user_id } => match edge
                .call(
                    Method::POST,
                    "member-revoke",
                    Some(json!({"userId":user_id})),
                )
                .await
            {
                Ok(_) => edge.call(Method::GET, "access", None).await,
                Err(error) => Err(error),
            },
            Action::Unlink => unreachable!(),
        };
        let access = match operation {
            Ok(value) => edge.decode(value)?,
            Err(EdgeError::Denied) if binding.is_some() => {
                // A settings mutation may be refused because of its narrower permission.
                match edge.access().await {
                    Err(EdgeError::Denied) => {
                        self.0.invalidate(&key)?;
                        return Ok(json!({"status":"revoked", "room":room}));
                    }
                    Err(EdgeError::Offline) => return Ok(json!({"status":"stale", "room":room})),
                    _ => return Err(EdgeError::Denied.message()),
                }
            }
            Err(EdgeError::Offline) => return Ok(json!({"status":"stale", "room":binding})),
            Err(error) => return Err(error.message()),
        };
        if !edge.active() {
            return Ok(json!({"status":"signedOut"}));
        }
        if binding.is_none() {
            self.0.bind(&account, &request.checkout_id, &room)?;
        }
        if let Some((coord,id,_)) = &runtime {coord.set_bound(id,true)?;}
        let members = if access.member.role == Role::Owner {
            edge.call(Method::GET, "members", None)
                .await
                .ok()
                .and_then(|v| v.get("members").cloned())
        } else {
            None
        };
        if access.member.permissions.board_read {
            self.attach(&key, &edge, access.member.permissions).await?;
            if let Some((coord,id,root)) = runtime {
                let mut boards = self.0.live.lock().map_err(message)?;
                let board = boards.get_mut(&key).ok_or("Project disconnected")?;
                if !board.bindings.contains_key(&request.checkout_id) {
                    let mut client = crate::coordination_client::CoordinationClient::new(auth.edge_url(),&room.org_id,&room.project_id);
                    client.account = Some(account.clone());
                    client.paths_read = access.member.permissions.paths_read;
                    let session = crate::room_runtime::RoomSession {
                        client, account:account.clone(), auth:auth.clone(),
                        org:room.org_id.clone(), device:device.into(), owner:access.member.role == Role::Owner,
                        writable:access.member.permissions.board_write,
                        cancel:tokio_util::sync::CancellationToken::new(),
                    };
                    board.bindings.insert(request.checkout_id.clone(),crate::room_runtime::Binding::start(coord,id,root,session)?);
                }
            }
        } else {
            self.0.invalidate(&key)?;
        }
        if !edge.active() {
            return Ok(json!({"status":"signedOut"}));
        }
        let cards = self
            .0
            .live
            .lock()
            .map_err(message)?
            .get(&key)
            .map(|entry| entry.board.cards())
            .transpose()
            .map_err(message)?;
        Ok(
            json!({"status":"connected","room":room,"access":access,"members":members,"invite":invite,"cards":cards}),
        )
    }

    async fn attach(&self, key: &Key, edge: &ProjectEdge, permissions: Permissions) -> Result<(), Failure> {
        {
            let live = self.0.live.lock().map_err(message)?;
            if !edge.active() || live.get(key).is_some_and(|b| b.permissions == permissions) {
                return Ok(());
            }
        }
        if self.0.live.lock().map_err(message)?.contains_key(key) {
            self.0.invalidate(key)?;
        }
        let path = self.0.board_path(&key.1);
        std::fs::create_dir_all(path.parent().expect("board parent")).map_err(message)?;
        let mut board = SharedBoard::open(&path, &key.0, &key.1.project_id).map_err(message)?;
        let transport = Arc::new(edge.clone());
        board
            .attach(
                &edge.device,
                transport.clone(),
                transport.clone(),
                transport,
            )
            .await
            .map_err(message)?;
        let mut live = self.0.live.lock().map_err(message)?;
        if !edge.active() {
            board.invalidate().map_err(message)?;
            return Ok(());
        }
        let mut events = board.events().expect("board attached");
        let mut auth = edge.auth.watch_state();
        let inner = Arc::downgrade(&self.0);
        let edge = edge.clone();
        let watching = key.clone();
        let task = tokio::spawn(async move {
            let mut checks = tokio::time::interval(Duration::from_secs(10));
            loop {
                tokio::select! {
                    _ = checks.tick() => {}
                    _ = auth.changed() => {}
                    msg = events.recv() => match msg {
                        Ok(zeron_sync::ChatEvent::Disconnected) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
                        Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                        _ => continue,
                    }
                }
                let access = edge.access().await;
                if !edge.active()
                    || matches!(access, Err(EdgeError::Denied))
                    || access.is_ok_and(|value| value.member.permissions != permissions)
                {
                    if let Some(inner) = inner.upgrade() {
                        if let Err(error) = inner.invalidate(&watching) {
                            tracing::warn!(%error, "failed to invalidate shared project cache");
                        }
                    }
                    break;
                }
            }
        });
        live.insert(
            key.clone(),
            LiveBoard {
                permissions,
                bindings: BTreeMap::new(),
                board,
                watch: task.abort_handle(),
            },
        );
        Ok(())
    }
}

#[derive(Clone)]
struct ProjectEdge {
    auth: Auth,
    http: reqwest::Client,
    room: Room,
    account: String,
    device: String,
    generation: Arc<AtomicU64>,
    epoch: u64,
}

#[derive(Debug)]
enum EdgeError {
    Denied,
    Offline,
    InviteUnavailable,
    Invalid,
}

impl EdgeError {
    fn message(&self) -> String {
        match self {
            Self::Denied => "Project access was denied.",
            Self::Offline => "Project access could not be refreshed.",
            Self::InviteUnavailable => "This invitation has expired or was already used.",
            Self::Invalid => "The project service rejected the request.",
        }
        .into()
    }

    fn sync(self) -> SyncError {
        match self {
            Self::Denied => SyncError::Auth(self.message()),
            _ => SyncError::TemporarilyUnavailable(self.message()),
        }
    }
}

impl ProjectEdge {
    fn active(&self) -> bool {
        self.generation.load(Ordering::SeqCst) == self.epoch
            && self.auth.user_id().as_deref() == Some(&self.account)
    }

    async fn token(&self) -> Result<String, EdgeError> {
        if !self.active() {
            return Err(EdgeError::Denied);
        }
        self.auth
            .access_token()
            .await
            .map_err(|_| {
                if self.active() {
                    EdgeError::Offline
                } else {
                    EdgeError::Denied
                }
            })
            .and_then(|token| {
                if self.active() {
                    Ok(token)
                } else {
                    Err(EdgeError::Denied)
                }
            })
    }

    async fn send(&self, request: reqwest::RequestBuilder) -> Result<reqwest::Response, EdgeError> {
        let response = request
            .bearer_auth(self.token().await?)
            .send()
            .await
            .map_err(|_| EdgeError::Offline)?;
        if !self.active() {
            return Err(EdgeError::Denied);
        }
        match response.status() {
            status if status.is_success() => Ok(response),
            StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN => Err(EdgeError::Denied),
            StatusCode::GONE => Err(EdgeError::InviteUnavailable),
            status if status.is_server_error() => Err(EdgeError::Offline),
            _ => Err(EdgeError::Invalid),
        }
    }

    fn route(&self, route: &str) -> String {
        format!(
            "{}/project-tasks/{}/{}/{}",
            self.auth.edge_url().trim_end_matches('/'),
            self.room.org_id,
            self.room.project_id,
            route
        )
    }

    async fn call(
        &self,
        method: Method,
        route: &str,
        json: Option<Value>,
    ) -> Result<Value, EdgeError> {
        let request = self.http.request(method, self.route(route));
        let request = if let Some(json) = json {
            request.json(&json)
        } else {
            request
        };
        self.send(request)
            .await?
            .json()
            .await
            .map_err(|_| EdgeError::Invalid)
    }

    fn decode(&self, value: Value) -> Result<Access, Failure> {
        let access: Access =
            serde_json::from_value(value).map_err(|_| EdgeError::Invalid.message())?;
        if access.project != self.room || access.member.user_id != self.account {
            return Err(EdgeError::Invalid.message());
        }
        Ok(access)
    }

    async fn access(&self) -> Result<Access, EdgeError> {
        self.decode(self.call(Method::GET, "access", None).await?)
            .map_err(|_| EdgeError::Invalid)
    }
}

impl UrlProvider for ProjectEdge {
    fn url(&self) -> BoxFuture<'static, Result<String, SyncError>> {
        let edge = self.clone();
        Box::pin(async move {
            let token = edge.token().await.map_err(EdgeError::sync)?;
            let mut url = reqwest::Url::parse(&ws_url(
                edge.auth.edge_url(),
                &edge.room.org_id,
                &edge.room.project_id,
                "",
                "",
            ))
            .map_err(|_| SyncError::Protocol("invalid project room URL".into()))?;
            url.query_pairs_mut()
                .clear()
                .append_pair("device", &edge.device)
                .append_pair("token", &token);
            Ok(url.into())
        })
    }
}

impl ChatTransport for ProjectEdge {
    fn fetch_rows(&self, after: u64) -> BoxFuture<'static, Result<Vec<u8>, SyncError>> {
        let edge = self.clone();
        Box::pin(async move {
            let url = rows_url(
                edge.auth.edge_url(),
                &edge.room.org_id,
                &edge.room.project_id,
            );
            let request = edge.http.get(url).query(&[
                ("after", after.to_string()),
                ("device", edge.device.clone()),
            ]);
            edge.send(request)
                .await
                .map_err(EdgeError::sync)?
                .bytes()
                .await
                .map(|bytes| bytes.to_vec())
                .map_err(|_| EdgeError::Offline.sync())
        })
    }

    fn push(&self, id: String, bytes: Vec<u8>) -> BoxFuture<'static, Result<String, SyncError>> {
        let edge = self.clone();
        Box::pin(async move {
            let url = rows_url(
                edge.auth.edge_url(),
                &edge.room.org_id,
                &edge.room.project_id,
            );
            let request = edge
                .http
                .post(url)
                .query(&[("batchId", id), ("device", edge.device.clone())])
                .body(bytes);
            edge.send(request)
                .await
                .map_err(EdgeError::sync)?
                .text()
                .await
                .map_err(|_| EdgeError::Offline.sync())
        })
    }
}

impl CheckpointFetcher for ProjectEdge {
    fn fetch(&self) -> BoxFuture<'static, Result<Vec<u8>, SyncError>> {
        let edge = self.clone();
        Box::pin(async move {
            let url = checkpoint_url(
                edge.auth.edge_url(),
                &edge.room.org_id,
                &edge.room.project_id,
            );
            edge.send(edge.http.get(url))
                .await
                .map_err(EdgeError::sync)?
                .bytes()
                .await
                .map(|bytes| bytes.to_vec())
                .map_err(|_| EdgeError::Offline.sync())
        })
    }
}

#[cfg(test)]
#[path = "project_sharing_tests.rs"]
mod tests;
