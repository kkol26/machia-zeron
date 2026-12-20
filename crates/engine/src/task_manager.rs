//! Project Task Manager (Air Traffic Control) for `project-tasks1`.
//!
//! Event-driven admission controller triggered by:
//! - `TasksApproved` (`Proposed -> PendingTriage`)
//! - `TaskScopeExpanded` (mid-flight `touched_paths` overlap)
//! - `TaskSettled` (re-evaluates blocked/queued tasks)
//! - `ConflictResolved` (transitions resolved tasks)
//!
//! Performs:
//! 1. Deterministic pre-check: DAG acyclicity + `expected_paths`/`touched_paths`/
//!    `protected_paths` intersections.
//! 2. Semantic LLM pass (when a Task Manager model is configured) using ONLY
//!    structured manifests + compact active summaries + project invariants.
//! 3. Applies `manager_deps`, `TaskConflict` records, `Queued` / `NeedsDecision`
//!    transitions, and notifies affected `origin_chat_id`s + desktop banners.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::Arc;

use serde::Deserialize;
use tokio::sync::broadcast;
use zeron_proto::{
    ConflictAction, ConflictKind, ConflictOption, ConflictStatus, DependencyKind, ProjectRules,
    ProjectTask, ProjectTasksSnapshot, TaskConflict, TaskId, TaskStatus, TriageSensitivity,
    WorkspaceScope,
};

use crate::desktop_notify::{self, ViewportFocus};
use crate::doc_host::DocHost;
use crate::project_tasks::{ProjectTaskEvent, ProjectTasksHost};
use crate::registry::HarnessRegistry;
use crate::task_review::{extract_json_object, run_ephemeral_prompt};
use crate::workspace_host::WorkspaceHost;
use crate::{EngineError, new_id, now_ms};

const LEASE_TTL_MS: i64 = 30_000;

#[derive(Clone)]
pub struct TaskManager {
    inner: Arc<Inner>,
}

struct Inner {
    tasks: ProjectTasksHost,
    doc_host: DocHost,
    workspace: WorkspaceHost,
    registry: Arc<HarnessRegistry>,
    data_dir: PathBuf,
    viewport_focus: ViewportFocus,
    workspace_scope: WorkspaceScope,
}

#[derive(Debug, Clone, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct LlmTriageDecision {
    #[serde(default)]
    approve: Vec<String>,
    #[serde(default)]
    sequence: Vec<LlmSequenceDirective>,
    #[serde(default)]
    conflicts: Vec<LlmConflictDirective>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct LlmSequenceDirective {
    #[serde(alias = "task_id")]
    task_id: String,
    #[serde(default, alias = "blocked_by")]
    blocked_by: Vec<String>,
    #[serde(default)]
    reason: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct LlmConflictDirective {
    #[serde(default)]
    kind: String,
    #[serde(default, alias = "involved_tasks")]
    involved_tasks: Vec<String>,
    summary: String,
}

impl TaskManager {
    pub fn new(
        tasks: ProjectTasksHost,
        doc_host: DocHost,
        workspace: WorkspaceHost,
        registry: Arc<HarnessRegistry>,
        data_dir: PathBuf,
        viewport_focus: ViewportFocus,
        workspace_scope: WorkspaceScope,
    ) -> Self {
        Self {
            inner: Arc::new(Inner {
                tasks,
                doc_host,
                workspace,
                registry,
                data_dir,
                viewport_focus,
                workspace_scope,
            }),
        }
    }

    pub fn spawn(self) -> tokio::task::JoinHandle<()> {
        let mut rx = self.inner.tasks.subscribe_events();
        tokio::spawn(async move {
            loop {
                match rx.recv().await {
                    Ok(ProjectTaskEvent::TasksApproved { project_id, .. }) => {
                        if let Err(err) = self.triage_project(&project_id).await {
                            tracing::warn!(project = %project_id, error = %err, "task manager triage failed");
                        }
                    }
                    Ok(ProjectTaskEvent::TaskScopeExpanded {
                        project_id,
                        task_id,
                        new_paths,
                    }) => {
                        if let Err(err) = self
                            .handle_scope_expansion(&project_id, &task_id, &new_paths)
                            .await
                        {
                            tracing::warn!(project = %project_id, task = %task_id, error = %err, "scope guard check failed");
                        }
                    }
                    Ok(ProjectTaskEvent::TaskSettled { project_id, task_id }) => {
                        let _ = self.cleanup_settled_edges(&project_id, &task_id);
                    }
                    Ok(ProjectTaskEvent::ConflictResolved { project_id, .. }) => {
                        let _ = self.triage_project(&project_id).await;
                    }
                    Ok(_) => {}
                    Err(broadcast::error::RecvError::Lagged(_)) => {
                        for pid in self.inner.tasks.list_open_project_ids() {
                            let _ = self.triage_project(&pid).await;
                        }
                    }
                    Err(broadcast::error::RecvError::Closed) => break,
                }
            }
        })
    }

    /// Run admission control for all `PendingTriage` tasks in `project_id`.
    pub async fn triage_project(&self, project_id: &str) -> Result<(), EngineError> {
        let snap = self.inner.tasks.snapshot(project_id)?;
        let pending: Vec<ProjectTask> = snap
            .tasks
            .iter()
            .filter(|t| t.status == TaskStatus::PendingTriage)
            .cloned()
            .collect();
        if pending.is_empty() {
            return Ok(());
        }

        // Multiplayer single-leader lease guard.
        if self.inner.workspace_scope != WorkspaceScope::Local {
            if !self.inner.tasks.try_acquire_lease(project_id, LEASE_TTL_MS)? {
                return Ok(());
            }
        }

        let res = self.triage_pending_batch(project_id, &snap, &pending).await;

        if self.inner.workspace_scope != WorkspaceScope::Local {
            let _ = self.inner.tasks.release_lease(project_id);
        }
        res
    }

    async fn triage_pending_batch(
        &self,
        project_id: &str,
        snap: &ProjectTasksSnapshot,
        pending: &[ProjectTask],
    ) -> Result<(), EngineError> {
        let settings = self.inner.tasks.effective_settings(project_id);
        let project_root = self.resolve_project_root(project_id);
        let rules = self
            .inner
            .tasks
            .get_rules(project_id, project_root.as_deref())?;

        // Step 1: Deterministic pre-check (cycles + file overlaps + protected paths).
        let cycles = find_cycle_task_ids(&snap.tasks);
        let active_pool: Vec<&ProjectTask> = snap
            .tasks
            .iter()
            .filter(|t| t.status.is_active())
            .collect();

        // Step 2: Optional semantic LLM pass if a Task Manager model slot is configured.
        let llm_decision = if let Some(slot) = settings.task_manager.model_slot.as_ref() {
            let prompt = build_triage_prompt(pending, &active_pool, &rules, settings.task_manager.sensitivity);
            let cwd = project_root.unwrap_or_else(std::env::temp_dir);
            match run_ephemeral_prompt(&self.inner.registry, slot, &prompt, &cwd).await {
                Ok(raw) => extract_json_object(&raw)
                    .and_then(|j| serde_json::from_str::<LlmTriageDecision>(&j).ok()),
                Err(err) => {
                    tracing::debug!(error = %err, "task manager LLM pass failed; using deterministic admission");
                    None
                }
            }
        } else {
            None
        };

        let now = now_ms();
        let mut newly_queued = Vec::new();
        let mut conflicts_created = Vec::new();
        let mut updated_tasks = Vec::new();

        for task in pending {
            let mut task = task.clone();

            // Check dependency cycles first.
            if cycles.contains(&task.id) {
                let conflict = make_conflict(
                    project_id,
                    ConflictKind::ArchitecturalCollision,
                    vec![task.clone()],
                    format!("Dependency cycle detected involving task '{}'.", task.title),
                    vec![ConflictOption {
                        id: "cancel".into(),
                        label: format!("Cancel '{}'", task.title),
                        description: "Break the cycle by cancelling this task.".into(),
                        action: ConflictAction::Cancel {
                            task_id: task.id.clone(),
                        },
                    }],
                    now,
                );
                task.conflict_ids.push(conflict.id.clone());
                task.status = TaskStatus::NeedsDecision;
                task.updated_at = now;
                conflicts_created.push(conflict);
                updated_tasks.push(task);
                continue;
            }

            // Deterministic overlap against active pool tasks from other chats or already queued.
            let mut overlapping_active: Vec<&ProjectTask> = active_pool
                .iter()
                .copied()
                .filter(|other| other.id != task.id && tasks_overlap(&task, other))
                .collect();
            // Also check earlier tasks in this same batch that are being queued now.
            let overlapping_batch: Vec<ProjectTask> = newly_queued
                .iter()
                .filter(|other: &&ProjectTask| other.id != task.id && tasks_overlap(&task, other))
                .cloned()
                .collect();

            let touches_protected = task.expected_paths.iter().any(|p| {
                rules
                    .protected_paths
                    .iter()
                    .any(|prot| paths_intersect(p, prot))
            });

            // Apply LLM conflict directives targeting this task if present.
            if let Some(llm) = &llm_decision
                && let Some(dir) = llm
                    .conflicts
                    .iter()
                    .find(|c| c.involved_tasks.contains(&task.id))
            {
                let involved: Vec<ProjectTask> = snap
                    .tasks
                    .iter()
                    .filter(|t| dir.involved_tasks.contains(&t.id))
                    .cloned()
                    .collect();
                let kind = parse_conflict_kind(&dir.kind);
                let conflict = make_default_two_way_conflict(
                    project_id,
                    kind,
                    if involved.is_empty() {
                        vec![task.clone()]
                    } else {
                        involved
                    },
                    dir.summary.clone(),
                    now,
                );
                task.conflict_ids.push(conflict.id.clone());
                task.status = TaskStatus::NeedsDecision;
                task.updated_at = now;
                conflicts_created.push(conflict);
                updated_tasks.push(task);
                continue;
            }

            // Apply LLM sequence directive if present.
            if let Some(llm) = &llm_decision
                && let Some(seq) = llm.sequence.iter().find(|s| s.task_id == task.id)
            {
                for dep in &seq.blocked_by {
                    if dep != &task.id && !task.manager_deps.contains(dep) {
                        task.manager_deps.push(dep.clone());
                    }
                }
                if !seq.reason.is_empty() {
                    task.manager_note = Some(seq.reason.clone());
                }
            }

            // Deterministic fallback: auto-sequence or flag protected collisions.
            if (!overlapping_active.is_empty() || !overlapping_batch.is_empty())
                && settings.task_manager.sensitivity == TriageSensitivity::Strict
                && touches_protected
            {
                let mut involved = vec![task.clone()];
                if let Some(other) = overlapping_active.pop() {
                    involved.push(other.clone());
                } else if let Some(other) = overlapping_batch.first() {
                    involved.push(other.clone());
                }
                let conflict = make_default_two_way_conflict(
                    project_id,
                    ConflictKind::FileOverlap,
                    involved,
                    format!(
                        "Task '{}' overlaps protected paths with an active task.",
                        task.title
                    ),
                    now,
                );
                task.conflict_ids.push(conflict.id.clone());
                task.status = TaskStatus::NeedsDecision;
                task.updated_at = now;
                conflicts_created.push(conflict);
                updated_tasks.push(task);
                continue;
            }

            for other in overlapping_active {
                if !task.declared_deps.contains(&other.id) && !task.manager_deps.contains(&other.id) {
                    task.manager_deps.push(other.id.clone());
                    task.manager_note = Some(format!(
                        "Sequenced after '{}' due to overlapping paths.",
                        other.title
                    ));
                }
            }
            for other in overlapping_batch {
                if !task.declared_deps.contains(&other.id) && !task.manager_deps.contains(&other.id) {
                    task.manager_deps.push(other.id.clone());
                    task.manager_note = Some(format!(
                        "Sequenced after '{}' due to overlapping paths.",
                        other.title
                    ));
                }
            }

            task.status = TaskStatus::Queued;
            task.updated_at = now;
            newly_queued.push(task.clone());
            updated_tasks.push(task);
        }

        self.inner.tasks.mutate_doc(project_id, |doc| {
            for conflict in &conflicts_created {
                doc.upsert_conflict(conflict)?;
            }
            if !updated_tasks.is_empty() {
                doc.upsert_tasks(&updated_tasks)?;
            }
            Ok(())
        })?;

        for conflict in &conflicts_created {
            self.notify_conflict_chats(conflict, &updated_tasks).await;
            let _ = desktop_notify::post_for(
                &self.inner.data_dir,
                &self.inner.viewport_focus,
                "task-manager",
                "Task conflict requires decision",
                &conflict.summary,
                None,
            );
        }

        if !newly_queued.is_empty() {
            let queued_ids = newly_queued.into_iter().map(|t| t.id).collect();
            self.inner
                .tasks
                .emit_event(ProjectTaskEvent::TasksQueued {
                    project_id: project_id.to_owned(),
                    task_ids: queued_ids,
                });
        }

        Ok(())
    }

    async fn handle_scope_expansion(
        &self,
        project_id: &str,
        task_id: &str,
        new_paths: &[String],
    ) -> Result<(), EngineError> {
        let settings = self.inner.tasks.effective_settings(project_id);
        if !settings.task_manager.mid_flight_overlap_check {
            return Ok(());
        }
        let snap = self.inner.tasks.snapshot(project_id)?;
        let Some(expanding) = snap.tasks.iter().find(|t| t.id == task_id).cloned() else {
            return Ok(());
        };
        if !expanding.status.is_running() {
            return Ok(());
        }

        let colliding: Vec<ProjectTask> = snap
            .tasks
            .iter()
            .filter(|other| {
                other.id != expanding.id
                    && other.status.is_running()
                    && new_paths.iter().any(|np| {
                        other
                            .touched_paths
                            .iter()
                            .chain(other.expected_paths.iter())
                            .any(|op| paths_intersect(np, op))
                    })
            })
            .cloned()
            .collect();

        if colliding.is_empty() {
            return Ok(());
        }

        let now = now_ms();
        let mut involved = vec![expanding.clone()];
        involved.extend(colliding.clone());
        let summary = format!(
            "Mid-flight file overlap: '{}' expanded into {:?}, colliding with '{}'.",
            expanding.title,
            new_paths,
            colliding
                .iter()
                .map(|c| c.title.as_str())
                .collect::<Vec<_>>()
                .join(", ")
        );
        let conflict = make_default_two_way_conflict(
            project_id,
            ConflictKind::FileOverlap,
            involved,
            summary.clone(),
            now,
        );
        let conflict_id = conflict.id.clone();

        self.inner.tasks.mutate_doc(project_id, |doc| {
            doc.upsert_conflict(&conflict)?;
            if let Some(mut task) = doc.get_task(&expanding.id) {
                if !task.conflict_ids.contains(&conflict_id) {
                    task.conflict_ids.push(conflict_id.clone());
                }
                task.status = TaskStatus::NeedsDecision;
                task.updated_at = now;
                doc.upsert_task(&task)?;
            }
            Ok(())
        })?;

        self.notify_conflict_chats(&conflict, &[expanding]).await;
        let _ = desktop_notify::post_for(
            &self.inner.data_dir,
            &self.inner.viewport_focus,
            "task-manager",
            "Mid-flight task overlap detected",
            &summary,
            None,
        );
        Ok(())
    }

    fn cleanup_settled_edges(&self, project_id: &str, settled_task_id: &str) -> Result<(), EngineError> {
        let snap = self.inner.tasks.snapshot(project_id)?;
        let Some(settled) = snap.tasks.iter().find(|t| t.id == settled_task_id) else {
            return Ok(());
        };
        if settled.status != TaskStatus::Cancelled {
            return Ok(());
        }
        // Only strip pure scheduling holds when a prerequisite is cancelled.
        // Retain TargetRevision and DeliveredOutcome edges (including manager-added ones)
        // so dependents stay blocked until explicitly resolved.
        let now = now_ms();
        let mut changed = Vec::new();
        for mut task in snap.tasks {
            let edges = crate::project_tasks::effective_dependency_edges(&task);
            let is_pure_hold = edges.iter().any(|e| {
                e.prerequisite_task_id == settled_task_id && e.kind == DependencyKind::SchedulingHold
            });
            if is_pure_hold && task.manager_deps.iter().any(|d| d == settled_task_id) {
                task.manager_deps.retain(|d| d != settled_task_id);
                task.dependency_edges
                    .retain(|e| !(e.prerequisite_task_id == settled_task_id && e.kind == DependencyKind::SchedulingHold));
                task.version = task.version.saturating_add(1);
                task.updated_at = now;
                changed.push(task);
            }
        }
        if !changed.is_empty() {
            self.inner.tasks.mutate_doc(project_id, |doc| {
                doc.upsert_tasks(&changed)?;
                Ok(())
            })?;
        }
        Ok(())
    }

    async fn notify_conflict_chats(&self, conflict: &TaskConflict, tasks: &[ProjectTask]) {
        let mut notified = HashSet::new();
        for tid in &conflict.involved_tasks {
            if let Some(task) = tasks.iter().find(|t| &t.id == tid) {
                if task.origin_chat_id == "standalone" || task.origin_chat_id == "manual" {
                    continue;
                }
                if notified.insert(task.origin_chat_id.clone()) {
                    let wake_id = format!("conflict-{}-{}", conflict.id, now_ms());
                    let msg = format!(
                        "[Project Task Manager — Decision Needed]\nConflict `{}`: {}\nPlease choose a resolution in the Tasks panel.",
                        conflict.id, conflict.summary
                    );
                    let _ = self
                        .inner
                        .doc_host
                        .deliver_wake(&task.origin_chat_id, &wake_id, &msg)
                        .await;
                }
            }
        }
    }

    fn resolve_project_root(&self, project_id: &str) -> Option<PathBuf> {
        let local_device = self.inner.tasks.device_id();
        self.inner
            .workspace
            .read_spaces()
            .ok()?
            .into_iter()
            .find(|s| {
                s.device_id == local_device
                    && (s.repository_id.as_deref() == Some(project_id) || s.id == project_id)
            })
            .map(|s| PathBuf::from(s.path))
    }
}

/// Deterministic cycle detection across `declared_deps ∪ manager_deps`.
pub fn find_cycle_task_ids(tasks: &[ProjectTask]) -> HashSet<TaskId> {
    let by_id: HashMap<&str, &ProjectTask> =
        tasks.iter().map(|t| (t.id.as_str(), t)).collect();
    let mut state: HashMap<&str, u8> = HashMap::new(); // 0=unvisited, 1=visiting, 2=done
    let mut in_cycle = HashSet::new();

    fn dfs<'a>(
        id: &'a str,
        by_id: &HashMap<&'a str, &'a ProjectTask>,
        state: &mut HashMap<&'a str, u8>,
        stack: &mut Vec<&'a str>,
        in_cycle: &mut HashSet<TaskId>,
    ) {
        match state.get(id).copied().unwrap_or(0) {
            2 => return,
            1 => {
                if let Some(pos) = stack.iter().position(|&x| x == id) {
                    for &member in &stack[pos..] {
                        in_cycle.insert(member.to_owned());
                    }
                }
                return;
            }
            _ => {}
        }
        state.insert(id, 1);
        stack.push(id);
        if let Some(task) = by_id.get(id) {
            for edge in crate::project_tasks::effective_dependency_edges(task) {
                if let Some((&dep_key, _)) = by_id.get_key_value(edge.prerequisite_task_id.as_str()) {
                    dfs(dep_key, by_id, state, stack, in_cycle);
                }
            }
        }
        stack.pop();
        state.insert(id, 2);
    }

    let mut stack = Vec::new();
    for task in tasks {
        dfs(task.id.as_str(), &by_id, &mut state, &mut stack, &mut in_cycle);
    }
    in_cycle
}

pub fn tasks_overlap(a: &ProjectTask, b: &ProjectTask) -> bool {
    let a_paths: Vec<&String> = a
        .expected_paths
        .iter()
        .chain(a.touched_paths.iter())
        .collect();
    let b_paths: Vec<&String> = b
        .expected_paths
        .iter()
        .chain(b.touched_paths.iter())
        .collect();
    a_paths
        .iter()
        .any(|ap| b_paths.iter().any(|bp| paths_intersect(ap, bp)))
}

pub fn paths_intersect(a: &str, b: &str) -> bool {
    let a_norm = a.trim().trim_end_matches('*').trim_end_matches('/');
    let b_norm = b.trim().trim_end_matches('*').trim_end_matches('/');
    if a_norm.is_empty() || b_norm.is_empty() {
        return false;
    }
    a == b || a_norm.starts_with(b_norm) || b_norm.starts_with(a_norm)
}

fn parse_conflict_kind(raw: &str) -> ConflictKind {
    match raw.trim().to_ascii_lowercase().as_str() {
        "architecturalcollision" | "architectural_collision" => ConflictKind::ArchitecturalCollision,
        "duplicatework" | "duplicate_work" => ConflictKind::DuplicateWork,
        "fileoverlap" | "file_overlap" => ConflictKind::FileOverlap,
        _ => ConflictKind::SemanticConflict,
    }
}

fn make_default_two_way_conflict(
    project_id: &str,
    kind: ConflictKind,
    involved: Vec<ProjectTask>,
    summary: String,
    now: i64,
) -> TaskConflict {
    let mut options = Vec::new();
    if involved.len() >= 2 {
        let a = &involved[0];
        let b = &involved[1];
        options.push(ConflictOption {
            id: "sequence_a_then_b".into(),
            label: format!("Sequence '{}' after '{}'", a.title, b.title),
            description: "Wait for the earlier task to complete before running.".into(),
            action: ConflictAction::Sequence {
                first_task_id: b.id.clone(),
                then_task_id: a.id.clone(),
            },
        });
        options.push(ConflictOption {
            id: "adapt_a".into(),
            label: format!("Keep '{}' & adapt '{}'", b.title, a.title),
            description: "Queue with an adaptation note for the implementer.".into(),
            action: ConflictAction::Adapt {
                task_id: a.id.clone(),
                note: format!("Coordinate with parallel task '{}' ({})", b.title, b.id),
            },
        });
        options.push(ConflictOption {
            id: "cancel_a".into(),
            label: format!("Cancel '{}'", a.title),
            description: "Cancel the newly proposed task.".into(),
            action: ConflictAction::Cancel {
                task_id: a.id.clone(),
            },
        });
    }
    options.push(ConflictOption {
        id: "proceed_both".into(),
        label: "Run both anyway".into(),
        description: "Clear conflict and queue immediately.".into(),
        action: ConflictAction::ProceedBoth,
    });
    make_conflict(project_id, kind, involved, summary, options, now)
}

fn make_conflict(
    project_id: &str,
    kind: ConflictKind,
    involved: Vec<ProjectTask>,
    summary: String,
    options: Vec<ConflictOption>,
    now: i64,
) -> TaskConflict {
    let involved_tasks = involved.iter().map(|t| t.id.clone()).collect();
    let mut involved_users: Vec<String> = involved
        .iter()
        .map(|t| t.created_by_user_id.clone())
        .filter(|u| !u.is_empty())
        .collect();
    involved_users.sort();
    involved_users.dedup();
    TaskConflict {
        id: format!("conf-{}", new_id()),
        project_id: project_id.to_owned(),
        kind,
        involved_tasks,
        involved_users,
        summary,
        options,
        status: ConflictStatus::Open,
        created_at: now,
    }
}

fn build_triage_prompt(
    pending: &[ProjectTask],
    active_pool: &[&ProjectTask],
    rules: &ProjectRules,
    sensitivity: TriageSensitivity,
) -> String {
    let summarize = |t: &ProjectTask| {
        serde_json::json!({
            "id": t.id,
            "originChatId": t.origin_chat_id,
            "createdByUserId": t.created_by_user_id,
            "title": t.title,
            "domain": t.domain,
            "goal": t.goal,
            "expectedPaths": t.expected_paths,
            "touchedPaths": t.touched_paths,
            "declaredDeps": t.declared_deps,
            "architecturalAssumptions": t.architectural_assumptions,
            "status": t.status,
        })
    };

    let pending_json = serde_json::to_string_pretty(
        &pending.iter().map(summarize).collect::<Vec<_>>(),
    )
    .unwrap_or_default();
    let active_json = serde_json::to_string_pretty(
        &active_pool.iter().map(|t| summarize(t)).collect::<Vec<_>>(),
    )
    .unwrap_or_default();

    format!(
        "You are the Project Task Manager (Air Traffic Control) for a software project.\n\
         Sensitivity: {sensitivity:?}\n\
         Project Invariants:\n{invariants}\n\
         Protected Paths: {protected:?}\n\n\
         Active / Queued Pool Tasks:\n{active_json}\n\n\
         Pending Triage Tasks:\n{pending_json}\n\n\
         Analyze for cross-chat semantic conflicts, architectural collisions, duplicate work, or unsafe file overlaps.\n\
         Respond with ONLY valid JSON:\n\
         {{\n\
           \"approve\": [\"task_id\"],\n\
           \"sequence\": [{{ \"taskId\": \"...\", \"blockedBy\": [\"...\"], \"reason\": \"...\" }}],\n\
           \"conflicts\": [{{ \"kind\": \"semanticConflict|architecturalCollision|duplicateWork|fileOverlap\", \"involvedTasks\": [\"...\"], \"summary\": \"...\" }}]\n\
         }}",
        invariants = if rules.architecture_invariants.trim().is_empty() {
            "None specified."
        } else {
            rules.architecture_invariants.trim()
        },
        protected = rules.protected_paths,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use zeron_proto::{ExecutionPlan, HarnessId, ModelSlot, TaskDomain, VerificationPolicy};

    fn task(id: &str, title: &str, expected: &[&str], deps: &[&str]) -> ProjectTask {
        ProjectTask {
            id: id.into(),
            project_id: "proj-1".into(),
            origin_chat_id: "chat-1".into(),
            origin_turn_id: "turn-1".into(),
            origin_proposal_id: "prop-1".into(),
            created_by_user_id: "user-1".into(),
            host_device_id: "dev-1".into(),
            title: title.into(),
            domain: TaskDomain::Backend,
            goal: "Goal".into(),
            acceptance_criteria: Vec::new(),
            architectural_assumptions: Vec::new(),
            expected_paths: expected.iter().map(|s| (*s).to_owned()).collect(),
            touched_paths: Vec::new(),
            declared_deps: deps.iter().map(|s| (*s).to_owned()).collect(),
            manager_deps: Vec::new(),
            conflict_ids: Vec::new(),
            priority: 1,
            execution: ExecutionPlan::Single {
                implementer: ModelSlot {
                    harness: HarnessId::Mock,
                    model: "mock".into(),
                    effort: None,
                    fast: None,
                    device_target: None,
                },
                reviewer: None,
            },
            verification: VerificationPolicy::default(),
            auto_merge: false,
            sdlc_stages: Vec::new(),
            sdlc_overrides: None,
            sdlc_tracks: Vec::new(),
            workflow_id: None,
            current_stage_id: None,
            current_stage_name: None,
            revision_request: None,
            status: TaskStatus::PendingTriage,
            version: 0,
            attempt_generation: 0,
            attempts: Vec::new(),
            selected_attempt_id: None,
            selected_candidate_revision: None,
            target_ref: None,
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
            created_at: 1,
            updated_at: 1,
        }
    }

    #[test]
    fn detects_dependency_cycles_and_overlapping_paths() {
        let a = task("a", "A", &["crates/proto/src/auth.rs"], &["b"]);
        let b = task("b", "B", &["crates/proto/src/*"], &["a"]);
        let c = task("c", "C", &["apps/zgx/ui/*"], &[]);

        let cycles = find_cycle_task_ids(&[a.clone(), b.clone(), c.clone()]);
        assert!(cycles.contains("a"));
        assert!(cycles.contains("b"));
        assert!(!cycles.contains("c"));

        assert!(tasks_overlap(&a, &b));
        assert!(!tasks_overlap(&a, &c));
    }

    #[tokio::test]
    async fn cancelling_hold_clears_edge_but_cancelling_target_revision_retains_it() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(zeron_sync::DocsStore::open(dir.path()).unwrap());
        let doc_host = DocHost::new(
            store.clone(),
            crate::doc_host::DocHostConfig {
                device_id: "dev-1".into(),
                default_harness: Some(HarnessId::Mock),
                edge: None,
            },
        );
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
        let tasks = ProjectTasksHost::open(dir.path(), store, doc_host.clone(), "dev-1", "user-1");
        let manager = TaskManager::new(
            tasks.clone(),
            doc_host,
            workspace,
            Arc::new(HarnessRegistry::default()),
            dir.path().to_path_buf(),
            ViewportFocus::default(),
            WorkspaceScope::Local,
        );

        let mut prereq = task("p", "Prereq", &[], &[]);
        prereq.status = TaskStatus::Cancelled;

        let mut hold_child = task("h", "Hold child", &[], &[]);
        hold_child.manager_deps = vec!["p".into()];

        let mut rev_child = task("r", "Revision child", &[], &[]);
        rev_child.manager_deps = vec!["p".into()];
        rev_child.dependency_edges = vec![zeron_proto::DependencyEdge {
            prerequisite_task_id: "p".into(),
            kind: DependencyKind::TargetRevision,
            source: zeron_proto::DependencySource::Manager,
            required_target_ref: Some("main".into()),
            required_revision: None,
            waiver: None,
            resolution: None,
        }];

        tasks
            .mutate_doc("proj-1", |doc| {
                doc.upsert_tasks(&[prereq, hold_child, rev_child])?;
                Ok(())
            })
            .unwrap();

        manager.cleanup_settled_edges("proj-1", "p").unwrap();
        let snap = tasks.snapshot("proj-1").unwrap();
        let h = snap.tasks.iter().find(|t| t.id == "h").unwrap();
        let r = snap.tasks.iter().find(|t| t.id == "r").unwrap();
        assert!(h.manager_deps.is_empty(), "pure scheduling hold should be stripped");
        assert_eq!(r.manager_deps, vec!["p".to_owned()], "target revision manager dep must be retained");
    }
}
