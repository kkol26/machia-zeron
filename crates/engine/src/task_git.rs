//! Retain task results without touching either checkout's index.
use crate::EngineError;
use std::path::Path;
use tokio::process::Command;

pub(crate) async fn run(
    root: &Path,
    index: Option<&Path>,
    args: &[&str],
) -> Result<String, EngineError> {
    let mut cmd = Command::new("git");
    cmd.current_dir(root)
        .kill_on_drop(true)
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .env_remove("GIT_INDEX_FILE")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("GIT_LITERAL_PATHSPECS", "1")
        .args([
            "-c",
            "core.longpaths=true",
            "-c",
            "user.name=Machia",
            "-c",
            "user.email=task@machia.local",
        ])
        .args(args);
    #[cfg(windows)]
    cmd.creation_flags(0x08000000);
    if let Some(path) = index {
        cmd.env("GIT_INDEX_FILE", path);
    }
    let output = cmd.output().await?;
    if !output.status.success() {
        return Err(EngineError::Other(format!(
            "git {} failed. {}",
            args[0],
            String::from_utf8_lossy(&output.stderr).trim()
        )));
    }
    String::from_utf8(output.stdout)
        .map(|s| s.trim_end_matches(['\r', '\n']).to_owned())
        .map_err(|_| EngineError::Other("Git output contains non-UTF8 paths or text.".into()))
}

pub async fn tip(root: &Path, target: Option<&str>) -> Result<String, EngineError> {
    let name = match target {
        Some(branch) => {
            let name = format!("refs/heads/{branch}");
            run(root, None, &["check-ref-format", &name]).await?;
            name
        }
        None => "HEAD".into(),
    };
    run(
        root,
        None,
        &["rev-parse", "--verify", &format!("{name}^{{commit}}")],
    )
    .await
}

pub async fn contains(root: &Path, base: &str, revision: &str) -> Result<(), EngineError> {
    for id in [base, revision] {
        if !matches!(id.len(), 40 | 64) || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(EngineError::Other("Expected a complete commit ID.".into()));
        }
    }
    run(root, None, &["merge-base", "--is-ancestor", revision, base])
        .await
        .map_err(|_| {
            EngineError::Other(format!(
                "The checkout no longer contains required revision {revision}."
            ))
        })?;
    Ok(())
}

fn allowed(path: &str, scope: &[String]) -> bool {
    let lower = path.to_ascii_lowercase();
    !lower.split('/').any(|p| {
        matches!(
            p,
            "target"
                | "node_modules"
                | ".zeron-staging"
                | ".ssh"
                | "dist"
                | "id_rsa"
                | "id_ed25519"
                | "credentials.json"
        ) || p.starts_with(".env")
            || p.ends_with(".pem")
            || p.ends_with(".key")
            || p.ends_with(".pfx")
    }) && scope.iter().any(|pattern| matches_scope(pattern, path))
}

pub(crate) fn matches_scope(pattern: &str, path: &str) -> bool {
    let normalized = pattern.trim().replace('\\', "/");
    let pattern = normalized.strip_prefix("./").unwrap_or(&normalized);
    if matches!(pattern, "**" | "**/*") {
        return true;
    }
    if let Some(prefix) = pattern.strip_suffix("/*").filter(|s| !s.ends_with("/**")) {
        return path
            .strip_prefix(prefix)
            .and_then(|tail| tail.strip_prefix('/'))
            .is_some_and(|name| !name.is_empty() && !name.contains('/'));
    }
    let base = pattern
        .strip_suffix("/**/*")
        .or_else(|| pattern.strip_suffix("/**"))
        .unwrap_or(pattern)
        .trim_end_matches('/');
    !base.is_empty()
        && (path == base
            || path
                .strip_prefix(base)
                .is_some_and(|tail| tail.starts_with('/')))
}

pub async fn capture(
    root: &Path,
    base: &str,
    attempt: &str,
    scope: &[String],
) -> Result<(String, String), EngineError> {
    let (tree, excluded) = workspace_tree(root, base, scope).await?;
    if tree == run(root, None, &["rev-parse", &format!("{base}^{{tree}}")]).await? {
        return Err(EngineError::Other(format!(
            "No changes within the declared paths. Excluded {}",
            excluded.join(", ")
        )));
    }
    let revision = run(
        root,
        None,
        &["commit-tree", &tree, "-p", base, "-m", &format!("Machia candidate {attempt}")],
    ).await?;
    let name = format!("refs/machia/candidates/{attempt}");
    run(root, None, &["update-ref", &name, &revision, ""]).await?;
    let mut diff = run(root, None, &["diff", "--no-ext-diff", "--no-textconv", base, &revision]).await?;
    if !excluded.is_empty() {
        diff = format!("Excluded paths: {}\n\n{diff}", excluded.join(", "));
    }
    Ok((revision, diff))
}

async fn workspace_tree(root: &Path, base: &str, scope: &[String]) -> Result<(String, Vec<String>), EngineError> {
    let temp = tempfile::tempdir()?;
    let index = temp.path().join("index");
    let private = Some(index.as_path());
    run(root, private, &["read-tree", base]).await?;
    let new = run(
        root,
        private,
        &["ls-files", "--others", "--exclude-standard", "-z"],
    )
    .await?;
    // read-tree produces an index without stat information. Compare actual
    // changes against the base so clean tracked paths aren't treated as edits.
    let tracked = run(
        root,
        private,
        &["diff", "--no-renames", "--name-only", "-z", base, "--"],
    )
    .await?;
    let mut excluded = Vec::new();
    for file in tracked
        .split_terminator('\0')
        .chain(new.split_terminator('\0'))
    {
        if !allowed(file, scope) {
            excluded.push(file.to_owned());
            continue;
        }
        run(root, private, &["add", "-A", "--", file]).await?;
    }
    let tree = run(root, private, &["write-tree"]).await?;
    Ok((tree, excluded))
}

enum Destination {
    Current,
    Idle(String),
}

/// Only update the current checkout when clean. Other checkouts are off limits.
/// A retry after a successful update is observational.
async fn pending_ref(
    root: &Path,
    target: &str,
    base: &str,
    revision: &str,
    current_checkout: bool,
) -> Result<Option<Destination>, EngineError> {
    let current = tip(root, Some(target)).await?;
    if contains(root, &current, revision).await.is_ok() {
        return Ok(None);
    }
    if current != base {
        return Err(EngineError::Other(
            "Target moved. Prepare and verify a fresh candidate.".into(),
        ));
    }
    let name = format!("refs/heads/{target}");
    let worktrees = run(root, None, &["worktree", "list", "--porcelain", "-z"]).await?;
    let count = worktrees
        .split('\0')
        .filter(|line| *line == format!("branch {name}"))
        .count();
    if count == 1
        && run(root, None, &["symbolic-ref", "-q", "HEAD"])
            .await
            .as_deref()
            .ok()
            == Some(name.as_str())
    {
        if current_checkout {
            check_current_candidate(root, base, revision).await?;
        } else if !run(
            root,
            None,
            &["status", "--porcelain", "--untracked-files=all"],
        )
        .await?
        .is_empty()
        {
            return Err(EngineError::Other(format!(
                "Save local changes on {target} before applying this commit."
            )));
        }
        return Ok(Some(Destination::Current));
    }
    if count > 0 {
        return Err(EngineError::Other(format!(
            "{target} is checked out. Switch away or fast-forward it manually, then retry."
        )));
    }
    Ok(Some(Destination::Idle(name)))
}

async fn check_current_candidate(root: &Path, base: &str, revision: &str) -> Result<(), EngineError> {
    let expected = run(root, None, &["rev-parse", &format!("{revision}^{{tree}}")]).await?;
    let original = run(root, None, &["rev-parse", &format!("{base}^{{tree}}")]).await?;
    let staged = run(root, None, &["write-tree"]).await?;
    let (actual, excluded) = workspace_tree(root, base, &["**/*".into()]).await?;
    if actual != expected || !excluded.is_empty() || (staged != original && staged != expected) {
        return Err(EngineError::Other(
            "The checkout differs from the verified result. Preserve your changes and review the candidate again.".into(),
        ));
    }
    Ok(())
}

async fn advance(
    root: &Path, target: &str, base: &str, revision: &str, current_checkout: bool, merge_branch: Option<&str>,
) -> Result<(), EngineError> {
    let Some(destination) = pending_ref(root, target, base, revision, current_checkout).await? else {
        return Ok(());
    };
    let delivery_revision = if let Some(attempt_id) = merge_branch {
        let branch = format!("refs/heads/machia/{attempt_id}");
        run(root, None, &["check-ref-format", &branch]).await?;
        match run(root, None, &["rev-parse", "--verify", &branch]).await {
            Ok(existing) if existing == revision => {}
            Ok(_) => return Err(EngineError::Other("The task branch has moved.".into())),
            Err(_) => { run(root, None, &["update-ref", &branch, revision, ""]).await?; }
        }
        let tree = run(root, None, &["rev-parse", &format!("{revision}^{{tree}}")]).await?;
        run(root, None, &["commit-tree", &tree, "-p", base, "-p", revision, "-m", &format!("Merge machia/{attempt_id}")]).await?
    } else {
        revision.to_owned()
    };
    match destination {
        Destination::Current => {
            if current_checkout {
                check_current_candidate(root, base, revision).await?;
                // Stage only the verified paths. A concurrent edit elsewhere
                // must never be staged or overwritten by this operation.
                let paths = run(root, None, &["diff", "--no-renames", "--name-only", "-z", base, revision]).await?;
                let temp = tempfile::NamedTempFile::new()?;
                std::fs::write(temp.path(), paths)?;
                let list = format!("--pathspec-from-file={}", temp.path().display());
                run(root, None, &["add", "-A", &list, "--pathspec-file-nul"]).await?;
                check_current_candidate(root, base, revision).await?;
            }
            run(
                root,
                None,
                &[
                    "merge",
                    "--ff-only",
                    "--no-autostash",
                    "--no-overwrite-ignore",
                    &delivery_revision,
                ],
            )
            .await?;
        }
        Destination::Idle(name) => {
            run(
                root,
                None,
                &[
                    "update-ref",
                    "-m",
                    "Machia reviewed candidate",
                    &name,
                    &delivery_revision,
                    base,
                ],
            )
            .await?;
        }
    }
    contains(root, &tip(root, Some(target)).await?, revision).await
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Delivery {
    pub project_id: String,
    task_id: String,
    expected_version: u64,
    revision: String,
    target: String,
    commands: Vec<String>,
    pub integrate: bool,
    #[serde(default)]
    retry_unknown: bool,
    /// Create a separate review task. This request never changes the target.
    #[serde(default)]
    prepare_revert: bool,
    /// Empty selects the entire delta. None means verify or integrate.
    prepare_paths: Option<Vec<String>>,
}

/// Replay only the requested candidate paths on top of the observed target.
/// The three-way merge writes objects only. A conflict cannot edit either checkout.
async fn prepare(
    root: &Path,
    base: &str,
    revision: &str,
    target: &str,
    paths: &[String],
    id: &str,
) -> Result<(String, String), EngineError> {
    let temp = tempfile::tempdir()?;
    let index = temp.path().join("index");
    let source = if paths.is_empty() {
        revision.to_owned()
    } else {
        let changed = run(
            root,
            None,
            &["diff", "--no-renames", "--name-only", "-z", base, revision],
        )
        .await?;
        run(root, Some(&index), &["read-tree", base]).await?;
        for path in paths {
            if path.is_empty() || !changed.split_terminator('\0').any(|file| file == path) {
                return Err(EngineError::Other(format!(
                    "Not a changed candidate file: {path}"
                )));
            }
            run(
                root,
                Some(&index),
                &["restore", "--staged", "--source", revision, "--", path],
            )
            .await?;
        }
        let tree = run(root, Some(&index), &["write-tree"]).await?;
        run(
            root,
            None,
            &[
                "commit-tree",
                &tree,
                "-p",
                base,
                "-m",
                "Selected candidate paths",
            ],
        )
        .await?
    };
    let tree = run(
        root,
        None,
        &[
            "merge-tree",
            "--write-tree",
            &format!("--merge-base={base}"),
            target,
            &source,
        ],
    )
    .await
    .map_err(|err| {
        EngineError::Other(format!(
            "Cannot combine candidate with target. Inspect conflicts in an isolated branch. {err}"
        ))
    })?;
    let tree = tree
        .lines()
        .next()
        .ok_or_else(|| EngineError::Other("No merge result.".into()))?;
    let commit = run(
        root,
        None,
        &[
            "commit-tree",
            tree,
            "-p",
            target,
            "-m",
            &format!("Prepare {id} from {revision}"),
        ],
    )
    .await?;
    let diff = run(
        root,
        None,
        &["diff", "--no-ext-diff", "--no-textconv", target, &commit],
    )
    .await?;
    if diff.is_empty() {
        return Err(EngineError::Other(
            "The target already has these changes.".into(),
        ));
    }
    run(
        root,
        None,
        &[
            "update-ref",
            &format!("refs/machia/candidates/{id}"),
            &commit,
            "",
        ],
    )
    .await?;
    Ok((commit, diff))
}

/// A crash after the ref update needs only a receipt. Never move a ref on open.
pub async fn reconcile(
    host: &crate::project_tasks::ProjectTasksHost,
    root: &Path,
    project: &str,
) -> Result<(), EngineError> {
    let snapshot = host.snapshot(project)?;
    for task in snapshot.tasks {
        if task.host_device_id != host.device_id() {
            continue;
        }
        for attempt in &task.attempts {
            let (Some(revision), Some(_)) =
                (&attempt.candidate_revision, attempt.delivery_started_at)
            else {
                continue;
            };
            let target = task.target_ref.as_deref().unwrap_or("main");
            if task
                .integration_receipts
                .iter()
                .any(|r| r.verified && r.target_ref == target && &r.candidate_revision == revision)
            {
                continue;
            }
            let Ok(current) = tip(root, Some(target)).await else {
                continue;
            };
            if contains(root, &current, revision).await.is_ok() {
                host.record_integration_receipt(
                    project,
                    &task.id,
                    zeron_proto::IntegrationReceipt {
                        attempt_id: attempt.id.clone(),
                        candidate_revision: revision.clone(),
                        target_ref: target.into(),
                        verified: true,
                        recorded_at: crate::now_ms(),
                    },
                )?;
            }
        }
    }
    Ok(())
}

/// The same accepted result has one undo task on its target, even after
/// a lost response. The source task and its original receipt stay intact.
pub(crate) fn revert_id(task: &str, revision: &str, target: &str) -> String {
    use sha2::{Digest, Sha256};
    let key = serde_json::to_vec(&(task, revision, target)).expect("strings serialize");
    format!("revert-{:x}", Sha256::digest(key))
}

async fn prepare_revert(
    host: &crate::project_tasks::ProjectTasksHost,
    root: &Path,
    task: &zeron_proto::ProjectTask,
    req: &Delivery,
) -> Result<zeron_proto::ProjectTask, EngineError> {
    use zeron_proto::{AttemptStatus, TaskStatus};
    let stale =
        || EngineError::Other("Review the integrated revision before reverting this task.".into());
    if req.integrate
        || req.prepare_paths.is_some()
        || req.retry_unknown
        || !req.commands.is_empty()
        || task.version != req.expected_version
        || task.host_device_id != host.device_id()
        || task.target_ref.as_deref().unwrap_or("main") != req.target
        || task.selected_candidate_revision.as_ref() != Some(&req.revision)
        || task.id.starts_with("revert-")
        || task.status.is_running()
    {
        return Err(stale());
    }
    let receipt = task
        .integration_receipts
        .iter()
        .find(|r| r.verified && r.target_ref == req.target && r.candidate_revision == req.revision)
        .ok_or_else(stale)?;
    let original = task
        .attempts
        .iter()
        .find(|a| {
            a.id == receipt.attempt_id && a.candidate_revision.as_ref() == Some(&req.revision)
        })
        .ok_or_else(stale)?;
    let id = revert_id(&task.id, &req.revision, &req.target);
    if let Some(existing) = host
        .snapshot(&task.project_id)?
        .tasks
        .into_iter()
        .find(|t| t.id == id)
    {
        return Ok(existing);
    }
    if !original.review_verdicts.is_empty() {
        return Err(EngineError::Other("This change requires a fresh reviewer pass. Request a reversal through the original workflow.".into()));
    }
    let parent = original.base_revision.as_deref().ok_or_else(stale)?;
    let current = tip(root, Some(&req.target)).await?;
    contains(root, &current, &req.revision).await?;
    if run(root, None, &["show", "-s", "--format=%P", &req.revision]).await? != parent {
        return Err(stale());
    }
    // Swap source and base to invert the entire original delta. Three-way
    // preparation preserves unrelated work and refuses overlapping edits.
    let attempt = format!("att-{}", crate::new_id());
    let (revision, diff) = prepare(root, &req.revision, parent, &current, &[], &attempt).await?;
    if tip(root, Some(&req.target)).await? != current {
        return Err(stale());
    }
    let mut undo = task.clone();
    undo.id = id;
    undo.origin_proposal_id.clear();
    undo.title = format!("Revert {}", task.title);
    undo.goal = format!(
        "Reverse task {} at {} on {}.",
        task.id, req.revision, req.target
    );
    undo.acceptance_criteria =
        vec!["Restore the pre-task change while preserving later unrelated work.".into()];
    undo.architectural_assumptions.clear();
    undo.auto_merge = false;
    undo.declared_deps.clear();
    undo.manager_deps.clear();
    undo.dependency_edges.clear();
    undo.conflict_ids.clear();
    undo.pending_effects.clear();
    undo.integration_receipts.clear();
    undo.integration_status = None;
    undo.selected_attempt_id = None;
    undo.selected_candidate_revision = None;
    undo.current_stage_id = None;
    undo.current_stage_name = None;
    undo.stop_intent = None;
    undo.closure = None;
    undo.removed_from_board_at = None;
    undo.removed_by = None;
    undo.delivered_outcome = None;
    undo.manager_note =
        Some("Inspect and verify this whole-task reversal before applying it.".into());
    undo.status = TaskStatus::NeedsHumanReview;
    undo.version = 1;
    undo.attempt_generation = 1;
    undo.created_at = crate::now_ms();
    undo.updated_at = undo.created_at;
    undo.created_by_user_id = host.user_id().into();
    for check in &original.ci_results {
        if !undo.verification.commands.contains(&check.command) {
            undo.verification.commands.push(check.command.clone());
        }
    }
    undo.attempts = vec![zeron_proto::AttemptRun {
        id: attempt,
        label: "Whole task reversal".into(),
        generation: 1,
        implementer: original.implementer.clone(),
        status: AttemptStatus::Passed,
        workflow_track_id: None,
        usage: None,
        pair_index: None,
        child_chat_id: None,
        stage_traces: Default::default(),
        active_stage_id: None,
        worktree_path: None,
        branch: None,
        base_revision: Some(current),
        candidate_revision: Some(revision),
        verified_version: None,
        delivery_started_at: None,
        superseded: false,
        ci_retries: 0,
        review_iteration: 0,
        ci_results: Vec::new(),
        review_verdicts: Vec::new(),
        diff_summary: Some(diff),
        error: None,
        created_at: undo.created_at,
        updated_at: undo.updated_at,
    }];
    host.mutate_doc(&task.project_id, |doc| {
        if let Some(existing) = doc.get_task(&undo.id) {
            return Ok(existing);
        }
        if doc.get_task(&task.id).as_ref() != Some(task) {
            return Err(stale());
        }
        doc.upsert_task(&undo)?;
        Ok(undo)
    })
}

pub async fn deliver(
    host: &crate::project_tasks::ProjectTasksHost,
    root: &Path,
    req: Delivery,
) -> Result<zeron_proto::ProjectTask, EngineError> {
    use zeron_proto::{AttemptStatus, IntegrationReceipt, TaskStatus};
    let stale =
        || EngineError::Other("stale_version: Refresh and review this candidate again.".into());
    let task = host
        .snapshot(&req.project_id)?
        .tasks
        .into_iter()
        .find(|t| t.id == req.task_id)
        .ok_or_else(stale)?;
    if req.prepare_revert {
        return prepare_revert(host, root, &task, &req).await;
    }
    let attempt = task
        .attempts
        .iter()
        .find(|a| {
            Some(&a.id) == task.selected_attempt_id.as_ref()
                && a.status == AttemptStatus::Passed
                && !a.superseded
                && a.generation == task.attempt_generation
                && a.candidate_revision.as_ref() == Some(&req.revision)
        })
        .ok_or_else(stale)?;
    if task.version != req.expected_version
        || task.selected_candidate_revision.as_ref() != Some(&req.revision)
        || task.target_ref.as_deref().unwrap_or("main") != req.target
        || task.status != TaskStatus::NeedsHumanReview
        || task.stop_intent.is_some()
        || task.removed_from_board_at.is_some()
        || task.host_device_id != host.device_id()
    {
        return Err(stale());
    }
    let base = attempt.base_revision.as_deref().ok_or_else(stale)?;
    contains(root, &req.revision, base).await?;
    let retained = format!("refs/machia/candidates/{}", attempt.id);
    if run(root, None, &["rev-parse", "--verify", &retained]).await? != req.revision
        || run(root, None, &["show", "-s", "--format=%P", &req.revision]).await? != base
    {
        return Err(stale());
    }
    let mut commands = task.verification.commands.clone();
    for check in &attempt.ci_results {
        if !commands.contains(&check.command) {
            commands.push(check.command.clone());
        }
    }
    if commands != req.commands || commands.iter().any(|c| c.trim().is_empty()) {
        return Err(stale());
    }
    let current = tip(root, Some(&req.target)).await?;
    if let Some(paths) = req.prepare_paths {
        if req.integrate
            || attempt.delivery_started_at.is_some()
            || (task.id.starts_with("revert-") && !paths.is_empty())
        {
            return Err(EngineError::Other(
                "Reconcile pending delivery before preparing another result.".into(),
            ));
        }
        if !attempt.review_verdicts.is_empty() {
            return Err(EngineError::Other(
                "This task requires a new reviewer pass. Rerun it on the new base.".into(),
            ));
        }
        let id = format!("att-{}", crate::new_id());
        let (commit, diff) = prepare(root, base, &req.revision, &current, &paths, &id).await?;
        if tip(root, Some(&req.target)).await? != current {
            return Err(stale());
        }
        return host.mutate_doc(&req.project_id, |doc| {
            let mut latest = doc.get_task(&req.task_id).ok_or_else(stale)?;
            if latest != task {
                return Err(stale());
            }
            let mut prepared = attempt.clone();
            prepared.id = id;
            prepared.label = format!("Prepared from {}", &req.revision[..8]);
            prepared.base_revision = Some(current);
            prepared.candidate_revision = Some(commit);
            prepared.worktree_path = None;
            prepared.child_chat_id = None;
            prepared.usage = None;
            prepared.branch = None;
            prepared.diff_summary = Some(diff);
            prepared.error = None;
            prepared.created_at = crate::now_ms();
            prepared.updated_at = prepared.created_at;
            prepared.ci_results.clear();
            prepared.verified_version = None;
            latest.verification.commands = commands;
            latest.attempts.push(prepared);
            latest.updated_at = crate::now_ms();
            latest.version += 1;
            doc.upsert_task(&latest)?;
            Ok(latest)
        });
    }
    if !req.integrate {
        if current != base {
            return Err(EngineError::Other(
                "Target moved since capture. Rebuild on its new tip.".into(),
            ));
        }
        let temp = tempfile::tempdir()?;
        let checkout = temp.path().join("candidate");
        let path = checkout.to_str().ok_or_else(stale)?;
        run(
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
        run(&checkout, None, &["checkout", "--detach", &req.revision]).await?;
        let checks = crate::task_checks::verify(
            host,
            &checkout,
            &task,
            &req.revision,
            &commands,
            req.retry_unknown,
        )
        .await?;
        let clean = tip(&checkout, None).await? == req.revision
            && run(&checkout, None, &["status", "--porcelain"])
                .await?
                .is_empty();
        if tip(root, Some(&req.target)).await? != base {
            return Err(stale());
        }
        return host.mutate_doc(&req.project_id, |doc| {
            let mut latest = doc.get_task(&req.task_id).ok_or_else(stale)?;
            if latest != task {
                return Err(stale());
            }
            let a = latest
                .attempts
                .iter_mut()
                .find(|a| a.id == attempt.id)
                .ok_or_else(stale)?;
            latest.version += 1;
            a.ci_results.extend(checks.results);
            a.verified_version = (checks.all_passed && clean).then_some(latest.version);
            a.error = if !clean {
                Some("Verification changed the candidate checkout.".into())
            } else if !checks.all_passed {
                Some(checks.failure_summary)
            } else {
                None
            };
            latest.updated_at = crate::now_ms();
            doc.upsert_task(&latest)?;
            Ok(latest)
        });
    }
    if attempt.verified_version != Some(task.version) {
        return Err(stale());
    }
    let current_checkout = attempt.worktree_path.as_deref().is_some_and(|path| {
        std::fs::canonicalize(path).ok().zip(std::fs::canonicalize(root).ok())
            .is_some_and(|(workspace, project)| workspace == project)
    });
    let preferences = host.settings().execution.effective_for(&req.project_id);
    let merge_branch = (preferences.git_delivery == Some(zeron_proto::TaskGitDelivery::MergeBranch))
        .then_some(attempt.id.as_str());
    // The selected revision, its immutable parent and target are already persisted.
    // Persist explicit intent separately before performing the conditional ref update.
    if attempt.delivery_started_at.is_none() {
        // A known refusal is not an uncertain Git effect. Keep preparation and
        // feedback available if the target moved or is checked out.
        pending_ref(root, &req.target, base, &req.revision, current_checkout).await?;
        host.mutate_doc(&req.project_id, |doc| {
            let mut latest = doc.get_task(&req.task_id).ok_or_else(stale)?;
            if latest != task {
                return Err(stale());
            }
            latest
                .attempts
                .iter_mut()
                .find(|a| a.id == attempt.id)
                .ok_or_else(stale)?
                .delivery_started_at = Some(crate::now_ms());
            doc.upsert_task(&latest)?;
            Ok(())
        })?;
    }
    advance(root, &req.target, base, &req.revision, current_checkout, merge_branch).await?;
    host.record_integration_receipt(
        &req.project_id,
        &req.task_id,
        IntegrationReceipt {
            attempt_id: attempt.id.clone(),
            candidate_revision: req.revision,
            target_ref: req.target,
            recorded_at: crate::now_ms(),
            verified: true,
        },
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    #[test]
    fn task_scope_respects_directory_boundaries_and_exclusions() {
        assert!(matches_scope("src/**/*", "src/a/b.rs"));
        assert!(!matches_scope("src/*", "src/a/b.rs"));
        assert!(!matches_scope("src", "src-other/b.rs"));
        assert!(!allowed("src/.env.local", &["**/*".into()]));
        assert!(allowed("model", &["**/*".into()]));
    }

    #[tokio::test]
    async fn current_checkout_delivers_the_verified_tree_by_branch() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        run(root, None, &["init", "-b", "main"]).await.unwrap();
        fs::write(root.join("app"), "before\n").unwrap();
        run(root, None, &["add", "app"]).await.unwrap();
        run(root, None, &["commit", "-m", "base"]).await.unwrap();
        let base = tip(root, None).await.unwrap();
        fs::write(root.join("app"), "after\n").unwrap();
        fs::write(root.join("new"), "new\n").unwrap();
        let (revision, _) = capture(root, &base, "att-current", &["app".into(), "new".into()]).await.unwrap();
        fs::write(root.join("unrelated"), "user edit\n").unwrap();
        assert!(advance(root, "main", &base, &revision, true, Some("att-current")).await.is_err());
        assert_eq!(tip(root, None).await.unwrap(), base);
        assert_eq!(fs::read_to_string(root.join("unrelated")).unwrap(), "user edit\n");
        fs::remove_file(root.join("unrelated")).unwrap();
        advance(root, "main", &base, &revision, true, Some("att-current")).await.unwrap();
        let merged = tip(root, None).await.unwrap();
        assert_eq!(run(root, None, &["show", "-s", "--format=%P", &merged]).await.unwrap(), format!("{base} {revision}"));
        assert_eq!(tip(root, Some("machia/att-current")).await.unwrap(), revision);
        assert!(run(root, None, &["status", "--porcelain"]).await.unwrap().is_empty());
        advance(root, "main", &base, &revision, true, Some("att-current")).await.unwrap();
        assert_eq!(tip(root, None).await.unwrap(), merged);
    }

    #[tokio::test]
    async fn task_candidate_preserves_user_index_and_unrelated_files() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        run(root, None, &["init", "-b", "main"]).await.unwrap();
        fs::write(root.join("app"), "before\n").unwrap();
        fs::write(root.join("user"), "base\n").unwrap();
        run(root, None, &["add", "."]).await.unwrap();
        run(root, None, &["commit", "-m", "base"]).await.unwrap();
        let base = tip(root, None).await.unwrap();
        fs::write(root.join("user"), "staged\n").unwrap();
        run(root, None, &["add", "user"]).await.unwrap();
        fs::write(root.join("user"), "unstaged\n").unwrap();
        fs::write(root.join("note"), "untracked").unwrap();
        let original = fs::read(root.join(".git/index")).unwrap();
        let wt = root.join("worker");
        run(
            root,
            None,
            &["worktree", "add", "--detach", "worker", &base],
        )
        .await
        .unwrap();
        fs::write(wt.join("app"), "field\n").unwrap();
        fs::write(wt.join(".env"), "private").unwrap();
        fs::write(wt.join("other"), "external").unwrap();
        let (rev, diff) = capture(&wt, &base, "att-test", &["app".into(), ".env".into()])
            .await
            .unwrap();
        assert!(diff.contains("+field") && diff.contains("other") && !diff.contains("private"));
        assert_eq!(
            run(root, None, &["diff", "--name-only", &base, &rev])
                .await
                .unwrap(),
            "app"
        );
        assert!(advance(root, "main", &base, &rev, false, None).await.is_err());
        let (picked, _) = prepare(root, &base, &rev, &base, &["app".into()], "picked")
            .await
            .unwrap();
        assert_eq!(
            run(root, None, &["show", &format!("{picked}:app")])
                .await
                .unwrap(),
            "field"
        );
        assert!(
            prepare(root, &base, &rev, &base, &["user".into()], "invalid")
                .await
                .is_err()
        );
        run(root, None, &["branch", "delivery", &base])
            .await
            .unwrap();
        advance(root, "delivery", &base, &rev, false, None).await.unwrap();
        advance(root, "delivery", &base, &rev, false, None).await.unwrap();
        assert_eq!(tip(root, Some("delivery")).await.unwrap(), rev);
        assert_eq!(tip(root, None).await.unwrap(), base);
        assert_eq!(original, fs::read(root.join(".git/index")).unwrap());
        assert_eq!(fs::read_to_string(root.join("user")).unwrap(), "unstaged\n");
        assert_eq!(fs::read_to_string(root.join("note")).unwrap(), "untracked");
        let clean = tempfile::tempdir().unwrap();
        run(
            root,
            None,
            &[
                "worktree",
                "add",
                "-b",
                "local",
                clean.path().to_str().unwrap(),
                &base,
            ],
        )
        .await
        .unwrap();
        advance(clean.path(), "local", &base, &rev, false, None).await.unwrap();
        advance(clean.path(), "local", &base, &rev, false, None).await.unwrap();
        assert_eq!(tip(clean.path(), None).await.unwrap(), rev);
        assert_eq!(
            fs::read_to_string(clean.path().join("app")).unwrap().trim(),
            "field"
        );
        assert_eq!(tip(root, None).await.unwrap(), base);
    }
}
