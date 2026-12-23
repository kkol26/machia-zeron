//! M4 — Paginated read-only MCP coordination query tools.
//!
//! Exposes:
//! - `query_active_scopes`
//! - `query_decisions`
//! - `query_symbol_changes`
//! - `query_project_dependencies`
//! - `query_recent_integrations`
//!
//! Every tool enforces visibility/track filters via the engine RPC and returns
//! an explicit `unavailable` state when a coordination source is not attached.

use serde::Deserialize;
use serde_json::{Value, json};
use zeron_rpc::methods;

use super::{ToolDef, Tools};

pub(super) const QUERY_ACTIVE_SCOPES: &str = "query_active_scopes";
pub(super) const QUERY_DECISIONS: &str = "query_decisions";
pub(super) const QUERY_SYMBOL_CHANGES: &str = "query_symbol_changes";
pub(super) const QUERY_PROJECT_DEPENDENCIES: &str = "query_project_dependencies";
pub(super) const QUERY_RECENT_INTEGRATIONS: &str = "query_recent_integrations";

pub(super) const NAMES: [&str; 5] = [
    QUERY_ACTIVE_SCOPES,
    QUERY_DECISIONS,
    QUERY_SYMBOL_CHANGES,
    QUERY_PROJECT_DEPENDENCIES,
    QUERY_RECENT_INTEGRATIONS,
];

fn page_schema(extra: Value) -> Value {
    let mut props = json!({
        "project_id": { "type": "string", "description": "Project id (defaults to current project)." },
        "track_id": { "type": "string", "description": "Optional isolated bakeoff track filter." },
        "cursor": { "type": "string", "description": "Pagination cursor from previous response." },
        "limit": { "type": "integer", "minimum": 1, "maximum": 200, "default": 50 }
    });
    if let (Some(base), Some(more)) = (props.as_object_mut(), extra.as_object()) {
        for (k, v) in more {
            base.insert(k.clone(), v.clone());
        }
    }
    json!({ "type": "object", "properties": props })
}

pub(super) fn catalog() -> Vec<ToolDef> {
    vec![
        ToolDef {
            name: QUERY_ACTIVE_SCOPES,
            description: "Query live editing scopes and overlap warnings for the current project. Respects visibility, track isolation, and excludes incognito/prototype claims. Returns `status: \"unavailable\"` if live awareness is not enabled.",
            input_schema: page_schema(json!({})),
        },
        ToolDef {
            name: QUERY_DECISIONS,
            description: "Query persisted project decisions with audience filtering, anchor state, and supersession links. Excludes stale/superseded records when `active_only` is true.",
            input_schema: page_schema(json!({
                "active_only": { "type": "boolean", "default": true },
                "include_history": { "type": "boolean", "default": false }
            })),
        },
        ToolDef {
            name: QUERY_SYMBOL_CHANGES,
            description: "Query minimal authorised symbol contract deltas (added, removed, signatureChanged, visibilityChanged) scoped by audience and isolated track.",
            input_schema: page_schema(json!({
                "path": { "type": "string", "description": "Optional repo-relative path filter." }
            })),
        },
        ToolDef {
            name: QUERY_PROJECT_DEPENDENCIES,
            description: "Query task dependencies and prerequisite readiness for the current project.",
            input_schema: page_schema(json!({})),
        },
        ToolDef {
            name: QUERY_RECENT_INTEGRATIONS,
            description: "Query recent delivery receipts (pending, verified, disputed, unconfirmed) for the current project.",
            input_schema: page_schema(json!({
                "status": { "type": "string", "description": "Optional delivery status filter." }
            })),
        },
    ]
}

#[derive(Debug, Default, Deserialize)]
struct QueryArgs {
    project_id: Option<String>,
    track_id: Option<String>,
    cursor: Option<String>,
    limit: Option<usize>,
    active_only: Option<bool>,
    include_history: Option<bool>,
    path: Option<String>,
    status: Option<String>,
}

impl Tools {
    pub(super) async fn coordination(&self, name: &str, args: Value) -> Result<Value, String> {
        let parsed: QueryArgs = super::parse(args)?;
        let method = match name {
            QUERY_ACTIVE_SCOPES => methods::QUERY_ACTIVE_SCOPES,
            QUERY_DECISIONS => methods::QUERY_DECISIONS,
            QUERY_SYMBOL_CHANGES => methods::QUERY_SYMBOL_CHANGES,
            QUERY_PROJECT_DEPENDENCIES => methods::QUERY_PROJECT_DEPENDENCIES,
            QUERY_RECENT_INTEGRATIONS => methods::QUERY_RECENT_INTEGRATIONS,
            _ => return Err(format!("unknown coordination tool: {name}")),
        };
        let payload = json!({
            "projectId": parsed.project_id,
            "trackId": parsed.track_id,
            "cursor": parsed.cursor,
            "limit": parsed.limit,
            "activeOnly": parsed.active_only,
            "includeHistory": parsed.include_history,
            "path": parsed.path,
            "status": parsed.status,
        });
        match self.zeron.call(method, payload).await {
            Ok(val) => Ok(val),
            Err(err) => Ok(json!({
                "status": "unavailable",
                "reason": format!("{err:#}"),
                "items": [],
                "nextCursor": null,
                "total": 0
            })),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catalog_exposes_all_five_paginated_read_only_tools() {
        let defs = catalog();
        assert_eq!(defs.len(), 5);
        for name in NAMES {
            let def = defs.iter().find(|d| d.name == name).expect("tool present");
            let props = def.input_schema["properties"].as_object().unwrap();
            assert!(props.contains_key("cursor"), "{name} missing cursor");
            assert!(props.contains_key("limit"), "{name} missing limit");
            assert!(props.contains_key("track_id"), "{name} missing track_id");
        }
    }
}
