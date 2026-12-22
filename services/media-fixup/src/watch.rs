// Keep draining inotify while the single FFmpeg worker is busy. There is no
// interval timer: recv_timeout is only used while a specific file settles.
use crate::{Stamp, process};
use anyhow::{Context, Result, bail};
use inotify::{EventMask as E, Inotify, WatchDescriptor, WatchMask as W, Watches};
use std::{
    collections::HashMap,
    fs, io,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    sync::mpsc::{self, RecvTimeoutError},
    thread,
    time::{Duration, Instant},
};

const QUIET: Duration = Duration::from_secs(3);

fn video(path: &Path) -> bool {
    path.extension().is_some_and(|ext| {
        ["mkv", "mp4", "m4v"]
            .iter()
            .any(|s| ext.eq_ignore_ascii_case(s))
    })
}

struct Library {
    watches: Watches,
    dirs: HashMap<WatchDescriptor, PathBuf>,
    roots: Vec<PathBuf>,
    pending: HashMap<PathBuf, Instant>,
    // One self-generated arrival per successful rename into the library.
    written: HashMap<PathBuf, Stamp>,
}

impl Library {
    fn schedule(&mut self, path: PathBuf) {
        if video(&path) {
            self.pending.insert(path, Instant::now() + QUIET);
        }
    }

    fn register(&mut self, dir: &Path, imports: bool) -> Result<()> {
        let mask = W::CREATE
            | W::CLOSE_WRITE
            | W::MODIFY
            | W::MOVED_TO
            | W::MOVED_FROM
            | W::DELETE
            | W::DELETE_SELF
            | W::MOVE_SELF
            | W::ONLYDIR
            | W::DONT_FOLLOW;
        // Watch before listing so a newly arriving season cannot fall in the gap.
        let wd = match self.watches.add(dir, mask) {
            Err(e)
                if e.kind() == io::ErrorKind::NotFound && !self.roots.iter().any(|r| r == dir) =>
            {
                return Ok(());
            }
            r => r.with_context(|| format!("watching {}", dir.display()))?,
        };
        self.dirs.insert(wd, dir.to_owned());
        let entries = match fs::read_dir(dir) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
            r => r?,
        };
        for entry in entries {
            let entry = entry?;
            let kind = entry.file_type()?;
            if kind.is_dir() {
                self.register(&entry.path(), imports)?;
            } else if imports && kind.is_file() {
                self.schedule(entry.path());
            }
        }
        Ok(())
    }

    fn remove(&mut self, path: &Path) {
        self.pending.retain(|p, _| !p.starts_with(path));
        self.written.retain(|p, _| !p.starts_with(path));
        self.dirs.retain(|wd, p| {
            if !p.starts_with(path) {
                return true;
            }
            let _ = self.watches.remove(wd.clone());
            false
        });
    }

    fn event(&mut self, wd: WatchDescriptor, mask: E, name: Option<PathBuf>) -> Result<()> {
        if mask.contains(E::Q_OVERFLOW) {
            bail!("inotify queue overflow, check recent imports manually");
        }
        let Some(dir) = self.dirs.get(&wd) else {
            return Ok(());
        };
        if mask.intersects(E::IGNORED | E::DELETE_SELF | E::MOVE_SELF | E::UNMOUNT) {
            if self.roots.contains(dir) {
                bail!("library root unavailable: {}", dir.display());
            }
            if !mask.contains(E::MOVE_SELF) {
                self.dirs.remove(&wd);
            }
            return Ok(());
        }
        let Some(name) = name else { return Ok(()) };
        let path = dir.join(name);
        if mask.contains(E::ISDIR) {
            if mask.intersects(E::DELETE | E::MOVED_FROM) {
                self.remove(&path);
            } else if mask.intersects(E::CREATE | E::MOVED_TO) {
                self.register(&path, true)?;
            }
        } else if video(&path) {
            if mask.intersects(E::DELETE | E::MOVED_FROM | E::MODIFY) {
                self.pending.remove(&path);
                self.written.remove(&path);
            } else if mask.intersects(E::CLOSE_WRITE | E::MOVED_TO)
                || (mask.contains(E::CREATE)
                    && path.symlink_metadata().is_ok_and(|m| m.nlink() > 1))
            {
                // Hard links have no CLOSE_WRITE. A normal copy waits for close.
                self.schedule(path);
            }
        }
        Ok(())
    }
}

pub fn run(roots: Vec<PathBuf>) -> Result<()> {
    let mut notify = Inotify::init()?;
    let mut lib = Library {
        watches: notify.watches(),
        dirs: HashMap::new(),
        roots: roots.clone(),
        pending: HashMap::new(),
        written: HashMap::new(),
    };
    let (tx, rx) = mpsc::sync_channel(16384);
    thread::spawn(move || {
        let mut buf = [0; 65536];
        loop {
            let events = match notify.read_events_blocking(&mut buf) {
                Ok(events) => events,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => {
                    eprintln!("inotify: {e}");
                    return;
                }
            };
            for e in events {
                if tx.send((e.wd, e.mask, e.name.map(PathBuf::from))).is_err() {
                    return;
                }
            }
        }
    });
    for root in roots {
        lib.register(&root, false)?;
    }
    eprintln!("Watching {} directories", lib.dirs.len());
    let mut batch = media_fixup::rescan::Batch::default();
    loop {
        let next = lib.pending.iter().min_by_key(|(_, t)| **t);
        let event = if let Some((path, deadline)) = next {
            match rx.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
                Ok(event) => event,
                Err(RecvTimeoutError::Disconnected) => bail!("inotify reader exited"),
                Err(RecvTimeoutError::Timeout) => {
                    let path = path.clone();
                    lib.pending.remove(&path);
                    let written = lib.written.remove(&path);
                    let Ok(stamp) = Stamp::read(&path) else {
                        continue;
                    };
                    if written == Some(stamp) {
                        continue;
                    }
                    match process(&path, stamp) {
                        Ok(Some((output, stamp))) => {
                            batch.add(&output);
                            if output == path {
                                lib.written.insert(output, stamp);
                            }
                        }
                        Ok(None) => (),
                        Err(e) => eprintln!("{}: {e:#}", path.display()),
                    }
                    continue;
                }
            }
        } else {
            batch.flush();
            rx.recv()?
        };
        lib.event(event.0, event.1, event.2)?;
    }
}
