//! Project-scoped task pool host (`project-tasks1` Loro CRDT doc + settings + `.zeron/project.toml`).
//!
//! The task pool is persisted in `DocsStore` and supplies execution inputs.
//! The M1 multiplayer display uses the separate `shared_board` module.

use std::collections::{BTreeMap, HashMap};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};

use serde::{Deserialize, Serialize};
use tokio::sync::{broadcast, watch};
use zeron_doc::{
    MessagePart, MessageRole, MessageStatus, ProjectTasksDoc, SessionMessageEntry,
    project_tasks_doc_id,
};
use zeron_proto::{
    AttemptStatus, BoardRetentionPolicy, ConflictAction, ConflictId, ConflictStatus,
    DependencyEdge, DependencyKind, DependencyResolution, DependencySource, DependencyWaiver,
    ExecutionPlan, IntegrationReceipt, IntegrationStatus, ModelSlot, PendingEffect, ProjectId,
    ProjectRules, ProjectTask, ProjectTasksSnapshot, ProposalId, ProposalStageLoop,
    ProposalStageOverride, ProposalTrack, SdlcStage, SdlcStageKind, StopIntent, StopState,
    TaskClosure, TaskClosureKind, TaskConflict, TaskDomain, TaskId, TaskManagerLease,
    TaskRoleSettings, TaskSettings, TaskStatus, TrackCheckStep, TrackProcess, VerificationPolicy,
};
use zeron_sync::DocsStore;

use crate::doc_host::DocHost;
use crate::{EngineError, new_id, now_ms};

const TASK_SETTINGS_FILE: &str = "task-settings.json";
const PROJECT_TOML_REL: &str = ".zeron/project.toml";

/// Internal event bus driving `TaskManager` and `TaskRunner`.
#[derive(Debug, Clone)]
pub enum ProjectTaskEvent {
    TasksApproved {
        project_id: ProjectId,
        task_ids: Vec<TaskId>,
    },
    TasksQueued {
        project_id: ProjectId,
        task_ids: Vec<TaskId>,
    },
    TaskScopeExpanded {
        project_id: ProjectId,
        task_id: TaskId,
        new_paths: Vec<String>,
    },
    TaskSettled {
        project_id: ProjectId,
        task_id: TaskId,
    },
    ConflictResolved {
        project_id: ProjectId,
        conflict_id: ConflictId,
    },
    TaskCancelled {
        project_id: ProjectId,
        task_id: TaskId,
    },
    TaskStopRequested {
        project_id: ProjectId,
        task_id: TaskId,
        attempt_generation: u64,
    },
    SnapshotUpdated {
        project_id: ProjectId,
    },
}

/// Evaluation state of a single dependency edge on a task.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum DependencyState {
    Satisfied,
    WaitingForRevision {
        target_ref: String,
        required_revision: Option<String>,
    },
    WrongTarget {
        required_target_ref: String,
        actual_target_ref: String,
    },
    WaitingForOutcome,
    WaitingForHold,
    UnresolvedCancelled,
    LegacyUnclear,
    Waived,
}

impl DependencyState {
    pub fn is_satisfied(&self) -> bool {
        matches!(self, Self::Satisfied | Self::Waived)
    }
}

/// Evaluated dependency edge pairing the edge metadata with its current readiness state.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DependencyEvaluation {
    pub edge: DependencyEdge,
    pub state: DependencyState,
    pub reason: String,
}

/// User actions for resolving an unresolved dependency edge.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum DependencyResolutionAction {
    Wait,
    ProceedAnyway {
        #[serde(default)]
        note: Option<String>,
    },
    Redirect {
        replacement_task_id: TaskId,
    },
    CancelTask,
}

const DEFAULT_TARGET_REF: &str = "main";
const MS_PER_DAY: i64 = 86_400_000;

/// Normalize a task's effective dependency edges, treating legacy `declared_deps`
/// as `TargetRevision` on `target_ref` (default `"main"`) and legacy `manager_deps`
/// as `SchedulingHold`.
pub fn effective_dependency_edges(task: &ProjectTask) -> Vec<DependencyEdge> {
    let default_ref = task
        .target_ref
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(DEFAULT_TARGET_REF)
        .to_owned();
    let mut edges: Vec<DependencyEdge> = Vec::new();
    let mut seen: std::collections::HashSet<String> = std::collections::HashSet::new();
    for edge in &task.dependency_edges {
        if seen.insert(edge.prerequisite_task_id.clone()) {
            edges.push(edge.clone());
        }
    }
    for dep_id in &task.declared_deps {
        if seen.insert(dep_id.clone()) {
            edges.push(DependencyEdge {
                prerequisite_task_id: dep_id.clone(),
                kind: DependencyKind::TargetRevision,
                source: DependencySource::Declared,
                required_target_ref: Some(default_ref.clone()),
                required_revision: None,
                waiver: None,
                resolution: None,
            });
        }
    }
    for dep_id in &task.manager_deps {
        if seen.insert(dep_id.clone()) {
            edges.push(DependencyEdge {
                prerequisite_task_id: dep_id.clone(),
                kind: DependencyKind::SchedulingHold,
                source: DependencySource::Manager,
                required_target_ref: None,
                required_revision: None,
                waiver: None,
                resolution: None,
            });
        }
    }
    edges
}

/// Evaluate all effective dependency edges for `task` against `all_tasks`.
pub fn evaluate_task_dependencies(
    task: &ProjectTask,
    all_tasks: &[ProjectTask],
) -> Vec<DependencyEvaluation> {
    let by_id: HashMap<&str, &ProjectTask> = all_tasks
        .iter()
        .map(|t| (t.id.as_str(), t))
        .collect();
    let default_ref = task
        .target_ref
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(DEFAULT_TARGET_REF);

    effective_dependency_edges(task)
        .into_iter()
        .map(|edge| {
            if edge.waiver.is_some() {
                return DependencyEvaluation {
                    reason: "Allowed to proceed by explicit exception.".into(),
                    edge,
                    state: DependencyState::Waived,
                };
            }
            let prereq = by_id.get(edge.prerequisite_task_id.as_str()).copied();
            match edge.kind {
                DependencyKind::SchedulingHold => match prereq {
                    Some(p) if matches!(p.status, TaskStatus::Completed | TaskStatus::Cancelled) => {
                        DependencyEvaluation {
                            reason: "Scheduling hold released.".into(),
                            edge,
                            state: DependencyState::Satisfied,
                        }
                    }
                    Some(p) => DependencyEvaluation {
                        reason: format!("Waiting for '{}' to release this checkout.", p.title),
                        edge,
                        state: DependencyState::WaitingForHold,
                    },
                    None => DependencyEvaluation {
                        reason: "Prerequisite task is no longer present.".into(),
                        edge,
                        state: DependencyState::UnresolvedCancelled,
                    },
                },
                DependencyKind::DeliveredOutcome => match prereq {
                    Some(p) if p.status == TaskStatus::Completed && p.delivered_outcome.is_some() => {
                        DependencyEvaluation {
                            reason: format!("Outcome delivered by '{}'.", p.title),
                            edge,
                            state: DependencyState::Satisfied,
                        }
                    }
                    Some(p) if p.status == TaskStatus::Cancelled => DependencyEvaluation {
                        reason: format!("'{}' was cancelled before delivering its outcome.", p.title),
                        edge,
                        state: DependencyState::UnresolvedCancelled,
                    },
                    Some(p) => DependencyEvaluation {
                        reason: format!("Waiting for '{}' to deliver its outcome.", p.title),
                        edge,
                        state: DependencyState::WaitingForOutcome,
                    },
                    None => DependencyEvaluation {
                        reason: "Prerequisite task is no longer present.".into(),
                        edge,
                        state: DependencyState::UnresolvedCancelled,
                    },
                },
                DependencyKind::TargetRevision => {
                    let target_ref = edge
                        .required_target_ref
                        .as_deref()
                        .filter(|s| !s.trim().is_empty())
                        .unwrap_or(default_ref)
                        .to_owned();
                    let Some(p) = prereq else {
                        return DependencyEvaluation {
                            reason: format!("Prerequisite is missing; still needs revision on {target_ref}."),
                            edge,
                            state: DependencyState::UnresolvedCancelled,
                        };
                    };
                    let required_rev = edge
                        .required_revision
                        .clone()
                        .or_else(|| p.selected_candidate_revision.clone());
                    let matching_receipt = p.integration_receipts.iter().find(|r| {
                        r.verified
                            && r.target_ref == target_ref
                            && match required_rev.as_deref() {
                                Some(rev) => r.candidate_revision == rev,
                                None => true,
                            }
                    });
                    if let Some(receipt) = matching_receipt {
                        let undo = crate::task_git::revert_id(&p.id, &receipt.candidate_revision, &target_ref);
                        if by_id.get(undo.as_str()).is_some_and(|t| t.integration_receipts.iter().any(|r| r.verified && r.target_ref == target_ref)) {
                            return DependencyEvaluation {
                                reason: format!("{} was reverted on {target_ref}. Review the prerequisite.", p.title),
                                state: DependencyState::WaitingForRevision { target_ref, required_revision: required_rev },
                                edge,
                            };
                        }
                        return DependencyEvaluation {
                            reason: format!(
                                "{target_ref} contains {}. Requirement met.",
                                receipt.candidate_revision
                            ),
                            edge,
                            state: DependencyState::Satisfied,
                        };
                    }
                    if let Some(wrong) = p.integration_receipts.iter().find(|r| {
                        r.verified
                            && r.target_ref != target_ref
                            && match required_rev.as_deref() {
                                Some(rev) => r.candidate_revision == rev,
                                None => true,
                            }
                    }) {
                        return DependencyEvaluation {
                            reason: format!(
                                "{} is on {} only; waiting for {target_ref}.",
                                wrong.candidate_revision, wrong.target_ref
                            ),
                            edge,
                            state: DependencyState::WrongTarget {
                                required_target_ref: target_ref,
                                actual_target_ref: wrong.target_ref.clone(),
                            },
                        };
                    }
                    if p.status == TaskStatus::Cancelled {
                        return DependencyEvaluation {
                            reason: format!(
                                "'{}' was cancelled; still needs revision on {target_ref}.",
                                p.title
                            ),
                            edge,
                            state: DependencyState::UnresolvedCancelled,
                        };
                    }
                    if p.status == TaskStatus::Completed
                        && p.selected_candidate_revision.is_none()
                        && p.integration_receipts.is_empty()
                    {
                        return DependencyEvaluation {
                            reason: "The earlier record has no target revision.".into(),
                            edge,
                            state: DependencyState::LegacyUnclear,
                        };
                    }
                    let reason = match required_rev.as_deref() {
                        Some(rev) => format!("Waiting for '{}' ({rev}) on {target_ref}.", p.title),
                        None => format!("Waiting for '{}' on {target_ref}.", p.title),
                    };
                    DependencyEvaluation {
                        reason,
                        edge,
                        state: DependencyState::WaitingForRevision {
                            target_ref,
                            required_revision: required_rev,
                        },
                    }
                }
            }
        })
        .collect()
}

/// True when every effective dependency edge on `task` is satisfied or explicitly waived.
pub fn dependencies_satisfied(task: &ProjectTask, all_tasks: &[ProjectTask]) -> bool {
    evaluate_task_dependencies(task, all_tasks)
        .iter()
        .all(|eval| eval.state.is_satisfied())
}

fn validate_board_retention(policy: &BoardRetentionPolicy) -> Result<(), EngineError> {
    if let BoardRetentionPolicy::AfterDays { days } = policy
        && *days == 0
    {
        return Err(EngineError::Other("Enter at least one day.".into()));
    }
    Ok(())
}

/// Input item for `ProposeSubtasks` / `CreateProjectTask`.
#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProposedTaskInput {
    pub title: String,
    #[serde(default)]
    pub domain: TaskDomain,
    #[serde(default)]
    pub goal: String,
    #[serde(default)]
    pub acceptance_criteria: Vec<String>,
    #[serde(default)]
    pub architectural_assumptions: Vec<String>,
    #[serde(default)]
    pub expected_paths: Vec<String>,
    /// Batch indices (`0`, `1`, ...) or existing `TaskId` strings.
    #[serde(default)]
    pub depends_on: Vec<serde_json::Value>,
    #[serde(default)]
    pub execution: Option<ExecutionPlan>,
    #[serde(default)]
    pub verification: Option<VerificationPolicy>,
    #[serde(default)]
    pub auto_merge: Option<bool>,
    #[serde(default)]
    pub priority: Option<u8>,
}

/// Editable fields for `UpdateProjectTask`.
#[derive(Debug, Clone, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct ProjectTaskPatch {
    pub expected_version: Option<u64>,
    pub title: Option<String>,
    pub domain: Option<TaskDomain>,
    pub goal: Option<String>,
    pub acceptance_criteria: Option<Vec<String>>,
    pub architectural_assumptions: Option<Vec<String>>,
    pub expected_paths: Option<Vec<String>>,
    pub declared_deps: Option<Vec<TaskId>>,
    pub execution: Option<ExecutionPlan>,
    pub workflow_id: Option<String>,
    pub stage_model: Option<ProjectTaskStageModelPatch>,
    pub stage_settings: Option<ProjectTaskStageSettingsPatch>,
    pub track_edit: Option<ProposalTrackEdit>,
    pub review_passes: Option<u8>,
    pub verification: Option<VerificationPolicy>,
    pub auto_merge: Option<bool>,
    pub priority: Option<u8>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum ProposalTrackEdit {
    Add { model: ModelSlot },
    AddTrack {
        workflow_id: String,
        #[serde(default)]
        name: String,
        #[serde(default)]
        stages: Vec<zeron_proto::ResolvedSdlcStage>,
        #[serde(default)]
        implementer: Option<ModelSlot>,
    },
    AddCandidate {
        #[serde(default)]
        workflow_id: Option<String>,
        #[serde(default)]
        candidate_label: Option<String>,
        model: ModelSlot,
    },
    SetStages {
        track_id: u32,
        stages: Vec<zeron_proto::ResolvedSdlcStage>,
    },
    Remove { track_id: u32 },
    SetImplementer { track_id: u32, model: ModelSlot },
    SetImplementers { track_id: u32, models: Vec<ModelSlot>, council: Option<bool> },
    SetProcess { track_id: u32, stage_id: String, process: Option<TrackProcess> },
}

fn edit_proposal_track(task: &mut ProjectTask, edit: ProposalTrackEdit) -> Result<(), EngineError> {
    if task.sdlc_tracks.is_empty() {
        task.sdlc_tracks.push(ProposalTrack { id: 1, ..Default::default() });
    }
    let tracks = &mut task.sdlc_tracks;
    let track = |id| tracks.iter().position(|track| track.id == id)
        .ok_or_else(|| EngineError::Other("This implementation track is unavailable.".into()));
    match edit {
        ProposalTrackEdit::Add { model } => {
            let id = tracks.iter().map(|track| track.id).max().unwrap_or(1)
                .checked_add(1).ok_or_else(|| EngineError::Other("No more track IDs are available.".into()))?;
            tracks.push(ProposalTrack { id, implementer: Some(model), ..Default::default() });
        }
        ProposalTrackEdit::AddTrack { workflow_id, name, stages, implementer } => {
            let id = tracks.iter().map(|track| track.id).max().unwrap_or(1)
                .checked_add(1).ok_or_else(|| EngineError::Other("No more track IDs are available.".into()))?;
            tracks.push(ProposalTrack {
                id,
                name,
                workflow_id: Some(workflow_id),
                candidate_label: Some("Candidate 1".into()),
                stages,
                implementer,
                ..Default::default()
            });
        }
        ProposalTrackEdit::AddCandidate { workflow_id, candidate_label, model } => {
            let id = tracks.iter().map(|track| track.id).max().unwrap_or(1)
                .checked_add(1).ok_or_else(|| EngineError::Other("No more track IDs are available.".into()))?;
            let template = tracks.iter().find(|t| workflow_id.is_none() || t.workflow_id == workflow_id);
            let name = template.map(|t| t.name.clone()).unwrap_or_default();
            let stages = template.map(|t| t.stages.clone()).unwrap_or_default();
            let wf = workflow_id.or_else(|| template.and_then(|t| t.workflow_id.clone()));
            tracks.push(ProposalTrack {
                id,
                name,
                workflow_id: wf,
                candidate_label,
                stages,
                implementer: Some(model),
                ..Default::default()
            });
        }
        ProposalTrackEdit::SetStages { track_id, stages } => {
            let index = track(track_id)?;
            tracks[index].stages = stages;
        }
        ProposalTrackEdit::Remove { track_id } => {
            let index = track(track_id)?;
            if index == 0 {
                return Err(EngineError::Other("The first implementation track is required.".into()));
            }
            tracks.remove(index);
        }
        ProposalTrackEdit::SetImplementer { track_id, model } => {
            let index = track(track_id)?;
            tracks[index].implementer = Some(model.clone());
            if !tracks[index].implementers.is_empty() {
                tracks[index].implementers[0] = model;
            }
        }
        ProposalTrackEdit::SetImplementers { track_id, models, council } => {
            if models.is_empty() {
                return Err(EngineError::Other("Choose at least one implementation model.".into()));
            }
            let index = track(track_id)?;
            tracks[index].implementer = models.first().cloned();
            tracks[index].implementers = models;
            if let Some(council) = council {
                tracks[index].implementer_council = council;
            }
        }
        ProposalTrackEdit::SetProcess { track_id, stage_id, process } => {
            let index = track(track_id)?;
            let stage_index = task.sdlc_stages.iter().position(|stage| stage.id == stage_id)
                .ok_or_else(|| EngineError::Other("This task has no matching SDLC stage.".into()))?;
            if let Some(process) = process {
                let (kind, failure, valid) = match &process {
                    TrackProcess::Check { steps, failure } => (SdlcStageKind::Check, failure,
                        !steps.is_empty() && steps.iter().all(|step| match step {
                            TrackCheckStep::Command { command } => !command.trim().is_empty(),
                            TrackCheckStep::Model { instructions, .. } => !instructions.trim().is_empty(),
                        })),
                    TrackProcess::Review { reviewers, failure, .. } =>
                        (SdlcStageKind::Review, failure, !reviewers.is_empty()),
                };
                if task.sdlc_stages[stage_index].kind != kind || !valid {
                    return Err(EngineError::Other("Complete the process steps for this stage.".into()));
                }
                if let Some(target) = &failure.target
                    && (failure.max_iterations == 0 || !task.sdlc_stages[..stage_index].iter().any(|stage| &stage.id == target))
                {
                    return Err(EngineError::Other("A loop must target an earlier stage and run at least once.".into()));
                }
                tracks[index].processes.insert(stage_id, process);
            } else {
                tracks[index].processes.remove(&stage_id);
            }
        }
    }
    Ok(())
}

/// Update one model on a task's resolved stage without replacing pipeline metadata.
#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProjectTaskStageModelPatch {
    pub stage_id: String,
    pub index: usize,
    pub model: Option<ModelSlot>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProjectTaskStageSettingsPatch {
    pub stage_id: String,
    pub council: Option<bool>,
    pub quorum: Option<zeron_proto::CouncilQuorum>,
    pub loop_settings: Option<ProposalStageLoop>,
}

/// `.zeron/project.toml` on-disk schema.
#[derive(Debug, Clone, Default, Deserialize, Serialize)]
#[serde(default)]
struct ProjectTomlFile {
    architecture_invariants: Option<String>,
    ci_commands: Option<Vec<String>>,
    domain_ci_commands: Option<BTreeMap<String, Vec<String>>>,
    protected_paths: Option<Vec<String>>,
}

fn validate_plan(doc: &ProjectTasksDoc, changes: &[ProjectTask]) -> Result<(), EngineError> {
    let mut tasks = doc.snapshot().tasks;
    tasks.retain(|old| !changes.iter().any(|t| t.id == old.id));
    tasks.extend_from_slice(changes);
    let cycles = crate::task_manager::find_cycle_task_ids(&tasks);
    let titles: Vec<_> = tasks.iter().filter(|t| cycles.contains(&t.id)).map(|t| t.title.as_str()).collect();
    for task in changes {
        if cycles.contains(&task.id) {
            return Err(EngineError::Other(format!("Dependency cycle involving {}", titles.join(", "))));
        }
        for dep in &task.declared_deps {
            if !tasks.iter().any(|other| &other.id == dep) {
                return Err(EngineError::Other(format!("{} needs missing task {dep}", task.title)));
            }
        }
        if task.verification.commands.iter().any(|c| c.trim().is_empty()) {
            return Err(EngineError::Other("Remove blank verification commands.".into()));
        }
    }
    Ok(())
}

struct OpenProjectDoc {
    doc: ProjectTasksDoc,
    tx: watch::Sender<ProjectTasksSnapshot>,
}

struct Inner {
    store: Arc<DocsStore>,
    doc_host: DocHost,
    settings_path: PathBuf,
    decisions_path: Mutex<PathBuf>,
    device_id: String,
    user_id: String,
    settings: Mutex<TaskSettings>,
    docs: Mutex<HashMap<ProjectId, OpenProjectDoc>>,
    events: broadcast::Sender<ProjectTaskEvent>,
    /// Optional outbound sync hook attached when online (`ProjectRoom` DO).
    sync_hook: Mutex<Option<Arc<dyn Fn(&str, Vec<u8>) + Send + Sync>>>,
}

#[derive(Clone)]
pub struct ProjectTasksHost {
    inner: Arc<Inner>,
}

impl ProjectTasksHost {
    pub fn open(
        data_dir: &Path,
        store: Arc<DocsStore>,
        doc_host: DocHost,
        device_id: impl Into<String>,
        user_id: impl Into<String>,
    ) -> Self {
        let settings_path = data_dir.join(TASK_SETTINGS_FILE);
        let settings = load_settings(&settings_path);
        let (events, _) = broadcast::channel(256);
        Self {
            inner: Arc::new(Inner {
                store,
                doc_host,
                settings_path,
                decisions_path: Mutex::new(data_dir.join("task-decisions.json")),
                device_id: device_id.into(),
                user_id: user_id.into(),
                settings: Mutex::new(settings),
                docs: Mutex::new(HashMap::new()),
                events,
                sync_hook: Mutex::new(None),
            }),
        }
    }

    pub(crate) fn checks_dir(&self) -> PathBuf {
        self.inner.settings_path.with_file_name("task-checks")
    }

    pub(crate) fn decisions(&self, task: &ProjectTask, request: Option<crate::task_context::Request>)
        -> Result<Vec<crate::task_context::Decision>, EngineError> {
        crate::task_context::decisions(&lock(&self.inner.decisions_path), task, request)
    }

    pub fn subscribe_events(&self) -> broadcast::Receiver<ProjectTaskEvent> {
        self.inner.events.subscribe()
    }

    pub fn emit_event(&self, event: ProjectTaskEvent) {
        let _ = self.inner.events.send(event);
    }

    pub fn set_sync_hook(&self, hook: Arc<dyn Fn(&str, Vec<u8>) + Send + Sync>) {
        *lock(&self.inner.sync_hook) = Some(hook);
    }

    pub fn device_id(&self) -> &str {
        &self.inner.device_id
    }

    pub fn user_id(&self) -> &str {
        &self.inner.user_id
    }

    // ── Settings ─────────────────────────────────────────────────────────────

    pub fn settings(&self) -> TaskSettings {
        lock(&self.inner.settings).clone()
    }

    pub fn effective_settings(&self, project_id: &str) -> TaskRoleSettings {
        let settings = lock(&self.inner.settings);
        let mut role = settings.with_effective_completion_rules(project_id);
        role.create_task_branches = role.create_task_branches.or(settings.global.create_task_branches);
        if role.sdlc_pipeline.is_empty() {
            role.sdlc_pipeline.clone_from(&settings.global.sdlc_pipeline);
        }
        if role.workflows.is_empty() {
            role.workflows.clone_from(&settings.global.workflows);
        }
        if role.active_workflow_id.is_none() {
            role.active_workflow_id.clone_from(&settings.global.active_workflow_id);
        }
        if role.slants.is_empty() {
            role.slants.clone_from(&settings.global.slants);
        }
        role
    }

    pub fn set_settings(&self, settings: TaskSettings) -> Result<TaskSettings, EngineError> {
        self.save_settings(settings, false)
    }

    pub fn set_model_settings(&self, settings: TaskSettings) -> Result<TaskSettings, EngineError> {
        self.save_settings(settings, true)
    }

    fn save_settings(&self, mut settings: TaskSettings, preserve_rules: bool) -> Result<TaskSettings, EngineError> {
        validate_board_retention(&settings.global.board_retention)?;
        for role in settings.per_project.values() {
            validate_board_retention(&role.board_retention)?;
        }
        let mut current = lock(&self.inner.settings);
        // The scoped RPC alone writes execution defaults. Legacy callers save
        // the entire model settings document and may omit these preferences.
        settings.execution = current.execution.clone();
        settings.auto_queue_projects = current.auto_queue_projects.clone();
        if preserve_rules {
            settings.global.completion_rules = current.global.completion_rules.clone();
            for (id, role) in &current.per_project {
                if role.completion_rules.is_some() {
                    settings.per_project.entry(id.clone()).or_insert_with(|| role.clone())
                        .completion_rules = role.completion_rules.clone();
                }
            }
            for (id, role) in &mut settings.per_project {
                if !current.per_project.contains_key(id) {
                    role.completion_rules = None;
                }
            }
        }
        persist_settings(&self.inner.settings_path, &settings)?;
        *current = settings.clone();
        drop(current);
        for (project_id, open) in lock(&self.inner.docs).iter() {
            open.tx.send_replace(self.preview_snapshot(project_id, open.doc.snapshot()));
        }
        Ok(settings)
    }

    pub fn set_execution_default(
        &self,
        project: Option<&str>,
        change: impl FnOnce(&mut zeron_proto::TaskExecutionPreferences),
    ) -> Result<TaskSettings, EngineError> {
        let mut current = lock(&self.inner.settings);
        let mut next = current.clone();
        let preferences = match project {
            Some(id) => next.execution.per_project.entry(id.to_owned()).or_default(),
            None => &mut next.execution.global,
        };
        change(preferences);
        if let Some(id) = project
            && *preferences == zeron_proto::TaskExecutionPreferences::default()
        {
            next.execution.per_project.remove(id);
        }
        persist_settings(&self.inner.settings_path, &next)?;
        *current = next.clone();
        Ok(next)
    }

    pub fn update_completion_rules(
        &self,
        project_id: Option<&str>,
        copy_from_project_id: Option<&str>,
        id: &str,
        rule: Option<zeron_proto::CompletionRule>,
    ) -> Result<TaskSettings, EngineError> {
        let mut current = lock(&self.inner.settings);
        let mut next = current.clone();
        let mut rules = next
            .with_effective_completion_rules(copy_from_project_id.or(project_id).unwrap_or(""))
            .completion_rules
            .unwrap_or_default();
        if copy_from_project_id.is_none() {
            if let Some(rule) = rule {
                rules.insert(id.to_owned(), rule);
            } else {
                rules.remove(id);
            }
        }
        let target = if let Some(project_id) = project_id {
            let mut fallback = next.global.clone();
            fallback.completion_rules = None;
            next.per_project.entry(project_id.to_owned()).or_insert(fallback)
        } else {
            &mut next.global
        };
        target.completion_rules = Some(rules);
        persist_settings(&self.inner.settings_path, &next)?;
        *current = next.clone();
        Ok(next)
    }

    pub fn set_automatic_queue(
        &self,
        project_id: &str,
        enabled: bool,
    ) -> Result<TaskSettings, EngineError> {
        let mut current = lock(&self.inner.settings);
        let mut next = current.clone();
        if enabled {
            next.auto_queue_projects.insert(project_id.to_owned());
        } else {
            next.auto_queue_projects.remove(project_id);
        }
        persist_settings(&self.inner.settings_path, &next)?;
        *current = next.clone();
        Ok(next)
    }

    // ── Doc lifecycle & watch ────────────────────────────────────────────────

    fn ensure_open(&self, project_id: &str) -> Result<ProjectTasksSnapshot, EngineError> {
        let mut docs = lock(&self.inner.docs);
        if let Some(open) = docs.get(project_id) {
            return Ok(open.tx.borrow().clone());
        }
        let doc_id = project_tasks_doc_id(project_id);
        let doc = match self.inner.store.load_snapshot(&doc_id)? {
            Some(bytes) if !bytes.is_empty() => {
                let loaded = ProjectTasksDoc::from_snapshot(&bytes)?;
                if loaded.project_id().is_empty() {
                    let fresh = ProjectTasksDoc::init(project_id)?;
                    fresh.import_bytes(&bytes)?;
                    fresh
                } else {
                    loaded
                }
            }
            _ => ProjectTasksDoc::init(project_id)?,
        };
        // No in-memory runner owns an attempt when a document is first opened.
        // Keep its workspace and history, but never replay an uncertain write.
        let mut interrupted = Vec::new();
        for mut task in doc.snapshot().tasks {
            if !task.status.is_running() || task.host_device_id != self.inner.device_id {
                continue;
            }
            task.status = TaskStatus::NeedsHumanReview;
            task.manager_note = Some("Interrupted before completion. Inspect the retained workspace before retrying.".into());
            task.stop_intent = Some(StopIntent {
                state: StopState::Paused,
                actor: self.inner.user_id.clone(),
                requested_at: now_ms(),
                attempt_generation: task.attempt_generation,
            });
            task.version = task.version.saturating_add(1);
            task.updated_at = now_ms();
            interrupted.push(task);
        }
        if !interrupted.is_empty() {
            doc.upsert_tasks(&interrupted)?;
            self.inner.store.save_snapshot(&doc_id, &doc.export_snapshot()?)?;
        }
        let snap = self.preview_snapshot(project_id, doc.snapshot());
        let (tx, _rx) = watch::channel(snap.clone());
        docs.insert(project_id.to_owned(), OpenProjectDoc { doc, tx });
        Ok(snap)
    }

    pub fn watch_project(
        &self,
        project_id: &str,
    ) -> Result<watch::Receiver<ProjectTasksSnapshot>, EngineError> {
        self.ensure_open(project_id)?;
        let docs = lock(&self.inner.docs);
        let open = docs
            .get(project_id)
            .ok_or_else(|| EngineError::Other("project doc missing after open".into()))?;
        Ok(open.tx.subscribe())
    }

    pub fn snapshot(&self, project_id: &str) -> Result<ProjectTasksSnapshot, EngineError> {
        self.ensure_open(project_id)
    }

    fn preview_snapshot(
        &self,
        project_id: &str,
        mut snapshot: ProjectTasksSnapshot,
    ) -> ProjectTasksSnapshot {
        let settings = self.effective_settings(project_id);
        for task in &mut snapshot.tasks {
            Self::resolve_proposal_pipeline(task, &settings);
        }
        snapshot
    }

    fn resolve_proposal_pipeline(task: &mut ProjectTask, settings: &TaskRoleSettings) {
        if task.status != TaskStatus::Proposed {
            return;
        }
        let Ok(implementer) = primary_implementer_of(&task.execution) else {
            return;
        };
        let workflow = task
            .workflow_id
            .as_deref()
            .and_then(|id| settings.find_workflow(id));
        let default_pipeline = if settings.sdlc_pipeline.is_empty() {
            default_proposal_pipeline(task)
        } else {
            settings.sdlc_pipeline.clone()
        };
        let overrides = task.sdlc_overrides.get_or_insert_with(|| {
            task.sdlc_stages.iter().map(|old| (
                old.id.clone(),
                ProposalStageOverride { models: Some(old.models.clone()), ..Default::default() },
            )).collect()
        });
        let resolve_stages = |stages: &[SdlcStage]| {
            let mut track_settings = settings.clone();
            track_settings.sdlc_pipeline = if stages.is_empty() {
                default_pipeline.clone()
            } else {
                stages.to_vec()
            };
            let mut resolved = track_settings.resolve_pipeline_for(
                &task.domain, &implementer, &task.verification.commands,
            );
            let mut earlier = std::collections::HashSet::new();
            for stage in &mut resolved {
                if let Some(edit) = overrides.get(&stage.id) {
                    if let Some(models) = &edit.models {
                        stage.models.clone_from(models);
                    }
                    if let Some(council) = edit.council {
                        stage.council = council;
                    }
                    if let Some(quorum) = edit.quorum {
                        stage.quorum = quorum;
                    }
                    if let Some(loop_settings) = &edit.loop_settings {
                        stage.loop_target.clone_from(&loop_settings.target);
                        stage.max_iterations = loop_settings.max_iterations;
                    }
                }
                if stage.loop_target.as_ref().is_some_and(|target| !earlier.contains(target)) {
                    stage.loop_target = None;
                }
                earlier.insert(stage.id.clone());
            }
            resolved
        };

        // First-class `SlantConfig` expansion: each track binds a workflow, each candidate runs
        // that workflow with its own model assignments (downstream stages synced from Candidate 1
        // when `sync_downstream` is true).
        let slant_key = task.domain.as_key();
        if let Some(slant) = settings.slants.get(&slant_key)
            && !slant.tracks.is_empty()
            && task.sdlc_tracks.is_empty()
        {
            let mut next_id = 1u32;
            let mut expanded = Vec::new();
            for binding in &slant.tracks {
                let wf = settings.find_workflow(&binding.workflow_id);
                let wf_name = wf.map(|w| w.name.clone()).unwrap_or_else(|| binding.workflow_id.clone());
                let base_stages = resolve_stages(wf.map(|w| w.effective_stages()).unwrap_or(&[]));
                let primary_models = binding.candidates.first().map(|c| &c.stage_models);
                let candidates: Vec<&zeron_proto::SlantCandidate> = binding.candidates.iter().collect();
                if candidates.is_empty() {
                    let impl_slot = base_stages
                        .iter()
                        .find(|st| st.kind == SdlcStageKind::Work)
                        .and_then(|st| st.models.first().cloned())
                        .or_else(|| Some(implementer.clone()));
                    expanded.push(ProposalTrack {
                        id: next_id,
                        name: wf_name,
                        workflow_id: Some(binding.workflow_id.clone()),
                        candidate_label: Some("Candidate 1".into()),
                        stages: base_stages,
                        implementer: impl_slot,
                        ..Default::default()
                    });
                    next_id += 1;
                } else {
                    for (cand_idx, cand) in candidates.iter().enumerate() {
                        let mut stages = base_stages.clone();
                        for stage in &mut stages {
                            let assigned = cand.stage_models.get(&stage.id).filter(|m| !m.is_empty());
                            let synced = if binding.sync_downstream && stage.kind != SdlcStageKind::Work {
                                primary_models.and_then(|pm| pm.get(&stage.id)).filter(|m| !m.is_empty())
                            } else {
                                None
                            };
                            if let Some(models) = synced.or(assigned) {
                                stage.models.clone_from(models);
                            }
                        }
                        let work_models = stages
                            .iter()
                            .find(|st| st.kind == SdlcStageKind::Work)
                            .map(|st| st.models.clone())
                            .unwrap_or_default();
                        let label = if cand.label.trim().is_empty() {
                            format!("Candidate {}", cand_idx + 1)
                        } else {
                            cand.label.clone()
                        };
                        expanded.push(ProposalTrack {
                            id: next_id,
                            name: wf_name.clone(),
                            workflow_id: Some(binding.workflow_id.clone()),
                            candidate_label: Some(label),
                            stages,
                            implementer: work_models.first().cloned().or_else(|| Some(implementer.clone())),
                            implementers: if work_models.len() > 1 { work_models } else { Vec::new() },
                            ..Default::default()
                        });
                        next_id += 1;
                    }
                }
            }
            if let Some(first) = expanded.first() {
                task.sdlc_stages.clone_from(&first.stages);
                if task.workflow_id.is_none() {
                    task.workflow_id.clone_from(&first.workflow_id);
                }
            }
            task.sdlc_tracks = expanded;
            return;
        }

        let resolve = |track: Option<&zeron_proto::WorkflowTrack>| {
            resolve_stages(track.map_or(&[], |t| t.sdlc_pipeline.as_slice()))
        };
        let first_wf_stages = workflow.map(|wf| wf.effective_stages()).unwrap_or(&[]);
        task.sdlc_stages = if !first_wf_stages.is_empty() {
            resolve_stages(first_wf_stages)
        } else {
            resolve(workflow.and_then(|wf| wf.tracks.first()))
        };
        for track in &mut task.sdlc_tracks {
            if let Some(authored) = track.id.checked_sub(1)
                .and_then(|index| workflow?.tracks.get(index as usize))
            {
                track.name.clone_from(&authored.name);
                track.stages = resolve(Some(authored));
            } else if let Some(wf_id) = &track.workflow_id
                && let Some(wf) = settings.find_workflow(wf_id)
                && track.stages.is_empty()
            {
                track.name.clone_from(&wf.name);
                track.stages = resolve_stages(wf.effective_stages());
            }
        }
    }

    pub fn list_open_project_ids(&self) -> Vec<ProjectId> {
        lock(&self.inner.docs).keys().cloned().collect()
    }

    pub fn export_snapshot_bytes(&self, project_id: &str) -> Result<Vec<u8>, EngineError> {
        self.ensure_open(project_id)?;
        let docs = lock(&self.inner.docs);
        let open = docs
            .get(project_id)
            .ok_or_else(|| EngineError::Other("project doc missing".into()))?;
        Ok(open.doc.export_snapshot()?)
    }

    /// Mutate one project's `ProjectTasksDoc`, persist snapshot, notify watchers, and push sync delta.
    pub fn mutate_doc<F, R>(&self, project_id: &str, f: F) -> Result<R, EngineError>
    where
        F: FnOnce(&ProjectTasksDoc) -> Result<R, EngineError>,
    {
        self.ensure_open(project_id)?;
        let (result, delta) = {
            let docs = lock(&self.inner.docs);
            let open = docs
                .get(project_id)
                .ok_or_else(|| EngineError::Other("project doc missing".into()))?;
            let vv_before = open.doc.doc().oplog_vv();
            let result = f(&open.doc)?;
            let snapshot = self.preview_snapshot(project_id, open.doc.snapshot());
            let bytes = open.doc.export_snapshot()?;
            let delta = open.doc.export_updates_from(&vv_before)?;
            // Serialize durable writes with the mutation so an older snapshot cannot win.
            self.inner.store.save_snapshot(&project_tasks_doc_id(project_id), &bytes)?;
            open.tx.send_replace(snapshot);
            (result, delta)
        };
        if !delta.is_empty()
            && let Some(hook) = lock(&self.inner.sync_hook).clone()
        {
            hook(project_id, delta);
        }
        let _ = self.inner.events.send(ProjectTaskEvent::SnapshotUpdated {
            project_id: project_id.to_owned(),
        });
        Ok(result)
    }

    /// Import remote CRDT bytes from `ProjectRoom` DO sync.
    pub fn import_remote_bytes(&self, project_id: &str, bytes: &[u8]) -> Result<(), EngineError> {
        if bytes.is_empty() {
            return Ok(());
        }
        self.ensure_open(project_id)?;
        {
            let docs = lock(&self.inner.docs);
            let open = docs
                .get(project_id)
                .ok_or_else(|| EngineError::Other("project doc missing".into()))?;
            open.doc.import_bytes(bytes)?;
            let snapshot = self.preview_snapshot(project_id, open.doc.snapshot());
            self.inner.store.save_snapshot(&project_tasks_doc_id(project_id), &open.doc.export_snapshot()?)?;
            open.tx.send_replace(snapshot);
        }
        let _ = self.inner.events.send(ProjectTaskEvent::SnapshotUpdated {
            project_id: project_id.to_owned(),
        });
        Ok(())
    }

    // ── Rules (.zeron/project.toml + doc rules) ──────────────────────────────

    pub fn load_project_toml_defaults(project_root: Option<&Path>) -> ProjectRules {
        let Some(root) = project_root else {
            return ProjectRules::default();
        };
        let path = root.join(PROJECT_TOML_REL);
        let Ok(raw) = std::fs::read_to_string(&path) else {
            return ProjectRules::default();
        };
        let Ok(parsed) = toml::from_str::<ProjectTomlFile>(&raw) else {
            tracing::warn!(path = %path.display(), "invalid .zeron/project.toml; ignoring");
            return ProjectRules::default();
        };
        ProjectRules {
            architecture_invariants: parsed.architecture_invariants.unwrap_or_default(),
            ci_commands: parsed.ci_commands.unwrap_or_default(),
            domain_ci_commands: parsed.domain_ci_commands.unwrap_or_default(),
            protected_paths: parsed.protected_paths.unwrap_or_default(),
        }
    }

    pub fn get_rules(
        &self,
        project_id: &str,
        project_root: Option<&Path>,
    ) -> Result<ProjectRules, EngineError> {
        let snap = self.ensure_open(project_id)?;
        let doc_rules = snap.rules;
        if doc_rules == ProjectRules::default() {
            Ok(Self::load_project_toml_defaults(project_root))
        } else {
            Ok(doc_rules)
        }
    }

    pub fn set_rules(
        &self,
        project_id: &str,
        rules: ProjectRules,
    ) -> Result<ProjectRules, EngineError> {
        self.mutate_doc(project_id, |doc| {
            doc.set_rules(&rules)?;
            Ok(())
        })?;
        Ok(rules)
    }

    // ── Task lifecycle operations ────────────────────────────────────────────

    pub fn default_execution_for(
        &self,
        project_id: &str,
        domain: &TaskDomain,
    ) -> Result<ExecutionPlan, EngineError> {
        let settings = self.effective_settings(project_id);
        let domain_key = domain.as_key();
        let implementer = settings
            .implementer
            .domain_slots
            .get(&domain_key)
            .cloned()
            .or(settings.implementer.default_slot)
            .or_else(|| self.inner.doc_host.default_harness().map(|harness| ModelSlot {
                harness,
                model: String::new(),
                effort: None,
                fast: None,
                device_target: Some(settings.implementer.default_device_target.clone()),
            }))
            .ok_or_else(crate::no_default_agent)?;
        let reviewer = settings.reviewer.default_slot.clone();
        Ok(if !settings.reviewer.default_council.is_empty() {
            ExecutionPlan::SingleWithReviewCouncil {
                implementer,
                council: settings.reviewer.default_council,
                quorum: settings.reviewer.default_quorum,
            }
        } else {
            ExecutionPlan::Single {
                implementer,
                reviewer,
            }
        })
    }

    pub fn default_verification_for(
        &self,
        project_id: &str,
        domain: &TaskDomain,
        rules: &ProjectRules,
    ) -> VerificationPolicy {
        let settings = self.effective_settings(project_id);
        let commands = rules
            .domain_ci_commands
            .get(&domain.as_key())
            .cloned()
            .filter(|c| !c.is_empty())
            .unwrap_or_else(|| rules.ci_commands.clone());
        VerificationPolicy {
            run_ci_gate: true,
            commands,
            max_ci_retries: settings.reviewer.max_ci_retries,
            max_review_iterations: settings.reviewer.max_review_iterations,
        }
    }

    /// Create a batch of subtasks, ready for approval or triage according to the project preference.
    pub fn propose_subtasks(
        &self, project_id: &str, origin_chat_id: &str, origin_turn_id: Option<&str>,
        inputs: Vec<ProposedTaskInput>, project_root: Option<&Path>,
    ) -> Result<(ProposalId, Vec<ProjectTask>), EngineError> {
        self.submit_plan(project_id, origin_chat_id, origin_turn_id, inputs, project_root, false)
    }

    fn task_target(root: Option<&Path>) -> Option<String> {
        let root = root?;
        let mut command = std::process::Command::new("git");
        #[cfg(windows)]
        std::os::windows::process::CommandExt::creation_flags(&mut command, 0x08000000);
        let out = command.current_dir(root).env_remove("GIT_DIR").env_remove("GIT_WORK_TREE")
            .args(["symbolic-ref", "--quiet", "HEAD"]).output().ok()?;
        if !out.status.success() { return None; }
        Some(String::from_utf8(out.stdout).ok()?.trim().strip_prefix("refs/heads/")?.to_owned())
    }

    pub fn submit_plan(
        &self,
        project_id: &str,
        origin_chat_id: &str,
        origin_turn_id: Option<&str>,
        inputs: Vec<ProposedTaskInput>,
        project_root: Option<&Path>,
        draft_only: bool,
    ) -> Result<(ProposalId, Vec<ProjectTask>), EngineError> {
        if origin_chat_id.starts_with("task-run-") {
            return Err(EngineError::Other("A task worker cannot delegate its own assignment.".into()));
        }
        if inputs.is_empty() {
            return Err(EngineError::Other("propose_subtasks requires at least one task".into()));
        }
        let proposal_id = format!("prop-{}", new_id());
        let turn_id = origin_turn_id.map(str::to_owned).or_else(|| {
            if origin_chat_id == "standalone" { return None; }
            self.inner.doc_host.open_local(origin_chat_id).ok()?.doc().read_entries().ok()?
                .into_iter().rev().find(|entry| entry.role == MessageRole::User).map(|entry| entry.id)
        }).unwrap_or_else(|| format!("unavailable-{proposal_id}"));
        // A retried tool call in the same user turn resolves to the original
        // nodes, even after the user has edited or started them.
        let proposal_id = if turn_id.starts_with("unavailable-") {
            proposal_id
        } else {
            use sha2::{Digest, Sha256};
            let input = serde_json::to_vec(&(project_id, origin_chat_id, &turn_id, &inputs))
                .map_err(|e| EngineError::Other(e.to_string()))?;
            format!("prop-{:x}", Sha256::digest(input))
        };
        let now = now_ms();
        let rules = self.get_rules(project_id, project_root)?;
        let role_settings = self.effective_settings(project_id);
        let task_target = Self::task_target(project_root);

        // Pre-mint task IDs so intra-batch `depends_on` indices can resolve cleanly.
        let ids: Vec<TaskId> = (0..inputs.len())
            .map(|_| format!("task-{}", new_id()))
            .collect();

        let mut created = Vec::with_capacity(inputs.len());
        for (idx, input) in inputs.into_iter().enumerate() {
            let mut declared_deps = Vec::new();
            for dep in input.depends_on {
                let id = dep.as_u64().and_then(|i| ids.get(i as usize).map(String::as_str))
                    .or_else(|| dep.as_str().map(str::trim)).filter(|id| !id.is_empty())
                    .ok_or_else(|| EngineError::Other(format!("Invalid prerequisite {dep} for {}", input.title)))?;
                if !declared_deps.iter().any(|existing| existing == id) {
                    declared_deps.push(id.to_owned());
                }
            }
            let execution = match input.execution {
                Some(execution) => execution,
                None => self.default_execution_for(project_id, &input.domain)?,
            };
            let verification = input
                .verification
                .unwrap_or_else(|| self.default_verification_for(project_id, &input.domain, &rules));
            primary_implementer_of(&execution)?;

            created.push(ProjectTask {
                id: ids[idx].clone(),
                project_id: project_id.to_owned(),
                origin_chat_id: origin_chat_id.to_owned(),
                origin_turn_id: turn_id.clone(),
                origin_proposal_id: proposal_id.clone(),
                created_by_user_id: self.inner.user_id.clone(),
                host_device_id: self.inner.device_id.clone(),
                title: input.title,
                domain: input.domain,
                goal: input.goal,
                acceptance_criteria: input.acceptance_criteria,
                architectural_assumptions: input.architectural_assumptions,
                expected_paths: input.expected_paths,
                touched_paths: Vec::new(),
                declared_deps,
                manager_deps: Vec::new(),
                conflict_ids: Vec::new(),
                priority: input.priority.unwrap_or(1),
                execution,
                verification,
                auto_merge: input
                    .auto_merge
                    .unwrap_or(role_settings.orchestrator.default_auto_merge),
                sdlc_stages: Vec::new(),
                sdlc_overrides: Some(BTreeMap::new()),
                sdlc_tracks: Vec::new(),
                workflow_id: None,
                current_stage_id: None,
                current_stage_name: None,
                revision_request: None,
                status: TaskStatus::Proposed,
                version: 0,
                attempt_generation: 0,
                attempts: Vec::new(),
                selected_attempt_id: None,
                selected_candidate_revision: None,
                target_ref: task_target.clone(),
                integration_status: None,
                integration_receipts: Vec::new(),
                delivered_outcome: None,
                dependency_edges: Vec::new(),
                pending_effects: Vec::new(),
                closure: None,
                stop_intent: None,
                removed_from_board_at: None,
                removed_by: None,
                manager_note: None,
                created_at: now + idx as i64,
                updated_at: now + idx as i64,
            });
        }

        // Commands imported from a checkout need an explicit local review, even
        // in projects where the user enabled automatic queuing.
        let imported_checks = project_root.is_some() && self.snapshot(project_id)?.rules == ProjectRules::default()
            && created.iter().any(|task| !task.verification.commands.is_empty());
        let auto_queue = !draft_only && !imported_checks
            && lock(&self.inner.settings).auto_queue_projects.contains(project_id);
        for task in &mut created {
            Self::resolve_proposal_pipeline(task, &role_settings);
            if auto_queue {
                task.status = TaskStatus::PendingTriage;
            }
        }
        let previous = self.mutate_doc(project_id, |doc| {
            let snap = doc.snapshot();
            let existing: Vec<_> = snap.tasks.iter()
                .filter(|t| t.origin_proposal_id == proposal_id)
                .cloned()
                .collect();
            if !existing.is_empty() { return Ok(Some(existing)); }
            validate_plan(doc, &created)?;
            // Supersede earlier unapproved `Proposed` drafts from the same chat so retries
            // and re-plans never accumulate duplicate Backlog items.
            if origin_chat_id != "standalone" {
                let referenced: std::collections::HashSet<&str> = created
                    .iter()
                    .flat_map(|t| t.declared_deps.iter().map(String::as_str))
                    .collect();
                for old in &snap.tasks {
                    if old.status == TaskStatus::Proposed
                        && old.origin_chat_id == origin_chat_id
                        && old.origin_proposal_id != proposal_id
                        && !referenced.contains(old.id.as_str())
                    {
                        doc.remove_task(&old.id)?;
                    }
                }
            }
            doc.upsert_tasks(&created)?;
            Ok(None)
        })?;
        if let Some(items) = previous { return Ok((proposal_id, items)); }

        if auto_queue {
            self.emit_event(ProjectTaskEvent::TasksApproved {
                project_id: project_id.to_owned(),
                task_ids: ids,
            });
        }
        Ok((proposal_id, created))
    }

    pub(crate) fn record_subtask_proposal(
        &self,
        origin_chat_id: &str,
        project_id: &str,
        proposal_id: &str,
        task_ids: Vec<TaskId>,
        title: Option<String>,
    ) {
        if origin_chat_id != "standalone"
            && let Ok(handle) = self.inner.doc_host.open_local(origin_chat_id)
        {
            let part = MessagePart::SubtaskProposal {
                id: format!("sp:{proposal_id}"),
                proposal_id: proposal_id.to_owned(),
                project_id: project_id.to_owned(),
                task_ids,
                title,
            };
            let _ = handle.doc().push_message(&SessionMessageEntry {
                id: format!("proposal:{proposal_id}"),
                role: MessageRole::Assistant,
                parts: vec![part],
                created_at: now_ms(),
                device_id: self.inner.device_id.clone(),
                status: Some(MessageStatus::Complete),
                continuation_of: None,
                duration_ms: None,
            });
        }
    }

    /// Create a single manual task from the UI (`+` button), entering `PendingTriage` right away.
    pub fn create_manual_task(
        &self,
        project_id: &str,
        origin_chat_id: Option<&str>,
        input: ProposedTaskInput,
        project_root: Option<&Path>,
    ) -> Result<ProjectTask, EngineError> {
        let now = now_ms();
        let rules = self.get_rules(project_id, project_root)?;
        let role_settings = self.effective_settings(project_id);
        let task_target = Self::task_target(project_root);
        let declared_deps: Vec<TaskId> = input
            .depends_on
            .into_iter()
            .filter_map(|v| v.as_str().map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned))
            .collect();
        let execution = match input.execution {
            Some(execution) => execution,
            None => self.default_execution_for(project_id, &input.domain)?,
        };
        let verification = input
            .verification
            .unwrap_or_else(|| self.default_verification_for(project_id, &input.domain, &rules));
        let fallback_slot = primary_implementer_of(&execution)?;
        let sdlc_stages = role_settings.resolve_pipeline_for(
            &input.domain,
            &fallback_slot,
            &verification.commands,
        );
        let review_checks = project_root.is_some() && !verification.commands.is_empty()
            && self.snapshot(project_id)?.rules == ProjectRules::default();
        let task = ProjectTask {
            id: format!("task-{}", new_id()),
            project_id: project_id.to_owned(),
            origin_chat_id: origin_chat_id.unwrap_or("manual").to_owned(),
            origin_turn_id: String::new(),
            origin_proposal_id: String::new(),
            created_by_user_id: self.inner.user_id.clone(),
            host_device_id: self.inner.device_id.clone(),
            title: input.title,
            domain: input.domain,
            goal: input.goal,
            acceptance_criteria: input.acceptance_criteria,
            architectural_assumptions: input.architectural_assumptions,
            expected_paths: input.expected_paths,
            touched_paths: Vec::new(),
            declared_deps,
            manager_deps: Vec::new(),
            conflict_ids: Vec::new(),
            priority: input.priority.unwrap_or(1),
            execution,
            verification,
            auto_merge: input
                .auto_merge
                .unwrap_or(role_settings.orchestrator.default_auto_merge),
            sdlc_stages,
            sdlc_overrides: None,
            sdlc_tracks: Vec::new(),
            workflow_id: None,
            current_stage_id: None,
            current_stage_name: None,
            revision_request: None,
            status: if review_checks {TaskStatus::Proposed} else {TaskStatus::PendingTriage},
            version: 0,
            attempt_generation: 0,
            attempts: Vec::new(),
            selected_attempt_id: None,
            selected_candidate_revision: None,
            target_ref: task_target,
            integration_status: None,
            integration_receipts: Vec::new(),
            delivered_outcome: None,
            dependency_edges: Vec::new(),
            pending_effects: Vec::new(),
            closure: None,
            stop_intent: None,
            removed_from_board_at: None,
            removed_by: None,
            manager_note: None,
            created_at: now,
            updated_at: now,
        };
        let task_id = task.id.clone();
        self.mutate_doc(project_id, |doc| {
            validate_plan(doc, std::slice::from_ref(&task))?;
            doc.upsert_task(&task)?;
            Ok(())
        })?;
        if review_checks { return Ok(task); }
        let _ = self.inner.events.send(ProjectTaskEvent::TasksApproved {
            project_id: project_id.to_owned(),
            task_ids: vec![task_id],
        });
        Ok(task)
    }

    pub fn update_task(
        &self,
        project_id: &str,
        task_id: &str,
        patch: ProjectTaskPatch,
    ) -> Result<ProjectTask, EngineError> {
        self.mutate_doc(project_id, |doc| {
            let mut task = doc
                .get_task(task_id)
                .ok_or_else(|| EngineError::Other(format!("task '{task_id}' not found")))?;
            if patch.expected_version.is_some_and(|v| v != task.version) {
                return Err(EngineError::Other("This task changed. Refresh before editing.".into()));
            }
            let scope_changed = patch.goal.is_some() || patch.expected_paths.is_some()
                || patch.acceptance_criteria.is_some() || patch.declared_deps.is_some()
                || patch.verification.is_some() || patch.architectural_assumptions.is_some()
                || patch.execution.is_some() || patch.domain.is_some();
            if scope_changed && task.status != TaskStatus::Proposed {
                if !matches!(task.stop_intent.as_ref().map(|s| &s.state), Some(StopState::Paused))
                    || patch.expected_version.is_none() || patch.declared_deps.is_some()
                {
                    return Err(EngineError::Other("Pause the task and refresh before steering. Edit dependencies in the draft.".into()));
                }
                for attempt in &mut task.attempts { attempt.superseded = true; }
                task.selected_attempt_id = None;
                task.selected_candidate_revision = None;
                task.integration_status = None;
                task.pending_effects.retain(|e| !matches!(e, PendingEffect::IntegrationPending { .. }));
            }
            let mut needs_resolve = patch.stage_model.is_some()
                || patch.stage_settings.is_some()
                || patch.track_edit.is_some();
            if let Some(domain) = patch.domain {
                task.domain = domain;
                if task.status == TaskStatus::Proposed {
                    needs_resolve = true;
                }
            }
            if let Some(wf_id) = patch.workflow_id {
                if task.status != TaskStatus::Proposed {
                    return Err(EngineError::Other(
                        "Task workflow can only be changed before approval.".into(),
                    ));
                }
                let effective = self.effective_settings(project_id);
                let wf = effective
                    .find_workflow(&wf_id)
                    .ok_or_else(|| EngineError::Other(format!("Workflow '{wf_id}' not found.")))?;
                task.workflow_id = Some(wf_id);
                task.sdlc_overrides = Some(BTreeMap::new());
                let fallback_impl = primary_implementer_of(&task.execution).ok();
                if !wf.stages.is_empty() || wf.tracks.is_empty() {
                    let mut track_role = effective.clone();
                    if !wf.stages.is_empty() {
                        track_role.sdlc_pipeline = wf.stages.clone();
                    }
                    let impl_slot = fallback_impl.as_ref().and_then(|fb| {
                        let resolved = track_role.resolve_pipeline_for(
                            &task.domain,
                            fb,
                            &task.verification.commands,
                        );
                        resolved.iter().find(|st| st.id == "implementation" && st.kind == SdlcStageKind::Work)
                            .or_else(|| resolved.iter().find(|st| st.kind == SdlcStageKind::Work))
                            .and_then(|st| st.models.first().cloned())
                    });
                    task.sdlc_tracks = vec![ProposalTrack {
                        id: 1,
                        name: wf.name.clone(),
                        workflow_id: Some(wf.id.clone()),
                        candidate_label: Some("Candidate 1".into()),
                        implementer: impl_slot,
                        ..Default::default()
                    }];
                } else {
                    task.sdlc_tracks = wf
                        .tracks
                        .iter()
                        .enumerate()
                        .map(|(idx, track)| {
                            let mut track_role = effective.clone();
                            if !track.sdlc_pipeline.is_empty() {
                                track_role.sdlc_pipeline = track.sdlc_pipeline.clone();
                            }
                            let impl_slot = fallback_impl.as_ref().and_then(|fb| {
                                let resolved = track_role.resolve_pipeline_for(
                                    &task.domain,
                                    fb,
                                    &task.verification.commands,
                                );
                                resolved.iter().find(|st| st.id == "implementation" && st.kind == SdlcStageKind::Work)
                                    .or_else(|| resolved.iter().find(|st| st.kind == SdlcStageKind::Work))
                                    .and_then(|st| st.models.first().cloned())
                            });
                            ProposalTrack {
                                id: (idx + 1) as u32,
                                workflow_id: Some(wf.id.clone()),
                                implementer: impl_slot,
                                ..Default::default()
                            }
                        })
                        .collect();
                }
                needs_resolve = true;
            }
            if needs_resolve {
                if task.status != TaskStatus::Proposed {
                    return Err(EngineError::Other(
                        "Task stages can only be changed before approval.".into(),
                    ));
                }
                Self::resolve_proposal_pipeline(&mut task, &self.effective_settings(project_id));
            }
            if let Some(edit) = patch.track_edit {
                edit_proposal_track(&mut task, edit)?;
            }
            if let Some(change) = patch.stage_settings {
                let index = task.sdlc_stages.iter().position(|stage| stage.id == change.stage_id)
                    .ok_or_else(|| EngineError::Other("This task has no matching SDLC stage.".into()))?;
                if let Some(loop_settings) = &change.loop_settings
                    && let Some(target) = &loop_settings.target
                    && (loop_settings.max_iterations == 0 || !task.sdlc_stages[..index].iter().any(|stage| &stage.id == target))
                {
                    return Err(EngineError::Other("A loop must target an earlier stage and run at least once.".into()));
                }
                let stage = &mut task.sdlc_stages[index];
                let edit = task.sdlc_overrides.get_or_insert_with(BTreeMap::new)
                    .entry(change.stage_id).or_default();
                if let Some(council) = change.council {
                    stage.council = council;
                    edit.council = Some(council);
                }
                if let Some(quorum) = change.quorum {
                    stage.quorum = quorum;
                    edit.quorum = Some(quorum);
                }
                if let Some(loop_settings) = change.loop_settings {
                    stage.loop_target.clone_from(&loop_settings.target);
                    stage.max_iterations = loop_settings.max_iterations;
                    edit.loop_settings = Some(loop_settings);
                }
            }
            if let Some(change) = patch.stage_model {
                let stage = task.sdlc_stages
                    .iter_mut()
                    .find(|stage| stage.id == change.stage_id)
                    .ok_or_else(|| EngineError::Other("This task has no matching SDLC stage.".into()))?;
                let models = &mut stage.models;
                match change.model {
                    Some(model) if change.index < models.len() => models[change.index] = model,
                    Some(model) if change.index == models.len() => {
                        models.push(model);
                    }
                    None if change.index < models.len() && (stage.kind != SdlcStageKind::Work || models.len() > 1) => {
                        models.remove(change.index);
                    }
                    _ => {
                        return Err(EngineError::Other("This stage model slot is unavailable.".into()));
                    }
                }
                task.sdlc_overrides.get_or_insert_with(BTreeMap::new)
                    .entry(change.stage_id).or_default().models = Some(models.clone());
            }
            if let Some(title) = patch.title {
                task.title = title;
            }
            if let Some(goal) = patch.goal {
                task.goal = goal;
            }
            if let Some(ac) = patch.acceptance_criteria {
                task.acceptance_criteria = ac;
            }
            if let Some(aa) = patch.architectural_assumptions {
                task.architectural_assumptions = aa;
            }
            if let Some(paths) = patch.expected_paths {
                task.expected_paths = paths;
            }
            if let Some(deps) = patch.declared_deps {
                task.declared_deps = deps;
            }
            if let Some(exec) = patch.execution {
                task.execution = exec;
            }
            if let Some(verif) = patch.verification {
                task.verification = verif;
            }
            if let Some(passes) = patch.review_passes {
                if task.status != TaskStatus::Proposed || passes == 0 {
                    return Err(EngineError::Other("Set at least one review pass before approving the task.".into()));
                }
                task.verification.max_review_iterations = passes;
            }
            if let Some(auto_merge) = patch.auto_merge {
                task.auto_merge = auto_merge;
            }
            if let Some(priority) = patch.priority {
                task.priority = priority;
            }
            if scope_changed {
                validate_plan(doc, std::slice::from_ref(&task))?;
            }
            task.version = task.version.saturating_add(1);
            task.updated_at = now_ms();
            doc.upsert_task(&task)?;
            Ok(task)
        })
    }

    /// Approve a `Proposed` batch (`proposal_id` or explicit `task_ids`), moving
    /// them to `PendingTriage` for the Project Task Manager.
    pub fn approve_proposal(&self, project_id: &str, proposal_id: Option<&str>, task_ids: Option<&[TaskId]>) -> Result<Vec<TaskId>, EngineError> {
        self.approve_plan(project_id, proposal_id, task_ids, None)
    }

    pub fn approve_plan(
        &self,
        project_id: &str,
        proposal_id: Option<&str>,
        task_ids: Option<&[TaskId]>,
        versions: Option<&HashMap<TaskId, u64>>,
    ) -> Result<Vec<TaskId>, EngineError> {
        let now = now_ms();
        let settings = self.effective_settings(project_id);
        let approved = self.mutate_doc(project_id, |doc| {
            let snap = doc.snapshot();
            let mut changed = Vec::new();
            let mut approved_ids = Vec::new();
            for mut task in snap.tasks {
                if task.status != TaskStatus::Proposed {
                    continue;
                }
                let matches_prop =
                    proposal_id.is_some_and(|pid| !pid.is_empty() && task.origin_proposal_id == pid);
                let matches_id = task_ids.is_some_and(|ids| ids.contains(&task.id));
                if task_ids.map_or(matches_prop, |_| matches_id) {
                    if proposal_id.is_some() && !matches_prop
                        || versions.is_some_and(|v| v.get(&task.id) != Some(&task.version)) {
                        return Err(EngineError::Other("The proposed work changed. Refresh before starting.".into()));
                    }
                    task.version = task.version.saturating_add(1);
                    Self::resolve_proposal_pipeline(&mut task, &settings);
                    task.status = TaskStatus::PendingTriage;
                    task.updated_at = now;
                    approved_ids.push(task.id.clone());
                    changed.push(task);
                }
            }
            if !changed.is_empty() {
                validate_plan(doc, &changed)?;
                doc.upsert_tasks(&changed)?;
            }
            Ok(approved_ids)
        })?;
        if !approved.is_empty() {
            let _ = self.inner.events.send(ProjectTaskEvent::TasksApproved {
                project_id: project_id.to_owned(),
                task_ids: approved.clone(),
            });
        }
        Ok(approved)
    }

    /// Re-queue a `Failed` or `NeedsDecision` task back to `PendingTriage` without creating a duplicate.
    pub fn retry_task(
        &self,
        project_id: &str,
        task_id: &str,
        note: Option<String>,
    ) -> Result<ProjectTask, EngineError> {
        let now = now_ms();
        let task = self.mutate_doc(project_id, |doc| {
            let mut task = doc
                .get_task(task_id)
                .ok_or_else(|| EngineError::Other(format!("task '{task_id}' not found")))?;
            if task.project_id != project_id {
                return Err(EngineError::Other(format!("task '{task_id}' does not belong to project '{project_id}'")));
            }
            if !matches!(task.status, TaskStatus::Failed { .. } | TaskStatus::NeedsDecision) {
                return Err(EngineError::Other("Only Failed or NeedsDecision tasks can be retried.".into()));
            }
            task.status = TaskStatus::PendingTriage;
            task.closure = None;
            task.stop_intent = None;
            if let Some(note) = note {
                task.manager_note = Some(note);
            }
            task.version = task.version.saturating_add(1);
            task.updated_at = now;
            doc.upsert_task(&task)?;
            Ok(task)
        })?;
        self.emit_event(ProjectTaskEvent::TasksApproved {
            project_id: project_id.to_owned(),
            task_ids: vec![task.id.clone()],
        });
        Ok(task)
    }

    pub fn cancel_task(
        &self,
        project_id: &str,
        task_id: &str,
        expected_version: Option<u64>,
    ) -> Result<ProjectTask, EngineError> {
        let now = now_ms();
        let actor = self.inner.user_id.clone();
        let task = self.mutate_doc(project_id, |doc| {
            let mut task = doc
                .get_task(task_id)
                .ok_or_else(|| EngineError::Other(format!("task '{task_id}' not found")))?;
            if task.project_id != project_id {
                return Err(EngineError::Other(format!("task '{task_id}' does not belong to project '{project_id}'")));
            }
            if let Some(expected) = expected_version
                && expected != task.version
            {
                return Err(EngineError::Other(
                    "stale_version: The task changed. Refresh before choosing.".into(),
                ));
            }
            if task.status == TaskStatus::Completed {
                return Err(EngineError::Other("Completed tasks cannot be cancelled.".into()));
            }
            task.status = TaskStatus::Cancelled;
            task.stop_intent = None;
            task.closure = Some(TaskClosure {
                kind: TaskClosureKind::Cancelled,
                actor,
                closed_at: now,
                attempt_generation: task.attempt_generation,
            });
            task.version = task.version.saturating_add(1);
            task.updated_at = now;
            doc.upsert_task(&task)?;
            Ok(task)
        })?;
        let _ = self.inner.events.send(ProjectTaskEvent::TaskCancelled {
            project_id: project_id.to_owned(),
            task_id: task_id.to_owned(),
        });
        let _ = self.inner.events.send(ProjectTaskEvent::TaskSettled {
            project_id: project_id.to_owned(),
            task_id: task_id.to_owned(),
        });
        Ok(task)
    }

    /// Deliberately mark a task complete immediately without inventing integration evidence.
    /// Optionally waives specific dependent tasks' edges pointing at this task.
    pub fn complete_task(
        &self,
        project_id: &str,
        task_id: &str,
        expected_version: Option<u64>,
        waive_dependent_task_ids: &[TaskId],
    ) -> Result<ProjectTask, EngineError> {
        let now = now_ms();
        let actor = self.inner.user_id.clone();
        let task = self.mutate_doc(project_id, |doc| {
            let mut task = doc
                .get_task(task_id)
                .ok_or_else(|| EngineError::Other(format!("task '{task_id}' not found")))?;
            if task.project_id != project_id {
                return Err(EngineError::Other(format!("task '{task_id}' does not belong to project '{project_id}'")));
            }
            if let Some(expected) = expected_version
                && expected != task.version
            {
                return Err(EngineError::Other(
                    "stale_version: The task changed. Refresh before choosing.".into(),
                ));
            }
            task.status = TaskStatus::Completed;
            task.stop_intent = None;
            task.closure = Some(TaskClosure {
                kind: TaskClosureKind::ManualComplete,
                actor: actor.clone(),
                closed_at: now,
                attempt_generation: task.attempt_generation,
            });
            task.version = task.version.saturating_add(1);
            task.updated_at = now;
            let mut to_upsert = vec![task.clone()];
            if !waive_dependent_task_ids.is_empty() {
                let snap = doc.snapshot();
                for mut dep_task in snap.tasks {
                    if dep_task.id == task_id || !waive_dependent_task_ids.contains(&dep_task.id) {
                        continue;
                    }
                    let mut edges = effective_dependency_edges(&dep_task);
                    let mut modified = false;
                    for edge in &mut edges {
                        if edge.prerequisite_task_id == task_id {
                            edge.waiver = Some(DependencyWaiver {
                                waived_by: actor.clone(),
                                waived_at: now,
                                note: None,
                            });
                            edge.resolution = Some(DependencyResolution::Proceeded);
                            modified = true;
                        }
                    }
                    if modified {
                        dep_task.dependency_edges = edges;
                        dep_task.version = dep_task.version.saturating_add(1);
                        dep_task.updated_at = now;
                        to_upsert.push(dep_task);
                    }
                }
            }
            doc.upsert_tasks(&to_upsert)?;
            Ok(task)
        })?;
        // Interrupt any active worker for the closed task without emitting fake receipts.
        let _ = self.inner.events.send(ProjectTaskEvent::TaskCancelled {
            project_id: project_id.to_owned(),
            task_id: task_id.to_owned(),
        });
        Ok(task)
    }

    /// Persist stop/pause intent BEFORE emitting an interrupt event to workers.
    pub fn stop_task(
        &self,
        project_id: &str,
        task_id: &str,
        expected_version: Option<u64>,
    ) -> Result<ProjectTask, EngineError> {
        let now = now_ms();
        let actor = self.inner.user_id.clone();
        let task = self.mutate_doc(project_id, |doc| {
            let mut task = doc
                .get_task(task_id)
                .ok_or_else(|| EngineError::Other(format!("task '{task_id}' not found")))?;
            if task.project_id != project_id {
                return Err(EngineError::Other(format!("task '{task_id}' does not belong to project '{project_id}'")));
            }
            if let Some(expected) = expected_version
                && expected != task.version
            {
                return Err(EngineError::Other(
                    "stale_version: The task changed. Refresh before choosing.".into(),
                ));
            }
            if task.status.is_terminal() {
                return Err(EngineError::Other("Closed tasks cannot be stopped.".into()));
            }
            task.stop_intent = Some(StopIntent {
                state: StopState::Stopping,
                actor: actor.clone(),
                requested_at: now,
                attempt_generation: task.attempt_generation,
            });
            task.pending_effects
                .retain(|e| !matches!(e, PendingEffect::WorkerStopPending { .. }));
            task.pending_effects.push(PendingEffect::WorkerStopPending {
                requested_by: actor,
                requested_at: now,
                attempt_generation: task.attempt_generation,
            });
            task.version = task.version.saturating_add(1);
            task.updated_at = now;
            doc.upsert_task(&task)?;
            Ok(task)
        })?;
        let _ = self.inner.events.send(ProjectTaskEvent::TaskStopRequested {
            project_id: project_id.to_owned(),
            task_id: task_id.to_owned(),
            attempt_generation: task.attempt_generation,
        });
        Ok(task)
    }

    /// Record that the worker acknowledged a persisted stop request.
    pub fn acknowledge_task_stopped(
        &self,
        project_id: &str,
        task_id: &str,
        attempt_generation: u64,
    ) -> Result<Option<ProjectTask>, EngineError> {
        let now = now_ms();
        self.mutate_doc(project_id, |doc| {
            let Some(mut task) = doc.get_task(task_id) else {
                return Ok(None);
            };
            if task.status.is_terminal() || task.attempt_generation != attempt_generation {
                return Ok(None);
            }
            let Some(intent) = task.stop_intent.as_mut() else {
                return Ok(None);
            };
            if intent.attempt_generation != attempt_generation {
                return Ok(None);
            }
            intent.state = StopState::Paused;
            task.pending_effects
                .retain(|e| !matches!(e, PendingEffect::WorkerStopPending { .. }));
            if task.status.is_running() {
                task.status = TaskStatus::NeedsHumanReview;
            }
            task.version = task.version.saturating_add(1);
            task.updated_at = now;
            doc.upsert_task(&task)?;
            Ok(Some(task))
        })
    }

    /// Queue a new pass from one captured attempt without replacing other candidates.
    pub fn revise_task_stage(
        &self, project_id: &str, task_id: &str, expected_version: u64,
        request: zeron_proto::TaskRevisionRequest,
    ) -> Result<ProjectTask, EngineError> {
        let instructions = request.instructions.trim();
        if instructions.is_empty() || instructions.len() > 16_384 {
            return Err(EngineError::Other("Enter the requested change (up to 16 KiB).".into()));
        }
        let task = self.mutate_doc(project_id, |doc| {
            let mut task = doc.get_task(task_id).ok_or_else(|| EngineError::Other("Task not found.".into()))?;
            if task.project_id != project_id || task.version != expected_version
                || task.status != TaskStatus::NeedsHumanReview || task.stop_intent.is_some()
                || task.revision_request.is_some() || task.removed_from_board_at.is_some()
                || matches!(task.integration_status, Some(IntegrationStatus::Requested | IntegrationStatus::Integrated { .. }))
                || task.attempts.iter().any(|attempt| attempt.delivery_started_at.is_some())
            {
                return Err(EngineError::Other("The task changed. Refresh before requesting a revision.".into()));
            }
            let attempt = task.attempts.iter().find(|attempt| {
                attempt.id == request.attempt_id && !attempt.superseded
                    && attempt.status == AttemptStatus::Passed && attempt.generation == task.attempt_generation
                    && attempt.candidate_revision.is_some() && attempt.base_revision.is_some()
            }).ok_or_else(|| EngineError::Other("This implementation has no captured revision to change.".into()))?;
            let stages = task.sdlc_tracks.iter()
                .find(|track| Some(track.id) == attempt.workflow_track_id && !track.stages.is_empty())
                .map_or(task.sdlc_stages.as_slice(), |track| track.stages.as_slice());
            if !stages.iter().any(|stage| stage.id == request.stage_id && stage.kind == SdlcStageKind::Work) {
                return Err(EngineError::Other("The stage is not a work stage in this attempt’s workflow.".into()));
            }
            task.revision_request = Some(zeron_proto::TaskRevisionRequest {
                instructions: instructions.to_owned(), ..request
            });
            task.status = TaskStatus::Queued;
            task.version = task.version.saturating_add(1);
            task.updated_at = now_ms();
            doc.upsert_task(&task)?;
            Ok(task)
        })?;
        let _ = self.inner.events.send(ProjectTaskEvent::TasksQueued {
            project_id: project_id.to_owned(), task_ids: vec![task_id.to_owned()],
        });
        Ok(task)
    }

    /// Resume a paused task, clearing its stop intent and re-queueing it.
    pub fn resume_task(
        &self,
        project_id: &str,
        task_id: &str,
        expected_version: Option<u64>,
    ) -> Result<ProjectTask, EngineError> {
        let now = now_ms();
        let task = self.mutate_doc(project_id, |doc| {
            let mut task = doc
                .get_task(task_id)
                .ok_or_else(|| EngineError::Other(format!("task '{task_id}' not found")))?;
            if task.project_id != project_id {
                return Err(EngineError::Other(format!("task '{task_id}' does not belong to project '{project_id}'")));
            }
            if let Some(expected) = expected_version
                && expected != task.version
            {
                return Err(EngineError::Other(
                    "stale_version: The task changed. Refresh before choosing.".into(),
                ));
            }
            if task.removed_from_board_at.is_some() {
                return Err(EngineError::Other("Restore this task before resuming it.".into()));
            }
            if task.status.is_terminal() {
                return Err(EngineError::Other("Closed tasks cannot be resumed.".into()));
            }
            if !matches!(task.stop_intent.as_ref().map(|s| &s.state), Some(StopState::Paused)) {
                return Err(EngineError::Other("Only a paused task can resume.".into()));
            }
            task.stop_intent = None;
            task.pending_effects
                .retain(|e| !matches!(e, PendingEffect::WorkerStopPending { .. }));
            task.status = TaskStatus::Queued;
            task.version = task.version.saturating_add(1);
            task.updated_at = now;
            doc.upsert_task(&task)?;
            Ok(task)
        })?;
        let _ = self.inner.events.send(ProjectTaskEvent::TasksQueued {
            project_id: project_id.to_owned(),
            task_ids: vec![task_id.to_owned()],
        });
        Ok(task)
    }

    /// Hide a task from the active board while preserving its durable history.
    pub fn remove_task_from_board(
        &self,
        project_id: &str,
        task_id: &str,
        expected_version: Option<u64>,
    ) -> Result<ProjectTask, EngineError> {
        let now = now_ms();
        let actor = self.inner.user_id.clone();
        self.mutate_doc(project_id, |doc| {
            let mut task = doc
                .get_task(task_id)
                .ok_or_else(|| EngineError::Other(format!("task '{task_id}' not found")))?;
            if task.project_id != project_id {
                return Err(EngineError::Other(format!("task '{task_id}' does not belong to project '{project_id}'")));
            }
            if let Some(expected) = expected_version
                && expected != task.version
            {
                return Err(EngineError::Other(
                    "stale_version: The task changed. Refresh before choosing.".into(),
                ));
            }
            if task.removed_from_board_at.is_none() {
                task.removed_from_board_at = Some(now);
                task.removed_by = Some(actor);
                task.version = task.version.saturating_add(1);
                task.updated_at = now;
                doc.upsert_task(&task)?;
            }
            Ok(task)
        })
    }

    /// Restore a removed task's visibility on the board without changing status or dispatching work.
    pub fn restore_task_to_board(
        &self,
        project_id: &str,
        task_id: &str,
        expected_version: Option<u64>,
    ) -> Result<ProjectTask, EngineError> {
        let now = now_ms();
        self.mutate_doc(project_id, |doc| {
            let mut task = doc
                .get_task(task_id)
                .ok_or_else(|| EngineError::Other(format!("task '{task_id}' not found")))?;
            if task.project_id != project_id {
                return Err(EngineError::Other(format!("task '{task_id}' does not belong to project '{project_id}'")));
            }
            if let Some(expected) = expected_version
                && expected != task.version
            {
                return Err(EngineError::Other(
                    "stale_version: The task changed. Refresh before choosing.".into(),
                ));
            }
            if task.removed_from_board_at.is_some() {
                task.removed_from_board_at = None;
                task.removed_by = None;
                task.version = task.version.saturating_add(1);
                task.updated_at = now;
                doc.upsert_task(&task)?;
            }
            Ok(task)
        })
    }

    /// Automatically hide completed tasks that have aged past the project's retention interval.
    pub fn apply_board_retention(
        &self,
        project_id: &str,
        now_override_ms: Option<i64>,
    ) -> Result<Vec<TaskId>, EngineError> {
        let settings = self.effective_settings(project_id);
        let BoardRetentionPolicy::AfterDays { days } = settings.board_retention else {
            return Ok(Vec::new());
        };
        if days == 0 {
            return Ok(Vec::new());
        }
        let now = now_override_ms.unwrap_or_else(now_ms);
        let cutoff = now.saturating_sub(i64::from(days) * MS_PER_DAY);
        self.mutate_doc(project_id, |doc| {
            let snap = doc.snapshot();
            let mut changed = Vec::new();
            let mut removed_ids = Vec::new();
            for mut task in snap.tasks {
                if task.status != TaskStatus::Completed || task.removed_from_board_at.is_some() {
                    continue;
                }
                let closed_at = task
                    .closure
                    .as_ref()
                    .map(|c| c.closed_at)
                    .unwrap_or(task.updated_at);
                if closed_at <= cutoff {
                    task.removed_from_board_at = Some(now);
                    task.removed_by = Some("retention".into());
                    task.version = task.version.saturating_add(1);
                    task.updated_at = now;
                    removed_ids.push(task.id.clone());
                    changed.push(task);
                }
            }
            if !changed.is_empty() {
                doc.upsert_tasks(&changed)?;
            }
            Ok(removed_ids)
        })
    }

    /// Record verified (or synthetic test) integration evidence for a task candidate.
    pub fn record_integration_receipt(
        &self,
        project_id: &str,
        task_id: &str,
        receipt: IntegrationReceipt,
    ) -> Result<ProjectTask, EngineError> {
        let now = now_ms();
        self.mutate_doc(project_id, |doc| {
            let mut task = doc
                .get_task(task_id)
                .ok_or_else(|| EngineError::Other(format!("task '{task_id}' not found")))?;
            if task.project_id != project_id {
                return Err(EngineError::Other(format!("task '{task_id}' does not belong to project '{project_id}'")));
            }
            let duplicate = task.integration_receipts.iter().any(|r| {
                r.attempt_id == receipt.attempt_id
                    && r.candidate_revision == receipt.candidate_revision
                    && r.target_ref == receipt.target_ref
                    && r.verified == receipt.verified
            });
            if duplicate { return Ok(task); }
            task.integration_receipts.push(receipt.clone());
            let target_ref = task
                .target_ref
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(DEFAULT_TARGET_REF);
            if receipt.verified && receipt.target_ref == target_ref
                && task.selected_candidate_revision.as_ref().is_none_or(|r| r == &receipt.candidate_revision)
            {
                task.integration_status = Some(IntegrationStatus::Integrated {
                    revision: receipt.candidate_revision.clone(),
                    target_ref: receipt.target_ref.clone(),
                    verified_at: receipt.recorded_at,
                });
                task.pending_effects.retain(|e| {
                    !matches!(e, PendingEffect::IntegrationPending { target_ref: tr, .. } if tr == &receipt.target_ref)
                });
            }
            task.version = task.version.saturating_add(1);
            task.updated_at = now;
            doc.upsert_task(&task)?;
            Ok(task)
        })
    }

    /// Resolve a single dependency edge on `task_id` (Wait, Proceed anyway, Redirect, or Cancel).
    pub fn resolve_dependency(
        &self,
        project_id: &str,
        task_id: &str,
        prerequisite_task_id: &str,
        action: DependencyResolutionAction,
        expected_version: Option<u64>,
    ) -> Result<ProjectTask, EngineError> {
        if matches!(action, DependencyResolutionAction::CancelTask) {
            return self.cancel_task(project_id, task_id, expected_version);
        }
        let now = now_ms();
        let actor = self.inner.user_id.clone();
        let task = self.mutate_doc(project_id, |doc| {
            let snap = doc.snapshot();
            let mut task = doc
                .get_task(task_id)
                .ok_or_else(|| EngineError::Other(format!("task '{task_id}' not found")))?;
            if task.project_id != project_id {
                return Err(EngineError::Other(format!("task '{task_id}' does not belong to project '{project_id}'")));
            }
            if let Some(expected) = expected_version
                && expected != task.version
            {
                return Err(EngineError::Other(
                    "stale_version: The task changed. Refresh before choosing.".into(),
                ));
            }
            let mut edges = effective_dependency_edges(&task);
            let edge_idx = edges
                .iter()
                .position(|e| e.prerequisite_task_id == prerequisite_task_id)
                .ok_or_else(|| {
                    EngineError::Other(format!(
                        "dependency '{prerequisite_task_id}' not found on task '{task_id}'"
                    ))
                })?;

            match action {
                DependencyResolutionAction::Wait => {
                    edges[edge_idx].resolution = Some(DependencyResolution::Wait);
                }
                DependencyResolutionAction::ProceedAnyway { note } => {
                    edges[edge_idx].waiver = Some(DependencyWaiver {
                        waived_by: actor,
                        waived_at: now,
                        note,
                    });
                    edges[edge_idx].resolution = Some(DependencyResolution::Proceeded);
                }
                DependencyResolutionAction::Redirect { replacement_task_id } => {
                    if replacement_task_id == task_id {
                        return Err(EngineError::Other("Would create a dependency cycle.".into()));
                    }
                    let Some(replacement) = snap.tasks.iter().find(|t| t.id == replacement_task_id) else {
                        return Err(EngineError::Other("No longer available.".into()));
                    };
                    if replacement.status == TaskStatus::Cancelled || replacement.removed_from_board_at.is_some() {
                        return Err(EngineError::Other("No longer available.".into()));
                    }
                    let required_target = edges[edge_idx]
                        .required_target_ref
                        .as_deref()
                        .or(task.target_ref.as_deref())
                        .unwrap_or(DEFAULT_TARGET_REF);
                    if edges[edge_idx].kind == DependencyKind::TargetRevision
                        && let Some(rep_target) = replacement.target_ref.as_deref()
                        && rep_target != required_target
                    {
                        return Err(EngineError::Other(format!(
                            "Wrong target · {rep_target}"
                        )));
                    }
                    let old_id = edges[edge_idx].prerequisite_task_id.clone();
                    edges[edge_idx].prerequisite_task_id = replacement_task_id.clone();
                    edges[edge_idx].waiver = None;
                    edges[edge_idx].resolution = Some(DependencyResolution::Redirected {
                        from_task_id: old_id.clone(),
                        to_task_id: replacement_task_id.clone(),
                        at: now,
                    });
                    // Keep legacy arrays synchronized for graph/cycle callers.
                    for id in &mut task.declared_deps {
                        if id == &old_id {
                            *id = replacement_task_id.clone();
                        }
                    }
                    for id in &mut task.manager_deps {
                        if id == &old_id {
                            *id = replacement_task_id.clone();
                        }
                    }
                    task.declared_deps.dedup();
                    task.manager_deps.dedup();
                    // Revalidate cycles against the full snapshot.
                    let mut proposed = snap.tasks.clone();
                    if let Some(entry) = proposed.iter_mut().find(|t| t.id == task.id) {
                        entry.dependency_edges = edges.clone();
                        entry.declared_deps = task.declared_deps.clone();
                        entry.manager_deps = task.manager_deps.clone();
                    }
                    if crate::task_manager::find_cycle_task_ids(&proposed).contains(&task.id) {
                        return Err(EngineError::Other("Would create a dependency cycle.".into()));
                    }
                }
                DependencyResolutionAction::CancelTask => unreachable!(),
            }
            task.dependency_edges = edges;
            task.version = task.version.saturating_add(1);
            task.updated_at = now;
            doc.upsert_task(&task)?;
            Ok(task)
        })?;
        Ok(task)
    }

    /// Resolve a Task Manager `NeedsDecision` conflict.
    pub fn resolve_conflict(
        &self,
        project_id: &str,
        conflict_id: &str,
        chosen_option_id: &str,
        note: Option<String>,
    ) -> Result<TaskConflict, EngineError> {
        let now = now_ms();
        let user_id = self.inner.user_id.clone();
        let conflict = self.mutate_doc(project_id, |doc| {
            let snap = doc.snapshot();
            let mut conflict = snap
                .conflicts
                .into_iter()
                .find(|c| c.id == conflict_id)
                .ok_or_else(|| EngineError::Other(format!("conflict '{conflict_id}' not found")))?;
            let option = conflict
                .options
                .iter()
                .find(|o| o.id == chosen_option_id)
                .cloned()
                .ok_or_else(|| {
                    EngineError::Other(format!("conflict option '{chosen_option_id}' not found"))
                })?;

            conflict.status = ConflictStatus::Resolved {
                chosen_option_id: chosen_option_id.to_owned(),
                resolved_by: user_id,
                note: note.clone(),
                resolved_at: now,
            };
            doc.upsert_conflict(&conflict)?;

            let mut tasks_to_update = Vec::new();
            for mut task in snap.tasks {
                if !conflict.involved_tasks.contains(&task.id) {
                    continue;
                }
                task.conflict_ids.retain(|id| id != conflict_id);
                match &option.action {
                    ConflictAction::Sequence {
                        first_task_id,
                        then_task_id,
                    } => {
                        if &task.id == then_task_id && !task.manager_deps.contains(first_task_id) {
                            task.manager_deps.push(first_task_id.clone());
                        }
                        if task.conflict_ids.is_empty() && task.status == TaskStatus::NeedsDecision {
                            task.status = TaskStatus::Queued;
                        }
                    }
                    ConflictAction::Cancel { task_id } => {
                        if &task.id == task_id {
                            task.status = TaskStatus::Cancelled;
                        } else if task.conflict_ids.is_empty()
                            && task.status == TaskStatus::NeedsDecision
                        {
                            task.status = TaskStatus::Queued;
                        }
                    }
                    ConflictAction::Adapt { task_id, note: adapt_note } => {
                        if &task.id == task_id {
                            let combined = match &note {
                                Some(user_note) if !user_note.trim().is_empty() => {
                                    format!("{adapt_note}\nUser note: {user_note}")
                                }
                                _ => adapt_note.clone(),
                            };
                            task.manager_note = Some(combined);
                        }
                        if task.conflict_ids.is_empty() && task.status == TaskStatus::NeedsDecision {
                            task.status = TaskStatus::Queued;
                        }
                    }
                    ConflictAction::ProceedBoth => {
                        if task.conflict_ids.is_empty() && task.status == TaskStatus::NeedsDecision {
                            task.status = TaskStatus::Queued;
                        }
                    }
                }
                task.updated_at = now;
                tasks_to_update.push(task);
            }
            if !tasks_to_update.is_empty() {
                doc.upsert_tasks(&tasks_to_update)?;
            }
            Ok(conflict)
        })?;

        let _ = self.inner.events.send(ProjectTaskEvent::ConflictResolved {
            project_id: project_id.to_owned(),
            conflict_id: conflict_id.to_owned(),
        });
        Ok(conflict)
    }

    /// Select an immutable candidate attempt without settling the task or releasing target-revision dependents.
    pub fn select_attempt(
        &self,
        project_id: &str,
        task_id: &str,
        attempt_id: &str,
        expected_version: Option<u64>,
        candidate_revision: Option<&str>,
    ) -> Result<ProjectTask, EngineError> {
        let now = now_ms();
        self.mutate_doc(project_id, |doc| {
            let mut task = doc
                .get_task(task_id)
                .ok_or_else(|| EngineError::Other(format!("task '{task_id}' not found")))?;
            if task.project_id != project_id {
                return Err(EngineError::Other(format!(
                    "task '{task_id}' does not belong to project '{project_id}'"
                )));
            }
            if task.removed_from_board_at.is_some() {
                return Err(EngineError::Other(
                    "removed_task: Restore this task before selecting a candidate.".into(),
                ));
            }
            if matches!(task.status, TaskStatus::Cancelled | TaskStatus::Completed) {
                return Err(EngineError::Other(
                    "task_closed: Closed tasks cannot change candidate selection.".into(),
                ));
            }
            let Some(expected) = expected_version else {
                return Err(EngineError::Other(
                    "upgrade_required: Update Machia to select this result safely.".into(),
                ));
            };
            if expected != task.version {
                return Err(EngineError::Other(
                    "stale_version: The task changed. Refresh before choosing.".into(),
                ));
            }
            let Some(attempt) = task.attempts.iter().find(|a| a.id == attempt_id) else {
                return Err(EngineError::Other(
                    "missing_revision: This result is no longer available.".into(),
                ));
            };
            if task.status.is_running() || task.stop_intent.is_some() {
                return Err(EngineError::Other("A running or paused task cannot select a candidate.".into()));
            }
            if attempt.superseded || attempt.generation != task.attempt_generation {
                return Err(EngineError::Other(
                    "superseded_attempt: A newer attempt replaced this result.".into(),
                ));
            }
            if attempt.status == AttemptStatus::Failed {
                return Err(EngineError::Other(
                    "failed_attempt: This attempt failed its checks.".into(),
                ));
            }
            if attempt.status != AttemptStatus::Passed {
                return Err(EngineError::Other(
                    "ineligible_attempt: This attempt is not ready for selection.".into(),
                ));
            }
            let Some(revision) = attempt
                .candidate_revision
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
            else {
                return Err(EngineError::Other(
                    "uncaptured_revision: No revision was captured for this attempt.".into(),
                ));
            };
            if candidate_revision.map(str::trim) != Some(revision.as_str())
            {
                return Err(EngineError::Other(
                    "stale_version: The task changed. Refresh before choosing.".into(),
                ));
            }
            let target_ref = task
                .target_ref
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(DEFAULT_TARGET_REF)
                .to_owned();
            task.selected_attempt_id = Some(attempt_id.to_owned());
            task.selected_candidate_revision = Some(revision.clone());
            task.integration_status = Some(IntegrationStatus::Pending);
            task.pending_effects
                .retain(|e| !matches!(e, PendingEffect::IntegrationPending { .. }));
            task.pending_effects.push(PendingEffect::IntegrationPending {
                attempt_id: attempt_id.to_owned(),
                candidate_revision: revision,
                target_ref,
                requested_at: now,
            });
            task.version = task.version.saturating_add(1);
            task.updated_at = now;
            doc.upsert_task(&task)?;
            Ok(task)
        })
    }

    pub fn try_acquire_lease(
        &self,
        project_id: &str,
        ttl_ms: i64,
    ) -> Result<bool, EngineError> {
        let now = now_ms();
        let device_id = self.inner.device_id.clone();
        let user_id = self.inner.user_id.clone();
        self.mutate_doc(project_id, |doc| {
            let snap = doc.snapshot();
            let active = snap.lease.as_ref().is_some_and(|l| {
                l.expires_at > now && l.holder_device_id != device_id
            });
            if active {
                return Ok(false);
            }
            doc.set_lease(Some(&TaskManagerLease {
                holder_device_id: device_id,
                holder_user_id: user_id,
                acquired_at: now,
                expires_at: now + ttl_ms,
            }))?;
            Ok(true)
        })
    }

    pub fn release_lease(&self, project_id: &str) -> Result<(), EngineError> {
        let device_id = self.inner.device_id.clone();
        self.mutate_doc(project_id, |doc| {
            let snap = doc.snapshot();
            if snap
                .lease
                .as_ref()
                .is_some_and(|l| l.holder_device_id == device_id)
            {
                doc.set_lease(None)?;
            }
            Ok(())
        })
    }
}

fn load_settings(path: &Path) -> TaskSettings {
    std::fs::read(path)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<TaskSettings>(&bytes).ok())
        .unwrap_or_default()
}

fn persist_settings(path: &Path, settings: &TaskSettings) -> Result<(), EngineError> {
    let parent = path.parent().expect("task settings have a data directory");
    std::fs::create_dir_all(parent)?;
    let mut temp = tempfile::NamedTempFile::new_in(parent)?;
    serde_json::to_writer_pretty(&mut temp, settings)
        .map_err(|error| EngineError::Other(error.to_string()))?;
    temp.write_all(b"\n")?;
    temp.as_file().sync_all()?;
    temp.persist(path).map_err(|error| EngineError::Io(error.error))?;
    Ok(())
}

fn default_proposal_pipeline(task: &ProjectTask) -> Vec<SdlcStage> {
    let (implementers, reviewers, quorum) = match &task.execution {
        ExecutionPlan::Single { implementer, reviewer } => (
            vec![implementer.clone()], reviewer.iter().cloned().collect(), Default::default(),
        ),
        ExecutionPlan::MultiImplementationSharedReviewer { implementers, shared_reviewer, .. } => (
            implementers.clone(), vec![shared_reviewer.clone()], Default::default(),
        ),
        ExecutionPlan::SingleWithReviewCouncil { implementer, council, quorum } => (
            vec![implementer.clone()], council.clone(), *quorum,
        ),
        ExecutionPlan::ImplementationReviewPairs { pairs, .. } => (
            pairs.iter().map(|pair| pair.implementer.clone()).collect(),
            pairs.iter().flat_map(|pair| std::iter::once(&pair.reviewer).chain(&pair.additional_reviewers)).cloned().collect(),
            pairs.first().and_then(|pair| pair.quorum).unwrap_or_default(),
        ),
    };
    let stage = |id: &str, name: &str, kind, models: Vec<ModelSlot>, quorum, max_iterations| SdlcStage {
        id: id.into(),
        name: name.into(),
        kind,
        council: models.len() > 1,
        models,
        quorum,
        commands: Vec::new(),
        instructions: if kind == SdlcStageKind::Check {
            "Deterministic build, lint, and test verification.".into()
        } else {
            String::new()
        },
        only_slants: Vec::new(),
        slant_overrides: BTreeMap::new(),
        max_iterations,
        loop_target: None,
        skip_by_default: kind == SdlcStageKind::Check && !task.verification.run_ci_gate,
    };
    vec![
        stage("implementation", "Implementation", SdlcStageKind::Work, implementers, Default::default(), None),
        stage("ci-gate", "CI Gate", SdlcStageKind::Check, Vec::new(), Default::default(), Some(task.verification.max_ci_retries)),
        stage("code-review", "Code Review", SdlcStageKind::Review, reviewers, quorum, Some(task.verification.max_review_iterations)),
    ]
}

fn primary_implementer_of(exec: &ExecutionPlan) -> Result<ModelSlot, EngineError> {
    let slot = match exec {
        ExecutionPlan::Single { implementer, .. }
        | ExecutionPlan::SingleWithReviewCouncil { implementer, .. } => Some(implementer),
        ExecutionPlan::MultiImplementationSharedReviewer { implementers, .. } => implementers.first(),
        ExecutionPlan::ImplementationReviewPairs { pairs, .. } => pairs.first().map(|pair| &pair.implementer),
    };
    slot.cloned().ok_or_else(|| EngineError::Other("Select an implementation model for the task.".into()))
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::doc_host::DocHostConfig;
    use zeron_proto::HarnessId;

    #[test]
    fn propose_approve_and_persist_across_reopen() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(DocsStore::open(dir.path()).unwrap());
        let doc_host = DocHost::new(
            store.clone(),
            DocHostConfig {
                device_id: "dev-1".into(),
                default_harness: Some(HarnessId::Codex),
                edge: None,
            },
        );
        let host = ProjectTasksHost::open(
            dir.path(),
            store.clone(),
            doc_host.clone(),
            "dev-1",
            "user-1",
        );

        let mut prefs = host.settings();
        assert!(!host.effective_settings("proj-1").create_task_branches.unwrap_or(false));
        prefs.global.create_task_branches = Some(true);
        prefs.per_project.entry("proj-1".into()).or_default().create_task_branches = Some(false);
        host.set_settings(prefs).unwrap();
        assert_eq!(host.effective_settings("proj-1").create_task_branches, Some(false));
        assert_eq!(host.effective_settings("proj-2").create_task_branches, Some(true));
        host.set_settings(TaskSettings::default()).unwrap();

        let (prop_id, created) = host
            .propose_subtasks(
                "proj-1",
                "standalone",
                None,
                vec![
                    ProposedTaskInput {
                        title: "Contract".into(),
                        domain: TaskDomain::General,
                        goal: "Define schema".into(),
                        acceptance_criteria: vec!["Compiles".into()],
                        architectural_assumptions: Vec::new(),
                        expected_paths: vec!["crates/proto/src/filters.rs".into()],
                        depends_on: Vec::new(),
                        execution: None,
                        verification: None,
                        auto_merge: Some(false),
                        priority: Some(1),
                    },
                    ProposedTaskInput {
                        title: "API".into(),
                        domain: TaskDomain::Backend,
                        goal: "Store filters".into(),
                        acceptance_criteria: Vec::new(),
                        architectural_assumptions: Vec::new(),
                        expected_paths: vec!["crates/engine/src/filters.rs".into()],
                        depends_on: vec![serde_json::json!(0)],
                        execution: None,
                        verification: None,
                        auto_merge: None,
                        priority: None,
                    },
                ],
                None,
            )
            .unwrap();

        assert_eq!(created.len(), 2);
        for invalid in [created[1].id.clone(), "missing".into()] {
            let patch = ProjectTaskPatch { declared_deps: Some(vec![invalid]), ..Default::default() };
            assert!(host.update_task("proj-1", &created[0].id, patch).is_err());
        }
        let stale = HashMap::from([(created[0].id.clone(), 42)]);
        assert!(host.approve_plan("proj-1", Some(&prop_id), None, Some(&stale)).is_err());
        assert!(host.snapshot("proj-1").unwrap().tasks.iter().all(|t| t.status == TaskStatus::Proposed));
        assert_eq!(created[1].declared_deps, vec![created[0].id.clone()]);
        assert_eq!(created[0].status, TaskStatus::Proposed);
        assert_eq!(
            created[0].sdlc_stages.iter().map(|stage| stage.id.as_str()).collect::<Vec<_>>(),
            ["implementation", "ci-gate", "code-review"]
        );

        let mut settings = TaskSettings::default();
        settings.global.sdlc_pipeline = serde_json::from_value(serde_json::json!([
            {
                "id": "api",
                "name": "API implementation",
                "kind": "work",
                "instructions": "Keep the schema compatible.",
                "onlySlants": ["backend"]
            },
            {
                "id": "review-api",
                "name": "Review API",
                "kind": "review",
                "onlySlants": ["backend"]
            }
        ])).unwrap();
        host.set_settings(settings).unwrap();
        let preview = host.snapshot("proj-1").unwrap();
        assert_eq!(preview.tasks.iter().find(|task| task.id == created[0].id).unwrap().sdlc_stages[0].id, "implementation");
        let model = ModelSlot {
            harness: HarnessId::Codex,
            model: "test-model".into(),
            effort: Some("high".into()),
            fast: None,
            device_target: None,
        };
        let patch = ProjectTaskPatch {
            stage_model: Some(ProjectTaskStageModelPatch {
                stage_id: "api".into(),
                index: 0,
                model: Some(model.clone()),
            }),
            ..ProjectTaskPatch::default()
        };
        let updated = host.update_task("proj-1", &created[1].id, patch.clone()).unwrap();
        assert_eq!(updated.sdlc_stages[0].models, vec![model.clone()]);
        assert_eq!(updated.sdlc_stages[0].instructions, "Keep the schema compatible.");

        let stage_settings = |target: &str| ProjectTaskPatch {
            stage_settings: Some(ProjectTaskStageSettingsPatch {
                stage_id: "review-api".into(),
                council: Some(true),
                quorum: Some(zeron_proto::CouncilQuorum::Majority),
                loop_settings: Some(ProposalStageLoop {
                    target: Some(target.into()),
                    max_iterations: 2,
                }),
            }),
            ..ProjectTaskPatch::default()
        };
        assert!(host.update_task("proj-1", &created[1].id, stage_settings("review-api")).is_err());
        host.update_task("proj-1", &created[1].id, stage_settings("api")).unwrap();
        let track_edit = |edit| ProjectTaskPatch { track_edit: Some(edit), ..ProjectTaskPatch::default() };
        host.update_task("proj-1", &created[1].id, track_edit(ProposalTrackEdit::Add { model: model.clone() })).unwrap();
        let review_process = TrackProcess::Review {
            reviewers: vec![model.clone()],
            instructions: "Review the backend contract.".into(),
            council: None,
            quorum: zeron_proto::CouncilQuorum::Unanimous,
            failure: ProposalStageLoop { target: Some("api".into()), max_iterations: 1 },
        };
        host.update_task("proj-1", &created[1].id, track_edit(ProposalTrackEdit::SetProcess {
            track_id: 2, stage_id: "review-api".into(), process: Some(review_process.clone()),
        })).unwrap();
        assert!(host.update_task("proj-1", &created[1].id, track_edit(ProposalTrackEdit::Remove { track_id: 1 })).is_err());
        let review_passes = ProjectTaskPatch { review_passes: Some(2), ..ProjectTaskPatch::default() };
        host.update_task("proj-1", &created[0].id, review_passes.clone()).unwrap();

        let mut settings = host.settings();
        settings.global.sdlc_pipeline.push(serde_json::from_value(serde_json::json!({
            "id": "docs", "name": "Documentation", "kind": "work", "onlySlants": ["backend"]
        })).unwrap());
        host.set_settings(settings).unwrap();
        let refreshed = host.snapshot("proj-1").unwrap();
        let api = refreshed.tasks.iter().find(|task| task.id == created[1].id).unwrap();
        assert_eq!(api.sdlc_stages.iter().map(|stage| stage.id.as_str()).collect::<Vec<_>>(), ["api", "review-api", "docs"]);
        assert_eq!(api.sdlc_stages[0].models, vec![model.clone()]);
        assert_eq!(api.sdlc_stages[1].loop_target.as_deref(), Some("api"));

        let approved = host.approve_proposal("proj-1", Some(&prop_id), None).unwrap();
        assert_eq!(approved.len(), 2);
        assert!(host.update_task("proj-1", &created[1].id, patch).is_err());
        assert!(host.update_task("proj-1", &created[1].id, stage_settings("api")).is_err());
        assert!(host.update_task("proj-1", &created[1].id, track_edit(ProposalTrackEdit::Remove { track_id: 2 })).is_err());
        assert!(host.update_task("proj-1", &created[0].id, review_passes).is_err());

        host.set_automatic_queue("proj-1", true).unwrap();
        host.set_settings(TaskSettings::default()).unwrap();

        // Reopen from DocsStore to verify task and approval preference persistence.
        let host2 = ProjectTasksHost::open(
            dir.path(),
            store,
            doc_host,
            "dev-1",
            "user-1",
        );
        let snap = host2.snapshot("proj-1").unwrap();
        assert_eq!(snap.tasks.len(), 2);
        let api = snap.tasks.iter().find(|task| task.id == created[1].id).unwrap();
        assert_eq!(api.sdlc_stages[0].models, vec![model]);
        assert!(api.sdlc_stages[1].council);
        assert_eq!(api.sdlc_stages[1].quorum, zeron_proto::CouncilQuorum::Majority);
        assert_eq!(api.sdlc_stages[1].loop_target.as_deref(), Some("api"));
        assert_eq!(api.sdlc_stages[1].max_iterations, 2);
        assert_eq!(api.sdlc_stages[2].id, "docs");
        assert!(api.sdlc_tracks[0].processes.is_empty());
        assert_eq!(api.sdlc_tracks[1].processes.get("review-api"), Some(&review_process));
        let contract = snap.tasks.iter().find(|task| task.id == created[0].id).unwrap();
        assert_eq!(contract.verification.max_review_iterations, 2);
        assert!(snap.tasks.iter().all(|t| t.status == TaskStatus::PendingTriage));

        let input = ProposedTaskInput {
            title: "Follow-up".into(),
            domain: TaskDomain::General,
            goal: "Verify stored filters".into(),
            acceptance_criteria: Vec::new(),
            architectural_assumptions: Vec::new(),
            expected_paths: Vec::new(),
            depends_on: Vec::new(),
            execution: None,
            verification: None,
            auto_merge: None,
            priority: None,
        };
        let make_proposal = |project_id| {
            host2
                .propose_subtasks(project_id, "standalone", None, vec![input.clone()], None)
                .unwrap()
                .1
                .remove(0)
        };
        let mut events = host2.subscribe_events();
        let queued = make_proposal("proj-1");
        assert_eq!(queued.status, TaskStatus::PendingTriage);
        assert!(matches!(
            events.try_recv().unwrap(),
            ProjectTaskEvent::SnapshotUpdated { .. }
        ));
        assert!(matches!(
            events.try_recv().unwrap(),
            ProjectTaskEvent::TasksApproved { project_id, task_ids }
                if project_id == "proj-1" && task_ids == vec![queued.id]
        ));
        let (_, draft) = host2.submit_plan("proj-1", "chat", Some("turn"), vec![input.clone()], None, true).unwrap();
        assert_eq!(draft[0].status, TaskStatus::Proposed);
        let (_, retry) = host2.submit_plan("proj-1", "chat", Some("turn"), vec![input.clone()], None, true).unwrap();
        assert_eq!(retry[0].id, draft[0].id);
        let repo = tempfile::tempdir().unwrap();
        std::fs::create_dir(repo.path().join(".zeron")).unwrap();
        std::fs::write(repo.path().join(".zeron/project.toml"), "ci_commands = ['echo untrusted']").unwrap();
        let (_, untrusted) = host2.propose_subtasks("proj-1", "chat", Some("another"), vec![input.clone()], Some(repo.path())).unwrap();
        assert_eq!(untrusted[0].status, TaskStatus::Proposed);
        let decision = |text: &str, replaces: Option<String>| crate::task_context::Request {
            project_id: "proj-1".into(), task_id: draft[0].id.clone(), expected_version: draft[0].version,
            text: Some(text.into()), replaces, decision_id: None, placement: None,
        };
        let initial = host2.decisions(&draft[0], Some(decision("Use feature", None))).unwrap();
        let id = serde_json::to_value(&initial).unwrap()[0]["id"].as_str().unwrap().to_owned();
        host2.decisions(&draft[0], Some(decision("Use main", Some(id.clone())))).unwrap();
        assert!(host2.decisions(&draft[0], Some(decision("Stale", Some(id)))).is_err());
        let history = host2.decisions(&draft[0], None).unwrap();
        assert_eq!(history.len(), 2);
        let current = crate::task_context::assignment(history).unwrap();
        assert_eq!(current.len(), 1);
        assert!(current[0].contains("Use main"));
        let choose = |placement| {
            let mut req = decision("", None);
            req.text = None;
            req.placement = Some(placement);
            req.decision_id = serde_json::to_value(host2.decisions(&draft[0], None).unwrap()).unwrap()[1]["id"].as_str().map(str::to_owned);
            host2.decisions(&draft[0], Some(req)).unwrap();
            crate::task_context::assignment(host2.decisions(&draft[0], None).unwrap()).unwrap()
        };
        assert!(choose(crate::task_context::Preference::Exclude).is_empty());
        assert_eq!(choose(crate::task_context::Preference::Pin), current);
        assert!(host2.submit_plan("proj-1", "task-run-child", None, vec![input.clone()], None, false).is_err());
        assert_eq!(make_proposal("proj-2").status, TaskStatus::Proposed);
        host2.set_automatic_queue("proj-1", false).unwrap();
        assert_eq!(make_proposal("proj-1").status, TaskStatus::Proposed);
    }

    #[test]
    fn workflow_id_patch_updates_stages_and_parallel_tracks() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(DocsStore::open(dir.path()).unwrap());
        let doc_host = DocHost::new(
            store.clone(),
            DocHostConfig {
                device_id: "dev-1".into(),
                default_harness: Some(HarnessId::Codex),
                edge: None,
            },
        );
        let host = ProjectTasksHost::open(dir.path(), store, doc_host, "dev-1", "user-1");

        let codex = ModelSlot {
            harness: HarnessId::Codex,
            model: "gpt-5.3-codex".into(),
            effort: None,
            fast: None,
            device_target: None,
        };
        let kimi = ModelSlot {
            harness: HarnessId::ClaudeCode,
            model: "kimi-k2".into(),
            effort: None,
            fast: None,
            device_target: None,
        };

        let mut settings = TaskSettings::default();
        settings.global.workflows = vec![zeron_proto::WorkflowPreset {
            id: "wf-compare".into(),
            name: "Full vs Lean Compare".into(),
            stages: Vec::new(),
            required_outputs: Vec::new(),
            tracks: vec![
                zeron_proto::WorkflowTrack {
                    id: "track-a".into(),
                    name: "Full verified".into(),
                    sdlc_pipeline: serde_json::from_value(serde_json::json!([
                        { "id": "implementation", "name": "Implement", "kind": "work", "models": [codex] },
                        { "id": "checks", "name": "Checks", "kind": "check", "loopTarget": "implementation", "maxIterations": 2 },
                        { "id": "review", "name": "Code review", "kind": "review", "models": [codex], "loopTarget": "implementation", "maxIterations": 2 }
                    ])).unwrap(),
                },
                zeron_proto::WorkflowTrack {
                    id: "track-b".into(),
                    name: "Lean fast".into(),
                    sdlc_pipeline: serde_json::from_value(serde_json::json!([
                        { "id": "implementation", "name": "Implement", "kind": "work", "models": [kimi] },
                        { "id": "checks", "name": "Checks", "kind": "check", "loopTarget": "implementation", "maxIterations": 1 }
                    ])).unwrap(),
                },
            ],
        }];
        host.set_settings(settings).unwrap();

        let input = ProposedTaskInput {
            title: "Empty states".into(),
            domain: TaskDomain::Frontend,
            goal: "Update empty states".into(),
            acceptance_criteria: Vec::new(),
            architectural_assumptions: Vec::new(),
            expected_paths: Vec::new(),
            depends_on: Vec::new(),
            execution: None,
            verification: None,
            auto_merge: None,
            priority: None,
        };
        let (_, created) = host
            .propose_subtasks("proj-1", "standalone", None, vec![input], None)
            .unwrap();
        let updated = host
            .update_task(
                "proj-1",
                &created[0].id,
                ProjectTaskPatch {
                    workflow_id: Some("wf-compare".into()),
                    ..ProjectTaskPatch::default()
                },
            )
            .unwrap();

        assert_eq!(updated.workflow_id.as_deref(), Some("wf-compare"));
        assert_eq!(
            updated.sdlc_stages.iter().map(|s| s.id.as_str()).collect::<Vec<_>>(),
            ["implementation", "checks", "review"]
        );
        assert_eq!(updated.sdlc_tracks.len(), 2);
        assert_eq!(updated.sdlc_tracks[0].implementer.as_ref().map(|m| m.model.as_str()), Some("gpt-5.3-codex"));
        assert_eq!(updated.sdlc_tracks[1].implementer.as_ref().map(|m| m.model.as_str()), Some("kimi-k2"));
    }

    #[test]
    fn stage_model_allows_multi_model_without_council_and_preserves_models_on_toggle() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(DocsStore::open(dir.path()).unwrap());
        let doc_host = DocHost::new(
            store.clone(),
            DocHostConfig {
                device_id: "dev-1".into(),
                default_harness: Some(HarnessId::Codex),
                edge: None,
            },
        );
        let host = ProjectTasksHost::open(dir.path(), store, doc_host, "dev-1", "user-1");

        let codex = ModelSlot {
            harness: zeron_proto::HarnessId::Codex,
            model: "gpt-5.3-codex".into(),
            effort: None,
            fast: None,
            device_target: None,
        };
        let opus = ModelSlot {
            harness: zeron_proto::HarnessId::ClaudeCode,
            model: "opus".into(),
            effort: None,
            fast: None,
            device_target: None,
        };

        let mut settings = TaskSettings::default();
        settings.global.sdlc_pipeline = serde_json::from_value(serde_json::json!([
            { "id": "impl", "name": "Implementation", "kind": "work", "models": [codex] },
            { "id": "review", "name": "Code Review", "kind": "review", "models": [codex] }
        ]))
        .unwrap();
        host.set_settings(settings).unwrap();

        let input = ProposedTaskInput {
            title: "Multi-model stage check".into(),
            domain: TaskDomain::General,
            goal: "Verify multi-model work and review without requiring council=true".into(),
            acceptance_criteria: Vec::new(),
            architectural_assumptions: Vec::new(),
            expected_paths: Vec::new(),
            depends_on: Vec::new(),
            execution: None,
            verification: None,
            auto_merge: None,
            priority: None,
        };
        let (_, created) = host
            .propose_subtasks("proj-1", "standalone", None, vec![input], None)
            .unwrap();
        let task_id = &created[0].id;

        // Append a second model to Implementation and Code Review while council == false.
        let updated = host
            .update_task(
                "proj-1",
                task_id,
                ProjectTaskPatch {
                    stage_model: Some(ProjectTaskStageModelPatch {
                        stage_id: "impl".into(),
                        index: 1,
                        model: Some(opus.clone()),
                    }),
                    ..ProjectTaskPatch::default()
                },
            )
            .unwrap();
        assert_eq!(updated.sdlc_stages[0].models.len(), 2);
        assert!(!updated.sdlc_stages[0].council);

        let updated = host
            .update_task(
                "proj-1",
                task_id,
                ProjectTaskPatch {
                    stage_model: Some(ProjectTaskStageModelPatch {
                        stage_id: "review".into(),
                        index: 1,
                        model: Some(opus.clone()),
                    }),
                    ..ProjectTaskPatch::default()
                },
            )
            .unwrap();
        assert_eq!(updated.sdlc_stages[1].models.len(), 2);
        assert!(!updated.sdlc_stages[1].council);

        // Toggling council on and back off preserves both models.
        let toggled_on = host
            .update_task(
                "proj-1",
                task_id,
                ProjectTaskPatch {
                    stage_settings: Some(ProjectTaskStageSettingsPatch {
                        stage_id: "review".into(),
                        council: Some(true),
                        quorum: Some(zeron_proto::CouncilQuorum::Majority),
                        loop_settings: None,
                    }),
                    ..ProjectTaskPatch::default()
                },
            )
            .unwrap();
        assert!(toggled_on.sdlc_stages[1].council);
        assert_eq!(toggled_on.sdlc_stages[1].models, vec![codex.clone(), opus.clone()]);

        let toggled_off = host
            .update_task(
                "proj-1",
                task_id,
                ProjectTaskPatch {
                    stage_settings: Some(ProjectTaskStageSettingsPatch {
                        stage_id: "review".into(),
                        council: Some(false),
                        quorum: None,
                        loop_settings: None,
                    }),
                    ..ProjectTaskPatch::default()
                },
            )
            .unwrap();
        assert!(!toggled_off.sdlc_stages[1].council);
        assert_eq!(toggled_off.sdlc_stages[1].models, vec![codex.clone(), opus.clone()]);

        // Multi-track SetImplementers supports 2+ models on Track 2 with council=false or true.
        host.update_task(
            "proj-1",
            task_id,
            ProjectTaskPatch {
                track_edit: Some(ProposalTrackEdit::Add { model: codex.clone() }),
                ..ProjectTaskPatch::default()
            },
        )
        .unwrap();
        let multi = host
            .update_task(
                "proj-1",
                task_id,
                ProjectTaskPatch {
                    track_edit: Some(ProposalTrackEdit::SetImplementers {
                        track_id: 2,
                        models: vec![codex.clone(), opus.clone()],
                        council: Some(false),
                    }),
                    ..ProjectTaskPatch::default()
                },
            )
            .unwrap();
        assert_eq!(multi.sdlc_tracks.len(), 2);
        assert_eq!(multi.sdlc_tracks[1].implementers, vec![codex, opus]);
        assert!(!multi.sdlc_tracks[1].implementer_council);
    }

    fn make_test_host(dir: &tempfile::TempDir) -> (Arc<DocsStore>, DocHost, ProjectTasksHost) {
        let store = Arc::new(DocsStore::open(dir.path()).unwrap());
        let doc_host = DocHost::new(
            store.clone(),
            DocHostConfig {
                device_id: "dev-1".into(),
                default_harness: Some(HarnessId::Codex),
                edge: None,
            },
        );
        let host = ProjectTasksHost::open(dir.path(), store.clone(), doc_host.clone(), "dev-1", "user-1");
        (store, doc_host, host)
    }

    #[test]
    fn execution_defaults_are_independent_and_survive_legacy_settings_saves() {
        use zeron_proto::{TaskGitDelivery, TaskWorkspace};
        let dir = tempfile::tempdir().unwrap();
        let (_, _, host) = make_test_host(&dir);
        let before = host.settings();
        host.set_execution_default(None, |p| {
            p.workspace = Some(TaskWorkspace::CurrentCheckout);
            p.git_delivery = Some(TaskGitDelivery::MergeBranch);
        }).unwrap();
        host.set_execution_default(Some("atlas"), |p| {
            p.workspace = Some(TaskWorkspace::IsolatedWorkspace);
        }).unwrap();
        host.set_model_settings(before).unwrap();
        let effective = load_settings(&host.inner.settings_path).execution;
        assert_eq!(effective.effective_for("atlas").workspace, Some(TaskWorkspace::IsolatedWorkspace));
        assert_eq!(effective.effective_for("atlas").git_delivery, Some(TaskGitDelivery::MergeBranch));
        assert_eq!(effective.effective_for("borealis").workspace, Some(TaskWorkspace::CurrentCheckout));
        host.set_execution_default(Some("atlas"), |p| p.workspace = None).unwrap();
        let effective = load_settings(&host.inner.settings_path).execution;
        assert_eq!(effective.effective_for("atlas"), effective.global);
        assert!(!effective.per_project.contains_key("atlas"));
    }

    fn make_attempt(id: &str, status: AttemptStatus, rev: Option<&str>, superseded: bool) -> zeron_proto::AttemptRun {
        zeron_proto::AttemptRun {
            workflow_track_id: None,
            usage: None,
            id: id.into(),
            label: id.into(),
            pair_index: None,
            implementer: ModelSlot {
                harness: HarnessId::Codex,
                model: "gpt-5.3-codex".into(),
                effort: None,
                fast: None,
                device_target: None,
            },
            child_chat_id: None,
            stage_traces: Default::default(),
            active_stage_id: None,
            worktree_path: None,
            branch: Some("feature/a".into()),
            verified_version: None,
            delivery_started_at: None,
            base_revision: None,
            candidate_revision: rev.map(str::to_owned),
            generation: 0,
            superseded,
            status,
            ci_retries: 0,
            review_iteration: 0,
            ci_results: Vec::new(),
            review_verdicts: Vec::new(),
            diff_summary: None,
            error: None,
            created_at: 1,
            updated_at: 1,
        }
    }

    #[test]
    fn select_candidate_persists_without_settling_and_guards_invalid_attempts() {
        let dir = tempfile::tempdir().unwrap();
        let (store, doc_host, host) = make_test_host(&dir);
        let (_, created) = host
            .propose_subtasks(
                "proj-1",
                "standalone",
                None,
                vec![
                    ProposedTaskInput {
                        title: "A".into(),
                        domain: TaskDomain::Backend,
                        goal: "Expose revision".into(),
                        acceptance_criteria: Vec::new(),
                        architectural_assumptions: Vec::new(),
                        expected_paths: Vec::new(),
                        depends_on: Vec::new(),
                        execution: None,
                        verification: None,
                        auto_merge: None,
                        priority: None,
                    },
                    ProposedTaskInput {
                        title: "B".into(),
                        domain: TaskDomain::Frontend,
                        goal: "Show revision badge".into(),
                        acceptance_criteria: Vec::new(),
                        architectural_assumptions: Vec::new(),
                        expected_paths: Vec::new(),
                        depends_on: vec![serde_json::json!(0)],
                        execution: None,
                        verification: None,
                        auto_merge: None,
                        priority: None,
                    },
                ],
                None,
            )
            .unwrap();
        let a_id = created[0].id.clone();
        let b_id = created[1].id.clone();

        // Populate attempts on A and queue B.
        host.mutate_doc("proj-1", |doc| {
            let mut a = doc.get_task(&a_id).unwrap();
            a.status = TaskStatus::NeedsHumanReview;
            a.attempts = vec![
                make_attempt("att-1", AttemptStatus::Passed, Some("47ac801"), false),
                make_attempt("att-2", AttemptStatus::Passed, Some("83bd104"), false),
                make_attempt("att-failed", AttemptStatus::Failed, Some("bad0001"), false),
                make_attempt("att-uncap", AttemptStatus::Passed, None, false),
                make_attempt("att-old", AttemptStatus::Passed, Some("1111111"), true),
            ];
            doc.upsert_task(&a)?;
            let mut b = doc.get_task(&b_id).unwrap();
            b.status = TaskStatus::Queued;
            doc.upsert_task(&b)?;
            Ok(())
        })
        .unwrap();

        let mut events = host.subscribe_events();
        // Reject missing version (upgrade_required).
        assert!(host.select_attempt("proj-1", &a_id, "att-2", None, Some("83bd104")).unwrap_err().to_string().contains("upgrade_required"));
        // Reject failed, uncaptured, missing, superseded, and stale version.
        assert!(host.select_attempt("proj-1", &a_id, "att-failed", Some(0), Some("bad0001")).unwrap_err().to_string().contains("failed_attempt"));
        assert!(host.select_attempt("proj-1", &a_id, "att-uncap", Some(0), None).unwrap_err().to_string().contains("uncaptured_revision"));
        assert!(host.select_attempt("proj-1", &a_id, "att-missing", Some(0), Some("000")).unwrap_err().to_string().contains("missing_revision"));
        assert!(host.select_attempt("proj-1", &a_id, "att-old", Some(0), Some("1111111")).unwrap_err().to_string().contains("superseded_attempt"));
        assert!(host.select_attempt("proj-1", &a_id, "att-2", Some(99), Some("83bd104")).unwrap_err().to_string().contains("stale_version"));

        // Select att-2 cleanly: status stays NeedsHumanReview, PendingEffect recorded, NO TaskSettled emitted.
        assert!(host.select_attempt("proj-1", &a_id, "att-2", Some(0), None).is_err());
        let selected = host.select_attempt("proj-1", &a_id, "att-2", Some(0), Some("83bd104")).unwrap();
        assert_eq!(selected.status, TaskStatus::NeedsHumanReview);
        assert_eq!(selected.selected_attempt_id.as_deref(), Some("att-2"));
        assert_eq!(selected.selected_candidate_revision.as_deref(), Some("83bd104"));
        assert_eq!(selected.integration_status, Some(IntegrationStatus::Pending));
        assert_eq!(selected.version, 1);
        assert!(selected.pending_effects.iter().any(|e| matches!(e, PendingEffect::IntegrationPending { candidate_revision, target_ref, .. } if candidate_revision == "83bd104" && target_ref == "main")));

        // Verify no TaskSettled event was emitted.
        while let Ok(ev) = events.try_recv() {
            assert!(!matches!(ev, ProjectTaskEvent::TaskSettled { .. }), "select_attempt must not emit TaskSettled");
        }

        // Selecting a second time with stale version fails; selecting with current version succeeds.
        assert!(host.select_attempt("proj-1", &a_id, "att-1", Some(0), Some("47ac801")).is_err());
        let reselected = host.select_attempt("proj-1", &a_id, "att-1", Some(1), Some("47ac801")).unwrap();
        assert_eq!(reselected.selected_attempt_id.as_deref(), Some("att-1"));
        assert_eq!(reselected.version, 2);

        // Reopen from DocsStore: selection survives restart and B is still waiting.
        let reopened = ProjectTasksHost::open(dir.path(), store, doc_host, "dev-1", "user-1");
        let snap = reopened.snapshot("proj-1").unwrap();
        let a_after = snap.tasks.iter().find(|t| t.id == a_id).unwrap();
        let b_after = snap.tasks.iter().find(|t| t.id == b_id).unwrap();
        assert_eq!(a_after.selected_candidate_revision.as_deref(), Some("47ac801"));
        assert!(!dependencies_satisfied(b_after, &snap.tasks));
    }

    #[test]
    fn dependencies_enforce_target_receipts_waivers_cycles_and_retention() {
        let dir = tempfile::tempdir().unwrap();
        let (_, _, host) = make_test_host(&dir);
        let (_, created) = host
            .propose_subtasks(
                "proj-1",
                "standalone",
                None,
                vec![
                    ProposedTaskInput {
                        title: "A".into(),
                        domain: TaskDomain::Backend,
                        goal: "A".into(),
                        acceptance_criteria: Vec::new(),
                        architectural_assumptions: Vec::new(),
                        expected_paths: Vec::new(),
                        depends_on: Vec::new(),
                        execution: None,
                        verification: None,
                        auto_merge: None,
                        priority: None,
                    },
                    ProposedTaskInput {
                        title: "B".into(),
                        domain: TaskDomain::Frontend,
                        goal: "B".into(),
                        acceptance_criteria: Vec::new(),
                        architectural_assumptions: Vec::new(),
                        expected_paths: Vec::new(),
                        depends_on: vec![serde_json::json!(0)],
                        execution: None,
                        verification: None,
                        auto_merge: None,
                        priority: None,
                    },
                    ProposedTaskInput {
                        title: "C".into(),
                        domain: TaskDomain::Frontend,
                        goal: "C".into(),
                        acceptance_criteria: Vec::new(),
                        architectural_assumptions: Vec::new(),
                        expected_paths: Vec::new(),
                        depends_on: vec![serde_json::json!(0)],
                        execution: None,
                        verification: None,
                        auto_merge: None,
                        priority: None,
                    },
                ],
                None,
            )
            .unwrap();
        let a_id = created[0].id.clone();
        let b_id = created[1].id.clone();
        let c_id = created[2].id.clone();

        // Mark A complete immediately without a receipt: B and C must still wait.
        host.mutate_doc("proj-1", |doc| {
            let mut a = doc.get_task(&a_id).unwrap();
            a.status = TaskStatus::NeedsHumanReview;
            a.attempts = vec![make_attempt("att-a", AttemptStatus::Passed, Some("83bd104"), false)];
            doc.upsert_task(&a)?;
            Ok(())
        })
        .unwrap();
        host.select_attempt("proj-1", &a_id, "att-a", Some(0), Some("83bd104")).unwrap();
        let closed_a = host.complete_task("proj-1", &a_id, Some(1), &[]).unwrap();
        assert_eq!(closed_a.status, TaskStatus::Completed);
        assert!(closed_a.closure.is_some());
        assert!(!closed_a.pending_effects.is_empty());

        let snap = host.snapshot("proj-1").unwrap();
        let b = snap.tasks.iter().find(|t| t.id == b_id).unwrap();
        let c = snap.tasks.iter().find(|t| t.id == c_id).unwrap();
        assert!(!dependencies_satisfied(b, &snap.tasks));
        assert!(!dependencies_satisfied(c, &snap.tasks));

        // Synthetic receipt for wrong target keeps B blocked with WrongTarget.
        host.record_integration_receipt(
            "proj-1",
            &a_id,
            IntegrationReceipt {
                attempt_id: "att-a".into(),
                candidate_revision: "83bd104".into(),
                target_ref: "feature/ui".into(),
                recorded_at: 100,
                verified: true,
            },
        )
        .unwrap();
        let snap = host.snapshot("proj-1").unwrap();
        let b = snap.tasks.iter().find(|t| t.id == b_id).unwrap();
        let evals = evaluate_task_dependencies(b, &snap.tasks);
        assert!(matches!(evals[0].state, DependencyState::WrongTarget { .. }));

        // Redirect B to itself (cycle) must fail.
        assert!(host.resolve_dependency(
            "proj-1",
            &b_id,
            &a_id,
            DependencyResolutionAction::Redirect { replacement_task_id: b_id.clone() },
            Some(b.version),
        ).is_err());

        // Waiving B's edge lets B proceed while C still waits!
        host.resolve_dependency(
            "proj-1",
            &b_id,
            &a_id,
            DependencyResolutionAction::ProceedAnyway { note: Some("manual waiver".into()) },
            Some(b.version),
        )
        .unwrap();
        let snap = host.snapshot("proj-1").unwrap();
        assert!(dependencies_satisfied(snap.tasks.iter().find(|t| t.id == b_id).unwrap(), &snap.tasks));
        assert!(!dependencies_satisfied(snap.tasks.iter().find(|t| t.id == c_id).unwrap(), &snap.tasks));

        // Valid receipt on main satisfies C too.
        host.record_integration_receipt(
            "proj-1",
            &a_id,
            IntegrationReceipt {
                attempt_id: "att-a".into(),
                candidate_revision: "83bd104".into(),
                target_ref: "main".into(),
                recorded_at: 200,
                verified: true,
            },
        )
        .unwrap();
        let snap = host.snapshot("proj-1").unwrap();
        assert!(dependencies_satisfied(snap.tasks.iter().find(|t| t.id == c_id).unwrap(), &snap.tasks));

        // Board retention rejects 0 days and removes old completed task A after 7 days.
        let mut bad_settings = host.settings();
        bad_settings.global.board_retention = BoardRetentionPolicy::AfterDays { days: 0 };
        assert!(host.set_settings(bad_settings).unwrap_err().to_string().contains("Enter at least one day."));

        let mut ok_settings = host.settings();
        ok_settings.global.board_retention = BoardRetentionPolicy::AfterDays { days: 7 };
        host.set_settings(ok_settings).unwrap();
        let removed = host.apply_board_retention("proj-1", Some(closed_a.updated_at + 8 * MS_PER_DAY)).unwrap();
        assert_eq!(removed, vec![a_id.clone()]);

        // Restore visibility leaves status Completed and never dispatches.
        let snap = host.snapshot("proj-1").unwrap();
        let a_removed = snap.tasks.iter().find(|t| t.id == a_id).unwrap();
        assert!(a_removed.removed_from_board_at.is_some());
        let restored = host.restore_task_to_board("proj-1", &a_id, Some(a_removed.version)).unwrap();
        assert!(restored.removed_from_board_at.is_none());
        assert_eq!(restored.status, TaskStatus::Completed);
    }

    #[test]
    fn stop_persists_intent_and_ignores_stale_generation_ack() {
        let dir = tempfile::tempdir().unwrap();
        let (_, _, host) = make_test_host(&dir);
        let (_, created) = host
            .propose_subtasks(
                "proj-1",
                "standalone",
                None,
                vec![ProposedTaskInput {
                    title: "Long run".into(),
                    domain: TaskDomain::Backend,
                    goal: "Work".into(),
                    acceptance_criteria: Vec::new(),
                    architectural_assumptions: Vec::new(),
                    expected_paths: Vec::new(),
                    depends_on: Vec::new(),
                    execution: None,
                    verification: None,
                    auto_merge: None,
                    priority: None,
                }],
                None,
            )
            .unwrap();
        let id = created[0].id.clone();
        host.mutate_doc("proj-1", |doc| {
            let mut t = doc.get_task(&id).unwrap();
            t.status = TaskStatus::InProgress;
            t.attempt_generation = 3;
            doc.upsert_task(&t)?;
            Ok(())
        })
        .unwrap();

        let stopped = host.stop_task("proj-1", &id, Some(0)).unwrap();
        assert_eq!(stopped.stop_intent.as_ref().unwrap().state, StopState::Stopping);
        assert!(stopped.pending_effects.iter().any(|e| matches!(e, PendingEffect::WorkerStopPending { attempt_generation: 3, .. })));

        // Obsolete generation ack is ignored.
        assert!(host.acknowledge_task_stopped("proj-1", &id, 2).unwrap().is_none());
        // Matching generation ack transitions to Paused and clears WorkerStopPending.
        let paused = host.acknowledge_task_stopped("proj-1", &id, 3).unwrap().unwrap();
        assert_eq!(paused.stop_intent.as_ref().unwrap().state, StopState::Paused);
        assert!(paused.pending_effects.is_empty());
        assert_eq!(paused.status, TaskStatus::NeedsHumanReview);
    }

    #[test]
    fn propose_subtasks_supersedes_unapproved_proposals_in_same_chat() {
        let dir = tempfile::tempdir().unwrap();
        let (_, _, host) = make_test_host(&dir);
        let batch = |label: &str| {
            (1..=3)
                .map(|i| ProposedTaskInput {
                    title: format!("{label} task {i}"),
                    domain: TaskDomain::General,
                    goal: format!("Goal {i}"),
                    acceptance_criteria: Vec::new(),
                    architectural_assumptions: Vec::new(),
                    expected_paths: Vec::new(),
                    depends_on: Vec::new(),
                    execution: None,
                    verification: None,
                    auto_merge: None,
                    priority: None,
                })
                .collect()
        };

        host.propose_subtasks("proj-1", "chat-orch", Some("turn-1"), batch("v1"), None).unwrap();
        host.propose_subtasks("proj-1", "chat-orch", Some("turn-2"), batch("v2"), None).unwrap();
        host.propose_subtasks("proj-1", "chat-orch", Some("turn-3"), batch("v3"), None).unwrap();

        let snap = host.snapshot("proj-1").unwrap();
        assert_eq!(snap.tasks.len(), 3, "expected only latest batch, got {}", snap.tasks.len());
        assert!(snap.tasks.iter().all(|t| t.title.starts_with("v3 ")));
    }

    #[test]
    fn slant_config_expands_tracks_and_candidates() {
        let dir = tempfile::tempdir().unwrap();
        let (_, _, host) = make_test_host(&dir);
        let slot = |harness, model: &str| ModelSlot {
            harness,
            model: model.into(),
            effort: None,
            fast: None,
            device_target: None,
        };
        let mut settings = host.settings();
        settings.global.workflows = vec![
            zeron_proto::WorkflowPreset {
                id: "wf-ui".into(),
                name: "UI Feature".into(),
                stages: vec![
                    zeron_proto::SdlcStage {
                        id: "impl".into(),
                        name: "Implement".into(),
                        kind: SdlcStageKind::Work,
                        ..Default::default()
                    },
                    zeron_proto::SdlcStage {
                        id: "review".into(),
                        name: "Review".into(),
                        kind: SdlcStageKind::Review,
                        ..Default::default()
                    },
                ],
                required_outputs: vec!["Screenshots".into()],
                tracks: Vec::new(),
            },
            zeron_proto::WorkflowPreset {
                id: "wf-fast".into(),
                name: "Fast Prototype".into(),
                stages: vec![zeron_proto::SdlcStage {
                    id: "impl".into(),
                    name: "Implement".into(),
                    kind: SdlcStageKind::Work,
                    ..Default::default()
                }],
                required_outputs: Vec::new(),
                tracks: Vec::new(),
            },
        ];

        // Case 1: 1 workflow x 2 candidates
        settings.global.slants.insert(
            "frontend".into(),
            zeron_proto::SlantConfig {
                guidance: "UI work".into(),
                tracks: vec![zeron_proto::SlantTrackBinding {
                    id: "t1".into(),
                    workflow_id: "wf-ui".into(),
                    sync_downstream: true,
                    candidates: vec![
                        zeron_proto::SlantCandidate {
                            id: "c1".into(),
                            label: "Primary".into(),
                            stage_models: BTreeMap::from([
                                ("impl".into(), vec![slot(HarnessId::ClaudeCode, "claude-sonnet-4-6")]),
                                ("review".into(), vec![slot(HarnessId::Codex, "gpt-5.3")]),
                            ]),
                        },
                        zeron_proto::SlantCandidate {
                            id: "c2".into(),
                            label: "Alt".into(),
                            stage_models: BTreeMap::from([
                                ("impl".into(), vec![slot(HarnessId::Codex, "gpt-5.3")]),
                            ]),
                        },
                    ],
                }],
            },
        );
        host.set_settings(settings.clone()).unwrap();

        let mk_input = |domain| ProposedTaskInput {
            title: "Build view".into(),
            domain,
            goal: "Build it".into(),
            acceptance_criteria: Vec::new(),
            architectural_assumptions: Vec::new(),
            expected_paths: Vec::new(),
            depends_on: Vec::new(),
            execution: None,
            verification: None,
            auto_merge: None,
            priority: None,
        };
        let (_, created) = host.propose_subtasks("proj-1", "standalone", None, vec![mk_input(TaskDomain::Frontend)], None).unwrap();
        let tracks = &created[0].sdlc_tracks;
        assert_eq!(tracks.len(), 2);
        assert_eq!(tracks[0].workflow_id.as_deref(), Some("wf-ui"));
        assert_eq!(tracks[1].workflow_id.as_deref(), Some("wf-ui"));
        assert_eq!(tracks[0].implementer.as_ref().map(|m| m.model.as_str()), Some("claude-sonnet-4-6"));
        assert_eq!(tracks[1].implementer.as_ref().map(|m| m.model.as_str()), Some("gpt-5.3"));
        // Downstream review synced from Candidate 1
        assert_eq!(tracks[1].stages[1].models[0].model, "gpt-5.3");

        // Case 2: 2 workflows (Track 1: 2 candidates, Track 2: 1 candidate) => 3 ProposalTrack entries
        settings.global.slants.get_mut("frontend").unwrap().tracks.push(
            zeron_proto::SlantTrackBinding {
                id: "t2".into(),
                workflow_id: "wf-fast".into(),
                sync_downstream: true,
                candidates: vec![zeron_proto::SlantCandidate {
                    id: "c3".into(),
                    label: "Proto".into(),
                    stage_models: BTreeMap::from([
                        ("impl".into(), vec![slot(HarnessId::Antigravity, "gemini-pro")]),
                    ]),
                }],
            },
        );
        host.set_settings(settings).unwrap();
        let (_, created2) = host.propose_subtasks("proj-1", "standalone", None, vec![mk_input(TaskDomain::Frontend)], None).unwrap();
        let t2 = &created2[0].sdlc_tracks;
        assert_eq!(t2.len(), 3);
        assert_eq!(t2[0].workflow_id.as_deref(), Some("wf-ui"));
        assert_eq!(t2[1].workflow_id.as_deref(), Some("wf-ui"));
        assert_eq!(t2[2].workflow_id.as_deref(), Some("wf-fast"));
        assert_eq!(t2[2].implementer.as_ref().map(|m| m.model.as_str()), Some("gemini-pro"));
    }

    #[test]
    fn retry_task_requeues_failed_without_duplicating() {
        let dir = tempfile::tempdir().unwrap();
        let (_, _, host) = make_test_host(&dir);
        let (_, created) = host
            .propose_subtasks(
                "proj-1",
                "standalone",
                None,
                vec![ProposedTaskInput {
                    title: "Audit".into(),
                    domain: TaskDomain::General,
                    goal: "Audit empty states".into(),
                    acceptance_criteria: Vec::new(),
                    architectural_assumptions: Vec::new(),
                    expected_paths: Vec::new(),
                    depends_on: Vec::new(),
                    execution: None,
                    verification: None,
                    auto_merge: None,
                    priority: None,
                }],
                None,
            )
            .unwrap();
        let id = created[0].id.clone();
        host.mutate_doc("proj-1", |doc| {
            let mut t = doc.get_task(&id).unwrap();
            t.status = TaskStatus::Failed { reason: "worktree error".into() };
            t.closure = Some(TaskClosure {
                kind: TaskClosureKind::ManualComplete,
                actor: "u".into(),
                closed_at: 1,
                attempt_generation: 0,
            });
            doc.upsert_task(&t)?;
            Ok(())
        })
        .unwrap();

        let retried = host.retry_task("proj-1", &id, Some("Retry after fix".into())).unwrap();
        assert_eq!(retried.status, TaskStatus::PendingTriage);
        assert!(retried.closure.is_none());
        assert_eq!(retried.manager_note.as_deref(), Some("Retry after fix"));
        assert_eq!(host.snapshot("proj-1").unwrap().tasks.len(), 1);
    }
}
