//! Desktop Library snapshots. The originating message is provenance, not
//! the owner of the saved file. External links retain their original URL.

use std::{
    cell::{Cell, RefCell},
    collections::HashSet,
    fs,
    io::Read,
    path::{Path, PathBuf},
    rc::Rc,
    time::Duration,
};

use base64::{Engine as _, engine::general_purpose::STANDARD};
use rusqlite::{Connection, OptionalExtension, params};
use serde::Serialize;
use serde_json::{Value as Json, json};
use sha2::{Digest, Sha256};
use zgx_script::{ScriptHost, Shared, Value};

use crate::{chat, engine};

const MAX_BYTES: usize = 32 * 1024 * 1024;
const MAX_PREVIEW_TEXT: u64 = 8 * 1024 * 1024;
const MAX_PREVIEW_HTML: usize = 256 * 1024;

pub(crate) struct Chat {
    pub id: String,
    pub title: String,
    pub device: Option<String>,
    pub updated_at: String,
}

#[derive(Serialize)]
struct Artifact {
    id: String,
    name: String,
    source: &'static str,
    kind: &'static str,
    chat: String,
    chat_title: String,
    created: u64,
    url: Option<String>,
}

pub(crate) struct Candidate {
    artifact: Artifact,
    path: String,
    device: Option<String>,
    message: String,
    uploaded: bool,
}

thread_local! {
    static VIEWS: RefCell<Vec<Shared>> = const { RefCell::new(Vec::new()) };
    static REVISION: Cell<u64> = const { Cell::new(0) };
    static IN_FLIGHT: RefCell<HashSet<(PathBuf, String)>> = RefCell::new(HashSet::new());
    static SCANNING: RefCell<HashSet<PathBuf>> = RefCell::new(HashSet::new());
}

struct ScanGuard(PathBuf);

impl Drop for ScanGuard {
    fn drop(&mut self) {
        SCANNING.with(|scans| scans.borrow_mut().remove(&self.0));
    }
}

struct ImportGuard((PathBuf, String));

impl Drop for ImportGuard {
    fn drop(&mut self) {
        IN_FLIGHT.with(|held| held.borrow_mut().remove(&self.0));
    }
}

pub fn install(host: &ScriptHost) {
    let revision = REVISION.with(Cell::get);
    VIEWS.with(|views| {
        views
            .borrow_mut()
            .push(host.shared("library.revision", Value::from(revision as f64)))
    });
    host.async_action("library.list", |_| async {
        let root = active_root().await?;
        let list = work(move || stored(&root)).await?;
        Ok(chat::json_value(Json::Array(list)))
    });
    host.async_action("library.scan", |_| async {
        let root = active_root().await?;
        if !SCANNING.with(|scans| scans.borrow_mut().insert(root.clone())) {
            return Ok(Value::Nil);
        }
        let guard = ScanGuard(root);
        scan(&guard.0).await;
        Ok(Value::Nil)
    });
    host.async_action("library.export", |arg| async move {
        let read = |field| crate::auth::text(arg.field(field).unwrap_or(&Value::Nil));
        let id = read("id");
        let target = PathBuf::from(read("path"));
        let root = active_root().await?;
        work(move || {
            let (_, file) = lookup(&root, &id)?;
            let file = file.ok_or("Artifact file is unavailable")?;
            fs::copy(root.join("files").join(file), target).map_err(|e| e.to_string())?;
            Ok(())
        })
        .await?;
        Ok(Value::Nil)
    });
    host.async_action("library.open", |arg| async move {
        let id = crate::auth::text(arg.field("id").unwrap_or(&Value::Nil));
        let root = active_root().await?;
        work(move || open(&root, &id)).await?;
        Ok(Value::Nil)
    });
    host.async_action("library.preview", |arg| async move {
        let id = crate::auth::text(arg.field("id").unwrap_or(&Value::Nil));
        let root = active_root().await?;
        let doc = work(move || preview(&root, &id)).await?;
        Ok(chat::json_value(doc))
    });
}

async fn active_root() -> Result<PathBuf, String> {
    let scope = crate::sessions::current_locator()
        .await
        .ok_or("Workspace is unavailable")?;
    let data = engine::data_dir().ok_or("Library storage is unavailable")?;
    Ok(data.join("library").join(scope))
}

async fn work<T: Send + 'static>(
    f: impl FnOnce() -> Result<T, String> + Send + 'static,
) -> Result<T, String> {
    chat::off_thread(f)
        .await
        .ok_or_else(|| "Library storage could not be accessed".to_owned())?
}

fn changed() {
    let revision = REVISION.with(|value| {
        value.set(value.get() + 1);
        value.get()
    });
    VIEWS.with(|views| {
        for view in views.borrow().iter() {
            view.set(Value::from(revision as f64));
        }
    });
}

pub(crate) fn remember(candidates: Vec<Candidate>) {
    if !candidates.is_empty() {
        engine::get().spawn(async move {
            if let Ok(root) = active_root().await {
                collect(&root, candidates).await;
            }
        });
    }
}

async fn scan(root: &Path) {
    // Read a single reset per conversation. Even a very long chat releases
    // its watch before the next chat is visited.
    let Some(rpc) = engine::get().current() else {
        return;
    };
    let mut catalog = chat::library_chats();
    // The shell and transcript use separate startup watches.
    for _ in 0..20 {
        if catalog.is_some() || rpc.is_closed() {
            break;
        }
        zgx::timer::sleep(Duration::from_millis(100)).await;
        catalog = chat::library_chats();
    }
    let Some(mut chats) = catalog else { return };
    chats.sort_by(|a, b| b.updated_at.cmp(&a.updated_at).then(a.id.cmp(&b.id)));
    for chat in chats {
        if rpc.is_closed() || active_root().await.as_deref().ok() != Some(root) {
            break;
        }
        let (tx, mut rx) = zgx::task::latest();
        let tx = Rc::new(tx);
        let report = tx.clone();
        let finished = tx.clone();
        let watch = rpc.watch_ending(
            "WatchDocMessages",
            json!({ "chatId": chat.id }),
            move |mut frame| {
                if let Some(reset) = frame
                    .get_mut("reset")
                    .and_then(|reset| reset.as_array_mut())
                {
                    report.send(std::mem::take(reset));
                }
            },
            move |_| {
                finished.send(Vec::new());
            },
        );
        engine::get().spawn(async move {
            zgx::timer::sleep(Duration::from_secs(15)).await;
            tx.send(Vec::new());
        });
        let entries = rx.recv().await.unwrap_or_default();
        drop(watch);
        let candidates = entries
            .iter()
            .flat_map(|entry| artifacts(&chat, entry))
            .collect();
        collect(root, candidates).await;
    }
}

pub(crate) fn artifacts(chat: &Chat, entry: &Json) -> Vec<Candidate> {
    let Some(message) = entry["id"].as_str() else {
        return Vec::new();
    };
    let role = entry["role"].as_str();
    if !matches!(role, Some("user" | "assistant")) || entry["status"] == "streaming" {
        return Vec::new();
    }
    let created = entry["createdAt"].as_u64().unwrap_or_default();
    let text = chat::entry_text(entry);
    let mut output = Vec::new();
    let mut seen = HashSet::new();
    let mut add = |path: &str, label: &str, source: &'static str, uploaded| {
        if path.is_empty() || !seen.insert(path.to_owned()) {
            return;
        }
        let kind = if source == "reference" {
            "website"
        } else {
            kind(path)
        };
        let name = if label.trim().is_empty() {
            filename(path)
        } else {
            label.trim()
        };
        let key =
            serde_json::to_vec(&[chat.id.as_str(), message, source, path]).unwrap_or_default();
        output.push(Candidate {
            artifact: Artifact {
                id: format!("{:x}", Sha256::digest(key)),
                name: name.chars().take(240).collect(),
                source,
                kind,
                chat: chat.id.clone(),
                chat_title: chat.title.clone(),
                created,
                url: (source == "reference").then(|| path.to_owned()),
            },
            path: path.to_owned(),
            device: chat.device.clone(),
            message: message.to_owned(),
            uploaded,
        });
    };
    let parts = entry["parts"].as_array().into_iter().flatten();
    let body = match role {
        Some("user") => {
            let (body, paths) = chat::split_attachments(&text);
            for path in &paths {
                add(
                    path,
                    zeron_proto::attachment_mentions::attachment_display_name(filename(path)),
                    "attached",
                    true,
                );
            }
            for part in parts.filter(|part| part["kind"] == "image") {
                if let Some(path) = part["path"].as_str() {
                    add(
                        path,
                        part["name"].as_str().unwrap_or_default(),
                        "attached",
                        true,
                    );
                }
            }
            body
        }
        Some("assistant") => {
            for part in
                parts.filter(|part| matches!(part["kind"].as_str(), Some("image" | "visual")))
            {
                if let Some(path) = part["path"].as_str() {
                    add(
                        path,
                        part["name"]
                            .as_str()
                            .or(part["title"].as_str())
                            .unwrap_or_default(),
                        "created",
                        true,
                    );
                }
            }
            text
        }
        _ => return output,
    };

    for (url, label) in zeron_proto::artifact_links::links(&body) {
        if web_url(&url) {
            add(
                &url,
                if label.is_empty() { &url } else { &label },
                "reference",
                false,
            );
        } else if entry["role"] == "assistant"
            && let Some(path) = zeron_proto::artifact_links::file_path(&url)
            && (extension(&path) != "bin"
                || url.starts_with("sandbox:")
                || url.starts_with("file://"))
        {
            add(&path, &label, "created", false);
        }
    }
    output
}

fn web_url(url: &str) -> bool {
    let authority = url
        .split_once("://")
        .map(|(_, rest)| rest.split(['/', '?', '#']).next().unwrap_or_default());
    crate::plugins::surfaces::web_link(url) && authority.is_some_and(|host| !host.contains('@'))
}

fn filename(path: &str) -> &str {
    path.rsplit(['/', '\\']).next().unwrap_or(path)
}

fn extension(path: &str) -> String {
    filename(path)
        .rsplit_once('.')
        .map(|(_, ext)| ext)
        .filter(|ext| {
            !ext.is_empty() && ext.len() <= 12 && ext.bytes().all(|b| b.is_ascii_alphanumeric())
        })
        .unwrap_or("bin")
        .to_ascii_lowercase()
}

fn kind(path: &str) -> &'static str {
    match extension(path).as_str() {
        "pdf" => "pdf",
        "doc" | "docx" | "odt" | "rtf" | "txt" | "md" => "document",
        "xlsx" | "xls" | "ods" | "csv" | "tsv" => "spreadsheet",
        "ppt" | "pptx" | "odp" => "presentation",
        "png" | "jpg" | "jpeg" | "gif" | "webp" | "avif" | "bmp" | "svg" => "image",
        "html" | "htm" => "website",
        "mp4" | "webm" | "mov" | "mkv" => "video",
        "mp3" | "wav" | "ogg" | "m4a" | "flac" => "audio",
        "zip" | "7z" | "tar" | "gz" => "archive",
        "json" | "xml" | "yaml" | "yml" => "data",
        _ => "file",
    }
}

async fn collect(root: &Path, candidates: Vec<Candidate>) {
    if candidates.is_empty() {
        return;
    }
    let scope = root.to_owned();
    let Some(known) = work(move || known(&scope)).await.ok() else {
        return;
    };
    let mut updated = false;
    for candidate in candidates {
        let key = (root.to_owned(), candidate.artifact.id.clone());
        if known.contains(&key.1) || !IN_FLIGHT.with(|held| held.borrow_mut().insert(key.clone())) {
            continue;
        }
        let _guard = ImportGuard(key);
        if active_root().await.as_deref().ok() != Some(root) {
            break;
        }
        let result = if candidate.artifact.url.is_some() {
            Ok(None)
        } else {
            read_candidate(&candidate).await.map(Some)
        };
        if let Ok(bytes) = result {
            let root = root.to_owned();
            updated |= work(move || save(&root, candidate, bytes))
                .await
                .unwrap_or(false);
        }
    }
    if updated {
        changed();
    }
}

async fn read_candidate(candidate: &Candidate) -> Result<Vec<u8>, String> {
    if candidate.uploaded {
        if let Ok(bytes) = download(
            candidate,
            "ReadAttachmentChunk",
            candidate.device.as_deref(),
        )
        .await
        {
            return Ok(bytes);
        }
        if candidate.device.is_some()
            && candidate.path.starts_with("pending://")
            && let Ok(bytes) = download(candidate, "ReadAttachmentChunk", None).await
        {
            return Ok(bytes);
        }
    }
    download(
        candidate,
        "ReadChatArtifactChunk",
        candidate.device.as_deref(),
    )
    .await
}

async fn download(
    candidate: &Candidate,
    method: &str,
    device: Option<&str>,
) -> Result<Vec<u8>, String> {
    let mut params = json!({ "path": candidate.path });
    if method == "ReadChatArtifactChunk" {
        params["chatId"] = json!(candidate.artifact.chat);
        params["messageId"] = json!(candidate.message);
    }
    if let Some(device) = device {
        params["targetDeviceId"] = json!(device);
    }
    let mut bytes = Vec::new();
    loop {
        params["offset"] = json!(bytes.len());
        let chunk = engine::get().call_soon(method, params.clone()).await?;
        let data = STANDARD
            .decode(chunk["data"].as_str().ok_or("Missing artifact chunk")?)
            .map_err(|e| e.to_string())?;
        let next = bytes.len() + data.len();
        let done = chunk["done"].as_bool() == Some(true);
        if next > MAX_BYTES
            || chunk["nextOffset"].as_u64() != Some(next as u64)
            || (!done && data.is_empty())
        {
            return Err("Invalid artifact chunk".to_owned());
        }
        bytes.extend(data);
        if done {
            return Ok(bytes);
        }
    }
}

fn db(root: &Path) -> Result<Connection, String> {
    fs::create_dir_all(root).map_err(|e| e.to_string())?;
    let db = Connection::open(root.join("index.sqlite3")).map_err(|e| e.to_string())?;
    db.busy_timeout(Duration::from_secs(3))
        .map_err(|e| e.to_string())?;
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS artifacts (
        id TEXT PRIMARY KEY, created INTEGER NOT NULL, item TEXT NOT NULL, file TEXT
    );",
    )
    .map_err(|e| e.to_string())?;
    Ok(db)
}

fn known(root: &Path) -> Result<HashSet<String>, String> {
    let db = db(root)?;
    let mut stmt = db
        .prepare("SELECT id FROM artifacts")
        .map_err(|e| e.to_string())?;
    let rows = stmt
        .query_map([], |row| row.get(0))
        .map_err(|e| e.to_string())?;
    rows.collect::<Result<_, _>>().map_err(|e| e.to_string())
}

fn save(root: &Path, candidate: Candidate, bytes: Option<Vec<u8>>) -> Result<bool, String> {
    let mut item = serde_json::to_value(&candidate.artifact).map_err(|e| e.to_string())?;
    if let Some(url) = &candidate.artifact.url {
        item["excerpt"] = json!(
            url.split_once("://")
                .map(|(_, rest)| rest.split('/').next().unwrap_or_default())
        );
    }
    let mut file = None;
    if let Some(bytes) = bytes {
        let ext = extension(&candidate.path);
        let key = format!("{:x}.{ext}", Sha256::digest(&bytes));
        let directory = root.join("files");
        fs::create_dir_all(&directory).map_err(|e| e.to_string())?;
        let destination = directory.join(&key);
        if !destination.is_file() {
            let staging = directory.join(format!("{}.part", chat::new_id()));
            let result =
                fs::write(&staging, &bytes).and_then(|()| fs::rename(&staging, &destination));
            if let Err(error) = result {
                let _ = fs::remove_file(&staging);
                if !destination.is_file() {
                    return Err(error.to_string());
                }
            }
        }
        item["size"] = json!(bytes.len());
        item["filename"] = json!(filename(&candidate.path));
        if matches!(
            ext.as_str(),
            "txt" | "md" | "csv" | "tsv" | "json" | "yaml" | "yml"
        ) {
            let preview = String::from_utf8_lossy(&bytes[..bytes.len().min(2048)]);
            item["excerpt"] = json!(
                preview
                    .lines()
                    .take(5)
                    .map(|line| line
                        .chars()
                        .filter(|c| !c.is_control())
                        .take(100)
                        .collect::<String>())
                    .collect::<Vec<_>>()
                    .join("\n")
            );
        }
        if matches!(
            ext.as_str(),
            "png" | "jpeg" | "jpg" | "webp" | "gif" | "bmp" | "avif"
        ) {
            item["thumbnail"] = json!(true);
        }
        file = Some(key);
    }
    let db = db(root)?;
    db.execute(
        "INSERT OR IGNORE INTO artifacts (id, created, item, file) VALUES (?1, ?2, ?3, ?4)",
        params![
            candidate.artifact.id,
            candidate.artifact.created,
            item.to_string(),
            file
        ],
    )
    .map(|count| count > 0)
    .map_err(|e| e.to_string())
}

fn stored(root: &Path) -> Result<Vec<Json>, String> {
    let db = db(root)?;
    let mut stmt = db
        .prepare("SELECT item, file FROM artifacts ORDER BY created DESC, id")
        .map_err(|e| e.to_string())?;
    let mut rows = stmt.query([]).map_err(|e| e.to_string())?;
    let mut list = Vec::new();
    while let Some(row) = rows.next().map_err(|e| e.to_string())? {
        let json: String = row.get(0).map_err(|e| e.to_string())?;
        let mut item: Json = serde_json::from_str(&json).map_err(|e| e.to_string())?;
        if item["thumbnail"] == true {
            if let Some(file) = row.get::<_, Option<String>>(1).map_err(|e| e.to_string())? {
                item["thumbnail"] = json!(root.join("files").join(file));
            }
        }
        list.push(item);
    }
    Ok(list)
}

fn lookup(root: &Path, id: &str) -> Result<(Json, Option<String>), String> {
    let db = db(root)?;
    let row: Option<(String, Option<String>)> = db
        .query_row(
            "SELECT item, file FROM artifacts WHERE id = ?1",
            [id],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()
        .map_err(|e| e.to_string())?;
    let (item, file) = row.ok_or("Artifact is unavailable")?;
    Ok((
        serde_json::from_str(&item).map_err(|e| e.to_string())?,
        file,
    ))
}

fn open(root: &Path, id: &str) -> Result<(), String> {
    let (item, file) = lookup(root, id)?;
    if let Some(url) = item["url"].as_str().filter(|url| web_url(url)) {
        return open::that_detached(url).map_err(|e| e.to_string());
    }
    let file = file.ok_or("Artifact file is unavailable")?;
    let directory = root.join("files");
    let path = directory.join(file);
    if !path.is_file() {
        return Err("Artifact file is unavailable".to_owned());
    }
    // Unknown formats (including scripts and executables) are shown in
    // their folder. Library never launches them as programs.
    let path = if kind(&path.to_string_lossy()) == "file" {
        directory
    } else {
        path
    };
    open::that_detached(path).map_err(|e| e.to_string())
}

fn preview(root: &Path, id: &str) -> Result<Json, String> {
    let (item, file) = lookup(root, id)?;
    let file = file.ok_or("Artifact file is unavailable")?;
    let directory = root.join("files").canonicalize().map_err(|e| e.to_string())?;
    let path = directory.join(file).canonicalize().map_err(|e| e.to_string())?;
    if path.parent() != Some(directory.as_path()) || !path.is_file() {
        return Err("Artifact file is unavailable".to_owned());
    }
    let name = item["filename"].as_str().or_else(|| item["name"].as_str()).unwrap_or("Artifact");
    let size = path.metadata().map_err(|e| e.to_string())?.len();
    let ext = extension(&path.to_string_lossy());
    let mut doc = json!({ "path": name, "state": "ready", "size": size });
    match ext.as_str() {
        "png" | "jpeg" | "jpg" | "webp" | "gif" | "bmp" | "avif" => doc["image"] = json!(path),
        "pdf" => {
            let mut signature = [0; 5];
            if fs::File::open(&path).and_then(|mut file| file.read_exact(&mut signature)).is_ok()
                && &signature == b"%PDF-"
                && let Ok(url) = url::Url::from_file_path(&path)
            {
                doc["pdf"] = json!(url.as_str());
            } else {
                doc["state"] = json!("binary");
            }
        }
        _ if size > MAX_PREVIEW_TEXT => doc["state"] = json!("large"),
        _ => {
            let mut bytes = Vec::new();
            fs::File::open(&path)
                .and_then(|file| file.take(MAX_PREVIEW_TEXT + 1).read_to_end(&mut bytes))
                .map_err(|e| e.to_string())?;
            if bytes.len() as u64 > MAX_PREVIEW_TEXT {
                doc["state"] = json!("large");
            } else if let Ok(text) = std::str::from_utf8(&bytes)
                && !text.chars().any(|c| c.is_control() && !matches!(c, '\r' | '\n' | '\t'))
            {
                let text = text.trim_start_matches('\u{feff}');
                let field = if matches!(ext.as_str(), "html" | "htm") && text.len() <= MAX_PREVIEW_HTML {
                    "html"
                } else {
                    "text"
                };
                doc[field] = json!(text);
            } else {
                doc["state"] = json!("binary");
            }
        }
    }
    Ok(doc)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn source_chat() -> Chat {
        Chat {
            id: "chat-1".into(),
            title: "Release planning".into(),
            device: None,
            updated_at: String::new(),
        }
    }

    #[test]
    fn distinguishes_attachments_generated_files_and_website_references() {
        let chat = source_chat();
        let sent = json!({
            "id": "sent", "role": "user", "createdAt": 123,
            "parts": [{ "kind": "text", "text":
                "Review this.\n\nAttached images (local files — open them to view):\n- /uploads/12345678-brief.pdf" }],
        });
        let uploaded = artifacts(&chat, &sent);
        assert_eq!(uploaded.len(), 1);
        assert_eq!(uploaded[0].artifact.name, "brief.pdf");
        assert_eq!(uploaded[0].artifact.source, "attached");

        let reply = json!({
            "id": "reply", "role": "assistant", "status": "complete",
            "parts": [
                { "kind": "text", "text": "[Release notes](sandbox:/work/release%20notes.docx) and [preview](https://example.com/demo). `[sample](sample.pdf)`" },
                { "kind": "image", "path": "/uploads/chart.png", "name": "Chart" }
            ],
        });
        let made = artifacts(&chat, &reply);
        assert_eq!(made.len(), 3);
        assert!(made.iter().any(
            |item| item.path == "/work/release notes.docx" && item.artifact.source == "created"
        ));
        assert!(
            made.iter()
                .any(|item| item.path == "/uploads/chart.png" && item.artifact.kind == "image")
        );
        assert!(
            made.iter()
                .any(|item| item.artifact.url.as_deref() == Some("https://example.com/demo"))
        );
    }

    #[test]
    fn saved_files_are_independent_of_the_original_and_deduplicated() {
        let folder = tempfile::tempdir().unwrap();
        let root = folder.path().join("library");
        let original = folder.path().join("draft.txt");
        fs::write(&original, "Original draft").unwrap();
        let chat = source_chat();
        let entry = json!({
            "id": "reply", "role": "assistant", "createdAt": 456,
            "parts": [{ "kind": "text", "text": "[Draft](draft.txt)" }],
        });
        let candidate = || artifacts(&chat, &entry).pop().unwrap();
        let id = candidate().artifact.id;
        let bytes = fs::read(&original).unwrap();
        assert!(save(&root, candidate(), Some(bytes.clone())).unwrap());
        assert!(!save(&root, candidate(), Some(bytes)).unwrap());

        fs::remove_file(original).unwrap();
        let doc = preview(&root, &id).unwrap();
        assert_eq!(doc["path"], "draft.txt");
        assert_eq!(doc["text"], "Original draft");
        let (item, file) = lookup(&root, &id).unwrap();
        assert_eq!(item["chat_title"], "Release planning");
        assert_eq!(
            fs::read(root.join("files").join(file.unwrap())).unwrap(),
            b"Original draft"
        );
        assert_eq!(stored(&root).unwrap().len(), 1);
        assert!(
            stored(&folder.path().join("other-workspace"))
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn previews_supported_snapshots_and_keeps_unsupported_files_binary() {
        let folder = tempfile::tempdir().unwrap();
        let chat = source_chat();
        for (name, bytes, field) in [
            ("mockup.html", b"<p>Mockup</p>".as_slice(), "html"),
            ("report.pdf", b"%PDF-1.7".as_slice(), "pdf"),
            ("report.docx", b"PK\0package".as_slice(), "binary"),
            ("renamed.pdf", b"<p>Fake PDF</p>".as_slice(), "binary"),
        ] {
            let entry = json!({ "id": name, "role": "assistant", "parts": [
                { "kind": "text", "text": format!("[Open]({name})") }
            ] });
            let candidate = artifacts(&chat, &entry).pop().unwrap();
            let id = candidate.artifact.id.clone();
            assert!(save(folder.path(), candidate, Some(bytes.to_vec())).unwrap());
            let doc = preview(folder.path(), &id).unwrap();
            if field == "binary" {
                assert_eq!(doc["state"], "binary");
            } else {
                assert!(doc[field].is_string(), "{name}: {doc}");
            }
        }
    }
}
