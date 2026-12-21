use std::{
    fs,
    io::{BufRead, BufReader, Write},
    process::{Child, Command, Stdio},
    thread::sleep,
    time::{Duration, Instant},
};

struct Watcher(Child);
impl Drop for Watcher {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
fn imports() -> anyhow::Result<()> {
    let tmp = tempfile::tempdir()?;
    let root = tmp.path().join("movies");
    fs::create_dir(&root)?;
    fs::write(root.join("existing.mkv"), "ignored")?;
    let mut child = Watcher(
        Command::new(env!("CARGO_BIN_EXE_media-fixup"))
            .arg("--watch")
            .arg(&root)
            .env("WORK_DIR", tmp.path())
            .env("STATE_DIR", tmp.path())
            .stderr(Stdio::piped())
            .spawn()?,
    );
    let mut line = String::new();
    BufReader::new(child.0.stderr.as_mut().unwrap()).read_line(&mut line)?;
    assert!(line.starts_with("Watching"), "{line}");
    let mut copy = fs::File::create(root.join("writing.mp4"))?;
    copy.write_all(b"still writing")?;
    fs::write(root.join("ignore.srt"), "ignored")?;
    let nested = root.join("season/part 1");
    fs::create_dir_all(&nested)?;
    fs::write(nested.join("nested.MKV"), "unreadable")?;
    let moved = tmp.path().join("outside");
    fs::create_dir(&moved)?;
    fs::write(moved.join("moved.m4v"), "unreadable")?;
    fs::rename(moved, root.join("imported"))?;
    let src = tmp.path().join("source");
    fs::write(&src, "unreadable")?;
    fs::hard_link(&src, root.join("linked.mp4"))?;
    fs::write(root.join("movie.part"), "unreadable")?;
    fs::rename(root.join("movie.part"), root.join("renamed.mkv"))?;
    let log = tmp.path().join("unreadable");
    let wait = |count: usize| {
        let start = Instant::now();
        loop {
            let text = fs::read_to_string(&log).unwrap_or_default();
            if text.lines().count() >= count {
                return text;
            }
            assert!(
                start.elapsed() < Duration::from_secs(15),
                "timed out: {text}"
            );
            sleep(Duration::from_millis(100));
        }
    };
    let first = wait(4);
    assert_eq!(first.lines().count(), 4);
    for name in ["nested.MKV", "moved.m4v", "linked.mp4", "renamed.mkv"] {
        assert!(first.contains(name), "{first}");
    }
    drop(copy);
    assert!(wait(5).contains("writing.mp4"));
    Ok(())
}

#[test]
fn real_subtitle_remux() -> anyhow::Result<()> {
    let tmp = tempfile::tempdir()?;
    let srt = tmp.path().join("test.srt");
    fs::write(
        &srt,
        "1\n00:00:00,000 --> 00:00:00,700\n<font size=\"2\">Example</font>\n\n",
    )?;
    let video = tmp.path().join("test.mkv");
    assert!(
        Command::new("ffmpeg")
            .args([
                "-v",
                "error",
                "-f",
                "lavfi",
                "-i",
                "color=size=64x64:duration=1",
                "-i"
            ])
            .arg(&srt)
            .args([
                "-c:v",
                "ffv1",
                "-c:s",
                "srt",
                "-metadata:s:s:0",
                "language=eng",
                "-metadata:s:s:0",
                "title=Test"
            ])
            .arg(&video)
            .status()?
            .success()
    );
    assert!(
        Command::new(env!("CARGO_BIN_EXE_media-fixup"))
            .arg(&video)
            .env("WORK_DIR", tmp.path())
            .status()?
            .success()
    );
    let result = Command::new("ffmpeg")
        .args(["-v", "error", "-i"])
        .arg(&video)
        .args(["-map", "0:s", "-f", "srt", "-"])
        .output()?;
    let text = String::from_utf8(result.stdout)?;
    assert!(text.contains("Example") && !text.contains("font"), "{text}");
    Ok(())
}
