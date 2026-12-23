//! Explicit attachment for the isolated M1 board fixture.

use std::{collections::BTreeMap, path::Path, sync::Arc};

use zeron_sync::{
    ChatEvent, CheckpointFetcher, ProjectTasksClient, SyncError, UrlProvider,
    board::{BoardCard, BoardReplica},
    chat_client::ChatTransport,
};

/// Per-account/project display source. Its transport receives only board_v1
/// updates. TaskManager and TaskRunner continue to read ProjectTasksHost.
pub struct SharedBoard {
    replica: Arc<BoardReplica>,
    client: Option<ProjectTasksClient>,
}

impl SharedBoard {
    pub fn open(path: &Path, account: &str, project: &str) -> Result<Self, SyncError> {
        Ok(Self {
            replica: Arc::new(
                BoardReplica::open(path, account, project).map_err(SyncError::Protocol)?,
            ),
            client: None,
        })
    }

    pub async fn attach(
        &mut self,
        device: &str,
        url: Arc<dyn UrlProvider>,
        checkpoint: Arc<dyn CheckpointFetcher>,
        rows: Arc<dyn ChatTransport>,
    ) -> Result<(), SyncError> {
        if self.client.is_some() {
            return Err(SyncError::Protocol("shared board already attached".into()));
        }
        let cursor = self.replica.cursor().map_err(SyncError::Protocol)?;
        self.client = Some(
            ProjectTasksClient::connect_via_transport(
                url,
                self.replica.clone(),
                checkpoint,
                device,
                cursor,
                rows,
            )
            .await?,
        );
        Ok(())
    }

    pub async fn detach(&mut self) {
        if let Some(client) = self.client.take() {
            client.shutdown().await;
        }
    }

    pub fn events(&self) -> Option<tokio::sync::broadcast::Receiver<ChatEvent>> {
        self.client.as_ref().map(ProjectTasksClient::subscribe)
    }

    pub fn invalidate(&mut self) -> Result<(), SyncError> {
        self.client.take();
        self.replica.invalidate().map_err(SyncError::Protocol)
    }

    /// Read-only source for callers displaying the board.
    pub fn cards(&self) -> Result<Vec<BoardCard>, SyncError> {
        self.replica.cards().map_err(SyncError::Protocol)
    }

    pub fn conflicts(&self) -> Result<BTreeMap<String, Vec<BoardCard>>, SyncError> {
        self.replica.conflicts().map_err(SyncError::Protocol)
    }

    /// Fixture edit entry point. Detached edits remain durable until attach.
    pub fn edit(&self, card: BoardCard) -> Result<(), SyncError> {
        let (id, bytes) = self.replica.queue_card(card).map_err(SyncError::Protocol)?;
        if let Some(client) = &self.client {
            client.push_update(id, bytes);
        }
        Ok(())
    }
}
