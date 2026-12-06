//! Wire types for Zeron's Multiplayer Project Task Pool, Per-Chat Orchestrators,
//! Project Task Manager, and Multi-Model Execution Topologies.
//!
//! All structs and enums use `#[serde(rename_all = "camelCase")]` and additive
//! `#[serde(default)]` fields for cross-version compatibility.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};

use crate::HarnessId;

pub type TaskId = String;
pub type ProjectId = String;
pub type ProposalId = String;
pub type ConflictId = String;
pub type AttemptId = String;
pub type TurnId = String;
pub type ChatId = String;
pub type DeviceId = String;
pub type UserId = String;

/// Functional domain of a subtask, used for implementer routing and domain-specific CI.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum TaskDomain {
    #[default]
    General,
    Backend,
    Frontend,
    Infra,
    Custom(String),
}

impl TaskDomain {
    pub fn as_key(&self) -> String {
        match self {
            Self::General => "general".to_owned(),
            Self::Backend => "backend".to_owned(),
            Self::Frontend => "frontend".to_owned(),
            Self::Infra => "infra".to_owned(),
            Self::Custom(name) => name.trim().to_ascii_lowercase(),
        }
    }

    pub fn display_label(&self) -> &str {
        match self {
            Self::General => "General",
            Self::Backend => "Backend",
            Self::Frontend => "Frontend",
            Self::Infra => "Infra",
            Self::Custom(name) => name.as_str(),
        }
    }
}

/// Where an agent slot executes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum DeviceTarget {
    #[default]
    Local,
    Cloud,
    SpecificDevice {
        device_id: DeviceId,
    },
}

/// Configured model slot for an implementer, reviewer, orchestrator, or task manager.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelSlot {
    pub harness: HarnessId,
    #[serde(default)]
    pub model: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device_target: Option<DeviceTarget>,
}

/// How multiple candidate implementations are reconciled.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum SelectionMode {
    #[default]
    ReviewerPicksBest,
    HumanPicksWithComparison,
    SynthesizeBest,
    HumanPicks,
    TaskManagerOrMetaReviewerPicks,
}

/// Quorum rule when multiple reviewers evaluate a single implementation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum CouncilQuorum {
    #[default]
    Unanimous,
    Majority,
    AnyApprove,
}

/// A paired implementer + dedicated reviewer pipeline.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImplReviewPair {
    pub index: u32,
    pub implementer: ModelSlot,
    pub reviewer: ModelSlot,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub additional_reviewers: Vec<ModelSlot>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quorum: Option<CouncilQuorum>,
}

/// Multi-model execution topology for a task.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum ExecutionPlan {
    /// 1 implementer -> optional 1 reviewer (default).
    Single {
        implementer: ModelSlot,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reviewer: Option<ModelSlot>,
    },
    /// N parallel implementations -> 1 shared reviewer comparing/judging them.
    MultiImplementationSharedReviewer {
        implementers: Vec<ModelSlot>,
        #[serde(rename = "sharedReviewer", alias = "shared_reviewer")]
        shared_reviewer: ModelSlot,
        #[serde(default, rename = "selectionMode", alias = "selection_mode")]
        selection_mode: SelectionMode,
    },
    /// 1 implementation -> N reviewers forming a council.
    SingleWithReviewCouncil {
        implementer: ModelSlot,
        council: Vec<ModelSlot>,
        #[serde(default)]
        quorum: CouncilQuorum,
    },
    /// K independent implementation-review pairs running in parallel.
    ImplementationReviewPairs {
        pairs: Vec<ImplReviewPair>,
        #[serde(default, rename = "selectionMode", alias = "selection_mode")]
        selection_mode: SelectionMode,
    },
}

/// Deterministic verification gate policy for a task.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VerificationPolicy {
    #[serde(default = "default_true")]
    pub run_ci_gate: bool,
    #[serde(default)]
    pub commands: Vec<String>,
    #[serde(default = "default_ci_retries")]
    pub max_ci_retries: u8,
    #[serde(default = "default_review_iterations")]
    pub max_review_iterations: u8,
}

impl Default for VerificationPolicy {
    fn default() -> Self {
        Self {
            run_ci_gate: true,
            commands: Vec::new(),
            max_ci_retries: default_ci_retries(),
            max_review_iterations: default_review_iterations(),
        }
    }
}

fn default_true() -> bool {
    true
}

fn default_ci_retries() -> u8 {
    2
}

fn default_review_iterations() -> u8 {
    3
}

/// Result of a single deterministic CI command execution inside a worktree.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CiRunResult {
    pub passed: bool,
    pub command: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i32>,
    #[serde(default)]
    pub stdout_tail: String,
    #[serde(default)]
    pub stderr_tail: String,
    #[serde(default)]
    pub ran_at: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum ReviewIssueSeverity {
    #[default]
    Bug,
    Spec,
    Security,
    Architecture,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReviewIssue {
    pub file: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line: Option<u32>,
    #[serde(default)]
    pub severity: ReviewIssueSeverity,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub suggested_fix: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum ReviewVerdictKind {
    #[default]
    Approve,
    RequestChanges,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReviewVerdict {
    pub reviewer: ModelSlot,
    pub verdict: ReviewVerdictKind,
    #[serde(default)]
    pub summary: String,
    #[serde(default)]
    pub blocking_issues: Vec<ReviewIssue>,
    #[serde(default)]
    pub non_blocking_notes: Vec<String>,
    #[serde(default)]
    pub iteration: u8,
    #[serde(default)]
    pub created_at: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum AttemptStatus {
    #[default]
    Queued,
    Running,
    VerifyingCi,
    InReview,
    Passed,
    Failed,
    Cancelled,
}

/// One isolated implementation attempt (and its CI + review record).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AttemptRun {
    pub id: AttemptId,
    #[serde(default)]
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pair_index: Option<u32>,
    pub implementer: ModelSlot,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub child_chat_id: Option<ChatId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worktree_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(default)]
    pub status: AttemptStatus,
    #[serde(default)]
    pub ci_retries: u8,
    #[serde(default)]
    pub review_iteration: u8,
    #[serde(default)]
    pub ci_results: Vec<CiRunResult>,
    #[serde(default)]
    pub review_verdicts: Vec<ReviewVerdict>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub diff_summary: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default)]
    pub created_at: i64,
    #[serde(default)]
    pub updated_at: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum TaskStatus {
    #[default]
    Proposed,
    PendingTriage,
    NeedsDecision,
    Queued,
    InProgress,
    VerifyingCi,
    InReview,
    NeedsHumanReview,
    Completed,
    Failed {
        reason: String,
    },
    Cancelled,
}

impl TaskStatus {
    pub fn is_terminal(&self) -> bool {
        matches!(self, Self::Completed | Self::Failed { .. } | Self::Cancelled)
    }

    pub fn is_active(&self) -> bool {
        matches!(
            self,
            Self::Queued | Self::InProgress | Self::VerifyingCi | Self::InReview
        )
    }

    pub fn is_running(&self) -> bool {
        matches!(self, Self::InProgress | Self::VerifyingCi | Self::InReview)
    }

    pub fn needs_user(&self) -> bool {
        matches!(
            self,
            Self::Proposed | Self::NeedsDecision | Self::NeedsHumanReview | Self::Failed { .. }
        )
    }
}

/// A task in the project-scoped CRDT task pool (`project-tasks1`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProjectTask {
    pub id: TaskId,
    pub project_id: ProjectId,

    // Ownership & provenance
    pub origin_chat_id: ChatId,
    #[serde(default)]
    pub origin_turn_id: TurnId,
    #[serde(default)]
    pub origin_proposal_id: ProposalId,
    #[serde(default)]
    pub created_by_user_id: UserId,
    #[serde(default)]
    pub host_device_id: DeviceId,

    // Structured manifest (read by Task Manager — never raw chat transcripts)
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
    #[serde(default)]
    pub touched_paths: Vec<String>,

    // Dependency & scheduling graph
    #[serde(default)]
    pub declared_deps: Vec<TaskId>,
    #[serde(default)]
    pub manager_deps: Vec<TaskId>,
    #[serde(default)]
    pub conflict_ids: Vec<ConflictId>,
    #[serde(default)]
    pub priority: u8,

    // Execution topology & verification
    pub execution: ExecutionPlan,
    #[serde(default)]
    pub verification: VerificationPolicy,
    #[serde(default)]
    pub auto_merge: bool,
    /// Optional resolved post-orchestrator SDLC stages for this task.
    /// Empty means legacy `execution` topology runs unchanged.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub sdlc_stages: Vec<ResolvedSdlcStage>,
    /// Proposal edits keyed by stage ID. Older proposals may only have a resolved snapshot.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sdlc_overrides: Option<BTreeMap<String, ProposalStageOverride>>,
    /// Currently executing custom SDLC stage id/name (when `sdlc_stages` is active).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_stage_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_stage_name: Option<String>,

    // Lifecycle
    #[serde(default)]
    pub status: TaskStatus,
    #[serde(default)]
    pub attempts: Vec<AttemptRun>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selected_attempt_id: Option<AttemptId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub manager_note: Option<String>,
    #[serde(default)]
    pub created_at: i64,
    #[serde(default)]
    pub updated_at: i64,
}

impl ProjectTask {
    pub fn all_dependencies(&self) -> impl Iterator<Item = &TaskId> {
        self.declared_deps.iter().chain(self.manager_deps.iter())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum ConflictKind {
    #[default]
    SemanticConflict,
    ArchitecturalCollision,
    DuplicateWork,
    FileOverlap,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum ConflictAction {
    Sequence {
        first_task_id: TaskId,
        then_task_id: TaskId,
    },
    Cancel {
        task_id: TaskId,
    },
    Adapt {
        task_id: TaskId,
        note: String,
    },
    ProceedBoth,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConflictOption {
    pub id: String,
    pub label: String,
    #[serde(default)]
    pub description: String,
    pub action: ConflictAction,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum ConflictStatus {
    #[default]
    Open,
    Resolved {
        chosen_option_id: String,
        resolved_by: UserId,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        note: Option<String>,
        #[serde(default)]
        resolved_at: i64,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskConflict {
    pub id: ConflictId,
    #[serde(default)]
    pub project_id: ProjectId,
    #[serde(default)]
    pub kind: ConflictKind,
    #[serde(default)]
    pub involved_tasks: Vec<TaskId>,
    #[serde(default)]
    pub involved_users: Vec<UserId>,
    pub summary: String,
    #[serde(default)]
    pub options: Vec<ConflictOption>,
    #[serde(default)]
    pub status: ConflictStatus,
    #[serde(default)]
    pub created_at: i64,
}

/// Leader lease preventing duplicate concurrent Task Manager triage passes in multiplayer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskManagerLease {
    pub holder_device_id: DeviceId,
    #[serde(default)]
    pub holder_user_id: UserId,
    pub acquired_at: i64,
    pub expires_at: i64,
}

/// Repo-specific Task Manager & Reviewer ground-truth config (`.zeron/project.toml` + CRDT overrides).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct ProjectRules {
    #[serde(default)]
    pub architecture_invariants: String,
    #[serde(default)]
    pub ci_commands: Vec<String>,
    #[serde(default)]
    pub domain_ci_commands: BTreeMap<String, Vec<String>>,
    #[serde(default)]
    pub protected_paths: Vec<String>,
}

/// Full materialized state of one `project-tasks1` document.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct ProjectTasksSnapshot {
    pub project_id: ProjectId,
    #[serde(default)]
    pub tasks: Vec<ProjectTask>,
    #[serde(default)]
    pub conflicts: Vec<TaskConflict>,
    #[serde(default)]
    pub rules: ProjectRules,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lease: Option<TaskManagerLease>,
}

/// Decomposition style for an orchestrator chat.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum DecompositionStyle {
    #[default]
    AskFirst,
    Eager,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum TriageSensitivity {
    Permissive,
    #[default]
    Balanced,
    Strict,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OrchestratorRoleSettings {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_slot: Option<ModelSlot>,
    #[serde(default)]
    pub decomposition_style: DecompositionStyle,
    #[serde(default)]
    pub default_auto_merge: bool,
    #[serde(default = "default_orchestrator_instructions")]
    pub instructions: String,
    #[serde(default = "default_merge_rules")]
    pub merge_rules: String,
}

impl Default for OrchestratorRoleSettings {
    fn default() -> Self {
        Self {
            default_slot: None,
            decomposition_style: DecompositionStyle::AskFirst,
            default_auto_merge: false,
            instructions: default_orchestrator_instructions(),
            merge_rules: default_merge_rules(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskManagerRoleSettings {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model_slot: Option<ModelSlot>,
    #[serde(default)]
    pub sensitivity: TriageSensitivity,
    #[serde(default = "default_true")]
    pub mid_flight_overlap_check: bool,
}

impl Default for TaskManagerRoleSettings {
    fn default() -> Self {
        Self {
            model_slot: None,
            sensitivity: TriageSensitivity::Balanced,
            mid_flight_overlap_check: true,
        }
    }
}

/// Output deliverable types a user can request implementer models to produce and attach.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", content = "value", rename_all = "camelCase")]
pub enum ExpectedOutputKind {
    AppRunning,
    Video,
    Image,
    Diff,
    CiLogs,
    Custom(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImplementerRoleSettings {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_slot: Option<ModelSlot>,
    #[serde(default)]
    pub domain_slots: BTreeMap<String, ModelSlot>,
    #[serde(default)]
    pub default_device_target: DeviceTarget,
    #[serde(default)]
    pub default_multi_implementation: bool,
    #[serde(default)]
    pub expected_outputs: Vec<ExpectedOutputKind>,
    #[serde(default = "default_implementer_instructions")]
    pub instructions: String,
    #[serde(default)]
    pub domain_instructions: BTreeMap<String, String>,
    #[serde(default = "default_output_rules")]
    pub output_rules: String,
}

impl Default for ImplementerRoleSettings {
    fn default() -> Self {
        Self {
            default_slot: None,
            domain_slots: BTreeMap::new(),
            default_device_target: DeviceTarget::Local,
            default_multi_implementation: false,
            expected_outputs: Vec::new(),
            instructions: default_implementer_instructions(),
            domain_instructions: BTreeMap::new(),
            output_rules: default_output_rules(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReviewerRoleSettings {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_slot: Option<ModelSlot>,
    #[serde(default)]
    pub default_council: Vec<ModelSlot>,
    #[serde(default)]
    pub default_quorum: CouncilQuorum,
    #[serde(default = "default_reviewer_instructions")]
    pub global_instructions: String,
    #[serde(default)]
    pub domain_instructions: BTreeMap<String, String>,
    #[serde(default = "default_review_iterations")]
    pub max_review_iterations: u8,
    #[serde(default = "default_ci_retries")]
    pub max_ci_retries: u8,
}

impl Default for ReviewerRoleSettings {
    fn default() -> Self {
        Self {
            default_slot: None,
            default_council: Vec::new(),
            default_quorum: CouncilQuorum::Unanimous,
            global_instructions: default_reviewer_instructions(),
            domain_instructions: BTreeMap::new(),
            max_review_iterations: default_review_iterations(),
            max_ci_retries: default_ci_retries(),
        }
    }
}

pub fn default_orchestrator_instructions() -> String {
    "Clarify ambiguous requirements with brief inline questions before decomposing. Break work into focused, independently testable subtasks with clean file boundaries and explicit `depends_on` edges. Specify clear acceptance criteria and `expected_paths` for every subtask. Let the user know they can tune task breakdown, implementation/review instructions, output rules, or merge rules directly in chat.".to_owned()
}

pub fn default_implementer_instructions() -> String {
    "Make minimal, surgical changes that match existing codebase conventions and patterns. Avoid speculative abstractions or unrelated refactors. Run relevant tests and typechecks before finishing.".to_owned()
}

pub fn default_reviewer_instructions() -> String {
    "Focus on bugs, spec violations, edge cases, security issues, and architectural mismatches. Ignore style-only nitpicks. Verify acceptance criteria and CI results, and provide concrete file/line fixes for every blocking issue.".to_owned()
}

pub fn default_output_rules() -> String {
    "Always attach a concise git diff summary and CI/test command logs. For UI or interactive changes, keep the app running for live inspection and attach a screenshot or short video when visual verification helps. List any remaining manual checks clearly.".to_owned()
}

pub fn default_merge_rules() -> String {
    "Do not auto-merge by default—hold passing tasks for human review and approval. Require all CI checks and configured reviewer approvals to pass before a task is eligible to merge. Block merging if there are unresolved file overlaps, protected-path edits, or open conflicts.".to_owned()
}

/// Archetype of a user-defined post-orchestrator SDLC stage.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum SdlcStageKind {
    /// Runs in the task's git worktree with write access (e.g. Spec, TDD, Implement, Docs).
    #[default]
    Work,
    /// Fresh read-only context returning Approve / RequestChanges; loops back to the
    /// preceding Work stage on RequestChanges.
    Review,
    /// Deterministic shell command check in the worktree (CI/test/lint).
    Check,
}

/// How a task slant (domain) modifies a base SDLC stage.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(tag = "mode", rename_all = "camelCase")]
pub enum SlantStageOverride {
    #[default]
    Inherit,
    Skip,
    Override {
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        models: Vec<ModelSlot>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        council: Option<bool>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        quorum: Option<CouncilQuorum>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        commands: Vec<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        instructions: Option<String>,
    },
}

/// One user-configurable stage in the post-orchestrator SDLC pipeline.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SdlcStage {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub kind: SdlcStageKind,
    /// Models assigned to this stage (Work: 1 or N bakeoff; Review: 1 or N council).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub models: Vec<ModelSlot>,
    /// True when Review uses Council quorum (or Work uses multi-model bakeoff).
    #[serde(default)]
    pub council: bool,
    #[serde(default)]
    pub quorum: CouncilQuorum,
    /// Shell commands for `SdlcStageKind::Check`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub commands: Vec<String>,
    #[serde(default)]
    pub instructions: String,
    /// If non-empty, this stage only runs for tasks whose lowercase slant/domain key is listed.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub only_slants: Vec<String>,
    /// Sparse per-slant overrides keyed by lowercase slant/domain key (e.g. "frontend").
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub slant_overrides: BTreeMap<String, SlantStageOverride>,
    /// Max retries (`Check`) or rework iterations (`Review`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_iterations: Option<u8>,
    /// Earlier stage to rerun, identified independently of matrix row order.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub loop_target: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub skip_by_default: bool,
}

/// Concrete resolved SDLC stage ready for `TaskRunner` after applying slant scoping & overrides.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResolvedSdlcStage {
    pub id: String,
    pub name: String,
    pub kind: SdlcStageKind,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub models: Vec<ModelSlot>,
    #[serde(default)]
    pub council: bool,
    #[serde(default)]
    pub quorum: CouncilQuorum,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub commands: Vec<String>,
    #[serde(default)]
    pub instructions: String,
    #[serde(default = "default_review_iterations")]
    pub max_iterations: u8,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub loop_target: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProposalStageOverride {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub models: Option<Vec<ModelSlot>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub council: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quorum: Option<CouncilQuorum>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub loop_settings: Option<ProposalStageLoop>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProposalStageLoop {
    pub target: Option<String>,
    pub max_iterations: u8,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CompletionRuleTarget {
    Output,
    Merge,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CompletionRule {
    pub name: String,
    pub instructions: String,
    pub target: CompletionRuleTarget,
}

/// Global + per-project 4-role model settings + optional custom SDLC pipeline.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct TaskRoleSettings {
    #[serde(default)]
    pub orchestrator: OrchestratorRoleSettings,
    #[serde(default)]
    pub task_manager: TaskManagerRoleSettings,
    #[serde(default)]
    pub implementer: ImplementerRoleSettings,
    #[serde(default)]
    pub reviewer: ReviewerRoleSettings,
    /// Ordered post-orchestrator SDLC stages. Empty falls back to legacy `implementer` -> `reviewer`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub sdlc_pipeline: Vec<SdlcStage>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub slant_guidance: BTreeMap<String, String>,
    /// None keeps legacy rules or inherits global rules. An empty map removes all rules.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub completion_rules: Option<BTreeMap<String, CompletionRule>>,
}

impl TaskRoleSettings {
    pub fn legacy_completion_rules(&self) -> BTreeMap<String, CompletionRule> {
        let mut rules = BTreeMap::new();
        for (id, name, instructions, target) in [
            ("output", "Output rules", &self.implementer.output_rules, CompletionRuleTarget::Output),
            ("merge", "Merge rules", &self.orchestrator.merge_rules, CompletionRuleTarget::Merge),
        ] {
            if !instructions.trim().is_empty() {
                rules.insert(id.into(), CompletionRule {
                    name: name.into(),
                    instructions: instructions.clone(),
                    target,
                });
            }
        }
        rules
    }

    pub fn completion_rule_text(&self, target: CompletionRuleTarget) -> String {
        match &self.completion_rules {
            Some(rules) => rules.values()
                .filter(|rule| rule.target == target)
                .map(|rule| format!("{}\n{}", rule.name, rule.instructions))
                .collect::<Vec<_>>()
                .join("\n\n"),
            None => match target {
                CompletionRuleTarget::Output => self.implementer.output_rules.clone(),
                CompletionRuleTarget::Merge => self.orchestrator.merge_rules.clone(),
            },
        }
    }

    pub fn replace_completion_rule_text(&mut self, target: CompletionRuleTarget, text: String) {
        let (id, name, legacy) = match target {
            CompletionRuleTarget::Output => ("output", "Output rules", &mut self.implementer.output_rules),
            CompletionRuleTarget::Merge => ("merge", "Merge rules", &mut self.orchestrator.merge_rules),
        };
        if let Some(rules) = &mut self.completion_rules {
            rules.retain(|_, rule| rule.target != target);
            if !text.trim().is_empty() {
                rules.insert(id.into(), CompletionRule {
                    name: name.into(),
                    instructions: text.clone(),
                    target,
                });
            }
        }
        *legacy = text;
    }
    /// Resolve `sdlc_pipeline` for a concrete `TaskDomain`, applying `only_slants`
    /// scoping and sparse `slant_overrides` (`Inherit` / `Skip` / `Override`).
    /// Returns an empty `Vec` when no custom `sdlc_pipeline` is configured.
    pub fn resolve_pipeline_for(
        &self,
        domain: &TaskDomain,
        fallback_implementer: &ModelSlot,
        fallback_commands: &[String],
    ) -> Vec<ResolvedSdlcStage> {
        if self.sdlc_pipeline.is_empty() {
            return Vec::new();
        }
        let key = domain.as_key();
        // The settings matrix stores slant IDs, while a proposal may use the display name.
        let slant_id = key
            .split(|c: char| !c.is_ascii_alphanumeric())
            .filter(|part| !part.is_empty())
            .collect::<Vec<_>>()
            .join("-");
        let mut resolved = Vec::with_capacity(self.sdlc_pipeline.len());
        for stage in &self.sdlc_pipeline {
            if !stage.only_slants.is_empty()
                && !stage
                    .only_slants
                    .iter()
                    .any(|s| s.trim().eq_ignore_ascii_case(&key) || s == &slant_id)
            {
                continue;
            }
            let override_entry = stage.slant_overrides.get(&key).or_else(|| stage.slant_overrides.get(&slant_id));
            if matches!(override_entry, Some(SlantStageOverride::Skip))
                || (stage.skip_by_default && !matches!(override_entry, Some(SlantStageOverride::Override { .. })))
            {
                continue;
            }

            let mut models = stage.models.clone();
            let mut council = stage.council;
            let mut quorum = stage.quorum;
            let mut commands = stage.commands.clone();
            let mut instructions = stage.instructions.clone();

            if let Some(SlantStageOverride::Override {
                models: ov_models,
                council: ov_council,
                quorum: ov_quorum,
                commands: ov_commands,
                instructions: ov_instructions,
            }) = override_entry
            {
                if !ov_models.is_empty() {
                    models = ov_models.clone();
                }
                if let Some(c) = ov_council {
                    council = *c;
                }
                if let Some(q) = ov_quorum {
                    quorum = *q;
                }
                if !ov_commands.is_empty() {
                    commands = ov_commands.clone();
                }
                if let Some(instr) = ov_instructions
                    && !instr.trim().is_empty()
                {
                    instructions = instr.clone();
                }
            }

            if stage.kind == SdlcStageKind::Work && models.is_empty() {
                models.push(fallback_implementer.clone());
            }
            if stage.kind == SdlcStageKind::Check && commands.is_empty() {
                commands = fallback_commands.to_vec();
            }
            if instructions.trim().is_empty() {
                instructions = match stage.kind {
                    SdlcStageKind::Work => self
                        .implementer
                        .domain_instructions
                        .get(&key)
                        .cloned()
                        .unwrap_or_else(|| self.implementer.instructions.clone()),
                    SdlcStageKind::Review => self
                        .reviewer
                        .domain_instructions
                        .get(&key)
                        .cloned()
                        .unwrap_or_else(|| self.reviewer.global_instructions.clone()),
                    SdlcStageKind::Check => String::new(),
                };
            }
            let default_iters = match stage.kind {
                SdlcStageKind::Check => self.reviewer.max_ci_retries,
                SdlcStageKind::Review => self.reviewer.max_review_iterations.max(1),
                SdlcStageKind::Work => 1,
            };

            resolved.push(ResolvedSdlcStage {
                id: stage.id.clone(),
                name: stage.name.clone(),
                kind: stage.kind,
                models,
                council,
                quorum,
                commands,
                instructions,
                max_iterations: stage.max_iterations.unwrap_or(default_iters),
                loop_target: stage.loop_target.clone(),
            });
        }
        resolved
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct TaskSettings {
    #[serde(default)]
    pub global: TaskRoleSettings,
    #[serde(default)]
    pub per_project: BTreeMap<ProjectId, TaskRoleSettings>,
    #[serde(default)]
    pub auto_queue_projects: std::collections::BTreeSet<ProjectId>,
}

impl TaskSettings {
    pub fn effective_for(&self, project_id: &str) -> &TaskRoleSettings {
        self.per_project.get(project_id).unwrap_or(&self.global)
    }

    pub fn with_effective_completion_rules(&self, project_id: &str) -> TaskRoleSettings {
        let mut role = self.effective_for(project_id).clone();
        if role.completion_rules.is_none() {
            let defaults = TaskRoleSettings::default();
            let mut rules = self.global.completion_rules.clone()
                .unwrap_or_else(|| self.global.legacy_completion_rules());
            if self.per_project.contains_key(project_id) {
                let legacy = role.legacy_completion_rules();
                for (id, project_text, global_text, default_text, target) in [
                    ("output", &role.implementer.output_rules, &self.global.implementer.output_rules, &defaults.implementer.output_rules, CompletionRuleTarget::Output),
                    ("merge", &role.orchestrator.merge_rules, &self.global.orchestrator.merge_rules, &defaults.orchestrator.merge_rules, CompletionRuleTarget::Merge),
                ] {
                    if project_text != global_text && project_text != default_text {
                        rules.retain(|_, rule| rule.target != target);
                        if let Some(rule) = legacy.get(id) {
                            rules.insert(id.into(), rule.clone());
                        }
                    }
                }
            }
            role.completion_rules = Some(rules);
        }
        role
    }
}

/// Render-only summary stored inside a session transcript's `SubtaskProposal` part.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SubtaskProposalSummary {
    pub proposal_id: ProposalId,
    pub project_id: ProjectId,
    pub task_ids: Vec<TaskId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn project_task_roundtrip_and_backwards_compat() {
        let task = ProjectTask {
            id: "task-1".into(),
            project_id: "proj-1".into(),
            origin_chat_id: "chat-1".into(),
            origin_turn_id: "turn-1".into(),
            origin_proposal_id: "prop-1".into(),
            created_by_user_id: "user-1".into(),
            host_device_id: "dev-1".into(),
            title: "Define the saved-filter contract".into(),
            domain: TaskDomain::General,
            goal: "Specify schema and RPC types".into(),
            acceptance_criteria: vec!["Compiles cleanly".into()],
            architectural_assumptions: vec!["Additive serde fields".into()],
            expected_paths: vec!["crates/proto/src/filters.rs".into()],
            touched_paths: Vec::new(),
            declared_deps: Vec::new(),
            manager_deps: Vec::new(),
            conflict_ids: Vec::new(),
            priority: 1,
            execution: ExecutionPlan::MultiImplementationSharedReviewer {
                implementers: vec![
                    ModelSlot {
                        harness: HarnessId::Codex,
                        model: "gpt-5.3-codex".into(),
                        effort: Some("high".into()),
                        device_target: None,
                    },
                    ModelSlot {
                        harness: HarnessId::ClaudeCode,
                        model: "claude-sonnet-4-6".into(),
                        effort: None,
                        device_target: Some(DeviceTarget::Local),
                    },
                ],
                shared_reviewer: ModelSlot {
                    harness: HarnessId::Antigravity,
                    model: "gemini-3-pro".into(),
                    effort: None,
                    device_target: None,
                },
                selection_mode: SelectionMode::ReviewerPicksBest,
            },
            verification: VerificationPolicy::default(),
            auto_merge: false,
            sdlc_stages: Vec::new(),
            sdlc_overrides: None,
            current_stage_id: None,
            current_stage_name: None,
            status: TaskStatus::Proposed,
            attempts: Vec::new(),
            selected_attempt_id: None,
            manager_note: None,
            created_at: 1_700_000_000_000,
            updated_at: 1_700_000_000_000,
        };

        let encoded = serde_json::to_value(&task).unwrap();
        let decoded: ProjectTask = serde_json::from_value(encoded).unwrap();
        assert_eq!(decoded, task);

        // Minimal legacy/additive JSON lacking optional fields deserializes cleanly.
        let minimal = serde_json::json!({
            "id": "task-2",
            "projectId": "proj-1",
            "originChatId": "chat-1",
            "title": "Minimal",
            "execution": {
                "kind": "single",
                "implementer": { "harness": "codex" }
            }
        });
        let decoded_min: ProjectTask = serde_json::from_value(minimal).unwrap();
        assert_eq!(decoded_min.status, TaskStatus::Proposed);
        assert!(decoded_min.verification.run_ci_gate);
        assert_eq!(decoded_min.verification.max_ci_retries, 2);
    }

    #[test]
    fn all_execution_topologies_roundtrip() {
        let plans = vec![
            ExecutionPlan::Single {
                implementer: ModelSlot {
                    harness: HarnessId::Codex,
                    model: "gpt-5.3-codex".into(),
                    effort: None,
                    device_target: None,
                },
                reviewer: None,
            },
            ExecutionPlan::SingleWithReviewCouncil {
                implementer: ModelSlot {
                    harness: HarnessId::Codex,
                    model: "gpt-5.3-codex".into(),
                    effort: None,
                    device_target: None,
                },
                council: vec![
                    ModelSlot {
                        harness: HarnessId::ClaudeCode,
                        model: "claude-sonnet-4-6".into(),
                        effort: None,
                        device_target: None,
                    },
                    ModelSlot {
                        harness: HarnessId::Grok,
                        model: "grok-4.7".into(),
                        effort: None,
                        device_target: None,
                    },
                ],
                quorum: CouncilQuorum::Unanimous,
            },
            ExecutionPlan::ImplementationReviewPairs {
                pairs: vec![ImplReviewPair {
                    index: 1,
                    implementer: ModelSlot {
                        harness: HarnessId::ClaudeCode,
                        model: "claude-sonnet-4-6".into(),
                        effort: None,
                        device_target: None,
                    },
                    reviewer: ModelSlot {
                        harness: HarnessId::Antigravity,
                        model: "gemini-3-pro".into(),
                        effort: None,
                        device_target: None,
                    },
                    additional_reviewers: vec![ModelSlot {
                        harness: HarnessId::Grok,
                        model: "grok-4.7".into(),
                        effort: None,
                        device_target: None,
                    }],
                    quorum: Some(CouncilQuorum::Majority),
                }],
                selection_mode: SelectionMode::HumanPicks,
            },
        ];

        for plan in plans {
            let json = serde_json::to_string(&plan).unwrap();
            let parsed: ExecutionPlan = serde_json::from_str(&json).unwrap();
            assert_eq!(parsed, plan);
        }
        let legacy = serde_json::json!({
            "kind": "implementationReviewPairs",
            "selection_mode": "humanPicks",
            "pairs": [{
                "index": 1,
                "implementer": { "harness": "codex", "model": "gpt-5.3-codex" },
                "reviewer": { "harness": "claude-code", "model": "claude-sonnet-4-6" }
            }]
        });
        let ExecutionPlan::ImplementationReviewPairs { pairs, selection_mode } =
            serde_json::from_value(legacy).unwrap()
        else {
            panic!("expected pairs");
        };
        assert_eq!(selection_mode, SelectionMode::HumanPicks);
        assert!(pairs[0].additional_reviewers.is_empty());
        assert_eq!(pairs[0].quorum, None);
    }

    #[test]
    fn implementer_expected_outputs_roundtrip_and_compat() {
        let settings = ImplementerRoleSettings {
            default_slot: None,
            domain_slots: BTreeMap::new(),
            default_device_target: DeviceTarget::Local,
            default_multi_implementation: true,
            expected_outputs: vec![
                ExpectedOutputKind::AppRunning,
                ExpectedOutputKind::Video,
                ExpectedOutputKind::Image,
                ExpectedOutputKind::Diff,
                ExpectedOutputKind::CiLogs,
                ExpectedOutputKind::Custom("Lighthouse report".into()),
            ],
            instructions: "Custom impl".into(),
            domain_instructions: BTreeMap::from([("frontend".into(), "Use design tokens".into())]),
            output_rules: "Attach diff and screenshot".into(),
        };
        let encoded = serde_json::to_value(&settings).unwrap();
        let decoded: ImplementerRoleSettings = serde_json::from_value(encoded).unwrap();
        assert_eq!(decoded, settings);

        // Legacy JSON without expectedOutputs or text instructions deserializes cleanly with presets.
        let legacy = serde_json::json!({
            "defaultMultiImplementation": false
        });
        let decoded_legacy: ImplementerRoleSettings = serde_json::from_value(legacy).unwrap();
        assert!(decoded_legacy.expected_outputs.is_empty());
        assert_eq!(decoded_legacy.instructions, default_implementer_instructions());
        assert_eq!(decoded_legacy.output_rules, default_output_rules());
    }

    #[test]
    fn role_instructions_and_rules_roundtrip_and_defaults() {
        let legacy_orch: OrchestratorRoleSettings = serde_json::from_value(serde_json::json!({})).unwrap();
        assert_eq!(legacy_orch.instructions, default_orchestrator_instructions());
        assert_eq!(legacy_orch.merge_rules, default_merge_rules());

        let legacy_rev: ReviewerRoleSettings = serde_json::from_value(serde_json::json!({})).unwrap();
        assert_eq!(legacy_rev.global_instructions, default_reviewer_instructions());
        assert!(legacy_rev.domain_instructions.is_empty());

        let mut full = TaskSettings::default();
        full.global.orchestrator.instructions = "Break into small PRs".into();
        full.global.orchestrator.merge_rules = "Require human merge".into();
        full.global.implementer.domain_instructions.insert("backend".into(), "Keep handlers thin".into());
        full.global.reviewer.domain_instructions.insert("backend".into(), "Verify SQL bounds".into());
        let encoded = serde_json::to_value(&full).unwrap();
        let decoded: TaskSettings = serde_json::from_value(encoded).unwrap();
        assert_eq!(decoded, full);
    }

    #[test]
    fn sdlc_pipeline_resolves_slant_overrides_skips_and_scoping() {
        let codex = ModelSlot {
            harness: HarnessId::Codex,
            model: "gpt-5.3-codex".into(),
            effort: None,
            device_target: None,
        };
        let opus = ModelSlot {
            harness: HarnessId::ClaudeCode,
            model: "claude-opus-4-6".into(),
            effort: None,
            device_target: None,
        };
        let gemini = ModelSlot {
            harness: HarnessId::Antigravity,
            model: "gemini-3.1-pro".into(),
            effort: None,
            device_target: None,
        };

        let mut role = TaskRoleSettings::default();
        role.sdlc_pipeline = vec![
            SdlcStage {
                id: "spec".into(),
                name: "Spec & Plan".into(),
                kind: SdlcStageKind::Work,
                models: vec![opus.clone()],
                council: false,
                quorum: CouncilQuorum::Unanimous,
                commands: Vec::new(),
                instructions: "Write short spec".into(),
                only_slants: Vec::new(),
                slant_overrides: BTreeMap::from([("infra".into(), SlantStageOverride::Skip)]),
                max_iterations: None,
                loop_target: None,
                skip_by_default: false,
            },
            SdlcStage {
                id: "impl".into(),
                name: "Implementation".into(),
                kind: SdlcStageKind::Work,
                models: vec![codex.clone()],
                council: false,
                quorum: CouncilQuorum::Unanimous,
                commands: Vec::new(),
                instructions: "Surgical code changes".into(),
                only_slants: Vec::new(),
                slant_overrides: BTreeMap::from([(
                    "frontend".into(),
                    SlantStageOverride::Override {
                        models: vec![opus.clone()],
                        council: None,
                        quorum: None,
                        commands: Vec::new(),
                        instructions: Some("Preserve design tokens".into()),
                    },
                )]),
                max_iterations: None,
                loop_target: None,
                skip_by_default: false,
            },
            SdlcStage {
                id: "visual-qa".into(),
                name: "Visual QA".into(),
                kind: SdlcStageKind::Review,
                models: vec![gemini.clone()],
                council: false,
                quorum: CouncilQuorum::Unanimous,
                commands: Vec::new(),
                instructions: "Check layout".into(),
                only_slants: vec!["frontend".into()],
                slant_overrides: BTreeMap::new(),
                max_iterations: Some(2),
                loop_target: Some("impl".into()),
                skip_by_default: false,
            },
        ];

        // Roundtrip serialization
        let encoded = serde_json::to_value(&role).unwrap();
        let decoded: TaskRoleSettings = serde_json::from_value(encoded).unwrap();
        assert_eq!(decoded, role);

        // Frontend gets Spec (inherited), Impl (overridden to Opus), and Visual QA (scoped).
        let fe = role.resolve_pipeline_for(&TaskDomain::Frontend, &codex, &[]);
        assert_eq!(fe.len(), 3);
        assert_eq!(fe[0].id, "spec");
        assert_eq!(fe[1].models, vec![opus.clone()]);
        assert_eq!(fe[1].instructions, "Preserve design tokens");
        assert_eq!(fe[2].id, "visual-qa");
        assert_eq!(fe[2].max_iterations, 2);
        assert_eq!(fe[2].loop_target.as_deref(), Some("impl"));

        // Backend gets Spec + Impl (inherited Codex), omits Frontend-only Visual QA.
        let be = role.resolve_pipeline_for(&TaskDomain::Backend, &codex, &[]);
        assert_eq!(be.len(), 2);
        assert_eq!(be[1].models, vec![codex.clone()]);

        // Infra skips Spec, gets Impl only.
        let infra = role.resolve_pipeline_for(&TaskDomain::Infra, &codex, &[]);
        assert_eq!(infra.len(), 1);
        assert_eq!(infra[0].id, "impl");

        role.sdlc_pipeline[1].skip_by_default = true;
        assert_eq!(role.resolve_pipeline_for(&TaskDomain::Backend, &codex, &[]).len(), 1);
        assert_eq!(role.resolve_pipeline_for(&TaskDomain::Frontend, &codex, &[]).len(), 3);
        role.sdlc_pipeline[1].skip_by_default = false;

        // Display names used by proposals still match slant IDs saved by Model Settings.
        role.sdlc_pipeline[2].only_slants.push("design-systems".into());
        role.sdlc_pipeline[0].slant_overrides.insert("design-systems".into(), SlantStageOverride::Skip);
        let design = role.resolve_pipeline_for(&TaskDomain::Custom("Design Systems".into()), &codex, &[]);
        assert_eq!(design.iter().map(|stage| stage.id.as_str()).collect::<Vec<_>>(), ["impl", "visual-qa"]);
    }
}
