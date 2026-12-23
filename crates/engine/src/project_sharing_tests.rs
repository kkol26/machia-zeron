use super::*;

use crate::auth::AuthConfig;
use base64::{Engine as _, engine::general_purpose::STANDARD};
use futures::{SinkExt, StreamExt};
use loro::{
    ContainerID, ContainerType, JsonMapOp, JsonOpContent, LoroDoc, LoroValue, VersionVector,
};
use zeron_sync::board::BoardCard;

fn auth(base: &str, path: &Path, user: &str) -> Auth {
    let mut config = AuthConfig::new(base, path.to_path_buf());
    config.dev_user_id = user.into();
    Auth::new(config)
}

fn room() -> Room {
    Room {
        org_id: "org-1".into(),
        project_id: std::env::var("MACHIA_M2_PROJECT").unwrap_or_else(|_| "proj-1".into()),
    }
}

fn valid_access(room: &Room) -> Value {
    json!({
        "project": room,
        "revision": 7,
        "member": {
            "userId": "user-b",
            "orgId": "org-2",
            "role": "communityContributor",
            "permissions": {
                "boardRead": true, "boardWrite": false,
                "pathsRead": false, "sourceRead": false,
                "inviteManage": false, "decisionWrite": false,
                "executionRequest": false, "integrationRequest": false, "spend": false
            }
        },
        "roles": []
    })
}

#[test]
fn typed_access_checks_home_namespace_and_authenticated_identity() {
    let profile = tempfile::tempdir().unwrap();
    let service = ProjectSharing::new(profile.path());
    let room = room();
    let edge = ProjectEdge {
        auth: auth("http://127.0.0.1:1", profile.path(), "user-b@org-2"),
        http: service.0.http.clone(),
        room: room.clone(),
        account: "user-b".into(),
        device: "dev-b".into(),
        generation: Arc::default(),
        epoch: 0,
    };
    let valid = valid_access(&room);
    let access = edge.decode(valid.clone()).unwrap();
    assert_eq!(access.member.org_id.as_deref(), Some("org-2"));
    assert!(access.member.permissions.board_read);
    assert!(!access.member.permissions.source_read);
    let mut wrong_user = valid.clone();
    wrong_user["member"]["userId"] = json!("user-c");
    assert!(edge.decode(wrong_user).is_err());
    let mut wrong_namespace = valid;
    wrong_namespace["project"]["orgId"] = json!("org-2");
    assert!(edge.decode(wrong_namespace).is_err());
}

#[test]
fn stable_checkout_binding_survives_restart_and_is_account_scoped() {
    let profile = tempfile::tempdir().unwrap();
    let service = ProjectSharing::new(profile.path());
    let room = room();
    assert_eq!(service.0.resolve("user-a", "checkout-1").unwrap(), None);
    service.0.bind("user-a", "checkout-1", &room).unwrap();
    service.0.bind("user-b", "checkout-2", &room).unwrap();
    drop(service);
    let reopened = ProjectSharing::new(profile.path());
    assert_eq!(
        reopened.0.resolve("user-a", "checkout-1").unwrap(),
        Some(room.clone())
    );
    assert_eq!(
        reopened.0.resolve("user-b", "checkout-2").unwrap(),
        Some(room)
    );
    assert_eq!(reopened.0.resolve("user-b", "checkout-1").unwrap(), None);
}

async fn action(
    service: &ProjectSharing,
    auth: &Auth,
    device: &str,
    checkout: &str,
    mut params: Value,
) -> Value {
    params["checkoutId"] = json!(checkout);
    service.dispatch(auth, device, params, None).await.unwrap()
}

async fn wait_for(mut ready: impl FnMut() -> bool) {
    tokio::time::timeout(Duration::from_secs(18), async {
        while !ready() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("project sharing did not reach its expected state");
}

fn audit_board(bytes: &[u8], expected: &BoardCard) {
    let doc = LoroDoc::new();
    doc.import(bytes).unwrap();
    let updates = doc
        .export_json_updates(&VersionVector::default(), &doc.oplog_vv())
        .unwrap();
    let root = ContainerID::new_root("board_v1", ContainerType::Map);
    let mut ops = updates.changes.into_iter().flat_map(|change| change.ops);
    let op = ops.next().expect("published board edit");
    assert_eq!(op.container, root);
    let JsonOpContent::Map(JsonMapOp::Insert {
        key,
        value: LoroValue::String(json),
    }) = op.content
    else {
        panic!("published payload was not a board card");
    };
    assert_eq!(key, expected.id);
    assert_eq!(json.to_string(), serde_json::to_string(expected).unwrap());
    assert!(ops.next().is_none());
}

#[tokio::test]
#[ignore = "requires the disposable M2 ProjectRoom fixture"]
async fn project_sharing_live() {
    let base = std::env::var("MACHIA_M2_ROOM_URL").expect("set MACHIA_M2_ROOM_URL");
    let profile_a = tempfile::tempdir().unwrap();
    let profile_b = tempfile::tempdir().unwrap();
    let checkout_a = profile_a.path().join("private-checkout-a");
    let checkout_b = profile_b.path().join("private-checkout-b");
    std::fs::create_dir(&checkout_a).unwrap();
    std::fs::create_dir(&checkout_b).unwrap();
    std::fs::write(checkout_a.join("private.txt"), "M2_PRIVATE_PROMPT_CANARY").unwrap();
    std::fs::write(checkout_b.join("secret.txt"), "M2_SECRET_CANARY").unwrap();
    let a_auth = auth(&base, profile_a.path(), "user-a@org-1");
    let b_auth = auth(&base, profile_b.path(), "user-b@org-2");
    assert!(
        ProjectSharing::enabled(&a_auth),
        "enable the loopback fixture with ZERON_PROJECT_SHARING=1"
    );
    let a = ProjectSharing::new(profile_a.path());
    let b = ProjectSharing::new(profile_b.path());
    let room = room();
    let route = |path: &str| {
        format!(
            "{}/project-tasks/{}/{}/{}",
            base.trim_end_matches('/'),
            room.org_id,
            room.project_id,
            path
        )
    };

    let started = action(
        &a,
        &a_auth,
        "dev-a",
        "checkout-a",
        json!({"action":"initialize","room":room}),
    )
    .await;
    assert_eq!(started["access"]["member"]["role"], "owner");
    let choices = started["access"]["roles"].as_array().unwrap();
    let mut permissions =
        choices.iter().find(|r| r["role"] == "member").unwrap()["permissions"].clone();
    permissions["decisionWrite"] = json!(true);
    let edited = action(
        &a,
        &a_auth,
        "dev-a",
        "checkout-a",
        json!({"action":"setRole","role":"member","permissions":permissions}),
    )
    .await;
    assert!(edited["access"]["revision"].as_u64() > started["access"]["revision"].as_u64());
    let issued = action(
        &a,
        &a_auth,
        "dev-a",
        "checkout-a",
        json!({"action":"invite","role":"member","expiresInSeconds":60}),
    )
    .await;
    let token = issued["invite"]["token"].as_str().expect("invite token");
    let joined = action(
        &b,
        &b_auth,
        "dev-b",
        "checkout-b",
        json!({"action":"accept","room":room,"token":token}),
    )
    .await;
    assert_eq!(joined["access"]["member"]["orgId"], "org-2");
    assert_eq!(
        joined["access"]["member"]["permissions"]["decisionWrite"],
        true
    );
    for (bearer, path, code) in [
        ("user-b@org-2", "invite-accept", StatusCode::GONE),
        ("user-c@org-1", "rows", StatusCode::FORBIDDEN),
    ] {
        let request = if path == "invite-accept" {
            a.0.http.post(route(path)).json(&json!({"token":token}))
        } else {
            a.0.http.get(route(path))
        };
        assert_eq!(
            request.bearer_auth(bearer).send().await.unwrap().status(),
            code
        );
    }

    let a_key = ("user-a".into(), room.clone());
    let b_key = ("user-b".into(), room.clone());
    let card = BoardCard {
        id: "task-a".into(),
        title: "Update login".into(),
        status: "queued".into(),
        version: 1,
    };
    a.0.live
        .lock()
        .unwrap()
        .get(&a_key)
        .expect("owner board")
        .board
        .edit(card.clone())
        .unwrap();
    wait_for(|| {
        b.0.live
            .lock()
            .unwrap()
            .get(&b_key)
            .and_then(|live| live.board.cards().ok())
            .is_some_and(|cards| cards == [card.clone()])
    })
    .await;

    let a_replica = BoardReplica::open(&a.0.board_path(&room), "user-a", &room.project_id).unwrap();
    wait_for(|| a_replica.pending().unwrap().is_empty()).await;
    let (seq, frontier, snapshot) = a_replica.checkpoint().unwrap();
    let raw_history =
        a.0.http
            .get(route("rows"))
            .bearer_auth("user-a@org-1")
            .send()
            .await
            .unwrap()
            .bytes()
            .await
            .unwrap();
    let mut history = raw_history.as_ref();
    let mut rows = 0;
    while !history.is_empty() {
        let size = u32::from_le_bytes(history[..4].try_into().unwrap()) as usize;
        let frame = zeron_sync::chat_frames::decode(&history[4..4 + size]).unwrap();
        if frame.kind == zeron_sync::chat_frames::frame_type::ROW {
            audit_board(&frame.payload, &card);
            rows += 1;
        }
        history = &history[4 + size..];
    }
    assert_eq!(rows, 1);
    audit_board(&snapshot, &card);
    for data in [&raw_history[..], &snapshot[..]] {
        let decoded = String::from_utf8_lossy(data);
        for canary in [
            "private-checkout-a",
            "private-checkout-b",
            "M2_PRIVATE_PROMPT_CANARY",
            "M2_SECRET_CANARY",
        ] {
            assert!(!decoded.contains(canary));
        }
    }
    let checkpoint =
        a.0.http
            .post(route(&format!("checkpoint?seqCovered={seq}")))
            .bearer_auth("user-a@org-1")
            .header("x-chat2-frontier", STANDARD.encode(frontier))
            .body(snapshot)
            .send()
            .await
            .unwrap();
    assert!(checkpoint.status().is_success());
    let downloaded =
        a.0.http
            .get(route("checkpoint"))
            .bearer_auth("user-b@org-2")
            .send()
            .await
            .unwrap()
            .error_for_status()
            .unwrap()
            .bytes()
            .await
            .unwrap();
    audit_board(&downloaded, &card);

    // The second connection exposes the actual server close code to this test.
    let (mut socket, _) = tokio_tungstenite::connect_async(ws_url(
        &base,
        &room.org_id,
        &room.project_id,
        "dev-b",
        "user-b@org-2",
    ))
    .await
    .unwrap();
    let header = br#"{"device":"dev-b","cursor":1}"#;
    let mut hello = vec![1];
    hello.extend((header.len() as u32).to_le_bytes());
    hello.extend(header);
    socket
        .send(tokio_tungstenite::tungstenite::Message::Binary(
            hello.into(),
        ))
        .await
        .unwrap();
    assert!(socket.next().await.unwrap().unwrap().is_binary());
    let b_replica = BoardReplica::open(&b.0.board_path(&room), "user-b", &room.project_id).unwrap();
    let pending = b_replica
        .queue_card(BoardCard {
            id: "task-b".into(),
            title: "Offline edit".into(),
            ..card
        })
        .unwrap();
    assert_eq!(b_replica.pending().unwrap(), [pending.clone()]);

    let revoked = action(
        &a,
        &a_auth,
        "dev-a",
        "checkout-a",
        json!({"action":"revoke","userId":"user-b"}),
    )
    .await;
    assert!(
        revoked["members"]
            .as_array()
            .unwrap()
            .iter()
            .all(|member| member["userId"] != "user-b")
    );
    let close = tokio::time::timeout(Duration::from_secs(5), socket.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert!(
        matches!(close, tokio_tungstenite::tungstenite::Message::Close(Some(frame))
        if u16::from(frame.code) == 1008 && frame.reason == "project access revoked")
    );
    let replay =
        a.0.http
            .post(route("rows"))
            .bearer_auth("user-b@org-2")
            .query(&[("device", "dev-b"), ("batchId", pending.0.as_str())])
            .body(pending.1)
            .send()
            .await
            .unwrap();
    assert_eq!(replay.status(), StatusCode::FORBIDDEN);
    wait_for(|| !b.0.live.lock().unwrap().contains_key(&b_key)).await;
    let revoked_status = action(
        &b,
        &b_auth,
        "dev-b",
        "checkout-b",
        json!({"action":"refresh"}),
    )
    .await;
    assert_eq!(revoked_status["status"], "revoked");
    let b_cache = BoardReplica::open(&b.0.board_path(&room), "user-b", &room.project_id).unwrap();
    assert!(b_cache.cards().unwrap().is_empty());
    assert!(b_cache.pending().unwrap().is_empty());
    let suspension = a.suspend();
    a.signed_out("user-a").await.unwrap();
    let a_cache = BoardReplica::open(&a.0.board_path(&room), "user-a", &room.project_id).unwrap();
    assert!(a_cache.cards().unwrap().is_empty());
    let refresh = || {
        action(
            &a,
            &a_auth,
            "dev-a",
            "checkout-a",
            json!({"action":"refresh"}),
        )
    };
    assert_eq!(refresh().await["status"], "signedOut");
    drop(suspension);
    assert_eq!(refresh().await["status"], "connected");
    println!(
        "Cross-org acceptance, single redemption, same-org refusal, decoded board payloads, live revocation, offline replay denial and both cache purges passed."
    );
}

#[tokio::test]
#[ignore = "requires the disposable M2 ProjectRoom fixture"]
async fn coordination_binding_live() {
    use crate::{project_coordination::ProjectCoordination, room_runtime::Lease};
    let base = std::env::var("MACHIA_M2_ROOM_URL").unwrap();
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().join("repo");
    std::fs::create_dir(&root).unwrap();
    let file = root.join("api.rs");
    std::fs::write(&file, "pub fn ping() {}").unwrap();
    for args in [&["init", "-b", "main"][..], &["add", "api.rs"], &["commit","-m","initial"]] {
        crate::task_git::run(&root,None,args).await.unwrap();
    }
    let coord = ProjectCoordination::new(tmp.path());
    let service = ProjectSharing::new(tmp.path());
    let user = auth(&base,tmp.path(),"user-a@org-1");
    let local = "local-repo";
    let room = Room {org_id:"org-1".into(),project_id: format!("room-{}",uuid::Uuid::new_v4())};
    let args = json!({"action":"initialize","room":room,"checkoutId":"checkout"});
    service.dispatch(&user,"dev-a",args,Some((coord.clone(),local.into(),root.clone()))).await.unwrap();
    wait_for(|| coord.summary(local,"user-a",true,None).unwrap()["lastConfirmedSyncMs"].is_number()).await;
    let session = coord.room(local).unwrap().unwrap();
    assert!(Lease::acquire(&coord,local,"task-a",1,"codex").await.is_err());
    let mut flags = coord.rollout_flags(local).unwrap();
    flags.shared_dispatch = true;
    let saved = session.client.set_rollout(&user,&json!(flags)).await.unwrap();
    coord.set_rollout_flags(local,serde_json::from_value(saved).unwrap()).unwrap();
    let lease = Lease::acquire(&coord,local,"task-a",1,"codex").await.unwrap().unwrap();
    assert!(Lease::acquire(&coord,local,"task-a",1,"codex").await.is_err());
    lease.settle().await.unwrap();
    drop(lease);
    let lease = Lease::acquire(&coord,local,"task-b",1,"codex").await.unwrap().unwrap();
    session.client.claim_grant(&user,&json!({"taskId":"task-b","trackId":"main","taskVersion":1,
        "deviceId":"dev-b","takeover":true})).await.unwrap();
    assert!(lease.settle().await.is_err());
    drop(lease);
    std::fs::write(root.join(".env"), "PRIVATE").unwrap();
    tokio::time::timeout(Duration::from_secs(15), async {
        for i in 0..30 {
            std::fs::write(&file,format!("pub fn ping(x: i32) {{ /* {i} */ }}")).unwrap();
            tokio::time::sleep(Duration::from_millis(400)).await;
            let activity = session.client.list_activity(&user).await.unwrap();
            if !activity["items"].as_array().unwrap().is_empty() {
                assert_eq!(activity["items"][0]["path"],"api.rs");
                assert!(!activity.to_string().contains(".env"));
                return;
            }
        }
        panic!("watcher did not publish the tracked edit")
    }).await.unwrap();
    assert!(!session.client.list_symbols(&user,None).await.unwrap()["items"].as_array().unwrap().is_empty());
    action(&service,&user,"dev-a","checkout",json!({"action":"unlink"})).await;
    assert!(!session.active());
    assert!(!coord.is_attached(local));
}
