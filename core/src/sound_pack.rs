//! Sound pack interchange. Read only data, never extract archive paths or evaluate TS3 scripts.
use hound::{SampleFormat, WavReader, WavSpec, WavWriter};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{Cursor, Read, Write};
use std::path::Path;
use zip::{write::SimpleFileOptions, ZipArchive, ZipWriter};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
const MAX_BYTES: u64 = 32 << 20;
const MAX_FILES: usize = 1024;
const RATE: u32 = 24000;
const MANIFEST: &str = "manifest.json";
const TS3: &str = "settings.ini";

// Earlier TS3 aliases win when several events map to the same OpenTS cue.
const EVENTS: &[(&str, &[&str])] = &[
    ("server.connected", &["CONNECTION_CONNECTED"]),
    ("server.disconnected", &["CONNECTION_DISCONNECTED"]),
    ("server.lost", &["CONNECTION_LOST_CONNECTION"]),
    (
        "server.reconnected",
        &["CONNECTION_RECONNECTED", "CONNECTION_CONNECTED"],
    ),
    ("room.changed", &["YOU_SWITCHED_CHANNEL"]),
    (
        "room.joined",
        &[
            "CLIENT_SWITCHED_TO_CURRENT_CHANNEL_APPEARS",
            "CLIENT_SWITCHED_TO_CURRENT_CHANNEL_STAYS",
            "CLIENT_CONNECTION_CONNECTED_CURRENT_CHANNEL",
        ],
    ),
    (
        "room.left",
        &[
            "CLIENT_SWITCHED_FROM_CURRENT_CHANNEL_DISAPPEARS",
            "CLIENT_SWITCHED_FROM_CURRENT_CHANNEL_STAYS",
            "CLIENT_CONNECTION_DISCONNECTED_CURRENT_CHANNEL",
        ],
    ),
    ("mic.muted", &["SOUND_CAPTURE_MUTED"]),
    ("mic.unmuted", &["SOUND_CAPTURE_UNMUTED"]),
    ("speaker.muted", &["SOUND_PLAYBACK_MUTED"]),
    ("speaker.unmuted", &["SOUND_PLAYBACK_UNMUTED"]),
    ("message.private", &["CHAT_RECEIVED_MESSAGE_CLIENT"]),
    ("message.room", &["CHAT_RECEIVED_MESSAGE_CHANNEL"]),
    ("message.server", &["CHAT_RECEIVED_MESSAGE_SERVER"]),
    ("poke", &["OTHER_RECEIVED_POKE"]),
    ("intercom.start", &["SPECIAL_MIC_CLICK_SELF_ON"]),
    ("intercom.end", &["SPECIAL_MIC_CLICK_SELF_OFF"]),
    ("intercom.receiveEnd", &["SPECIAL_MIC_CLICK_OTHER_OFF"]),
    (
        "intercom.failed",
        &["OTHER_WHISPERTARGET_NOT_FOUND", "OTHER_WHISPERLIST_EMPTY"],
    ),
    ("self.moved", &["YOU_WERE_MOVED_TO_DIFFERENT_CHANNEL"]),
    (
        "self.kicked",
        &[
            "YOU_WERE_KICKED_FROM_SERVER",
            "YOU_WERE_KICKED_FROM_CHANNEL",
        ],
    ),
    ("permission.denied", &["SERVER_INSUFFICIENT_PERMISSIONS"]),
];

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Manifest {
    format_version: u32,
    name: String,
    sounds: BTreeMap<String, String>,
}

fn relative(name: &str) -> Result<String> {
    let name = name.replace('\\', "/").to_ascii_lowercase();
    if name.len() > 512
        || name.contains(':')
        || name.chars().any(char::is_control)
        || name
            .split('/')
            .any(|c| c.is_empty() || c == "." || c == "..")
    {
        return Err("invalid path".into());
    }
    Ok(name)
}

fn parse_ts3(text: &str) -> Manifest {
    let mut section = String::new();
    let mut name = String::from("TeamSpeak 3");
    let mut plays = BTreeMap::new();
    for line in text.lines().map(str::trim) {
        if line.starts_with('[') && line.ends_with(']') {
            section = line.to_ascii_lowercase();
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        let (key, value) = (key.trim(), value.trim());
        if section == "[info]" && key.eq_ignore_ascii_case("name") {
            name = value.trim_matches('"').to_owned();
        } else if section == "[soundfiles]" {
            let Some((verb, args)) = value.split_once('(') else {
                continue;
            };
            if !verb.trim().eq_ignore_ascii_case("play") {
                continue;
            }
            let Some(arg) = args.strip_suffix(')').map(str::trim) else {
                continue;
            };
            let Some(path) = arg.strip_prefix('"').and_then(|s| s.strip_suffix('"')) else {
                continue;
            };
            // The official packs use a client type placeholder and sometimes refer
            // to files from a sibling pack. Ignore unsupported or external references.
            let path = path.replace("${clientType}", "neutral");
            if !path.contains(['"', '$']) && relative(&path).is_ok() {
                plays.insert(key.to_ascii_uppercase(), path);
            }
        }
    }
    let sounds = EVENTS
        .iter()
        .filter_map(|(event, aliases)| {
            let path = aliases.iter().find_map(|key| plays.get(*key))?;
            Some((event.to_string(), path.to_string()))
        })
        .collect();
    Manifest {
        format_version: 1,
        name,
        sounds,
    }
}

// Index real file names first. The manifest never supplies a filesystem path.
#[derive(Default)]
struct Inputs {
    files: BTreeMap<String, Vec<u8>>,
    count: usize,
    size: u64,
}

impl Inputs {
    fn add(&mut self, path: &str, size: u64, reader: impl Read) -> Result<()> {
        if size > MAX_BYTES - self.size {
            return Err("pack too large".into());
        }
        self.size += size;
        let path = relative(path)?;
        let leaf = path.rsplit('/').next().unwrap_or_default();
        if leaf.starts_with("._") || path.starts_with("__macosx/") {
            return Ok(());
        }
        if matches!(leaf, MANIFEST | TS3) {
            if size > 128 * 1024 {
                return Err("manifest too large".into());
            }
        } else if !path.ends_with(".wav") {
            return Ok(());
        }
        let mut data = Vec::with_capacity(size as usize);
        reader.take(size + 1).read_to_end(&mut data)?;
        if data.len() as u64 != size || self.files.insert(path, data).is_some() {
            return Err("invalid entry".into());
        }
        Ok(())
    }

    fn walk(&mut self, root: &Path, dir: &Path, depth: usize) -> Result<()> {
        if depth > 10 {
            return Err("nested directory".into());
        }
        for entry in fs::read_dir(dir)? {
            self.count += 1;
            if self.count > MAX_FILES {
                return Err("too many files".into());
            }
            let entry = entry?;
            let path = entry.path();
            let kind = entry.file_type()?;
            if kind.is_dir() {
                self.walk(root, &path, depth + 1)?;
            } else if kind.is_file() {
                let name = path
                    .strip_prefix(root)?
                    .to_str()
                    .ok_or("invalid filename")?;
                self.add(name, entry.metadata()?.len(), File::open(&path)?)?;
            } else {
                return Err("invalid file type".into());
            }
        }
        Ok(())
    }

    fn load(source: &Path) -> Result<Self> {
        let mut inputs = Self::default();
        let meta = source.symlink_metadata()?;
        if meta.is_dir() {
            inputs.walk(source, source, 0)?;
        } else if meta.is_file() && meta.len() <= MAX_BYTES {
            let mut zip = ZipArchive::new(File::open(source)?)?;
            if zip.len() > MAX_FILES {
                return Err("too many files".into());
            }
            for i in 0..zip.len() {
                let file = zip.by_index(i)?;
                if file.is_symlink() {
                    return Err("invalid file type".into());
                }
                let path = file.name()?.into_owned();
                if file.is_dir() {
                    relative(path.trim_end_matches('/'))?;
                } else {
                    inputs.add(&path, file.size(), file)?;
                }
            }
        } else {
            return Err("invalid input".into());
        }
        Ok(inputs)
    }

    fn convert(&self, mut put: impl FnMut(&str, &[u8]) -> Result<()>) -> Result<String> {
        let mut manifests = self
            .files
            .iter()
            .filter(|(path, _)| matches!(path.rsplit('/').next(), Some(MANIFEST | TS3)));
        let (path, text) = manifests.next().ok_or("missing manifest")?;
        if manifests.next().is_some() {
            return Err("multiple packs".into());
        }
        let legacy = path.ends_with(TS3);
        let base = path.rsplit_once('/').map_or("", |(dir, _)| dir);
        let text = std::str::from_utf8(text)?.trim_start_matches('\u{feff}');
        let mut manifest: Manifest = if legacy {
            parse_ts3(text)
        } else {
            serde_json::from_str(text)?
        };
        manifest.name = manifest.name.trim().to_owned();
        if manifest.format_version != 1
            || manifest.name.is_empty()
            || manifest.name.chars().count() > 100
            || manifest.name.chars().any(char::is_control)
        {
            return Err("invalid manifest".into());
        }
        let mut sounds = BTreeMap::new();
        let mut decoded = BTreeMap::new();
        for &(key, _) in EVENTS {
            let Some(reference) = manifest.sounds.get(key) else {
                continue;
            };
            let file = relative(reference)?;
            let path = if base.is_empty() {
                file
            } else {
                format!("{base}/{file}")
            };
            let Some(bytes) = self.files.get(&path).filter(|_| path.ends_with(".wav")) else {
                if legacy {
                    continue;
                }
                return Err("missing audio".into());
            };
            if !decoded.contains_key(&path) {
                decoded.insert(path.clone(), normalize(bytes)?);
            }
            let name = format!("{key}.wav");
            put(&name, &decoded[&path])?;
            sounds.insert(key.to_owned(), name);
        }
        if sounds.is_empty() {
            return Err("empty pack".into());
        }
        manifest.sounds = sounds;
        let json = serde_json::to_string(&manifest)?;
        put(MANIFEST, json.as_bytes())?;
        Ok(json)
    }
}

fn normalize(bytes: &[u8]) -> Result<Vec<u8>> {
    let mut reader = WavReader::new(bytes)?;
    let spec = reader.spec();
    let frames = reader.duration();
    if !(8000..=192000).contains(&spec.sample_rate)
        || !(1..=2).contains(&spec.channels)
        || frames == 0
        || frames > spec.sample_rate * 10
        || spec.bits_per_sample > 32
        || spec.bits_per_sample == 0
    {
        return Err("unsupported WAV".into());
    }
    let mut mono = Vec::with_capacity(frames as usize);
    let mut read_sample = || -> Result<f32> {
        let sample = match spec.sample_format {
            SampleFormat::Float => reader.samples::<f32>().next().ok_or("short WAV")??,
            SampleFormat::Int => {
                reader.samples::<i32>().next().ok_or("short WAV")?? as f32
                    / (1u32 << (spec.bits_per_sample - 1)) as f32
            }
        };
        if !sample.is_finite() {
            return Err("invalid sample".into());
        }
        Ok(sample.clamp(-1., 1.))
    };
    for _ in 0..frames {
        let left = read_sample()?;
        mono.push(if spec.channels == 2 {
            (left + read_sample()?) * 0.5
        } else {
            left
        });
    }
    let mut wav = Cursor::new(Vec::new());
    let mut writer = WavWriter::new(
        &mut wav,
        WavSpec {
            channels: 1,
            sample_rate: RATE,
            bits_per_sample: 16,
            sample_format: SampleFormat::Int,
        },
    )?;
    let ratio = spec.sample_rate as f64 / RATE as f64;
    for i in 0..((frames as f64 / ratio).round() as usize).max(1) {
        let pos = i as f64 * ratio;
        let a = pos as usize;
        let b = (a + 1).min(mono.len() - 1);
        let sample = mono[a] + (mono[b] - mono[a]) * pos.fract() as f32;
        writer.write_sample((sample * 32768.).round() as i16)?;
    }
    writer.finalize()?;
    Ok(wav.into_inner())
}

fn import(source: &Path, destination: &Path) -> Result<String> {
    let inputs = Inputs::load(source)?;
    fs::create_dir(destination)?;
    let result = inputs.convert(|name, data| {
        File::create_new(destination.join(name))?.write_all(data)?;
        Ok(())
    });
    if result.is_err() {
        let _ = fs::remove_dir_all(destination);
    }
    result
}

fn export(source: &Path, destination: &Path) -> Result<()> {
    let inputs = Inputs::load(source)?;
    let out = File::create_new(destination)?;
    let result = (|| {
        let mut zip = ZipWriter::new(out);
        inputs.convert(|name, data| {
            zip.start_file(name, SimpleFileOptions::default())?;
            zip.write_all(data)?;
            Ok(())
        })?;
        zip.finish()?.sync_all()?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(destination);
    }
    result
}

#[uniffi::export]
pub fn sound_pack_import(source_path: String, destination_path: String) -> String {
    import(Path::new(&source_path), Path::new(&destination_path))
        .unwrap_or_else(|_| r#"{"error":"invalid_sound_pack"}"#.into())
}

#[uniffi::export]
pub fn sound_pack_export(source_path: String, destination_path: String) -> String {
    match export(Path::new(&source_path), Path::new(&destination_path)) {
        Ok(()) => String::new(),
        Err(_) => "sound_pack_export_failed".into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stereo(frames: usize) -> Vec<u8> {
        let mut buf = Cursor::new(Vec::new());
        let mut writer = WavWriter::new(
            &mut buf,
            WavSpec {
                channels: 2,
                sample_rate: 48000,
                bits_per_sample: 16,
                sample_format: SampleFormat::Int,
            },
        )
        .unwrap();
        for _ in 0..frames {
            writer.write_sample(1234i16).unwrap();
            writer.write_sample(1000i16).unwrap();
        }
        writer.finalize().unwrap();
        buf.into_inner()
    }

    fn in_temp(test: impl FnOnce(&Path)) {
        let root = std::env::temp_dir().join(format!(
            "ots-pack-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        fs::create_dir(&root).unwrap();
        test(&root);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn ts3_package_and_otspack_round_trip() {
        in_temp(|root| {
            let settings = br#"[info]
name=Test
[soundfiles]
CLIENT_SWITCHED_TO_CURRENT_CHANNEL_STAYS=play("${clientType}_joined.WAV")
OTHER_RECEIVED_POKE = play("neutral_joined.wav")
SOUND_PLAYBACK_MUTED=play("../outside.wav")
SOUND_CAPTURE_MUTED=play("neutral_joined.wav"); say("hi")
CONNECTION_CONNECTED=say("connected")
"#;
            let ts = root.join("classic.ts3_soundpack");
            let mut zip = ZipWriter::new(File::create(&ts).unwrap());
            let options =
                SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
            zip.start_file("sound/classic/settings.ini", options)
                .unwrap();
            zip.write_all(settings).unwrap();
            zip.start_file("sound/classic/neutral_joined.wav", options)
                .unwrap();
            zip.write_all(&stereo(480)).unwrap();
            zip.finish().unwrap();

            let dir = root.join("first");
            let json = import(&ts, &dir).unwrap();
            let pack: Manifest = serde_json::from_str(&json).unwrap();
            assert_eq!(pack.name, "Test");
            assert_eq!(pack.sounds.len(), 2);
            assert_eq!(pack.sounds["room.joined"], "room.joined.wav");
            assert_eq!(pack.sounds["poke"], "poke.wav");
            let mut wav = WavReader::open(dir.join("room.joined.wav")).unwrap();
            assert_eq!(wav.spec().sample_rate, RATE);
            assert_eq!(wav.spec().channels, 1);
            assert_eq!(wav.duration(), 240);
            assert!(wav.samples::<i16>().all(|s| s.unwrap() == 1117));

            let pack = root.join("test.otspack");
            export(&dir, &pack).unwrap();
            assert!(export(&dir, &pack).is_err());
            let dest = root.join("second");
            assert_eq!(import(&pack, &dest).unwrap(), json);
            assert!(import(&pack, &dest).is_err());
            assert_eq!(
                fs::read(dir.join("poke.wav")).unwrap(),
                fs::read(dest.join("poke.wav")).unwrap()
            );
        });
    }

    #[test]
    fn invalid_files_do_not_leave_partial_imports() {
        in_temp(|root| {
            let dir = root.join("package");
            fs::create_dir(&dir).unwrap();
            fs::write(dir.join("a.wav"), stereo(480)).unwrap();
            let dest = root.join("output");
            for path in ["../a.wav", "/a.wav", "C:\\a.wav", "missing.wav"] {
                let manifest = serde_json::json!({"formatVersion":1,"name":"A","sounds":{"server.connected":"a.wav","poke":path}});
                fs::write(dir.join(MANIFEST), manifest.to_string()).unwrap();
                assert!(import(&dir, &dest).is_err());
                assert!(!dest.exists());
            }
            let path = root.join("bad.zip");
            let mut zip = ZipWriter::new(File::create(&path).unwrap());
            zip.start_file("../a.wav", SimpleFileOptions::default())
                .unwrap();
            zip.write_all(&stereo(480)).unwrap();
            zip.finish().unwrap();
            assert!(Inputs::load(&path).is_err());
            assert!(!root.join("a.wav").exists());
        });
    }

    #[test]
    fn enforces_audio_and_entry_limits() {
        assert!(normalize(&stereo(480001)).is_err());
        assert!(normalize(&stereo(0)).is_err());
        assert!(normalize(&stereo(480)[..132]).is_err());
        let mut inputs = Inputs::default();
        assert!(inputs.add("a.wav", MAX_BYTES + 1, &[][..]).is_err());
        assert!(inputs.add("a.wav", 2, &[0; 4][..]).is_err());
        assert!(inputs.add(MANIFEST, 129 * 1024, &[][..]).is_err());
    }

    #[test]
    #[ignore = "set OPENTS_SOUND_FIXTURES to a path list of full packs or TS3 folders"]
    fn full_pack_round_trip() {
        let sources = std::env::var_os("OPENTS_SOUND_FIXTURES").unwrap();
        in_temp(|root| {
            for (i, source) in std::env::split_paths(&sources).enumerate() {
                let src = root.join(format!("src-{i}"));
                let dst = root.join(format!("dst-{i}"));
                let out = root.join(format!("{i}.otspack"));
                let json = import(&source, &src).unwrap();
                let manifest: Manifest = serde_json::from_str(&json).unwrap();
                assert_eq!(manifest.sounds.len(), EVENTS.len(), "{json}");
                export(&src, &out).unwrap();
                assert_eq!(import(&out, &dst).unwrap(), json);
                for file in manifest.sounds.values() {
                    assert_eq!(
                        fs::read(src.join(file)).unwrap(),
                        fs::read(dst.join(file)).unwrap()
                    );
                }
                eprintln!(
                    "{}: {} events round-tripped",
                    manifest.name,
                    manifest.sounds.len()
                );
            }
        });
    }
}
