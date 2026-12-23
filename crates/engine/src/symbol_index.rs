//! M7 — Local SQLite symbol index, incremental refresh, and contract warnings.
//!
//! Keeps the full symbol graph strictly local, tracks minimal shareable deltas
//! per audience & isolated track, suppresses all publishing in incognito mode,
//! avoids false warnings on unrelated same-name symbols, and queues mid-turn
//! warnings for safe boundaries.

use std::path::Path;
use std::sync::Mutex;

use rusqlite::{Connection, params};
use zeron_proto::multiplayer::{
    ContractWarning, ScopeMode, SymbolChangeKind, SymbolConfidence, SymbolDelta, SymbolKind,
    SymbolSignature, SymbolVisibility,
};
use zeron_syntax::symbols::{
    ExtractedReference, ExtractedSymbol, SymbolChangeKind as SyntaxChangeKind,
    SymbolConfidence as SyntaxConfidence, SymbolKind as SyntaxKind,
    SymbolVisibility as SyntaxVisibility, diff_symbols, extract_file,
};

fn err(e: impl std::fmt::Display) -> String {
    e.to_string()
}

fn map_kind(k: SyntaxKind) -> SymbolKind {
    match k {
        SyntaxKind::Function => SymbolKind::Function,
        SyntaxKind::Method => SymbolKind::Method,
        SyntaxKind::Struct => SymbolKind::Struct,
        SyntaxKind::Enum => SymbolKind::Enum,
        SyntaxKind::Trait => SymbolKind::Trait,
        SyntaxKind::Interface => SymbolKind::Interface,
        SyntaxKind::Type => SymbolKind::Type,
        SyntaxKind::Class => SymbolKind::Class,
        SyntaxKind::Const => SymbolKind::Const,
    }
}

fn map_vis(v: SyntaxVisibility) -> SymbolVisibility {
    match v {
        SyntaxVisibility::Public => SymbolVisibility::Public,
        SyntaxVisibility::Internal => SymbolVisibility::Internal,
        SyntaxVisibility::Private => SymbolVisibility::Private,
    }
}

fn map_conf(c: SyntaxConfidence) -> SymbolConfidence {
    match c {
        SyntaxConfidence::Exact => SymbolConfidence::Exact,
        SyntaxConfidence::Heuristic => SymbolConfidence::Heuristic,
        SyntaxConfidence::FileOnly => SymbolConfidence::FileOnly,
    }
}

fn map_change(c: SyntaxChangeKind) -> SymbolChangeKind {
    match c {
        SyntaxChangeKind::Added => SymbolChangeKind::Added,
        SyntaxChangeKind::Removed => SymbolChangeKind::Removed,
        SyntaxChangeKind::SignatureChanged => SymbolChangeKind::SignatureChanged,
        SyntaxChangeKind::VisibilityChanged => SymbolChangeKind::VisibilityChanged,
    }
}

fn to_proto_symbol(s: &ExtractedSymbol) -> SymbolSignature {
    SymbolSignature {
        qualified_name: s.qualified_name.clone(),
        name: s.name.clone(),
        path: s.path.clone(),
        kind: map_kind(s.kind),
        visibility: map_vis(s.visibility),
        signature_text: s.signature_text.clone(),
        signature_hash: s.signature_hash.clone(),
        line: s.line,
        language: s.language.clone(),
        confidence: map_conf(s.confidence),
    }
}

pub struct SymbolIndex {
    db: Mutex<Connection>,
}

impl SymbolIndex {
    pub fn open(path: &Path) -> Result<Self, String> {
        let conn = Connection::open(path).map_err(err)?;
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS local_symbols (
                path TEXT NOT NULL,
                qualified_name TEXT NOT NULL,
                symbol_json TEXT NOT NULL,
                PRIMARY KEY (path, qualified_name)
            );
            CREATE TABLE IF NOT EXISTS local_refs (
                path TEXT NOT NULL,
                name TEXT NOT NULL,
                qualifier TEXT,
                line INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS symbol_deltas (
                delta_id TEXT PRIMARY KEY,
                repository TEXT NOT NULL,
                target_ref TEXT NOT NULL,
                track_id TEXT,
                path TEXT NOT NULL,
                delta_json TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS queued_warnings (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                turn_id TEXT NOT NULL,
                warning_json TEXT NOT NULL
            );",
        )
        .map_err(err)?;
        Ok(Self {
            db: Mutex::new(conn),
        })
    }

    fn load_symbols_for_path(db: &Connection, path: &str) -> Result<Vec<ExtractedSymbol>, String> {
        let mut stmt = db
            .prepare("SELECT symbol_json FROM local_symbols WHERE path = ?1")
            .map_err(err)?;
        let rows = stmt
            .query_map(params![path], |r| r.get::<_, String>(0))
            .map_err(err)?;
        let mut out = Vec::new();
        for row in rows {
            let sym: SymbolSignature = serde_json::from_str(&row.map_err(err)?).map_err(err)?;
            let name = sym.name.clone();
            out.push(ExtractedSymbol {
                qualified_name: sym.qualified_name,
                name,
                path: sym.path,
                kind: match sym.kind {
                    SymbolKind::Function => SyntaxKind::Function,
                    SymbolKind::Method => SyntaxKind::Method,
                    SymbolKind::Struct => SyntaxKind::Struct,
                    SymbolKind::Enum => SyntaxKind::Enum,
                    SymbolKind::Trait => SyntaxKind::Trait,
                    SymbolKind::Interface => SyntaxKind::Interface,
                    SymbolKind::Type => SyntaxKind::Type,
                    SymbolKind::Class => SyntaxKind::Class,
                    SymbolKind::Const => SyntaxKind::Const,
                },
                visibility: match sym.visibility {
                    SymbolVisibility::Public => SyntaxVisibility::Public,
                    SymbolVisibility::Internal => SyntaxVisibility::Internal,
                    SymbolVisibility::Private => SyntaxVisibility::Private,
                },
                signature_text: sym.signature_text,
                signature_hash: sym.signature_hash,
                line: sym.line,
                language: sym.language,
                confidence: match sym.confidence {
                    SymbolConfidence::Exact => SyntaxConfidence::Exact,
                    SymbolConfidence::Heuristic => SyntaxConfidence::Heuristic,
                    SymbolConfidence::FileOnly => SyntaxConfidence::FileOnly,
                },
            });
        }
        Ok(out)
    }

    /// Incrementally refresh a single file's declarations and references.
    /// Returns minimal shareable deltas (empty when `mode == ScopeMode::Incognito`).
    #[allow(clippy::too_many_arguments)]
    pub fn refresh_file(
        &self,
        project_id: &str,
        repository: &str,
        target_ref: &str,
        base_revision: &str,
        track_id: Option<&str>,
        audience: &[String],
        mode: ScopeMode,
        path: &str,
        source: &str,
        generation: u64,
        now_ms: i64,
    ) -> Result<(SymbolConfidence, Vec<SymbolDelta>), String> {
        let extracted = extract_file(path, source);
        let db = self.db.lock().map_err(err)?;
        let before = Self::load_symbols_for_path(&db, path)?;
        let diffs = diff_symbols(path, &before, &extracted.symbols);

        db.execute("DELETE FROM local_symbols WHERE path = ?1", params![path])
            .map_err(err)?;
        db.execute("DELETE FROM local_refs WHERE path = ?1", params![path])
            .map_err(err)?;
        for sym in &extracted.symbols {
            let json = serde_json::to_string(&to_proto_symbol(sym)).map_err(err)?;
            db.execute(
                "INSERT INTO local_symbols VALUES (?1, ?2, ?3)",
                params![path, sym.qualified_name, json],
            )
            .map_err(err)?;
        }
        for r in &extracted.references {
            db.execute(
                "INSERT INTO local_refs VALUES (?1, ?2, ?3, ?4)",
                params![path, r.name, r.qualifier, r.line],
            )
            .map_err(err)?;
        }

        if mode == ScopeMode::Incognito {
            return Ok((map_conf(extracted.confidence), Vec::new()));
        }

        let mut deltas = Vec::new();
        for diff in diffs {
            let delta = SymbolDelta {
                delta_id: {
                    use sha2::{Digest, Sha256};
                    let identity = (repository, target_ref, track_id, path, &diff.qualified_name, generation);
                    format!("delta-{:x}", Sha256::digest(serde_json::to_vec(&identity).map_err(err)?))
                },
                project_id: project_id.to_owned(),
                repository: repository.to_owned(),
                target_ref: target_ref.to_owned(),
                base_revision: base_revision.to_owned(),
                track_id: track_id.map(str::to_owned),
                audience: audience.to_vec(),
                path: path.to_owned(),
                qualified_name: diff.qualified_name,
                change_kind: map_change(diff.change_kind),
                signature_hash_before: diff.signature_hash_before,
                signature_hash_after: diff.signature_hash_after,
                visibility: map_vis(diff.visibility),
                confidence: map_conf(diff.confidence),
                generation,
                updated_at_ms: now_ms,
            };
            let json = serde_json::to_string(&delta).map_err(err)?;
            db.execute(
                "INSERT OR REPLACE INTO symbol_deltas VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![
                    delta.delta_id,
                    delta.repository,
                    delta.target_ref,
                    delta.track_id,
                    delta.path,
                    json
                ],
            )
            .map_err(err)?;
            deltas.push(delta);
        }
        Ok((map_conf(extracted.confidence), deltas))
    }

    pub fn remove_file(&self, path: &str) -> Result<(), String> {
        let db = self.db.lock().map_err(err)?;
        db.execute("DELETE FROM local_symbols WHERE path = ?1", params![path])
            .map_err(err)?;
        db.execute("DELETE FROM local_refs WHERE path = ?1", params![path])
            .map_err(err)?;
        Ok(())
    }

    /// Filter visible deltas by viewer audience and isolated track ID.
    pub fn query_deltas(
        &self,
        viewer: &str,
        is_owner: bool,
        track_id: Option<&str>,
    ) -> Result<Vec<SymbolDelta>, String> {
        let db = self.db.lock().map_err(err)?;
        let mut stmt = db
            .prepare("SELECT delta_json FROM symbol_deltas ORDER BY rowid DESC")
            .map_err(err)?;
        let rows = stmt
            .query_map([], |r| r.get::<_, String>(0))
            .map_err(err)?;
        let mut out = Vec::new();
        for row in rows {
            let d: SymbolDelta = serde_json::from_str(&row.map_err(err)?).map_err(err)?;
            let audience_ok =
                d.audience.is_empty() || is_owner || d.audience.iter().any(|u| u == viewer);
            let track_ok = match (&d.track_id, track_id) {
                (None, _) => true,
                (Some(dt), Some(qt)) => dt == qt,
                (Some(_), None) => false,
            };
            if audience_ok && track_ok {
                out.push(d);
            }
        }
        Ok(out)
    }

    /// Find callers affected by a changed contract delta, ignoring unrelated
    /// same-name functions whose qualifier does not match the changed module.
    pub fn contract_warnings(
        &self,
        viewer: &str,
        is_owner: bool,
        track_id: Option<&str>,
    ) -> Result<Vec<ContractWarning>, String> {
        let deltas = self.query_deltas(viewer, is_owner, track_id)?;
        let db = self.db.lock().map_err(err)?;
        let mut stmt = db
            .prepare("SELECT path, name, qualifier, line FROM local_refs")
            .map_err(err)?;
        let refs: Vec<(String, ExtractedReference)> = stmt
            .query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    ExtractedReference {
                        name: r.get(1)?,
                        qualifier: r.get(2)?,
                        line: r.get(3)?,
                    },
                ))
            })
            .map_err(err)?
            .collect::<Result<_, _>>()
            .map_err(err)?;

        let mut warnings = Vec::new();
        for d in deltas {
            if !matches!(
                d.change_kind,
                SymbolChangeKind::SignatureChanged
                    | SymbolChangeKind::Removed
                    | SymbolChangeKind::VisibilityChanged
            ) {
                continue;
            }
            let (mod_path, bare_name) = match d.qualified_name.rsplit_once("::") {
                Some((m, n)) => (m, n),
                None => ("", d.qualified_name.as_str()),
            };
            let last_mod = mod_path.rsplit("::").next().unwrap_or(mod_path);
            for (caller_path, r) in &refs {
                if caller_path == &d.path || r.name != bare_name {
                    continue;
                }
                // Reject callers explicitly qualified to a different module/type
                // (prevents false warnings on unrelated same-name functions).
                if let Some(q) = &r.qualifier
                    && !q.is_empty()
                    && q != mod_path
                    && q != last_mod
                    && !q.ends_with(&format!("::{last_mod}"))
                    && !q.ends_with(&format!(".{last_mod}"))
                {
                    continue;
                }
                warnings.push(ContractWarning {
                    caller_path: caller_path.clone(),
                    caller_line: r.line,
                    qualified_name: d.qualified_name.clone(),
                    change_kind: d.change_kind,
                    source_path: d.path.clone(),
                    confidence: d.confidence,
                    message: format!(
                        "{} changed ({:?}) in {}; verify call site at {}:{}",
                        d.qualified_name, d.change_kind, d.path, caller_path, r.line
                    ),
                });
            }
        }
        Ok(warnings)
    }

    pub fn retire_by_target(
        &self,
        repository: &str,
        target_ref: &str,
        paths: Option<&[String]>,
    ) -> Result<usize, String> {
        let db = self.db.lock().map_err(err)?;
        let count = match paths {
            Some(list) if !list.is_empty() => {
                let mut total = 0;
                for p in list {
                    total += db
                        .execute(
                            "DELETE FROM symbol_deltas WHERE repository = ?1 AND target_ref = ?2 AND path = ?3",
                            params![repository, target_ref, p],
                        )
                        .map_err(err)?;
                }
                total
            }
            _ => db
                .execute(
                    "DELETE FROM symbol_deltas WHERE repository = ?1 AND target_ref = ?2",
                    params![repository, target_ref],
                )
                .map_err(err)?,
        };
        Ok(count)
    }

    /// Queue a mid-turn warning for harnesses that do not support live steering.
    pub fn queue_warning(&self, turn_id: &str, warning: &ContractWarning) -> Result<(), String> {
        let db = self.db.lock().map_err(err)?;
        let json = serde_json::to_string(warning).map_err(err)?;
        db.execute(
            "INSERT INTO queued_warnings (turn_id, warning_json) VALUES (?1, ?2)",
            params![turn_id, json],
        )
        .map_err(err)?;
        Ok(())
    }

    pub fn drain_warnings(&self, turn_id: &str) -> Result<Vec<ContractWarning>, String> {
        let db = self.db.lock().map_err(err)?;
        let mut stmt = db
            .prepare("SELECT warning_json FROM queued_warnings WHERE turn_id = ?1 ORDER BY id ASC")
            .map_err(err)?;
        let items: Vec<ContractWarning> = stmt
            .query_map(params![turn_id], |r| r.get::<_, String>(0))
            .map_err(err)?
            .map(|res| serde_json::from_str(&res.map_err(err)?).map_err(err))
            .collect::<Result<_, _>>()?;
        db.execute("DELETE FROM queued_warnings WHERE turn_id = ?1", params![turn_id])
            .map_err(err)?;
        Ok(items)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_changed_caller_avoids_unrelated_same_name_and_isolates_tracks() {
        let dir = tempfile::tempdir().unwrap();
        let idx = SymbolIndex::open(&dir.path().join("symbols.sqlite")).unwrap();

        // Seed caller calling api::login and an unrelated caller calling local::login
        idx.refresh_file(
            "p1", "repo", "main", "base", None, &[], ScopeMode::Shared,
            "src/app.rs", "fn run() { api::login(\"u\"); }", 1, 100,
        ).unwrap();
        idx.refresh_file(
            "p1", "repo", "main", "base", None, &[], ScopeMode::Shared,
            "src/other.rs", "fn run() { local::login(\"u\"); }", 1, 100,
        ).unwrap();

        // Seed initial api::login on track-1, then change its signature
        idx.refresh_file(
            "p1", "repo", "main", "base", Some("track-1"), &[], ScopeMode::Bakeoff,
            "src/api.rs", "pub fn login(user: &str) -> bool { true }", 1, 100,
        ).unwrap();
        let (_, deltas) = idx.refresh_file(
            "p1", "repo", "main", "base", Some("track-1"), &[], ScopeMode::Bakeoff,
            "src/api.rs", "pub fn login(user: &str, token: &str) -> bool { true }", 2, 200,
        ).unwrap();
        assert_eq!(deltas.len(), 1);

        // Track-2 must NOT see track-1 deltas
        assert!(idx.contract_warnings("b", false, Some("track-2")).unwrap().is_empty());

        // Track-1 sees ONLY src/app.rs (not unrelated local::login in src/other.rs)
        let warnings = idx.contract_warnings("a", false, Some("track-1")).unwrap();
        assert_eq!(warnings.len(), 1);
        assert_eq!(warnings[0].caller_path, "src/app.rs");

        // Incognito emits zero deltas
        let (_, inc) = idx.refresh_file(
            "p1", "repo", "main", "base", None, &[], ScopeMode::Incognito,
            "src/api.rs", "pub fn login(x: i32) -> bool { false }", 3, 300,
        ).unwrap();
        assert!(inc.is_empty());
    }
}
