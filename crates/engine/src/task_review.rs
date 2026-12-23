//! Fresh-context Reviewer agent contract and Council Quorum aggregation.
//!
//! Every reviewer invocation uses a fresh read-only context containing only:
//! - Global Reviewer instructions + Project architecture invariants
//! - Task manifest (`title`, `goal`, `acceptance_criteria`, `architectural_assumptions`)
//! - Bounded git diff + CI result summary
//! - Strict JSON output schema

use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use futures::StreamExt;
use serde::Deserialize;
use zeron_harness::{CancellationToken, RunControls, SteerMessage};
use zeron_proto::{
    AgentEvent, AttemptRun, CiRunResult, CouncilQuorum, DoneStatus, ModelSlot, ProjectRules,
    ProjectTask, ReasoningLevel, ReviewIssue, ReviewIssueSeverity, ReviewVerdict,
    ReviewVerdictKind, RunRequest, SandboxLevel, UserInputAnswer, UserInputQuestion,
};

use crate::EngineError;
use crate::now_ms;
use crate::registry::HarnessRegistry;

const MAX_DIFF_CHARS: usize = 48_000;
const REVIEW_TIMEOUT: Duration = Duration::from_secs(120);

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawReviewOutput {
    verdict: String,
    #[serde(default)]
    summary: String,
    #[serde(default, alias = "blocking_issues")]
    blocking_issues: Vec<RawReviewIssue>,
    #[serde(default, alias = "non_blocking_notes")]
    non_blocking_notes: Vec<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawReviewIssue {
    file: String,
    #[serde(default)]
    line: Option<u32>,
    #[serde(default)]
    severity: Option<String>,
    message: String,
    #[serde(default, alias = "suggested_fix")]
    suggested_fix: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SharedComparisonVerdict {
    #[serde(alias = "recommended_attempt_id")]
    pub recommended_attempt_id: Option<String>,
    #[serde(default)]
    pub summary: String,
    #[serde(default)]
    pub verdicts: Vec<SharedAttemptEntry>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SharedAttemptEntry {
    #[serde(alias = "attempt_id")]
    pub attempt_id: String,
    pub verdict: String,
    #[serde(default)]
    pub summary: String,
}

#[derive(Debug, Clone)]
pub struct CouncilEvaluation {
    pub approved: bool,
    pub verdicts: Vec<ReviewVerdict>,
    pub merged_change_request: String,
}

/// Evaluate a single attempt against one reviewer `ModelSlot` in a fresh context.
pub async fn review_attempt(
    registry: &Arc<HarnessRegistry>,
    slot: &ModelSlot,
    global_instructions: &str,
    rules: &ProjectRules,
    task: &ProjectTask,
    diff_text: &str,
    ci_results: &[CiRunResult],
    iteration: u8,
    worktree_dir: &Path,
) -> Result<ReviewVerdict, EngineError> {
    let prompt = build_single_review_prompt(
        global_instructions,
        rules,
        task,
        diff_text,
        ci_results,
    );
    let raw = run_ephemeral_prompt(registry, slot, &prompt, worktree_dir).await?;
    Ok(parse_review_verdict(slot, &raw, iteration))
}

/// Evaluate N parallel implementations with a single shared comparison reviewer.
pub async fn review_multi_attempts(
    registry: &Arc<HarnessRegistry>,
    slot: &ModelSlot,
    global_instructions: &str,
    rules: &ProjectRules,
    task: &ProjectTask,
    attempts_with_diffs: &[(&AttemptRun, String)],
    worktree_dir: &Path,
) -> Result<SharedComparisonVerdict, EngineError> {
    let prompt = build_comparison_review_prompt(
        global_instructions,
        rules,
        task,
        attempts_with_diffs,
    );
    let raw = run_ephemeral_prompt(registry, slot, &prompt, worktree_dir).await?;
    Ok(parse_shared_comparison(&raw, attempts_with_diffs))
}

/// Aggregate council verdicts under `quorum` and deduplicate blocking issues.
pub fn aggregate_council(verdicts: Vec<ReviewVerdict>, quorum: CouncilQuorum) -> CouncilEvaluation {
    let total = verdicts.len();
    let approvals = verdicts
        .iter()
        .filter(|v| v.verdict == ReviewVerdictKind::Approve)
        .count();

    let approved = match quorum {
        CouncilQuorum::Unanimous => total > 0 && approvals == total,
        CouncilQuorum::Majority => total > 0 && approvals * 2 > total,
        CouncilQuorum::AnyApprove => approvals > 0,
    };

    let mut packet = Vec::new();
    for v in &verdicts {
        if v.verdict == ReviewVerdictKind::RequestChanges || !v.blocking_issues.is_empty() {
            packet.push(format!(
                "Reviewer ({:?} {}): {}",
                v.reviewer.harness, v.reviewer.model, v.summary
            ));
            for issue in &v.blocking_issues {
                let loc = match issue.line {
                    Some(line) => format!("{}:{line}", issue.file),
                    None => issue.file.clone(),
                };
                let fix = issue
                    .suggested_fix
                    .as_deref()
                    .map(|f| format!(" Suggested fix: {f}"))
                    .unwrap_or_default();
                packet.push(format!(
                    "- [{:?}] {loc}: {}{fix}",
                    issue.severity, issue.message
                ));
            }
        }
    }

    CouncilEvaluation {
        approved,
        verdicts,
        merged_change_request: packet.join("\n"),
    }
}

pub fn build_single_review_prompt(
    global_instructions: &str,
    rules: &ProjectRules,
    task: &ProjectTask,
    diff_text: &str,
    ci_results: &[CiRunResult],
) -> String {
    let bounded_diff = truncate_chars(diff_text, MAX_DIFF_CHARS);
    let ci_summary = format_ci_summary(ci_results);
    let invariants = if rules.architecture_invariants.trim().is_empty() {
        "None specified."
    } else {
        rules.architecture_invariants.trim()
    };

    format!(
        "You are an independent code reviewer evaluating one task implementation.\n\
         \n\
         ## Global Reviewer Instructions\n{global_instructions}\n\
         \n\
         ## Project Architecture & Invariants\n{invariants}\n\
         \n\
         ## Task Specification\n\
         Title: {title}\n\
         Domain: {domain}\n\
         Goal: {goal}\n\
         Acceptance Criteria:\n{criteria}\n\
         Architectural Assumptions:\n{assumptions}\n\
         \n\
         ## Deterministic CI Results\n{ci_summary}\n\
         \n\
         ## Git Diff\n```diff\n{bounded_diff}\n```\n\
         \n\
         Respond with ONLY valid JSON matching this schema (no prose outside JSON):\n\
         {{\n\
           \"verdict\": \"approve\" | \"request_changes\",\n\
           \"summary\": \"concise summary\",\n\
           \"blocking_issues\": [\n\
             {{ \"file\": \"path\", \"line\": 42, \"severity\": \"bug|spec|security|architecture\", \"message\": \"...\", \"suggested_fix\": \"...\" }}\n\
           ],\n\
           \"non_blocking_notes\": []\n\
         }}",
        title = task.title,
        domain = task.domain.display_label(),
        goal = task.goal,
        criteria = bullet_list(&task.acceptance_criteria),
        assumptions = bullet_list(&task.architectural_assumptions),
    )
}

fn build_comparison_review_prompt(
    global_instructions: &str,
    rules: &ProjectRules,
    task: &ProjectTask,
    attempts_with_diffs: &[(&AttemptRun, String)],
) -> String {
    let mut blocks = Vec::new();
    let per_attempt_cap = (MAX_DIFF_CHARS / attempts_with_diffs.len().max(1)).max(4000);
    for (attempt, diff) in attempts_with_diffs {
        let ci = format_ci_summary(&attempt.ci_results);
        let bounded = truncate_chars(diff, per_attempt_cap);
        blocks.push(format!(
            "### Attempt `{id}` ({label}, harness={harness:?}, model={model})\n\
             CI:\n{ci}\n\
             Diff:\n```diff\n{bounded}\n```",
            id = attempt.id,
            label = attempt.label,
            harness = attempt.implementer.harness,
            model = attempt.implementer.model,
        ));
    }

    format!(
        "You are a shared reviewer comparing multiple independent implementations of the same task.\n\
         \n\
         ## Global Reviewer Instructions\n{global_instructions}\n\
         \n\
         ## Project Architecture & Invariants\n{invariants}\n\
         \n\
         ## Task Specification\n\
         Title: {title}\n\
         Goal: {goal}\n\
         Acceptance Criteria:\n{criteria}\n\
         \n\
         ## Candidate Implementations\n{candidates}\n\
         \n\
         Respond with ONLY valid JSON matching this schema:\n\
         {{\n\
           \"summary\": \"neutral objective comparison of each candidate's findings, tradeoffs, and verification results without recommending a winner\",\n\
           \"verdicts\": [\n\
             {{ \"attemptId\": \"<id>\", \"verdict\": \"approve|request_changes\", \"summary\": \"...\" }}\n\
           ]\n\
         }}",
        invariants = if rules.architecture_invariants.trim().is_empty() {
            "None specified."
        } else {
            rules.architecture_invariants.trim()
        },
        title = task.title,
        goal = task.goal,
        criteria = bullet_list(&task.acceptance_criteria),
        candidates = blocks.join("\n\n"),
    )
}

pub fn parse_review_verdict(slot: &ModelSlot, raw: &str, iteration: u8) -> ReviewVerdict {
    let extracted = extract_json_object(raw);
    match extracted.and_then(|json_str| serde_json::from_str::<RawReviewOutput>(&json_str).ok()) {
        Some(parsed) => {
            let verdict = match parsed.verdict.trim().to_ascii_lowercase().as_str() {
                "approve" | "approved" => ReviewVerdictKind::Approve,
                _ => ReviewVerdictKind::RequestChanges,
            };
            let blocking_issues = parsed
                .blocking_issues
                .into_iter()
                .map(|issue| ReviewIssue {
                    file: issue.file,
                    line: issue.line,
                    severity: match issue
                        .severity
                        .as_deref()
                        .unwrap_or("bug")
                        .to_ascii_lowercase()
                        .as_str()
                    {
                        "spec" => ReviewIssueSeverity::Spec,
                        "security" => ReviewIssueSeverity::Security,
                        "architecture" => ReviewIssueSeverity::Architecture,
                        _ => ReviewIssueSeverity::Bug,
                    },
                    message: issue.message,
                    suggested_fix: issue.suggested_fix,
                })
                .collect();
            ReviewVerdict {
                reviewer: slot.clone(),
                verdict,
                summary: parsed.summary,
                blocking_issues,
                non_blocking_notes: parsed.non_blocking_notes,
                iteration,
                created_at: now_ms(),
            }
        }
        None => ReviewVerdict {
            reviewer: slot.clone(),
            verdict: ReviewVerdictKind::RequestChanges,
            summary: format!("Reviewer returned unstructured output: {}", truncate_chars(raw.trim(), 400)),
            blocking_issues: Vec::new(),
            non_blocking_notes: Vec::new(),
            iteration,
            created_at: now_ms(),
        },
    }
}

fn parse_shared_comparison(
    raw: &str,
    _attempts: &[(&AttemptRun, String)],
) -> SharedComparisonVerdict {
    if let Some(json_str) = extract_json_object(raw)
        && let Ok(mut parsed) = serde_json::from_str::<SharedComparisonVerdict>(&json_str)
    {
        parsed.recommended_attempt_id = None;
        return parsed;
    }
    SharedComparisonVerdict {
        recommended_attempt_id: None,
        summary: truncate_chars(raw.trim(), 600),
        verdicts: Vec::new(),
    }
}

pub async fn run_ephemeral_prompt(
    registry: &Arc<HarnessRegistry>,
    slot: &ModelSlot,
    prompt: &str,
    cwd: &Path,
) -> Result<String, EngineError> {
    let harness = registry.resolve(slot.harness)?;
    let execution_lease = Arc::new(registry.execution_lease(slot.harness).await);
    let mut request = RunRequest {
        mcp: None,
        prompt: prompt.to_owned(),
        harness: Some(slot.harness),
        model: (!slot.model.trim().is_empty()).then(|| slot.model.clone()),
        reasoning: slot
            .effort
            .as_deref()
            .and_then(parse_reasoning)
            .or(Some(ReasoningLevel::Medium)),
        model_options: serde_json::Map::new(),
        cwd: cwd.to_string_lossy().into_owned(),
        sandbox: SandboxLevel::ReadOnly,
        auto_approve: false,
        access: Default::default(),
        plan: false,
        code_mode: false,
        zeron_mcp_only: false,
        attachments: Vec::new(),
        resume: None,
        worktree: None,
        env: Default::default(),
        extra_mcp: Vec::new(),
    };
    registry
        .prepare_run(slot.harness, None, &mut request)
        .await
        .map_err(EngineError::Other)?;

    let (_steer_tx, steer_rx) = tokio::sync::mpsc::channel::<SteerMessage>(1);
    let interrupt = CancellationToken::new();
    let _cancel = interrupt.clone().drop_guard();
    let controls = RunControls {
        realtime: None,
        execution_lease: Some(execution_lease),
        request_input: Box::new(|_q: Vec<UserInputQuestion>| {
            let (tx, rx) = tokio::sync::oneshot::channel::<Vec<UserInputAnswer>>();
            let _ = tx.send(Vec::new());
            rx
        }),
        steering: steer_rx,
        interrupt,
        turn: Default::default(),
    };

    let mut stream = harness.run_title(request, controls).await?;
    let collect = async {
        let mut out = String::new();
        while let Some(ev) = stream.next().await {
            match ev? {
                AgentEvent::TextDelta { text } => out.push_str(&text),
                AgentEvent::Error { message } => {
                    return Err(EngineError::Other(format!("reviewer error: {message}")));
                }
                AgentEvent::Done { status, error, .. } => {
                    if status == DoneStatus::Completed {
                        return Ok(out);
                    }
                    return Err(EngineError::Other(format!(
                        "reviewer ended {status:?}: {}",
                        error.unwrap_or_default()
                    )));
                }
                _ => {}
            }
        }
        Ok(out)
    };
    tokio::time::timeout(REVIEW_TIMEOUT, collect)
        .await
        .map_err(|_| EngineError::Other("reviewer timed out".into()))?
}

pub fn extract_json_object(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.starts_with('{') && trimmed.ends_with('}') {
        return Some(trimmed.to_owned());
    }
    let start = trimmed.find('{')?;
    let end = trimmed.rfind('}')?;
    (end >= start).then(|| trimmed[start..=end].to_owned())
}

pub(crate) fn parse_reasoning(raw: &str) -> Option<ReasoningLevel> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "minimal" => Some(ReasoningLevel::Minimal),
        "low" => Some(ReasoningLevel::Low),
        "medium" => Some(ReasoningLevel::Medium),
        "high" => Some(ReasoningLevel::High),
        "xhigh" => Some(ReasoningLevel::XHigh),
        "max" => Some(ReasoningLevel::Max),
        _ => None,
    }
}

fn bullet_list(items: &[String]) -> String {
    if items.is_empty() {
        return "- (none)".to_owned();
    }
    items
        .iter()
        .map(|i| format!("- {i}"))
        .collect::<Vec<_>>()
        .join("\n")
}

fn format_ci_summary(results: &[CiRunResult]) -> String {
    if results.is_empty() {
        return "No CI commands configured.".to_owned();
    }
    results
        .iter()
        .map(|r| {
            format!(
                "- `{}`: {} (exit {:?})",
                r.command,
                if r.passed { "PASSED" } else { "FAILED" },
                r.exit_code
            )
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn truncate_chars(s: &str, max_chars: usize) -> String {
    let count = s.chars().count();
    if count <= max_chars {
        return s.to_owned();
    }
    let truncated: String = s.chars().take(max_chars).collect();
    format!("{truncated}\n... [truncated]")
}

#[cfg(test)]
mod tests {
    use super::*;
    use zeron_proto::HarnessId;

    fn slot(harness: HarnessId, model: &str) -> ModelSlot {
        ModelSlot {
            harness,
            model: model.into(),
            effort: None,
            fast: None,
            device_target: None,
        }
    }

    #[test]
    fn parses_fenced_review_verdict_json() {
        let s = slot(HarnessId::ClaudeCode, "claude-sonnet-4-6");
        let raw = "```json\n{\"verdict\":\"request_changes\",\"summary\":\"Null check missing\",\"blocking_issues\":[{\"file\":\"src/api.rs\",\"line\":42,\"severity\":\"bug\",\"message\":\"Unchecked unwrap\",\"suggested_fix\":\"Use ?\"}],\"non_blocking_notes\":[]}\n```";
        let verdict = parse_review_verdict(&s, raw, 1);
        assert_eq!(verdict.verdict, ReviewVerdictKind::RequestChanges);
        assert_eq!(verdict.blocking_issues.len(), 1);
        assert_eq!(verdict.blocking_issues[0].file, "src/api.rs");
        assert_eq!(verdict.blocking_issues[0].line, Some(42));
    }

    #[test]
    fn council_quorum_modes_work_as_specified() {
        let approve = ReviewVerdict {
            reviewer: slot(HarnessId::ClaudeCode, "sonnet"),
            verdict: ReviewVerdictKind::Approve,
            summary: "LGTM".into(),
            blocking_issues: Vec::new(),
            non_blocking_notes: Vec::new(),
            iteration: 1,
            created_at: 1,
        };
        let reject = ReviewVerdict {
            reviewer: slot(HarnessId::Grok, "grok-4.7"),
            verdict: ReviewVerdictKind::RequestChanges,
            summary: "Missing test".into(),
            blocking_issues: vec![ReviewIssue {
                file: "tests/a.rs".into(),
                line: None,
                severity: ReviewIssueSeverity::Spec,
                message: "Add test".into(),
                suggested_fix: None,
            }],
            non_blocking_notes: Vec::new(),
            iteration: 1,
            created_at: 1,
        };

        let mixed = vec![approve.clone(), reject.clone()];
        assert!(!aggregate_council(mixed.clone(), CouncilQuorum::Unanimous).approved);
        assert!(!aggregate_council(mixed.clone(), CouncilQuorum::Majority).approved);
        assert!(aggregate_council(mixed, CouncilQuorum::AnyApprove).approved);

        let majority = vec![approve.clone(), approve, reject];
        assert!(aggregate_council(majority, CouncilQuorum::Majority).approved);
    }

    #[test]
    fn shared_comparison_stays_neutral_without_recommendation() {
        let raw = r#"{"recommendedAttemptId":"att-1","summary":"A is smaller; B adds caching.","verdicts":[]}"#;
        let parsed = parse_shared_comparison(raw, &[]);
        assert_eq!(parsed.recommended_attempt_id, None);
        assert_eq!(parsed.summary, "A is smaller; B adds caching.");

        let fallback = parse_shared_comparison("Plain text comparison", &[]);
        assert_eq!(fallback.recommended_attempt_id, None);
        assert_eq!(fallback.summary, "Plain text comparison");
    }
}
