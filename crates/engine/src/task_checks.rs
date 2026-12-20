//! Per-input local check journal. Only a fully observed, clean prefix may be
//! reused. An interrupted command never runs again without explicit review.
use crate::{
    EngineError,
    ci_gate::{CiGateOutcome, run_ci_gate},
    task_git,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{fs, io::Write, path::Path};
use zeron_proto::{CiRunResult, ProjectTask};

#[derive(Default, Serialize, Deserialize)]
struct Progress {
    running: Option<usize>,
    completed: Vec<CiRunResult>,
}

fn persist(path: &Path, state: &Progress) -> Result<(), EngineError> {
    let mut file = tempfile::NamedTempFile::new_in(path.parent().unwrap())?;
    file.write_all(&serde_json::to_vec(state).map_err(|e| EngineError::Other(e.to_string()))?)?;
    file.as_file().sync_all()?;
    file.persist(path).map_err(|e| EngineError::Io(e.error))?;
    Ok(())
}

async fn clean(checkout: &Path, revision: &str) -> Result<bool, EngineError> {
    Ok(task_git::tip(checkout, None).await? == revision
        && task_git::run(
            checkout,
            None,
            &[
                "status",
                "--porcelain",
                "--ignored",
                "--untracked-files=all",
            ],
        )
        .await?
        .is_empty())
}

pub async fn verify(
    host: &crate::project_tasks::ProjectTasksHost,
    checkout: &Path,
    task: &ProjectTask,
    revision: &str,
    commands: &[String],
    retry_unknown: bool,
) -> Result<CiGateOutcome, EngineError> {
    let identity = serde_json::to_vec(&(
        task,
        revision,
        commands,
        std::env::consts::OS,
        std::env::consts::ARCH,
        std::env::var("PATH").unwrap_or_default(),
    ))
    .map_err(|e| EngineError::Other(e.to_string()))?;
    let key = format!("{:x}", Sha256::digest(identity));
    let dir = host.checks_dir();
    fs::create_dir_all(&dir)?;
    let path = dir.join(format!("{key}.json"));
    let lock = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join(format!("{key}.lock")))?;
    lock.try_lock()
        .map_err(|_| EngineError::Other("These checks are already running.".into()))?;
    let mut progress: Progress = match fs::read(&path) {
        Ok(bytes) => {
            serde_json::from_slice(&bytes).map_err(|e| EngineError::Other(e.to_string()))?
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Progress::default(),
        Err(e) => return Err(e.into()),
    };
    if let Some(i) = progress.running
        && !retry_unknown
    {
        return Err(EngineError::Other(format!(
            "unknown_effect: Check {} was interrupted. Inspect its effects before retrying.",
            i + 1
        )));
    }
    if !clean(checkout, revision).await? {
        return Err(EngineError::Other(
            "Verification checkout is not clean.".into(),
        ));
    }
    let mut results = progress.completed.clone();
    let mut reusable = true;
    for (i, command) in commands.iter().enumerate().skip(results.len()) {
        let latest = host.snapshot(&task.project_id)?;
        if !latest.tasks.iter().any(|t| t == task) {
            return Err(EngineError::Other(
                "Task changed. Stopped before the next check.".into(),
            ));
        }
        progress.running = Some(i);
        persist(&path, &progress)?;
        let outcome = run_ci_gate(checkout, std::slice::from_ref(command)).await;
        results.extend(outcome.results);
        if !outcome.all_passed {
            if results.last().is_none_or(|r| r.exit_code.is_none()) {
                return Err(EngineError::Other(format!(
                    "unknown_effect: {}",
                    outcome.failure_summary
                )));
            }
            progress.running = None;
            persist(&path, &progress)?;
            return Ok(CiGateOutcome {
                all_passed: false,
                results,
                failure_summary: outcome.failure_summary,
            });
        }
        reusable &= clean(checkout, revision).await?;
        // Build artifacts are local to this disposable checkout. If any were
        // produced, the next invocation must rebuild that step and its suffix.
        if reusable {
            progress.completed.clone_from(&results);
        }
        progress.running = None;
        persist(&path, &progress)?;
    }
    Ok(CiGateOutcome {
        all_passed: true,
        results,
        failure_summary: String::new(),
    })
}
