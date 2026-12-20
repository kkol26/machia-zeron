//! Host bridge for Zeron's Project Task Pool, Task Manager, and Multi-Model Execution.
//!
//! Exposes reactive shared state (`tasks.pool`, `tasks.settings`, `tasks.rules`)
//! and async RPC actions (`tasks.watch`, `tasks.list`, `tasks.create`,
//! `tasks.approve_proposal`, `tasks.update`, `tasks.cancel`,
//! `tasks.resolve_conflict`, `tasks.select_attempt`, `tasks.get_settings`,
//! `tasks.set_settings`, `tasks.get_rules`, `tasks.set_rules`) to Luau.

use std::{cell::RefCell, collections::HashMap, rc::Rc};

use serde_json::{Value as Json, json};
use zgx_script::{ScriptHost, Shared, Value};

use crate::auth::text;
use crate::engine::{self, rpc::Watch};
use crate::plugins::{json_value, value_json};

struct TasksState {
    pool_shared: RefCell<Vec<Shared>>,
    project_pools_shared: RefCell<Vec<Shared>>,
    settings_shared: RefCell<Vec<Shared>>,
    rules_shared: RefCell<Vec<Shared>>,
    active_project: RefCell<Option<String>>,
    pools: RefCell<HashMap<String, Value>>,
    settings: RefCell<Json>,
    rules: RefCell<HashMap<String, Json>>,
    watches: RefCell<HashMap<String, Option<Watch>>>,
}

thread_local! {
    static TASKS: Rc<TasksState> = Rc::new(TasksState::new());
}

impl TasksState {
    fn new() -> Self {
        Self {
            pool_shared: RefCell::default(),
            project_pools_shared: RefCell::default(),
            settings_shared: RefCell::default(),
            rules_shared: RefCell::default(),
            active_project: RefCell::default(),
            pools: RefCell::default(),
            settings: RefCell::new(json!({})),
            rules: RefCell::default(),
            watches: RefCell::default(),
        }
    }

    fn pool_value(&self) -> Value {
        let project = self.active_project.borrow().clone();
        let pools = self.pools.borrow();
        project
            .as_deref()
            .and_then(|pid| pools.get(pid))
            .cloned()
            .unwrap_or_else(|| {
                json_value(&json!({
                    "projectId": project.unwrap_or_default(),
                    "tasks": [],
                    "conflicts": [],
                    "rules": {},
                }))
            })
    }

    fn project_pools_value(&self) -> Value {
        Value::record(
            self.pools.borrow().iter().map(|(id, snapshot)| (id.as_str(), snapshot.clone())),
        )
    }

    fn publish_project_pools(&self) {
        let value = self.project_pools_value();
        for shared in self.project_pools_shared.borrow().iter() {
            shared.set(value.clone());
        }
    }

    fn publish_pool(&self) {
        let value = self.pool_value();
        for s in self.pool_shared.borrow().iter() {
            s.set(value.clone());
        }
    }

    fn publish_settings(&self) {
        let value = json_value(&self.settings.borrow());
        for s in self.settings_shared.borrow().iter() {
            s.set(value.clone());
        }
    }

    fn publish_rules(&self) {
        let project = self.active_project.borrow().clone();
        let rules = self.rules.borrow();
        let value = json_value(
            &project
                .as_deref()
                .and_then(|pid| rules.get(pid))
                .cloned()
                .unwrap_or_else(|| json!({})),
        );
        for s in self.rules_shared.borrow().iter() {
            s.set(value.clone());
        }
    }

    fn watch_project(self: &Rc<Self>, project_id: String, activate: bool) {
        if project_id.is_empty() {
            return;
        }
        if activate && self.active_project.borrow().as_deref() != Some(project_id.as_str()) {
            *self.active_project.borrow_mut() = Some(project_id.clone());
            self.publish_pool();
            self.publish_rules();
        }
        if self.watches.borrow().contains_key(&project_id) {
            return;
        }
        self.watches.borrow_mut().insert(project_id.clone(), None);
        let weak = Rc::downgrade(self);
        let pid = project_id;
        engine::get().on_connect(move |rpc| {
            let Some(me) = weak.upgrade() else { return };
            let heard = Rc::downgrade(&me);
            let pid_cb = pid.clone();
            let watch = rpc.watch("WatchProjectTasks", json!({ "projectId": pid }), move |item| {
                if let Some(tasks) = heard.upgrade() {
                    tasks.pools.borrow_mut().insert(pid_cb.clone(), json_value(&item));
                    tasks.publish_project_pools();
                    if tasks.active_project.borrow().as_deref() == Some(pid_cb.as_str()) {
                        tasks.publish_pool();
                    }
                }
            });
            me.watches.borrow_mut().insert(pid.clone(), Some(watch));
        });
    }
}

pub fn install(host: &ScriptHost) {
    let tasks = TASKS.with(Rc::clone);
    tasks
        .pool_shared
        .borrow_mut()
        .push(host.shared("tasks.pool", tasks.pool_value()));
    tasks
        .project_pools_shared
        .borrow_mut()
        .push(host.shared("tasks.project_pools", tasks.project_pools_value()));
    tasks
        .settings_shared
        .borrow_mut()
        .push(host.shared("tasks.settings", json_value(&tasks.settings.borrow())));
    tasks
        .rules_shared
        .borrow_mut()
        .push(host.shared("tasks.rules", json_value(&json!({}))));

    let t = tasks.clone();
    host.action("tasks.watch", move |arg| {
        let project_id = arg
            .field("projectId")
            .map(text)
            .unwrap_or_else(|| text(&arg));
        let activate = arg.field("activate") != Some(&Value::from(false));
        t.watch_project(project_id, activate);
    });

    let t = tasks.clone();
    host.async_action("tasks.list", move |arg| {
        let t = t.clone();
        let project_id = arg
            .field("projectId")
            .map(text)
            .unwrap_or_else(|| text(&arg));
        async move {
            let snap = engine::get()
                .call("ListProjectTasks", json!({ "projectId": project_id }))
                .await
                .map_err(|e| e.to_string())?;
            let snapshot = json_value(&snap);
            let is_watched = t.watches.borrow().get(&project_id).is_some_and(Option::is_some);
            if !is_watched {
                t.pools.borrow_mut().insert(project_id, snapshot.clone());
                t.publish_project_pools();
                t.publish_pool();
            }
            Ok(snapshot)
        }
    });

    host.async_action("tasks.create", |arg| async move {
        let params = value_json(&arg);
        let created = engine::get()
            .call("CreateProjectTask", params)
            .await
            .map_err(|e| e.to_string())?;
        Ok(json_value(&created))
    });

    let t = tasks.clone();
    host.async_action("tasks.approve_proposal", move |arg| {
        let t = t.clone();
        async move {
            let res = engine::get()
                .call("ApproveSubtaskProposal", normalize_task_action(value_json(&arg)))
                .await
                .map_err(|e| e.to_string())?;
            if let Some(settings) = res.get("settings").filter(|settings| settings.is_object()) {
                *t.settings.borrow_mut() = settings.clone();
                t.publish_settings();
            }
            Ok(json_value(&res))
        }
    });

    let t = tasks.clone();
    host.async_action("tasks.set_project_auto_queue", move |arg| {
        let t = t.clone();
        async move {
            let settings = engine::get()
                .call("SetProjectTaskAutoQueue", value_json(&arg))
                .await
                .map_err(|e| e.to_string())?;
            *t.settings.borrow_mut() = settings.clone();
            t.publish_settings();
            Ok(json_value(&settings))
        }
    });

    host.async_action("tasks.update", |arg| async move {
        let params = normalize_task_action(value_json(&arg));
        let res = engine::get()
            .call("UpdateProjectTask", params)
            .await
            .map_err(|e| e.to_string())?;
        Ok(json_value(&res))
    });

    host.async_action("tasks.cancel", |arg| async move {
        let params = value_json(&arg);
        let res = engine::get()
            .call("CancelProjectTask", params)
            .await
            .map_err(|e| e.to_string())?;
        Ok(json_value(&res))
    });

    host.async_action("tasks.complete", |arg| async move {
        let params = value_json(&arg);
        let res = engine::get()
            .call("CompleteProjectTask", params)
            .await
            .map_err(|e| e.to_string())?;
        Ok(json_value(&res))
    });

    host.async_action("tasks.stop", |arg| async move {
        let params = value_json(&arg);
        let res = engine::get()
            .call("StopProjectTask", params)
            .await
            .map_err(|e| e.to_string())?;
        Ok(json_value(&res))
    });

    host.async_action("tasks.resume", |arg| async move {
        let params = value_json(&arg);
        let res = engine::get()
            .call("ResumeProjectTask", params)
            .await
            .map_err(|e| e.to_string())?;
        Ok(json_value(&res))
    });

    host.async_action("tasks.revise_stage", |arg| async move {
        let result = engine::get()
            .call("ReviseTaskStage", value_json(&arg))
            .await
            .map_err(|e| e.to_string())?;
        Ok(json_value(&result))
    });

    host.async_action("tasks.remove_from_board", |arg| async move {
        let params = value_json(&arg);
        let res = engine::get()
            .call("RemoveTaskFromBoard", params)
            .await
            .map_err(|e| e.to_string())?;
        Ok(json_value(&res))
    });

    host.async_action("tasks.restore_to_board", |arg| async move {
        let params = value_json(&arg);
        let res = engine::get()
            .call("RestoreTaskToBoard", params)
            .await
            .map_err(|e| e.to_string())?;
        Ok(json_value(&res))
    });

    host.async_action("tasks.resolve_dependency", |arg| async move {
        let params = value_json(&arg);
        let res = engine::get()
            .call("ResolveTaskDependency", params)
            .await
            .map_err(|e| e.to_string())?;
        Ok(json_value(&res))
    });

    host.async_action("tasks.resolve_conflict", |arg| async move {
        let params = value_json(&arg);
        let res = engine::get()
            .call("ResolveTaskConflict", params)
            .await
            .map_err(|e| e.to_string())?;
        Ok(json_value(&res))
    });

    host.async_action("tasks.preview", |arg| async move {
        let response = engine::get().call("TaskPreview", value_json(&arg))
            .await.map_err(|e| e.to_string())?;
        Ok(json_value(&response))
    });

    host.async_action("tasks.decisions", |arg| async move {
        let response = engine::get().call("TaskDecisions", value_json(&arg))
            .await.map_err(|e| e.to_string())?;
        Ok(json_value(&response))
    });

    host.async_action("tasks.deliver", |arg| async move {
        let response = engine::get().call("DeliverTaskAttempt", normalize_task_action(value_json(&arg)))
            .await.map_err(|e| e.to_string())?;
        Ok(json_value(&response))
    });

    host.async_action("tasks.select_attempt", |arg| async move {
        let params = value_json(&arg);
        let res = engine::get()
            .call("SelectTaskAttempt", params)
            .await
            .map_err(|e| e.to_string())?;
        Ok(json_value(&res))
    });

    host.async_action("tasks.project_token_usage", |arg| async move {
        let usage = engine::get()
            .call("GetProjectTokenUsage", value_json(&arg))
            .await
            .map_err(|error| error.to_string())?;
        Ok(json_value(&usage))
    });

    let t = tasks.clone();
    host.async_action("tasks.get_settings", move |_| {
        let t = t.clone();
        async move {
            let res = engine::get()
                .call("GetTaskSettings", json!({}))
                .await
                .map_err(|e| e.to_string())?;
            *t.settings.borrow_mut() = res.clone();
            t.publish_settings();
            Ok(json_value(&res))
        }
    });

    let t = tasks.clone();
    host.async_action("tasks.set_completion_rule", move |arg| {
        let t = t.clone();
        let params = value_json(&arg);
        async move {
            let res = engine::get()
                .call("SetTaskCompletionRule", params)
                .await
                .map_err(|e| e.to_string())?;
            *t.settings.borrow_mut() = res.clone();
            t.publish_settings();
            Ok(json_value(&res))
        }
    });

    let t = tasks.clone();
    host.async_action("tasks.set_settings", move |arg| {
        let t = t.clone();
        let params = normalize_task_settings(value_json(&arg));
        async move {
            let res = engine::get()
                .call("SetTaskSettings", params)
                .await
                .map_err(|e| e.to_string())?;
            *t.settings.borrow_mut() = res.clone();
            t.publish_settings();
            Ok(json_value(&res))
        }
    });

    let t = tasks.clone();
    host.async_action("tasks.set_execution_default", move |arg| {
        let t = t.clone();
        let params = value_json(&arg);
        async move {
            let res = engine::get().call("SetTaskExecutionDefault", params)
                .await.map_err(|e| e.to_string())?;
            *t.settings.borrow_mut() = res.clone();
            t.publish_settings();
            Ok(json_value(&res))
        }
    });

    let t = tasks.clone();
    host.async_action("tasks.get_rules", move |arg| {
        let t = t.clone();
        let project_id = arg
            .field("projectId")
            .map(text)
            .unwrap_or_else(|| text(&arg));
        async move {
            let res = engine::get()
                .call("GetProjectRules", json!({ "projectId": project_id }))
                .await
                .map_err(|e| e.to_string())?;
            t.rules.borrow_mut().insert(project_id, res.clone());
            t.publish_rules();
            Ok(json_value(&res))
        }
    });

    let t = tasks;
    host.async_action("tasks.set_rules", move |arg| {
        let t = t.clone();
        let mut params = value_json(&arg);
        if let Some(rules) = params.get_mut("rules").and_then(Json::as_object_mut) {
            for field in ["ciCommands", "protectedPaths"] {
                if let Some(value) = rules.get_mut(field) {
                    ensure_array(value);
                }
            }
            if let Some(value) = rules.get_mut("domainCiCommands") {
                ensure_object(value);
                if let Some(commands) = value.as_object_mut() {
                    commands.values_mut().for_each(ensure_array);
                }
            }
        }
        async move {
            let project_id = params["projectId"].as_str().unwrap_or_default().to_owned();
            let res = engine::get()
                .call("SetProjectRules", params)
                .await
                .map_err(|e| e.to_string())?;
            if !project_id.is_empty() {
                t.rules.borrow_mut().insert(project_id, res.clone());
                t.publish_rules();
            }
            Ok(json_value(&res))
        }
    });
}

fn ensure_object(val: &mut Json) {
    if val.as_array().is_some_and(Vec::is_empty) {
        *val = Json::Object(serde_json::Map::new());
    }
}

fn ensure_array(val: &mut Json) {
    if val.as_object().is_some_and(serde_json::Map::is_empty) {
        *val = Json::Array(Vec::new());
    }
}

// Luau empty tables have no array/map distinction. In particular, absent
// preparePaths means verify, while an empty array prepares the entire delta.
fn normalize_task_action(mut params: Json) -> Json {
    for path in [
        "/taskIds",
        "/commands",
        "/preparePaths",
        "/patch/expectedPaths",
        "/patch/declaredDeps",
        "/patch/acceptanceCriteria",
        "/patch/architecturalAssumptions",
        "/patch/verification/commands",
    ] {
        if let Some(value) = params.pointer_mut(path) {
            ensure_array(value);
        }
    }
    if let Some(versions) = params.get_mut("expectedVersions") {
        ensure_object(versions);
    }
    params
}

fn normalize_role_settings(role: &mut Json) {
    ensure_object(role);
    let Some(map) = role.as_object_mut() else {
        return;
    };
    for key in ["orchestrator", "taskManager", "slantGuidance", "completionRules"] {
        if let Some(val) = map.get_mut(key) {
            ensure_object(val);
        }
    }
    if let Some(imp) = map.get_mut("implementer") {
        ensure_object(imp);
        if let Some(imp_map) = imp.as_object_mut() {
            for key in ["domainSlots", "domainInstructions"] {
                if let Some(val) = imp_map.get_mut(key) {
                    ensure_object(val);
                }
            }
            if let Some(val) = imp_map.get_mut("expectedOutputs") {
                ensure_array(val);
            }
        }
    }
    if let Some(rev) = map.get_mut("reviewer") {
        ensure_object(rev);
        if let Some(rev_map) = rev.as_object_mut() {
            if let Some(val) = rev_map.get_mut("defaultCouncil") {
                ensure_array(val);
            }
            if let Some(val) = rev_map.get_mut("domainInstructions") {
                ensure_object(val);
            }
        }
    }
    if let Some(pipeline) = map.get_mut("sdlcPipeline") {
        ensure_array(pipeline);
        if let Some(stages) = pipeline.as_array_mut() {
            for stage in stages {
                ensure_object(stage);
                let Some(stage_map) = stage.as_object_mut() else {
                    continue;
                };
                for key in ["models", "commands", "onlySlants"] {
                    if let Some(val) = stage_map.get_mut(key) {
                        ensure_array(val);
                    }
                }
                if let Some(overrides) = stage_map.get_mut("slantOverrides") {
                    ensure_object(overrides);
                    if let Some(ov_map) = overrides.as_object_mut() {
                        for ov in ov_map.values_mut() {
                            ensure_object(ov);
                            if let Some(ov_obj) = ov.as_object_mut() {
                                for key in ["models", "commands"] {
                                    if let Some(val) = ov_obj.get_mut(key) {
                                        ensure_array(val);
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Normalizes empty Luau tables (`{}`) that serialize ambiguously between
/// JSON arrays and objects so `TaskSettings` always deserializes cleanly.
fn normalize_task_settings(mut body: Json) -> Json {
    ensure_object(&mut body);
    if let Some(map) = body.as_object_mut() {
        // Workspace, delivery and access use their own scoped write.
        map.remove("execution");
        if let Some(global) = map.get_mut("global") {
            normalize_role_settings(global);
        }
        if let Some(per_project) = map.get_mut("perProject") {
            ensure_object(per_project);
            if let Some(projects) = per_project.as_object_mut() {
                for role in projects.values_mut() {
                    normalize_role_settings(role);
                }
            }
        }
        if let Some(auto_queue) = map.get_mut("autoQueueProjects") {
            ensure_array(auto_queue);
        }
    }
    body
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use zgx_script::testing::TestApp;

    #[test]
    fn task_action_preserves_absent_fields_and_empty_lists() {
        let update = normalize_task_action(json!({
            "patch": {"expectedPaths": {}, "declaredDeps": ["build"], "verification": {"commands": {}}}
        }));
        assert_eq!(update["patch"]["expectedPaths"], json!([]));
        assert_eq!(update["patch"]["declaredDeps"], json!(["build"]));
        assert_eq!(update["patch"]["verification"]["commands"], json!([]));
        assert!(update.get("preparePaths").is_none());
        let prepare = normalize_task_action(json!({"preparePaths": {}, "commands": {}}));
        assert_eq!(prepare, json!({"preparePaths": [], "commands": []}));
    }

    #[test]
    fn inline_proposal_invokes_the_host_watch_and_renders_its_snapshot() {
        let watched = Rc::new(RefCell::new(Vec::new()));
        let calls = watched.clone();
        let mut app = TestApp::new(move |runtime| {
            let fixture = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("ui/chat_fixture.luau");
            let host = ScriptHost::new(runtime, fixture);
            let pools = host.shared("tasks.project_pools", Value::record::<&str>([]));
            host.action("tasks.watch", move |arg| {
                calls.borrow_mut().push(value_json(&arg));
                pools.set(json_value(&json!({
                    "atlas": {
                        "projectId": "atlas",
                        "conflicts": [],
                        "tasks": [{
                            "id": "audit",
                            "projectId": "atlas",
                            "originChatId": "s2",
                            "originProposalId": "preview",
                            "title": "Audit empty states",
                            "domain": "General",
                            "goal": "Audit the results page",
                            "execution": {
                                "kind": "single",
                                "implementer": {"harness": "codex", "model": "gpt-5.3-codex"},
                            },
                            "status": {"kind": "proposed"}
                        }],
                    },
                })));
            });
            host
        });
        app.ui.scene.borrow_mut().resize(1100., 850.);
        app.frames(30);
        assert!(app.host.run_command("go_s2"));
        app.frames(30);
        assert!(app.host.run_command("show_subtask_proposal"));
        app.frames(30);

        assert_eq!(app.error(), None);
        assert!(watched.borrow().contains(&json!({"projectId": "atlas", "activate": false})));
        assert!(app.tree().contains("Audit empty states"));
    }

    #[test]
    fn normalize_task_settings_converts_ambiguous_empty_luau_tables() {
        let raw = json!({
            "global": {
                "orchestrator": [],
                "taskManager": [],
                "implementer": {
                    "domainSlots": [],
                    "domainInstructions": [],
                    "expectedOutputs": {},
                },
                "reviewer": {
                    "defaultCouncil": {},
                    "domainInstructions": [],
                },
                "sdlcPipeline": [
                    {
                        "id": "implementation",
                        "name": "Implementation",
                        "kind": "work",
                        "models": {},
                        "commands": {},
                        "onlySlants": {},
                        "slantOverrides": {
                            "frontend": {
                                "mode": "override",
                                "models": {},
                                "commands": {},
                            }
                        },
                    }
                ],
                "slantGuidance": [],
                "completionRules": [],
            },
            "perProject": [],
            "autoQueueProjects": {},
        });

        let normalized = normalize_task_settings(raw);
        let parsed: zeron_proto::TaskSettings =
            serde_json::from_value(normalized).expect("normalized TaskSettings should deserialize");
        assert!(parsed.per_project.is_empty());
        assert!(parsed.auto_queue_projects.is_empty());
        assert_eq!(parsed.global.sdlc_pipeline.len(), 1);
        assert_eq!(parsed.global.completion_rules, Some(Default::default()));
    }
}
