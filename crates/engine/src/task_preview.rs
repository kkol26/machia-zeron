//! Local preview lifetime is tied to owned child handles, never a saved PID.
use crate::{
    EngineError, instance_lock::InstanceLock, new_id, project_tasks::ProjectTasksHost, task_git,
};
use std::{
    collections::HashMap,
    net::TcpListener,
    path::{Path, PathBuf},
    process::Stdio,
    sync::{LazyLock, Mutex},
    time::Duration,
};
use tokio::{process::Command, sync::oneshot};

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    pub project_id: String,
    task_id: String,
    revision: String,
    action: Action,
    run_id: Option<String>,
    feedback: Option<String>,
    expected_version: Option<u64>,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
enum Action {
    List,
    Start,
    Correct,
    Status,
    Stop,
}

#[derive(Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    run_id: String,
    revision: String,
    message: String,
    active: bool,
}

type Key = (String, String, String);
struct Preview {
    status: Status,
    stop: Option<oneshot::Sender<()>>,
}
static RUNS: LazyLock<Mutex<HashMap<Key, Preview>>> = LazyLock::new(Default::default);

fn report(key: &Key, id: &str, message: String, active: bool) {
    if let Some(p) = RUNS.lock().unwrap().get_mut(key)
        && p.status.run_id == id
    {
        p.status.message = message;
        p.status.active = active;
    }
}

pub fn control(
    host: &ProjectTasksHost,
    root: PathBuf,
    req: Request,
) -> Result<serde_json::Value, EngineError> {
    let project = req.project_id.clone();
    let task = req.task_id.clone();
    let mut response = if matches!(req.action, Action::List) {
        serde_json::json!({})
    } else {
        serde_json::json!(control_one(host, root, req)?)
    };
    let runs = RUNS.lock().unwrap();
    let mut history: Vec<_> = runs
        .iter()
        .filter(|((p, t, _), _)| p == &project && t == &task)
        .map(|(_, run)| &run.status)
        .collect();
    history.sort_by_key(|r| &r.revision);
    response["runs"] = serde_json::json!(history);
    Ok(response)
}

fn control_one(
    host: &ProjectTasksHost,
    root: PathBuf,
    req: Request,
) -> Result<Status, EngineError> {
    let key = (req.project_id, req.task_id, req.revision);
    let task = host
        .snapshot(&key.0)?
        .tasks
        .into_iter()
        .find(|t| t.id == key.1)
        .ok_or_else(|| EngineError::Other("Missing task.".into()))?;
    let mut runs = RUNS.lock().unwrap();
    if !matches!(req.action, Action::Start) {
        let p = runs
            .get_mut(&key)
            .ok_or_else(|| EngineError::Other("No local preview for this revision.".into()))?;
        if matches!(req.action, Action::Correct) {
            let feedback = req
                .feedback
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty() && s.len() <= 4096)
                .ok_or_else(|| {
                    EngineError::Other("Enter the view, reproduction steps and correction.".into())
                })?;
            if req.run_id.as_ref() != Some(&p.status.run_id) {
                return Err(EngineError::Other(
                    "Preview changed. Refresh the run before submitting feedback.".into(),
                ));
            }
            let run_id = p.status.run_id.clone();
            let result = p.status.clone();
            drop(runs);
            host.mutate_doc(&key.0, |doc| {
                use zeron_proto::{PendingEffect, StopIntent, StopState, TaskStatus};
                let mut latest = doc
                    .get_task(&key.1)
                    .ok_or_else(|| EngineError::Other("Missing task.".into()))?;
                if latest.status != TaskStatus::NeedsHumanReview
                    || latest.stop_intent.is_some()
                    || latest.selected_candidate_revision.as_ref() != Some(&key.2)
                    || req.expected_version != Some(latest.version)
                    || latest.attempts.iter().any(|a| {
                        a.candidate_revision.as_ref() == Some(&key.2)
                            && a.delivery_started_at.is_some()
                    })
                {
                    return Err(EngineError::Other(
                        "Review changed. Refresh before requesting another pass.".into(),
                    ));
                }
                latest.goal.push_str(&format!(
                    "\n\nCorrection from preview {run_id} of {}\n{feedback}",
                    key.2
                ));
                latest.stop_intent = Some(StopIntent {
                    state: StopState::Paused,
                    actor: host.user_id().into(),
                    requested_at: crate::now_ms(),
                    attempt_generation: latest.attempt_generation,
                });
                latest.manager_note =
                    Some("Correction saved. Resume to work from the reviewed candidate.".into());
                latest.integration_status = None;
                latest
                    .pending_effects
                    .retain(|e| !matches!(e, PendingEffect::IntegrationPending { .. }));
                for attempt in &mut latest.attempts {
                    attempt.superseded = true;
                }
                latest.version += 1;
                latest.updated_at = crate::now_ms();
                doc.upsert_task(&latest)?;
                Ok(())
            })?;
            return Ok(result);
        }
        if matches!(req.action, Action::Stop) && p.status.active {
            if req.run_id.as_ref() != Some(&p.status.run_id) {
                return Err(EngineError::Other(
                    "Refresh before stopping this preview.".into(),
                ));
            }
            if let Some(tx) = p.stop.take() {
                let _ = tx.send(());
            }
            p.status.message = "Stopping preview".into();
        }
        return Ok(p.status.clone());
    }
    if let Some(p) = runs.get(&key)
        && p.status.active
    {
        return Ok(p.status.clone());
    }
    let attempt = task
        .attempts
        .iter()
        .find(|a| {
            !a.superseded
                && a.candidate_revision.as_ref() == Some(&key.2)
                && a.status == zeron_proto::AttemptStatus::Passed
                && Some(&a.id) == task.selected_attempt_id.as_ref()
                && task.host_device_id == host.device_id()
                && task.selected_candidate_revision.as_ref() == Some(&key.2)
        })
        .ok_or_else(|| {
            EngineError::Other("Select the current candidate before launching.".into())
        })?;
    let id = new_id();
    let status = Status {
        run_id: id.clone(),
        revision: key.2.clone(),
        message: "Preparing isolated checkout".into(),
        active: true,
    };
    let (tx, rx) = oneshot::channel();
    runs.insert(
        key.clone(),
        Preview {
            status: status.clone(),
            stop: Some(tx),
        },
    );
    let retained = format!("refs/machia/candidates/{}", attempt.id);
    tokio::spawn(async move {
        let outcome = tokio::select! {
            _=rx=> "Preview stopped".to_string(),
            result=launch(&key,&id,&root,&retained)=>result.err().map(|e|e.to_string()).unwrap_or_else(||"Preview closed".into()),
        };
        report(&key, &id, outcome, false);
    });
    Ok(status)
}

fn isolated(bin: &Path, home: &Path, data: &Path, port: u16, callback: u16) -> Command {
    let mut cmd = Command::new(bin);
    for (k, _) in std::env::vars_os() {
        let name = k.to_string_lossy().to_ascii_uppercase();
        if name.starts_with("ZERON_") || name.ends_with("_TOKEN") || name.ends_with("_API_KEY") {
            cmd.env_remove(k);
        }
    }
    cmd.env("HOME", home)
        .env("USERPROFILE", home)
        .env("APPDATA", home.join("roaming"))
        .env("LOCALAPPDATA", home.join("local"))
        .env("XDG_CONFIG_HOME", home.join("config"))
        .env("XDG_DATA_HOME", home.join("data"))
        .env("CODEX_HOME", home.join(".codex"))
        .env("CLAUDE_CONFIG_DIR", home.join(".claude"))
        .env("ZERON_ZGX_ENGINE_SPAWN", "0")
        .env("ZERON_ZGX_ENGINE_DATA", data)
        .env("ZERON_DATA_DIR", data)
        .env("ZERON_ZGX_ENGINE_PORT", port.to_string())
        .env("ZERON_IPC_PORT", port.to_string())
        .env("ZERON_ZGX_CALLBACK_PORT", callback.to_string())
        .env("ZERON_CALLBACK_PORT", callback.to_string())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    cmd
}

async fn launch(key: &Key, id: &str, root: &Path, retained: &str) -> Result<(), EngineError> {
    if task_git::run(root, None, &["rev-parse", "--verify", retained]).await? != key.2 {
        return Err(EngineError::Other(
            "Retained candidate no longer matches.".into(),
        ));
    }
    let temp = tempfile::tempdir()?;
    let src = temp.path().join("source");
    let path = src
        .to_str()
        .ok_or_else(|| EngineError::Other("Preview path is not UTF-8.".into()))?;
    task_git::run(
        root,
        None,
        &[
            "clone",
            "--quiet",
            "--shared",
            "--no-checkout",
            "--",
            ".",
            path,
        ],
    )
    .await?;
    task_git::run(&src, None, &["checkout", "--detach", &key.2]).await?;
    let desktop = src.join("apps/zgx");
    if !desktop.join("Cargo.toml").is_file() {
        return Err(EngineError::Other(
            "No Machia desktop in this revision. Use verification for build-only results.".into(),
        ));
    }
    let home = temp.path().join("home");
    let data = temp.path().join("profile");
    std::fs::create_dir_all(&home)?;
    std::fs::create_dir_all(&data)?;
    let mut bins = Vec::new();
    for (cwd, bin) in [(&src, "zeron-engine"), (&desktop, "zeron-zgx")] {
        let target = temp.path().join(bin);
        report(
            key,
            id,
            format!("Building {bin} with cargo build --locked"),
            true,
        );
        let mut cmd = Command::new("cargo");
        cmd.current_dir(cwd)
            .args(["build", "--locked", "--bin", bin])
            .env("CARGO_TARGET_DIR", &target)
            .env("CARGO_PROFILE_DEV_DEBUG", "0")
            .stdin(Stdio::null())
            .kill_on_drop(true);
        if bin == "zeron-engine" {
            cmd.args(["-p", "zeron"]);
        }
        #[cfg(windows)]
        cmd.creation_flags(0x08000000);
        let out = cmd.output().await?;
        if !out.status.success() {
            return Err(EngineError::Other(
                String::from_utf8_lossy(&out.stderr[out.stderr.len().saturating_sub(2048)..])
                    .into_owned(),
            ));
        }
        bins.push(
            target
                .join("debug")
                .join(format!("{bin}{}", std::env::consts::EXE_SUFFIX)),
        );
    }
    let listener = TcpListener::bind(("127.0.0.1", 0))?;
    let callback = TcpListener::bind(("127.0.0.1", 0))?;
    let port = listener.local_addr()?.port();
    let auth = callback.local_addr()?.port();
    drop((listener, callback));
    let mut engine_cmd = isolated(&bins[0], &home, &data, port, auth);
    #[cfg(windows)]
    engine_cmd.creation_flags(0x08000000);
    let mut engine = engine_cmd.current_dir(&src).spawn()?;
    probe_engine(&mut engine, &data, port).await?;
    let mut app = isolated(&bins[1], &home, &data, port, auth)
        .current_dir(&desktop)
        .spawn()?;
    report(
        key,
        id,
        format!(
            "Preview engine ready on {port}. Desktop PID {}",
            app.id().unwrap()
        ),
        true,
    );
    let result = tokio::select! {result=app.wait()=>result?,result=engine.wait()=>result?};
    if !result.success() {
        return Err(EngineError::Other(format!("Preview exited with {result}.")));
    }
    Ok(())
}

async fn probe_engine(
    engine: &mut tokio::process::Child,
    data: &Path,
    port: u16,
) -> Result<(), EngineError> {
    let pid = engine.id().unwrap().to_string();
    for _ in 0..150 {
        if engine.try_wait()?.is_some() {
            break;
        }
        if InstanceLock::holder(data).as_ref() == Some(&pid)
            && tokio::net::TcpStream::connect(("127.0.0.1", port))
                .await
                .is_ok()
        {
            return Ok(());
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    Err(EngineError::Other(
        "Build succeeded. Could not verify a separate preview engine.".into(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    // Run this test in another process so the OS lock and child handle are real.
    #[test]
    fn task_preview_child() {
        if std::env::var("MACHIA_PREVIEW_TEST_CHILD").as_deref() != Ok("yes") {
            return;
        }
        let data = PathBuf::from(std::env::var_os("ZERON_DATA_DIR").unwrap());
        let port = std::env::var("ZERON_IPC_PORT")
            .unwrap()
            .parse::<u16>()
            .unwrap();
        let _listener = TcpListener::bind(("127.0.0.1", port)).unwrap();
        let _lock = InstanceLock::acquire(&data).unwrap();
        std::thread::sleep(Duration::from_secs(60));
    }

    fn child(dir: &Path, port: u16) -> tokio::process::Child {
        let mut cmd = isolated(&std::env::current_exe().unwrap(), dir, dir, port, 0);
        #[cfg(windows)]
        cmd.creation_flags(0x08000000);
        cmd.env("MACHIA_PREVIEW_TEST_CHILD", "yes")
            .args(["--exact", "task_preview::tests::task_preview_child"])
            .spawn()
            .unwrap()
    }

    #[tokio::test]
    async fn task_preview_two_profiles_stop_and_collision() {
        let controller = tempfile::tempdir().unwrap();
        let _lock = InstanceLock::acquire(controller.path()).unwrap();
        let first = tempfile::tempdir().unwrap();
        let second = tempfile::tempdir().unwrap();
        let other = tempfile::tempdir().unwrap();
        let port = || {
            TcpListener::bind(("127.0.0.1", 0))
                .unwrap()
                .local_addr()
                .unwrap()
                .port()
        };
        let a = port();
        let mut one = child(first.path(), a);
        probe_engine(&mut one, first.path(), a).await.unwrap();
        let b = port();
        let mut two = child(second.path(), b);
        probe_engine(&mut two, second.path(), b).await.unwrap();
        let mut collision = child(other.path(), b);
        assert!(probe_engine(&mut collision, other.path(), b).await.is_err());
        one.kill().await.unwrap();
        assert!(InstanceLock::holder(first.path()).is_none());
        probe_engine(&mut two, second.path(), b).await.unwrap();
        assert_eq!(
            InstanceLock::holder(controller.path()),
            Some(std::process::id().to_string())
        );
        two.kill().await.unwrap();
    }
}
