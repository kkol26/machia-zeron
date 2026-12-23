//! Typed wire contracts for multiplayer waves M2.5 through M8.
//!
//! All records are additive and opt-in. Local-only projects continue to run
//! without attaching to a ProjectRoom or populating these records.

use serde::{Deserialize, Serialize};

// ---------------------------------------------------------------------------
// M2.5 · Live editing awareness
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ScopeMode {
    #[default]
    Shared,
    Bakeoff,
    Prototype,
    Incognito,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ScopeKind {
    #[default]
    Write,
    Read,
    Rename,
    Delete,
    Directory,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ScopeAttribution {
    Chat,
    Task,
    External,
    #[default]
    Unknown,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EditScope {
    pub scope_id: String,
    pub project_id: String,
    pub repository: String,
    pub target_ref: String,
    pub base_revision: String,
    /// Opaque workspace identifier — never an absolute filesystem path.
    pub workspace_id: String,
    pub actor_id: String,
    pub session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub track_id: Option<String>,
    #[serde(default)]
    pub mode: ScopeMode,
    #[serde(default)]
    pub kind: ScopeKind,
    #[serde(default)]
    pub attribution: ScopeAttribution,
    /// Normalised repo-relative POSIX path (no leading slash, no `..`).
    pub path: String,
    /// True when the worktree is verified isolated from the peer's checkout.
    #[serde(default)]
    pub isolated_worktree: bool,
    pub generation: u64,
    pub updated_at_ms: i64,
    pub expires_at_ms: i64,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ScopeCollisionKind {
    /// Two shared writers overlap on the same path or directory scope.
    WarnBoth,
    /// Same bakeoff group, distinct tracks, and verified isolated worktrees.
    AllowedIsolatedBakeoff,
    /// Prototype receives local target drift notice without claiming scope.
    PrototypeDrift,
    /// Disjoint paths or distinct targets — continue unimpeded.
    Disjoint,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScopeCollision {
    pub kind: ScopeCollisionKind,
    pub path: String,
    pub peer_scope_id: String,
    pub peer_actor_id: String,
    pub peer_session_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_task_id: Option<String>,
    pub reason: String,
    pub suggested_actions: Vec<String>,
    pub stale: bool,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DriftNotice {
    pub project_id: String,
    pub repository: String,
    pub target_ref: String,
    pub local_base_revision: String,
    pub remote_head_revision: String,
    pub changed_paths: Vec<String>,
    pub detected_at_ms: i64,
}

// ---------------------------------------------------------------------------
// M3 · Persistent initiatives & versioned decisions
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum InitiativeStatus {
    #[default]
    Active,
    Paused,
    Completed,
    Archived,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InitiativeRecord {
    pub initiative_id: String,
    pub project_id: String,
    pub title: String,
    pub objective: String,
    pub creator: String,
    pub plan_version: u32,
    #[serde(default)]
    pub status: InitiativeStatus,
    #[serde(default)]
    pub requirements: Vec<String>,
    #[serde(default)]
    pub constraints: Vec<String>,
    #[serde(default)]
    pub success_criteria: Vec<String>,
    #[serde(default)]
    pub unresolved_questions: Vec<String>,
    #[serde(default)]
    pub next_actions: Vec<String>,
    #[serde(default)]
    pub task_ids: Vec<String>,
    #[serde(default)]
    pub decision_ids: Vec<String>,
    #[serde(default)]
    pub audience: Vec<String>,
    pub updated_at_ms: i64,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DecisionStatus {
    #[default]
    Proposed,
    Accepted,
    Superseded,
    Conflicting,
    Stale,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AnchorState {
    #[default]
    Valid,
    Renamed,
    Deleted,
    RevisionChanged,
    Unknown,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DecisionVote {
    pub actor_id: String,
    pub decision_version: u32,
    pub approve: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rationale: Option<String>,
    pub voted_at_ms: i64,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DecisionRecord {
    pub decision_id: String,
    pub project_id: String,
    pub version: u32,
    pub title: String,
    pub rationale: String,
    #[serde(default)]
    pub rejected_alternatives: Vec<String>,
    /// Empty audience means all authorised project members with boardRead.
    #[serde(default)]
    pub audience: Vec<String>,
    #[serde(default)]
    pub required_approvers: Vec<String>,
    #[serde(default)]
    pub votes: Vec<DecisionVote>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub initiative_id: Option<String>,
    #[serde(default)]
    pub paths: Vec<String>,
    #[serde(default)]
    pub symbols: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub anchor_revision: Option<String>,
    #[serde(default)]
    pub anchor_state: AnchorState,
    #[serde(default)]
    pub evidence: Vec<String>,
    #[serde(default)]
    pub status: DecisionStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub superseded_by: Option<String>,
    pub author: String,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
}

impl DecisionRecord {
    /// Active guidance excludes stale, superseded, and conflicting decisions.
    pub fn is_active_guidance(&self) -> bool {
        self.status == DecisionStatus::Accepted
            && self.superseded_by.is_none()
            && self.anchor_state == AnchorState::Valid
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DecisionConflict {
    pub decision_id: String,
    pub version: u32,
    pub approving_actors: Vec<String>,
    pub rejecting_actors: Vec<String>,
    pub reason: String,
}

// ---------------------------------------------------------------------------
// M4 · Context briefing & paginated read-only queries
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BriefingConfig {
    /// Combined token budget ceiling (approximate: 1 token ~= 4 chars).
    pub max_tokens: usize,
    #[serde(default)]
    pub include_stale_warnings: bool,
}

impl Default for BriefingConfig {
    fn default() -> Self {
        Self {
            max_tokens: 1500,
            include_stale_warnings: true,
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum BriefingSourceKind {
    ActiveScope,
    Decision,
    SymbolChange,
    Dependency,
    Integration,
    Initiative,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BriefingItem {
    pub kind: BriefingSourceKind,
    pub source_id: String,
    pub source_link: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub author: Option<String>,
    pub summary: String,
    pub score: u32,
    pub estimated_tokens: usize,
    pub fresh: bool,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TurnBriefing {
    pub project_id: String,
    pub rendered: String,
    pub estimated_tokens: usize,
    pub max_tokens: usize,
    pub truncated: bool,
    pub omitted_count: usize,
    pub items: Vec<BriefingItem>,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ContextQueryStatus {
    #[default]
    Available,
    Unavailable,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ContextQueryPage<T> {
    pub status: ContextQueryStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    pub items: Vec<T>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
    pub total: usize,
}

impl<T> ContextQueryPage<T> {
    pub fn unavailable(reason: impl Into<String>) -> Self {
        Self {
            status: ContextQueryStatus::Unavailable,
            reason: Some(reason.into()),
            items: Vec::new(),
            next_cursor: None,
            total: 0,
        }
    }
}

// ---------------------------------------------------------------------------
// M5 · Authorise execution (fenced grants outside CRDT)
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum FundingKind {
    #[default]
    Personal,
    Delegated,
    Sponsored,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GrantFunding {
    pub kind: FundingKind,
    pub account_owner: String,
    pub provider: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub budget_ceiling_units: Option<u64>,
    #[serde(default)]
    pub spent_units: u64,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum GrantStatus {
    #[default]
    Active,
    Released,
    Expired,
    Revoked,
    Settled,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExecutionGrant {
    pub grant_id: String,
    pub project_id: String,
    pub task_id: String,
    pub track_id: String,
    pub task_version: u32,
    pub actor_id: String,
    pub device_id: String,
    pub funding: GrantFunding,
    pub fence: u64,
    pub membership_revision: u64,
    #[serde(default)]
    pub status: GrantStatus,
    pub issued_at_ms: i64,
    pub expires_at_ms: i64,
}

// ---------------------------------------------------------------------------
// M6 · Portable checkpoints & takeover
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum EffectStatus {
    #[default]
    Requested,
    Started,
    Confirmed,
    Failed,
    OutcomeUnknown,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OutstandingEffect {
    pub effect_id: String,
    pub operation_key: String,
    pub description: String,
    pub status: EffectStatus,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PortableCheckpoint {
    pub checkpoint_id: String,
    pub project_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub initiative_id: Option<String>,
    pub task_id: String,
    pub task_version: u32,
    pub track_id: String,
    pub attempt_generation: u64,
    pub base_revision: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub candidate_revision: Option<String>,
    pub target_ref: String,
    /// Hex-encoded SHA-256 of the patch/artifact bytes.
    pub digest_sha256: String,
    pub artifact_bytes_len: u64,
    #[serde(default)]
    pub changed_paths: Vec<String>,
    #[serde(default)]
    pub check_results: Vec<String>,
    #[serde(default)]
    pub blockers: Vec<String>,
    #[serde(default)]
    pub outstanding_effects: Vec<OutstandingEffect>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_safe_action: Option<String>,
    #[serde(default)]
    pub audience: Vec<String>,
    pub created_by: String,
    pub created_at_ms: i64,
    pub recoverable: bool,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RestoreOutcome {
    pub restored: bool,
    pub checkpoint_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worktree_path: Option<String>,
    pub base_verified: bool,
    pub digest_verified: bool,
    pub blocked_effects: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

// ---------------------------------------------------------------------------
// M7 · Symbol intelligence & changing contracts
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SymbolKind {
    #[default]
    Function,
    Method,
    Struct,
    Enum,
    Trait,
    Interface,
    Type,
    Class,
    Const,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SymbolVisibility {
    Public,
    Internal,
    #[default]
    Private,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SymbolConfidence {
    #[default]
    Exact,
    Heuristic,
    FileOnly,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SymbolChangeKind {
    Added,
    Removed,
    SignatureChanged,
    VisibilityChanged,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SymbolSignature {
    pub qualified_name: String,
    pub name: String,
    pub path: String,
    pub kind: SymbolKind,
    pub visibility: SymbolVisibility,
    pub signature_text: String,
    pub signature_hash: String,
    pub line: u32,
    pub language: String,
    pub confidence: SymbolConfidence,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SymbolDelta {
    pub delta_id: String,
    pub project_id: String,
    pub repository: String,
    pub target_ref: String,
    pub base_revision: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub track_id: Option<String>,
    #[serde(default)]
    pub audience: Vec<String>,
    pub path: String,
    pub qualified_name: String,
    pub change_kind: SymbolChangeKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub signature_hash_before: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub signature_hash_after: Option<String>,
    pub visibility: SymbolVisibility,
    pub confidence: SymbolConfidence,
    pub generation: u64,
    pub updated_at_ms: i64,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ContractWarning {
    pub caller_path: String,
    pub caller_line: u32,
    pub qualified_name: String,
    pub change_kind: SymbolChangeKind,
    pub source_path: String,
    pub confidence: SymbolConfidence,
    pub message: String,
}

// ---------------------------------------------------------------------------
// M8 · Delivery recovery & target reconciliation
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DeliveryStatus {
    #[default]
    Pending,
    Verifying,
    Verified,
    Disputed,
    Rejected,
    Unconfirmed,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeliveryReceipt {
    pub operation_key: String,
    pub project_id: String,
    pub repository: String,
    pub target_ref: String,
    pub task_id: String,
    pub track_id: String,
    pub grant_fence: u64,
    pub previous_revision: String,
    pub candidate_revision: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resulting_revision: Option<String>,
    pub actor_id: String,
    pub device_id: String,
    pub status: DeliveryStatus,
    #[serde(default)]
    pub verification_evidence: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dispute_reason: Option<String>,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DependentRelease {
    pub prerequisite_task_id: String,
    pub dependent_task_id: String,
    pub verified_revision: String,
    pub released_at_ms: i64,
    pub already_released: bool,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReconcileOutcome {
    pub operation_key: String,
    pub status: DeliveryStatus,
    pub target_contains_revision: bool,
    pub duplicate_ack_recovered: bool,
    pub settled_scopes_retired: usize,
    pub settled_deltas_retired: usize,
    pub released_dependents: Vec<DependentRelease>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}
