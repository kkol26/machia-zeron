//! M7 tree-sitter symbol signature & reference extractor.
//!
//! Uses Machia's existing bundled Tree-sitter grammars to extract normalised
//! declarations, SHA-256 signature digests, and call/reference sites for local
//! contract-change detection. Unsupported languages degrade cleanly to
//! `SymbolConfidence::FileOnly`.

use std::collections::BTreeMap;

use sha2::{Digest, Sha256};
use tree_sitter::{Language, Node, Parser};

use crate::{LanguageId, language_for_path};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SymbolKind {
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SymbolVisibility {
    Public,
    Internal,
    Private,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SymbolConfidence {
    Exact,
    Heuristic,
    FileOnly,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SymbolChangeKind {
    Added,
    Removed,
    SignatureChanged,
    VisibilityChanged,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExtractedSymbol {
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

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExtractedReference {
    pub name: String,
    pub qualifier: Option<String>,
    pub line: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExtractedFile {
    pub path: String,
    pub language: String,
    pub confidence: SymbolConfidence,
    pub symbols: Vec<ExtractedSymbol>,
    pub references: Vec<ExtractedReference>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SymbolDiff {
    pub path: String,
    pub qualified_name: String,
    pub change_kind: SymbolChangeKind,
    pub signature_hash_before: Option<String>,
    pub signature_hash_after: Option<String>,
    pub visibility: SymbolVisibility,
    pub confidence: SymbolConfidence,
}

fn grammar_for(lang: LanguageId) -> Option<(Language, &'static str)> {
    match lang {
        LanguageId::Rust => Some((tree_sitter_rust::LANGUAGE.into(), "rust")),
        LanguageId::TypeScript => Some((tree_sitter_typescript::LANGUAGE_TYPESCRIPT.into(), "typescript")),
        LanguageId::Tsx => Some((tree_sitter_typescript::LANGUAGE_TSX.into(), "tsx")),
        LanguageId::JavaScript | LanguageId::Jsx => {
            Some((tree_sitter_javascript::LANGUAGE.into(), "javascript"))
        }
        LanguageId::Python => Some((tree_sitter_python::LANGUAGE.into(), "python")),
        LanguageId::Go => Some((tree_sitter_go::LANGUAGE.into(), "go")),
        LanguageId::Luau => Some((tree_sitter_luau::LANGUAGE.into(), "luau")),
        LanguageId::Lua => Some((tree_sitter_lua::LANGUAGE.into(), "lua")),
        _ => None,
    }
}

fn module_prefix(path: &str) -> String {
    let normalized = path.replace('\\', "/");
    let without_ext = match normalized.rsplit_once('.') {
        Some((stem, _)) => stem,
        None => normalized.as_str(),
    };
    without_ext.trim_matches('/').replace('/', "::")
}

fn normalize_signature(raw: &str) -> String {
    raw.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn sha256_hex(input: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(input.as_bytes());
    let out = hasher.finalize();
    let mut hex = String::with_capacity(out.len() * 2);
    for b in out {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

fn node_text<'a>(node: Node<'_>, source: &'a str) -> &'a str {
    source.get(node.byte_range()).unwrap_or("")
}

/// Extract header text prior to a body block so body-only edits keep an
/// identical signature hash.
fn header_text(node: Node<'_>, source: &str) -> String {
    if let Some(body) = node.child_by_field_name("body") {
        let start = node.start_byte();
        let end = body.start_byte();
        if let Some(slice) = source.get(start..end) {
            return normalize_signature(slice.trim_end_matches(['{', ':', ' ']));
        }
    }
    normalize_signature(node_text(node, source))
}

fn rust_visibility(node: Node<'_>, source: &str) -> SymbolVisibility {
    let mut cursor = node.walk();
    for child in node.children(&mut cursor) {
        if child.kind() == "visibility_modifier" {
            let text = node_text(child, source);
            if text == "pub" {
                return SymbolVisibility::Public;
            }
            return SymbolVisibility::Internal;
        }
    }
    SymbolVisibility::Private
}

fn qualified(module: &str, scope: &[String], name: &str) -> String {
    let mut parts = Vec::with_capacity(scope.len() + 2);
    if !module.is_empty() {
        parts.push(module);
    }
    for s in scope {
        parts.push(s.as_str());
    }
    parts.push(name);
    parts.join("::")
}

fn extract_node_rust(
    node: Node<'_>,
    source: &str,
    path: &str,
    module: &str,
    scope: &mut Vec<String>,
    symbols: &mut Vec<ExtractedSymbol>,
    references: &mut Vec<ExtractedReference>,
) {
    let kind_name = node.kind();
    let sym_kind = match kind_name {
        "function_item" => Some(if scope.is_empty() {
            SymbolKind::Function
        } else {
            SymbolKind::Method
        }),
        "struct_item" => Some(SymbolKind::Struct),
        "enum_item" => Some(SymbolKind::Enum),
        "trait_item" => Some(SymbolKind::Trait),
        "type_item" => Some(SymbolKind::Type),
        "const_item" => Some(SymbolKind::Const),
        _ => None,
    };

    if let Some(kind) = sym_kind
        && let Some(name_node) = node.child_by_field_name("name")
    {
        let name = node_text(name_node, source).trim().to_owned();
        if !name.is_empty() {
            let vis = rust_visibility(node, source);
            let sig = header_text(node, source);
            symbols.push(ExtractedSymbol {
                qualified_name: qualified(module, scope, &name),
                name,
                path: path.to_owned(),
                kind,
                visibility: vis,
                signature_hash: sha256_hex(&sig),
                signature_text: sig,
                line: (node.start_position().row as u32) + 1,
                language: "rust".to_owned(),
                confidence: SymbolConfidence::Exact,
            });
        }
    }

    if kind_name == "call_expression"
        && let Some(func) = node.child_by_field_name("function")
    {
        match func.kind() {
            "identifier" => {
                references.push(ExtractedReference {
                    name: node_text(func, source).trim().to_owned(),
                    qualifier: None,
                    line: (node.start_position().row as u32) + 1,
                });
            }
            "scoped_identifier" => {
                let text = node_text(func, source).trim();
                let (qual, name) = match text.rsplit_once("::") {
                    Some((q, n)) => (Some(q.to_owned()), n.to_owned()),
                    None => (None, text.to_owned()),
                };
                references.push(ExtractedReference {
                    name,
                    qualifier: qual,
                    line: (node.start_position().row as u32) + 1,
                });
            }
            "field_expression" => {
                if let Some(field) = func.child_by_field_name("field") {
                    let qual = func
                        .child_by_field_name("value")
                        .map(|v| node_text(v, source).trim().to_owned());
                    references.push(ExtractedReference {
                        name: node_text(field, source).trim().to_owned(),
                        qualifier: qual,
                        line: (node.start_position().row as u32) + 1,
                    });
                }
            }
            _ => {}
        }
    }

    let pushed_scope = if kind_name == "impl_item" {
        node.child_by_field_name("type").map(|ty| {
            let label = node_text(ty, source).trim().to_owned();
            scope.push(label);
            true
        })
    } else if kind_name == "mod_item" {
        node.child_by_field_name("name").map(|n| {
            scope.push(node_text(n, source).trim().to_owned());
            true
        })
    } else {
        None
    };

    let mut cursor = node.walk();
    for child in node.children(&mut cursor) {
        extract_node_rust(child, source, path, module, scope, symbols, references);
    }

    if pushed_scope.is_some() {
        scope.pop();
    }
}

fn extract_node_generic(
    node: Node<'_>,
    source: &str,
    path: &str,
    language: &str,
    module: &str,
    scope: &mut Vec<String>,
    symbols: &mut Vec<ExtractedSymbol>,
    references: &mut Vec<ExtractedReference>,
) {
    let kind_name = node.kind();
    let sym_kind = match kind_name {
        "function_declaration" | "function_definition" => Some(SymbolKind::Function),
        "method_definition" | "method_declaration" => Some(SymbolKind::Method),
        "class_declaration" | "class_definition" => Some(SymbolKind::Class),
        "interface_declaration" => Some(SymbolKind::Interface),
        "type_alias_declaration" | "type_spec" => Some(SymbolKind::Type),
        "enum_declaration" => Some(SymbolKind::Enum),
        _ => None,
    };

    if let Some(kind) = sym_kind
        && let Some(name_node) = node.child_by_field_name("name")
    {
        let name = node_text(name_node, source).trim().to_owned();
        if !name.is_empty() {
            let sig = header_text(node, source);
            let exported = node
                .parent()
                .is_some_and(|p| p.kind() == "export_statement")
                || (language == "go" && name.starts_with(|c: char| c.is_ascii_uppercase()))
                || (language == "python" && !name.starts_with('_'));
            let vis = if exported {
                SymbolVisibility::Public
            } else {
                SymbolVisibility::Private
            };
            symbols.push(ExtractedSymbol {
                qualified_name: qualified(module, scope, &name),
                name,
                path: path.to_owned(),
                kind,
                visibility: vis,
                signature_hash: sha256_hex(&sig),
                signature_text: sig,
                line: (node.start_position().row as u32) + 1,
                language: language.to_owned(),
                confidence: SymbolConfidence::Heuristic,
            });
        }
    }

    if matches!(kind_name, "call_expression" | "call" | "function_call")
        && let Some(func) = node
            .child_by_field_name("function")
            .or_else(|| node.child_by_field_name("name"))
    {
        let text = node_text(func, source).trim();
        if !text.is_empty() {
            let (qual, name) = match text.rsplit_once('.') {
                Some((q, n)) => (Some(q.to_owned()), n.to_owned()),
                None => (None, text.to_owned()),
            };
            references.push(ExtractedReference {
                name,
                qualifier: qual,
                line: (node.start_position().row as u32) + 1,
            });
        }
    }

    let pushed = matches!(kind_name, "class_declaration" | "class_definition")
        .then(|| node.child_by_field_name("name"))
        .flatten()
        .map(|n| {
            scope.push(node_text(n, source).trim().to_owned());
        })
        .is_some();

    let mut cursor = node.walk();
    for child in node.children(&mut cursor) {
        extract_node_generic(
            child,
            source,
            path,
            language,
            module,
            scope,
            symbols,
            references,
        );
    }

    if pushed {
        scope.pop();
    }
}

/// Extract symbol signatures and call references for a source file.
/// Unsupported languages return `SymbolConfidence::FileOnly` with empty symbol lists.
pub fn extract_file(path: &str, source: &str) -> ExtractedFile {
    let Some(lang_id) = language_for_path(path) else {
        return ExtractedFile {
            path: path.to_owned(),
            language: "unknown".to_owned(),
            confidence: SymbolConfidence::FileOnly,
            symbols: Vec::new(),
            references: Vec::new(),
        };
    };
    let Some((grammar, lang_name)) = grammar_for(lang_id) else {
        return ExtractedFile {
            path: path.to_owned(),
            language: format!("{lang_id:?}").to_ascii_lowercase(),
            confidence: SymbolConfidence::FileOnly,
            symbols: Vec::new(),
            references: Vec::new(),
        };
    };

    let mut parser = Parser::new();
    if parser.set_language(&grammar).is_err() {
        return ExtractedFile {
            path: path.to_owned(),
            language: lang_name.to_owned(),
            confidence: SymbolConfidence::FileOnly,
            symbols: Vec::new(),
            references: Vec::new(),
        };
    }
    let Some(tree) = parser.parse(source, None) else {
        return ExtractedFile {
            path: path.to_owned(),
            language: lang_name.to_owned(),
            confidence: SymbolConfidence::FileOnly,
            symbols: Vec::new(),
            references: Vec::new(),
        };
    };

    let module = module_prefix(path);
    let mut scope = Vec::new();
    let mut symbols = Vec::new();
    let mut references = Vec::new();
    if lang_id == LanguageId::Rust {
        extract_node_rust(
            tree.root_node(),
            source,
            path,
            &module,
            &mut scope,
            &mut symbols,
            &mut references,
        );
    } else {
        extract_node_generic(
            tree.root_node(),
            source,
            path,
            lang_name,
            &module,
            &mut scope,
            &mut symbols,
            &mut references,
        );
    }

    let confidence = if lang_id == LanguageId::Rust {
        SymbolConfidence::Exact
    } else {
        SymbolConfidence::Heuristic
    };
    ExtractedFile {
        path: path.to_owned(),
        language: lang_name.to_owned(),
        confidence,
        symbols,
        references,
    }
}

/// Diff symbol declarations between two revisions of the same file.
/// Body-only edits produce zero diffs because signature hashes ignore bodies.
pub fn diff_symbols(path: &str, before: &[ExtractedSymbol], after: &[ExtractedSymbol]) -> Vec<SymbolDiff> {
    let before_map: BTreeMap<&str, &ExtractedSymbol> = before
        .iter()
        .map(|s| (s.qualified_name.as_str(), s))
        .collect();
    let after_map: BTreeMap<&str, &ExtractedSymbol> = after
        .iter()
        .map(|s| (s.qualified_name.as_str(), s))
        .collect();

    let mut diffs = Vec::new();
    for (qname, old_sym) in &before_map {
        match after_map.get(qname) {
            None => diffs.push(SymbolDiff {
                path: path.to_owned(),
                qualified_name: (*qname).to_owned(),
                change_kind: SymbolChangeKind::Removed,
                signature_hash_before: Some(old_sym.signature_hash.clone()),
                signature_hash_after: None,
                visibility: old_sym.visibility,
                confidence: old_sym.confidence,
            }),
            Some(new_sym) => {
                if old_sym.signature_hash != new_sym.signature_hash {
                    let kind = if old_sym.visibility != new_sym.visibility
                        && strip_visibility(&old_sym.signature_text)
                            == strip_visibility(&new_sym.signature_text)
                    {
                        SymbolChangeKind::VisibilityChanged
                    } else {
                        SymbolChangeKind::SignatureChanged
                    };
                    diffs.push(SymbolDiff {
                        path: path.to_owned(),
                        qualified_name: (*qname).to_owned(),
                        change_kind: kind,
                        signature_hash_before: Some(old_sym.signature_hash.clone()),
                        signature_hash_after: Some(new_sym.signature_hash.clone()),
                        visibility: new_sym.visibility,
                        confidence: new_sym.confidence,
                    });
                }
            }
        }
    }
    for (qname, new_sym) in &after_map {
        if !before_map.contains_key(qname) {
            diffs.push(SymbolDiff {
                path: path.to_owned(),
                qualified_name: (*qname).to_owned(),
                change_kind: SymbolChangeKind::Added,
                signature_hash_before: None,
                signature_hash_after: Some(new_sym.signature_hash.clone()),
                visibility: new_sym.visibility,
                confidence: new_sym.confidence,
            });
        }
    }
    diffs
}

fn strip_visibility(sig: &str) -> &str {
    for prefix in ["pub(crate) ", "pub(super) ", "pub "] {
        if let Some(rest) = sig.strip_prefix(prefix) {
            return rest;
        }
    }
    sig
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rust_signature_change_detected_and_body_edit_ignored() {
        let v1 = "pub fn login(user: &str) -> bool { true }";
        let v1_body_edit = "pub fn login(user: &str) -> bool { !user.is_empty() }";
        let v2_sig_change = "pub fn login(user: &str, token: &str) -> bool { !user.is_empty() && !token.is_empty() }";

        let e1 = extract_file("src/auth.rs", v1);
        let e_body = extract_file("src/auth.rs", v1_body_edit);
        let e2 = extract_file("src/auth.rs", v2_sig_change);

        assert_eq!(e1.confidence, SymbolConfidence::Exact);
        assert_eq!(e1.symbols.len(), 1);
        assert_eq!(e1.symbols[0].qualified_name, "src::auth::login");
        assert!(diff_symbols("src/auth.rs", &e1.symbols, &e_body.symbols).is_empty());

        let diffs = diff_symbols("src/auth.rs", &e1.symbols, &e2.symbols);
        assert_eq!(diffs.len(), 1);
        assert_eq!(diffs[0].change_kind, SymbolChangeKind::SignatureChanged);
    }

    #[test]
    fn typescript_and_unsupported_fallback() {
        let ts = "export function fetchUser(id: string): Promise<string> { return Promise.resolve(id); }";
        let extracted = extract_file("web/api.ts", ts);
        assert_eq!(extracted.confidence, SymbolConfidence::Heuristic);
        assert!(extracted.symbols.iter().any(|s| s.name == "fetchUser" && s.visibility == SymbolVisibility::Public));

        let unknown = extract_file("config/schema.customlang", "fn foo() {}");
        assert_eq!(unknown.confidence, SymbolConfidence::FileOnly);
        assert!(unknown.symbols.is_empty());
    }

    #[test]
    fn same_name_symbols_in_different_modules_have_distinct_qualified_names() {
        let a = extract_file("src/auth.rs", "pub fn validate(x: &str) -> bool { true }");
        let b = extract_file("src/billing.rs", "pub fn validate(x: &str) -> bool { true }");
        assert_ne!(a.symbols[0].qualified_name, b.symbols[0].qualified_name);
    }

    #[test]
    fn python_go_and_luau_extract_declarations() {
        let py = extract_file("app/auth.py", "def verify_token(tok):\n    return bool(tok)\n");
        assert!(py.symbols.iter().any(|s| s.name == "verify_token"));

        let go = extract_file("pkg/api.go", "package api\nfunc Login(user string) bool { return true }\n");
        assert!(go.symbols.iter().any(|s| s.name == "Login" && s.visibility == SymbolVisibility::Public));

        let luau = extract_file("ui/board.luau", "local function render(id: string)\n  return id\nend\n");
        assert_ne!(luau.confidence, SymbolConfidence::FileOnly);
    }
}
