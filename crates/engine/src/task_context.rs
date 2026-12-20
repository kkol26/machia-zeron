//! Explicit local project decisions. Only user-promoted text may cross chats.
use crate::{EngineError, new_id, now_ms};
use serde::{Deserialize, Serialize};
use std::path::Path;
use zeron_proto::ProjectTask;

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Decision {
    id: String,
    project_id: String,
    source_chat: String,
    source_turn: String,
    source_task: String,
    paths: Vec<String>,
    text: String,
    created_at: i64,
    superseded_by: Option<String>,
    #[serde(default)]
    preferences: std::collections::BTreeMap<String, Preference>,
    #[serde(skip_deserializing, default)]
    placement: Preference,
}

#[derive(Clone, Copy, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Preference {
    #[default]
    Include,
    Pin,
    Exclude,
}

impl Decision {
    fn applies(&self, task: &ProjectTask) -> bool {
        self.project_id == task.project_id
            && (self.paths.is_empty()
                || self.source_task == task.id
                || self.paths.iter().any(|p| task.expected_paths.contains(p)))
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Request {
    pub project_id: String,
    pub task_id: String,
    pub expected_version: u64,
    pub text: Option<String>,
    pub replaces: Option<String>,
    pub decision_id: Option<String>,
    pub placement: Option<Preference>,
}

pub fn decisions(
    path: &Path,
    task: &ProjectTask,
    update: Option<Request>,
) -> Result<Vec<Decision>, EngineError> {
    let mut entries: Vec<Decision> = match std::fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes)
            .map_err(|e| EngineError::Other(format!("Cannot read local decisions: {e}")))?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => vec![],
        Err(e) => return Err(e.into()),
    };
    if let Some(req) = update.filter(|r| r.text.is_some() || r.placement.is_some()) {
        if req.expected_version != task.version {
            return Err(EngineError::Other(
                "Refresh this task before changing decisions.".into(),
            ));
        }
        if let Some(placement) = req.placement {
            let entry = entries
                .iter_mut()
                .find(|e| {
                    e.applies(task)
                        && e.superseded_by.is_none()
                        && Some(&e.id) == req.decision_id.as_ref()
                })
                .ok_or_else(|| EngineError::Other("Decision changed. Refresh first.".into()))?;
            entry.preferences.insert(task.id.clone(), placement);
        } else if let Some(text) = req.text {
            if text.trim().is_empty() || text.len() > 2048 {
                return Err(EngineError::Other(
                    "Refresh this task and enter a decision of up to 2048 bytes.".into(),
                ));
            }
            let id = new_id();
            let mut paths = task.expected_paths.clone();
            if let Some(previous) = req.replaces {
                let old = entries
                    .iter_mut()
                    .find(|e| e.applies(task) && e.id == previous && e.superseded_by.is_none())
                    .ok_or_else(|| {
                        EngineError::Other("Decision changed. Refresh before replacing it.".into())
                    })?;
                paths.clone_from(&old.paths);
                old.superseded_by = Some(id.clone());
            }
            entries.push(Decision {
                id,
                project_id: task.project_id.clone(),
                source_chat: task.origin_chat_id.clone(),
                source_turn: task.origin_turn_id.clone(),
                source_task: task.id.clone(),
                paths,
                text: text.trim().to_string(),
                created_at: now_ms(),
                superseded_by: None,
                preferences: Default::default(),
                placement: Preference::Include,
            });
        }
        let mut file = tempfile::NamedTempFile::new_in(path.parent().unwrap())?;
        serde_json::to_writer_pretty(&mut file, &entries)
            .map_err(|e| EngineError::Other(e.to_string()))?;
        file.as_file().sync_all()?;
        file.persist(path).map_err(|e| EngineError::Io(e.error))?;
    }
    entries.retain(|d| d.applies(task));
    for entry in &mut entries {
        entry.placement = entry.preferences.remove(&task.id).unwrap_or_default();
        entry.preferences.clear();
    }
    entries.sort_by_key(|e| e.placement != Preference::Pin);
    Ok(entries)
}

pub fn assignment(entries: Vec<Decision>) -> Result<Vec<String>, EngineError> {
    let current: Vec<_> = entries
        .into_iter()
        .filter(|e| e.superseded_by.is_none() && e.placement != Preference::Exclude)
        .map(|e| {
            format!(
                "{} (decision {}, source {} / {})",
                e.text, e.id, e.source_chat, e.source_turn
            )
        })
        .collect();
    let size: usize = current.iter().map(String::len).sum();
    if size > 8192 {
        return Err(EngineError::Other(format!(
            "Project decisions exceed the assignment budget by {} bytes. Shorten or exclude decisions in Project context.",
            size - 8192
        )));
    }
    Ok(current)
}
