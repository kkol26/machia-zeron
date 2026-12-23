use std::sync::{
    Arc,
    atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst},
};
use std::time::Duration;

use base64::{Engine as _, engine::general_purpose::STANDARD};
use futures::future::BoxFuture;
use loro::{
    ContainerID, ContainerType, JsonMapOp, JsonOpContent, LoroDoc, LoroValue, VersionVector,
};
use zeron_sync::board::{BoardCard, BoardReplica};
use zeron_sync::chat_client::ChatTransport;
use zeron_sync::project_tasks::{checkpoint_url, rows_url, ws_url};
use zeron_sync::{CheckpointFetcher, ProjectTasksClient, StaticUrl, SyncError};

#[derive(Clone)]
struct Edge {
    http: reqwest::Client,
    base: String,
    user: &'static str,
    device: &'static str,
    discard_ack: Arc<AtomicBool>,
    accepted: Arc<AtomicUsize>,
    duplicates: Arc<AtomicUsize>,
    checkpoints: Arc<AtomicUsize>,
}

impl Edge {
    fn new(base: &str, user: &'static str, device: &'static str) -> Self {
        Self {
            http: reqwest::Client::new(),
            base: base.into(),
            user,
            device,
            discard_ack: Default::default(),
            accepted: Default::default(),
            duplicates: Default::default(),
            checkpoints: Default::default(),
        }
    }

    async fn connect(&self, replica: Arc<BoardReplica>, ws: bool) -> ProjectTasksClient {
        let url = if ws {
            ws_url(&self.base, "org-1", "proj-1", self.device, self.user)
        } else {
            // Force the existing HTTP fallback so the fixture can lose an ACK.
            "ws://127.0.0.1:0".into()
        };
        tokio::time::timeout(
            Duration::from_secs(20),
            ProjectTasksClient::connect_via_transport(
                Arc::new(StaticUrl(url)),
                replica.clone(),
                Arc::new(self.clone()),
                self.device,
                replica.cursor().unwrap(),
                Arc::new(self.clone()),
            ),
        )
        .await
        .unwrap()
        .unwrap()
    }

    async fn compact(&self, board: &BoardReplica, seq: u64) {
        let (cursor, frontier, snapshot) = board.checkpoint().unwrap();
        assert_eq!(cursor, seq);
        let response = self
            .http
            .post(checkpoint_url(&self.base, "org-1", "proj-1"))
            .bearer_auth(self.user)
            .query(&[("seqCovered", seq)])
            .header("x-chat2-frontier", STANDARD.encode(frontier))
            .body(snapshot)
            .send()
            .await
            .unwrap()
            .error_for_status()
            .unwrap()
            .text()
            .await
            .unwrap();
        let response: serde_json::Value = serde_json::from_str(&response).unwrap();
        assert_eq!(response["seqFloor"], seq);
        assert!(response["pruned"].as_u64().unwrap() > 0);
    }

    async fn audit_checkpoint(&self, published: &[BoardCard]) {
        let snapshot = self.fetch().await.unwrap();
        let doc = LoroDoc::new();
        doc.import(&snapshot).unwrap();
        let history = doc
            .export_json_updates(&VersionVector::default(), &doc.oplog_vv())
            .unwrap();
        let root = ContainerID::new_root("board_v1", ContainerType::Map);
        let mut actual = history
            .changes
            .into_iter()
            .flat_map(|change| change.ops)
            .map(|op| {
                assert_eq!(op.container, root);
                let JsonOpContent::Map(JsonMapOp::Insert {
                    key,
                    value: LoroValue::String(json),
                }) = op.content
                else {
                    panic!("unexpected operation in actual room checkpoint");
                };
                (key, json.to_string())
            })
            .collect::<Vec<_>>();
        let mut expected = published
            .iter()
            .map(|card| (card.id.clone(), serde_json::to_string(card).unwrap()))
            .collect::<Vec<_>>();
        actual.sort();
        expected.sort();
        assert_eq!(actual, expected);
    }
}

fn http_error(error: reqwest::Error) -> SyncError {
    SyncError::TemporarilyUnavailable(error.without_url().to_string())
}

impl ChatTransport for Edge {
    fn fetch_rows(&self, after: u64) -> BoxFuture<'static, Result<Vec<u8>, SyncError>> {
        let edge = self.clone();
        Box::pin(async move {
            Ok(edge
                .http
                .get(rows_url(&edge.base, "org-1", "proj-1"))
                .bearer_auth(edge.user)
                .query(&[("after", after.to_string()), ("device", edge.device.into())])
                .send()
                .await
                .map_err(http_error)?
                .error_for_status()
                .map_err(http_error)?
                .bytes()
                .await
                .map_err(http_error)?
                .to_vec())
        })
    }

    fn push(&self, batch: String, bytes: Vec<u8>) -> BoxFuture<'static, Result<String, SyncError>> {
        let edge = self.clone();
        Box::pin(async move {
            let ack = edge
                .http
                .post(rows_url(&edge.base, "org-1", "proj-1"))
                .bearer_auth(edge.user)
                .query(&[("batchId", batch), ("device", edge.device.into())])
                .body(bytes)
                .send()
                .await
                .map_err(http_error)?
                .error_for_status()
                .map_err(http_error)?
                .text()
                .await
                .map_err(http_error)?;
            let decoded: serde_json::Value = serde_json::from_str(&ack)
                .map_err(|error| SyncError::Protocol(error.to_string()))?;
            edge.accepted.fetch_add(1, SeqCst);
            if decoded["dup"] == true {
                edge.duplicates.fetch_add(1, SeqCst);
            }
            if edge.discard_ack.load(SeqCst) {
                return Err(SyncError::Closed);
            }
            Ok(ack)
        })
    }
}

impl CheckpointFetcher for Edge {
    fn fetch(&self) -> BoxFuture<'static, Result<Vec<u8>, SyncError>> {
        let edge = self.clone();
        Box::pin(async move {
            let body = edge
                .http
                .get(checkpoint_url(&edge.base, "org-1", "proj-1"))
                .bearer_auth(edge.user)
                .send()
                .await
                .map_err(http_error)?
                .error_for_status()
                .map_err(http_error)?
                .bytes()
                .await
                .map_err(http_error)?;
            edge.checkpoints.fetch_add(1, SeqCst);
            Ok(body.to_vec())
        })
    }
}

async fn until(mut condition: impl FnMut() -> bool) {
    tokio::time::timeout(Duration::from_secs(25), async {
        while !condition() {
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
    })
    .await
    .expect("room did not reach expected state");
}

fn card(id: &str, title: &str, version: u32) -> BoardCard {
    BoardCard {
        id: id.into(),
        title: title.into(),
        status: "queued".into(),
        version,
    }
}

#[tokio::test]
#[ignore = "requires a fresh local M1 ProjectRoom fixture"]
async fn restart_replay_against_project_room() {
    let base = std::env::var("MACHIA_M1_ROOM_URL").expect("set MACHIA_M1_ROOM_URL");
    let url = reqwest::Url::parse(&base).unwrap();
    assert_eq!(url.scheme(), "http");
    assert!(matches!(url.host_str(), Some("127.0.0.1" | "localhost")));

    let a_edge = Edge::new(&base, "user-a@org-1", "dev-a");
    let b_edge = Edge::new(&base, "user-b@org-1", "dev-b");
    let profile_a = tempfile::tempdir().unwrap();
    let profile_b = tempfile::tempdir().unwrap();
    std::fs::create_dir(profile_a.path().join("checkout-a")).unwrap();
    std::fs::create_dir(profile_b.path().join("checkout-b")).unwrap();
    let path_a = profile_a.path().join("replica.sqlite");
    let path_b = profile_b.path().join("replica.sqlite");
    let a = Arc::new(BoardReplica::open(&path_a, a_edge.user, "proj-1").unwrap());
    let open_b = || Arc::new(BoardReplica::open(&path_b, b_edge.user, "proj-1").unwrap());
    let b = open_b();
    let a_client = a_edge.connect(a.clone(), true).await;
    let b_client = b_edge.connect(b.clone(), true).await;
    until(|| a_client.stats().connected && b_client.stats().connected).await;

    let original = card("task-a", "Update login", 1);
    let revised = card("task-a", "Update login page", 2);
    let independent = card("task-b", "Update welcome", 1);
    let (id, bytes) = a.queue_card(original.clone()).unwrap();
    a_client.push_update(id, bytes);
    until(|| b.cards().unwrap() == [original.clone()] && a.pending().unwrap().is_empty()).await;

    b_client.shutdown().await;
    let pending = b.queue_card(independent.clone()).unwrap();
    drop(b);
    let (id, bytes) = a.queue_card(revised.clone()).unwrap();
    a_client.push_update(id, bytes);
    until(|| a.cursor().unwrap() == 2 && a.pending().unwrap().is_empty()).await;
    a_edge.compact(&a, 2).await;

    let b = open_b();
    assert_eq!(b.pending().unwrap(), [pending.clone()]);
    assert_eq!(b.cursor().unwrap(), 1);
    b_edge.discard_ack.store(true, SeqCst);
    let b_client = b_edge.connect(b.clone(), false).await;
    let expected = [revised, independent];
    until(|| {
        b_edge.accepted.load(SeqCst) > 0
            && b_edge.checkpoints.load(SeqCst) > 0
            && a.cards().unwrap() == expected
            && b.cards().unwrap() == expected
    })
    .await;
    assert_eq!(b.pending().unwrap(), [pending.clone()]);
    b_client.shutdown().await;
    drop(b);
    until(|| a.cursor().unwrap() == 3).await;
    a_edge.compact(&a, 3).await;
    a_edge
        .audit_checkpoint(&[original, expected[0].clone(), expected[1].clone()])
        .await;

    let b = open_b();
    assert_eq!(b.pending().unwrap(), [pending]);
    let seen_duplicates = b_edge.duplicates.load(SeqCst);
    b_edge.discard_ack.store(false, SeqCst);
    let b_client = b_edge.connect(b.clone(), false).await;
    until(|| b.pending().unwrap().is_empty() && b.cursor().unwrap() == 3).await;
    assert!(b_edge.duplicates.load(SeqCst) > seen_duplicates);
    assert_eq!(a.cards().unwrap(), expected);
    assert_eq!(b.cards().unwrap(), expected);
    assert!(a.pending().unwrap().is_empty());
    println!(
        "Both profiles converged at row 3 with two cards, stable outbox replay, compacted dedupe, and empty outboxes."
    );
    b_client.shutdown().await;
    a_client.shutdown().await;
}
