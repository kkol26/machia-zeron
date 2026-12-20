//! Client-side project task pool RPC helpers for mobile & thin clients.

use zeron_proto::{ProjectTask, ProjectTasksSnapshot, TaskConflict};

use crate::client::{Backend, Client};
use crate::error::{ClientError, Result};

impl Client {
    pub async fn list_project_tasks(
        &self,
        device_id: &str,
        project_id: &str,
    ) -> Result<ProjectTasksSnapshot> {
        match self.inner.backend() {
            Backend::Demo(_) => Ok(ProjectTasksSnapshot {
                project_id: project_id.to_owned(),
                ..Default::default()
            }),
            Backend::Live(live) => {
                let value = live
                    .relay
                    .call(
                        device_id,
                        zeron_rpc::methods::LIST_PROJECT_TASKS,
                        serde_json::json!({ "projectId": project_id }),
                    )
                    .await?;
                serde_json::from_value(value).map_err(|e| ClientError::HostError(e.to_string()))
            }
        }
    }

    pub async fn approve_subtask_proposal(
        &self,
        device_id: &str,
        project_id: &str,
        proposal_id: Option<String>,
        task_ids: Option<Vec<String>>,
    ) -> Result<Vec<String>> {
        match self.inner.backend() {
            Backend::Demo(_) => Ok(task_ids.unwrap_or_default()),
            Backend::Live(live) => {
                let value = live
                    .relay
                    .call(
                        device_id,
                        zeron_rpc::methods::APPROVE_SUBTASK_PROPOSAL,
                        serde_json::json!({
                            "projectId": project_id,
                            "proposalId": proposal_id,
                            "taskIds": task_ids,
                        }),
                    )
                    .await?;
                #[derive(serde::Deserialize)]
                #[serde(rename_all = "camelCase")]
                struct Reply {
                    #[serde(default)]
                    approved_task_ids: Vec<String>,
                }
                let parsed: Reply = serde_json::from_value(value)
                    .map_err(|e| ClientError::HostError(e.to_string()))?;
                Ok(parsed.approved_task_ids)
            }
        }
    }

    pub async fn resolve_task_conflict(
        &self,
        device_id: &str,
        project_id: &str,
        conflict_id: &str,
        chosen_option_id: &str,
        note: Option<String>,
    ) -> Result<TaskConflict> {
        match self.inner.backend() {
            Backend::Demo(_) => Err(ClientError::HostError("not available in demo".into())),
            Backend::Live(live) => {
                let value = live
                    .relay
                    .call(
                        device_id,
                        zeron_rpc::methods::RESOLVE_TASK_CONFLICT,
                        serde_json::json!({
                            "projectId": project_id,
                            "conflictId": conflict_id,
                            "chosenOptionId": chosen_option_id,
                            "note": note,
                        }),
                    )
                    .await?;
                serde_json::from_value(value).map_err(|e| ClientError::HostError(e.to_string()))
            }
        }
    }

    pub async fn select_task_attempt(
        &self,
        device_id: &str,
        project_id: &str,
        task_id: &str,
        attempt_id: &str,
        expected_version: Option<u64>,
        candidate_revision: Option<&str>,
    ) -> Result<ProjectTask> {
        match self.inner.backend() {
            Backend::Demo(_) => Err(ClientError::HostError("not available in demo".into())),
            Backend::Live(live) => {
                let value = live
                    .relay
                    .call(
                        device_id,
                        zeron_rpc::methods::SELECT_TASK_ATTEMPT,
                        serde_json::json!({
                            "projectId": project_id,
                            "taskId": task_id,
                            "attemptId": attempt_id,
                            "expectedVersion": expected_version,
                            "candidateRevision": candidate_revision,
                        }),
                    )
                    .await?;
                serde_json::from_value(value).map_err(|e| ClientError::HostError(e.to_string()))
            }
        }
    }
}
