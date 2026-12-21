mod media;
mod watch;

use anyhow::{Context, Result, ensure};
use regex_lite::Regex;
use std::{
    env, fs,
    io::Write,
    os::unix::fs::{MetadataExt, chown},
    path::{Path, PathBuf},
    process::Command,
};

// Check identity again after potentially hours of encoding. A newer import
// at the same path must never be replaced with the older version.
#[derive(PartialEq, Eq, Clone, Copy, Debug)]
struct Stamp(u64, u64, u64, i64, i64);
impl Stamp {
    fn read(path: &Path) -> Result<Self> {
        let m = path.symlink_metadata()?;
        ensure!(m.is_file(), "expected a regular file");
        Ok(Self(m.dev(), m.ino(), m.len(), m.mtime(), m.mtime_nsec()))
    }
}

fn hdr_name(stem: &str) -> Result<String> {
    let mut name = stem.to_string();
    for (pattern, replacement) in [
        (r"(?i)[.](DV|DoVi)[.](HDR)", ".$2"),
        (r"(?i)[.](DV|DoVi)[.]", ".HDR10."),
        (r"(?i)[.]DV-", ".HDR10-"),
        (r"(?i)Dolby[.]Vision[.]HDR10", "HDR10"),
        (r"(?i)Dolby[.]Vision", "HDR10"),
        (r"(?i)[.]MP4[.]", "."),
    ] {
        name = Regex::new(pattern)?
            .replace(&name, replacement)
            .into_owned();
    }
    if name == stem {
        name = Regex::new(r"(?i)[.](H[.]?265|x265|HEVC)")?
            .replace(stem, ".HDR10.$1")
            .into_owned();
    }
    if name == stem {
        name.push_str(".HDR10");
    }
    Ok(name)
}

fn move_new(from: &Path, to: &Path) -> Result<()> {
    // mergerfs rejects RENAME_NOREPLACE. link fails atomically on collision.
    fs::hard_link(from, to).with_context(|| format!("cannot install {}", to.display()))?;
    fs::remove_file(from)?;
    Ok(())
}

fn install(original: &Path, stamp: Stamp, candidate: &Path, target: &Path) -> Result<Stamp> {
    let meta = original.symlink_metadata()?;
    fs::set_permissions(candidate, meta.permissions())?;
    let set_owner = || chown(candidate, Some(meta.uid()), Some(meta.gid()));
    ensure!(
        Stamp::read(original)? == stamp,
        "original changed during processing"
    );
    if target == original {
        set_owner()?;
        fs::rename(candidate, original)?;
    } else {
        // Link while we own the scratch file (protected_hardlinks). The
        // temporary directory drops the scratch link on return.
        fs::hard_link(candidate, target)?;
        set_owner()?;
        ensure!(
            Stamp::read(original)? == stamp,
            "original changed before removal"
        );
        fs::remove_file(original)?;
        if let Err(e) = sidecars(original, target) {
            eprintln!("subtitle rename: {e:#}");
        }
    }
    Stamp::read(target)
}

fn stem(path: &Path) -> Result<&str> {
    path.file_stem()
        .and_then(|s| s.to_str())
        .context("invalid filename")
}

fn sidecars(original: &Path, target: &Path) -> Result<()> {
    let old = stem(original)?;
    let new = stem(target)?;
    if old == new {
        return Ok(());
    }
    for entry in fs::read_dir(original.parent().unwrap())? {
        let entry = entry?;
        if !entry.file_type()?.is_file() {
            continue;
        }
        let name = entry.file_name();
        if let Some(suffix) = name.to_str().and_then(|n| n.strip_prefix(old))
            && suffix.starts_with('.')
            && suffix.ends_with(".srt")
        {
            move_new(
                &entry.path(),
                &target.with_file_name(format!("{new}{suffix}")),
            )?;
        }
    }
    Ok(())
}

fn process(path: &Path, stamp: Stamp) -> Result<Option<(PathBuf, Stamp)>> {
    let mut info = match media::probe(path) {
        Ok(info) => info,
        Err(e) => {
            if Stamp::read(path)? == stamp {
                let mut log = fs::OpenOptions::new()
                    .append(true)
                    .create(true)
                    .open(Path::new(&env::var("STATE_DIR")?).join("unreadable"))?;
                writeln!(log, "{}", path.display())?;
            }
            return Err(e);
        }
    };
    let dv = matches!(info.dv, Some(5 | 8));
    let mkv = path
        .extension()
        .is_some_and(|s| s.eq_ignore_ascii_case("mkv"));
    if !dv && !mkv {
        return Ok(None);
    }
    let tmp = tempfile::tempdir_in(env::var("WORK_DIR")?)?;
    let mut target = path.to_owned();
    let mut input = path.to_owned();
    if dv {
        target = path.with_file_name(format!("{}.mkv", hdr_name(stem(path)?)?));
        ensure!(!target.try_exists()?, "HDR10 target already exists");
        input = tmp.path().join("converted.mkv");
        info = info.convert(path, &input)?;
    }
    let clean = tmp.path().join("clean.mkv");
    if info.subtitles(&input, tmp.path(), &clean)? {
        input = clean;
    }
    if input == path {
        return Ok(None);
    }
    let output = install(path, stamp, &input, &target)?;
    eprintln!("Rewrote {}", target.display());
    if !Command::new("media-rescan")
        .arg(&target)
        .status()
        .is_ok_and(|s| s.success())
    {
        eprintln!("Refresh failed for {}", target.display());
    }
    Ok(Some((target, output)))
}

fn main() -> Result<()> {
    let mut args = env::args_os().skip(1).peekable();
    if args.peek().is_some_and(|s| s == "--watch") {
        let roots: Vec<_> = args.skip(1).map(PathBuf::from).collect();
        ensure!(!roots.is_empty(), "no library roots");
        return watch::run(roots);
    }
    ensure!(args.peek().is_some(), "usage: media-fixup FILE...");
    let mut failed = false;
    for path in args.map(PathBuf::from) {
        if let Err(e) = Stamp::read(&path).and_then(|stamp| process(&path, stamp)) {
            eprintln!("{}: {e:#}", path.display());
            failed = true;
        }
    }
    ensure!(!failed, "some files failed");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserve_original() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let orig = dir.path().join("in.mkv");
        let candidate = dir.path().join("scratch.mkv");
        let out = dir.path().join("out.mkv");
        fs::write(&orig, "original")?;
        let stamp = Stamp::read(&orig)?;
        fs::write(&candidate, "conversion")?;
        fs::write(&out, "another release")?;
        assert!(install(&orig, stamp, &candidate, &out).is_err());
        assert_eq!(fs::read(&out)?, b"another release");
        assert_eq!(fs::read(&orig)?, b"original");
        fs::write(&orig, "newer import")?;
        assert!(install(&orig, stamp, &candidate, &orig).is_err());
        assert_eq!(fs::read(&orig)?, b"newer import");
        Ok(())
    }

    #[test]
    fn install_with_sidecar() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let orig = dir.path().join("in.mp4");
        let candidate = dir.path().join("scratch.mkv");
        let target = dir.path().join("out.mkv");
        fs::write(&orig, "original")?;
        fs::write(&candidate, "converted")?;
        fs::write(dir.path().join("in.en.srt"), "subtitles")?;
        install(&orig, Stamp::read(&orig)?, &candidate, &target)?;
        assert!(!orig.exists());
        assert_eq!(fs::read(target)?, b"converted");
        assert_eq!(fs::read(dir.path().join("out.en.srt"))?, b"subtitles");
        Ok(())
    }

    #[test]
    fn rename() -> Result<()> {
        assert_eq!(hdr_name("Title.DV.HDR.x265")?, "Title.HDR.x265");
        assert_eq!(hdr_name("Title.DoVi.x265")?, "Title.HDR10.x265");
        Ok(())
    }
}
