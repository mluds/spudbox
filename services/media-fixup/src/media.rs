// One metadata query per input or candidate. FFmpeg still does all decoding,
// subtitle extraction, stream copying and Intel GPU conversion.
use anyhow::{Context, Result, ensure};
use regex_lite::Regex;
use serde_json::Value;
use std::{fs, path::Path, process::Command};

pub struct Media {
    duration: f64,
    streams: Vec<Value>,
    pub dv: Option<u64>,
}

pub fn probe(path: &Path) -> Result<Media> {
    let out = Command::new("ffprobe")
        .args([
            "-v",
            "error",
            "-show_format",
            "-show_streams",
            "-of",
            "json",
        ])
        .arg(path)
        .output()?;
    ensure!(out.status.success(), "ffprobe rejected video");
    let mut info: Value = serde_json::from_slice(&out.stdout)?;
    let duration = info["format"]["duration"]
        .as_str()
        .context("missing duration")?
        .parse::<f64>()?;
    let streams: Vec<Value> = serde_json::from_value(info["streams"].take())?;
    let v = streams
        .iter()
        .find(|s| s["codec_type"] == "video")
        .context("missing video stream")?;
    let dv = v["side_data_list"]
        .as_array()
        .and_then(|a| a.iter().find_map(|s| s["dv_profile"].as_u64()));
    Ok(Media {
        duration,
        streams,
        dv,
    })
}

fn ffmpeg() -> Command {
    let mut cmd = Command::new("ffmpeg");
    cmd.args(["-nostdin", "-hide_banner", "-v", "error", "-n"]);
    cmd
}

fn run(cmd: &mut Command) -> Result<()> {
    ensure!(cmd.status()?.success(), "ffmpeg failed");
    Ok(())
}

impl Media {
    fn verify(&self, path: &Path) -> Result<Media> {
        let after = probe(path)?;
        ensure!(
            (self.duration - after.duration).abs() <= 1.0,
            "duration changed"
        );
        ensure!(
            self.streams.len() == after.streams.len(),
            "stream count changed"
        );
        for (a, b) in self.streams.iter().zip(&after.streams) {
            ensure!(
                a["codec_type"] == b["codec_type"]
                    && a["tags"]["language"] == b["tags"]["language"]
                    && a["tags"]["title"] == b["tags"]["title"],
                "stream type or tags changed"
            );
        }
        Ok(after)
    }

    pub fn convert(&self, input: &Path, out: &Path) -> Result<Media> {
        let mut cmd = ffmpeg();
        if self.dv == Some(5) {
            const FILTER: &str = concat!(
                "hwupload,libplacebo=apply_dolbyvision=1:colorspace=bt2020nc:",
                "color_primaries=bt2020:color_trc=smpte2084:range=tv:format=p010le,",
                "hwdownload,format=p010le,hwupload=derive_device=vaapi"
            );
            cmd.args([
                "-init_hw_device",
                "vaapi=va:/dev/dri/renderD128",
                "-init_hw_device",
                "vulkan=vk@va",
                "-filter_hw_device",
                "vk",
                "-i",
            ])
            .arg(input)
            .args([
                "-map",
                "0:v:0",
                "-map",
                "0:a?",
                "-map",
                "0:s?",
                "-map_metadata",
                "0",
                "-vf",
                FILTER,
                "-c:v",
                "hevc_vaapi",
                "-profile:v",
                "main10",
                "-rc_mode",
                "CQP",
                "-qp",
                "19",
                "-c:a",
                "copy",
                "-c:s",
                "srt",
            ]);
        } else {
            cmd.arg("-i").arg(input).args([
                "-map",
                "0",
                "-c",
                "copy",
                "-bsf:v",
                "dovi_rpu=strip=1",
            ]);
        }
        run(cmd.arg(out))?;
        let after = self.verify(out)?;
        ensure!(after.dv.is_none(), "Dolby Vision layer still present");
        if self.dv == Some(5) {
            ensure!(
                after
                    .streams
                    .iter()
                    .any(|s| s["codec_type"] == "video" && s["color_transfer"] == "smpte2084"),
                "missing HDR transfer"
            );
        }
        Ok(after)
    }

    // Sample ten minutes before extracting full SRT tracks. Restore each
    // replaced track's metadata from its original index, including forced flags.
    pub fn subtitles(&self, input: &Path, tmp: &Path, out: &Path) -> Result<bool> {
        let subs: Vec<_> = self
            .streams
            .iter()
            .filter(|s| s["codec_type"] == "subtitle")
            .collect();
        if subs.is_empty() {
            return Ok(false);
        }
        let clear = subs.len() > 1 && subs.iter().all(|s| s["disposition"]["default"] == 1);
        let srts: Vec<_> = subs
            .iter()
            .enumerate()
            .filter(|(_, s)| s["codec_name"] == "subrip")
            .map(|(i, _)| i)
            .collect();
        let file = |i: usize| tmp.join(format!("{i}.srt"));
        let extract = |sample: bool| -> Result<()> {
            let mut cmd = ffmpeg();
            if sample {
                cmd.args(["-t", "600"]);
            }
            cmd.arg("-i").arg(input);
            for &i in &srts {
                cmd.args(["-map", &format!("0:s:{i}"), "-c", "copy", "-f", "srt"])
                    .arg(file(i));
            }
            run(&mut cmd)
        };
        let font = Regex::new("(?i)</?font[^>]*>")?;
        if !clear {
            if srts.is_empty() {
                return Ok(false);
            }
            extract(true)?;
            let mut found = false;
            for &i in &srts {
                found |= font.is_match(&fs::read_to_string(file(i))?);
                fs::remove_file(file(i))?;
            }
            if !found {
                return Ok(false);
            }
        }
        if !srts.is_empty() {
            extract(false)?;
        }
        let mut cmd = ffmpeg();
        cmd.arg("-i").arg(input);
        for &i in &srts {
            let text = fs::read_to_string(file(i))?;
            fs::write(file(i), font.replace_all(&text, "").as_bytes())?;
            cmd.arg("-i").arg(file(i));
        }
        cmd.args(["-map_metadata", "0", "-c", "copy"]);
        let mut i = 0;
        for (index, s) in self.streams.iter().enumerate() {
            let mut source = format!("0:{index}");
            if s["codec_type"] == "subtitle" {
                if let Some(k) = srts.iter().position(|&j| j == i) {
                    source = format!("{}:0", k + 1);
                }
                let mut flags = Vec::new();
                if !clear && s["disposition"]["default"] == 1 {
                    flags.push("default");
                }
                if s["disposition"]["forced"] == 1 {
                    flags.push("forced");
                }
                if flags.is_empty() {
                    flags.push("0");
                }
                cmd.args([format!("-disposition:s:{i}"), flags.join("+")]);
                i += 1;
            }
            cmd.arg("-map")
                .arg(source)
                .args([format!("-map_metadata:s:{index}"), format!("0:s:{index}")]);
        }
        run(cmd.arg(out))?;
        self.verify(out)?;
        Ok(true)
    }
}
