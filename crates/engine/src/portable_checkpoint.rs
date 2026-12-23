//! M6 — Portable checkpoint capture, digest verification, and isolated restore.
//!
//! Captures a Git diff patch against a recorded base revision plus SHA-256
//! integrity digest. Restoring verifies both base commit and digest, preserves
//! worktrees on failure, never silently resumes on a mismatched base, and
//! blocks auto-retry when uncertain external effects exist.

use std::path::Path;
use std::process::Command;

use sha2::{Digest, Sha256};
use zeron_proto::multiplayer::{
    EffectStatus, OutstandingEffect, PortableCheckpoint, RestoreOutcome,
};

fn sha256_hex(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    let out = hasher.finalize();
    let mut hex = String::with_capacity(out.len() * 2);
    for b in out {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

fn git_output(repo: &Path, args: &[&str]) -> Result<Vec<u8>, String> {
    let output = Command::new("git")
        .arg("-C")
        .arg(repo)
        .args(args)
        .output()
        .map_err(|e| format!("git invocation failed: {e}"))?;
    if !output.status.success() {
        return Err(String::from_utf8_lossy(&output.stderr).trim().to_owned());
    }
    Ok(output.stdout)
}

pub fn git_head(repo: &Path) -> Result<String, String> {
    let out = git_output(repo, &["rev-parse", "HEAD"])?;
    Ok(String::from_utf8_lossy(&out).trim().to_owned())
}

/// Capture a portable checkpoint patch from a real Git checkout.
#[allow(clippy::too_many_arguments)]
pub fn capture_checkpoint(
    repo: &Path,
    checkpoint_id: &str,
    project_id: &str,
    initiative_id: Option<String>,
    task_id: &str,
    task_version: u32,
    track_id: &str,
    attempt_generation: u64,
    target_ref: &str,
    outstanding_effects: Vec<OutstandingEffect>,
    created_by: &str,
    created_at_ms: i64,
    audience: Vec<String>,
) -> Result<(PortableCheckpoint, Vec<u8>), String> {
    let base_revision = git_head(repo)?;
    let patch_bytes = git_output(repo, &["diff", "--binary", "HEAD"])?;
    let name_bytes = git_output(repo, &["diff", "--name-only", "HEAD"])?;
    let changed_paths: Vec<String> = String::from_utf8_lossy(&name_bytes)
        .lines()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .collect();
    let digest_sha256 = sha256_hex(&patch_bytes);
    let checkpoint = PortableCheckpoint {
        checkpoint_id: checkpoint_id.to_owned(),
        project_id: project_id.to_owned(),
        initiative_id,
        task_id: task_id.to_owned(),
        task_version,
        track_id: track_id.to_owned(),
        attempt_generation,
        base_revision,
        candidate_revision: None,
        target_ref: target_ref.to_owned(),
        digest_sha256,
        artifact_bytes_len: patch_bytes.len() as u64,
        changed_paths,
        check_results: Vec::new(),
        blockers: Vec::new(),
        outstanding_effects,
        next_safe_action: None,
        audience,
        created_by: created_by.to_owned(),
        created_at_ms,
        recoverable: true,
    };
    Ok((checkpoint, patch_bytes))
}

/// Verify base revision, SHA-256 integrity digest, and outstanding external
/// effects before applying a checkpoint patch into `target_worktree`.
/// On any failure the target worktree is left untouched.
pub fn restore_checkpoint(
    checkpoint: &PortableCheckpoint,
    patch_bytes: &[u8],
    target_worktree: &Path,
) -> RestoreOutcome {
    let actual_digest = sha256_hex(patch_bytes);
    let digest_verified = actual_digest.eq_ignore_ascii_case(&checkpoint.digest_sha256);
    if !digest_verified {
        return RestoreOutcome {
            restored: false,
            checkpoint_id: checkpoint.checkpoint_id.clone(),
            worktree_path: None,
            base_verified: false,
            digest_verified: false,
            blocked_effects: Vec::new(),
            reason: Some("digest_mismatch: checkpoint artifact failed SHA-256 verification".into()),
        };
    }

    let head = match git_head(target_worktree) {
        Ok(h) => h,
        Err(e) => {
            return RestoreOutcome {
                restored: false,
                checkpoint_id: checkpoint.checkpoint_id.clone(),
                worktree_path: None,
                base_verified: false,
                digest_verified: true,
                blocked_effects: Vec::new(),
                reason: Some(format!("base_check_failed: {e}")),
            };
        }
    };
    if head != checkpoint.base_revision {
        return RestoreOutcome {
            restored: false,
            checkpoint_id: checkpoint.checkpoint_id.clone(),
            worktree_path: None,
            base_verified: false,
            digest_verified: true,
            blocked_effects: Vec::new(),
            reason: Some(format!(
                "base_mismatch: expected {}, target is {head}; refusing silent resume",
                checkpoint.base_revision
            )),
        };
    }

    let blocked_effects: Vec<String> = checkpoint
        .outstanding_effects
        .iter()
        .filter(|e| e.status == EffectStatus::OutcomeUnknown)
        .map(|e| e.operation_key.clone())
        .collect();
    if !blocked_effects.is_empty() {
        return RestoreOutcome {
            restored: false,
            checkpoint_id: checkpoint.checkpoint_id.clone(),
            worktree_path: None,
            base_verified: true,
            digest_verified: true,
            blocked_effects,
            reason: Some(
                "unreconciled_external_effects: reconcile outcome_unknown effects before resuming"
                    .into(),
            ),
        };
    }

    if !patch_bytes.is_empty() {
        let patch_path = std::env::temp_dir().join(format!(
            "machia-cp-{}-{}.patch",
            checkpoint.checkpoint_id,
            uuid::Uuid::new_v4()
        ));
        if let Err(e) = std::fs::write(&patch_path, patch_bytes) {
            return RestoreOutcome {
                restored: false,
                checkpoint_id: checkpoint.checkpoint_id.clone(),
                worktree_path: None,
                base_verified: true,
                digest_verified: true,
                blocked_effects: Vec::new(),
                reason: Some(format!("patch_write_failed: {e}")),
            };
        }
        let apply = git_output(target_worktree, &["apply", patch_path.to_str().unwrap_or("")]);
        let _ = std::fs::remove_file(&patch_path);
        if let Err(e) = apply {
            return RestoreOutcome {
                restored: false,
                checkpoint_id: checkpoint.checkpoint_id.clone(),
                worktree_path: None,
                base_verified: true,
                digest_verified: true,
                blocked_effects: Vec::new(),
                reason: Some(format!("patch_apply_failed: {e}")),
            };
        }
    }

    RestoreOutcome {
        restored: true,
        checkpoint_id: checkpoint.checkpoint_id.clone(),
        worktree_path: Some(target_worktree.to_string_lossy().into_owned()),
        base_verified: true,
        digest_verified: true,
        blocked_effects: Vec::new(),
        reason: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn init_repo(dir: &Path) {
        git_output(dir, &["init", "-b", "main"]).unwrap();
        git_output(dir, &["config", "user.email", "test@machia.local"]).unwrap();
        git_output(dir, &["config", "user.name", "Test"]).unwrap();
        std::fs::write(dir.join("app.txt"), "v1\n").unwrap();
        git_output(dir, &["add", "app.txt"]).unwrap();
        git_output(dir, &["commit", "-m", "init"]).unwrap();
    }

    #[test]
    fn captures_and_restores_verified_patch_and_rejects_bad_digest_base_or_unknown_effect() {
        let src = tempfile::tempdir().unwrap();
        let dst = tempfile::tempdir().unwrap();
        init_repo(src.path());
        git_output(dst.path(), &["clone", src.path().to_str().unwrap(), "wt"]).unwrap();
        let dst_wt = dst.path().join("wt");

        std::fs::write(src.path().join("app.txt"), "v1\nedit-from-host-a\n").unwrap();
        let (cp, patch) = capture_checkpoint(
            src.path(),
            "cp-1",
            "proj-1",
            None,
            "task-1",
            1,
            "main",
            1,
            "main",
            Vec::new(),
            "user-a",
            1000,
            Vec::new(),
        )
        .unwrap();

        // Corrupt digest fails
        let bad = restore_checkpoint(&cp, b"tampered", &dst_wt);
        assert!(!bad.restored);
        assert!(!bad.digest_verified);

        // Unknown external effect blocks automatic resume
        let mut with_unknown = cp.clone();
        with_unknown.outstanding_effects.push(OutstandingEffect {
            effect_id: "eff-1".into(),
            operation_key: "op-deploy-1".into(),
            description: "deploy staging".into(),
            status: EffectStatus::OutcomeUnknown,
        });
        let blocked = restore_checkpoint(&with_unknown, &patch, &dst_wt);
        assert!(!blocked.restored);
        assert_eq!(blocked.blocked_effects, vec!["op-deploy-1"]);

        // Clean restore succeeds on matching base
        let ok = restore_checkpoint(&cp, &patch, &dst_wt);
        assert!(ok.restored, "{ok:?}");
        assert!(std::fs::read_to_string(dst_wt.join("app.txt")).unwrap().contains("edit-from-host-a"));

        // Diverged base is rejected
        std::fs::write(dst_wt.join("other.txt"), "new\n").unwrap();
        git_output(&dst_wt, &["add", "other.txt"]).unwrap();
        git_output(&dst_wt, &["config", "user.email", "test@machia.local"]).unwrap();
        git_output(&dst_wt, &["config", "user.name", "Test"]).unwrap();
        git_output(&dst_wt, &["commit", "-m", "advance"]).unwrap();
        let mismatched = restore_checkpoint(&cp, &patch, &dst_wt);
        assert!(!mismatched.restored);
        assert!(!mismatched.base_verified);
    }
}
