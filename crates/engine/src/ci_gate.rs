//! Deterministic CI / verification gate for project task attempts.
//!
//! Runs configured build/test/lint commands inside an attempt's isolated
//! worktree. A non-zero exit code blocks transition to `InReview` and prevents
//! downstream `blockedBy` tasks from unblocking.

use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use tokio::process::Command;
use zeron_proto::CiRunResult;

use crate::now_ms;

const MAX_TAIL_BYTES: usize = 8 * 1024;
const COMMAND_TIMEOUT: Duration = Duration::from_secs(300);

#[derive(Debug, Clone)]
pub struct CiGateOutcome {
    pub all_passed: bool,
    pub results: Vec<CiRunResult>,
    pub failure_summary: String,
}

/// Run all verification commands sequentially in `worktree_dir`.
/// Empty `commands` trivially passes (no gate configured).
pub async fn run_ci_gate(worktree_dir: &Path, commands: &[String]) -> CiGateOutcome {
    if commands.is_empty() {
        return CiGateOutcome {
            all_passed: true,
            results: Vec::new(),
            failure_summary: String::new(),
        };
    }

    let mut results = Vec::with_capacity(commands.len());
    let mut all_passed = true;
    let mut summary_lines = Vec::new();

    for cmd in commands {
        let trimmed = cmd.trim();
        if trimmed.is_empty() {
            all_passed = false;
            summary_lines.push("Required check has an empty command.".to_owned());
            break;
        }
        let res = run_one_command(worktree_dir, trimmed).await;
        if !res.passed {
            all_passed = false;
            summary_lines.push(format!(
                "Command `{}` failed (exit {:?}):\n{}\n{}",
                res.command,
                res.exit_code,
                res.stderr_tail.trim(),
                res.stdout_tail.trim()
            ));
        }
        results.push(res);
        if !all_passed {
            // Stop at first failing deterministic check so the implementer gets crisp feedback.
            break;
        }
    }

    CiGateOutcome {
        all_passed,
        results,
        failure_summary: summary_lines.join("\n\n"),
    }
}

async fn run_one_command(cwd: &Path, command: &str) -> CiRunResult {
    let ran_at = now_ms();
    let mut proc = if cfg!(windows) {
        let mut c = Command::new("cmd");
        c.args(["/C", command]);
        c
    } else {
        let mut c = Command::new("sh");
        c.args(["-c", command]);
        c
    };
    proc.current_dir(cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    let child = match proc.spawn() {
        Ok(child) => child,
        Err(err) => {
            return CiRunResult {
                passed: false,
                command: command.to_owned(),
                exit_code: None,
                stdout_tail: String::new(),
                stderr_tail: format!("failed to spawn command: {err}"),
                ran_at,
            };
        }
    };

    match tokio::time::timeout(COMMAND_TIMEOUT, child.wait_with_output()).await {
        Ok(Ok(out)) => {
            let stdout_tail = tail_utf8(&out.stdout, MAX_TAIL_BYTES);
            let stderr_tail = tail_utf8(&out.stderr, MAX_TAIL_BYTES);
            let code = out.status.code();
            CiRunResult {
                passed: out.status.success(),
                command: command.to_owned(),
                exit_code: code,
                stdout_tail,
                stderr_tail,
                ran_at,
            }
        }
        Ok(Err(err)) => CiRunResult {
            passed: false,
            command: command.to_owned(),
            exit_code: None,
            stdout_tail: String::new(),
            stderr_tail: format!("command wait failed: {err}"),
            ran_at,
        },
        Err(_) => CiRunResult {
            passed: false,
            command: command.to_owned(),
            exit_code: None,
            stdout_tail: String::new(),
            stderr_tail: format!("command timed out after {}s", COMMAND_TIMEOUT.as_secs()),
            ran_at,
        },
    }
}

fn tail_utf8(bytes: &[u8], max_bytes: usize) -> String {
    let slice = if bytes.len() > max_bytes {
        &bytes[bytes.len() - max_bytes..]
    } else {
        bytes
    };
    String::from_utf8_lossy(slice).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn ci_gate_runs_passing_and_failing_commands() {
        assert!(!run_ci_gate(Path::new("."), &[" ".into()]).await.all_passed);
        let dir = tempfile::tempdir().unwrap();
        let pass = run_ci_gate(dir.path(), &["echo hello".to_owned()]).await;
        assert!(pass.all_passed);
        assert_eq!(pass.results.len(), 1);
        assert!(pass.results[0].stdout_tail.contains("hello"));

        let fail_cmd = if cfg!(windows) {
            "exit /B 2".to_owned()
        } else {
            "exit 2".to_owned()
        };
        let fail = run_ci_gate(dir.path(), &[fail_cmd, "echo never".to_owned()]).await;
        assert!(!fail.all_passed);
        assert_eq!(fail.results.len(), 1);
        assert_eq!(fail.results[0].exit_code, Some(2));
    }
}
