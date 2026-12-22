use anyhow::{Context, Result, bail, ensure};
use media_fixup::{
    App::{self, *},
    Client, encode,
};
use serde::Deserialize;
use serde_json::{Value as V, json};
use std::{collections::BTreeMap, env, path::Path, process::Command};
use time::{OffsetDateTime, format_description::well_known::Rfc3339};

const USAGE: &str = "Usage: spudbox-media search QUERY | queue | request movie|tv TMDB_ID [all|1,2] | status|retry|rescan movie|tv TMDB_ID";

fn rows(v: &V) -> Result<&[V]> {
    v.as_array()
        .map(Vec::as_slice)
        .context("expected list from server")
}
fn number(v: &V) -> Result<u64> {
    v.as_u64().context("missing numeric field")
}
fn text(v: &V) -> &str {
    v.as_str().unwrap_or("")
}
fn title(v: &V) -> &str {
    v["title"].as_str().unwrap_or_else(|| text(&v["name"]))
}
fn year(v: &V) -> &str {
    v["releaseDate"]
        .as_str()
        .or(v["firstAirDate"].as_str())
        .and_then(|d| d.get(..4))
        .unwrap_or("no date")
}
fn status(v: &V) -> &str {
    match v.as_u64() {
        None | Some(1) => "not requested",
        Some(2) => "requested, waiting for approval",
        Some(3) => "requested, not in Plex yet",
        Some(4) => "partly in Plex",
        Some(5) => "in Plex",
        Some(6) => "deleted",
        _ => "unknown",
    }
}

fn search(c: &Client, q: &str) -> Result<()> {
    let results = c.get(
        Seerr,
        &format!("/search?query={}&page=1", encode(q.as_bytes())),
    )?;
    for v in rows(&results["results"])?
        .iter()
        .filter(|v| matches!(text(&v["mediaType"]), "movie" | "tv"))
        .take(10)
    {
        println!(
            "{}\t{}\t{} ({})\t{}\t{:.110}",
            text(&v["mediaType"]),
            number(&v["id"])?,
            title(v),
            year(v),
            status(&v["mediaInfo"]["status"]),
            text(&v["overview"])
        );
    }
    Ok(())
}

fn free_space() -> Result<()> {
    let df = Command::new("df")
        .args(["-h", "--output=avail", "--", &env::var("STORAGE_DIR")?])
        .output()?;
    ensure!(df.status.success(), "couldn't check free space");
    println!(
        "Free space on the media disks: {}",
        std::str::from_utf8(&df.stdout)?
            .lines()
            .last()
            .unwrap_or("")
            .trim()
    );
    Ok(())
}

fn queue(c: &Client, app: App, id: Option<u64>) -> Result<bool> {
    let (kind, field, entity, params) = if app == Radarr {
        ("movie", "movieId", "movie", "includeMovie=true")
    } else {
        (
            "tv",
            "seriesId",
            "series",
            "includeSeries=true&includeEpisode=true",
        )
    };
    let q = c.get(app, &format!("/queue?pageSize=200&{params}"))?;
    let mut any = false;
    for item in rows(&q["records"])?
        .iter()
        .filter(|r| id.is_none() || r[field].as_u64() == id)
    {
        any = true;
        let size = item["size"].as_f64().unwrap_or_default();
        let pct = if size > 0.0 {
            ((size - item["sizeleft"].as_f64().unwrap_or(size)) * 100.0 / size).floor()
        } else {
            0.0
        };
        let state = item["trackedDownloadState"]
            .as_str()
            .unwrap_or_else(|| text(&item["status"]));
        let name = item[entity]["title"]
            .as_str()
            .unwrap_or_else(|| title(item));
        print!("{kind}  {name}");
        let ep = &item["episode"];
        if !ep.is_null() {
            print!(" S{}E{}", ep["seasonNumber"], ep["episodeNumber"])
        }
        print!(": {state} {pct}% of {:.1} GB", size / 1e9);
        if let Some(left) = item["timeleft"].as_str() {
            print!(", {left} left")
        }
        for msg in item["statusMessages"].as_array().into_iter().flatten() {
            for m in msg["messages"].as_array().into_iter().flatten() {
                print!(" ({})", text(m))
            }
        }
        println!();
    }
    Ok(any)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Episode {
    id: u64,
    season_number: u64,
    has_file: bool,
    monitored: bool,
    air_date_utc: Option<String>,
}
impl Episode {
    fn aired(&self, now: OffsetDateTime) -> Result<bool> {
        Ok(self
            .air_date_utc
            .as_ref()
            .map(|date| OffsetDateTime::parse(date, &Rfc3339))
            .transpose()?
            .is_some_and(|d| d <= now))
    }
}

fn episodes(c: &Client, id: u64) -> Result<Vec<Episode>> {
    Ok(serde_json::from_value(
        c.get(Sonarr, &format!("/episode?seriesId={id}"))?,
    )?)
}

fn tv_status(c: &Client, series: &V, in_plex: bool, tmdb: u64) -> Result<()> {
    let id = number(&series["id"])?;
    let now = OffsetDateTime::now_utc();
    let mut counts = BTreeMap::new();
    for ep in episodes(c, id)?.iter().filter(|ep| ep.season_number > 0) {
        let (files, aired, unmonitored) = counts.entry(ep.season_number).or_insert((0, 0, 0));
        if ep.aired(now)? {
            *aired += 1;
            if ep.has_file {
                *files += 1
            } else if !ep.monitored {
                *unmonitored += 1
            }
        }
    }
    let mut wanted = vec![];
    for (n, (files, aired, unmonitored)) in &counts {
        println!(
            "Sonarr season {n}: {files} of {aired} aired episodes on disk, {unmonitored} missing and unmonitored."
        );
        if *unmonitored > 0 {
            wanted.push(n.to_string())
        }
    }
    let queued = queue(c, Sonarr, Some(id))?;
    if !wanted.is_empty() {
        println!(
            "Monitor and search with spudbox-media request tv {tmdb} {}",
            wanted.join(",")
        )
    } else if !queued && counts.values().any(|(f, a, _)| f < a) {
        println!("Nothing downloading for missing episodes. Try spudbox-media retry tv {tmdb}")
    }
    if !in_plex
        && series["statistics"]["episodeFileCount"]
            .as_u64()
            .unwrap_or_default()
            > 0
    {
        println!("Episodes on disk. Try spudbox-media rescan tv {tmdb}")
    }
    Ok(())
}

// Compute the complete set of changes before sending anything. Preserve unknown
// fields on PUT because Sonarr requires a full series document.
fn tv_plan(
    mut series: V,
    episodes: &[Episode],
    seasons: Option<&[u64]>,
    now: OffsetDateTime,
) -> Result<Vec<(&'static str, String, V)>> {
    let id = number(&series["id"])?;
    let mut wanted = vec![];
    let mut changed = false;
    for season in series["seasons"]
        .as_array_mut()
        .context("missing seasons")?
    {
        let n = number(&season["seasonNumber"])?;
        if seasons.map_or(n > 0, |ns| ns.contains(&n)) {
            wanted.push(n);
            if season["monitored"] == false {
                season["monitored"] = json!(true);
                changed = true
            }
        }
    }
    ensure!(
        seasons.is_none_or(|ns| ns.iter().all(|n| wanted.contains(n))),
        "unknown season"
    );
    let mut monitor = vec![];
    let mut missing = vec![];
    for ep in episodes
        .iter()
        .filter(|ep| !ep.has_file && wanted.contains(&ep.season_number))
    {
        if !ep.monitored {
            monitor.push(ep.id)
        }
        if ep.aired(now)? {
            missing.push(ep.id)
        }
    }
    let mut plan = vec![];
    if changed {
        plan.push(("PUT", format!("/series/{id}"), series))
    }
    if !monitor.is_empty() {
        plan.push((
            "PUT",
            "/episode/monitor".into(),
            json!({"episodeIds":monitor,"monitored":true}),
        ))
    }
    if !missing.is_empty() {
        plan.push((
            "POST",
            "/command".into(),
            json!({"name":"EpisodeSearch","episodeIds":missing}),
        ))
    }
    Ok(plan)
}

fn plex_find(c: &Client, kind: &str, name: &str, tmdb: u64) -> Result<Option<V>> {
    let guid = format!("tmdb://{tmdb}");
    for lib in c.libraries()?.iter().filter(|l| l.kind == kind) {
        let response = c.get(
            Plex,
            &format!(
                "/library/sections/{}/all?title={}&includeGuids=1",
                lib.key,
                encode(name.as_bytes())
            ),
        )?;
        let media = response
            .get("MediaContainer")
            .context("missing Plex container")?;
        if media["size"] == 0 {
            continue;
        }
        for v in rows(&media["Metadata"])? {
            if v["Guid"]
                .as_array()
                .into_iter()
                .flatten()
                .any(|g| g["id"] == guid)
            {
                return Ok(Some(v.clone()));
            }
        }
    }
    Ok(None)
}

fn request_new(
    c: &Client,
    kind: &str,
    tmdb: u64,
    info: &V,
    seasons: Option<Vec<u64>>,
) -> Result<()> {
    if matches!(info["status"].as_u64(), Some(2..=5)) {
        let id = number(&info["id"])?;
        c.change(Seerr, "DELETE", &format!("/media/{id}"), None)?;
        println!("Clear stale Jellyseerr record.");
    }
    let mut request = json!({"mediaType":kind,"mediaId":tmdb});
    if kind == "tv" {
        request["seasons"] = seasons.map_or(json!("all"), |s| json!(s))
    }
    let out = c.change(Seerr, "POST", "/request", Some(&request))?;
    if !out.is_null() {
        println!(
            "Jellyseerr request {}: {}",
            out["id"],
            match out["status"].as_u64() {
                Some(2) => "approved",
                Some(1) => "waiting for approval",
                _ => "submitted",
            }
        );
    }
    Ok(())
}

fn request_tv(c: &Client, v: &V, seasons: Option<Vec<u64>>) -> Result<()> {
    let id = number(&v["id"])?;
    let plan = tv_plan(
        v.clone(),
        &episodes(c, id)?,
        seasons.as_deref(),
        OffsetDateTime::now_utc(),
    )?;
    if plan.is_empty() {
        println!("No missing aired episodes to search for.")
    }
    for (method, path, body) in plan {
        c.change(Sonarr, method, &path, Some(&body))?;
        match path.as_str() {
            "/episode/monitor" => println!(
                "Monitor {} missing episodes.",
                rows(&body["episodeIds"])?.len()
            ),
            "/command" => println!(
                "Search for {} missing aired episodes.",
                rows(&body["episodeIds"])?.len()
            ),
            _ => println!("Monitor selected seasons."),
        }
    }
    Ok(())
}

fn existing_movie(c: &Client, cmd: &str, v: &V, tmdb: u64, name: &str) -> Result<()> {
    let id = number(&v["id"])?;
    if v["hasFile"].as_bool().context("missing hasFile")? {
        println!(
            "Downloaded to {}. Try spudbox-media rescan movie {tmdb}",
            text(&v["path"])
        );
    } else if !queue(c, Radarr, Some(id))? {
        if cmd == "status" {
            if v["isAvailable"] == false {
                println!(
                    "Not released yet. Cinema: {} Digital: {} Physical: {}",
                    text(&v["inCinemas"]),
                    text(&v["digitalRelease"]),
                    text(&v["physicalRelease"])
                )
            } else {
                println!("No release grabbed yet. Try spudbox-media retry movie {tmdb}")
            }
        } else {
            if v["monitored"] == false {
                let mut update = v.clone();
                update["monitored"] = json!(true);
                c.change(Radarr, "PUT", &format!("/movie/{id}"), Some(&update))?;
            }
            c.command(Radarr, json!({"name":"MoviesSearch","movieIds":[id]}))?;
            println!("Search Radarr for {name}.");
        }
    }
    Ok(())
}

fn handle(c: &Client, cmd: &str, kind: &str, tmdb: u64, seasons: Option<Vec<u64>>) -> Result<()> {
    let movie = kind == "movie";
    let app = if movie { Radarr } else { Sonarr };
    let plex_kind = if movie { "movie" } else { "show" };
    let detail = if !movie || matches!(cmd, "request" | "status") {
        c.get(Seerr, &format!("/{kind}/{tmdb}"))?
    } else {
        V::Null
    };
    let query = if movie {
        format!("/movie?tmdbId={tmdb}")
    } else {
        let tvdb = number(&detail["externalIds"]["tvdbId"]).context("no TVDB ID for this show")?;
        format!("/series?tvdbId={tvdb}")
    };
    let catalog = c.get(app, &query)?;
    let matches = rows(&catalog)?;
    ensure!(matches.len() <= 1, "ambiguous {app:?} response");
    let item = matches.first();
    if matches!(cmd, "retry" | "rescan") {
        let v = item.context("Not in Radarr/Sonarr yet. Request it first.")?;
        if cmd == "retry" {
            let id = number(&v["id"])?;
            c.command(
                app,
                if movie {
                    json!({"name":"MoviesSearch","movieIds":[id]})
                } else {
                    json!({"name":"SeriesSearch","seriesId":id})
                },
            )?;
            println!("Search for {}", title(v));
        } else {
            let path = v["path"].as_str().context("missing path")?;
            c.refresh(&c.libraries()?, plex_kind, Path::new(path))?;
            println!("Plex rescan for {path}");
        }
        return Ok(());
    }
    let name = title(&detail);
    ensure!(!name.is_empty(), "no title returned");
    let info = &detail["mediaInfo"];
    println!("{name} ({}): {}", year(&detail), status(&info["status"]));
    if cmd == "status" && !movie {
        for s in rows(&detail["seasons"])? {
            if s["seasonNumber"] == 0 {
                continue;
            }
            let state = info["seasons"]
                .as_array()
                .into_iter()
                .flatten()
                .find(|i| i["seasonNumber"] == s["seasonNumber"]);
            println!(
                "Season {} ({} episodes): {}",
                s["seasonNumber"],
                s["episodeCount"],
                status(&state.unwrap_or(&V::Null)["status"])
            );
        }
    }
    let plex = if movie || cmd == "status" || item.is_none() {
        plex_find(c, plex_kind, name, tmdb)?
    } else {
        None
    };
    if let Some(v) = &plex {
        if movie {
            let added = v["addedAt"]
                .as_i64()
                .and_then(|t| OffsetDateTime::from_unix_timestamp(t).ok())
                .map(|t| format!(" (added {})", t.date()))
                .unwrap_or_default();
            println!("Already playable in Plex: {}{added}", title(v));
            return Ok(());
        }
        println!("In Plex: {} episodes.", v["leafCount"]);
    }
    let Some(v) = item else {
        if cmd == "status" {
            println!("Not in {app:?}.");
            return Ok(());
        }
        ensure!(
            plex.is_none(),
            "Plex has this show but Sonarr does not. Check its library match before requesting."
        );
        return request_new(c, kind, tmdb, info, seasons);
    };
    if movie {
        existing_movie(c, cmd, v, tmdb, name)
    } else if cmd == "status" {
        tv_status(c, v, plex.is_some(), tmdb)
    } else {
        request_tv(c, v, seasons)
    }
}

fn main() -> Result<()> {
    let c = Client::new(env::var_os("DRY_RUN").is_some_and(|v| !v.is_empty()));
    let args: Vec<_> = env::args().skip(1).collect();
    match args.as_slice() {
        [cmd] if cmd == "--help" => println!("{USAGE}"),
        [cmd] if cmd == "queue" => {
            let movies = queue(&c, Radarr, None)?;
            if !queue(&c, Sonarr, None)? && !movies {
                println!("Nothing downloading.")
            }
            free_space()?;
        }
        [cmd, q @ ..] if cmd == "search" && !q.is_empty() => search(&c, &q.join(" "))?,
        [cmd, kind, id, rest @ ..]
            if matches!(cmd.as_str(), "status" | "request" | "retry" | "rescan")
                && matches!(kind.as_str(), "movie" | "tv") =>
        {
            let seasons = match rest {
                [] => None,
                [s] if cmd == "request" && kind == "tv" => {
                    if s == "all" {
                        None
                    } else {
                        Some(
                            s.split(',')
                                .map(str::parse)
                                .collect::<Result<Vec<u64>, _>>()?,
                        )
                    }
                }
                _ => bail!(USAGE),
            };
            handle(&c, cmd, kind, id.parse()?, seasons)?;
            if cmd == "request" {
                free_space()?
            }
        }
        _ => bail!(USAGE),
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_monitor_missing_and_only_search_aired() -> Result<()> {
        let series = json!({"id":8,"seasons":[{"seasonNumber":1,"monitored":false},{"seasonNumber":2,"monitored":false}]});
        let eps: Vec<Episode> = serde_json::from_value(json!([
            {"id":1,"seasonNumber":1,"monitored":false,"hasFile":false,"airDateUtc":"2000-01-01T00:00:00Z"},
            {"id":2,"seasonNumber":1,"monitored":false,"hasFile":false,"airDateUtc":"2099-01-01T00:00:00Z"},
            {"id":3,"seasonNumber":1,"monitored":false,"hasFile":true},
            {"id":4,"seasonNumber":2,"monitored":false,"hasFile":false}
        ]))?;
        let plan = tv_plan(series, &eps, Some(&[1]), OffsetDateTime::now_utc())?;
        assert_eq!(plan.len(), 3);
        assert_eq!(plan[0].2["seasons"][1]["monitored"], false);
        assert_eq!(plan[1].2["episodeIds"], json!([1, 2]));
        assert_eq!(plan[2].2["episodeIds"], json!([1]));
        Ok(())
    }
}
