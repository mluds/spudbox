// Shared loopback clients. Only change() may issue writes (including Plex's GET refresh).
use anyhow::{Context, Result, ensure};
use percent_encoding::{NON_ALPHANUMERIC, percent_encode};
use serde::Deserialize;
use serde_json::Value;
use std::{
    env, fs,
    path::{Path, PathBuf},
    time::Duration,
};
use ureq::http::Request;

pub mod rescan;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum App {
    Plex,
    Radarr,
    Sonarr,
    Seerr,
}
use App::*;

pub struct Client {
    agent: ureq::Agent,
    dry: bool,
}
impl Client {
    pub fn new(dry: bool) -> Self {
        let config = ureq::Agent::config_builder()
            .proxy(None)
            .max_redirects(0)
            .timeout_global(Some(Duration::from_secs(30)))
            .build();
        Self {
            agent: config.into(),
            dry,
        }
    }

    fn call(&self, app: App, method: &str, path: &str, body: Option<&Value>) -> Result<Vec<u8>> {
        let (port, prefix, key) = match app {
            Plex => ("PLEX_PORT", "", "plex/token"),
            Seerr => ("JELLYSEERR_PORT", "/api/v1", "jellyseerr/api-key"),
            Radarr => ("RADARR_PORT", "/api/v3", "radarr/api-key"),
            Sonarr => ("SONARR_PORT", "/api/v3", "sonarr/api-key"),
        };
        let port: u16 = env::var(port)?.parse()?;
        let file = match env::var_os("CREDENTIALS_DIRECTORY") {
            Some(dir) => PathBuf::from(dir).join(key.replace('/', "-")),
            None => PathBuf::from(env::var("SECRETS_DIR")?).join(key),
        };
        let token =
            fs::read_to_string(file).with_context(|| format!("missing {app:?} credential"))?;
        ensure!(!token.trim().is_empty(), "empty {app:?} credential");
        let header = if app == Plex {
            "X-Plex-Token"
        } else {
            "X-Api-Key"
        };
        let req = Request::builder()
            .method(method)
            .uri(format!("http://127.0.0.1:{port}{prefix}{path}"))
            .header("Accept", "application/json")
            .header(header, token.trim())
            .header("Content-Type", "application/json")
            .body(body.map(Value::to_string).unwrap_or_default())?;
        let mut res = self
            .agent
            .run(req)
            .with_context(|| format!("{app:?} {method} failed"))?;
        ensure!(
            res.status().is_success(),
            "{app:?} returned {}",
            res.status()
        );
        Ok(res
            .body_mut()
            .with_config()
            .limit(128 * 1024 * 1024)
            .read_to_vec()?)
    }

    pub fn get(&self, app: App, path: &str) -> Result<Value> {
        let raw = self.call(app, "GET", path, None)?;
        serde_json::from_slice(&raw).with_context(|| format!("invalid JSON from {app:?}"))
    }

    pub fn change(
        &self,
        app: App,
        method: &str,
        path: &str,
        body: Option<&Value>,
    ) -> Result<Value> {
        if self.dry {
            eprintln!(
                "DRY RUN: {method} {} {path} {}",
                format!("{app:?}").to_lowercase(),
                body.map(Value::to_string).unwrap_or_default()
            );
            return Ok(Value::Null);
        }
        let raw = self.call(app, method, path, body)?;
        if raw.is_empty() || app == Plex {
            return Ok(Value::Null);
        }
        Ok(serde_json::from_slice(&raw)?)
    }

    pub fn command(&self, app: App, cmd: Value) -> Result<()> {
        self.change(app, "POST", "/command", Some(&cmd))?;
        Ok(())
    }

    pub fn libraries(&self) -> Result<Vec<Library>> {
        let data = self.get(Plex, "/library/sections")?;
        Ok(serde_json::from_value(
            data["MediaContainer"]["Directory"].clone(),
        )?)
    }

    pub fn refresh(&self, libs: &[Library], kind: &str, dir: &Path) -> Result<()> {
        let key = section(libs, kind, dir).context("No Plex library holds this path")?;
        self.change(
            Plex,
            "GET",
            &format!(
                "/library/sections/{key}/refresh?path={}",
                encode(dir.as_os_str().as_encoded_bytes())
            ),
            None,
        )?;
        Ok(())
    }
}

pub fn encode(bytes: &[u8]) -> String {
    percent_encode(bytes, NON_ALPHANUMERIC).to_string()
}

#[derive(Deserialize)]
pub struct Library {
    pub key: String,
    #[serde(rename = "type")]
    pub kind: String,
    #[serde(rename = "Location", default)]
    roots: Vec<Location>,
}
#[derive(Deserialize)]
struct Location {
    path: PathBuf,
}

fn section<'a>(libs: &'a [Library], kind: &str, dir: &Path) -> Option<&'a str> {
    libs.iter()
        .filter(|l| l.kind == kind)
        .flat_map(|l| l.roots.iter().map(move |r| (&r.path, l.key.as_str())))
        .filter(|(root, _)| root.is_absolute() && dir.starts_with(root))
        .max_by_key(|(root, _)| root.components().count())
        .map(|(_, key)| key)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn section_matches_components_and_prefers_deepest_root() {
        let libs: Vec<Library> = serde_json::from_value(serde_json::json!([
            {"key":"1","type":"show","Location":[{"path":"/tv"}]},
            {"key":"2","type":"show","Location":[{"path":"/other"},{"path":"/tv/anime"}]},
            {"key":"3","type":"movie","Location":[{"path":"/tv/anime/title"}]}
        ]))
        .unwrap();
        assert_eq!(
            section(&libs, "show", Path::new("/tv/anime/title")),
            Some("2")
        );
        assert_eq!(
            section(&libs, "show", Path::new("/tv/anime2/title")),
            Some("1")
        );
        assert_eq!(section(&libs, "show", Path::new("/tv2/title")), None);
    }
}
