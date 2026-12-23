//! Multiplayer sync client for `project-tasks1` (`ProjectRoom` DO).
//!
//! Reuses [`ChatClient`] and the binary `chat2` frame protocol against the
//! org-scoped `/project-tasks/{orgId}/{projectId}/*` edge endpoints.

use std::sync::Arc;

use crate::chat_client::{
    ChatClient, ChatDocSink, ChatEvent, ChatStatsSnapshot, ChatTransport, CheckpointFetcher,
};
use crate::types::{SyncError, UrlProvider};

pub fn ws_url(
    edge_url: &str,
    org_id: &str,
    project_id: &str,
    device_id: &str,
    token: &str,
) -> String {
    let base = edge_url.trim_end_matches('/');
    let ws_base = if let Some(rest) = base.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = base.strip_prefix("http://") {
        format!("ws://{rest}")
    } else {
        base.to_owned()
    };
    format!("{ws_base}/project-tasks/{org_id}/{project_id}/ws?device={device_id}&token={token}")
}

pub fn checkpoint_url(edge_url: &str, org_id: &str, project_id: &str) -> String {
    let base = edge_url.trim_end_matches('/');
    format!("{base}/project-tasks/{org_id}/{project_id}/checkpoint")
}

pub fn rows_url(edge_url: &str, org_id: &str, project_id: &str) -> String {
    let base = edge_url.trim_end_matches('/');
    format!("{base}/project-tasks/{org_id}/{project_id}/rows")
}

/// Thin wrapper over [`ChatClient`] bound to a `ProjectRoom` DO.
pub struct ProjectTasksClient {
    inner: ChatClient,
}

impl ProjectTasksClient {
    pub async fn connect_via_transport(
        provider: Arc<dyn UrlProvider>,
        sink: Arc<dyn ChatDocSink>,
        fetcher: Arc<dyn CheckpointFetcher>,
        device_id: &str,
        initial_cursor: u64,
        transport: Arc<dyn ChatTransport>,
    ) -> Result<Self, SyncError> {
        let inner = ChatClient::connect_via_transport(
            provider,
            sink,
            fetcher,
            device_id,
            initial_cursor,
            transport,
        )
        .await?;
        Ok(Self { inner })
    }

    pub async fn connect_via(
        provider: Arc<dyn UrlProvider>,
        sink: Arc<dyn ChatDocSink>,
        fetcher: Arc<dyn CheckpointFetcher>,
        device_id: &str,
        initial_cursor: u64,
    ) -> Result<Self, SyncError> {
        let inner =
            ChatClient::connect_via(provider, sink, fetcher, device_id, initial_cursor).await?;
        Ok(Self { inner })
    }

    pub fn push_update(&self, batch_id: String, bytes: Vec<u8>) {
        self.inner.enqueue_batch(batch_id, bytes);
    }

    pub fn subscribe(&self) -> tokio::sync::broadcast::Receiver<ChatEvent> {
        self.inner.events()
    }

    pub fn stats(&self) -> ChatStatsSnapshot {
        self.inner.stats()
    }

    pub async fn shutdown(self) {
        self.inner.shutdown().await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_project_room_urls() {
        assert_eq!(
            ws_url("https://edge.zeron.sh", "org-1", "proj-1", "dev-1", "tok"),
            "wss://edge.zeron.sh/project-tasks/org-1/proj-1/ws?device=dev-1&token=tok"
        );
        assert_eq!(
            checkpoint_url("http://localhost:27640/", "org-1", "proj-1"),
            "http://localhost:27640/project-tasks/org-1/proj-1/checkpoint"
        );
        assert_eq!(
            rows_url("https://edge.zeron.sh", "org-1", "proj-1"),
            "https://edge.zeron.sh/project-tasks/org-1/proj-1/rows"
        );
    }
}
