//! UniFFI bindings for Project Task Pool approvals, conflict resolution, and attempt selection.

use zeron_proto::{AttemptRun, ConflictStatus, ProjectTask, ProjectTasksSnapshot, TaskConflict, TaskStatus};

use super::CoreClient;
use super::on_runtime;
use super::types::CoreResult;

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TaskAttemptInfo {
    pub id: String,
    pub label: String,
    pub harness: String,
    pub model: String,
    pub status: String,
    pub diff_summary: Option<String>,
    pub ci_passed: bool,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ProjectTaskInfo {
    pub id: String,
    pub project_id: String,
    pub origin_chat_id: String,
    pub origin_proposal_id: String,
    pub title: String,
    pub domain: String,
    pub goal: String,
    pub status: String,
    pub needs_you: bool,
    pub selected_attempt_id: Option<String>,
    pub attempts: Vec<TaskAttemptInfo>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TaskConflictOptionInfo {
    pub id: String,
    pub label: String,
    pub description: String,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TaskConflictInfo {
    pub id: String,
    pub project_id: String,
    pub kind: String,
    pub summary: String,
    pub is_open: bool,
    pub options: Vec<TaskConflictOptionInfo>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ProjectTasksPoolInfo {
    pub project_id: String,
    pub tasks: Vec<ProjectTaskInfo>,
    pub conflicts: Vec<TaskConflictInfo>,
}

fn status_name(status: &TaskStatus) -> String {
    match status {
        TaskStatus::Proposed => "proposed",
        TaskStatus::PendingTriage => "pendingTriage",
        TaskStatus::NeedsDecision => "needsDecision",
        TaskStatus::Queued => "queued",
        TaskStatus::InProgress => "inProgress",
        TaskStatus::VerifyingCi => "verifyingCi",
        TaskStatus::InReview => "inReview",
        TaskStatus::NeedsHumanReview => "needsHumanReview",
        TaskStatus::Completed => "completed",
        TaskStatus::Failed { .. } => "failed",
        TaskStatus::Cancelled => "cancelled",
    }
    .to_owned()
}

fn convert_attempt(a: AttemptRun) -> TaskAttemptInfo {
    let ci_passed = a.ci_results.iter().all(|c| c.passed);
    TaskAttemptInfo {
        id: a.id,
        label: a.label,
        harness: a.implementer.harness.as_str().to_owned(),
        model: a.implementer.model,
        status: format!("{:?}", a.status),
        diff_summary: a.diff_summary,
        ci_passed,
    }
}

fn convert_task(t: ProjectTask) -> ProjectTaskInfo {
    let needs_you = t.status.needs_user();
    let status = status_name(&t.status);
    let domain = t.domain.display_label().to_owned();
    ProjectTaskInfo {
        id: t.id,
        project_id: t.project_id,
        origin_chat_id: t.origin_chat_id,
        origin_proposal_id: t.origin_proposal_id,
        title: t.title,
        domain,
        goal: t.goal,
        status,
        needs_you,
        selected_attempt_id: t.selected_attempt_id,
        attempts: t.attempts.into_iter().map(convert_attempt).collect(),
    }
}

fn convert_conflict(c: TaskConflict) -> TaskConflictInfo {
    TaskConflictInfo {
        id: c.id,
        project_id: c.project_id,
        kind: format!("{:?}", c.kind),
        summary: c.summary,
        is_open: matches!(c.status, ConflictStatus::Open),
        options: c
            .options
            .into_iter()
            .map(|o| TaskConflictOptionInfo {
                id: o.id,
                label: o.label,
                description: o.description,
            })
            .collect(),
    }
}

fn convert_pool(snap: ProjectTasksSnapshot) -> ProjectTasksPoolInfo {
    ProjectTasksPoolInfo {
        project_id: snap.project_id,
        tasks: snap.tasks.into_iter().map(convert_task).collect(),
        conflicts: snap.conflicts.into_iter().map(convert_conflict).collect(),
    }
}

#[uniffi::export]
impl CoreClient {
    pub async fn list_project_tasks(
        &self,
        device_id: String,
        project_id: String,
    ) -> CoreResult<ProjectTasksPoolInfo> {
        let client = self.client.clone();
        let snap = on_runtime(async move { client.list_project_tasks(&device_id, &project_id).await }).await?;
        Ok(convert_pool(snap))
    }

    pub async fn approve_subtask_proposal(
        &self,
        device_id: String,
        project_id: String,
        proposal_id: Option<String>,
        task_ids: Option<Vec<String>>,
    ) -> CoreResult<Vec<String>> {
        let client = self.client.clone();
        on_runtime(async move {
            client
                .approve_subtask_proposal(&device_id, &project_id, proposal_id, task_ids)
                .await
        })
        .await
    }

    pub async fn resolve_task_conflict(
        &self,
        device_id: String,
        project_id: String,
        conflict_id: String,
        chosen_option_id: String,
        note: Option<String>,
    ) -> CoreResult<TaskConflictInfo> {
        let client = self.client.clone();
        let c = on_runtime(async move {
            client
                .resolve_task_conflict(&device_id, &project_id, &conflict_id, &chosen_option_id, note)
                .await
        })
        .await?;
        Ok(convert_conflict(c))
    }

    pub async fn select_task_attempt(
        &self,
        device_id: String,
        project_id: String,
        task_id: String,
        attempt_id: String,
        expected_version: Option<u64>,
        candidate_revision: Option<String>,
    ) -> CoreResult<ProjectTaskInfo> {
        let client = self.client.clone();
        let t = on_runtime(async move {
            client
                .select_task_attempt(
                    &device_id,
                    &project_id,
                    &task_id,
                    &attempt_id,
                    expected_version,
                    candidate_revision.as_deref(),
                )
                .await
        })
        .await?;
        Ok(convert_task(t))
    }
}
