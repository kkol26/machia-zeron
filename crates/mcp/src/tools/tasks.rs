//! Project task pool & orchestrator proposal tools (`propose_subtasks`,
//! `list_project_tasks`, `get_project_task`).
//!
//! An orchestrator chat calls `propose_subtasks` to decompose a request into
//! structured manifests with intra-batch dependencies and suggested domains/models.
//! The engine records tasks in `project-tasks1` and
//! renders an inline `Proposed subtasks` card in the originating chat.

use serde::Deserialize;
use serde_json::{Value, json};
use zeron_proto::{ExecutionPlan, HarnessId, ModelSlot, TaskDomain, TaskRoleSettings, TaskSettings};
use zeron_rpc::methods;

use super::{ToolDef, Tools};

pub(super) const PROPOSE_SUBTASKS: &str = "propose_subtasks";
pub(super) const LIST_PROJECT_TASKS: &str = "list_project_tasks";
pub(super) const GET_PROJECT_TASK: &str = "get_project_task";
pub(super) const RETRY_PROJECT_TASK: &str = "retry_project_task";
pub(super) const GET_TASK_INSTRUCTIONS: &str = "get_task_instructions";
pub(super) const UPDATE_TASK_INSTRUCTIONS: &str = "update_task_instructions";

pub(super) const NAMES: [&str; 6] = [
    PROPOSE_SUBTASKS,
    LIST_PROJECT_TASKS,
    GET_PROJECT_TASK,
    RETRY_PROJECT_TASK,
    GET_TASK_INSTRUCTIONS,
    UPDATE_TASK_INSTRUCTIONS,
];

pub(super) fn catalog() -> Vec<ToolDef> {
    vec![
        ToolDef {
            name: PROPOSE_SUBTASKS,
            description: "Propose a structured batch of subtasks for the current project's shared task pool. Renders an inline 'Proposed subtasks' card in this chat. Use the returned task statuses to tell whether the project requires approval or queued the tasks automatically. Call `get_task_instructions` first to follow the user's orchestrator, implementation, review, output, and merge rules, and call `update_task_instructions` when the user asks to tune them in chat. Use `depends_on` with 0-based indices within this batch or existing task ids.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "project_id": {
                        "type": "string",
                        "description": "Target project id (defaults to the current chat's project/repository)."
                    },
                    "draft_only": { "type": "boolean", "description": "Set true for planning requests. Never start workers even when automatic queuing is enabled." },
                    "title": {
                        "type": "string",
                        "description": "Optional summary title for this proposal batch."
                    },
                    "tasks": {
                        "type": "array",
                        "minItems": 1,
                        "maxItems": 24,
                        "items": {
                            "type": "object",
                            "properties": {
                                "title": { "type": "string", "description": "Short imperative subtask title." },
                                "domain": {
                                    "type": "string",
                                    "description": "General, Backend, Frontend, Infra, or a custom domain label."
                                },
                                "goal": { "type": "string", "description": "Clear engineering goal and scope." },
                                "acceptance_criteria": {
                                    "type": "array",
                                    "items": { "type": "string" }
                                },
                                "architectural_assumptions": {
                                    "type": "array",
                                    "items": { "type": "string" }
                                },
                                "expected_paths": {
                                    "type": "array",
                                    "items": { "type": "string" },
                                    "description": "Predicted files, modules, or glob patterns this task will touch."
                                },
                                "depends_on": {
                                    "type": "array",
                                    "items": { "type": ["integer", "string"] },
                                    "description": "0-based batch indices or existing task ids that must complete first."
                                },
                                "harness": {
                                    "type": "string",
                                    "description": "Optional agent slug for a specifically requested implementation model. Omit to use project model settings."
                                },
                                "model": {
                                    "type": "string",
                                    "description": "Optional implementation model ID used together with harness. Omit to use project model settings."
                                },
                                "execution": {
                                    "type": "object",
                                    "description": "Optional explicit model assignments. Omit to use project model settings. For implementationReviewPairs, each pair has index, implementer, reviewer, optional additionalReviewers, and optional quorum (unanimous, majority, anyApprove)."
                                },
                                "auto_merge": {
                                    "type": "boolean",
                                    "description": "Whether to auto-merge after CI and review pass (default false)."
                                }
                            },
                            "required": ["title", "goal"]
                        }
                    }
                },
                "required": ["tasks"]
            }),
        },
        ToolDef {
            name: LIST_PROJECT_TASKS,
            description: "List tasks and open conflicts in a project's shared task pool (`project-tasks1`).",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "project_id": {
                        "type": "string",
                        "description": "Project id (defaults to the current chat's project)."
                    }
                }
            }),
        },
        ToolDef {
            name: GET_PROJECT_TASK,
            description: "Fetch full details, attempts, CI results, and review verdicts for one project task.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "task_id": { "type": "string" },
                    "project_id": { "type": "string" }
                },
                "required": ["task_id"]
            }),
        },
        ToolDef {
            name: RETRY_PROJECT_TASK,
            description: "Retry an existing Failed or NeedsDecision project task by moving it back to PendingTriage without creating a duplicate task proposal.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "task_id": { "type": "string", "description": "ID of the existing task to retry." },
                    "project_id": { "type": "string", "description": "Project id (defaults to the current chat's project)." },
                    "note": { "type": "string", "description": "Optional note explaining what changed or why the task is being retried." }
                },
                "required": ["task_id"]
            }),
        },
        ToolDef {
            name: GET_TASK_INSTRUCTIONS,
            description: "Read the text instructions and rules (orchestrator, implementation, review, slant-specific overrides, output rules, and merge rules) for a project or global defaults.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "project_id": {
                        "type": "string",
                        "description": "Project id (defaults to the current chat's project)."
                    },
                    "scope": {
                        "type": "string",
                        "enum": ["project", "global"],
                        "default": "project",
                        "description": "Whether to read effective project settings or global defaults."
                    }
                }
            }),
        },
        ToolDef {
            name: UPDATE_TASK_INSTRUCTIONS,
            description: "Edit text instructions or rules (orchestrator, implementation, review, slant-specific instructions, output rules, or merge rules) for the current project or global defaults so users can tune agent behavior directly in chat.",
            input_schema: json!({
                "type": "object",
                "properties": {
                    "project_id": {
                        "type": "string",
                        "description": "Project id (defaults to the current chat's project)."
                    },
                    "scope": {
                        "type": "string",
                        "enum": ["project", "global"],
                        "default": "project",
                        "description": "Whether to update project overrides or global defaults."
                    },
                    "slant": {
                        "type": "string",
                        "description": "Optional slant/domain key (e.g. 'frontend', 'backend') when updating slant-specific implementation or review instructions."
                    },
                    "orchestrator_instructions": {
                        "type": "string",
                        "description": "Instructions for how the orchestrator clarifies requirements and decomposes tasks."
                    },
                    "implementation_instructions": {
                        "type": "string",
                        "description": "Instructions for implementer agents (or for `slant` when `slant` is provided)."
                    },
                    "review_instructions": {
                        "type": "string",
                        "description": "Instructions for reviewer agents (or for `slant` when `slant` is provided)."
                    },
                    "output_rules": {
                        "type": "string",
                        "description": "Rules defining what deliverables and verification evidence implementers must produce."
                    },
                    "merge_rules": {
                        "type": "string",
                        "description": "Rules defining when completed tasks may merge vs wait for human review."
                    }
                }
            }),
        },
    ]
}

#[derive(Debug, Deserialize)]
struct ProposeSubtasksArgs {
    #[serde(default)]
    draft_only: bool,
    project_id: Option<String>,
    title: Option<String>,
    tasks: Vec<ProposedTaskArg>,
}

#[derive(Debug, Deserialize)]
struct ProposedTaskArg {
    title: String,
    domain: Option<String>,
    goal: String,
    #[serde(default)]
    acceptance_criteria: Vec<String>,
    #[serde(default)]
    architectural_assumptions: Vec<String>,
    #[serde(default)]
    expected_paths: Vec<String>,
    #[serde(default)]
    depends_on: Vec<Value>,
    harness: Option<String>,
    model: Option<String>,
    execution: Option<ExecutionPlan>,
    auto_merge: Option<bool>,
}

#[derive(Debug, Deserialize, Default)]
struct ListProjectTasksArgs {
    project_id: Option<String>,
}

#[derive(Debug, Deserialize)]
struct GetProjectTaskArgs {
    task_id: String,
    project_id: Option<String>,
}

#[derive(Debug, Deserialize)]
struct RetryProjectTaskArgs {
    task_id: String,
    project_id: Option<String>,
    note: Option<String>,
}

#[derive(Debug, Deserialize, Default)]
struct GetTaskInstructionsArgs {
    project_id: Option<String>,
    scope: Option<String>,
}

#[derive(Debug, Deserialize, Default)]
struct UpdateTaskInstructionsArgs {
    project_id: Option<String>,
    scope: Option<String>,
    slant: Option<String>,
    orchestrator_instructions: Option<String>,
    implementation_instructions: Option<String>,
    review_instructions: Option<String>,
    output_rules: Option<String>,
    merge_rules: Option<String>,
}

fn format_role_instructions(scope: &str, project_id: &str, role: &TaskRoleSettings) -> Value {
    json!({
        "scope": scope,
        "projectId": project_id,
        "orchestratorInstructions": role.orchestrator.instructions,
        "implementationInstructions": role.implementer.instructions,
        "reviewInstructions": role.reviewer.global_instructions,
        "slantGuidance": role.slant_guidance,
        "slantImplementationInstructions": role.implementer.domain_instructions,
        "slantReviewInstructions": role.reviewer.domain_instructions,
        "outputRules": role.completion_rule_text(zeron_proto::CompletionRuleTarget::Output),
        "mergeRules": role.completion_rule_text(zeron_proto::CompletionRuleTarget::Merge),
    })
}

fn parse_domain(raw: Option<&str>) -> TaskDomain {
    let Some(raw) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return TaskDomain::General;
    };
    match raw.to_ascii_lowercase().as_str() {
        "general" => TaskDomain::General,
        "backend" => TaskDomain::Backend,
        "frontend" => TaskDomain::Frontend,
        "infra" | "infrastructure" => TaskDomain::Infra,
        _ => TaskDomain::Custom(raw.to_owned()),
    }
}

impl Tools {
    pub(super) async fn tasks(&self, name: &str, args: Value) -> Result<Value, String> {
        let result = match name {
            PROPOSE_SUBTASKS => self.propose_subtasks(super::parse(args)?).await,
            LIST_PROJECT_TASKS => self.list_project_tasks(super::parse(args)?).await,
            GET_PROJECT_TASK => self.get_project_task(super::parse(args)?).await,
            RETRY_PROJECT_TASK => self.retry_project_task(super::parse(args)?).await,
            GET_TASK_INSTRUCTIONS => self.get_task_instructions(super::parse(args)?).await,
            UPDATE_TASK_INSTRUCTIONS => self.update_task_instructions(super::parse(args)?).await,
            _ => return Err(format!("unknown task tool: {name}")),
        };
        result.map_err(|e| format!("{e:#}"))
    }

    async fn resolve_project_id(&self, explicit: Option<&str>) -> anyhow::Result<String> {
        if let Some(id) = explicit.map(str::trim).filter(|s| !s.is_empty()) {
            return Ok(id.to_owned());
        }
        if let Some(chat_id) = self.zeron.origin().chat_id.as_deref() {
            let chats = self.zeron.chats().await?;
            let spaces = self.zeron.spaces().await?;
            if let Some(chat) = chats.iter().find(|c| c.id == chat_id) {
                if let Some(space_id) = chat.space_id.as_deref() {
                    if let Some(space) = spaces.iter().find(|s| s.id == space_id) {
                        if let Some(repo_id) = space.repository_id.as_deref() {
                            return Ok(repo_id.to_owned());
                        }
                        return Ok(space.id.clone());
                    }
                }
                if let Some(cwd) = chat.cwd.as_deref() {
                    if let Some(space) = spaces.iter().find(|s| s.path == cwd) {
                        if let Some(repo_id) = space.repository_id.as_deref() {
                            return Ok(repo_id.to_owned());
                        }
                        return Ok(space.id.clone());
                    }
                }
            }
        }
        Ok("default".to_owned())
    }

    async fn propose_subtasks(&self, args: ProposeSubtasksArgs) -> anyhow::Result<Value> {
        anyhow::ensure!(!args.tasks.is_empty(), "tasks must not be empty");
        let project_id = self.resolve_project_id(args.project_id.as_deref()).await?;
        let origin_chat_id = self
            .zeron
            .origin()
            .chat_id
            .clone()
            .unwrap_or_else(|| "standalone".to_owned());

        let items: Vec<Value> = args
            .tasks
            .into_iter()
            .map(|t| {
                let execution = if let Some(plan) = t.execution {
                    Some(serde_json::to_value(plan).unwrap_or(Value::Null))
                } else if let Some(harness_slug) = t.harness.as_deref() {
                    HarnessId::from_slug(harness_slug).map(|harness| {
                        serde_json::to_value(ExecutionPlan::Single {
                            implementer: ModelSlot {
                                harness,
                                model: t.model.clone().unwrap_or_default(),
                                effort: None,
                                fast: None,
                                device_target: None,
                            },
                            reviewer: None,
                        })
                        .unwrap_or(Value::Null)
                    })
                } else {
                    None
                };

                let mut obj = json!({
                    "title": t.title,
                    "domain": parse_domain(t.domain.as_deref()),
                    "goal": t.goal,
                    "acceptanceCriteria": t.acceptance_criteria,
                    "architecturalAssumptions": t.architectural_assumptions,
                    "expectedPaths": t.expected_paths,
                    "dependsOn": t.depends_on,
                    "autoMerge": t.auto_merge,
                });
                if let Some(exec) = execution {
                    obj["execution"] = exec;
                }
                obj
            })
            .collect();

        self.zeron
            .call(
                methods::PROPOSE_SUBTASKS,
                json!({
                    "projectId": project_id,
                    "originChatId": origin_chat_id,
                    "draftOnly": args.draft_only,
                    "title": args.title,
                    "tasks": items,
                }),
            )
            .await
    }

    async fn list_project_tasks(&self, args: ListProjectTasksArgs) -> anyhow::Result<Value> {
        let project_id = self.resolve_project_id(args.project_id.as_deref()).await?;
        self.zeron
            .call(
                methods::LIST_PROJECT_TASKS,
                json!({ "projectId": project_id }),
            )
            .await
    }

    async fn get_project_task(&self, args: GetProjectTaskArgs) -> anyhow::Result<Value> {
        let project_id = self.resolve_project_id(args.project_id.as_deref()).await?;
        let snapshot = self
            .zeron
            .call(
                methods::LIST_PROJECT_TASKS,
                json!({ "projectId": project_id }),
            )
            .await?;
        let task = snapshot["tasks"]
            .as_array()
            .and_then(|arr| arr.iter().find(|t| t["id"].as_str() == Some(&args.task_id)))
            .cloned();
        match task {
            Some(t) => Ok(t),
            None => anyhow::bail!("task '{}' not found in project '{}'", args.task_id, project_id),
        }
    }

    async fn retry_project_task(&self, args: RetryProjectTaskArgs) -> anyhow::Result<Value> {
        let project_id = self.resolve_project_id(args.project_id.as_deref()).await?;
        self.zeron
            .call(
                methods::RETRY_PROJECT_TASK,
                json!({
                    "projectId": project_id,
                    "taskId": args.task_id,
                    "note": args.note,
                }),
            )
            .await
    }

    async fn get_task_instructions(&self, args: GetTaskInstructionsArgs) -> anyhow::Result<Value> {
        let project_id = self.resolve_project_id(args.project_id.as_deref()).await?;
        let scope = if args.scope.as_deref() == Some("global") {
            "global"
        } else {
            "project"
        };
        let raw = self.zeron.call(methods::GET_TASK_SETTINGS, json!({})).await?;
        let settings: TaskSettings = serde_json::from_value(raw)?;
        let role = settings.with_effective_completion_rules(if scope == "global" { "" } else { &project_id });
        Ok(format_role_instructions(scope, &project_id, &role))
    }

    async fn update_task_instructions(
        &self,
        args: UpdateTaskInstructionsArgs,
    ) -> anyhow::Result<Value> {
        let project_id = self.resolve_project_id(args.project_id.as_deref()).await?;
        let scope = if args.scope.as_deref() == Some("global") {
            "global"
        } else {
            "project"
        };
        let raw = self.zeron.call(methods::GET_TASK_SETTINGS, json!({})).await?;
        let mut settings: TaskSettings = serde_json::from_value(raw)?;

        let completion_rules = if args.output_rules.is_some() || args.merge_rules.is_some() {
            settings.with_effective_completion_rules(if scope == "global" { "" } else { &project_id }).completion_rules
        } else {
            None
        };
        let target: &mut TaskRoleSettings = if scope == "global" {
            &mut settings.global
        } else {
            let mut fallback = settings.global.clone();
            fallback.completion_rules = None;
            settings.per_project.entry(project_id.clone()).or_insert(fallback)
        };
        if completion_rules.is_some() {
            target.completion_rules = completion_rules;
        }

        if let Some(slant_raw) = args.slant.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            let slant_key = slant_raw.to_ascii_lowercase();
            if let Some(v) = args.implementation_instructions {
                target.implementer.domain_instructions.insert(slant_key.clone(), v);
            }
            if let Some(v) = args.review_instructions {
                target.reviewer.domain_instructions.insert(slant_key, v);
            }
        } else {
            if let Some(v) = args.implementation_instructions {
                target.implementer.instructions = v;
            }
            if let Some(v) = args.review_instructions {
                target.reviewer.global_instructions = v;
            }
        }
        if let Some(v) = args.orchestrator_instructions {
            target.orchestrator.instructions = v;
        }
        if let Some(v) = args.output_rules {
            target.replace_completion_rule_text(zeron_proto::CompletionRuleTarget::Output, v);
        }
        if let Some(v) = args.merge_rules {
            target.replace_completion_rule_text(zeron_proto::CompletionRuleTarget::Merge, v);
        }

        let saved_raw = self
            .zeron
            .call(methods::SET_TASK_SETTINGS, serde_json::to_value(&settings)?)
            .await?;
        let saved: TaskSettings = serde_json::from_value(saved_raw)?;
        let role = saved.with_effective_completion_rules(if scope == "global" { "" } else { &project_id });
        Ok(format_role_instructions(scope, &project_id, &role))
    }
}
