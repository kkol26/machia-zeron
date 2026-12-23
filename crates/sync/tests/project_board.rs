use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures::future::BoxFuture;
use serde_json::json;
use zeron_sync::board::{BoardCard, BoardReplica};

#[test]
fn invalidation_clears_cached_board_and_blocks_old_handles() {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("replicas.sqlite");
    let a = BoardReplica::open(&path, "account-a", "proj-1").unwrap();
    let b = BoardReplica::open(&path, "account-b", "proj-1").unwrap();
    let card = BoardCard {
        id: "task-a".into(),
        title: "Update login".into(),
        status: "queued".into(),
        version: 1,
    };
    a.queue_card(card.clone()).unwrap();
    b.queue_card(card.clone()).unwrap();
    a.invalidate().unwrap();
    assert!(a.cards().is_err());
    assert!(a.queue_card(card.clone()).is_err());
    let reopened = BoardReplica::open(&path, "account-a", "proj-1").unwrap();
    assert!(reopened.cards().unwrap().is_empty());
    assert!(reopened.pending().unwrap().is_empty());
    assert_eq!(reopened.cursor().unwrap(), 0);
    assert_eq!(b.cards().unwrap(), [card]);
}
use zeron_sync::chat_client::ChatTransport;
use zeron_sync::chat_frames::{encode, frame_type};
use zeron_sync::{CheckpointFetcher, ProjectTasksClient, StaticUrl, SyncError};

#[derive(Default, Clone)]
struct Room(Arc<Mutex<Vec<(String, Vec<u8>)>>>);

impl ChatTransport for Room {
    fn fetch_rows(&self, after: u64) -> BoxFuture<'static, Result<Vec<u8>, SyncError>> {
        let room = self.clone();
        Box::pin(async move {
            let rows = room.0.lock().unwrap();
            let head = rows.len() as u64;
            let mut frames = vec![encode(
                frame_type::STATE,
                &json!({
                    "headSeq": head, "seqFloor": 0, "checkpointSeq": 0, "checkpointSize": 0,
                    "rowCount": head, "rowBytes": 0
                }),
                &[],
            )];
            for (index, (batch, bytes)) in rows.iter().enumerate().skip(after as usize) {
                frames.push(encode(
                    frame_type::ROW,
                    &json!({
                        "seq": index + 1, "device": "dev-a", "batchId": batch
                    }),
                    bytes,
                ));
            }
            frames.push(encode(
                frame_type::ROWS_DONE,
                &json!({"headSeq": head}),
                &[],
            ));
            let mut body = Vec::new();
            for frame in frames {
                body.extend_from_slice(&(frame.len() as u32).to_le_bytes());
                body.extend(frame);
            }
            Ok(body)
        })
    }

    fn push(&self, id: String, bytes: Vec<u8>) -> BoxFuture<'static, Result<String, SyncError>> {
        let room = self.clone();
        Box::pin(async move {
            let mut rows = room.0.lock().unwrap();
            if let Some(index) = rows.iter().position(|(batch, _)| batch == &id) {
                assert_eq!(rows[index].1, bytes);
                return Ok(json!({"batchId": id, "seq": index + 1, "dup": true}).to_string());
            }
            rows.push((id.clone(), bytes));
            Ok(json!({"batchId": id, "seq": rows.len(), "dup": false}).to_string())
        })
    }
}

impl CheckpointFetcher for Room {
    fn fetch(&self) -> BoxFuture<'static, Result<Vec<u8>, SyncError>> {
        Box::pin(async { panic!("this room has no checkpoint") })
    }
}

async fn connect(board: &Arc<BoardReplica>, room: &Arc<Room>, device: &str) -> ProjectTasksClient {
    ProjectTasksClient::connect_via_transport(
        Arc::new(StaticUrl("ws://127.0.0.1:0".into())),
        board.clone(),
        room.clone(),
        device,
        board.cursor().unwrap(),
        room.clone(),
    )
    .await
    .unwrap()
}

#[tokio::test]
async fn two_clients_exchange_only_board_cards() {
    let profiles = tempfile::tempdir().unwrap();
    let file = profiles.path().join("replicas.sqlite");
    let a = Arc::new(BoardReplica::open(&file, "account-a", "proj-1").unwrap());
    let b = Arc::new(BoardReplica::open(&file, "account-b", "proj-1").unwrap());
    let card = BoardCard {
        id: "task-a".into(),
        title: "Update login".into(),
        status: "queued".into(),
        version: 1,
    };
    let batch = a.queue_card(card.clone()).unwrap();
    assert_eq!(a.pending().unwrap()[0].0, batch.0);
    assert!(b.cards().unwrap().is_empty());

    let room = Arc::new(Room::default());
    let client_a = connect(&a, &room, "dev-a").await;
    tokio::time::timeout(Duration::from_secs(10), async {
        while !a.pending().unwrap().is_empty() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let client_b = connect(&b, &room, "dev-b").await;
    assert_eq!(b.cards().unwrap(), [card]);
    assert!(b.pending().unwrap().is_empty());
    assert_eq!(room.0.lock().unwrap().len(), 1);
    client_b.shutdown().await;
    client_a.shutdown().await;
}

#[test]
fn concurrent_versions_require_an_explicit_retry() {
    use zeron_sync::{ChatDocSink, chat_client::RowImportOutcome};

    let profiles = tempfile::tempdir().unwrap();
    let file = profiles.path().join("replicas.sqlite");
    let a = BoardReplica::open(&file, "account-a", "proj-1").unwrap();
    let b = BoardReplica::open(&file, "account-b", "proj-1").unwrap();
    let mut card = BoardCard {
        id: "task-a".into(),
        title: "First version".into(),
        status: "queued".into(),
        version: 1,
    };
    let (_, initial) = a.queue_card(card.clone()).unwrap();
    assert_eq!(b.apply_row(&initial, 1), RowImportOutcome::Applied);

    card.version = 2;
    card.title = "Edit from A".into();
    let (_, a_edit) = a.queue_card(card.clone()).unwrap();
    card.title = "Edit from B".into();
    let (_, b_edit) = b.queue_card(card.clone()).unwrap();
    assert_eq!(a.apply_row(&b_edit, 2), RowImportOutcome::Applied);
    assert_eq!(b.apply_row(&a_edit, 2), RowImportOutcome::Applied);
    assert!(a.cards().unwrap().is_empty());
    assert!(b.cards().unwrap().is_empty());
    let a_conflicts = a.conflicts().unwrap();
    let b_conflicts = b.conflicts().unwrap();
    assert_eq!(a_conflicts["task-a"].len(), 2);
    assert!(
        a_conflicts["task-a"]
            .iter()
            .all(|candidate| b_conflicts["task-a"].contains(candidate))
    );
    assert!(b.queue_card(card.clone()).is_err());

    card.version = 3;
    card.title = "Reconciled edit".into();
    let (_, retry) = b.queue_card(card.clone()).unwrap();
    assert_eq!(a.apply_row(&retry, 3), RowImportOutcome::Applied);
    assert!(a.conflicts().unwrap().is_empty());
    assert_eq!(a.cards().unwrap(), [card]);
}

#[test]
fn invalid_history_cannot_advance_the_cursor() {
    use loro::{ExportMode, LoroDoc};
    use zeron_sync::{ChatDocSink, chat_client::RowImportOutcome};

    let profile = tempfile::tempdir().unwrap();
    let file = profile.path().join("board.sqlite");
    let board = BoardReplica::open(&file, "account-a", "proj-1").unwrap();
    let doc = LoroDoc::new();
    let map = doc.get_map("board_v1");
    map.insert(
        "task-a",
        r#"{"id":"task-a","title":"Good","status":"queued","version":1,"private":"canary"}"#,
    )
    .unwrap();
    doc.commit();
    map.insert(
        "task-a",
        r#"{"id":"task-a","title":"Good","status":"queued","version":1}"#,
    )
    .unwrap();
    let payload = doc.export(ExportMode::Snapshot).unwrap();

    assert_eq!(
        board.apply_row(&payload, 1),
        RowImportOutcome::PendingDependencies
    );
    assert!(board.apply_checkpoint(&payload, 1).is_err());
    drop(board);
    let board = BoardReplica::open(&file, "account-a", "proj-1").unwrap();
    assert_eq!(board.cursor().unwrap(), 0);
    assert!(board.cards().unwrap().is_empty());
}
