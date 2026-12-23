//! Execution Topology Scheduler (`TaskRunner`) for `project-tasks1`.
//!
//! Dispatches `TaskStatus::Queued` tasks whose dependencies (`declared_deps ∪
//! manager_deps`) are all `Completed` and whose `conflict_ids` have no open
//! conflicts. Executes all 4 `ExecutionPlan` topologies with worktree
//! isolation, deterministic `CiGate`, fresh-context `Reviewer` / council loops,
//! mid-flight `touched_paths` tracking, and originating-chat wake delivery.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use futures::future::join_all;
use tokio::sync::broadcast;
use zeron_doc::{MessagePart, MessageRole, SessionCommandPayload};
use zeron_proto::{
    AccessMode, AttemptRun, AttemptStatus, ChatConfig, ChildKind, CouncilQuorum, DoneStatus,
    ExecutionPlan, IntegrationStatus, ModelSlot, PendingEffect, ProjectRules, ProjectTask,
    ProposalTrack, ResolvedSdlcStage, ReviewVerdictKind, RunRequest, SandboxLevel, SdlcStageKind,
    SelectionMode, SessionStatus, StageAgent, TaskId, TaskStatus, TrackCheckStep, TrackProcess,
};

use crate::ci_gate;
use crate::desktop_notify::{self, ViewportFocus};
use crate::diff_sync::capture_diff;
use crate::doc_host::DocHost;
use crate::project_tasks::{ProjectTaskEvent, ProjectTasksHost};
use crate::registry::HarnessRegistry;
use crate::repos::Repos;
use crate::sessions::SessionsEngine;
use crate::task_review;
use crate::workspace_host::WorkspaceHost;
use crate::{EngineError, new_id, now_ms};

const CHILD_SETTLE_TIMEOUT: Duration = Duration::from_secs(1800);
const SCOPE_POLL_INTERVAL: Duration = Duration::from_secs(3);

#[derive(Clone)]
pub struct TaskRunner {
    inner: Arc<Inner>,
}

/// Keep the workflow identity separate from the unique execution slot.
/// Multiple workers can share one set of checks without becoming new workflows.
const NON_GIT_FALLBACK_NOTICE: &str = "No Git repository detected — ran primary candidate only.";

/// When a workspace has no Git repository (no base commit), downgrade multi-candidate
/// or multi-track execution to the primary candidate instead of failing.
fn fallback_non_git_tracks(
    active_tracks: &mut Vec<(u32, ProposalTrack)>,
    has_git_base: bool,
) -> Option<&'static str> {
    if !has_git_base && active_tracks.len() > 1 {
        active_tracks.truncate(1);
        Some(NON_GIT_FALLBACK_NOTICE)
    } else {
        None
    }
}

fn collect_workflow_output_rules(
    base_rules: &str,
    task: &ProjectTask,
    settings: &zeron_proto::TaskRoleSettings,
) -> String {
    let mut extras = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let wf_ids = task
        .workflow_id
        .iter()
        .chain(task.sdlc_tracks.iter().filter_map(|t| t.workflow_id.as_ref()));
    for wf_id in wf_ids {
        if let Some(wf) = settings.find_workflow(wf_id) {
            for out in &wf.required_outputs {
                let trimmed = out.trim();
                if !trimmed.is_empty() && seen.insert(trimmed.to_owned()) {
                    extras.push(trimmed.to_owned());
                }
            }
        }
    }
    if extras.is_empty() {
        return base_rules.to_owned();
    }
    let formatted = format!("Required workflow outputs:\n{}", extras.iter().map(|o| format!("- {o}")).collect::<Vec<_>>().join("\n"));
    if base_rules.trim().is_empty() {
        formatted
    } else {
        format!("{}\n\n{formatted}", base_rules.trim())
    }
}

fn expand_implementation_tracks(
    source: &[ProposalTrack],
    stages: &[ResolvedSdlcStage],
) -> Vec<(u32, ProposalTrack)> {
    let models = |stages: &[ResolvedSdlcStage]| {
        implementation_stage(stages)
            .filter(|stage| !stage.council && stage.models.len() > 1)
            .map(|stage| stage.models.clone())
            .unwrap_or_default()
    };
    let mut tracks = source.to_vec();
    if tracks.is_empty() {
        let implementers = models(stages);
        if !implementers.is_empty() {
            tracks.push(ProposalTrack { id: 1, implementers, ..Default::default() });
        }
    } else {
        let single = tracks.len() == 1;
        for track in &mut tracks {
            if track.implementers.is_empty() && !track.implementer_council {
                if !track.stages.is_empty() {
                    track.implementers = models(&track.stages);
                } else if single {
                    track.implementers = models(stages);
                }
            }
        }
    }
    let expand = tracks.iter().any(|t| !t.implementer_council && t.implementers.len() > 1);
    let mut runs = Vec::new();
    for mut track in tracks {
        let origin = track.id;
        if !track.implementer_council && track.implementers.len() > 1 {
            for model in &track.implementers {
                let mut worker = track.clone();
                worker.id = (runs.len() + 1) as u32;
                worker.implementer = Some(model.clone());
                worker.implementers = vec![model.clone()];
                runs.push((origin, worker));
            }
        } else {
            if expand { track.id = (runs.len() + 1) as u32; }
            runs.push((origin, track));
        }
    }
    runs
}

fn implementation_stage(stages: &[ResolvedSdlcStage]) -> Option<&ResolvedSdlcStage> {
    stages.iter().find(|stage| stage.id == "implementation" && stage.kind == SdlcStageKind::Work)
        .or_else(|| stages.iter().find(|stage| stage.kind == SdlcStageKind::Work && stage.models.len() > 1 && !stage.council))
        .or_else(|| stages.iter().find(|stage| stage.kind == SdlcStageKind::Work))
}

struct TaskSpace {
    named: bool,
    id: String,
    path: String,
    base: Option<String>,
    capture_base: Option<String>,
    checkout_chat: Option<String>,
}

struct Inner {
    tasks: ProjectTasksHost,
    sessions: SessionsEngine,
    doc_host: DocHost,
    workspace: WorkspaceHost,
    registry: Arc<HarnessRegistry>,
    repos: Repos,
    data_dir: PathBuf,
    viewport_focus: ViewportFocus,
    project_coordination: Option<crate::project_coordination::ProjectCoordination>,
    active_tasks: Mutex<HashSet<TaskId>>,
    active_children: Mutex<HashMap<TaskId, Vec<String>>>,
}

impl TaskRunner {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        tasks: ProjectTasksHost,
        sessions: SessionsEngine,
        doc_host: DocHost,
        workspace: WorkspaceHost,
        registry: Arc<HarnessRegistry>,
        repos: Repos,
        data_dir: PathBuf,
        viewport_focus: ViewportFocus,
    ) -> Self {
        Self {
            inner: Arc::new(Inner {
                tasks,
                sessions,
                doc_host,
                workspace,
                registry,
                repos,
                data_dir,
                viewport_focus,
                project_coordination: None,
                active_tasks: Mutex::new(HashSet::new()),
                active_children: Mutex::new(HashMap::new()),
            }),
        }
    }

    pub fn with_project_coordination(
        self,
        coordination: crate::project_coordination::ProjectCoordination,
    ) -> Self {
        Self {
            inner: Arc::new(Inner {
                tasks: self.inner.tasks.clone(),
                sessions: self.inner.sessions.clone(),
                doc_host: self.inner.doc_host.clone(),
                workspace: self.inner.workspace.clone(),
                registry: self.inner.registry.clone(),
                repos: self.inner.repos.clone(),
                data_dir: self.inner.data_dir.clone(),
                viewport_focus: self.inner.viewport_focus.clone(),
                project_coordination: Some(coordination),
                active_tasks: Mutex::new(HashSet::new()),
                active_children: Mutex::new(HashMap::new()),
            }),
        }
    }

    /// Spawn the background scheduler loop driven by `ProjectTaskEvent`.
    pub fn spawn(self) -> tokio::task::JoinHandle<()> {
        let mut rx = self.inner.tasks.subscribe_events();
        let mut retry = tokio::time::interval(std::time::Duration::from_secs(10));
        retry.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        tokio::spawn(async move {
            loop {
                let event = tokio::select! {
                    result = rx.recv() => result,
                    _ = retry.tick() => {
                        if let Some(coord) = &self.inner.project_coordination {
                            for id in self.inner.tasks.list_open_project_ids() {
                                if matches!(coord.room(&id), Ok(Some(_)))
                                    && coord.rollout_flags(&id).is_ok_and(|flags| flags.shared_dispatch) {
                                    self.schedule_ready_in_project(&id);
                                }
                            }
                        }
                        continue;
                    }
                };
                match event {
                    Ok(ProjectTaskEvent::TaskCancelled { task_id, .. }) => {
                        self.interrupt_task_children(&task_id);
                    }
                    Ok(ProjectTaskEvent::TaskStopRequested {
                        project_id,
                        task_id,
                        attempt_generation,
                    }) => {
                        self.interrupt_task_children(&task_id);
                        let _ = self.inner.tasks.acknowledge_task_stopped(
                            &project_id,
                            &task_id,
                            attempt_generation,
                        );
                    }
                    Ok(
                        ProjectTaskEvent::TasksQueued { project_id, .. }
                        | ProjectTaskEvent::TaskSettled { project_id, .. }
                        | ProjectTaskEvent::ConflictResolved { project_id, .. }
                        | ProjectTaskEvent::SnapshotUpdated { project_id },
                    ) => {
                        self.schedule_ready_in_project(&project_id);
                    }
                    Ok(_) => {}
                    Err(broadcast::error::RecvError::Lagged(_)) => {
                        for project_id in self.inner.tasks.list_open_project_ids() {
                            self.schedule_ready_in_project(&project_id);
                        }
                    }
                    Err(broadcast::error::RecvError::Closed) => break,
                }
            }
        })
    }

    pub fn schedule_ready_in_project(&self, project_id: &str) {
        let Ok(snap) = self.inner.tasks.snapshot(project_id) else {
            return;
        };
        let open_conflicts: HashSet<&str> = snap
            .conflicts
            .iter()
            .filter(|c| matches!(c.status, zeron_proto::ConflictStatus::Open))
            .map(|c| c.id.as_str())
            .collect();

        let local_device = self.inner.tasks.device_id();

        for task in &snap.tasks {
            if task.status != TaskStatus::Queued {
                continue;
            }
            if task.removed_from_board_at.is_some() || task.stop_intent.is_some() {
                continue;
            }
            if !task.host_device_id.is_empty() && task.host_device_id != local_device {
                continue;
            }
            let has_open_conflict = task
                .conflict_ids
                .iter()
                .any(|cid| open_conflicts.contains(cid.as_str()));
            if has_open_conflict {
                continue;
            }
            if !crate::project_tasks::dependencies_satisfied(task, &snap.tasks) {
                continue;
            }
            {
                let mut active = lock(&self.inner.active_tasks);
                if !active.insert(task.id.clone()) {
                    continue;
                }
            }
            let runner = self.clone();
            let task = task.clone();
            tokio::spawn(async move {
                let project_id = task.project_id.clone();
                let task_id = task.id.clone();
                let completed = runner.run_queued(task).await;
                lock(&runner.inner.active_tasks).remove(&task_id);
                lock(&runner.inner.active_children).remove(&task_id);
                if completed {
                    runner.schedule_ready_in_project(&project_id);
                }
            });
        }
    }

    async fn run_queued(&self, task: ProjectTask) -> bool {
        let project = &task.project_id;
        let id = &task.id;
        let lease = if let Some(coord) = &self.inner.project_coordination {
            let provider = match &task.execution {
                ExecutionPlan::Single { implementer, .. }
                | ExecutionPlan::SingleWithReviewCouncil { implementer, .. } => Some(implementer),
                ExecutionPlan::MultiImplementationSharedReviewer { implementers, .. } => implementers.first(),
                ExecutionPlan::ImplementationReviewPairs { pairs, .. } => pairs.first().map(|p| &p.implementer),
            }.map(|m| format!("{:?}",m.harness).to_lowercase()).unwrap_or_else(||"unknown".into());
            match crate::room_runtime::Lease::acquire(coord, project, id, task.version, &provider).await {
                Ok(lease) => lease,
                Err(reason) => {
                    tracing::warn!(%project, %id, %reason, "shared dispatch deferred");
                    return false;
                }
            }
        } else { None };
        let Ok(Some(claimed)) = self.claim_version(project,id,Some(task.version)) else {
            if let Some(lease) = &lease {lease.release().await;}
            return false;
        };
        let generation = claimed.attempt_generation;
        let result = if let Some(grant) = &lease {
            tokio::select! {
                biased;
                lost = grant.maintain() => {
                    self.interrupt_task_children(id);
                    Err(EngineError::Other(lost.err().unwrap_or_else(||"grant lost".into())))
                }
                result = self.execute_task(claimed,Some(grant)) => result,
            }
        } else {
            self.execute_task(claimed,None).await
        };
        if let Err(err) = result {
            tracing::warn!(task = %id, error = %err, "task execution failed");
            let _ = self.mark_task_failed(project,id,generation,&err.to_string());
            if let Some(lease) = &lease {lease.release().await;}
        }
        true
    }

    /// Atomically re-verify eligibility and claim a queued task for execution.
    /// Only one concurrent caller can win the claim for a given queued task.
    pub fn claim_task_for_execution(
        &self,
        project_id: &str,
        task_id: &str,
    ) -> Result<Option<ProjectTask>, EngineError> {
        self.claim_version(project_id,task_id,None)
    }

    fn claim_version(&self, project_id: &str, task_id: &str, expected: Option<u64>) -> Result<Option<ProjectTask>,EngineError> {
        let now = now_ms();
        let local_device = self.inner.tasks.device_id().to_owned();
        self.inner.tasks.mutate_doc(project_id, |doc| {
            let snap = doc.snapshot();
            let Some(mut task) = snap.tasks.iter().find(|t| t.id == task_id).cloned() else {
                return Ok(None);
            };
            if task.status != TaskStatus::Queued
                || expected.is_some_and(|version| version != task.version)
                || task.removed_from_board_at.is_some()
                || task.stop_intent.is_some()
            {
                return Ok(None);
            }
            if !task.host_device_id.is_empty() && task.host_device_id != local_device {
                return Ok(None);
            }
            let open_conflicts: HashSet<&str> = snap
                .conflicts
                .iter()
                .filter(|c| matches!(c.status, zeron_proto::ConflictStatus::Open))
                .map(|c| c.id.as_str())
                .collect();
            if task
                .conflict_ids
                .iter()
                .any(|cid| open_conflicts.contains(cid.as_str()))
            {
                return Ok(None);
            }
            if !crate::project_tasks::dependencies_satisfied(&task, &snap.tasks) {
                return Ok(None);
            }
            task.host_device_id = local_device.clone();
            task.status = TaskStatus::InProgress;
            task.attempt_generation = task.attempt_generation.saturating_add(1);
            task.version = task.version.saturating_add(1);
            task.updated_at = now;
            doc.upsert_task(&task)?;
            Ok(Some(task))
        })
    }

    fn interrupt_task_children(&self, task_id: &str) {
        let children = lock(&self.inner.active_children)
            .get(task_id)
            .cloned()
            .unwrap_or_default();
        for chat_id in children {
            let _ = self
                .inner
                .doc_host
                .queue_command(&chat_id, SessionCommandPayload::Interrupt {});
        }
    }

    fn refresh_usage(&self, attempt: &mut AttemptRun) {
        if let Some(chat) = &attempt.child_chat_id {
            attempt.usage = self.inner.sessions.worker_usage(chat).or_else(|| attempt.usage.take());
        }
    }

    async fn execute_task(&self, mut task: ProjectTask, lease: Option<&crate::room_runtime::Lease>) -> Result<(), EngineError> {
        let project_id = task.project_id.clone();
        let task_id = task.id.clone();
        let claimed_generation = task.attempt_generation;
        let revision_parent = task.revision_request.as_ref().and_then(|request| {
            task.attempts.iter().find(|attempt| attempt.id == request.attempt_id).cloned()
        });
        let decisions = self.inner.tasks.decisions(&task, None)?;
        task.architectural_assumptions.extend(crate::task_context::assignment(decisions)?);
        let settings = self.inner.tasks.effective_settings(&project_id);
        let preferences = self.inner.tasks.settings().execution.effective_for(&project_id);
        let mut project_space = self.resolve_project_space(&project_id);
        let edges = crate::project_tasks::effective_dependency_edges(&task);
        let required: Vec<_> = edges.iter().filter(|edge|
            edge.kind == zeron_proto::DependencyKind::TargetRevision && edge.waiver.is_none()
        ).collect();
        if let Some(space) = project_space.as_mut()
            && self.inner.repos.is_repo(Path::new(&space.path)).await
        {
            space.named = settings.create_task_branches.unwrap_or(false);
            let root = Path::new(&space.path);
            let target = required.first().map(|e| e.required_target_ref.as_deref().or(task.target_ref.as_deref()).unwrap_or("main"))
                .or(task.target_ref.as_deref());
            let base = crate::task_git::tip(root, target).await?;
            let snap = self.inner.tasks.snapshot(&project_id)?;
            for edge in required {
                let prerequisite = snap.tasks.iter().find(|t| t.id == edge.prerequisite_task_id)
                    .ok_or_else(|| EngineError::Other("Missing prerequisite.".into()))?;
                let expected = edge.required_revision.as_ref().or(prerequisite.selected_candidate_revision.as_ref());
                let receipt = prerequisite.integration_receipts.iter().find(|r| r.verified
                    && Some(r.target_ref.as_str()) == target
                    && expected.is_none_or(|rev| rev == &r.candidate_revision))
                    .ok_or_else(|| EngineError::Other("Required revision changed. Inspect dependencies.".into()))?;
                crate::task_git::contains(root, &base, &receipt.candidate_revision).await?;
            }
            if let Some(parent) = revision_parent.as_ref().or_else(|| {
                task.attempts.iter().find(|a| a.superseded && Some(&a.id) == task.selected_attempt_id.as_ref())
            })
                && let (Some(revision),Some(original)) = (&parent.candidate_revision,&parent.base_revision)
            {
                if !task.declared_deps.is_empty() {
                    crate::task_git::contains(root,revision,&base).await?;
                }
                crate::task_git::contains(root,revision,original).await?;
                space.base=Some(revision.clone());
                space.capture_base=Some(original.clone());
            } else {
                space.base = Some(base);
            }
            if let Some(start) = &space.base {
                task.architectural_assumptions.push(format!("Checkout starts at {start}."));
            }
        } else if !required.is_empty() {
            return Err(EngineError::Other("A Git checkout is required for revision dependencies.".into()));
        }
        let project_root = project_space
            .as_ref()
            .map(|space| PathBuf::from(&space.path));
        let rules = self
            .inner
            .tasks
            .get_rules(&project_id, project_root.as_deref())?;

        if task.status != TaskStatus::InProgress {
            self.set_task_status(&project_id, &task_id, task.attempt_generation, TaskStatus::InProgress)?;
            task.status = TaskStatus::InProgress;
        }

        // A later edit to .zeron/project.toml cannot inject a command into an
        // already approved task, including one approved with no checks.
        let ci_commands = task.verification.commands.clone();

        let domain_key = task.domain.as_key();
        let impl_instructions = settings
            .implementer
            .domain_instructions
            .get(&domain_key)
            .map(String::as_str)
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(&settings.implementer.instructions);
        let rev_instructions = settings
            .reviewer
            .domain_instructions
            .get(&domain_key)
            .map(String::as_str)
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(&settings.reviewer.global_instructions);
        let output_rules_owned = collect_workflow_output_rules(
            &settings.completion_rule_text(zeron_proto::CompletionRuleTarget::Output),
            &task,
            &settings,
        );
        let output_rules = output_rules_owned.as_str();

        // Check for a resolved multi-stage SDLC pipeline (either snapshotted on the task or live in settings).
        let fallback_slot = match &task.execution {
            ExecutionPlan::Single { implementer, .. }
            | ExecutionPlan::SingleWithReviewCouncil { implementer, .. } => implementer.clone(),
            ExecutionPlan::MultiImplementationSharedReviewer { implementers, .. } => implementers
                .first()
                .cloned()
                .unwrap_or(ModelSlot {
                    harness: zeron_proto::HarnessId::Codex,
                    model: String::new(),
                    effort: None,
                    fast: None,
                    device_target: None,
                }),
            ExecutionPlan::ImplementationReviewPairs { pairs, .. } => pairs
                .first()
                .map(|p| p.implementer.clone())
                .unwrap_or(ModelSlot {
                    harness: zeron_proto::HarnessId::Codex,
                    model: String::new(),
                    effort: None,
                    fast: None,
                    device_target: None,
                }),
        };
        let has_approved_pipeline = task.sdlc_overrides.is_some() || !task.sdlc_stages.is_empty();
        let resolved_stages = if has_approved_pipeline {
            task.sdlc_stages.clone()
        } else {
            settings.resolve_pipeline_for(&task.domain, &fallback_slot, &ci_commands)
        };

        let mut active_tracks = expand_implementation_tracks(&task.sdlc_tracks, &resolved_stages);
        let has_git_base = project_space.as_ref().and_then(|s| s.base.as_ref()).is_some();
        let fallback_notice = fallback_non_git_tracks(&mut active_tracks, has_git_base);
        if let Some(notice) = fallback_notice {
            let _ = self.inner.tasks.mutate_doc(&project_id, |doc| {
                if let Some(mut t) = doc.get_task(&task_id) {
                    t.manager_note = Some(notice.to_owned());
                    t.version = t.version.saturating_add(1);
                    t.updated_at = now_ms();
                    doc.upsert_task(&t)?;
                }
                Ok(())
            });
            task.manager_note = Some(notice.to_owned());
        }

        let parallel = has_git_base && (active_tracks.len() > 1 || (active_tracks.is_empty()
            && !has_approved_pipeline && settings.sdlc_pipeline.is_empty()
            && match &task.execution {
                ExecutionPlan::MultiImplementationSharedReviewer { implementers, .. } => implementers.len() > 1,
                ExecutionPlan::ImplementationReviewPairs { pairs, .. } => pairs.len() > 1,
                _ => false,
            }));
        let multiple_work_stages = active_tracks.first().map_or(resolved_stages.as_slice(), |(_, track)| {
            if track.stages.is_empty() { &resolved_stages } else { &track.stages }
        }).iter().filter(|stage| stage.kind == SdlcStageKind::Work).take(2).count() > 1;
        let _checkout_writer = if let Some(space) = project_space.as_mut()
            && let Some(base) = &space.base
            && space.capture_base.is_none()
            && preferences.workspace == Some(zeron_proto::TaskWorkspace::CurrentCheckout)
            && !parallel && !multiple_work_stages
            && resolved_stages.iter().filter(|stage| stage.kind == SdlcStageKind::Work).count() <= 1
        {
            let chat = format!("task-run-{}", new_id());
            let writer = self.inner.sessions.reserve_task_checkout(&chat, &space.path)?;
            let root = Path::new(&space.path);
            if crate::task_git::tip(root, None).await? != *base
                || !crate::task_git::run(root, None, &["status", "--porcelain", "--untracked-files=all"]).await?.is_empty()
            {
                return Err(EngineError::Other("Use a clean checkout at the task's starting commit, or choose Isolated workspace.".into()));
            }
            space.checkout_chat = Some(chat);
            writer
        } else { None };

        let mut outcome = if let Some(parent) = &revision_parent {
            if project_space.as_ref().is_none_or(|space| space.capture_base.is_none()) {
                return Err(EngineError::Other("An isolated Git checkout is required to revise this implementation.".into()));
            }
            let track = active_tracks.iter()
                .find(|(id, run)| Some(*id) == parent.workflow_track_id && Some(run.id) == parent.pair_index)
                .map(|(_, track)| track);
            // The captured attempt's model takes precedence over the plan for this pass.
            let mut track = track.cloned().unwrap_or_else(|| {
                task.sdlc_tracks.iter().find(|track| Some(track.id) == parent.workflow_track_id)
                    .cloned().unwrap_or_default()
            });
            track.implementer = Some(parent.implementer.clone());
            track.implementers = vec![parent.implementer.clone()];
            track.implementer_council = false;
            if let Some(slot) = parent.pair_index { track.id = slot; }
            let mut outcome = self.run_sdlc_pipeline(
                &task, project_space.as_ref(), &rules, output_rules, &ci_commands,
                &parent.implementer, &resolved_stages, Some(&track), parent.workflow_track_id, true,
            ).await?;
            outcome.status = TaskStatus::NeedsHumanReview;
            outcome.integration_requested = false;
            outcome
        } else if !active_tracks.is_empty() {
            let require_worktree = has_git_base && active_tracks.len() > 1;
            let runs = active_tracks.iter().map(|(origin, track)| {
                let run = self.run_sdlc_pipeline(
                    &task, project_space.as_ref(), &rules, output_rules, &ci_commands,
                    &fallback_slot, &resolved_stages, Some(track), Some(*origin), require_worktree,
                );
                async move { (track.id, run.await) }
            });
            let mut outcomes = Vec::new();
            let mut errors = Vec::new();
            for (id, result) in join_all(runs).await {
                match result {
                    Ok(outcome) => outcomes.push(outcome),
                    Err(err) => errors.push((id, err.to_string())),
                }
            }
            if errors.is_empty() && outcomes.len() == 1 {
                outcomes.pop().expect("one pipeline outcome")
            } else {
                let snapshot = self.inner.tasks.snapshot(&project_id)?;
                let mut attempts = snapshot.tasks.into_iter().find(|candidate| candidate.id == task_id)
                    .map(|candidate| candidate.attempts).unwrap_or_default();
                for (id, error) in &errors {
                    if let Some(attempt) = attempts.iter_mut().find(|attempt| attempt.pair_index == Some(*id)) {
                        attempt.status = AttemptStatus::Failed;
                        attempt.error = Some(error.clone());
                    }
                }
                let status = if outcomes.iter().any(|outcome| !matches!(outcome.status, TaskStatus::Failed { .. })) {
                    TaskStatus::NeedsHumanReview
                } else {
                    TaskStatus::Failed {
                        reason: errors.first().map(|(_, error)| error.clone())
                            .unwrap_or_else(|| "All implementation tracks failed.".into()),
                    }
                };
                TopologyOutcome {
                    attempts, selected_attempt_id: None, status,
                    integration_requested: false,
                    summary: format!("{} implementation tracks finished for '{}'.", active_tracks.len(), task.title),
                }
            }
        } else if has_approved_pipeline || !settings.sdlc_pipeline.is_empty() {
            self.run_sdlc_pipeline(
                &task,
                project_space.as_ref(),
                &rules,
                output_rules,
                &ci_commands,
                &fallback_slot,
                &resolved_stages,
                None,
                None,
                false,
            )
            .await?
        } else {
            match task.execution.clone() {
                ExecutionPlan::Single {
                    implementer,
                    reviewer,
                } => {
                    self.run_single_topology(
                        &task,
                        project_space.as_ref(),
                        &rules,
                        impl_instructions,
                        output_rules,
                        rev_instructions,
                        &ci_commands,
                        &implementer,
                        reviewer.as_ref(),
                    )
                    .await?
                }
                ExecutionPlan::MultiImplementationSharedReviewer {
                    implementers,
                    shared_reviewer,
                    selection_mode,
                } => {
                    self.run_multi_impl_topology(
                        &task,
                        project_space.as_ref(),
                        &rules,
                        impl_instructions,
                        output_rules,
                        rev_instructions,
                        &ci_commands,
                        &implementers,
                        &shared_reviewer,
                        selection_mode,
                    )
                    .await?
                }
                ExecutionPlan::SingleWithReviewCouncil {
                    implementer,
                    council,
                    quorum,
                } => {
                    self.run_council_topology(
                        &task,
                        project_space.as_ref(),
                        &rules,
                        impl_instructions,
                        output_rules,
                        rev_instructions,
                        &ci_commands,
                        &implementer,
                        &council,
                        quorum,
                    )
                    .await?
                }
                ExecutionPlan::ImplementationReviewPairs {
                    pairs,
                    selection_mode,
                } => {
                    self.run_pairs_topology(
                        &task,
                        project_space.as_ref(),
                        &rules,
                        impl_instructions,
                        output_rules,
                        rev_instructions,
                        &ci_commands,
                        &pairs,
                        selection_mode,
                    )
                    .await?
                }
            }
        };

        for attempt in &mut outcome.attempts {
            self.refresh_usage(attempt);
            if attempt.status != AttemptStatus::Passed || attempt.generation != claimed_generation {
                continue;
            }
            if let (Some(path), Some(base)) = (&attempt.worktree_path, &attempt.base_revision) {
                match crate::task_git::capture(Path::new(path), base, &attempt.id, &task.expected_paths).await {
                    Ok((revision, diff)) => {
                        attempt.updated_at = now_ms();
                        attempt.candidate_revision = Some(revision);
                        attempt.diff_summary = Some(diff);
                    }
                    Err(error) => {
                        attempt.error = Some(error.to_string());
                        attempt.candidate_revision = None;
                    }
                }
            }
        }

        // Guard against late writes from obsolete generations, closures, pauses, or removals.
        if let Some(grant) = lease {
            grant.settle().await.map_err(EngineError::Other)?;
        }
        let wrote = self.apply_task_outcome(&project_id, &task_id, claimed_generation, &outcome)?;
        if !wrote {
            return Ok(());
        }
        let final_status = outcome.status.clone();

        self.notify_origin_chat(&task, &final_status, &outcome.summary)
            .await;

        if matches!(
            final_status,
            TaskStatus::NeedsHumanReview | TaskStatus::Failed { .. }
        ) {
            let title = format!("Task needs attention: {}", task.title);
            let _ = desktop_notify::post_for(
                &self.inner.data_dir,
                &self.inner.viewport_focus,
                "task-runner",
                &title,
                &outcome.summary,
                Some(&task.origin_chat_id),
            );
        }

        if final_status.is_terminal() {
            self.inner.tasks.emit_event(ProjectTaskEvent::TaskSettled {
                project_id,
                task_id,
            });
        }
        Ok(())
    }

    /// Persist a worker outcome only if the task is still owned by `claimed_generation`,
    /// not terminal, not paused/stopped, and not removed from the board.
    pub(crate) fn apply_task_outcome(
        &self,
        project_id: &str,
        task_id: &str,
        claimed_generation: u64,
        outcome: &TopologyOutcome,
    ) -> Result<bool, EngineError> {
        let now = now_ms();
        self.inner.tasks.mutate_doc(project_id, |doc| {
            let Some(mut latest) = doc.get_task(task_id) else {
                return Ok(false);
            };
            if latest.attempt_generation != claimed_generation
                || !latest.status.is_running()
                || latest.stop_intent.is_some()
                || latest.removed_from_board_at.is_some()
            {
                return Ok(false);
            }
            let revising = latest.revision_request.take().is_some();
            if !revising {
                latest.selected_attempt_id = None;
                latest.selected_candidate_revision = None;
                latest.integration_status = None;
                latest.pending_effects.retain(|e|!matches!(e,PendingEffect::IntegrationPending{..}));
            }
            latest.attempts.retain(|a| a.generation != claimed_generation);
            for old in &mut latest.attempts {
                if revising && !old.superseded {
                    old.generation = claimed_generation;
                    old.verified_version = None;
                } else {
                    old.superseded = true;
                }
            }
            latest.attempts.extend(outcome.attempts.iter().filter(|a| a.generation == claimed_generation).cloned());
            if outcome.integration_requested && let Some(sel_id) = &outcome.selected_attempt_id {
                if let Some(rev) = latest
                    .attempts
                    .iter()
                    .find(|a| &a.id == sel_id)
                    .and_then(|a| a.candidate_revision.clone())
                {
                    latest.selected_attempt_id = Some(sel_id.clone());
                    latest.selected_candidate_revision = Some(rev.clone());
                    {
                        let target_ref = latest
                            .target_ref
                            .as_deref()
                            .filter(|s| !s.trim().is_empty())
                            .unwrap_or("main")
                            .to_owned();
                        latest.integration_status = Some(IntegrationStatus::Requested);
                        latest
                            .pending_effects
                            .retain(|e| !matches!(e, PendingEffect::IntegrationPending { .. }));
                        latest.pending_effects.push(PendingEffect::IntegrationPending {
                            attempt_id: sel_id.clone(),
                            candidate_revision: rev,
                            target_ref,
                            requested_at: now,
                        });
                    }
                } else {
                    // Auto-integration requested without an immutable revision: keep awaiting review.
                    latest.integration_status = Some(IntegrationStatus::Requested);
                }
            }
            latest.status = if outcome.integration_requested {
                TaskStatus::NeedsHumanReview
            } else {
                outcome.status.clone()
            };
            latest.current_stage_id = None;
            latest.current_stage_name = None;
            latest.version = latest.version.saturating_add(1);
            latest.updated_at = now;
            doc.upsert_task(&latest)?;
            Ok(true)
        })
    }

    #[allow(clippy::too_many_arguments)]
    async fn run_sdlc_pipeline(
        &self,
        task: &ProjectTask,
        space: Option<&TaskSpace>,
        rules: &ProjectRules,
        output_rules: &str,
        fallback_ci: &[String],
        fallback_slot: &ModelSlot,
        stages: &[ResolvedSdlcStage],
        track: Option<&ProposalTrack>,
        workflow_track_id: Option<u32>,
        require_worktree: bool,
    ) -> Result<TopologyOutcome, EngineError> {
        let mut track_stages;
        let stages = if let Some(track) = track {
            track_stages = if track.stages.is_empty() { stages.to_vec() } else { track.stages.clone() };
            let implementation = implementation_stage(&track_stages).map(|stage| stage.id.clone());
            if let Some(stage) = track_stages.iter_mut().find(|stage| Some(&stage.id) == implementation.as_ref()) {
                if !track.implementers.is_empty() {
                    stage.models = track.implementers.clone();
                    stage.council = track.implementer_council;
                } else if (require_worktree || stage.models.len() <= 1)
                    && let Some(model) = &track.implementer
                {
                    stage.models = vec![model.clone()];
                    stage.council = false;
                }
            }
            for stage in &mut track_stages {
                let failure = match track.processes.get(&stage.id) {
                    Some(TrackProcess::Check { failure, .. }) if stage.kind == SdlcStageKind::Check => failure,
                    Some(TrackProcess::Review { reviewers, instructions, council, quorum, failure }) if stage.kind == SdlcStageKind::Review => {
                        stage.models.clone_from(reviewers);
                        stage.instructions.clone_from(instructions);
                        stage.council = council.unwrap_or(reviewers.len() > 1);
                        stage.quorum = *quorum;
                        failure
                    }
                    _ => continue,
                };
                stage.loop_target.clone_from(&failure.target);
                stage.max_iterations = failure.max_iterations;
            }
            track_stages.as_slice()
        } else {
            stages
        };
        let stages = if let Some(request) = &task.revision_request {
            let start = stages.iter().position(|stage| stage.id == request.stage_id)
                .ok_or_else(|| EngineError::Other("The requested stage is unavailable.".into()))?;
            &stages[start..]
        } else {
            stages
        };
        let implementation = implementation_stage(stages);
        let initial_slot = implementation
            .and_then(|s| s.models.first())
            .unwrap_or(fallback_slot);
        let mut label = if initial_slot.model.is_empty() {
            initial_slot.harness.as_str().to_owned()
        } else {
            initial_slot.model.clone()
        };
        if task.revision_request.is_some() { label.push_str(" · revised"); }
        let mut attempt = self
            .init_attempt_in_workspace(
                task, &label, track.map(|track| track.id), initial_slot, space, require_worktree,
            )
            .await?;
        attempt.workflow_track_id = workflow_track_id;
        self.persist_attempt(&task.project_id, &task.id, &attempt)?;

        let mut last_work_stage: Option<&ResolvedSdlcStage> = None;

        let mut index = 0;
        let mut loops_remaining: Vec<_> = stages.iter().map(|stage| stage.max_iterations).collect();
        let mut feedback = task.revision_request.as_ref().map(|request| request.instructions.clone());
        'pipeline: while let Some(stage) = stages.get(index) {
            let loop_target = stage.loop_target.as_ref()
                .and_then(|id| stages[..index].iter().position(|candidate| &candidate.id == id));
            self.set_current_stage(&task.project_id, &task.id, task.attempt_generation, Some(&stage.id), Some(&stage.name))?;
            attempt.active_stage_id = Some(stage.id.clone());

            match stage.kind {
                SdlcStageKind::Work => {
                    let slot = stage.models.first().unwrap_or(fallback_slot);
                    self.set_task_status(&task.project_id, &task.id, task.attempt_generation, TaskStatus::InProgress)?;
                    let mut prompt = build_stage_work_prompt(task, stage, output_rules, feedback.take().as_deref());
                    if stage.council && stage.models.len() > 1 {
                        let cwd = attempt.worktree_path.as_deref().map(Path::new)
                            .ok_or_else(|| EngineError::Other("Parallel stage needs an isolated workspace.".into()))?;
                        let planning_prompt = format!(
                            "Independently inspect the repository and propose a plan for this stage. \
                             Return implementation guidance without editing files.\n\n{prompt}"
                        );
                        let plans = join_all(stage.models.iter().map(|model| {
                            task_review::run_ephemeral_prompt(&self.inner.registry, model, &planning_prompt, cwd)
                        })).await;
                        for plan in plans.into_iter().flatten() {
                            prompt.push_str("\n\nIndependent implementation proposal:\n");
                            prompt.push_str(&plan);
                        }
                    }
                    attempt = self
                        .run_work_stage_turn(task, attempt, stage, slot, &prompt, implementation == Some(stage))
                        .await?;
                    self.persist_attempt(&task.project_id, &task.id, &attempt)?;
                    if attempt.status == AttemptStatus::Failed {
                        return Ok(TopologyOutcome {
                            attempts: vec![attempt.clone()],
                            selected_attempt_id: None,
                            status: TaskStatus::Failed {
                                reason: attempt.error.unwrap_or_else(|| {
                                    format!("Stage '{}' failed", stage.name)
                                }),
                            },
                            integration_requested: false,
                            summary: format!(
                                "Task '{}' failed during stage '{}'.",
                                task.title, stage.name
                            ),
                        });
                    }
                    last_work_stage = Some(stage);
                    if let Some(target) = loop_target.filter(|_| loops_remaining[index] > 0) {
                        loops_remaining[index] -= 1;
                        index = target;
                        continue 'pipeline;
                    }
                }
                SdlcStageKind::Check => {
                    let steps = track.and_then(|track| match track.processes.get(&stage.id) {
                        Some(TrackProcess::Check { steps, .. }) => Some(steps.as_slice()),
                        _ => None,
                    });
                    let cmds = if !stage.commands.is_empty() {
                        &stage.commands[..]
                    } else {
                        fallback_ci
                    };
                    let use_model = !stage.models.is_empty()
                        || (!stage.instructions.trim().is_empty()
                            && stage.instructions != "Deterministic build, lint, and test verification.");
                    if steps.is_none() && cmds.is_empty() && !use_model {
                        index += 1;
                        continue;
                    }
                    let cwd = attempt
                        .worktree_path
                        .clone()
                        .unwrap_or_else(|| std::env::temp_dir().to_string_lossy().into_owned());
                    let max_retries = if stage.loop_target.is_some() { 0 } else { stage.max_iterations };
                    let mut passed = false;
                    let mut last_failure = String::new();

                    for ci_try in 0..=max_retries {
                        attempt.active_stage_id = Some(stage.id.clone());
                        self.set_task_status(&task.project_id, &task.id, task.attempt_generation, TaskStatus::VerifyingCi)?;
                        attempt.status = AttemptStatus::VerifyingCi;
                        self.persist_attempt(&task.project_id, &task.id, &attempt)?;

                        let ci_out = if let Some(steps) = steps {
                            self.run_track_checks(task, &mut attempt, stage, steps, rules, Path::new(&cwd), ci_try.saturating_add(1)).await?
                        } else {
                            ci_gate::run_ci_gate(Path::new(&cwd), cmds).await
                        };
                        attempt.stage_traces.entry(stage.id.clone()).or_default()
                            .checks.extend(ci_out.results.iter().cloned());
                        attempt.ci_results.extend(ci_out.results);
                        last_failure = ci_out.failure_summary;
                        let mut all_passed = ci_out.all_passed;
                        if all_passed && use_model && steps.is_none() {
                            let diff_text = self.read_attempt_diff(&attempt).await;
                            let instructions = format!(
                                "Verify stage '{}'. Carry out these verification instructions and report any failures.\n{}",
                                stage.name, stage.instructions
                            );
                            let slots = if stage.models.is_empty() {
                                std::slice::from_ref(fallback_slot)
                            } else if stage.council {
                                &stage.models
                            } else {
                                &stage.models[..1]
                            };
                            let verdicts = self.run_stage_review(
                                task, &mut attempt, stage, slots, &instructions, rules, &diff_text,
                                ci_try.saturating_add(1), &cwd,
                            ).await?;
                            let evaluation = task_review::aggregate_council(verdicts, stage.quorum);
                            all_passed = evaluation.approved;
                            last_failure = evaluation.merged_change_request;
                            attempt.review_verdicts.extend(evaluation.verdicts);
                        }
                        if all_passed {
                            passed = true;
                            break;
                        }
                        attempt.ci_retries = attempt.ci_retries.saturating_add(1);
                        if let Some(target) = loop_target.filter(|_| loops_remaining[index] > 0) {
                            loops_remaining[index] -= 1;
                            feedback = Some(last_failure);
                            index = target;
                            self.persist_attempt(&task.project_id, &task.id, &attempt)?;
                            continue 'pipeline;
                        }
                        if ci_try == max_retries {
                            break;
                        }
                        let Some(work_stage) = last_work_stage else {
                            break;
                        };
                        let fix_slot = work_stage.models.first().unwrap_or(fallback_slot);
                        let fix_prompt = format!(
                            "Stage '{}' check failed. Fix all failures and re-verify.\n\n{}",
                            stage.name, last_failure
                        );
                        self.set_task_status(&task.project_id, &task.id, task.attempt_generation, TaskStatus::InProgress)?;
                        attempt = self
                            .run_work_stage_turn(task, attempt, work_stage, fix_slot, &fix_prompt, implementation == Some(work_stage))
                            .await?;
                        self.persist_attempt(&task.project_id, &task.id, &attempt)?;
                        if attempt.status == AttemptStatus::Failed {
                            break;
                        }
                    }

                    if !passed {
                        attempt.status = AttemptStatus::Failed;
                        attempt.error = Some(format!(
                            "Stage '{}' check failed:\n{}",
                            stage.name, last_failure
                        ));
                        self.persist_attempt(&task.project_id, &task.id, &attempt)?;
                        return Ok(TopologyOutcome {
                            attempts: vec![attempt],
                            selected_attempt_id: None,
                            status: TaskStatus::Failed {
                                reason: format!("Stage '{}' check failed", stage.name),
                            },
                            integration_requested: false,
                            summary: format!(
                                "Task '{}' failed deterministic check '{}'.",
                                task.title, stage.name
                            ),
                        });
                    }
                }
                SdlcStageKind::Review => {
                    if stage.models.is_empty() {
                        index += 1;
                        continue;
                    }
                    let max_iters = if stage.loop_target.is_some() { 1 } else { stage.max_iterations.max(1) };
                    for iter in 1..=max_iters {
                        attempt.active_stage_id = Some(stage.id.clone());
                        attempt.review_iteration = iter;
                        self.set_task_status(&task.project_id, &task.id, task.attempt_generation, TaskStatus::InReview)?;
                        attempt.status = AttemptStatus::InReview;
                        self.persist_attempt(&task.project_id, &task.id, &attempt)?;

                        let diff_text = self.read_attempt_diff(&attempt).await;
                        let cwd = attempt.worktree_path.clone()
                            .unwrap_or_else(|| std::env::temp_dir().to_string_lossy().into_owned());
                        let rev_instr = format!("Stage: {}\n{}", stage.name, stage.instructions);
                        let verdicts = match self.run_stage_review(
                            task, &mut attempt, stage, &stage.models, &rev_instr, rules, &diff_text, iter, &cwd,
                        ).await {
                            Ok(verdicts) => verdicts,
                            Err(error) => {
                                tracing::warn!(task = %task.id, stage = %stage.id, %error, "Agent feedback did not finish");
                                break;
                            }
                        };
                        let quorum = if stage.council {
                            stage.quorum
                        } else {
                            CouncilQuorum::Unanimous
                        };
                        let eval = task_review::aggregate_council(verdicts, quorum);
                        attempt.review_verdicts.extend(eval.verdicts);
                        self.persist_attempt(&task.project_id, &task.id, &attempt)?;

                        if eval.approved {
                            break;
                        }
                        if let Some(target) = loop_target.filter(|_| loops_remaining[index] > 0) {
                            loops_remaining[index] -= 1;
                            feedback = Some(eval.merged_change_request);
                            index = target;
                            continue 'pipeline;
                        }
                        if iter == max_iters {
                            break;
                        }
                        let Some(work_stage) = last_work_stage else {
                            break;
                        };
                        let rework_slot = work_stage.models.first().unwrap_or(fallback_slot);
                        let rework_prompt = build_stage_work_prompt(
                            task,
                            work_stage,
                            output_rules,
                            Some(&eval.merged_change_request),
                        );
                        self.set_task_status(&task.project_id, &task.id, task.attempt_generation, TaskStatus::InProgress)?;
                        attempt = self
                            .run_work_stage_turn(task, attempt, work_stage, rework_slot, &rework_prompt, implementation == Some(work_stage))
                            .await?;
                        self.persist_attempt(&task.project_id, &task.id, &attempt)?;
                        if attempt.status == AttemptStatus::Failed {
                            return Ok(TopologyOutcome {
                                attempts: vec![attempt],
                                selected_attempt_id: None,
                                status: TaskStatus::Failed {
                                    reason: format!(
                                        "Rework during '{}' failed",
                                        stage.name
                                    ),
                                },
                                integration_requested: false,
                                summary: format!(
                                    "Task '{}' failed while addressing '{}' feedback.",
                                    task.title, stage.name
                                ),
                            });
                        }
                    }

                }
            }
            index += 1;
        }

        attempt.status = AttemptStatus::Passed;
        attempt.active_stage_id = None;
        self.persist_attempt(&task.project_id, &task.id, &attempt)?;
        Ok(TopologyOutcome {
            attempts: vec![attempt.clone()],
            selected_attempt_id: Some(attempt.id),
            status: TaskStatus::NeedsHumanReview,
            integration_requested: task.auto_merge,
            summary: format!(
                "Task '{}' completed all {} SDLC stages.",
                task.title,
                stages.len()
            ),
        })
    }

    async fn run_track_checks(
        &self,
        task: &ProjectTask,
        attempt: &mut AttemptRun,
        stage: &ResolvedSdlcStage,
        steps: &[TrackCheckStep],
        rules: &ProjectRules,
        cwd: &Path,
        iteration: u8,
    ) -> Result<ci_gate::CiGateOutcome, EngineError> {
        let mut outcome = ci_gate::CiGateOutcome {
            all_passed: true,
            results: Vec::new(),
            failure_summary: String::new(),
        };
        for step in steps {
            match step {
                TrackCheckStep::Command { command } => {
                    let check = ci_gate::run_ci_gate(cwd, std::slice::from_ref(command)).await;
                    outcome.results.extend(check.results);
                    outcome.all_passed = check.all_passed;
                    outcome.failure_summary = check.failure_summary;
                }
                TrackCheckStep::Model { model, instructions } => {
                    let diff = self.read_attempt_diff(attempt).await;
                    let verdicts = self.run_stage_review(
                        task, attempt, stage, std::slice::from_ref(model), instructions, rules, &diff,
                        iteration, &cwd.to_string_lossy(),
                    ).await?;
                    let evaluation = task_review::aggregate_council(verdicts, CouncilQuorum::Unanimous);
                    outcome.all_passed = evaluation.approved;
                    outcome.failure_summary = evaluation.merged_change_request;
                    attempt.review_verdicts.extend(evaluation.verdicts);
                }
            }
            if !outcome.all_passed {
                break;
            }
        }
        Ok(outcome)
    }

    fn create_stage_chat(
        &self, task: &ProjectTask, slot: &ModelSlot, cwd: &str, sandbox: SandboxLevel, access: AccessMode,
    ) -> Result<String, EngineError> {
        let chat = if sandbox == SandboxLevel::ReadOnly {
            format!("task-run-review-{}", new_id())
        } else {
            format!("task-run-{}", new_id())
        };
        let space = self.resolve_project_space(&task.project_id);
        let parent = (!matches!(task.origin_chat_id.as_str(), "standalone" | "manual" | ""))
            .then(|| task.origin_chat_id.clone());
        self.inner.workspace.create_chat_hosted(
            &chat, space.as_ref().map(|space| space.id.as_str()), Some(self.inner.tasks.device_id()),
            None, Some(ChatConfig {
                harness: slot.harness,
                model: (!slot.model.is_empty()).then(|| slot.model.clone()),
                reasoning: slot.effort.as_deref().and_then(task_review::parse_reasoning),
                model_options: Default::default(),
                sandbox, access, plan: false,
            }), Some(cwd.to_owned()), parent, Some(ChildKind::Subagent),
        )?;
        lock(&self.inner.active_children).entry(task.id.clone()).or_default().push(chat.clone());
        Ok(chat)
    }

    async fn run_stage_review(
        &self, task: &ProjectTask, attempt: &mut AttemptRun, stage: &ResolvedSdlcStage,
        models: &[ModelSlot], instructions: &str, rules: &ProjectRules, diff: &str,
        iteration: u8, cwd: &str,
    ) -> Result<Vec<zeron_proto::ReviewVerdict>, EngineError> {
        let prompt = task_review::build_single_review_prompt(
            instructions, rules, task, diff, &attempt.ci_results,
        );
        let mut agents = Vec::with_capacity(models.len());
        for model in models {
            let chat_id = self.create_stage_chat(task, model, cwd, SandboxLevel::ReadOnly, AccessMode::Supervised)?;
            agents.push(StageAgent { chat_id, model: model.clone() });
        }
        attempt.stage_traces.entry(stage.id.clone()).or_default().agents.extend(agents.iter().cloned());
        self.persist_attempt(&task.project_id, &task.id, attempt)?;
        join_all(agents.iter().map(|agent| async {
            let message_id = format!("msg-{}", new_id());
            let doc = self.inner.doc_host.open(&agent.chat_id)?;
            let request = RunRequest {
                mcp: None,
                prompt: prompt.clone(),
                harness: Some(agent.model.harness),
                model: (!agent.model.model.is_empty()).then(|| agent.model.model.clone()),
                reasoning: agent.model.effort.as_deref().and_then(task_review::parse_reasoning),
                model_options: Default::default(),
                cwd: cwd.to_owned(),
                sandbox: SandboxLevel::ReadOnly,
                auto_approve: false,
                access: AccessMode::Supervised,
                plan: false,
                code_mode: false,
                zeron_mcp_only: false,
                attachments: Vec::new(),
                resume: None,
                worktree: None,
                env: Default::default(),
                extra_mcp: Vec::new(),
            };
            let started = now_ms();
            self.inner.doc_host.queue_command(&agent.chat_id, SessionCommandPayload::Run {
                request, message_id: message_id.clone(),
            })?;
            let mut sessions = self.inner.sessions.watch_sessions();
            let outcome = tokio::time::timeout(CHILD_SETTLE_TIMEOUT, sessions.wait_for(|rows| {
                rows.iter().any(|row| row.chat_id == agent.chat_id && row.status != SessionStatus::Working
                    && row.last_turn_outcome.as_ref().is_some_and(|o| o.finished_at.timestamp_millis() >= started))
            })).await;
            let completed = matches!(outcome, Ok(Ok(rows)) if rows.iter().any(|row| row.chat_id == agent.chat_id
                && row.last_turn_outcome.as_ref().is_some_and(|o| o.status == DoneStatus::Completed)));
            if !completed {
                let _ = self.inner.doc_host.queue_command(&agent.chat_id, SessionCommandPayload::Interrupt {});
                return Err(EngineError::Other(format!("Stage '{}' agent did not complete.", stage.name)));
            }
            let messages = doc.watch_messages();
            let messages = messages.borrow();
            let raw = messages.entries.iter().skip_while(|row| row.id != message_id).skip(1)
                .take_while(|row| row.role != MessageRole::User)
                .filter(|row| row.role == MessageRole::Assistant)
                .flat_map(|row| row.parts.iter().filter_map(|part| match part {
                    MessagePart::Text { text, .. } => Some(text.as_str()),
                    _ => None,
                })).collect::<Vec<_>>().join("\n");
            Ok(task_review::parse_review_verdict(&agent.model, &raw, iteration))
        })).await.into_iter().collect()
    }

    async fn run_work_stage_turn(
        &self,
        task: &ProjectTask,
        mut attempt: AttemptRun,
        stage: &ResolvedSdlcStage,
        slot: &ModelSlot,
        prompt: &str,
        primary: bool,
    ) -> Result<AttemptRun, EngineError> {
        let cwd = attempt
            .worktree_path
            .clone()
            .unwrap_or_else(|| std::env::temp_dir().to_string_lossy().into_owned());
        let access = self.implementer_access(&task.project_id, slot.harness)?;
        let chat_id = if let Some(agent) = attempt.stage_traces.get(&stage.id).and_then(|trace| trace.agents.first()) {
            agent.chat_id.clone()
        } else {
            let chat_id = if primary {
                attempt.child_chat_id.clone()
                    .ok_or_else(|| EngineError::Other("attempt missing child_chat_id".into()))?
            } else {
                self.create_stage_chat(task, slot, &cwd, SandboxLevel::WorkspaceWrite, access)?
            };
            attempt.stage_traces.entry(stage.id.clone()).or_default().agents.push(StageAgent {
                chat_id: chat_id.clone(), model: slot.clone(),
            });
            chat_id
        };

        attempt.status = AttemptStatus::Running;
        attempt.active_stage_id = Some(stage.id.clone());
        attempt.updated_at = now_ms();
        self.persist_attempt(&task.project_id, &task.id, &attempt)?;

        let msg_id = format!("msg-{}", new_id());
        let request = RunRequest {
            mcp: None,
            prompt: prompt.to_owned(),
            harness: Some(slot.harness),
            model: (!slot.model.is_empty()).then(|| slot.model.clone()),
            reasoning: slot.effort.as_deref().and_then(task_review::parse_reasoning),
            model_options: serde_json::Map::new(),
            cwd: cwd.clone(),
            sandbox: SandboxLevel::WorkspaceWrite,
            auto_approve: access.is_full_access(),
            access,
            plan: false,
            code_mode: false,
            zeron_mcp_only: false,
            attachments: Vec::new(),
            resume: None,
            worktree: None,
            env: Default::default(),
            extra_mcp: Vec::new(),
        };
        self.inner.doc_host.queue_command(
            &chat_id,
            SessionCommandPayload::Run {
                request,
                message_id: msg_id,
            },
        )?;

        let settled = self
            .wait_for_child_turn(&task.project_id, &task.id, task.attempt_generation, &chat_id, Path::new(&cwd))
            .await?;
        if !settled {
            attempt.status = AttemptStatus::Failed;
            attempt.error = Some("SDLC stage run failed or timed out".into());
            return Ok(attempt);
        }

        if let Ok(diff) = capture_diff(&self.inner.repos, Path::new(&cwd)).await {
            attempt.diff_summary = Some(format!(
                "{} files changed (+{} -{})",
                diff.files.len(),
                diff.additions,
                diff.deletions
            ));
            let paths: Vec<String> = diff.files.iter().map(|f| f.path.clone()).collect();
            self.record_touched_paths(&task.project_id, &task.id, task.attempt_generation, &paths);
        }

        attempt.status = AttemptStatus::Passed;
        Ok(attempt)
    }

    fn set_current_stage(
        &self,
        project_id: &str,
        task_id: &str, generation: u64,
        stage_id: Option<&str>,
        stage_name: Option<&str>,
    ) -> Result<(), EngineError> {
        self.inner.tasks.mutate_doc(project_id, |doc| {
            let task = doc.get_task(task_id).ok_or_else(|| EngineError::Other("Task removed.".into()))?;
            if !task.status.is_running() || task.stop_intent.is_some()
                || task.attempt_generation != generation
            {
                return Err(EngineError::Other("This attempt is no longer active.".into()));
            }
            {
                let mut task = task;
                task.current_stage_id = stage_id.map(str::to_owned);
                task.current_stage_name = stage_name.map(str::to_owned);
                task.updated_at = now_ms();
                doc.upsert_task(&task)?;
            }
            Ok(())
        })
    }

    #[allow(clippy::too_many_arguments)]
    async fn run_single_topology(
        &self,
        task: &ProjectTask,
        space: Option<&TaskSpace>,
        rules: &ProjectRules,
        impl_instructions: &str,
        output_rules: &str,
        reviewer_instructions: &str,
        ci_commands: &[String],
        implementer: &ModelSlot,
        reviewer: Option<&ModelSlot>,
    ) -> Result<TopologyOutcome, EngineError> {
        let mut attempt = self.init_attempt(task, "Implementer", None, implementer, space).await?;
        self.persist_attempt(&task.project_id, &task.id, &attempt)?;

        let mut feedback: Option<String> = None;
        let max_review = if reviewer.is_some() {
            task.verification.max_review_iterations.max(1)
        } else {
            1
        };

        for iter in 1..=max_review {
            attempt.review_iteration = iter;
            attempt = self
                .run_implementer_and_ci(
                    task,
                    attempt,
                    ci_commands,
                    impl_instructions,
                    output_rules,
                    feedback.as_deref(),
                )
                .await?;
            self.persist_attempt(&task.project_id, &task.id, &attempt)?;

            if attempt.status == AttemptStatus::Failed {
                return Ok(TopologyOutcome {
                    attempts: vec![attempt.clone()],
                    selected_attempt_id: None,
                    status: TaskStatus::Failed {
                        reason: attempt
                            .error
                            .unwrap_or_else(|| "Implementation or CI gate failed".into()),
                    },
                    integration_requested: false,
                    summary: format!("Task '{}' failed during implementation/CI.", task.title),
                });
            }

            let Some(rev_slot) = reviewer else {
                attempt.status = AttemptStatus::Passed;
                return Ok(TopologyOutcome {
                    attempts: vec![attempt.clone()],
                    selected_attempt_id: Some(attempt.id.clone()),
                    status: TaskStatus::NeedsHumanReview,
                    integration_requested: task.auto_merge,
                    summary: format!("Task '{}' passed CI and is ready.", task.title),
                });
            };

            self.set_task_status(&task.project_id, &task.id, task.attempt_generation, TaskStatus::InReview)?;
            attempt.status = AttemptStatus::InReview;
            self.persist_attempt(&task.project_id, &task.id, &attempt)?;

            let diff_text = self.read_attempt_diff(&attempt).await;
            let work_dir = attempt
                .worktree_path
                .as_deref()
                .map(PathBuf::from)
                .unwrap_or_else(|| std::env::temp_dir());
            let verdict = task_review::review_attempt(
                &self.inner.registry,
                rev_slot,
                reviewer_instructions,
                rules,
                task,
                &diff_text,
                &attempt.ci_results,
                iter,
                &work_dir,
            )
            .await?;

            let approved = verdict.verdict == ReviewVerdictKind::Approve;
            let eval = task_review::aggregate_council(vec![verdict.clone()], CouncilQuorum::Unanimous);
            attempt.review_verdicts.push(verdict);
            self.persist_attempt(&task.project_id, &task.id, &attempt)?;

            if approved {
                attempt.status = AttemptStatus::Passed;
                return Ok(TopologyOutcome {
                    attempts: vec![attempt.clone()],
                    selected_attempt_id: Some(attempt.id.clone()),
                    status: TaskStatus::NeedsHumanReview,
                    integration_requested: task.auto_merge,
                    summary: format!("Task '{}' approved by reviewer on iter {iter}.", task.title),
                });
            }

            feedback = Some(eval.merged_change_request);
        }

        attempt.status = AttemptStatus::Failed;
        Ok(TopologyOutcome {
            attempts: vec![attempt],
            selected_attempt_id: None,
            status: TaskStatus::NeedsHumanReview,
            integration_requested: false,
            summary: format!(
                "Task '{}' reached max review iterations ({max_review}) and needs human review.",
                task.title
            ),
        })
    }

    #[allow(clippy::too_many_arguments)]
    async fn run_multi_impl_topology(
        &self,
        task: &ProjectTask,
        space: Option<&TaskSpace>,
        rules: &ProjectRules,
        impl_instructions: &str,
        output_rules: &str,
        reviewer_instructions: &str,
        ci_commands: &[String],
        implementers: &[ModelSlot],
        shared_reviewer: &ModelSlot,
        selection_mode: SelectionMode,
    ) -> Result<TopologyOutcome, EngineError> {
        let futs = implementers.iter().enumerate().map(|(idx, slot)| {
            let runner = self.clone();
            let label = format!("Impl {} ({:?})", idx + 1, slot.harness);
            async move {
                let attempt = runner.init_attempt_in_workspace(task, &label, Some(idx as u32 + 1), slot, space, implementers.len() > 1).await?;
                runner
                    .run_implementer_and_ci(task, attempt, ci_commands, impl_instructions, output_rules, None)
                    .await
            }
        });

        let results = join_all(futs).await;
        let mut attempts = Vec::new();
        for res in results {
            match res {
                Ok(a) => attempts.push(a),
                Err(err) => tracing::warn!(error = %err, "multi-impl candidate errored"),
            }
        }
        if attempts.is_empty() {
            return Ok(TopologyOutcome {
                attempts,
                selected_attempt_id: None,
                status: TaskStatus::Failed {
                    reason: "All implementation attempts failed to initialize".into(),
                },
                integration_requested: false,
                summary: format!("All implementations for '{}' failed.", task.title),
            });
        }

        self.set_task_status(&task.project_id, &task.id, task.attempt_generation, TaskStatus::InReview)?;
        let mut diffs = Vec::with_capacity(attempts.len());
        for a in &attempts {
            diffs.push(self.read_attempt_diff(a).await);
        }
        let pairs: Vec<(&AttemptRun, String)> = attempts.iter().zip(diffs.into_iter()).collect();
        let work_dir = attempts
            .first()
            .and_then(|a| a.worktree_path.as_deref())
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);

        let comparison = task_review::review_multi_attempts(
            &self.inner.registry,
            shared_reviewer,
            reviewer_instructions,
            rules,
            task,
            &pairs,
            &work_dir,
        )
        .await?;

        let winner_id = comparison.recommended_attempt_id.clone();
        for entry in &comparison.verdicts {
            if let Some(a) = attempts.iter_mut().find(|a| a.id == entry.attempt_id) {
                a.review_verdicts.push(zeron_proto::ReviewVerdict {
                    reviewer: shared_reviewer.clone(),
                    verdict: if entry.verdict.eq_ignore_ascii_case("approve") {
                        ReviewVerdictKind::Approve
                    } else {
                        ReviewVerdictKind::RequestChanges
                    },
                    summary: entry.summary.clone(),
                    blocking_issues: Vec::new(),
                    non_blocking_notes: Vec::new(),
                    iteration: 1,
                    created_at: now_ms(),
                });
                if winner_id.as_deref() == Some(&a.id) {
                    a.status = AttemptStatus::Passed;
                }
            }
        }

        let integration_requested = task.auto_merge
            && matches!(
                selection_mode,
                SelectionMode::ReviewerPicksBest | SelectionMode::SynthesizeBest
            )
            && winner_id.is_some();

        Ok(TopologyOutcome {
            attempts,
            selected_attempt_id: winner_id,
            status: TaskStatus::NeedsHumanReview,
            integration_requested,
            summary: comparison.summary,
        })
    }

    #[allow(clippy::too_many_arguments)]
    async fn run_council_topology(
        &self,
        task: &ProjectTask,
        space: Option<&TaskSpace>,
        rules: &ProjectRules,
        impl_instructions: &str,
        output_rules: &str,
        reviewer_instructions: &str,
        ci_commands: &[String],
        implementer: &ModelSlot,
        council: &[ModelSlot],
        quorum: CouncilQuorum,
    ) -> Result<TopologyOutcome, EngineError> {
        let mut attempt = self
            .init_attempt(task, "Implementer (Council)", None, implementer, space)
            .await?;
        let mut feedback: Option<String> = None;
        let max_review = task.verification.max_review_iterations.max(1);

        for iter in 1..=max_review {
            attempt.review_iteration = iter;
            attempt = self
                .run_implementer_and_ci(
                    task,
                    attempt,
                    ci_commands,
                    impl_instructions,
                    output_rules,
                    feedback.as_deref(),
                )
                .await?;
            self.persist_attempt(&task.project_id, &task.id, &attempt)?;

            if attempt.status == AttemptStatus::Failed {
                return Ok(TopologyOutcome {
                    attempts: vec![attempt],
                    selected_attempt_id: None,
                    status: TaskStatus::Failed {
                        reason: "CI gate failed before council review".into(),
                    },
                    integration_requested: false,
                    summary: format!("Task '{}' failed CI before council review.", task.title),
                });
            }

            self.set_task_status(&task.project_id, &task.id, task.attempt_generation, TaskStatus::InReview)?;
            let diff_text = self.read_attempt_diff(&attempt).await;
            let work_dir = attempt
                .worktree_path
                .as_deref()
                .map(PathBuf::from)
                .unwrap_or_else(std::env::temp_dir);

            let rev_futs = council.iter().map(|slot| {
                task_review::review_attempt(
                    &self.inner.registry,
                    slot,
                    reviewer_instructions,
                    rules,
                    task,
                    &diff_text,
                    &attempt.ci_results,
                    iter,
                    &work_dir,
                )
            });
            let mut verdicts = Vec::new();
            for res in join_all(rev_futs).await {
                verdicts.push(res?);
            }
            if verdicts.is_empty() {
                return Err(EngineError::Other("The review council has no reviewers.".into()));
            }
            let eval = task_review::aggregate_council(verdicts, quorum);
            attempt.review_verdicts.extend(eval.verdicts);
            self.persist_attempt(&task.project_id, &task.id, &attempt)?;

            if eval.approved {
                attempt.status = AttemptStatus::Passed;
                return Ok(TopologyOutcome {
                    attempts: vec![attempt.clone()],
                    selected_attempt_id: Some(attempt.id.clone()),
                    status: TaskStatus::NeedsHumanReview,
                    integration_requested: task.auto_merge,
                    summary: format!("Task '{}' passed Review Council ({quorum:?}).", task.title),
                });
            }
            feedback = Some(eval.merged_change_request);
        }

        attempt.status = AttemptStatus::Failed;
        Ok(TopologyOutcome {
            attempts: vec![attempt],
            selected_attempt_id: None,
            status: TaskStatus::NeedsHumanReview,
            integration_requested: false,
            summary: format!("Task '{}' did not achieve council quorum within {max_review} iterations.", task.title),
        })
    }

    #[allow(clippy::too_many_arguments)]
    async fn run_pairs_topology(
        &self,
        task: &ProjectTask,
        space: Option<&TaskSpace>,
        rules: &ProjectRules,
        impl_instructions: &str,
        output_rules: &str,
        reviewer_instructions: &str,
        ci_commands: &[String],
        pairs: &[zeron_proto::ImplReviewPair],
        selection_mode: SelectionMode,
    ) -> Result<TopologyOutcome, EngineError> {
        let futs = pairs.iter().map(|pair| {
            let runner = self.clone();
            async move {
                let label = format!("Pair {}", pair.index);
                let mut attempt = runner
                    .init_attempt_in_workspace(task, &label, Some(pair.index), &pair.implementer, space, pairs.len() > 1)
                    .await?;
                let mut feedback: Option<String> = None;
                let max_review = task.verification.max_review_iterations.max(1);
                for iter in 1..=max_review {
                    attempt.review_iteration = iter;
                    attempt = runner
                        .run_implementer_and_ci(
                            task,
                            attempt,
                            ci_commands,
                            impl_instructions,
                            output_rules,
                            feedback.as_deref(),
                        )
                        .await?;
                    if attempt.status == AttemptStatus::Failed {
                        break;
                    }
                    let diff_text = runner.read_attempt_diff(&attempt).await;
                    let work_dir = attempt
                        .worktree_path
                        .as_deref()
                        .map(PathBuf::from)
                        .unwrap_or_else(std::env::temp_dir);
                    let reviewers = std::iter::once(&pair.reviewer)
                        .chain(&pair.additional_reviewers);
                    let results = join_all(reviewers.map(|slot| {
                        task_review::review_attempt(
                            &runner.inner.registry,
                            slot,
                            reviewer_instructions,
                            rules,
                            task,
                            &diff_text,
                            &attempt.ci_results,
                            iter,
                            &work_dir,
                        )
                    })).await;
                    let verdicts = results.into_iter().collect::<Result<Vec<_>, _>>()?;
                    let eval = task_review::aggregate_council(verdicts, pair.quorum.unwrap_or_default());
                    attempt.review_verdicts.extend(eval.verdicts);
                    if eval.approved {
                        attempt.status = AttemptStatus::Passed;
                        break;
                    }
                    feedback = Some(eval.merged_change_request);
                }
                Ok::<AttemptRun, EngineError>(attempt)
            }
        });

        let mut attempts = Vec::new();
        for res in join_all(futs).await {
            if let Ok(a) = res {
                attempts.push(a);
            }
        }
        let passing = attempts
            .iter()
            .find(|a| a.status == AttemptStatus::Passed)
            .map(|a| a.id.clone());
        let integration_requested = task.auto_merge
            && matches!(selection_mode, SelectionMode::TaskManagerOrMetaReviewerPicks)
            && passing.is_some();

        Ok(TopologyOutcome {
            attempts,
            selected_attempt_id: passing,
            status: TaskStatus::NeedsHumanReview,
            integration_requested,
            summary: format!(
                "Completed {} implementation-review pairs for '{}'.",
                pairs.len(),
                task.title
            ),
        })
    }

    async fn init_attempt(
        &self,
        task: &ProjectTask,
        label: &str,
        pair_index: Option<u32>,
        slot: &ModelSlot,
        space: Option<&TaskSpace>,
    ) -> Result<AttemptRun, EngineError> {
        self.init_attempt_in_workspace(task, label, pair_index, slot, space, false).await
    }

    async fn init_attempt_in_workspace(
        &self,
        task: &ProjectTask,
        label: &str,
        pair_index: Option<u32>,
        slot: &ModelSlot,
        space: Option<&TaskSpace>,
        require_worktree: bool,
    ) -> Result<AttemptRun, EngineError> {
        let now = now_ms();
        let attempt_id = format!("att-{}", new_id());
        let access = self.implementer_access(&task.project_id, slot.harness)?;
        let (worktree_path, branch) = match space {
            Some(space) => {
                if let Some(base) = &space.base
                    && space.checkout_chat.is_none()
                {
                    let wt = self.inner.repos.create_task_worktree(Path::new(&space.path), base, space.named).await
                        .map_err(|e| EngineError::Other(format!("Could not isolate {label}: {e}")))?;
                    if crate::task_git::tip(Path::new(&wt.path), None).await? != *base {
                        return Err(EngineError::Other("Isolated checkout started at the wrong commit.".into()));
                    }
                    (Some(wt.path), space.named.then_some(wt.branch))
                } else {
                    (Some(space.path.clone()), None)
                }
            }
            None => (None, None),
        };
        if require_worktree && space.and_then(|s| s.base.as_ref()).is_none() {
            return Err(EngineError::Other("Parallel implementation tracks require an isolated Git workspace.".into()));
        }

        let child_chat_id = space.and_then(|s| s.checkout_chat.clone())
            .unwrap_or_else(|| format!("task-run-{}", new_id()));
        let space_id = space.map(|s| s.id.as_str());
        let cwd = worktree_path
            .clone()
            .or_else(|| space.map(|s| s.path.clone()))
            .unwrap_or_else(|| std::env::temp_dir().to_string_lossy().into_owned());
        let config = ChatConfig {
            harness: slot.harness,
            model: (!slot.model.is_empty()).then(|| slot.model.clone()),
            reasoning: None,
            model_options: serde_json::Map::new(),
            sandbox: SandboxLevel::WorkspaceWrite,
            access,
            plan: false,
        };
        let parent = (task.origin_chat_id != "standalone" && task.origin_chat_id != "manual")
            .then(|| task.origin_chat_id.clone());
        self.inner.workspace.create_chat_hosted(
            &child_chat_id,
            space_id,
            Some(self.inner.tasks.device_id()),
            None,
            Some(config),
            Some(cwd),
            parent,
            Some(ChildKind::Subagent),
        )?;
        lock(&self.inner.active_children)
            .entry(task.id.clone())
            .or_default()
            .push(child_chat_id.clone());

        Ok(AttemptRun {
            workflow_track_id: None,
            usage: None,
            id: attempt_id,
            label: label.to_owned(),
            pair_index,
            implementer: slot.clone(),
            child_chat_id: Some(child_chat_id),
            stage_traces: Default::default(),
            active_stage_id: None,
            worktree_path,
            branch,
            verified_version: None,
            delivery_started_at: None,
            base_revision: space.and_then(|s| s.capture_base.clone().or_else(|| s.base.clone())),
            candidate_revision: None,
            generation: task.attempt_generation,
            superseded: false,
            status: AttemptStatus::Queued,
            ci_retries: 0,
            review_iteration: 0,
            ci_results: Vec::new(),
            review_verdicts: Vec::new(),
            diff_summary: None,
            error: None,
            created_at: now,
            updated_at: now,
        })
    }

    fn implementer_access(&self, project: &str, harness: zeron_proto::HarnessId) -> Result<AccessMode, EngineError> {
        let requested = self.inner.tasks.settings().execution.effective_for(project).access.unwrap_or_default();
        if requested.is_full_access() {
            return Ok(requested);
        }
        let adapter = self.inner.registry.resolve(harness)?;
        let modes = adapter.access_modes();
        if modes.contains(&requested) {
            return Ok(requested);
        }
        Err(EngineError::Other(format!(
            "This agent cannot use {} for the task. Choose another agent or autonomy profile.",
            requested.label()
        )))
    }

    async fn run_implementer_and_ci(
        &self,
        task: &ProjectTask,
        mut attempt: AttemptRun,
        ci_commands: &[String],
        impl_instructions: &str,
        output_rules: &str,
        review_feedback: Option<&str>,
    ) -> Result<AttemptRun, EngineError> {
        let chat_id = attempt
            .child_chat_id
            .clone()
            .ok_or_else(|| EngineError::Other("attempt missing child_chat_id".into()))?;
        let cwd = attempt
            .worktree_path
            .clone()
            .unwrap_or_else(|| std::env::temp_dir().to_string_lossy().into_owned());

        let mut prompt = build_implementer_prompt(task, impl_instructions, output_rules, review_feedback);
        let access = self.implementer_access(&task.project_id, attempt.implementer.harness)?;
        let max_ci = if task.verification.run_ci_gate {
            task.verification.max_ci_retries
        } else {
            0
        };

        for ci_try in 0..=max_ci {
            attempt.status = AttemptStatus::Running;
            attempt.updated_at = now_ms();
            self.persist_attempt(&task.project_id, &task.id, &attempt)?;

            let msg_id = format!("msg-{}", new_id());
            let request = RunRequest {
                mcp: None,
                prompt: prompt.clone(),
                harness: Some(attempt.implementer.harness),
                model: (!attempt.implementer.model.is_empty())
                    .then(|| attempt.implementer.model.clone()),
                reasoning: None,
                model_options: serde_json::Map::new(),
                cwd: cwd.clone(),
                sandbox: SandboxLevel::WorkspaceWrite,
                auto_approve: access.is_full_access(),
                access,
                plan: false,
                code_mode: false,
                zeron_mcp_only: false,
                attachments: Vec::new(),
                resume: None,
                worktree: None,
                env: Default::default(),
                extra_mcp: Vec::new(),
            };
            self.inner.doc_host.queue_command(
                &chat_id,
                SessionCommandPayload::Run {
                    request,
                    message_id: msg_id,
                },
            )?;

            // Watch session completion + mid-flight touched_paths scope expansion.
            let settled = self
                .wait_for_child_turn(&task.project_id, &task.id, task.attempt_generation, &chat_id, Path::new(&cwd))
                .await?;
            if !settled {
                attempt.status = AttemptStatus::Failed;
                attempt.error = Some("Implementer run failed or timed out".into());
                return Ok(attempt);
            }

            // Capture diff summary after run.
            if let Ok(diff) = capture_diff(&self.inner.repos, Path::new(&cwd)).await {
                attempt.diff_summary = Some(format!(
                    "{} files changed (+{} -{})",
                    diff.files.len(),
                    diff.additions,
                    diff.deletions
                ));
                let paths: Vec<String> = diff.files.iter().map(|f| f.path.clone()).collect();
                self.record_touched_paths(&task.project_id, &task.id, task.attempt_generation, &paths);
            }

            if !task.verification.run_ci_gate || ci_commands.is_empty() {
                attempt.status = AttemptStatus::Passed;
                return Ok(attempt);
            }

            self.set_task_status(&task.project_id, &task.id, task.attempt_generation, TaskStatus::VerifyingCi)?;
            attempt.status = AttemptStatus::VerifyingCi;
            self.persist_attempt(&task.project_id, &task.id, &attempt)?;

            let ci_out = ci_gate::run_ci_gate(Path::new(&cwd), ci_commands).await;
            attempt.ci_results.extend(ci_out.results);
            if ci_out.all_passed {
                attempt.status = AttemptStatus::Passed;
                return Ok(attempt);
            }

            attempt.ci_retries = ci_try + 1;
            if ci_try == max_ci {
                attempt.status = AttemptStatus::Failed;
                attempt.error = Some(format!(
                    "Deterministic CI gate failed after {} retries:\n{}",
                    max_ci, ci_out.failure_summary
                ));
                return Ok(attempt);
            }
            prompt = format!(
                "Deterministic CI verification failed. Fix all failures and re-verify.\n\n{}",
                ci_out.failure_summary
            );
        }

        Ok(attempt)
    }

    async fn wait_for_child_turn(
        &self,
        project_id: &str,
        task_id: &str, generation: u64,
        chat_id: &str,
        worktree_dir: &Path,
    ) -> Result<bool, EngineError> {
        let mut rx = self.inner.sessions.watch_sessions();
        let mut saw_working = false;
        let deadline = tokio::time::Instant::now() + CHILD_SETTLE_TIMEOUT;
        let mut scope_tick = tokio::time::interval(SCOPE_POLL_INTERVAL);

        loop {
            if let Some(session) = rx
                .borrow()
                .iter()
                .find(|s| s.chat_id == chat_id)
                .cloned()
            {
                if session.status == SessionStatus::Working {
                    saw_working = true;
                } else if saw_working && session.status == SessionStatus::Idle && session.waiting.is_none() {
                    let ok = session
                        .last_turn_outcome
                        .is_none_or(|o| o.status == DoneStatus::Completed);
                    return Ok(ok);
                } else if session.status == SessionStatus::Errored {
                    return Ok(false);
                }
            }

            tokio::select! {
                _ = tokio::time::sleep_until(deadline) => {
                    return Ok(false);
                }
                _ = scope_tick.tick() => {
                    if let Ok(diff) = capture_diff(&self.inner.repos, worktree_dir).await {
                        let paths: Vec<String> = diff.files.iter().map(|f| f.path.clone()).collect();
                        self.record_touched_paths(project_id, task_id, generation, &paths);
                    }
                }
                changed = rx.changed() => {
                    if changed.is_err() {
                        return Ok(false);
                    }
                }
            }
        }
    }

    fn record_touched_paths(&self, project_id: &str, task_id: &str, generation: u64, paths: &[String]) {
        if paths.is_empty() {
            return;
        }
        let mut newly_expanded = Vec::new();
        let _ = self.inner.tasks.mutate_doc(project_id, |doc| {
            let task = doc.get_task(task_id).ok_or_else(|| EngineError::Other("Task removed.".into()))?;
            if !task.status.is_running() || task.stop_intent.is_some()
                || task.attempt_generation != generation
            {
                return Err(EngineError::Other("This attempt is no longer active.".into()));
            }
            {
                let mut task = task;
                for p in paths {
                    if !task.touched_paths.contains(p) {
                        task.touched_paths.push(p.clone());
                        if !task.expected_paths.iter().any(|exp| crate::task_git::matches_scope(exp, p)) {
                            newly_expanded.push(p.clone());
                        }
                    }
                }
                if !paths.is_empty() {
                    task.updated_at = now_ms();
                    doc.upsert_task(&task)?;
                }
            }
            Ok(())
        });
        if !newly_expanded.is_empty() {
            self.inner
                .tasks
                .emit_event(ProjectTaskEvent::TaskScopeExpanded {
                    project_id: project_id.to_owned(),
                    task_id: task_id.to_owned(),
                    new_paths: newly_expanded,
                });
        }
    }

    async fn read_attempt_diff(&self, attempt: &AttemptRun) -> String {
        let Some(dir) = attempt.worktree_path.as_deref() else {
            return String::new();
        };
        capture_diff(&self.inner.repos, Path::new(dir))
            .await
            .map(|d| d.patch)
            .unwrap_or_default()
    }

    fn resolve_project_space(&self, project_id: &str) -> Option<TaskSpace> {
        let local_device = self.inner.tasks.device_id();
        let spaces = self.inner.workspace.read_spaces().ok()?;
        spaces
            .into_iter()
            .find(|s| {
                s.device_id == local_device
                    && (s.repository_id.as_deref() == Some(project_id) || s.id == project_id)
            })
            .map(|s| TaskSpace { named: false, id: s.id, path: s.path, base: None, capture_base: None, checkout_chat: None })
    }

    fn set_task_status(
        &self,
        project_id: &str,
        task_id: &str, generation: u64,
        status: TaskStatus,
    ) -> Result<(), EngineError> {
        self.inner.tasks.mutate_doc(project_id, |doc| {
            let task = doc.get_task(task_id).ok_or_else(|| EngineError::Other("Task removed.".into()))?;
            if !task.status.is_running() || task.stop_intent.is_some()
                || task.attempt_generation != generation
            {
                return Err(EngineError::Other("This attempt is no longer active.".into()));
            }
            {
                let mut task = task;
                task.status = status;
                task.updated_at = now_ms();
                doc.upsert_task(&task)?;
            }
            Ok(())
        })
    }

    fn persist_attempt(
        &self,
        project_id: &str,
        task_id: &str,
        attempt: &AttemptRun,
    ) -> Result<(), EngineError> {
        let mut attempt = attempt.clone();
        self.refresh_usage(&mut attempt);
        self.inner.tasks.mutate_doc(project_id, |doc| {
            let task = doc.get_task(task_id).ok_or_else(|| EngineError::Other("Task removed.".into()))?;
            if !task.status.is_running() || task.stop_intent.is_some()
                || task.attempt_generation != attempt.generation
            {
                return Err(EngineError::Other("This attempt is no longer active.".into()));
            }
            {
                let mut task = task;
                if let Some(existing) = task.attempts.iter_mut().find(|a| a.id == attempt.id) {
                    *existing = attempt.clone();
                } else {
                    task.attempts.push(attempt.clone());
                }
                task.updated_at = now_ms();
                doc.upsert_task(&task)?;
            }
            Ok(())
        })
    }

    fn mark_task_failed(
        &self,
        project_id: &str,
        task_id: &str,
        claimed_generation: u64,
        reason: &str,
    ) -> Result<(), EngineError> {
        self.inner.tasks.mutate_doc(project_id, |doc| {
            if let Some(mut task) = doc.get_task(task_id)
                && task.attempt_generation == claimed_generation
                && task.status.is_running()
                && task.stop_intent.is_none()
                && task.removed_from_board_at.is_none()
            {
                if task.revision_request.take().is_some() {
                    task.status = TaskStatus::NeedsHumanReview;
                    task.manager_note = Some(format!("Revision failed: {reason}"));
                    for attempt in &mut task.attempts {
                        if attempt.generation == claimed_generation {
                            attempt.status = AttemptStatus::Failed;
                            attempt.error = Some(reason.to_owned());
                            attempt.active_stage_id = None;
                        } else if !attempt.superseded {
                            attempt.generation = claimed_generation;
                            attempt.verified_version = None;
                        }
                    }
                    task.current_stage_id = None;
                    task.current_stage_name = None;
                } else {
                    task.status = TaskStatus::Failed { reason: reason.to_owned() };
                }
                task.version = task.version.saturating_add(1);
                task.updated_at = now_ms();
                doc.upsert_task(&task)?;
            }
            Ok(())
        })
    }

    async fn notify_origin_chat(&self, task: &ProjectTask, status: &TaskStatus, summary: &str) {
        if task.origin_chat_id == "standalone" || task.origin_chat_id == "manual" {
            return;
        }
        let wake_id = format!("task-wake-{}-{}", task.id, now_ms());
        let text = format!(
            "[Task Pool Update]\nTask: {} (`{}`)\nStatus: {:?}\n{}",
            task.title, task.id, status, summary
        );
        let _ = self
            .inner
            .doc_host
            .deliver_wake(&task.origin_chat_id, &wake_id, &text)
            .await;
    }
}

pub(crate) struct TopologyOutcome {
    pub attempts: Vec<AttemptRun>,
    pub selected_attempt_id: Option<String>,
    pub status: TaskStatus,
    pub integration_requested: bool,
    pub summary: String,
}

fn build_stage_work_prompt(
    task: &ProjectTask,
    stage: &ResolvedSdlcStage,
    output_rules: &str,
    review_feedback: Option<&str>,
) -> String {
    let mut header = format!(
        "You are executing SDLC stage **{}** for this task.\n\n",
        stage.name
    );
    header.push_str(&build_implementer_prompt(
        task,
        &stage.instructions,
        output_rules,
        review_feedback,
    ));
    header
}

fn build_implementer_prompt(
    task: &ProjectTask,
    impl_instructions: &str,
    output_rules: &str,
    review_feedback: Option<&str>,
) -> String {
    let criteria = if task.acceptance_criteria.is_empty() {
        "- Implement cleanly and verify tests".to_owned()
    } else {
        task.acceptance_criteria
            .iter()
            .map(|c| format!("- {c}"))
            .collect::<Vec<_>>()
            .join("\n")
    };
    let mut prompt = format!(
        "Implement only this assignment. Do not propose subtasks or dispatch other workers.\n\n\
         Title: {title}\n\
         Domain: {domain}\n\
         Goal: {goal}\n\n\
         Acceptance Criteria:\n{criteria}\n",
        title = task.title,
        domain = task.domain.display_label(),
        goal = task.goal,
    );
    prompt.push_str(&format!("\nTask {} from chat {} / turn {}.\nDependencies: {}\nExpected files: {}\nChecks: {}\n",
        task.id, task.origin_chat_id, task.origin_turn_id, task.declared_deps.join(", "),
        task.expected_paths.join(", "), task.verification.commands.join(", ")));
    for item in &task.architectural_assumptions {
        prompt.push_str(&format!("\nProject context: {item}\n"));
    }
    if !impl_instructions.trim().is_empty() {
        prompt.push_str(&format!(
            "\n## Implementation Instructions\n{}\n",
            impl_instructions.trim()
        ));
    }
    if !output_rules.trim().is_empty() {
        prompt.push_str(&format!(
            "\n## Output Rules\n{}\n",
            output_rules.trim()
        ));
    }
    if !task.expected_paths.is_empty() {
        prompt.push_str("\nExpected paths:\n");
        for p in &task.expected_paths {
            prompt.push_str(&format!("- {p}\n"));
        }
    }
    if let Some(note) = task.manager_note.as_deref()
        && !note.trim().is_empty()
    {
        prompt.push_str(&format!("\nTask Manager Coordination Note:\n{note}\n"));
    }
    if let Some(fb) = review_feedback
        && !fb.trim().is_empty()
    {
        prompt.push_str(&format!(
            "\nReviewer Change Request (address all blocking issues):\n{fb}\n"
        ));
    }
    prompt
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::project_tasks::ProposedTaskInput;
    use zeron_proto::{HarnessId, TaskDomain};

    #[test]
    fn task_expansion_preserves_track_identity_and_council() {
        let model = |name: &str| ModelSlot {
            harness: HarnessId::Mock, model: name.into(), effort: None, fast: None, device_target: None,
        };
        let first = ProposalTrack { id: 7, implementer: None, implementers: vec![model("a"), model("b")],
            implementer_council: false, ..Default::default() };
        let second = ProposalTrack { id: 9, implementer_council: true, ..first.clone() };
        let runs = expand_implementation_tracks(&[first, second], &[]);
        assert_eq!(runs.iter().map(|(origin, run)| (*origin, run.id)).collect::<Vec<_>>(), [(7,1), (7,2), (9,3)]);
        assert_eq!(runs[0].1.implementers, vec![model("a")]);
        assert_eq!(runs[1].1.implementers, vec![model("b")]);
        assert_eq!(runs[2].1.implementers.len(), 2);
    }

    fn setup_runner(dir: &tempfile::TempDir) -> (Arc<zeron_sync::DocsStore>, DocHost, ProjectTasksHost, TaskRunner) {
        let store = Arc::new(zeron_sync::DocsStore::open(dir.path()).unwrap());
        let doc_host = DocHost::new(
            store.clone(),
            crate::doc_host::DocHostConfig {
                device_id: "dev-1".into(),
                default_harness: Some(HarnessId::Mock),
                edge: None,
            },
        );
        let tasks = ProjectTasksHost::open(dir.path(), store.clone(), doc_host.clone(), "dev-1", "user-1");
        let registry = Arc::new(HarnessRegistry::default());
        let journal = Arc::new(crate::run_journal::RunJournal::open(dir.path().join("journals")).unwrap());
        let sessions = SessionsEngine::new("dev-1".into(), journal, registry.clone());
        let workspace = WorkspaceHost::open(
            store.clone(),
            crate::workspace_host::WorkspaceHostConfig {
                device_id: "dev-1".into(),
                device_name: "Dev".into(),
                platform: "windows".into(),
                org_id: "org-1".into(),
                user_id: "user-1".into(),
                edge: None,
                local_only: true,
            },
        )
        .unwrap();
        let runner = TaskRunner::new(
            tasks.clone(),
            sessions,
            doc_host.clone(),
            workspace,
            registry,
            Repos::new(dir.path(), "dev-1"),
            dir.path().to_path_buf(),
            ViewportFocus::default(),
        );
        (store, doc_host, tasks, runner)
    }

    #[tokio::test]
    async fn shared_board_card_cannot_enter_local_task_execution() {
        use loro::ToJson;
        use zeron_sync::ChatDocSink;
        use zeron_sync::board::{BoardCard, BoardReplica};

        let publisher = tempfile::tempdir().unwrap();
        let replica =
            BoardReplica::open(&publisher.path().join("board.sqlite"), "user-a", "proj-1").unwrap();
        let card = BoardCard {
            id: "task-a".into(),
            title: "Update login".into(),
            status: "queued".into(),
            version: 1,
        };
        let dir = tempfile::tempdir().unwrap();
        let board_path = dir.path().join("board.sqlite");
        let board = BoardReplica::open(&board_path, "user-b", "proj-1").unwrap();
        let (_store, docs, tasks, runner) = setup_runner(&dir);
        let sessions = runner.inner.sessions.clone();
        sessions.set_doc_host(docs.clone());
        docs.set_sessions(sessions.clone());
        docs.set_workspace(runner.inner.workspace.clone());
        let workspace = runner.inner.workspace.clone();
        let manager = crate::task_manager::TaskManager::new(
            tasks.clone(),
            docs.clone(),
            workspace,
            runner.inner.registry.clone(),
            dir.path().to_owned(),
            ViewportFocus::default(),
            zeron_proto::WorkspaceScope::Local,
        );
        let manager_loop = manager.clone().spawn();
        let runner_loop = runner.clone().spawn();
        let mut events = tasks.subscribe_events();
        let repository = dir.path().join("checkout-b");
        std::fs::create_dir(&repository).unwrap();
        crate::task_git::run(&repository, None, &["init", "-b", "main"])
            .await
            .unwrap();
        let git_before = crate::task_git::run(&repository, None, &["status", "--porcelain"])
            .await
            .unwrap();

        let (_, local) = tasks
            .propose_subtasks(
                "proj-1",
                "chat-local",
                Some("turn-local"),
                vec![ProposedTaskInput {
                    title: "PRIVATE_PROMPT_CANARY".into(),
                    domain: TaskDomain::Backend,
                    goal: "PRIVATE_TOKEN_CANARY".into(),
                    acceptance_criteria: Vec::new(),
                    architectural_assumptions: Vec::new(),
                    expected_paths: vec![repository.to_string_lossy().into_owned()],
                    depends_on: Vec::new(),
                    execution: None,
                    verification: None,
                    auto_merge: None,
                    priority: None,
                }],
                None,
            )
            .unwrap();
        let local_id = &local[0].id;
        tasks
            .mutate_doc("proj-1", |doc| {
                let mut dependent = doc.get_task(local_id).unwrap();
                dependent.declared_deps = vec![card.id.clone()];
                dependent.status = TaskStatus::Queued;
                doc.upsert_task(&dependent)?;
                Ok(())
            })
            .unwrap();
        while events.try_recv().is_ok() {}
        let before = tasks.snapshot("proj-1").unwrap();

        let (_, payload) = replica.queue_card(card.clone()).unwrap();
        assert_eq!(
            board.apply_row(&payload, 1),
            zeron_sync::chat_client::RowImportOutcome::Applied
        );
        let shared = loro::LoroDoc::new();
        shared.import(&payload).unwrap();
        assert_eq!(
            shared.get_deep_value().to_json_value(),
            serde_json::json!({
                "board_v1": { "task-a": serde_json::to_string(&card).unwrap() }
            })
        );
        assert!(board.pending().unwrap().is_empty());
        assert!(matches!(
            events.try_recv(),
            Err(broadcast::error::TryRecvError::Empty)
        ));
        drop(board);
        let board = BoardReplica::open(&board_path, "user-b", "proj-1").unwrap();
        assert_eq!(board.cards().unwrap(), [card.clone()]);
        assert_eq!(board.cursor().unwrap(), 1);

        // Exercise the local admission and scheduling entry points used on
        // recovery, and retry/claim that name the shared row explicitly.
        manager.triage_project("proj-1").await.unwrap();
        for project in tasks.list_open_project_ids() {
            runner.schedule_ready_in_project(&project);
        }
        assert!(tasks.retry_task("proj-1", &card.id, None).is_err());
        assert!(
            runner
                .claim_task_for_execution("proj-1", &card.id)
                .unwrap()
                .is_none()
        );
        assert!(
            runner
                .claim_task_for_execution("proj-1", local_id)
                .unwrap()
                .is_none()
        );
        assert!(lock(&runner.inner.active_tasks).is_empty());
        assert!(lock(&runner.inner.active_children).is_empty());
        assert!(sessions.watch_sessions().borrow().is_empty());
        assert_eq!(
            serde_json::to_value(tasks.snapshot("proj-1").unwrap()).unwrap(),
            serde_json::to_value(before).unwrap()
        );
        assert_eq!(
            crate::task_git::run(&repository, None, &["status", "--porcelain"])
                .await
                .unwrap(),
            git_before
        );

        manager_loop.abort();
        runner_loop.abort();

        // Exercise a real worker through the local scheduler and command pump.
        // The mock harness emits a completed turn entirely inside the fixture.
        let checkout = dir.path().join("checkout-local");
        std::fs::create_dir(&checkout).unwrap();
        let cwd = checkout.to_string_lossy().into_owned();
        runner
            .inner
            .workspace
            .create_space("local-only", tasks.device_id(), &cwd, None, false)
            .unwrap();
        runner
            .inner
            .registry
            .register(Arc::new(zeron_harness::mock::MockHarness {
                script: vec![
                    zeron_proto::AgentEvent::SessionStarted {
                        harness: HarnessId::Mock,
                        model: "mock-1".into(),
                        tools: vec![],
                        cwd,
                        session_id: "local-worker".into(),
                        assistant_message_id: "local-worker-response".into(),
                    },
                    zeron_proto::AgentEvent::TextDelta {
                        text: "Local worker finished".into(),
                    },
                    zeron_proto::AgentEvent::Done {
                        status: DoneStatus::Completed,
                        result: None,
                        error: None,
                        session_id: Some("local-worker".into()),
                    },
                ],
            }));
        let (_, local) = tasks
            .propose_subtasks(
                "local-only",
                "standalone",
                None,
                vec![ProposedTaskInput {
                    title: "Local worker control".into(),
                    domain: TaskDomain::Backend,
                    goal: String::new(),
                    acceptance_criteria: Vec::new(),
                    architectural_assumptions: Vec::new(),
                    expected_paths: Vec::new(),
                    depends_on: Vec::new(),
                    execution: Some(ExecutionPlan::Single {
                        implementer: ModelSlot {
                            harness: HarnessId::Mock,
                            model: "mock-1".into(),
                            effort: None,
                            fast: None,
                            device_target: None,
                        },
                        reviewer: None,
                    }),
                    verification: None,
                    auto_merge: Some(false),
                    priority: None,
                }],
                Some(&checkout),
            )
            .unwrap();
        let local_id = &local[0].id;
        tasks
            .mutate_doc("local-only", |doc| {
                let mut task = doc.get_task(local_id).unwrap();
                task.status = TaskStatus::Queued;
                doc.upsert_task(&task)?;
                Ok(())
            })
            .unwrap();
        runner.schedule_ready_in_project("local-only");
        tokio::time::timeout(std::time::Duration::from_secs(20), async {
            loop {
                let snapshot = tasks.snapshot("local-only").unwrap();
                let task = snapshot
                    .tasks
                    .iter()
                    .find(|task| &task.id == local_id)
                    .unwrap();
                if task
                    .attempts
                    .iter()
                    .any(|attempt| attempt.status == AttemptStatus::Passed)
                {
                    break;
                }
                assert!(
                    !matches!(task.status, TaskStatus::Failed { .. }),
                    "{task:?}"
                );
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("local mock worker should complete");
        assert!(sessions.watch_sessions().borrow().iter().any(|session| {
            session
                .last_turn_outcome
                .as_ref()
                .is_some_and(|outcome| outcome.status == DoneStatus::Completed)
        }));
    }

    #[tokio::test]
    async fn claim_race_allows_only_one_and_late_write_is_rejected() {
        let dir = tempfile::tempdir().unwrap();
        let (store, docs, tasks, runner) = setup_runner(&dir);

        let (_, created) = tasks
            .propose_subtasks(
                "proj-1",
                "chat-engine",
                Some("turn-engine"),
                vec![
                    ProposedTaskInput {
                        title: "A".into(),
                        domain: TaskDomain::Backend,
                        goal: "Add field".into(),
                        acceptance_criteria: Vec::new(),
                        architectural_assumptions: Vec::new(),
                        expected_paths: Vec::new(),
                        depends_on: Vec::new(),
                        execution: None,
                        verification: None,
                        auto_merge: Some(true),
                        priority: None,
                    },
                ],
                None,
            )
            .unwrap();
        let a_id = created[0].id.clone();
        let (_, dependent) = tasks
            .propose_subtasks(
                "proj-1",
                "chat-board",
                Some("turn-board"),
                vec![
                    ProposedTaskInput {
                        title: "B".into(),
                        domain: TaskDomain::Frontend,
                        goal: "Read field".into(),
                        acceptance_criteria: Vec::new(),
                        architectural_assumptions: Vec::new(),
                        expected_paths: Vec::new(),
                        depends_on: vec![serde_json::json!(a_id)],
                        execution: None,
                        verification: None,
                        auto_merge: None,
                        priority: None,
                    },
                ],
                None,
            )
            .unwrap();
        let b_id = dependent[0].id.clone();

        tasks
            .mutate_doc("proj-1", |doc| {
                let mut a = doc.get_task(&a_id).unwrap();
                a.status = TaskStatus::Queued;
                doc.upsert_task(&a)?;
                let mut b = doc.get_task(&b_id).unwrap();
                b.status = TaskStatus::Queued;
                doc.upsert_task(&b)?;
                Ok(())
            })
            .unwrap();

        // B cannot be claimed before A has verified integration receipt on main.
        assert!(runner.claim_task_for_execution("proj-1", &b_id).unwrap().is_none());

        // Race two claims on A: only the first succeeds.
        let claim1 = runner.claim_task_for_execution("proj-1", &a_id).unwrap();
        let claim2 = runner.claim_task_for_execution("proj-1", &a_id).unwrap();
        assert!(claim1.is_some());
        assert!(claim2.is_none());
        let generation = claim1.unwrap().attempt_generation;

        let fixture = tempfile::tempdir().unwrap();
        let root = fixture.path();
        use crate::task_git::{run, capture, deliver, tip};
        run(root, None, &["init", "-b", "main"]).await.unwrap();
        std::fs::write(root.join("model"), "old").unwrap();
        run(root, None, &["add", "model"]).await.unwrap();
        run(root, None, &["commit", "-m", "base"]).await.unwrap();
        let base = tip(root, None).await.unwrap();
        run(root, None, &["checkout", "-b", "feature"]).await.unwrap();
        std::fs::write(root.join("model"), "new field").unwrap();
        let (revision, _) = capture(root, &base, "att-auto", &["model".into()]).await.unwrap();

        // Auto-merge outcome records Requested + PendingEffect without marking Completed.
        let auto_outcome = TopologyOutcome {
            attempts: vec![AttemptRun {
                workflow_track_id: None,
                usage: None,
                id: "att-auto".into(),
                label: "Auto".into(),
                pair_index: None,
                implementer: ModelSlot {
                    harness: HarnessId::Mock,
                    model: "mock".into(),
                    effort: None,
                    fast: None,
                    device_target: None,
                },
                child_chat_id: None,
                stage_traces: Default::default(),
                active_stage_id: None,
                worktree_path: None,
                branch: None,
                verified_version: None,
                delivery_started_at: None,
                base_revision: Some(base.clone()),
                candidate_revision: Some(revision.clone()),
                generation,
                superseded: false,
                status: AttemptStatus::Passed,
                ci_retries: 0,
                review_iteration: 0,
                ci_results: Vec::new(),
                review_verdicts: Vec::new(),
                diff_summary: None,
                error: None,
                created_at: 1,
                updated_at: 1,
            }],
            selected_attempt_id: Some("att-auto".into()),
            status: TaskStatus::NeedsHumanReview,
            integration_requested: true,
            summary: "Ready for integration".into(),
        };
        assert!(runner.apply_task_outcome("proj-1", &a_id, generation, &auto_outcome).unwrap());
        let snap = tasks.snapshot("proj-1").unwrap();
        let a = snap.tasks.iter().find(|t| t.id == a_id).unwrap();
        assert_eq!(a.status, TaskStatus::NeedsHumanReview);
        assert_eq!(a.integration_status, Some(IntegrationStatus::Requested));
        assert!(runner.claim_task_for_execution("proj-1", &b_id).unwrap().is_none());

        assert!(runner.persist_attempt("proj-1", &a_id, &auto_outcome.attempts[0]).is_err());
        assert!(runner.set_task_status("proj-1", &a_id, generation, TaskStatus::InProgress).is_err());
        // Late write from obsolete generation is rejected.
        assert!(!runner.apply_task_outcome("proj-1", &a_id, generation - 1, &auto_outcome).unwrap());

        // Reopen from disk with no live runner state. The board must receive the
        // full selected revision, but selection alone must not unblock chat B.
        drop((runner, tasks, docs, store));
        let (store, docs, tasks, runner) = setup_runner(&dir);
        let reopened = tasks.snapshot("proj-1").unwrap();
        let restored = reopened.tasks.iter().find(|t| t.id == a_id).unwrap();
        assert_eq!(restored.origin_chat_id, "chat-engine");
        assert_eq!(restored.version, a.version);
        let wire = serde_json::to_value(restored).unwrap();
        assert_eq!(wire["selectedCandidateRevision"], revision);
        assert_eq!(reopened.tasks.iter().find(|t| t.id == b_id).unwrap().origin_chat_id, "chat-board");
        assert!(runner.claim_task_for_execution("proj-1", &b_id).unwrap().is_none());

        let request = |version, integrate| serde_json::from_value(serde_json::json!({
            "projectId": "proj-1", "taskId": a_id, "revision": revision, "target": "main",
            "commands": [], "expectedVersion": version, "integrate": integrate
        })).unwrap();
        let scratch = tempfile::tempdir().unwrap();
        run(root,None,&["clone","--shared","--quiet",".",scratch.path().to_str().unwrap()]).await.unwrap();
        run(scratch.path(),None,&["checkout","--detach",&revision]).await.unwrap();
        let commands = vec!["git status --porcelain".to_string()];
        let check = |retry| crate::task_checks::verify(&tasks,scratch.path(),a,&revision,&commands,retry);
        let first = check(false).await.unwrap();
        assert!(first.all_passed);
        assert_eq!(check(false).await.unwrap().results,first.results);
        let journal = std::fs::read_dir(tasks.checks_dir()).unwrap().flatten().map(|f|f.path())
            .find(|p|p.extension().is_some_and(|ext|ext=="json")).unwrap();
        std::fs::write(journal,r#"{"running":0,"completed":[]}"#).unwrap();
        assert!(check(false).await.unwrap_err().to_string().contains("unknown_effect"));
        assert!(check(true).await.unwrap().all_passed);
        assert!(deliver(&tasks,root,request(a.version,true)).await.is_err());
        let checked = deliver(&tasks,root,request(a.version,false)).await.unwrap();
        assert_eq!(tip(root,Some("main")).await.unwrap(),base);
        assert!(runner.claim_task_for_execution("proj-1", &b_id).unwrap().is_none());
        let other = tempfile::tempdir().unwrap();
        run(root,None,&["worktree","add","-q",other.path().to_str().unwrap(),"main"]).await.unwrap();
        assert!(deliver(&tasks,root,request(checked.version,true)).await.is_err());
        assert_eq!(tasks.snapshot("proj-1").unwrap().tasks.iter().find(|t| t.id == a_id),Some(&checked));
        run(root,None,&["worktree","remove",other.path().to_str().unwrap()]).await.unwrap();
        deliver(&tasks,root,request(checked.version,true)).await.unwrap();
        assert_eq!(tip(root,Some("main")).await.unwrap(),revision);
        // Simulate a crash after the ref moved but before saving the receipt.
        tasks.mutate_doc("proj-1", |doc| {
            let mut task=doc.get_task(&a_id).unwrap();
            task.integration_receipts.clear();
            task.integration_status=Some(IntegrationStatus::Requested);
            doc.upsert_task(&task)?;
            Ok(())
        }).unwrap();
        assert!(runner.claim_task_for_execution("proj-1", &b_id).unwrap().is_none());
        for _ in 0..2 {
            crate::task_git::reconcile(&tasks,root,"proj-1").await.unwrap();
        }
        assert_eq!(run(root,None,&["show","main:model"]).await.unwrap(),"new field");
        assert!(runner.claim_task_for_execution("proj-1", &b_id).unwrap().is_some());
        assert!(runner.claim_task_for_execution("proj-1", &b_id).unwrap().is_none());

        let snapshot = tasks.snapshot("proj-1").unwrap();
        let original = snapshot.tasks.iter().find(|t| t.id == a_id).unwrap();
        let reverse = || serde_json::from_value(serde_json::json!({
            "projectId": "proj-1", "taskId": a_id, "revision": revision, "target": "main",
            "commands": [], "expectedVersion": original.version, "integrate": false, "prepareRevert": true
        })).unwrap();
        let undo = deliver(&tasks, root, reverse()).await.unwrap();
        assert_eq!(deliver(&tasks, root, reverse()).await.unwrap(), undo);
        assert_eq!(tip(root, Some("main")).await.unwrap(), revision);
        let inverse = undo.attempts[0].candidate_revision.as_deref().unwrap();
        let selected = tasks.select_attempt("proj-1", &undo.id, &undo.attempts[0].id, Some(undo.version), Some(inverse)).unwrap();
        let apply = |version, integrate| serde_json::from_value(serde_json::json!({
            "projectId": "proj-1", "taskId": undo.id, "revision": inverse, "target": "main",
            "commands": [], "expectedVersion": version, "integrate": integrate
        })).unwrap();
        assert!(deliver(&tasks, root, apply(selected.version, true)).await.is_err());
        let verified = deliver(&tasks, root, apply(selected.version, false)).await.unwrap();
        deliver(&tasks, root, apply(verified.version, true)).await.unwrap();
        assert_eq!(run(root, None, &["show", "main:model"]).await.unwrap(), "old");
        assert_eq!(std::fs::read_to_string(root.join("model")).unwrap(), "new field");
        let snapshot = tasks.snapshot("proj-1").unwrap();
        let dependent = snapshot.tasks.iter().find(|t| t.id == b_id).unwrap();
        assert!(!crate::project_tasks::dependencies_satisfied(dependent, &snapshot.tasks));

        for _ in 0..2 {
            let reopened = ProjectTasksHost::open(dir.path(),store.clone(),docs.clone(),"dev-1","user-1");
            let snap = reopened.snapshot("proj-1").unwrap();
            let interrupted = snap.tasks.iter().find(|t| t.id==b_id).unwrap();
            assert_eq!(interrupted.status,TaskStatus::NeedsHumanReview);
            assert!(interrupted.stop_intent.is_some());
            assert_eq!(snap.tasks.iter().find(|t| t.id==a_id).unwrap().integration_receipts.len(),1);
        }
    }

    #[test]
    fn non_git_workspace_falls_back_to_primary_candidate() {
        let mut tracks = vec![
            (1, ProposalTrack { id: 1, name: "Track 1".into(), workflow_id: Some("wf-ui".into()), candidate_label: Some("Primary".into()), ..Default::default() }),
            (2, ProposalTrack { id: 2, name: "Track 1".into(), workflow_id: Some("wf-ui".into()), candidate_label: Some("Alt".into()), ..Default::default() }),
        ];
        // With git base, keeps both tracks
        assert_eq!(fallback_non_git_tracks(&mut tracks, true), None);
        assert_eq!(tracks.len(), 2);

        // Without git base, truncates to primary candidate with non-fatal notice
        let notice = fallback_non_git_tracks(&mut tracks, false);
        assert_eq!(notice, Some(NON_GIT_FALLBACK_NOTICE));
        assert_eq!(tracks.len(), 1);
        assert_eq!(tracks[0].0, 1);
    }
}
