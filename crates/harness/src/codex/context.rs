//! Codex reports aggregate token usage separately. These inventories estimate
//! the size of the available definitions, regardless of what the model loaded.

use std::{collections::HashSet, time::Duration};

use serde_json::{Map, Value, json};

use crate::jsonrpc::RpcClient;

pub(super) async fn report(client: &RpcClient, thread: &str, cwd: &str) -> Option<Value> {
    let timeout = Duration::from_secs(10);
    let (mcp, skills) = tokio::join!(
        tokio::time::timeout(timeout, mcp_tools(client, thread)),
        tokio::time::timeout(
            timeout,
            client.request("skills/list", json!({ "cwds": [cwd] }))
        ),
    );
    let mut inventory = Map::new();
    if let Ok(Some(tools)) = mcp {
        inventory.insert("mcpTools".into(), Value::Array(tools));
    }
    if let Ok(Ok(result)) = skills
        && let Some(skills) = skill_listings(&result)
    {
        inventory.insert("skills".into(), Value::Array(skills));
    }
    (!inventory.is_empty()).then(|| json!({ "harness": "codex", "inventory": inventory }))
}

async fn mcp_tools(client: &RpcClient, thread: &str) -> Option<Vec<Value>> {
    if thread.is_empty() {
        return None;
    }
    let mut tools = Vec::new();
    let mut cursors = HashSet::new();
    let mut params = json!({ "threadId": thread, "detail": "toolsAndAuthOnly", "limit": 100 });
    loop {
        let result = client
            .request("mcpServerStatus/list", params.clone())
            .await
            .ok()?;
        tools.extend(
            result
                .get("data")?
                .as_array()?
                .iter()
                .flat_map(server_tools),
        );
        let Some(cursor) = result.get("nextCursor").and_then(Value::as_str) else {
            break;
        };
        if !cursors.insert(cursor.to_owned()) {
            return None;
        }
        params["cursor"] = json!(cursor);
    }
    tools.sort_by(|a, b| {
        (a["serverName"].as_str(), a["name"].as_str())
            .cmp(&(b["serverName"].as_str(), b["name"].as_str()))
    });
    Some(tools)
}

fn server_tools(server: &Value) -> impl Iterator<Item = Value> {
    let name = server.get("name").and_then(Value::as_str);
    server
        .get("tools")
        .and_then(Value::as_object)
        .into_iter()
        .flatten()
        .filter_map(move |(key, tool)| {
            let server = name?;
            let name = tool.get("name").and_then(Value::as_str).unwrap_or(key);
            let description = tool
                .get("description")
                .and_then(Value::as_str)
                .unwrap_or_default();
            let schema = tool.get("inputSchema")?;
            let bytes = name.len() + description.len() + schema.to_string().len();
            Some(json!({ "name": name, "serverName": server, "tokens": bytes.div_ceil(4) }))
        })
}

fn skill_listings(result: &Value) -> Option<Vec<Value>> {
    let mut seen = HashSet::new();
    let mut listings: Vec<_> = result
        .get("data")?
        .as_array()?
        .iter()
        .filter_map(|group| group.get("skills")?.as_array())
        .flatten()
        .filter_map(|skill| {
            let name = skill.get("name")?.as_str()?;
            let path = skill.get("path")?.as_str()?;
            if skill.get("enabled").and_then(Value::as_bool) == Some(false) || !seen.insert(path) {
                return None;
            }
            let description = skill
                .get("description")
                .and_then(Value::as_str)
                .unwrap_or_default();
            let bytes = name.len() + description.len() + path.len();
            Some(json!({ "name": name, "tokens": bytes.div_ceil(4) }))
        })
        .collect();
    listings.sort_by(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));
    Some(listings)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codex_context_estimates_tool_definitions_and_enabled_skill_listings() {
        let tools: Vec<_> = server_tools(&json!({ "name": "docs", "tools": {
            "read": { "name": "read", "description": "Read a page.", "inputSchema": {}, "outputSchema": { "ignored": true } },
            "malformed": {},
        } })).collect();
        assert_eq!(
            tools,
            vec![json!({ "name": "read", "serverName": "docs", "tokens": 5 })]
        );

        let skill = json!({ "name": "review", "description": "Review changes.", "path": "/review/SKILL.md", "enabled": true });
        let skills = skill_listings(&json!({ "data": [
            { "skills": [skill, { "name": "off", "path": "/off/SKILL.md", "enabled": false }] },
            { "skills": [skill] },
        ] }));
        assert_eq!(
            skills,
            Some(vec![json!({ "name": "review", "tokens": 10 })])
        );
        assert_eq!(skill_listings(&json!({ "data": [] })), Some(vec![]));
        assert_eq!(skill_listings(&json!({})), None);
    }
}
