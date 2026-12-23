//! Opt-in M1 display replica. This document has no local task execution hooks.

use std::{
    collections::BTreeMap,
    path::Path,
    sync::{
        Mutex, MutexGuard,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use loro::{
    ContainerID, ContainerType, ExportMode, JsonMapOp, JsonOpContent, LoroDoc, LoroValue,
    VersionVector,
};
use rusqlite::{Connection, TransactionBehavior, params};
use serde::{Deserialize, Serialize};

use crate::chat_client::{ChatDocSink, RowImportOutcome};

const MAP: &str = "board_v1";
const MAX_TITLE_BYTES: usize = 512;
const MAX_CARD_BYTES: usize = 4096;

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BoardCard {
    pub id: String,
    pub title: String,
    pub status: String,
    pub version: u32,
}

fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

impl BoardCard {
    fn valid(&self, key: &str) -> bool {
        key == self.id
            && valid_id(key)
            && !self.title.trim().is_empty()
            && self.title.len() <= MAX_TITLE_BYTES
            && !self.title.chars().any(char::is_control)
            && matches!(
                self.status.as_str(),
                "pending" | "queued" | "running" | "completed" | "failed" | "cancelled" | "blocked"
            )
            && self.version > 0
    }
}

/// One account and stable project within a local profile database. The
/// persisted snapshot contains both incoming rows and optimistic local edits.
pub struct BoardReplica {
    db: Mutex<Connection>,
    invalidated: AtomicBool,
    account: String,
    project: String,
}

type BoardResult<T> = Result<T, String>;
pub type BoardBatch = (String, Vec<u8>);

fn message(error: impl std::fmt::Display) -> String {
    error.to_string()
}

fn import(doc: &LoroDoc, bytes: &[u8]) -> BoardResult<()> {
    if !bytes.is_empty() && doc.import(bytes).map_err(message)?.pending.is_some() {
        return Err("board update is missing causal history".into());
    }
    Ok(())
}

fn decode_card(key: &str, value: &LoroValue) -> BoardResult<BoardCard> {
    let LoroValue::String(json) = value else {
        return Err("board card must be a JSON string".into());
    };
    if json.len() > MAX_CARD_BYTES {
        return Err("board card exceeds size limit".into());
    }
    let card: BoardCard = serde_json::from_str(json).map_err(message)?;
    if !card.valid(key) {
        return Err("invalid board card".into());
    }
    Ok(card)
}

/// Build a projection by version. Two different values for the same latest
/// version are retained together, regardless of Loro's map tie-break.
fn read_board(doc: &LoroDoc) -> BoardResult<BTreeMap<String, Vec<BoardCard>>> {
    if doc.is_shallow() {
        return Err("board history must be complete".into());
    }
    let root = ContainerID::new_root(MAP, ContainerType::Map);
    let history = doc
        .export_json_updates(&VersionVector::default(), &doc.oplog_vv())
        .map_err(message)?;
    let mut cards: BTreeMap<String, Vec<BoardCard>> = BTreeMap::new();
    for op in history.changes.into_iter().flat_map(|change| change.ops) {
        match op.content {
            JsonOpContent::Map(JsonMapOp::Insert { key, value }) if op.container == root => {
                let card = decode_card(&key, &value)?;
                let versions = cards.entry(key).or_default();
                if versions
                    .first()
                    .is_some_and(|prior| prior.version > card.version)
                {
                    continue;
                }
                if versions
                    .first()
                    .is_some_and(|prior| prior.version < card.version)
                {
                    versions.clear();
                }
                if !versions.contains(&card) {
                    versions.push(card);
                }
            }
            _ => return Err("unexpected operation in board history".into()),
        }
    }
    for candidates in cards.values_mut() {
        candidates
            .sort_by(|left, right| (&left.title, &left.status).cmp(&(&right.title, &right.status)));
    }
    Ok(cards)
}

impl BoardReplica {
    pub fn open(path: &Path, account: &str, project: &str) -> BoardResult<Self> {
        if account.trim().is_empty() || !valid_id(project) {
            return Err("board requires an account and a stable project ID".into());
        }
        let db = Connection::open(path).map_err(message)?;
        db.busy_timeout(Duration::from_secs(5)).map_err(message)?;
        db.pragma_update(None, "secure_delete", true)
            .map_err(message)?;
        db.execute_batch(
            "
            CREATE TABLE IF NOT EXISTS board_replica (
                account TEXT NOT NULL, project TEXT NOT NULL,
                cursor INTEGER NOT NULL, snapshot BLOB NOT NULL,
                PRIMARY KEY (account, project)
            );
            CREATE TABLE IF NOT EXISTS board_outbox (
                account TEXT NOT NULL, project TEXT NOT NULL,
                batch TEXT NOT NULL, bytes BLOB NOT NULL, rejected INTEGER NOT NULL DEFAULT 0,
                UNIQUE (account, project, batch)
            );
        ",
        )
        .map_err(message)?;
        db.execute(
            "INSERT OR IGNORE INTO board_replica VALUES (?1, ?2, 0, x'')",
            params![account, project],
        )
        .map_err(message)?;
        Ok(Self {
            db: Mutex::new(db),
            invalidated: AtomicBool::new(false),
            account: account.into(),
            project: project.into(),
        })
    }

    fn db(&self) -> BoardResult<MutexGuard<'_, Connection>> {
        let db = self.db.lock().map_err(message)?;
        if self.invalidated.load(Ordering::Relaxed) {
            return Err("board access ended".into());
        }
        Ok(db)
    }

    /// Prevent late imports and remove this account's local board for the room.
    pub fn invalidate(&self) -> BoardResult<()> {
        let mut db = self.db.lock().map_err(message)?;
        self.invalidated.store(true, Ordering::Relaxed);
        let tx = db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(message)?;
        tx.execute(
            "DELETE FROM board_outbox WHERE account = ?1 AND project = ?2",
            params![self.account, self.project],
        )
        .map_err(message)?;
        tx.execute(
            "DELETE FROM board_replica WHERE account = ?1 AND project = ?2",
            params![self.account, self.project],
        )
        .map_err(message)?;
        tx.commit().map_err(message)
    }

    /// Clear cached rooms for the account after all its active replicas close.
    pub fn clear_account(path: &Path, account: &str) -> BoardResult<()> {
        if !path.exists() {
            return Ok(());
        }
        let mut db = Connection::open(path).map_err(message)?;
        db.busy_timeout(Duration::from_secs(5)).map_err(message)?;
        db.pragma_update(None, "secure_delete", true)
            .map_err(message)?;
        let tx = db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(message)?;
        tx.execute("DELETE FROM board_outbox WHERE account = ?1", [account])
            .map_err(message)?;
        tx.execute("DELETE FROM board_replica WHERE account = ?1", [account])
            .map_err(message)?;
        tx.commit().map_err(message)
    }

    fn load(&self, db: &Connection) -> BoardResult<(LoroDoc, u64)> {
        let (snapshot, cursor): (Vec<u8>, u64) = db
            .query_row(
                "SELECT snapshot, cursor FROM board_replica WHERE account = ?1 AND project = ?2",
                params![self.account, self.project],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .map_err(message)?;
        let doc = LoroDoc::new();
        import(&doc, &snapshot)?;
        Ok((doc, cursor))
    }

    fn save(&self, db: &Connection, doc: &LoroDoc, cursor: u64) -> BoardResult<()> {
        let snapshot = doc.export(ExportMode::Snapshot).map_err(message)?;
        db.execute("UPDATE board_replica SET snapshot = ?3, cursor = ?4 WHERE account = ?1 AND project = ?2",
            params![self.account, self.project, snapshot, cursor]).map_err(message)?;
        Ok(())
    }

    pub fn cursor(&self) -> BoardResult<u64> {
        self.db()?
            .query_row(
                "SELECT cursor FROM board_replica WHERE account = ?1 AND project = ?2",
                params![self.account, self.project],
                |row| row.get(0),
            )
            .map_err(message)
    }

    pub fn cards(&self) -> BoardResult<Vec<BoardCard>> {
        let db = self.db()?;
        let (doc, _) = self.load(&db)?;
        Ok(read_board(&doc)?
            .into_values()
            .filter_map(|mut candidates| (candidates.len() == 1).then(|| candidates.remove(0)))
            .collect())
    }

    /// Conflicting display edits require a fresh publication at the next version.
    pub fn conflicts(&self) -> BoardResult<BTreeMap<String, Vec<BoardCard>>> {
        let db = self.db()?;
        let (doc, _) = self.load(&db)?;
        let mut conflicts = read_board(&doc)?;
        conflicts.retain(|_, candidates| candidates.len() > 1);
        Ok(conflicts)
    }

    /// Persist an explicit allowlisted card edit and its batch before any send.
    /// The caller supplies the next display version from its current view.
    pub fn queue_card(&self, card: BoardCard) -> BoardResult<BoardBatch> {
        if !card.valid(&card.id) {
            return Err("invalid board card".into());
        }
        let mut db = self.db()?;
        let tx = db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(message)?;
        let (doc, cursor) = self.load(&tx)?;
        let cards = read_board(&doc)?;
        let expected = cards
            .get(&card.id)
            .map_or(Some(1), |prior| prior[0].version.checked_add(1));
        if expected != Some(card.version) {
            return Err("board card changed; refresh and retry with the next version".into());
        }
        let before = doc.oplog_vv();
        let json = serde_json::to_string(&card).map_err(message)?;
        doc.get_map(MAP).insert(&card.id, json).map_err(message)?;
        let bytes = doc.export(ExportMode::updates(&before)).map_err(message)?;
        let batch = uuid::Uuid::new_v4().to_string();
        tx.execute(
            "INSERT INTO board_outbox (account, project, batch, bytes) VALUES (?1, ?2, ?3, ?4)",
            params![self.account, self.project, batch, bytes],
        )
        .map_err(message)?;
        self.save(&tx, &doc, cursor)?;
        tx.commit().map_err(message)?;
        Ok((batch, bytes))
    }

    pub fn pending(&self) -> BoardResult<Vec<BoardBatch>> {
        let db = self.db()?;
        self.outbox(&db, false)
    }

    fn outbox(&self, db: &Connection, include_rejected: bool) -> BoardResult<Vec<BoardBatch>> {
        let mut query = db
            .prepare(
                "SELECT batch, bytes FROM board_outbox
            WHERE account = ?1 AND project = ?2 AND (rejected = 0 OR ?3) ORDER BY rowid",
            )
            .map_err(message)?;
        query
            .query_map(
                params![self.account, self.project, include_rejected],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .map_err(message)?
            .collect::<Result<_, _>>()
            .map_err(message)
    }

    /// Fixture checkpoint export. A room checkpoint cannot contain unsent edits.
    pub fn checkpoint(&self) -> BoardResult<(u64, Vec<u8>, Vec<u8>)> {
        let mut db = self.db()?;
        let tx = db.transaction().map_err(message)?;
        if !self.outbox(&tx, true)?.is_empty() {
            return Err("board checkpoint has pending edits".into());
        }
        let (doc, cursor) = self.load(&tx)?;
        if cursor == 0 {
            return Err("board checkpoint has no applied rows".into());
        }
        Ok((
            cursor,
            doc.oplog_vv().encode(),
            doc.export(ExportMode::Snapshot).map_err(message)?,
        ))
    }

    fn apply(&self, bytes: &[u8], cursor: u64, replace: bool) -> BoardResult<()> {
        let mut db = self.db()?;
        let tx = db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(message)?;
        let (local, previous) = self.load(&tx)?;
        let doc = if replace {
            // The room may also have advanced between fetching its STATE
            // and fetching the checkpoint. Merge newer applied rows back in
            // if this is a checkpoint behind our durable cursor.
            if previous >= cursor {
                local
            } else {
                LoroDoc::new()
            }
        } else {
            local
        };
        import(&doc, bytes)?;
        if replace {
            for (_, pending) in self.outbox(&tx, true)? {
                import(&doc, &pending)?;
            }
        }
        read_board(&doc)?;
        self.save(&tx, &doc, previous.max(cursor))?;
        tx.commit().map_err(message)
    }

    fn write_cursor(&self, cursor: u64, reset: bool) {
        let result = self.db().and_then(|db| {
            db.execute(
                "UPDATE board_replica SET cursor = CASE WHEN ?4 THEN ?3 ELSE MAX(cursor, ?3) END
                WHERE account = ?1 AND project = ?2",
                params![self.account, self.project, cursor, reset],
            )
            .map_err(message)
        });
        if let Err(error) = result {
            tracing::error!(%error, "failed to persist board cursor");
        }
    }
}

impl ChatDocSink for BoardReplica {
    fn cursor_is_verified(&self) -> bool {
        true
    }

    fn reset_cursor(&self, cursor: u64) {
        self.write_cursor(cursor, true);
    }

    fn pending_updates(&self) -> BoardResult<Vec<BoardBatch>> {
        self.pending()
    }

    fn persist_update(&self, batch: &str, bytes: &[u8]) -> BoardResult<()> {
        let matching = self.db()?.query_row(
            "SELECT EXISTS(SELECT 1 FROM board_outbox
                WHERE account = ?1 AND project = ?2 AND batch = ?3 AND bytes = ?4 AND rejected = 0)",
            params![self.account, self.project, batch, bytes], |row| row.get::<_, bool>(0),
        ).map_err(message)?;
        if !matching {
            return Err("board batch must match a previously queued local edit".into());
        }
        Ok(())
    }

    fn acknowledge_update(&self, batch: &str) -> BoardResult<()> {
        self.db()?
            .execute(
                "DELETE FROM board_outbox WHERE account = ?1 AND project = ?2 AND batch = ?3",
                params![self.account, self.project, batch],
            )
            .map_err(message)?;
        Ok(())
    }

    fn reject_update(&self, batch: &str) -> BoardResult<()> {
        self.db()?.execute("UPDATE board_outbox SET rejected = 1 WHERE account = ?1 AND project = ?2 AND batch = ?3",
            params![self.account, self.project, batch]).map_err(message)?;
        Ok(())
    }

    fn apply_row(&self, bytes: &[u8], cursor: u64) -> RowImportOutcome {
        match self.apply(bytes, cursor, false) {
            Ok(()) => RowImportOutcome::Applied,
            Err(error) => {
                tracing::warn!(%error, "could not apply shared board row");
                RowImportOutcome::PendingDependencies
            }
        }
    }

    fn apply_checkpoint(&self, bytes: &[u8], cursor: u64) -> BoardResult<()> {
        self.apply(bytes, cursor, true)
    }

    fn contains_frontier(&self, frontier: &[u8]) -> bool {
        let Ok(frontier) = VersionVector::decode(frontier) else {
            return false;
        };
        let Ok(db) = self.db() else { return false };
        self.load(&db)
            .is_ok_and(|(doc, _)| doc.oplog_vv() >= frontier)
    }

    fn advance_cursor(&self, cursor: u64) {
        self.write_cursor(cursor, false);
    }
}
