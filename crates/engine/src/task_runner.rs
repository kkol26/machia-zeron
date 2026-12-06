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
use zeron_doc::SessionCommandPayload;
use zeron_proto::{
    AccessMode, AttemptRun, AttemptStatus, ChatConfig, ChildKind, CouncilQuorum, DoneStatus,
    ExecutionPlan, ModelSlot, ProjectRules, ProjectTask, ResolvedSdlcStage, ReviewVerdictKind,
    RunRequest, SandboxLevel, SdlcStageKind, SelectionMode, SessionStatus, TaskId, TaskStatus,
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

struct Inner {
    tasks: ProjectTasksHost,
    sessions: SessionsEngine,
    doc_host: DocHost,
    workspace: WorkspaceHost,
    registry: Arc<HarnessRegistry>,
    repos: Repos,
    data_dir: PathBuf,
    viewport_focus: ViewportFocus,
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
                active_tasks: Mutex::new(HashSet::new()),
                active_children: Mutex::new(HashMap::new()),
            }),
        }
    }

    /// Spawn the background scheduler loop driven by `ProjectTaskEvent`.
    pub fn spawn(self) -> tokio::task::JoinHandle<()> {
        let mut rx = self.inner.tasks.subscribe_events();
        tokio::spawn(async move {
            loop {
                match rx.recv().await {
                    Ok(ProjectTaskEvent::TaskCancelled { task_id, .. }) => {
                        self.interrupt_task_children(&task_id);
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
        let completed_ids: HashSet<&str> = snap
            .tasks
            .iter()
            .filter(|t| t.status == TaskStatus::Completed)
            .map(|t| t.id.as_str())
            .collect();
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
            let deps_satisfied = task
                .all_dependencies()
                .all(|dep_id| completed_ids.contains(dep_id.as_str()));
            if !deps_satisfied {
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
                if let Err(err) = runner.execute_task(task).await {
                    tracing::warn!(task = %task_id, error = %err, "task execution failed");
                    let _ = runner.mark_task_failed(&project_id, &task_id, &err.to_string());
                }
                lock(&runner.inner.active_tasks).remove(&task_id);
                lock(&runner.inner.active_children).remove(&task_id);
            });
        }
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

    async fn execute_task(&self, mut task: ProjectTask) -> Result<(), EngineError> {
        let project_id = task.project_id.clone();
        let task_id = task.id.clone();
        let settings = self.inner.tasks.effective_settings(&project_id);
        let project_space = self.resolve_project_space(&project_id);
        let project_root = project_space
            .as_ref()
            .map(|(_, path)| PathBuf::from(path));
        let rules = self
            .inner
            .tasks
            .get_rules(&project_id, project_root.as_deref())?;

        self.set_task_status(&project_id, &task_id, TaskStatus::InProgress)?;
        task.status = TaskStatus::InProgress;

        let ci_commands = if !task.verification.commands.is_empty() {
            task.verification.commands.clone()
        } else {
            self.inner
                .tasks
                .default_verification_for(&project_id, &task.domain, &rules)
                .commands
        };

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
        let output_rules = &settings.completion_rule_text(zeron_proto::CompletionRuleTarget::Output);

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
                    device_target: None,
                }),
            ExecutionPlan::ImplementationReviewPairs { pairs, .. } => pairs
                .first()
                .map(|p| p.implementer.clone())
                .unwrap_or(ModelSlot {
                    harness: zeron_proto::HarnessId::Codex,
                    model: String::new(),
                    effort: None,
                    device_target: None,
                }),
        };
        let has_approved_pipeline = task.sdlc_overrides.is_some() || !task.sdlc_stages.is_empty();
        let resolved_stages = if has_approved_pipeline {
            task.sdlc_stages.clone()
        } else {
            settings.resolve_pipeline_for(&task.domain, &fallback_slot, &ci_commands)
        };

        let outcome = if has_approved_pipeline || !settings.sdlc_pipeline.is_empty() {
            self.run_sdlc_pipeline(
                &task,
                project_space.as_ref(),
                &rules,
                output_rules,
                &ci_commands,
                &fallback_slot,
                &resolved_stages,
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

        // Re-check if cancelled while running.
        if let Ok(snap) = self.inner.tasks.snapshot(&project_id)
            && snap
                .tasks
                .iter()
                .find(|t| t.id == task_id)
                .is_some_and(|t| t.status == TaskStatus::Cancelled)
        {
            return Ok(());
        }

        let final_status = outcome.status.clone();
        self.inner.tasks.mutate_doc(&project_id, |doc| {
            let mut latest = doc
                .get_task(&task_id)
                .ok_or_else(|| EngineError::Other("task vanished".into()))?;
            latest.attempts = outcome.attempts.clone();
            latest.selected_attempt_id = outcome.selected_attempt_id.clone();
            latest.status = outcome.status.clone();
            latest.current_stage_id = None;
            latest.current_stage_name = None;
            latest.updated_at = now_ms();
            doc.upsert_task(&latest)?;
            Ok(())
        })?;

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

    #[allow(clippy::too_many_arguments)]
    async fn run_sdlc_pipeline(
        &self,
        task: &ProjectTask,
        space: Option<&(String, String)>,
        rules: &ProjectRules,
        output_rules: &str,
        fallback_ci: &[String],
        fallback_slot: &ModelSlot,
        stages: &[ResolvedSdlcStage],
    ) -> Result<TopologyOutcome, EngineError> {
        let initial_slot = stages
            .iter()
            .find(|s| s.kind == SdlcStageKind::Work)
            .and_then(|s| s.models.first())
            .unwrap_or(fallback_slot);
        let mut attempt = self
            .init_attempt(task, "SDLC Pipeline", None, initial_slot, space)
            .await?;
        self.persist_attempt(&task.project_id, &task.id, &attempt)?;

        let mut last_work_stage: Option<&ResolvedSdlcStage> = None;

        let mut index = 0;
        let mut loops_remaining: Vec<_> = stages.iter().map(|stage| stage.max_iterations).collect();
        let mut feedback = None;
        'pipeline: while let Some(stage) = stages.get(index) {
            let loop_target = stage.loop_target.as_ref()
                .and_then(|id| stages[..index].iter().position(|candidate| &candidate.id == id));
            self.set_current_stage(&task.project_id, &task.id, Some(&stage.id), Some(&stage.name))?;

            match stage.kind {
                SdlcStageKind::Work => {
                    let slot = stage.models.first().unwrap_or(fallback_slot);
                    attempt.implementer = slot.clone();
                    self.set_task_status(&task.project_id, &task.id, TaskStatus::InProgress)?;
                    let mut prompt = build_stage_work_prompt(task, stage, output_rules, feedback.take().as_deref());
                    if stage.council && stage.models.len() > 1 {
                        let cwd = attempt.worktree_path.as_deref().map(Path::new)
                            .ok_or_else(|| EngineError::Other("Parallel stage needs a worktree".into()))?;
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
                        .run_work_stage_turn(task, attempt, slot, &prompt)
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
                    let cmds = if !stage.commands.is_empty() {
                        &stage.commands[..]
                    } else {
                        fallback_ci
                    };
                    let use_model = !stage.models.is_empty()
                        || (!stage.instructions.trim().is_empty()
                            && stage.instructions != "Deterministic build, lint, and test verification.");
                    if cmds.is_empty() && !use_model {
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
                        self.set_task_status(&task.project_id, &task.id, TaskStatus::VerifyingCi)?;
                        attempt.status = AttemptStatus::VerifyingCi;
                        self.persist_attempt(&task.project_id, &task.id, &attempt)?;

                        let ci_out = ci_gate::run_ci_gate(Path::new(&cwd), cmds).await;
                        attempt.ci_results = ci_out.results;
                        last_failure = ci_out.failure_summary;
                        let mut all_passed = ci_out.all_passed;
                        if all_passed && use_model {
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
                            let results = join_all(slots.iter().map(|slot| task_review::review_attempt(
                                &self.inner.registry, slot, &instructions, rules, task, &diff_text,
                                &attempt.ci_results, ci_try.saturating_add(1), Path::new(&cwd),
                            ))).await;
                            let verdicts = results.into_iter().collect::<Result<Vec<_>, _>>()?;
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
                        self.set_task_status(&task.project_id, &task.id, TaskStatus::InProgress)?;
                        attempt = self
                            .run_work_stage_turn(task, attempt, fix_slot, &fix_prompt)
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
                    let mut approved = false;

                    for iter in 1..=max_iters {
                        attempt.review_iteration = iter;
                        self.set_task_status(&task.project_id, &task.id, TaskStatus::InReview)?;
                        attempt.status = AttemptStatus::InReview;
                        self.persist_attempt(&task.project_id, &task.id, &attempt)?;

                        let diff_text = self.read_attempt_diff(&attempt).await;
                        let work_dir = attempt
                            .worktree_path
                            .as_deref()
                            .map(PathBuf::from)
                            .unwrap_or_else(std::env::temp_dir);
                        let rev_instr = format!("Stage: {}\n{}", stage.name, stage.instructions);
                        let slots: Vec<&ModelSlot> = if stage.council {
                            stage.models.iter().collect()
                        } else {
                            stage.models.iter().take(1).collect()
                        };
                        let rev_futs = slots.iter().map(|slot| {
                            task_review::review_attempt(
                                &self.inner.registry,
                                slot,
                                &rev_instr,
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
                            if let Ok(v) = res {
                                verdicts.push(v);
                            }
                        }
                        let quorum = if stage.council {
                            stage.quorum
                        } else {
                            CouncilQuorum::Unanimous
                        };
                        let eval = task_review::aggregate_council(verdicts, quorum);
                        attempt.review_verdicts.extend(eval.verdicts);
                        self.persist_attempt(&task.project_id, &task.id, &attempt)?;

                        if eval.approved {
                            approved = true;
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
                        self.set_task_status(&task.project_id, &task.id, TaskStatus::InProgress)?;
                        attempt = self
                            .run_work_stage_turn(task, attempt, rework_slot, &rework_prompt)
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
                                summary: format!(
                                    "Task '{}' failed while addressing '{}' feedback.",
                                    task.title, stage.name
                                ),
                            });
                        }
                    }

                    if !approved {
                        attempt.status = AttemptStatus::Failed;
                        self.persist_attempt(&task.project_id, &task.id, &attempt)?;
                        return Ok(TopologyOutcome {
                            attempts: vec![attempt],
                            selected_attempt_id: None,
                            status: TaskStatus::NeedsHumanReview,
                            summary: format!(
                                "Task '{}' did not pass '{}' within {max_iters} iterations and needs human review.",
                                task.title, stage.name
                            ),
                        });
                    }
                }
            }
            index += 1;
        }

        attempt.status = AttemptStatus::Passed;
        self.persist_attempt(&task.project_id, &task.id, &attempt)?;
        let status = if task.auto_merge {
            TaskStatus::Completed
        } else {
            TaskStatus::NeedsHumanReview
        };
        Ok(TopologyOutcome {
            attempts: vec![attempt.clone()],
            selected_attempt_id: Some(attempt.id),
            status,
            summary: format!(
                "Task '{}' completed all {} SDLC stages.",
                task.title,
                stages.len()
            ),
        })
    }

    async fn run_work_stage_turn(
        &self,
        task: &ProjectTask,
        mut attempt: AttemptRun,
        slot: &ModelSlot,
        prompt: &str,
    ) -> Result<AttemptRun, EngineError> {
        let chat_id = attempt
            .child_chat_id
            .clone()
            .ok_or_else(|| EngineError::Other("attempt missing child_chat_id".into()))?;
        let cwd = attempt
            .worktree_path
            .clone()
            .unwrap_or_else(|| std::env::temp_dir().to_string_lossy().into_owned());

        attempt.status = AttemptStatus::Running;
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
            auto_approve: true,
            access: AccessMode::FullAccess,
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
            .wait_for_child_turn(&task.project_id, &task.id, &chat_id, Path::new(&cwd))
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
            self.record_touched_paths(&task.project_id, &task.id, &paths);
        }

        attempt.status = AttemptStatus::Passed;
        Ok(attempt)
    }

    fn set_current_stage(
        &self,
        project_id: &str,
        task_id: &str,
        stage_id: Option<&str>,
        stage_name: Option<&str>,
    ) -> Result<(), EngineError> {
        self.inner.tasks.mutate_doc(project_id, |doc| {
            if let Some(mut task) = doc.get_task(task_id) {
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
        space: Option<&(String, String)>,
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
                    summary: format!("Task '{}' failed during implementation/CI.", task.title),
                });
            }

            let Some(rev_slot) = reviewer else {
                attempt.status = AttemptStatus::Passed;
                let status = if task.auto_merge {
                    TaskStatus::Completed
                } else {
                    TaskStatus::NeedsHumanReview
                };
                return Ok(TopologyOutcome {
                    attempts: vec![attempt.clone()],
                    selected_attempt_id: Some(attempt.id.clone()),
                    status,
                    summary: format!("Task '{}' passed CI and is ready.", task.title),
                });
            };

            self.set_task_status(&task.project_id, &task.id, TaskStatus::InReview)?;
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
                let status = if task.auto_merge {
                    TaskStatus::Completed
                } else {
                    TaskStatus::NeedsHumanReview
                };
                return Ok(TopologyOutcome {
                    attempts: vec![attempt.clone()],
                    selected_attempt_id: Some(attempt.id.clone()),
                    status,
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
        space: Option<&(String, String)>,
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
                let attempt = runner.init_attempt(task, &label, Some(idx as u32 + 1), slot, space).await?;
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
                summary: format!("All implementations for '{}' failed.", task.title),
            });
        }

        self.set_task_status(&task.project_id, &task.id, TaskStatus::InReview)?;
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

        let auto_complete = task.auto_merge
            && matches!(
                selection_mode,
                SelectionMode::ReviewerPicksBest | SelectionMode::SynthesizeBest
            )
            && winner_id.is_some();

        Ok(TopologyOutcome {
            attempts,
            selected_attempt_id: winner_id,
            status: if auto_complete {
                TaskStatus::Completed
            } else {
                TaskStatus::NeedsHumanReview
            },
            summary: comparison.summary,
        })
    }

    #[allow(clippy::too_many_arguments)]
    async fn run_council_topology(
        &self,
        task: &ProjectTask,
        space: Option<&(String, String)>,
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
                    summary: format!("Task '{}' failed CI before council review.", task.title),
                });
            }

            self.set_task_status(&task.project_id, &task.id, TaskStatus::InReview)?;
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
                if let Ok(v) = res {
                    verdicts.push(v);
                }
            }
            let eval = task_review::aggregate_council(verdicts, quorum);
            attempt.review_verdicts.extend(eval.verdicts);
            self.persist_attempt(&task.project_id, &task.id, &attempt)?;

            if eval.approved {
                attempt.status = AttemptStatus::Passed;
                let status = if task.auto_merge {
                    TaskStatus::Completed
                } else {
                    TaskStatus::NeedsHumanReview
                };
                return Ok(TopologyOutcome {
                    attempts: vec![attempt.clone()],
                    selected_attempt_id: Some(attempt.id.clone()),
                    status,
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
            summary: format!("Task '{}' did not achieve council quorum within {max_review} iterations.", task.title),
        })
    }

    #[allow(clippy::too_many_arguments)]
    async fn run_pairs_topology(
        &self,
        task: &ProjectTask,
        space: Option<&(String, String)>,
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
                    .init_attempt(task, &label, Some(pair.index), &pair.implementer, space)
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
        let auto_complete = task.auto_merge
            && matches!(selection_mode, SelectionMode::TaskManagerOrMetaReviewerPicks)
            && passing.is_some();

        Ok(TopologyOutcome {
            attempts,
            selected_attempt_id: passing,
            status: if auto_complete {
                TaskStatus::Completed
            } else {
                TaskStatus::NeedsHumanReview
            },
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
        space: Option<&(String, String)>,
    ) -> Result<AttemptRun, EngineError> {
        let now = now_ms();
        let attempt_id = format!("att-{}", new_id());
        let (worktree_path, branch) = match space {
            Some((_, repo_path)) => {
                let p = Path::new(repo_path);
                if self.inner.repos.is_repo(p).await {
                    let base = self
                        .inner
                        .repos
                        .current_branch(p)
                        .await
                        .unwrap_or_else(|_| "HEAD".to_owned());
                    match self.inner.repos.create_worktree(p, &base).await {
                        Ok(wt) => (Some(wt.path), Some(wt.branch)),
                        Err(_) => (Some(repo_path.clone()), None),
                    }
                } else {
                    (Some(repo_path.clone()), None)
                }
            }
            None => (None, None),
        };

        let child_chat_id = format!("task-run-{}", new_id());
        let space_id = space.map(|(id, _)| id.as_str());
        let cwd = worktree_path
            .clone()
            .or_else(|| space.map(|(_, p)| p.clone()))
            .unwrap_or_else(|| std::env::temp_dir().to_string_lossy().into_owned());
        let config = ChatConfig {
            harness: slot.harness,
            model: (!slot.model.is_empty()).then(|| slot.model.clone()),
            reasoning: None,
            model_options: serde_json::Map::new(),
            sandbox: SandboxLevel::WorkspaceWrite,
            access: AccessMode::FullAccess,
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
            id: attempt_id,
            label: label.to_owned(),
            pair_index,
            implementer: slot.clone(),
            child_chat_id: Some(child_chat_id),
            worktree_path,
            branch,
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
                auto_approve: true,
                access: AccessMode::FullAccess,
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
                .wait_for_child_turn(&task.project_id, &task.id, &chat_id, Path::new(&cwd))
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
                self.record_touched_paths(&task.project_id, &task.id, &paths);
            }

            if !task.verification.run_ci_gate || ci_commands.is_empty() {
                attempt.status = AttemptStatus::Passed;
                return Ok(attempt);
            }

            self.set_task_status(&task.project_id, &task.id, TaskStatus::VerifyingCi)?;
            attempt.status = AttemptStatus::VerifyingCi;
            self.persist_attempt(&task.project_id, &task.id, &attempt)?;

            let ci_out = ci_gate::run_ci_gate(Path::new(&cwd), ci_commands).await;
            attempt.ci_results = ci_out.results;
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
        task_id: &str,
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
                } else if saw_working && session.status == SessionStatus::Idle {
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
                        self.record_touched_paths(project_id, task_id, &paths);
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

    fn record_touched_paths(&self, project_id: &str, task_id: &str, paths: &[String]) {
        if paths.is_empty() {
            return;
        }
        let mut newly_expanded = Vec::new();
        let _ = self.inner.tasks.mutate_doc(project_id, |doc| {
            if let Some(mut task) = doc.get_task(task_id) {
                for p in paths {
                    if !task.touched_paths.contains(p) {
                        task.touched_paths.push(p.clone());
                        if !task.expected_paths.iter().any(|exp| path_matches(exp, p)) {
                            newly_expanded.push(p.clone());
                        }
                    }
                }
                if !newly_expanded.is_empty() {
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

    fn resolve_project_space(&self, project_id: &str) -> Option<(String, String)> {
        let local_device = self.inner.tasks.device_id();
        let spaces = self.inner.workspace.read_spaces().ok()?;
        spaces
            .into_iter()
            .find(|s| {
                s.device_id == local_device
                    && (s.repository_id.as_deref() == Some(project_id) || s.id == project_id)
            })
            .map(|s| (s.id, s.path))
    }

    fn set_task_status(
        &self,
        project_id: &str,
        task_id: &str,
        status: TaskStatus,
    ) -> Result<(), EngineError> {
        self.inner.tasks.mutate_doc(project_id, |doc| {
            if let Some(mut task) = doc.get_task(task_id) {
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
        self.inner.tasks.mutate_doc(project_id, |doc| {
            if let Some(mut task) = doc.get_task(task_id) {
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
        reason: &str,
    ) -> Result<(), EngineError> {
        self.set_task_status(
            project_id,
            task_id,
            TaskStatus::Failed {
                reason: reason.to_owned(),
            },
        )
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

struct TopologyOutcome {
    attempts: Vec<AttemptRun>,
    selected_attempt_id: Option<String>,
    status: TaskStatus,
    summary: String,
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
        "Implement the following task in this repository.\n\n\
         Title: {title}\n\
         Domain: {domain}\n\
         Goal: {goal}\n\n\
         Acceptance Criteria:\n{criteria}\n",
        title = task.title,
        domain = task.domain.display_label(),
        goal = task.goal,
    );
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

fn path_matches(pattern: &str, candidate: &str) -> bool {
    let p = pattern.trim().trim_end_matches('*');
    candidate == pattern || (!p.is_empty() && candidate.starts_with(p))
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}
