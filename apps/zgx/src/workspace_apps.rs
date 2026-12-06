//! Apps that can open a local checkout, discovered off the UI thread.

use std::path::{Path, PathBuf};
use zgx_script::Value;

fn icon_cache_dir(data_dir: Option<PathBuf>) -> PathBuf {
    let base = match data_dir {
        Some(dir) if dir.is_absolute() => dir,
        Some(dir) => std::env::current_dir()
            .map(|cwd| cwd.join(&dir))
            .unwrap_or_else(|_| std::env::temp_dir().join(dir)),
        None => std::env::temp_dir(),
    };
    base.join("zeron-open-in-icons")
}

pub(crate) async fn list() -> Result<Value, String> {
    let (tx, mut rx) = zgx::task::latest();
    let cache = icon_cache_dir(crate::engine::data_dir());
    std::thread::spawn(move || {
        tx.send(platform::discover(&cache));
    });
    let apps = rx.recv().await.ok_or("Could not look up installed apps")?;
    Ok(Value::List(
        apps.into_iter()
            .map(|(id, name, icon)| {
                Value::record([
                    ("id", Value::from(id.as_str())),
                    ("name", Value::from(name.as_str())),
                    (
                        "image",
                        icon.as_deref().map(Value::from).unwrap_or(Value::Nil),
                    ),
                ])
            })
            .collect::<Vec<_>>()
            .into(),
    ))
}

pub(crate) fn open(id: &str, path: &Path) -> std::io::Result<()> {
    if id == "external" {
        return open::that_detached(path);
    }
    platform::launch(id, path)
}

#[cfg(windows)]
mod platform {
    use sha2::{Digest, Sha256};
    use std::{
        io,
        os::windows::process::CommandExt,
        path::{Path, PathBuf},
        process::{Command, Stdio},
        sync::Mutex,
    };

    const NO_WINDOW: u32 = 0x08000000;
    static APPS: Mutex<Vec<(String, PathBuf)>> = Mutex::new(Vec::new());

    pub(super) fn discover(cache: &Path) -> Vec<(String, String, Option<String>)> {
        let output = Command::new("powershell.exe")
            .args([
                "-NoLogo",
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                include_str!("workspace_apps_windows.ps1"),
            ])
            .env("ZERON_OPEN_IN_ICON_CACHE", cache)
            .creation_flags(NO_WINDOW)
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output();
        let entries: Vec<serde_json::Value> = output
            .ok()
            .filter(|out| out.status.success())
            .and_then(|out| serde_json::from_slice(&out.stdout).ok())
            .unwrap_or_default();
        let mut launchers = Vec::new();
        let mut rows = Vec::new();
        for entry in entries {
            let (Some(name), Some(path)) = (entry["name"].as_str(), entry["path"].as_str()) else {
                continue;
            };
            let launcher = PathBuf::from(path);
            let id = if launcher
                .file_stem()
                .is_some_and(|stem| stem.eq_ignore_ascii_case("explorer"))
            {
                "external".to_owned()
            } else {
                format!("{:x}", Sha256::digest(path.to_lowercase().as_bytes()))
            };
            let icon = entry["icon"]
                .as_str()
                .filter(|raw| !raw.is_empty())
                .map(|raw| {
                    let icon_path = Path::new(raw);
                    if icon_path.is_absolute() {
                        raw.to_owned()
                    } else {
                        cache
                            .join(icon_path.file_name().unwrap_or(icon_path.as_os_str()))
                            .to_string_lossy()
                            .into_owned()
                    }
                });
            rows.push((id.clone(), name.to_owned(), icon));
            launchers.push((id, launcher));
        }
        *APPS.lock().unwrap_or_else(|error| error.into_inner()) = launchers;
        rows
    }

    pub(super) fn launch(id: &str, path: &Path) -> io::Result<()> {
        let launcher = APPS
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .iter()
            .find(|(key, _)| key == id)
            .map(|(_, launcher)| launcher.clone())
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::NotFound,
                    "The selected app is no longer available",
                )
            })?;
        let mut command = Command::new(&launcher);
        let stem = launcher
            .file_stem()
            .unwrap_or_default()
            .to_string_lossy()
            .to_ascii_lowercase();
        // Windows APIs also return extended UNC paths, which generic launchers can
        // use but some editors reject. Launch them with the original drive syntax.
        let path = path.to_string_lossy();
        let path = if let Some(unc) = path.strip_prefix(r"\\?\UNC\") {
            format!(r"\\{unc}")
        } else {
            path.strip_prefix(r"\\?\").unwrap_or(&path).to_owned()
        };
        match stem.as_str() {
            "git-bash" => {
                command.arg(format!("--cd={path}"));
            }
            "wsl" => {
                command.args(["--cd", &path]);
            }
            "wt" | "windowsterminal" => {
                command.args(["-d", &path]);
            }
            _ => {
                command.arg(&path);
            }
        }
        let mut child = command
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?;
        std::thread::spawn(move || child.wait());
        Ok(())
    }
}

#[cfg(not(windows))]
mod platform {
    use std::{io, path::Path};

    pub(super) fn discover(_: &Path) -> Vec<(String, String, Option<String>)> {
        Vec::new()
    }

    pub(super) fn launch(_: &str, _: &Path) -> io::Result<()> {
        Err(io::Error::new(
            io::ErrorKind::NotFound,
            "The selected app is not available",
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::icon_cache_dir;
    use std::path::PathBuf;

    #[test]
    fn icon_cache_dir_resolves_relative_data_dir() {
        let dir = icon_cache_dir(Some(PathBuf::from(".zeron-staging")));
        assert!(dir.is_absolute(), "expected absolute path, got {dir:?}");
        assert!(dir.ends_with(PathBuf::from(".zeron-staging").join("zeron-open-in-icons")));
    }

    #[test]
    fn icon_cache_dir_falls_back_to_absolute_temp_dir() {
        let dir = icon_cache_dir(None);
        assert!(dir.is_absolute(), "expected absolute path, got {dir:?}");
        assert_eq!(dir.file_name().and_then(|n| n.to_str()), Some("zeron-open-in-icons"));
    }
}
