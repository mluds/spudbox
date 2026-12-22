use crate::{
    App::{self, Radarr, Sonarr},
    Client,
};
use anyhow::{Context, Result};
use serde::Deserialize;
use serde_json::json;
use std::{
    collections::BTreeSet,
    env,
    path::{Path, PathBuf},
};

#[derive(Deserialize)]
struct Item {
    id: u64,
    path: PathBuf,
}

#[derive(Default)]
pub struct Batch {
    folders: BTreeSet<PathBuf>,
}
impl Batch {
    pub fn add(&mut self, file: &Path) {
        if let Some(dir) = file.parent() {
            self.folders.insert(dir.to_path_buf());
        }
    }

    // The watcher drains each burst before blocking for the next event.
    // Failures in one app must not prevent the other two from refreshing.
    pub fn flush(&mut self) {
        if self.folders.is_empty() {
            return;
        }
        let dirs = std::mem::take(&mut self.folders);
        let Ok(tv) = env::var("TV_DIR") else {
            eprintln!("Missing TV_DIR for refresh");
            return;
        };
        let client = Client::new(false);
        let libraries = client.libraries();
        if let Err(e) = &libraries {
            eprintln!("Plex libraries: {e:#}")
        }
        for (app, kind, endpoint) in [(Sonarr, "show", "/series"), (Radarr, "movie", "/movie")] {
            let folders: Vec<_> = dirs
                .iter()
                .filter(|d| d.starts_with(&tv) == (app == Sonarr))
                .collect();
            if folders.is_empty() {
                continue;
            }
            if let Ok(libs) = &libraries {
                for dir in &folders {
                    if let Err(e) = client.refresh(libs, kind, dir) {
                        eprintln!("Refresh {}: {e:#}", dir.display());
                    }
                }
            }
            if let Err(e) = rescan(&client, app, endpoint, &folders) {
                eprintln!("{app:?} rescan: {e:#}");
            }
        }
    }
}

fn rescan(client: &Client, app: App, endpoint: &str, dirs: &[&PathBuf]) -> Result<()> {
    let items: Vec<Item> =
        serde_json::from_value(client.get(app, endpoint)?).context("invalid catalog")?;
    let mut issued = BTreeSet::new();
    for dir in dirs {
        let Some(item) = items
            .iter()
            .filter(|item| item.path.is_absolute() && dir.starts_with(&item.path))
            .max_by_key(|item| item.path.components().count())
        else {
            eprintln!("No {app:?} match for {}", dir.display());
            continue;
        };
        if !issued.insert(item.id) {
            continue;
        }
        let command = if app == Sonarr {
            json!({"name":"RescanSeries","seriesId":item.id})
        } else {
            json!({"name":"RescanMovie","movieId":item.id})
        };
        if let Err(e) = client.command(app, command) {
            eprintln!("{app:?} refresh {}: {e:#}", item.id)
        }
    }
    Ok(())
}
