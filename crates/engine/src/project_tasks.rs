//! Project-scoped task pool host (`project-tasks1` Loro CRDT doc + settings + `.zeron/project.toml`).
//!
//! Works identically in `WorkspaceScope::Local` (persisted solely in `DocsStore`)
//! and `WorkspaceScope::Synced` (attaches `ProjectTasksClient` to `ProjectRoom` DO
//! when online).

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
    ConflictAction, ConflictId, ConflictStatus, ExecutionPlan, ModelSlot, ProjectId,
    ProjectRules, ProjectTask, ProjectTasksSnapshot, ProposalId, ProposalStageLoop, ProposalStageOverride,
    SdlcStage, SdlcStageKind, TaskConflict, TaskDomain, TaskId,
    TaskManagerLease, TaskRoleSettings, TaskSettings, TaskStatus, VerificationPolicy,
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
    SnapshotUpdated {
        project_id: ProjectId,
    },
}

/// Input item for `ProposeSubtasks` / `CreateProjectTask`.
#[derive(Debug, Clone, Deserialize)]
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
    pub title: Option<String>,
    pub domain: Option<TaskDomain>,
    pub goal: Option<String>,
    pub acceptance_criteria: Option<Vec<String>>,
    pub architectural_assumptions: Option<Vec<String>>,
    pub expected_paths: Option<Vec<String>>,
    pub declared_deps: Option<Vec<TaskId>>,
    pub execution: Option<ExecutionPlan>,
    pub stage_model: Option<ProjectTaskStageModelPatch>,
    pub stage_settings: Option<ProjectTaskStageSettingsPatch>,
    pub review_passes: Option<u8>,
    pub verification: Option<VerificationPolicy>,
    pub auto_merge: Option<bool>,
    pub priority: Option<u8>,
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

struct OpenProjectDoc {
    doc: ProjectTasksDoc,
    tx: watch::Sender<ProjectTasksSnapshot>,
}

struct Inner {
    store: Arc<DocsStore>,
    doc_host: DocHost,
    settings_path: PathBuf,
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
                device_id: device_id.into(),
                user_id: user_id.into(),
                settings: Mutex::new(settings),
                docs: Mutex::new(HashMap::new()),
                events,
                sync_hook: Mutex::new(None),
            }),
        }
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
        if role.sdlc_pipeline.is_empty() {
            role.sdlc_pipeline.clone_from(&settings.global.sdlc_pipeline);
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
        let mut current = lock(&self.inner.settings);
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
        let mut fallback;
        let settings = if settings.sdlc_pipeline.is_empty() {
            fallback = settings.clone();
            fallback.sdlc_pipeline = default_proposal_pipeline(task);
            &fallback
        } else {
            settings
        };
        let overrides = task.sdlc_overrides.get_or_insert_with(|| {
            task.sdlc_stages.iter().map(|old| (
                old.id.clone(),
                ProposalStageOverride { models: Some(old.models.clone()), ..Default::default() },
            )).collect()
        });
        let mut resolved = settings.resolve_pipeline_for(
            &task.domain,
            &implementer,
            &task.verification.commands,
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
        task.sdlc_stages = resolved;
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
        let (result, snapshot, bytes, delta) = {
            let docs = lock(&self.inner.docs);
            let open = docs
                .get(project_id)
                .ok_or_else(|| EngineError::Other("project doc missing".into()))?;
            let vv_before = open.doc.doc().oplog_vv();
            let result = f(&open.doc)?;
            let snapshot = self.preview_snapshot(project_id, open.doc.snapshot());
            let bytes = open.doc.export_snapshot()?;
            let delta = open.doc.export_updates_from(&vv_before)?;
            open.tx.send_replace(snapshot.clone());
            (result, snapshot, bytes, delta)
        };
        let _ = snapshot;
        self.inner
            .store
            .save_snapshot(&project_tasks_doc_id(project_id), &bytes)?;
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
        let snapshot_bytes = {
            let docs = lock(&self.inner.docs);
            let open = docs
                .get(project_id)
                .ok_or_else(|| EngineError::Other("project doc missing".into()))?;
            open.doc.import_bytes(bytes)?;
            let snapshot = self.preview_snapshot(project_id, open.doc.snapshot());
            open.tx.send_replace(snapshot);
            open.doc.export_snapshot()?
        };
        self.inner
            .store
            .save_snapshot(&project_tasks_doc_id(project_id), &snapshot_bytes)?;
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
        &self,
        project_id: &str,
        origin_chat_id: &str,
        origin_turn_id: Option<&str>,
        inputs: Vec<ProposedTaskInput>,
        project_root: Option<&Path>,
    ) -> Result<(ProposalId, Vec<ProjectTask>), EngineError> {
        if inputs.is_empty() {
            return Err(EngineError::Other("propose_subtasks requires at least one task".into()));
        }
        let proposal_id = format!("prop-{}", new_id());
        let turn_id = origin_turn_id
            .map(str::to_owned)
            .unwrap_or_else(|| format!("turn-{}", new_id()));
        let now = now_ms();
        let rules = self.get_rules(project_id, project_root)?;
        let role_settings = self.effective_settings(project_id);

        // Pre-mint task IDs so intra-batch `depends_on` indices can resolve cleanly.
        let ids: Vec<TaskId> = (0..inputs.len())
            .map(|_| format!("task-{}", new_id()))
            .collect();

        let mut created = Vec::with_capacity(inputs.len());
        for (idx, input) in inputs.into_iter().enumerate() {
            let mut declared_deps = Vec::new();
            for dep in input.depends_on {
                if let Some(batch_idx) = dep.as_u64() {
                    if let Some(target_id) = ids.get(batch_idx as usize)
                        && target_id != &ids[idx]
                    {
                        declared_deps.push(target_id.clone());
                    }
                } else if let Some(dep_id) = dep.as_str() {
                    let trimmed = dep_id.trim();
                    if !trimmed.is_empty() && trimmed != ids[idx] {
                        declared_deps.push(trimmed.to_owned());
                    }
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
                current_stage_id: None,
                current_stage_name: None,
                status: TaskStatus::Proposed,
                attempts: Vec::new(),
                selected_attempt_id: None,
                manager_note: None,
                created_at: now + idx as i64,
                updated_at: now + idx as i64,
            });
        }

        let auto_queue = lock(&self.inner.settings).auto_queue_projects.contains(project_id);
        for task in &mut created {
            Self::resolve_proposal_pipeline(task, &role_settings);
            if auto_queue {
                task.status = TaskStatus::PendingTriage;
            }
        }
        self.mutate_doc(project_id, |doc| {
            doc.upsert_tasks(&created)?;
            Ok(())
        })?;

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
            current_stage_id: None,
            current_stage_name: None,
            status: TaskStatus::PendingTriage,
            attempts: Vec::new(),
            selected_attempt_id: None,
            manager_note: None,
            created_at: now,
            updated_at: now,
        };
        let task_id = task.id.clone();
        self.mutate_doc(project_id, |doc| {
            doc.upsert_task(&task)?;
            Ok(())
        })?;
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
            if patch.stage_model.is_some() || patch.stage_settings.is_some() {
                if task.status != TaskStatus::Proposed {
                    return Err(EngineError::Other(
                        "Task stages can only be changed before approval.".into(),
                    ));
                }
                Self::resolve_proposal_pipeline(&mut task, &self.effective_settings(project_id));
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
                    Some(model)
                        if change.index == models.len() && (models.is_empty() || stage.council) =>
                    {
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
            if let Some(domain) = patch.domain {
                task.domain = domain;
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
            task.updated_at = now_ms();
            doc.upsert_task(&task)?;
            Ok(task)
        })
    }

    /// Approve a `Proposed` batch (`proposal_id` or explicit `task_ids`), moving
    /// them to `PendingTriage` for the Project Task Manager.
    pub fn approve_proposal(
        &self,
        project_id: &str,
        proposal_id: Option<&str>,
        task_ids: Option<&[TaskId]>,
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
                if matches_prop || matches_id {
                    Self::resolve_proposal_pipeline(&mut task, &settings);
                    task.status = TaskStatus::PendingTriage;
                    task.updated_at = now;
                    approved_ids.push(task.id.clone());
                    changed.push(task);
                }
            }
            if !changed.is_empty() {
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

    pub fn cancel_task(&self, project_id: &str, task_id: &str) -> Result<ProjectTask, EngineError> {
        let now = now_ms();
        let task = self.mutate_doc(project_id, |doc| {
            let mut task = doc
                .get_task(task_id)
                .ok_or_else(|| EngineError::Other(format!("task '{task_id}' not found")))?;
            task.status = TaskStatus::Cancelled;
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

    /// Select a winning attempt (for multi-impl / pairs / human-review tasks) and complete the task.
    pub fn select_attempt(
        &self,
        project_id: &str,
        task_id: &str,
        attempt_id: &str,
    ) -> Result<ProjectTask, EngineError> {
        let now = now_ms();
        let task = self.mutate_doc(project_id, |doc| {
            let mut task = doc
                .get_task(task_id)
                .ok_or_else(|| EngineError::Other(format!("task '{task_id}' not found")))?;
            if !task.attempts.iter().any(|a| a.id == attempt_id) {
                return Err(EngineError::Other(format!(
                    "attempt '{attempt_id}' not found on task '{task_id}'"
                )));
            }
            task.selected_attempt_id = Some(attempt_id.to_owned());
            task.status = TaskStatus::Completed;
            task.updated_at = now;
            doc.upsert_task(&task)?;
            Ok(task)
        })?;
        let _ = self.inner.events.send(ProjectTaskEvent::TaskSettled {
            project_id: project_id.to_owned(),
            task_id: task_id.to_owned(),
        });
        Ok(task)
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
        assert!(preview.tasks.iter().find(|task| task.id == created[0].id).unwrap().sdlc_stages.is_empty());
        let model = ModelSlot {
            harness: HarnessId::Codex,
            model: "test-model".into(),
            effort: Some("high".into()),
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
        assert_eq!(make_proposal("proj-2").status, TaskStatus::Proposed);
        host2.set_automatic_queue("proj-1", false).unwrap();
        assert_eq!(make_proposal("proj-1").status, TaskStatus::Proposed);
    }
}
