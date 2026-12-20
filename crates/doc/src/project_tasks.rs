//! Project-scoped task pool Loro CRDT document (`project-tasks1`).
//!
//! Container layout:
//! - `meta`: LoroMap { schemaVersion: 1, projectId: string, rulesJson?: string, leaseJson?: string }
//! - `tasks`: LoroMap keyed by `task_id` -> serialized `ProjectTask` JSON
//! - `conflicts`: LoroMap keyed by `conflict_id` -> serialized `TaskConflict` JSON
//!
//! Storing each task and conflict under its own ID key in a root LoroMap ensures
//! concurrent mutations to distinct tasks/conflicts across teammates merge
//! conflict-free without requiring Loro-WASM in the edge `ProjectRoom` DO.

use loro::{ExportMode, LoroDoc, LoroMap, LoroValue};
use zeron_proto::{
    ConflictId, ProjectId, ProjectRules, ProjectTask, ProjectTasksSnapshot, TaskConflict, TaskId,
    TaskManagerLease,
};

use crate::schema::DocError;

pub const PROJECT_TASKS_SCHEMA_VERSION: i64 = 1;

/// Returns the local `DocsStore` / sync room doc ID for a project's task pool.
pub fn project_tasks_doc_id(project_id: &str) -> String {
    format!("project-tasks1/{project_id}")
}

/// Typed handle over a `project-tasks1` Loro CRDT document.
pub struct ProjectTasksDoc {
    doc: LoroDoc,
}

impl ProjectTasksDoc {
    /// Create a fresh `project-tasks1` document for `project_id`.
    pub fn init(project_id: impl Into<String>) -> Result<Self, DocError> {
        let doc = LoroDoc::new();
        let meta = doc.get_map("meta");
        meta.insert("schemaVersion", PROJECT_TASKS_SCHEMA_VERSION)?;
        meta.insert("projectId", project_id.into().as_str())?;
        // Touch root maps so they exist cleanly across merges.
        let _ = doc.get_map("tasks");
        let _ = doc.get_map("conflicts");
        doc.commit();
        Ok(Self { doc })
    }

    /// Reconstruct from an exported Loro snapshot.
    pub fn from_snapshot(bytes: &[u8]) -> Result<Self, DocError> {
        let doc = LoroDoc::new();
        if !bytes.is_empty() {
            doc.import(bytes)
                .map_err(|e| DocError::Schema(e.to_string()))?;
        }
        Ok(Self { doc })
    }

    pub fn doc(&self) -> &LoroDoc {
        &self.doc
    }

    pub fn export_snapshot(&self) -> Result<Vec<u8>, DocError> {
        self.doc
            .export(ExportMode::Snapshot)
            .map_err(|e| DocError::Schema(e.to_string()))
    }

    pub fn export_updates_from(&self, vv: &loro::VersionVector) -> Result<Vec<u8>, DocError> {
        self.doc
            .export(ExportMode::updates(vv))
            .map_err(|e| DocError::Schema(e.to_string()))
    }

    pub fn import_bytes(&self, bytes: &[u8]) -> Result<(), DocError> {
        if bytes.is_empty() {
            return Ok(());
        }
        self.doc
            .import(bytes)
            .map_err(|e| DocError::Schema(e.to_string()))?;
        Ok(())
    }

    fn meta(&self) -> LoroMap {
        self.doc.get_map("meta")
    }

    fn tasks_map(&self) -> LoroMap {
        self.doc.get_map("tasks")
    }

    fn conflicts_map(&self) -> LoroMap {
        self.doc.get_map("conflicts")
    }

    pub fn project_id(&self) -> ProjectId {
        match self.meta().get("projectId") {
            Some(loro::ValueOrContainer::Value(LoroValue::String(s))) => s.to_string(),
            _ => String::new(),
        }
    }

    pub fn upsert_task(&self, task: &ProjectTask) -> Result<(), DocError> {
        let json = serde_json::to_string(task)?;
        self.tasks_map().insert(&task.id, json.as_str())?;
        self.doc.commit();
        Ok(())
    }

    pub fn upsert_tasks(&self, tasks: &[ProjectTask]) -> Result<(), DocError> {
        let map = self.tasks_map();
        for task in tasks {
            let json = serde_json::to_string(task)?;
            map.insert(&task.id, json.as_str())?;
        }
        self.doc.commit();
        Ok(())
    }

    pub fn remove_task(&self, task_id: &TaskId) -> Result<(), DocError> {
        self.tasks_map().delete(task_id)?;
        self.doc.commit();
        Ok(())
    }

    pub fn get_task(&self, task_id: &str) -> Option<ProjectTask> {
        let val = self.tasks_map().get(task_id)?;
        match val {
            loro::ValueOrContainer::Value(LoroValue::String(s)) => {
                serde_json::from_str::<ProjectTask>(s.as_str()).ok()
            }
            _ => None,
        }
    }

    pub fn upsert_conflict(&self, conflict: &TaskConflict) -> Result<(), DocError> {
        let json = serde_json::to_string(conflict)?;
        self.conflicts_map().insert(&conflict.id, json.as_str())?;
        self.doc.commit();
        Ok(())
    }

    pub fn remove_conflict(&self, conflict_id: &ConflictId) -> Result<(), DocError> {
        self.conflicts_map().delete(conflict_id)?;
        self.doc.commit();
        Ok(())
    }

    pub fn set_rules(&self, rules: &ProjectRules) -> Result<(), DocError> {
        let json = serde_json::to_string(rules)?;
        self.meta().insert("rulesJson", json.as_str())?;
        self.doc.commit();
        Ok(())
    }

    pub fn set_lease(&self, lease: Option<&TaskManagerLease>) -> Result<(), DocError> {
        match lease {
            Some(lease) => {
                let json = serde_json::to_string(lease)?;
                self.meta().insert("leaseJson", json.as_str())?;
            }
            None => {
                self.meta().delete("leaseJson")?;
            }
        }
        self.doc.commit();
        Ok(())
    }

    pub fn snapshot(&self) -> ProjectTasksSnapshot {
        let meta = self.meta();
        let project_id = match meta.get("projectId") {
            Some(loro::ValueOrContainer::Value(LoroValue::String(s))) => s.to_string(),
            _ => String::new(),
        };
        let rules = match meta.get("rulesJson") {
            Some(loro::ValueOrContainer::Value(LoroValue::String(s))) => {
                serde_json::from_str::<ProjectRules>(s.as_str()).unwrap_or_default()
            }
            _ => ProjectRules::default(),
        };
        let lease = match meta.get("leaseJson") {
            Some(loro::ValueOrContainer::Value(LoroValue::String(s))) => {
                serde_json::from_str::<TaskManagerLease>(s.as_str()).ok()
            }
            _ => None,
        };

        let mut tasks = Vec::new();
        self.tasks_map().for_each(|_, val| {
            if let loro::ValueOrContainer::Value(LoroValue::String(s)) = val {
                if let Ok(task) = serde_json::from_str::<ProjectTask>(s.as_str()) {
                    tasks.push(task);
                }
            }
        });
        tasks.sort_by(|a, b| {
            a.created_at
                .cmp(&b.created_at)
                .then_with(|| a.id.cmp(&b.id))
        });

        let mut conflicts = Vec::new();
        self.conflicts_map().for_each(|_, val| {
            if let loro::ValueOrContainer::Value(LoroValue::String(s)) = val {
                if let Ok(conflict) = serde_json::from_str::<TaskConflict>(s.as_str()) {
                    conflicts.push(conflict);
                }
            }
        });
        conflicts.sort_by(|a, b| {
            a.created_at
                .cmp(&b.created_at)
                .then_with(|| a.id.cmp(&b.id))
        });

        ProjectTasksSnapshot {
            project_id,
            tasks,
            conflicts,
            rules,
            lease,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use zeron_proto::{
        ConflictKind, ConflictStatus, ExecutionPlan, HarnessId, ModelSlot, TaskDomain, TaskStatus,
        VerificationPolicy,
    };

    fn sample_task(id: &str, title: &str, created_at: i64) -> ProjectTask {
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
            goal: "Implement feature".into(),
            acceptance_criteria: vec!["Tests pass".into()],
            architectural_assumptions: Vec::new(),
            expected_paths: vec!["src/lib.rs".into()],
            touched_paths: Vec::new(),
            declared_deps: Vec::new(),
            manager_deps: Vec::new(),
            conflict_ids: Vec::new(),
            priority: 1,
            execution: ExecutionPlan::Single {
                implementer: ModelSlot {
                    harness: HarnessId::Codex,
                    model: "gpt-5.3-codex".into(),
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
            status: TaskStatus::Proposed,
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
            created_at,
            updated_at: created_at,
        }
    }

    #[test]
    fn concurrent_peers_merge_tasks_and_conflicts_cleanly() {
        let doc_a = ProjectTasksDoc::init("proj-1").unwrap();
        let snap0 = doc_a.export_snapshot().unwrap();
        let doc_b = ProjectTasksDoc::from_snapshot(&snap0).unwrap();

        let vv_a = doc_a.doc().oplog_vv();
        let vv_b = doc_b.doc().oplog_vv();

        let task_a = sample_task("task-a", "API schema", 10);
        let task_b = sample_task("task-b", "Picker UI", 20);
        let conflict = TaskConflict {
            id: "conf-1".into(),
            project_id: "proj-1".into(),
            kind: ConflictKind::SemanticConflict,
            involved_tasks: vec!["task-a".into(), "task-b".into()],
            involved_users: vec!["user-a".into(), "user-b".into()],
            summary: "Auth token mismatch".into(),
            options: Vec::new(),
            status: ConflictStatus::Open,
            created_at: 30,
        };

        doc_a.upsert_task(&task_a).unwrap();
        doc_b.upsert_task(&task_b).unwrap();
        doc_b.upsert_conflict(&conflict).unwrap();

        let delta_a = doc_a.export_updates_from(&vv_a).unwrap();
        let delta_b = doc_b.export_updates_from(&vv_b).unwrap();

        doc_a.import_bytes(&delta_b).unwrap();
        doc_b.import_bytes(&delta_a).unwrap();

        let final_a = doc_a.snapshot();
        let final_b = doc_b.snapshot();
        assert_eq!(final_a, final_b);
        assert_eq!(final_a.tasks.len(), 2);
        assert_eq!(final_a.conflicts.len(), 1);
        assert_eq!(final_a.project_id, "proj-1");
    }
}
