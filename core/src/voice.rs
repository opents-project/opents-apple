//! The wire uses Opus. The Apple adapter supplies mono or stereo 48 kHz PCM in 20 ms
//! frames and pulls interleaved stereo PCM from the per-speaker jitter buffers.
use crate::receive_audio::{ReceiveError, Talker};
use audiopus::{coder::{Decoder, Encoder}, Application, Channels, SampleRate};
use base64::{engine::general_purpose::STANDARD, Engine};
use std::collections::{hash_map::Entry, HashMap, HashSet, VecDeque};
use std::sync::{
    atomic::{AtomicU64, Ordering},
    Arc, Mutex,
};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::sync::{mpsc, watch};
use tsclientlib::{data, ClientId, ClientType, Connection};
use tsproto_packets::packets::{AudioData, CodecType, InAudioBuf, OutAudio, OutPacket};
use tsproto_types::Uid;

#[path = "spatial_audio.rs"]
mod spatial_audio;

pub const FRAME: usize = 960;
const CAPTURE_FRAME_INTERVAL: Duration = Duration::from_millis(20);
const CAPTURE_START_BUFFER: Duration = Duration::from_millis(60);
// AVAudioEngine may deliver five or more 20 ms frames in one tap callback.
const CAPTURE_QUEUE_FRAMES: usize = 16;
const SPEAKING_HOLD: Duration = Duration::from_millis(750);
const SPEAKING_RMS_THRESHOLD: f64 = 0.002;
const PRIORITY_HOLD: Duration = Duration::from_millis(80);
type IdentityUid = [u8; 20];
const MAX_WHISPER_TARGETS: usize = 32;

#[derive(Clone, uniffi::Record)]
pub struct WhisperTargets {
    pub rooms: Vec<u64>,
    pub client_uids: Vec<String>,
}

#[derive(uniffi::Record)]
pub struct GroupWhisperReceipt {
    pub rooms: Vec<u64>,
    pub client_uids: Vec<String>,
    pub complete: bool,
}

#[derive(Default)]
struct SentGroupTargets {
    rooms: HashSet<u64>,
    client_uids: HashSet<IdentityUid>,
}

// Local talk audio history; independent of the live playback/mixing queue.
const ARCHIVE_RATE: usize = 16_000;
const ARCHIVE_LIMIT: usize = ARCHIVE_RATE * 60;
const ARCHIVE_IDLE: Duration = Duration::from_millis(900);

#[derive(uniffi::Record)]
pub struct TalkHistoryClip {
    pub sender_uid: String,
    pub sender: String,
    pub timestamp_ms: u64,
    pub pcm: Vec<i16>,
    pub not_played_live: bool,
}

struct ArchivedSpurt {
    clip: TalkHistoryClip,
    decoder: Decoder,
    newest: u16,
    last: Instant,
}

#[derive(Default)]
struct TalkHistory {
    active: HashMap<Source, ArchivedSpurt>,
    complete: VecDeque<TalkHistoryClip>,
}

impl TalkHistory {
    fn finish(&mut self, source: Source) {
        if let Some(spurt) = self.active.remove(&source) {
            if !spurt.clip.pcm.is_empty() {
                if self.complete.len() >= 12 {
                    self.complete.pop_front();
                }
                self.complete.push_back(spurt.clip);
            }
        }
    }

    fn finish_idle(&mut self, now: Instant) {
        let expired: Vec<_> = self.active.iter().filter_map(|(source, clip)|
            (now.saturating_duration_since(clip.last) >= ARCHIVE_IDLE).then_some(*source)).collect();
        for source in expired {
            self.finish(source);
        }
    }

    fn receive(&mut self, source: Source, audio: &AudioData<'_>, uid: IdentityUid, sender: &str, live: bool) {
        if !matches!(audio.codec(), CodecType::OpusVoice | CodecType::OpusMusic) {
            return;
        }
        let now = Instant::now();
        self.finish_idle(now);
        let id = audio.id();
        let payload = audio.data();
        if let Some(previous) = self.active.get(&source) {
            if (id.wrapping_sub(previous.newest) as i16) <= 0 {
                return;
            }
        }
        if payload.len() <= 1 {
            self.finish(source);
            return;
        }
        if self.active.get(&source).is_some_and(|clip| clip.clip.pcm.len() >= ARCHIVE_LIMIT) {
            self.finish(source);
        }
        if !self.active.contains_key(&source) && self.active.len() >= 8 {
            return;
        }
        let Some(wire) = payload.try_into().ok() else { return };
        let spurt = match self.active.entry(source) {
            Entry::Occupied(spurt) => spurt.into_mut(),
            Entry::Vacant(slot) => {
                let Ok(decoder) = Decoder::new(SampleRate::Hz16000, Channels::Mono) else { return };
                slot.insert(ArchivedSpurt {
                    clip: TalkHistoryClip {
                        sender: sender.to_owned(),
                        sender_uid: STANDARD.encode(uid),
                        timestamp_ms: SystemTime::now()
                            .duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64),
                        pcm: Vec::new(),
                        not_played_live: true,
                    },
                    decoder,
                    newest: id,
                    last: now,
                })
            }
        };
        let mut pcm = [0i16; 1_920];
        let Ok(samples) = spurt.decoder.decode(Some(wire), (&mut pcm[..]).try_into().unwrap(), false) else { return };
        spurt.clip.pcm.extend_from_slice(&pcm[..samples.min(ARCHIVE_LIMIT - spurt.clip.pcm.len())]);
        spurt.clip.not_played_live &= !live;
        spurt.newest = id;
        spurt.last = now;
    }
}

#[derive(Default)]
enum CaptureDestination {
    #[default]
    Room,
    Whisper {
        rooms: Vec<u64>,
        clients: HashSet<IdentityUid>,
    },
    Unavailable,
}

impl CaptureDestination {
    fn whisper(mut targets: WhisperTargets) -> Self {
        targets.rooms.retain(|id| *id != 0);
        targets.rooms.sort_unstable();
        targets.rooms.dedup();
        let clients: HashSet<IdentityUid> = targets
            .client_uids
            .iter()
            .filter_map(|uid| STANDARD.decode(uid).ok()?.try_into().ok())
            .collect();
        if targets.rooms.is_empty() && clients.is_empty()
            || targets.rooms.len() + clients.len() > MAX_WHISPER_TARGETS
        {
            return Self::Unavailable;
        }
        Self::Whisper {
            rooms: targets.rooms,
            clients,
        }
    }

    fn resolve(&self, book: &data::Connection) -> Option<PacketDestination> {
        match self {
            Self::Room => Some(PacketDestination::Room),
            Self::Unavailable => None,
            Self::Whisper { rooms, clients } => {
                let rooms: Vec<_> = rooms
                    .iter()
                    .copied()
                    .filter(|room| {
                        book.channels
                            .contains_key(&tsclientlib::ChannelId(*room))
                    })
                    .collect();
                let mut clients: Vec<_> = book
                    .clients
                    .values()
                    .filter(|client| {
                        client.id != book.own_client
                            && client.client_type == ClientType::Normal
                            && client
                                .uid
                                .as_ref()
                                .and_then(|uid| identity_uid(Some(uid)))
                                .is_some_and(|uid| clients.contains(&uid))
                    })
                    .map(|client| client.id.0)
                    .collect();
                clients.sort_unstable();
                // A single UID can have several clients. Never silently send to a partial set.
                if rooms.is_empty() && clients.is_empty()
                    || rooms.len() + clients.len() > MAX_WHISPER_TARGETS
                {
                    return None;
                }
                Some(PacketDestination::Whisper { rooms, clients })
            }
        }
    }

    fn suspend_whisper(&mut self) {
        if matches!(self, Self::Whisper { .. }) {
            *self = Self::Unavailable;
        }
    }
}

#[derive(PartialEq, Eq)]
enum PacketDestination {
    Room,
    Whisper {
        rooms: Vec<u64>,
        clients: Vec<u16>,
    },
}

impl PacketDestination {
    fn packet(&self, codec: CodecType, data: &[u8]) -> OutPacket {
        match self {
            Self::Room => OutAudio::new(&AudioData::C2S { id: 0, codec, data }),
            Self::Whisper { rooms, clients } => OutAudio::new(&AudioData::C2SWhisper {
                id: 0,
                codec,
                channels: rooms.clone(),
                clients: clients.clone(),
                data,
            }),
        }
    }

    fn max_opus_bytes(&self) -> usize {
        match self {
            Self::Room => 1275,
            Self::Whisper { rooms, clients } => 1150 - rooms.len() * 8 - clients.len() * 2,
        }
    }
}

pub(crate) struct SentAudio {
    codec: CodecType,
    destination: PacketDestination,
    epoch: u64,
}

impl SentAudio {
    pub(crate) fn is_room(&self) -> bool {
        self.destination == PacketDestination::Room
    }

    pub(crate) fn finish(self, connection: &mut Connection) -> Result<(), String> {
        connection
            .send_audio(self.destination.packet(self.codec, &[]))
            .map_err(|e| e.to_string())
    }
}

fn identity_uid(uid: Option<&Uid>) -> Option<IdentityUid> {
    uid.and_then(|uid| (&uid.0).try_into().ok())
}

#[derive(Clone, Copy, Default)]
pub(crate) struct DeviceState {
    pub microphone: bool,
    pub output: bool,
    pub mic_muted: bool,
    pub output_muted: bool,
}

impl DeviceState {
    pub fn can_capture(self) -> bool {
        self.microphone && !self.mic_muted
    }
}

#[derive(Default)]
struct CaptureState {
    generation: u64,
    has_room: bool,
    devices: DeviceState,
    group_whisper: Option<u64>,
    last_group_whisper_sent: u64,
    group_segment_progress: u64,
    group_sent_targets: VecDeque<(u64, SentGroupTargets)>,
    room_capture_suppressed: bool,
    destination: CaptureDestination,
}

impl CaptureState {
    fn invalidate(&mut self) {
        self.generation = self.generation.wrapping_add(1).max(1);
    }

    fn epoch(&self) -> u64 {
        let enabled = if self.group_whisper.is_some() {
            matches!(self.destination, CaptureDestination::Whisper { .. })
        } else {
            self.devices.can_capture() && !self.room_capture_suppressed
        };
        if self.has_room && enabled {
            self.generation
        } else {
            0
        }
    }
}

#[derive(Clone, Copy, PartialEq, uniffi::Record)]
pub struct SpeakerMix {
    pub gain: f32,
    pub pan: f32,
    pub muted: bool,
}

#[derive(Clone, Copy, PartialEq, uniffi::Record)]
pub struct SpeakerSpatialPosition {
    pub azimuth: f32,
    pub elevation: f32,
    pub distance: f32,
}

impl Default for SpeakerMix {
    fn default() -> Self {
        Self {
            gain: 1.0,
            pan: 0.0,
            muted: false,
        }
    }
}

impl SpeakerMix {
    fn add_to(self, samples: &[f32], output: &mut [f32]) {
        if self.muted {
            return;
        }
        // Stereo balance keeps the original Opus stereo image at the centre.
        let left = self.gain * (1.0 - self.pan.max(0.0));
        let right = self.gain * (1.0 + self.pan.min(0.0));
        for (dst, src) in output.chunks_exact_mut(2).zip(samples.chunks_exact(2)) {
            dst[0] += src[0] * left;
            dst[1] += src[1] * right;
        }
    }
}

#[derive(Clone, Copy, Default, uniffi::Record)]
pub struct VoiceDiagnostics {
    pub rx_packets: u64,
    pub rx_gap_slots: u64,
    pub rx_gap_fills: u64,
    pub rx_late: u64,
    pub rx_other_rejected: u64,
    pub rx_longest_interval_ms: u64,
    pub rx_concealed_frames: u64,
    pub rx_recovered_frames: u64,
    pub tx_enqueued: u64,
    pub tx_full: u64,
    pub tx_sent: u64,
}

// A gap is provisional. Reordering can fill it; it does not prove wire loss.
// Track only one talk spurt per source, with bounded history across u16 wrap.
struct Arrival {
    newest: u16,
    missing: Vec<u16>,
    last: Instant,
}

impl Arrival {
    fn record(&mut self, id: u16, now: Instant, stats: &mut VoiceDiagnostics) {
        stats.rx_longest_interval_ms = stats
            .rx_longest_interval_ms
            .max(now.duration_since(self.last).as_millis() as u64);
        self.last = now;
        let forward = id.wrapping_sub(self.newest);
        if forward > 0 && forward < 0x8000 {
            stats.rx_gap_slots += u64::from(forward - 1);
            if forward > 1 || !self.missing.is_empty() {
                // The receive queue accepts at most 50 packets ahead of its playhead.
                // Keep a little more history for reporting a rejected late fill.
                const WINDOW: u16 = 64;
                self.missing.retain(|slot| id.wrapping_sub(*slot) <= WINDOW);
                self.missing
                    .extend((1..=WINDOW.min(forward - 1)).map(|back| id.wrapping_sub(back)));
            }
            self.newest = id;
        } else {
            self.fill_gap(id, stats);
        }
    }

    fn fill_gap(&mut self, id: u16, stats: &mut VoiceDiagnostics) {
        if let Some(index) = self.missing.iter().position(|slot| *slot == id) {
            self.missing.swap_remove(index);
            stats.rx_gap_fills += 1;
        }
    }
}

// Transport IDs distinguish simultaneous connections using one TS identity.
// Whisper and ordinary talk spurts use independent packet ID sequences.
type Source = (ClientId, u64, bool);

// 48 kHz, mono, little-endian PCM from the local intercom release sound.
const RECEIVE_TAIL_PCM: &[u8] = include_bytes!("../assets/intercom_end.pcm");

/// Sound pack clips arrive as 24 kHz mono PCM16. Resample once at selection
/// time, outside the mixer lock. Empty input preserves the original 48 kHz cue.
struct ReceiveClip {
    samples: Vec<f32>,
}

impl ReceiveClip {
    fn new(pcm: &[u8], volume: f32) -> Self {
        let volume = if volume.is_finite() { volume.clamp(0.0, 1.0) } else { 0.0 };
        let mut samples = Vec::new();
        if pcm.is_empty() || pcm.len() > 24_000 * 2 * 10 || pcm.len() % 2 != 0 {
            samples.extend(RECEIVE_TAIL_PCM.chunks_exact(2).map(|p| {
                f32::from(i16::from_le_bytes([p[0], p[1]])) * (0.35 / 32768.0) * volume
            }));
        } else {
            samples.reserve_exact(pcm.len());
            let mut input = pcm.chunks_exact(2).map(|p| {
                f32::from(i16::from_le_bytes([p[0], p[1]])) * (volume / 32768.0)
            }).peekable();
            while let Some(current) = input.next() {
                let next = input.peek().copied().unwrap_or(current);
                samples.extend([current, (current + next) * 0.5]);
            }
        }
        Self { samples }
    }
}

impl Default for ReceiveClip {
    fn default() -> Self {
        Self::new(&[], 1.0)
    }
}

struct ReceiveTail {
    source: Source,
    uid: Option<IdentityUid>,
    position: usize,
}

impl ReceiveTail {
    fn mix(&mut self, output: &mut [f32], clip: &ReceiveClip) -> bool {
        for (&level, stereo) in clip.samples[self.position..].iter().zip(output.chunks_exact_mut(2)) {
            stereo[0] += level;
            stereo[1] += level;
            self.position += 1;
        }
        self.position < clip.samples.len()
    }
}

#[derive(Default)]
struct Priority {
    room: Option<tsclientlib::ChannelId>,
    remote: HashSet<(ClientId, u64)>,
    local: bool,
    gain: Option<f32>,
    active_at: Option<Instant>,
}

// Keep the caller's buffer through the bounded queue. Stale or rejected frames
// never need conversion, and the encoder only borrows one frame of scratch.
enum CapturePcm {
    MonoI16(Vec<u8>),
    Float(Vec<f32>),
}

impl CapturePcm {
    fn valid_frame(&self) -> bool {
        match self {
            Self::MonoI16(bytes) => bytes.len() == FRAME * 2,
            Self::Float(samples) => samples.len() == FRAME || samples.len() == FRAME * 2,
        }
    }

    fn for_encoder<'a>(&'a self, codec: CodecType, scratch: &'a mut [f32; FRAME * 2]) -> &'a [f32] {
        let stereo = codec == CodecType::OpusMusic;
        match self {
            Self::MonoI16(bytes) => {
                let channels = if stereo { 2 } else { 1 };
                let out = &mut scratch[..FRAME * channels];
                for (target, pair) in out.chunks_exact_mut(channels).zip(bytes.chunks_exact(2)) {
                    target.fill(f32::from(i16::from_le_bytes([pair[0], pair[1]])) / 32768.0);
                }
                out
            }
            Self::Float(samples) if stereo && samples.len() == FRAME => {
                for (pair, &sample) in scratch.chunks_exact_mut(2).zip(samples) {
                    pair.fill(sample);
                }
                scratch
            }
            Self::Float(samples) if !stereo && samples.len() == FRAME * 2 => {
                for (sample, pair) in scratch.iter_mut().zip(samples.chunks_exact(2)) {
                    *sample = 0.5 * (pair[0] + pair[1]);
                }
                &scratch[..FRAME]
            }
            Self::Float(samples) => samples,
        }
    }
}

struct MixBuffers {
    output: [f32; FRAME * 2],
    ordinary: [f32; FRAME * 2],
    samples: [f32; FRAME * 2],
}

#[derive(Default)]
struct Playback {
    scratch: Option<Box<MixBuffers>>,
    receive_tone_enabled: bool,
    receive_clip: ReceiveClip,
    heard_whispers: HashSet<Source>,
    receive_tail: Option<ReceiveTail>,
    streams: HashMap<Source, (Option<IdentityUid>, Talker)>,
    blocked_uids: HashSet<IdentityUid>,
    filtered_talk_senders: HashSet<IdentityUid>,
    controls: HashMap<u64, SpeakerMix>,
    spatial_positions: HashMap<u64, (SpeakerSpatialPosition, spatial_audio::Parameters)>,
    spatial_streams: HashMap<Source, spatial_audio::Stream>,
    arrivals: HashMap<Source, Arrival>,
    audible_at: HashMap<Source, Instant>,
    priority: Priority,
    stats: VoiceDiagnostics,
}

impl Playback {
    fn render(&mut self) -> Option<&[f32]> {
        // A waiting jitter buffer and a trailing whisper cue both need the playback clock.
        let idle = self.streams.is_empty() && self.receive_tail.is_none();
        if idle && self.audible_at.is_empty() {
            return None;
        }
        let now = Instant::now();
        self.audible_at
            .retain(|_, at| now.saturating_duration_since(*at) < SPEAKING_HOLD);
        if idle {
            return None;
        }
        let MixBuffers { output, ordinary, samples } = self.scratch.get_or_insert_with(|| {
            Box::new(MixBuffers {
                output: [0.0; FRAME * 2],
                ordinary: [0.0; FRAME * 2],
                samples: [0.0; FRAME * 2],
            })
        }).as_mut();
        output.fill(0.0);
        ordinary.fill(0.0);
        let mut tail_start = None;
        self.streams.retain(|source, (uid, talker)| {
            let rendered = talker.render(samples);
            self.stats.rx_concealed_frames += rendered.concealed_frames as u64;
            self.stats.rx_recovered_frames += rendered.recovered_frames as u64;
            let pcm = &samples[..rendered.samples];
            let energy = pcm
                .iter()
                .map(|sample| f64::from(*sample).powi(2))
                .sum::<f64>();
            let audible =
                !pcm.is_empty() && energy >= SPEAKING_RMS_THRESHOLD.powi(2) * pcm.len() as f64;
            if audible {
                self.audible_at.insert(*source, now);
            }
            let mix = self.controls.get(&source.1).copied().unwrap_or_default();
            if source.2 && self.receive_tone_enabled {
                if audible && !mix.muted && mix.gain > 0.0 {
                    self.heard_whispers.insert(*source);
                }
                if rendered.spurt_ended && self.heard_whispers.remove(source)
                    && tail_start.as_ref().is_none_or(|(offset, _)| rendered.samples < *offset)
                {
                    let tail = ReceiveTail { source: *source, uid: *uid, position: 0 };
                    tail_start = Some((rendered.samples, tail));
                }
            }
            let prioritized = !source.2 && self.priority.remote.contains(&(source.0, source.1));
            if prioritized && audible && !mix.muted && mix.gain > 0.0 {
                self.priority.active_at = Some(now);
            }
            let bus: &mut [f32] = if source.2 || prioritized {
                &mut output[..]
            } else {
                &mut ordinary[..]
            };
            if let Some((_, parameters)) = self.spatial_positions.get(&source.1) {
                if !mix.muted {
                    self.spatial_streams
                        .entry(*source)
                        .or_default()
                        .add_to(pcm, bus, *parameters, mix.gain);
                }
            } else {
                mix.add_to(pcm, bus);
            }
            if talker.finished() {
                self.arrivals.remove(source);
                self.spatial_streams.remove(source);
                false
            } else {
                true
            }
        });
        // Coalesce overlapping releases; a group finishing together must not amplify the cue.
        let mut offset = 0;
        if self.receive_tail.is_none() {
            if let Some((start, tail)) = tail_start {
                offset = start;
                self.receive_tail = Some(tail);
            }
        }
        if let Some(tail) = &mut self.receive_tail {
            let filtered = tail.uid.map_or(!self.filtered_talk_senders.is_empty(), |uid| {
                self.filtered_talk_senders.contains(&uid) || self.blocked_uids.contains(&uid)
            });
            if filtered || !tail.mix(&mut output[offset..], &self.receive_clip) {
                self.receive_tail = None;
            }
        }
        let dim = self
            .priority
            .active_at
            .filter(|at| now.saturating_duration_since(*at) < PRIORITY_HOLD)
            .and(self.priority.gain)
            .unwrap_or(1.0);
        for (sample, ordinary) in output.iter_mut().zip(ordinary.iter().copied()) {
            *sample = (*sample + ordinary * dim).clamp(-1.0, 1.0);
        }
        Some(output)
    }

    fn forget_speaker(&mut self, source: Source) {
        self.heard_whispers.remove(&source);
        if self.receive_tail.as_ref().is_some_and(|tail| tail.source == source) {
            self.receive_tail = None;
        }
        self.streams.remove(&source);
        self.arrivals.remove(&source);
        self.audible_at.remove(&source);
        self.spatial_streams.remove(&source);
    }

    fn member_is_speaking_at(&self, client_id: u16, database_id: u64, now: Instant) -> bool {
        [false, true].into_iter().any(|whisper| {
            self.audible_at
                .get(&(ClientId(client_id), database_id, whisper))
                .is_some_and(|at| now.saturating_duration_since(*at) < SPEAKING_HOLD)
        })
    }
}

#[derive(Clone, Copy, uniffi::Record)]
pub struct ConnectionQuality {
    pub ping_ms: Option<f64>,
    pub deviation_ms: Option<f64>,
    pub incoming_loss: Option<f32>,
    pub outgoing_loss: Option<f32>,
    pub incoming_bytes_per_second: Option<u64>,
    pub outgoing_bytes_per_second: Option<u64>,
}

#[derive(uniffi::Object)]
pub struct Voice {
    quality: Mutex<Option<(Instant, ConnectionQuality)>>,
    pub(crate) member_quality: Mutex<crate::member_quality::MemberQuality>,
    last_tx_at: Mutex<Option<Instant>>,
    capture: mpsc::Sender<CapturedFrame>,
    capture_state: Mutex<CaptureState>,
    talk_history: Mutex<TalkHistory>,
    tx_enqueued: AtomicU64,
    tx_full: AtomicU64,
    tx_sent: AtomicU64,
    enabled: watch::Sender<DeviceState>,
    playback: Mutex<Playback>,
}

pub(crate) struct AudioIo {
    pub capture: mpsc::Receiver<CapturedFrame>,
    route: Option<(u64, CodecType)>,
    encoder: Option<Encoder>,
    pub enabled: watch::Receiver<DeviceState>,
    pub voice: Arc<Voice>,
}

pub(crate) struct CapturedFrame {
    epoch: u64,
    group_segment: u64,
    samples: CapturePcm,
}

#[derive(Default)]
pub(crate) struct CaptureClock {
    next: Option<tokio::time::Instant>,
}

impl CaptureClock {
    pub(crate) fn deadline(&self, now: tokio::time::Instant) -> tokio::time::Instant {
        self.next.map_or(now + CAPTURE_START_BUFFER, |next| next.max(now))
    }

    pub(crate) fn sent(&mut self, scheduled: tokio::time::Instant, now: tokio::time::Instant) {
        // Keep the sample clock through normal timer jitter without sending bursts to catch up.
        self.next = Some((scheduled + CAPTURE_FRAME_INTERVAL).max(now + CAPTURE_FRAME_INTERVAL / 2));
    }

    pub(crate) fn reset(&mut self) {
        self.next = None;
    }
}

impl CapturedFrame {
    pub(crate) fn is_current(&self, voice: &Voice) -> bool {
        self.epoch == voice.capture_epoch()
    }
}

impl AudioIo {
    pub(crate) fn set_room(&mut self, route: Option<(u64, CodecType)>) -> Result<bool, String> {
        if route == self.route {
            return Ok(false);
        }
        let encoder = match route.map(|(_, codec)| codec) {
            Some(CodecType::OpusVoice) => Some(encoder()?),
            Some(CodecType::OpusMusic) => Some(
                Encoder::new(SampleRate::Hz48000, Channels::Stereo, Application::Audio)
                    .map_err(|e| e.to_string())?,
            ),
            Some(_) => return Err("Unsupported audio codec".into()),
            None => None,
        };
        self.route = route;
        self.encoder = encoder;
        let mut capture = self.voice.capture_state.lock().unwrap();
        capture.invalidate();
        capture.has_room = route.is_some();
        capture.destination.suspend_whisper();
        if capture.group_whisper.is_some() {
            self.voice.enabled.send_replace(capture.devices);
        }
        Ok(true)
    }

    #[cfg(test)]
    pub(crate) fn packet(
        &self,
        frame: CapturedFrame,
    ) -> Result<Option<(CodecType, OutPacket)>, String> {
        self.with_encoded_frame(
            frame,
            |destination| {
                matches!(destination, CaptureDestination::Room)
                    .then_some(PacketDestination::Room)
            },
            |codec, packet, _| (codec, packet),
        )
    }

    pub(crate) fn send_frame(
        &self,
        frame: CapturedFrame,
        connection: &mut Connection,
        previous: &mut Option<SentAudio>,
    ) -> Result<bool, String> {
        let epoch = frame.epoch;
        let segment = frame.group_segment;
        if segment != 0 {
            let mut capture = self.voice.capture_state.lock().unwrap();
            if capture.group_whisper == Some(epoch) && capture.epoch() == epoch {
                // This send loop is serial. No earlier segment can enter it after this frame.
                capture.group_segment_progress = segment;
            }
        }
        let book = connection.get_state().map_err(|error| error.to_string())?;
        let packet = self.with_encoded_frame(
            frame,
            |destination| destination.resolve(book),
            |codec, packet, destination| {
                (packet, SentAudio { codec, destination, epoch })
            },
        )?;
        let Some((packet, sent)) = packet else {
            return Ok(false);
        };
        let sent_targets = match &sent.destination {
            PacketDestination::Whisper { rooms, clients } if segment != 0 => Some((
                rooms.clone(),
                clients
                    .iter()
                    .filter_map(|id| book.clients.get(&ClientId(*id)))
                    .filter_map(|client| {
                        client.uid.as_ref().and_then(|uid| identity_uid(Some(uid)))
                    })
                    .collect::<Vec<_>>(),
            )),
            _ => None,
        };
        // Serialize dispatch with a mute or route switch. The earlier check keeps
        // already-retired frames out of the encoder.
        let mut capture = self.voice.capture_state.lock().unwrap();
        if epoch != capture.epoch() {
            return Ok(false);
        }
        let previous_finished = previous.as_ref().is_some_and(|prev| {
            prev.destination != sent.destination
                || prev.codec != sent.codec
                || (!sent.is_room() && prev.epoch != epoch)
        });
        if previous_finished {
            previous.take().unwrap().finish(connection)?;
        }
        connection
            .send_audio(packet)
            .map_err(|error| error.to_string())?;
        if capture.group_whisper == Some(epoch) && !sent.is_room() {
            capture.last_group_whisper_sent = epoch;
            if let Some((rooms, uids)) = sent_targets {
                if capture.group_sent_targets.back().map(|(id, _)| *id) != Some(segment) {
                    if capture.group_sent_targets.len() == 3 {
                        capture.group_sent_targets.pop_front();
                    }
                    capture
                        .group_sent_targets
                        .push_back((segment, SentGroupTargets::default()));
                }
                let (_, targets) = capture.group_sent_targets.back_mut().unwrap();
                targets.rooms.extend(rooms);
                targets.client_uids.extend(uids);
            }
        }
        *previous = Some(sent);
        Ok(true)
    }

    fn with_encoded_frame<T>(
        &self,
        frame: CapturedFrame,
        resolve: impl FnOnce(&CaptureDestination) -> Option<PacketDestination>,
        encode_result: impl FnOnce(CodecType, OutPacket, PacketDestination) -> T,
    ) -> Result<Option<T>, String> {
        let (Some((_, codec)), Some(encoder)) = (self.route, &self.encoder) else {
            return Ok(None);
        };
        let capture = self.voice.capture_state.lock().unwrap();
        if frame.epoch == 0 || frame.epoch != capture.epoch() {
            return Ok(None);
        }
        let Some(destination) = resolve(&capture.destination) else {
            return Ok(None);
        };
        drop(capture);
        let mut scratch = [0.0; FRAME * 2];
        let samples = frame.samples.for_encoder(codec, &mut scratch);
        let packet = encode_packet(encoder, samples, codec, &destination)?;
        Ok(Some(encode_result(codec, packet, destination)))
    }
}

impl Voice {
    pub(crate) fn pair() -> AudioIo {
        let (capture, frames) = mpsc::channel(CAPTURE_QUEUE_FRAMES);
        let (enabled, changes) = watch::channel(DeviceState::default());
        AudioIo {
            capture: frames,
            route: None,
            encoder: None,
            enabled: changes,
            voice: Arc::new(Self {
                capture,
                quality: Mutex::default(),
                member_quality: Mutex::default(),
                last_tx_at: Mutex::default(),
                capture_state: Mutex::default(),
                talk_history: Mutex::default(),
                tx_enqueued: AtomicU64::new(0),
                tx_full: AtomicU64::new(0),
                tx_sent: AtomicU64::new(0),
                enabled,
                playback: Mutex::default(),
            }),
        }
    }

    pub(crate) fn inherit_talk_filter(&self, previous: &Self) {
        let filtered = previous.playback.lock().unwrap().filtered_talk_senders.clone();
        self.playback.lock().unwrap().filtered_talk_senders = filtered;
    }

    pub(crate) fn copy_spatial_positions_from(&self, previous: &Self) {
        let positions = previous.playback.lock().unwrap().spatial_positions.clone();
        self.playback.lock().unwrap().spatial_positions = positions;
    }

    pub(crate) fn clear_spatial_positions(&self) {
        let mut playback = self.playback.lock().unwrap();
        playback.spatial_positions.clear();
        playback.spatial_streams.clear();
    }

    pub(crate) fn update_quality(&self, stats: &tsclientlib::ConnectionStats) {
        use tsclientlib::PacketStat::*;
        let bytes = stats.get_last_second_bytes();
        let sum = |types: [tsclientlib::PacketStat; 3]| {
            types
                .into_iter()
                .map(|kind| u64::from(bytes[kind as usize]))
                .sum::<u64>()
        };
        let incoming = sum([InSpeech, InKeepalive, InControl]);
        let quality = ConnectionQuality {
            ping_ms: (!stats.rtt.is_zero()).then(|| stats.rtt.as_secs_f64() * 1000.0),
            deviation_ms: (!stats.rtt.is_zero()).then(|| stats.rtt_dev.as_secs_f64() * 1000.0),
            outgoing_loss: None,
            incoming_loss: (incoming > 0).then(|| stats.get_packetloss_s2c_total()),
            incoming_bytes_per_second: Some(incoming),
            outgoing_bytes_per_second: Some(sum([OutSpeech, OutKeepalive, OutControl])),
        };
        *self.quality.lock().unwrap() = Some((Instant::now(), quality));
    }

    #[cfg(test)]
    fn receive(&self, packet: InAudioBuf, database_id: u64, uid: Option<&Uid>) {
        self.receive_named(packet, database_id, uid, None);
    }

    pub(crate) fn receive_named(
        &self,
        packet: InAudioBuf,
        database_id: u64,
        uid: Option<&Uid>,
        sender: Option<&str>,
    ) {
        // Background group transmission may advertise output to TS3 without a local player.
        let devices = self.capture_state.lock().unwrap().devices;
        let mut playback = self.playback.lock().unwrap();
        let (from, whisper) = match packet.data().data() {
            AudioData::S2C { from, .. } => (*from, false),
            AudioData::S2CWhisper { from, .. } => (*from, true),
            _ => return,
        };
        let source = (ClientId(from), database_id, whisper);
        let uid = identity_uid(uid);
        let blocked = uid.is_some_and(|uid| playback.blocked_uids.contains(&uid));
        let mix = playback.controls.get(&database_id).copied().unwrap_or_default();
        let filtered = whisper && if let Some(uid) = uid {
            playback.filtered_talk_senders.contains(&uid)
        } else {
            !playback.filtered_talk_senders.is_empty()
        };
        let live = !filtered && devices.output && !devices.output_muted
            && !mix.muted && mix.gain > 0.0;
        if whisper && !blocked && database_id != 0 {
            if let (Some(uid), Some(sender)) = (uid, sender.filter(|s| !s.is_empty())) {
                self.talk_history.lock().unwrap().receive(source, packet.data().data(), uid, sender, live);
            }
        }
        if filtered || !devices.output || devices.output_muted {
            return;
        }
        let unresolved = (source.0, 0, whisper);
        if database_id != 0 && uid.is_some() && playback.streams.contains_key(&unresolved) {
            // Flush frames received before the book could identify this transport ID.
            playback.forget_speaker(unresolved);
        }
        if uid.is_some_and(|uid| playback.blocked_uids.contains(&uid)) {
            playback.forget_speaker(source);
            return;
        }
        if let Some((Some(previous), _)) = playback.streams.get(&source) {
            if uid.is_some_and(|uid| uid != *previous) {
                playback.forget_speaker(source);
            }
        }
        let id = packet.data().data().id();
        let end = packet.data().data().data().len() <= 1;
        let now = Instant::now();
        let playback = &mut *playback;
        let result = match playback.streams.entry(source) {
            Entry::Occupied(mut entry) => {
                let (recorded_uid, talker) = entry.get_mut();
                if uid.is_some() {
                    *recorded_uid = uid;
                }
                talker.push(packet)
            }
            Entry::Vacant(_) if end => Ok(()),
            Entry::Vacant(entry) => Talker::new(id).and_then(|mut talker| {
                talker.push(packet)?;
                entry.insert((uid, talker));
                Ok(())
            }),
        };
        if !end {
            playback.stats.rx_packets += 1;
        }
        match result {
            Ok(_) if end => {
                playback.arrivals.remove(&source);
            }
            Ok(_) => {
                if let Some(arrival) = playback.arrivals.get_mut(&source) {
                    arrival.record(id, now, &mut playback.stats);
                } else {
                    playback.arrivals.insert(
                        source,
                        Arrival {
                            newest: id,
                            missing: Vec::new(),
                            last: now,
                        },
                    );
                }
            }
            Err(ReceiveError::Late) => {
                playback.stats.rx_late += 1;
                if !end {
                    if let Some(arrival) = playback.arrivals.get_mut(&source) {
                        arrival.fill_gap(id, &mut playback.stats);
                    }
                }
            }
            Err(_) => playback.stats.rx_other_rejected += 1,
        }
    }

    pub(crate) fn audio_sent(&self, room: bool) {
        self.tx_sent.fetch_add(1, Ordering::Relaxed);
        let now = Instant::now();
        *self.last_tx_at.lock().unwrap() = Some(now);
        if room {
            let mut playback = self.playback.lock().unwrap();
            if playback.priority.local {
                playback.priority.active_at = Some(now);
            }
        }
    }

    pub(crate) fn sync_priority_speakers(
        &self,
        book: &data::Connection,
        room: Option<tsclientlib::ChannelId>,
    ) {
        let mut playback = self.playback.lock().unwrap();
        let local = book
            .clients
            .get(&book.own_client)
            .is_some_and(|me| me.is_priority_speaker);
        let remote: HashSet<_> = book
            .clients
            .values()
            .filter(|client| {
                client.id != book.own_client
                    && Some(client.channel) == room
                    && client.is_priority_speaker
            })
            .map(|client| (client.id, client.database_id.0))
            .collect();
        let priority = &mut playback.priority;
        if priority.room != room || priority.local != local || priority.remote != remote {
            priority.active_at = None;
        }
        priority.room = room;
        priority.local = local;
        priority.remote = remote;
        let dim = book.server.priority_speaker_dimm_modificator;
        priority.gain = dim.is_finite().then(|| 10.0f32.powf(dim.min(0.0) / 20.0));
    }
}

#[uniffi::export]
impl Voice {
    pub fn clear_talk_history(&self) {
        *self.talk_history.lock().unwrap() = TalkHistory::default();
    }

    pub fn take_talk_history(&self, finish: bool) -> Vec<TalkHistoryClip> {
        let mut history = self.talk_history.lock().unwrap();
        if finish {
            let sources: Vec<_> = history.active.keys().copied().collect();
            for source in sources {
                history.finish(source);
            }
        } else {
            history.finish_idle(Instant::now());
        }
        history.complete.drain(..).collect()
    }

    pub fn set_devices(&self, microphone: bool, output: bool, mic_muted: bool, output_muted: bool) {
        let devices = DeviceState {
            microphone,
            output,
            mic_muted,
            output_muted,
        };
        {
            let mut capture = self.capture_state.lock().unwrap();
            let device_enabled = devices.can_capture();
            if (capture.devices.can_capture() && !device_enabled) || capture.group_whisper.is_some() {
                // Frames queued before a mute or hardware stop cannot survive a restart.
                capture.invalidate();
                capture.destination.suspend_whisper();
            }
            capture.devices = devices;
            self.enabled.send_replace(devices);
        }
        if !output || output_muted {
            let mut playback = self.playback.lock().unwrap();
            playback.streams.clear();
            playback.heard_whispers.clear();
            playback.receive_tail = None;
            playback.arrivals.clear();
            playback.audible_at.clear();
            playback.spatial_streams.clear();
            playback.priority.active_at = None;
        }
    }

    pub fn submit_capture(&self, samples: Vec<f32>) {
        if samples.len() == FRAME {
            self.submit_pcm(self.capture_epoch(), samples);
        }
    }

    pub fn capture_epoch(&self) -> u64 {
        self.capture_state.lock().unwrap().epoch()
    }

    /// Fence ordinary room frames before taking over the physical microphone.
    pub fn set_room_capture_suppressed(&self, suppressed: bool) {
        let mut capture = self.capture_state.lock().unwrap();
        if capture.room_capture_suppressed != suppressed {
            capture.room_capture_suppressed = suppressed;
            capture.invalidate();
        }
    }

    /// Route a shared physical microphone to explicit whisper destinations only.
    /// The token authorizes exactly one capture generation, never ordinary room audio.
    pub fn begin_group_whisper(&self, targets: WhisperTargets) -> u64 {
        let destination = CaptureDestination::whisper(targets);
        let mut capture = self.capture_state.lock().unwrap();
        if !capture.has_room
            || capture.devices.mic_muted
            || capture.devices.output_muted
            || capture.group_whisper.is_some()
            || !matches!(capture.destination, CaptureDestination::Room)
            || !matches!(destination, CaptureDestination::Whisper { .. })
        {
            return 0;
        }
        capture.invalidate();
        capture.destination = destination;
        let token = capture.generation;
        capture.group_whisper = Some(token);
        capture.group_segment_progress = 0;
        capture.group_sent_targets.clear();
        self.enabled.send_replace(DeviceState {
            microphone: true,
            output: true,
            mic_muted: false,
            output_muted: false,
        });
        token
    }

    pub fn group_whisper_active(&self, token: u64) -> bool {
        let capture = self.capture_state.lock().unwrap();
        capture.group_whisper == Some(token) && capture.epoch() == token
    }

    /// Whether this token sent a packet locally. This does not confirm remote receipt.
    pub fn group_whisper_has_sent(&self, token: u64) -> bool {
        token != 0 && self.capture_state.lock().unwrap().last_group_whisper_sent == token
    }

    /// Targets included in at least one locally sent packet for this capture segment.
    pub fn group_whisper_receipt(&self, token: u64, segment: u64) -> GroupWhisperReceipt {
        let capture = self.capture_state.lock().unwrap();
        let active = capture.group_whisper == Some(token) && capture.epoch() == token;
        let targets = (active || capture.last_group_whisper_sent == token)
            .then(|| {
                capture
                    .group_sent_targets
                    .iter()
                    .find(|(id, _)| *id == segment)
            })
            .flatten()
            .map(|(_, targets)| targets);
        GroupWhisperReceipt {
            rooms: targets.map_or_else(Vec::new, |targets| {
                targets.rooms.iter().copied().collect()
            }),
            client_uids: targets.map_or_else(Vec::new, |targets| {
                targets
                    .client_uids
                    .iter()
                    .map(|uid| STANDARD.encode(uid))
                    .collect()
            }),
            complete: !active || capture.group_segment_progress > segment,
        }
    }

    pub fn end_group_whisper(&self, token: u64) {
        let mut capture = self.capture_state.lock().unwrap();
        if capture.group_whisper != Some(token) {
            return;
        }
        capture.invalidate();
        capture.group_whisper = None;
        capture.destination = CaptureDestination::Room;
        self.enabled.send_replace(capture.devices);
    }

    /// One mono i16 LE frame.
    pub fn submit_pcm_i16(&self, epoch: u64, pcm: Vec<u8>) {
        self.enqueue_pcm(epoch, 0, CapturePcm::MonoI16(pcm));
    }

    pub fn submit_group_pcm_i16(&self, token: u64, segment: u64, pcm: Vec<u8>) {
        if segment != 0 {
            self.enqueue_pcm(token, segment, CapturePcm::MonoI16(pcm));
        }
    }

    pub fn submit_pcm(&self, epoch: u64, samples: Vec<f32>) {
        self.enqueue_pcm(epoch, 0, CapturePcm::Float(samples));
    }

    pub fn submit_group_pcm(&self, token: u64, segment: u64, samples: Vec<f32>) {
        if segment != 0 {
            self.enqueue_pcm(token, segment, CapturePcm::Float(samples));
        }
    }
}

impl Voice {
    fn enqueue_pcm(&self, epoch: u64, group_segment: u64, samples: CapturePcm) {
        if epoch == 0 || !samples.valid_frame() {
            return;
        }
        let capture = self.capture_state.lock().unwrap();
        if epoch == capture.epoch() && (group_segment == 0 || capture.group_whisper == Some(epoch))
        {
            match self.capture.try_send(CapturedFrame {
                epoch,
                group_segment,
                samples,
            }) {
                Ok(()) => {
                    self.tx_enqueued.fetch_add(1, Ordering::Relaxed);
                }
                Err(mpsc::error::TrySendError::Full(_)) => {
                    self.tx_full.fetch_add(1, Ordering::Relaxed);
                }
                Err(mpsc::error::TrySendError::Closed(_)) => {}
            }
        }
    }

}

#[uniffi::export]
impl Voice {
    pub fn member_connection_quality(
        &self,
        client_id: u16,
        database_id: u64,
    ) -> Option<ConnectionQuality> {
        self.member_quality
            .lock()
            .unwrap()
            .read(client_id, database_id, Instant::now())
    }

    pub fn member_is_speaking(&self, client_id: u16, database_id: u64) -> bool {
        self.playback
            .lock()
            .unwrap()
            .member_is_speaking_at(client_id, database_id, Instant::now())
    }

    pub fn is_locally_speaking(&self) -> bool {
        self.is_locally_speaking_at(Instant::now())
    }

    pub fn connection_quality(&self) -> Option<ConnectionQuality> {
        self.quality
            .lock()
            .unwrap()
            .as_ref()
            .filter(|(when, _)| when.elapsed().as_secs() < 3)
            .map(|(_, quality)| *quality)
    }

    pub fn diagnostics(&self) -> VoiceDiagnostics {
        VoiceDiagnostics {
            tx_enqueued: self.tx_enqueued.load(Ordering::Relaxed),
            tx_full: self.tx_full.load(Ordering::Relaxed),
            tx_sent: self.tx_sent.load(Ordering::Relaxed),
            ..self.playback.lock().unwrap().stats
        }
    }

    pub fn speaker_mix(&self, database_id: u64) -> SpeakerMix {
        self.playback
            .lock()
            .unwrap()
            .controls
            .get(&database_id)
            .copied()
            .unwrap_or_default()
    }

    pub fn speaker_spatial_position(&self, database_id: u64) -> Option<SpeakerSpatialPosition> {
        self.playback
            .lock()
            .unwrap()
            .spatial_positions
            .get(&database_id)
            .map(|(position, _)| *position)
    }

    pub fn set_speaker_spatial_position(
        &self,
        database_id: u64,
        position: Option<SpeakerSpatialPosition>,
    ) {
        if database_id == 0 {
            return;
        }
        let mut playback = self.playback.lock().unwrap();
        if let Some(position) = position {
            if !position.azimuth.is_finite()
                || !position.elevation.is_finite()
                || !position.distance.is_finite()
            {
                return;
            }
            let position = SpeakerSpatialPosition {
                azimuth: position.azimuth.clamp(-180.0, 180.0),
                elevation: position.elevation.clamp(-45.0, 45.0),
                distance: position.distance.clamp(1.0, 8.0),
            };
            let parameters =
                spatial_audio::Parameters::new(position.azimuth, position.elevation, position.distance);
            playback
                .spatial_positions
                .insert(database_id, (position, parameters));
        } else {
            playback.spatial_positions.remove(&database_id);
            playback.spatial_streams.retain(|source, _| source.1 != database_id);
        }
    }

    /// Applies only to live whispers. Their archive and ordinary room audio stay independent.
    pub fn set_filtered_talk_senders(&self, uids: Vec<String>) {
        let filtered: HashSet<IdentityUid> = uids.iter()
            .filter_map(|uid| STANDARD.decode(uid).ok()?.try_into().ok()).collect();
        let mut playback = self.playback.lock().unwrap();
        let sources: Vec<_> = playback.streams.iter()
            .filter(|(source, (uid, _))| source.2 && uid.map_or(!filtered.is_empty(), |id| filtered.contains(&id)))
            .map(|(source, _)| *source).collect();
        for source in sources {
            playback.forget_speaker(source);
        }
        playback.filtered_talk_senders = filtered;
    }

    pub fn set_blocked_speaker_uids(&self, uids: Vec<String>) {
        let blocked: HashSet<IdentityUid> = uids
            .into_iter()
            .filter_map(|uid| STANDARD.decode(uid).ok()?.try_into().ok())
            .collect();
        let mut playback = self.playback.lock().unwrap();
        let sources: Vec<_> = playback
            .streams
            .iter()
            .filter_map(|(source, (uid, _))| {
                uid.filter(|uid| blocked.contains(uid)).map(|_| *source)
            })
            .collect();
        for source in sources {
            playback.forget_speaker(source);
        }
        playback.blocked_uids = blocked;
    }

    pub fn set_speaker_mix(&self, database_id: u64, mix: SpeakerMix) {
        if database_id == 0 || !mix.gain.is_finite() || !mix.pan.is_finite() {
            return;
        }
        let mix = SpeakerMix {
            gain: mix.gain.clamp(0.0, 2.0),
            pan: mix.pan.clamp(-1.0, 1.0),
            muted: mix.muted,
        };
        let mut playback = self.playback.lock().unwrap();
        if mix.muted || mix.gain == 0.0 {
            playback.heard_whispers.retain(|source| source.1 != database_id);
            if playback.receive_tail.as_ref().is_some_and(|tail| tail.source.1 == database_id) {
                playback.receive_tail = None;
            }
        }
        if mix.muted {
            playback.spatial_streams.retain(|source, _| source.1 != database_id);
        }
        if mix == SpeakerMix::default() {
            playback.controls.remove(&database_id);
        } else {
            playback.controls.insert(database_id, mix);
        }
    }

    pub fn set_intercom_receive_tone(&self, pcm24k: Vec<u8>, volume: f32) {
        let clip = ReceiveClip::new(&pcm24k, volume);
        let mut playback = self.playback.lock().unwrap();
        playback.receive_tail = None;
        playback.receive_clip = clip;
    }

    pub fn set_intercom_receive_tone_enabled(&self, enabled: bool) {
        let mut playback = self.playback.lock().unwrap();
        playback.receive_tone_enabled = enabled;
        if !enabled {
            playback.heard_whispers.clear();
            playback.receive_tail = None;
        }
    }

    pub fn playback_frame(&self) -> Vec<f32> {
        self.playback.lock().unwrap().render()
            .map_or_else(|| vec![0.0; FRAME * 2], <[f32]>::to_vec)
    }

    /// One interleaved stereo f32 LE frame. Empty means FRAME silent stereo samples.
    pub fn playback_pcm(&self) -> Vec<u8> {
        let mut playback = self.playback.lock().unwrap();
        let Some(samples) = playback.render() else {
            return Vec::new();
        };
        let mut pcm = Vec::with_capacity(samples.len() * 4);
        for sample in samples {
            pcm.extend_from_slice(&sample.to_le_bytes());
        }
        pcm
    }
}

impl Voice {
    fn is_locally_speaking_at(&self, now: Instant) -> bool {
        self.last_tx_at
            .lock()
            .unwrap()
            .is_some_and(|at| now.saturating_duration_since(at) < SPEAKING_HOLD)
    }
}

pub(crate) fn encoder() -> Result<Encoder, String> {
    Encoder::new(SampleRate::Hz48000, Channels::Mono, Application::Voip).map_err(|e| e.to_string())
}

#[cfg(test)]
pub(crate) fn encode(
    encoder: &Encoder,
    samples: &[f32],
    codec: CodecType,
) -> Result<OutPacket, String> {
    encode_packet(encoder, samples, codec, &PacketDestination::Room)
}

fn encode_packet(
    encoder: &Encoder,
    samples: &[f32],
    codec: CodecType,
    destination: &PacketDestination,
) -> Result<OutPacket, String> {
    let mut encoded = [0u8; 1275];
    let len = encoder
        .encode_float(samples, &mut encoded[..destination.max_opus_bytes()])
        .map_err(|e| e.to_string())?;
    Ok(destination.packet(codec, &encoded[..len]))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tsproto_packets::packets::Direction;

    #[test]
    fn pcm_balance_preserves_stereo_at_center_and_scales_each_side() {
        let input = [0.25, -0.5, -0.25, 0.5];
        for (gain, pan, expected) in [
            (1.0, 0.0, input),
            (2.0, -1.0, [0.5, 0.0, -0.5, 0.0]),
            (0.5, 1.0, [0.0, -0.25, 0.0, 0.25]),
            (1.0, 0.5, [0.125, -0.5, -0.125, 0.5]),
            (0.0, 0.0, [0.0; 4]),
        ] {
            let mut out = [0.0; 4];
            SpeakerMix {
                gain,
                pan,
                muted: false,
            }
            .add_to(&input, &mut out);
            assert_eq!(out, expected);
        }
    }

    fn tone_packet(enc: &Encoder, id: u16, from: u16, hz: f32) -> Vec<u8> {
        let samples: Vec<_> = (0..FRAME)
            .map(|i| {
                let t = (usize::from(id) * FRAME + i) as f32 / 48000.0;
                (t * std::f32::consts::TAU * hz).sin() * 0.95
            })
            .collect();
        let packet = encode(enc, &samples, CodecType::OpusVoice).unwrap();
        let source = InAudioBuf::try_new(Direction::C2S, packet.into_vec()).unwrap();
        OutAudio::new(&AudioData::S2C {
            id,
            from,
            codec: CodecType::OpusVoice,
            data: source.data().data().data(),
        })
        .into_vec()
    }

    fn pcm_packet(enc: &Encoder, id: u16, from: u16, samples: &[f32]) -> Vec<u8> {
        let packet = encode(enc, samples, CodecType::OpusVoice).unwrap();
        let source = InAudioBuf::try_new(Direction::C2S, packet.into_vec()).unwrap();
        OutAudio::new(&AudioData::S2C {
            id,
            from,
            codec: CodecType::OpusVoice,
            data: source.data().data().data(),
        })
        .into_vec()
    }

    fn deliver(voice: &Voice, packet: Vec<u8>, db_id: u64) {
        voice.receive(
            InAudioBuf::try_new(Direction::S2C, packet).unwrap(),
            db_id,
            None,
        )
    }

    fn channel_rms(frame: &[f32], channel: usize) -> f64 {
        let mut power = 0.0_f64;
        let mut count = 0;
        for &sample in frame.iter().skip(channel).step_by(2) {
            power += f64::from(sample).powi(2);
            count += 1;
        }
        (power / count as f64).sqrt()
    }

    #[test]
    fn byte_playback_matches_float_frames_and_does_not_allocate_idle_scratch() {
        let voice = Voice::pair().voice;
        let reference = Voice::pair().voice;
        for receiver in [&voice, &reference] {
            receiver.set_devices(false, true, false, false);
        }
        assert!(voice.playback_pcm().is_empty());
        assert!(voice.playback.lock().unwrap().scratch.is_none());
        assert_eq!(reference.playback_frame(), vec![0.0; FRAME * 2]);
        let encoder = encoder().unwrap();
        for id in 0..7 {
            let packet = tone_packet(&encoder, id, 7, 480.0);
            deliver(&voice, packet.clone(), 42);
            deliver(&reference, packet, 42);
        }
        let mut heard = false;
        for _ in 0..6 {
            let pcm = voice.playback_pcm();
            let expected = reference.playback_frame();
            assert_eq!(pcm.len(), FRAME * 8);
            for (bytes, sample) in pcm.chunks_exact(4).zip(expected) {
                assert_eq!(bytes, sample.to_le_bytes());
                heard |= sample.abs() > 0.01;
            }
        }
        assert!(heard);
    }

    #[test]
    fn capture_conversion_borrows_input_or_scratch_and_preserves_channel_layout() {
        let raw = CapturePcm::MonoI16([0, 128, 255, 127].repeat(FRAME / 2));
        let mono = CapturePcm::Float([-1.0, 32767.0 / 32768.0].repeat(FRAME / 2));
        let stereo = CapturePcm::Float([0.25, -0.75].repeat(FRAME));
        let mut scratch = [f32::NAN; FRAME * 2];
        let ptr = scratch.as_ptr();
        for codec in [CodecType::OpusVoice, CodecType::OpusMusic] {
            let expected = if codec == CodecType::OpusVoice {
                [-1.0, 32767.0 / 32768.0].repeat(FRAME / 2)
            } else {
                [-1.0, -1.0, 32767.0 / 32768.0, 32767.0 / 32768.0].repeat(FRAME / 2)
            };
            assert_eq!(raw.for_encoder(codec, &mut scratch).as_ptr(), ptr);
            assert_eq!(raw.for_encoder(codec, &mut scratch), expected);
            assert_eq!(mono.for_encoder(codec, &mut scratch), expected);
        }
        assert_eq!(stereo.for_encoder(CodecType::OpusVoice, &mut scratch), &[-0.25; FRAME]);
        for (input, codec) in [(mono, CodecType::OpusVoice), (stereo, CodecType::OpusMusic)] {
            let CapturePcm::Float(original) = &input else { unreachable!() };
            assert_eq!(input.for_encoder(codec, &mut scratch).as_ptr(), original.as_ptr());
        }
    }

    #[test]
    fn byte_capture_validates_size_epoch_and_whisper_segment() {
        let mut io = Voice::pair();
        io.set_room(Some((1, CodecType::OpusVoice))).unwrap();
        io.voice.set_devices(true, true, false, false);
        let epoch = io.voice.capture_epoch();
        let pcm = [0, 128, 255, 127].repeat(FRAME / 2);
        io.voice.submit_pcm_i16(epoch, vec![0; FRAME * 2 - 1]);
        io.voice.submit_pcm_i16(epoch, vec![0; FRAME * 4]);
        io.voice.submit_pcm_i16(epoch, pcm.clone());
        let frame = io.capture.try_recv().unwrap();
        let CapturePcm::MonoI16(bytes) = frame.samples else { panic!("converted before encoding") };
        assert_eq!(bytes, pcm);
        let token = io.voice.begin_group_whisper(WhisperTargets {
            rooms: vec![8],
            client_uids: vec![],
        });
        io.voice.submit_pcm_i16(epoch, pcm.clone());
        io.voice.submit_group_pcm_i16(token, 0, pcm.clone());
        io.voice.submit_group_pcm_i16(token, 9, pcm);
        let whisper = io.capture.try_recv().unwrap();
        assert_eq!(whisper.group_segment, 9);
        assert!(matches!(whisper.samples, CapturePcm::MonoI16(data) if data == bytes));
        assert!(io.capture.try_recv().is_err());
    }

    #[test]
    fn spatial_position_preserves_local_mute_and_restores_stereo_balance_when_disabled() {
        let voice = Voice::pair().voice;
        voice.set_devices(false, true, false, false);
        let original_mix = SpeakerMix { gain: 0.5, pan: -1.0, muted: false };
        voice.set_speaker_mix(42, original_mix);
        voice.set_speaker_spatial_position(42, Some(SpeakerSpatialPosition {
            azimuth: 90.0,
            elevation: 0.0,
            distance: 2.0,
        }));

        let encoder = encoder().unwrap();
        for id in 0..7 {
            deliver(&voice, tone_packet(&encoder, id, 7, 480.0), 42);
        }
        let mut level = [0.0; 2];
        for _ in 0..4 {
            let frame = voice.playback_frame();
            level[0] += channel_rms(&frame, 0);
            level[1] += channel_rms(&frame, 1);
        }
        assert!(level[0] > 0.0 && level[1] > level[0]);

        voice.set_speaker_mix(42, SpeakerMix { muted: true, ..original_mix });
        assert!(voice.playback_frame().iter().all(|sample| *sample == 0.0));
        assert!(voice.playback.lock().unwrap().spatial_streams.is_empty());

        voice.set_speaker_mix(42, original_mix);
        voice.set_speaker_spatial_position(42, None);
        for id in 7..14 {
            deliver(&voice, tone_packet(&encoder, id, 7, 480.0), 42);
        }
        let mut heard = false;
        for _ in 0..6 {
            let frame = voice.playback_frame();
            heard |= channel_rms(&frame, 0) > SPEAKING_RMS_THRESHOLD;
            assert_eq!(channel_rms(&frame, 1), 0.0);
        }
        assert!(heard);
        assert!(voice.speaker_mix(42) == original_mix);
    }

    #[test]
    fn filtering_a_talk_sender_flushes_only_their_whispers() {
        let voice = Voice::pair().voice;
        voice.set_devices(false, true, false, false);
        let encoder = encoder().unwrap();
        let client = 7;
        let database = 42;
        let uid = Uid::from_bytes(&[5; 20]);
        let deliver_whisper = |id| {
            let ordinary = tone_packet(&encoder, id, client, 880.0);
            let ordinary = InAudioBuf::try_new(Direction::S2C, ordinary).unwrap();
            let whisper = OutAudio::new(&AudioData::S2CWhisper {
                id,
                from: client,
                codec: CodecType::OpusVoice,
                data: ordinary.data().data().data(),
            });
            voice.receive_named(
                InAudioBuf::try_new(Direction::S2C, whisper.into_vec()).unwrap(),
                database, Some(uid), Some("Speaker"),
            );
        };
        let audible = || channel_rms(&voice.playback_frame(), 0) > SPEAKING_RMS_THRESHOLD;

        for id in 0..8 {
            deliver_whisper(id);
        }
        assert!((0..8).any(|_| audible()));
        let source = (ClientId(client), database, true);
        assert!(voice.playback.lock().unwrap().audible_at.contains_key(&source));

        voice.set_filtered_talk_senders(vec![uid.to_string()]);
        {
            let playback = voice.playback.lock().unwrap();
            assert!(!playback.streams.contains_key(&source));
            assert!(!playback.arrivals.contains_key(&source));
            assert!(!playback.audible_at.contains_key(&source));
        }
        let accepted = voice.diagnostics().rx_packets;
        for id in 8..16 {
            deliver_whisper(id);
        }
        assert_eq!(voice.diagnostics().rx_packets, accepted);
        assert!(!audible());

        for id in 0..8 {
            deliver(&voice, tone_packet(&encoder, id, client, 440.0), database);
        }
        assert!((0..8).any(|_| audible()));

        voice.set_filtered_talk_senders(vec![]);
        deliver_whisper(16);
        assert!(voice.playback.lock().unwrap().streams.contains_key(&source));
    }

    fn receive_test_packet(voice: &Voice, id: u16, sender: u16, data: &[u8], whisper: bool) {
        let codec = CodecType::OpusVoice;
        let audio = if whisper {
            AudioData::S2CWhisper {
                id,
                from: sender,
                codec,
                data,
            }
        } else {
            AudioData::S2C {
                id,
                from: sender,
                codec,
                data,
            }
        };
        voice.receive_named(
            InAudioBuf::try_new(Direction::S2C, OutAudio::new(&audio).into_vec()).unwrap(),
            u64::from(sender),
            Some(Uid::from_bytes(&[5; 20])),
            Some("Test"),
        );
    }

    fn test_whisper_payload() -> Vec<u8> {
        let packet = tone_packet(&encoder().unwrap(), 0, 1, 650.0);
        let packet = InAudioBuf::try_new(Direction::S2C, packet).unwrap();
        packet.data().data().data().to_vec()
    }

    #[test]
    fn receive_tail_follows_rendered_whisper_and_stays_out_of_history() {
        let payload = test_whisper_payload();
        for (explicit_end, whisper, enabled) in [
            (true, true, true),
            (false, true, true),
            (true, false, true),
            (true, true, false),
        ] {
            let voice = Voice::pair().voice;
            let reference = Voice::pair().voice;
            voice.set_intercom_receive_tone_enabled(enabled);
            for v in [&voice, &reference] {
                v.set_devices(false, true, false, false);
                // The previous packet can arrive after the end marker.
                receive_test_packet(v, 1, 7, &payload, whisper);
                if explicit_end {
                    receive_test_packet(v, 3, 7, &[], whisper);
                }
                receive_test_packet(v, 2, 7, &payload, whisper);
            }
            let mut different = Vec::new();
            for tick in 0..16 {
                if voice.playback_frame() != reference.playback_frame() {
                    different.push(tick);
                }
            }
            if whisper && enabled {
                let start = if explicit_end { 2 } else { 5 };
                // The decaying WAV is already digitally silent in its last frame.
                assert_eq!(different, (start..start + 3).collect::<Vec<_>>());
            } else {
                assert!(different.is_empty());
            }
            let live = voice.take_talk_history(true);
            let plain = reference.take_talk_history(true);
            assert_eq!(live.len(), plain.len());
            assert!(live.iter().zip(plain).all(|(a, b)| a.pcm == b.pcm));
        }
    }

    #[test]
    fn receive_tail_obeys_muting_filtering_and_audible_playout() {
        let payload = test_whisper_payload();
        let silent = pcm_packet(&encoder().unwrap(), 1, 7, &[0.0; FRAME]);
        let silent = InAudioBuf::try_new(Direction::S2C, silent).unwrap();
        for case in [
            "filtered",
            "blocked",
            "speaker muted",
            "output muted",
            "disabled",
            "silence",
        ] {
            let voice = Voice::pair().voice;
            voice.set_devices(false, true, false, false);
            voice.set_intercom_receive_tone_enabled(true);
            let uid = Uid::from_bytes(&[5; 20]).to_string();
            let data = if case == "silence" {
                silent.data().data().data()
            } else {
                &payload
            };
            receive_test_packet(&voice, 1, 7, data, true);
            voice.playback_frame();
            match case {
                "filtered" => voice.set_filtered_talk_senders(vec![uid]),
                "blocked" => voice.set_blocked_speaker_uids(vec![uid]),
                "speaker muted" => voice.set_speaker_mix(
                    7,
                    SpeakerMix {
                        muted: true,
                        ..Default::default()
                    },
                ),
                "output muted" => voice.set_devices(false, false, false, true),
                "disabled" => voice.set_intercom_receive_tone_enabled(false),
                _ => (),
            }
            receive_test_packet(&voice, 2, 7, &[], true);
            for _ in 0..6 {
                assert!(
                    voice.playback_frame().iter().all(|n| n.abs() < 0.0001),
                    "{case}"
                );
            }
        }
    }

    #[test]
    fn receive_tail_uses_selected_clip_gain_and_stops_on_replacement() {
        let voice = Voice::pair().voice;
        voice.set_devices(false, true, false, false);
        voice.set_intercom_receive_tone_enabled(true);
        voice.set_intercom_receive_tone([0, 64, 0, 192].repeat(FRAME), 0.5);
        receive_test_packet(&voice, 1, 7, &test_whisper_payload(), true);
        receive_test_packet(&voice, 2, 7, &[], true);
        voice.playback_frame();
        assert_eq!(&voice.playback_frame()[..8], &[0.25, 0.25, 0., 0., -0.25, -0.25, 0., 0.]);
        voice.set_intercom_receive_tone(Vec::new(), 1.0);
        assert!(voice.playback_frame().iter().all(|&v| v == 0.0));
        assert!(ReceiveClip::new(&[1, 1], f32::NAN).samples.iter().all(|&v| v == 0.0));
    }

    #[test]
    fn receive_tail_coalesces_simultaneous_endings_and_stops_when_disabled() {
        let voice = Voice::pair().voice;
        voice.set_devices(false, true, false, false);
        voice.set_intercom_receive_tone_enabled(true);
        let payload = test_whisper_payload();
        for sender in [6, 7] {
            receive_test_packet(&voice, 1, sender, &payload, true);
            receive_test_packet(&voice, 2, sender, &[], true);
        }
        voice.playback_frame();
        let frame = voice.playback_frame();
        let first_tail_frame: Vec<_> = RECEIVE_TAIL_PCM
            .chunks_exact(2)
            .take(FRAME)
            .flat_map(|p| [f32::from(i16::from_le_bytes([p[0], p[1]])) * (0.35 / 32768.0); 2])
            .collect();
        assert_eq!(frame, first_tail_frame);
        voice.set_intercom_receive_tone_enabled(false);
        assert!(voice.playback_frame().iter().all(|&v| v == 0.0));
        voice.set_intercom_receive_tone_enabled(true);
        assert!(voice.playback_frame().iter().all(|&v| v == 0.0));
    }

    #[test]
    fn receive_tail_treats_queued_spurts_and_archive_rollover_independently() {
        let voice = Voice::pair().voice;
        voice.set_devices(false, true, false, false);
        voice.set_intercom_receive_tone_enabled(true);
        let payload = test_whisper_payload();
        for id in 1..=3002 {
            receive_test_packet(&voice, id, 7, &payload, true);
            voice.playback_frame();
            assert!(voice.playback.lock().unwrap().receive_tail.is_none());
        }
        assert!(!voice.take_talk_history(false).is_empty()); // a 60 s archive chunk
        receive_test_packet(&voice, 3003, 7, &[], true);
        for id in 3004..3014 {
            receive_test_packet(&voice, id, 7, &payload, true);
        }
        receive_test_packet(&voice, 3014, 7, &[], true);
        voice.playback_frame();
        assert!(voice.playback.lock().unwrap().receive_tail.is_some());
        for _ in 0..10 {
            voice.playback_frame();
        }
        assert!(voice.playback.lock().unwrap().receive_tail.is_none());
        voice.playback_frame();
        assert!(voice.playback.lock().unwrap().receive_tail.is_some());
    }

    #[test]
    fn local_talk_history_can_keep_a_filtered_clip_without_playing_it() {
        let voice = Voice::pair().voice;
        voice.set_devices(false, true, false, false);
        let encoder = encoder().unwrap();
        let uid = Uid::from_bytes(&[5; 20]);
        voice.set_filtered_talk_senders(vec![uid.to_string()]);
        let receive = |id: u16, end: bool| {
            let tone = InAudioBuf::try_new(Direction::S2C, tone_packet(&encoder, id, 7, 800.0))
                .unwrap();
            let data = if end { &[] } else { tone.data().data().data() };
            let packet = OutAudio::new(&AudioData::S2CWhisper {
                id, from: 7, codec: CodecType::OpusVoice, data,
            });
            voice.receive_named(
                InAudioBuf::try_new(Direction::S2C, packet.into_vec()).unwrap(),
                42, Some(uid), Some("Speaker"),
            );
        };

        receive(1, false);
        voice.clear_talk_history();
        assert!(voice.take_talk_history(true).is_empty());
        for id in 2..7 {
            receive(id, false);
        }
        receive(7, true);
        let history = voice.take_talk_history(false);
        assert_eq!(history.len(), 1);
        assert_eq!(history[0].sender, "Speaker");
        assert!(history[0].not_played_live);
        assert_eq!(history[0].sender_uid, uid.to_string());
        assert!(history[0].pcm.iter().any(|n| n.unsigned_abs() > 20));
        assert!(voice.playback_frame().iter().all(|n| *n == 0.0));

        voice.set_blocked_speaker_uids(vec![uid.to_string()]);
        receive(8, false);
        receive(9, true);
        assert!(voice.take_talk_history(true).is_empty());
    }

    fn measured_frequency(frames: &[Vec<f32>], channel: usize) -> f64 {
        let mut crossings = 0usize;
        let mut previous = frames[0][channel];
        for frame in frames {
            for &sample in frame.iter().skip(channel).step_by(2) {
                if previous < 0.0 && sample >= 0.0 {
                    crossings += 1;
                }
                previous = sample;
            }
        }
        crossings as f64 * 48_000.0 / (frames.len() * FRAME) as f64
    }

    fn marker_onset(frames: &[Vec<f32>], channel: usize, from_tick: usize) -> usize {
        const WINDOW: usize = 240; // 5 ms, below the 10 ms phase-period tolerance.
        const STEP: usize = 24;
        let samples: Vec<_> = frames
            .iter()
            .flat_map(|frame| frame.iter().skip(channel).step_by(2).copied())
            .collect();
        let search_start = from_tick * FRAME - 10 * FRAME;
        let search_end = (from_tick + 10) * FRAME;
        let mut start = search_start;
        while start + WINDOW <= search_end {
            let mut re = 0.0_f64;
            let mut im = 0.0_f64;
            for (i, &sample) in samples[start..start + WINDOW].iter().enumerate() {
                let phase = i as f64 * std::f64::consts::TAU * 2_000.0 / 48_000.0;
                re += f64::from(sample) * phase.cos();
                im += f64::from(sample) * phase.sin();
            }
            let strength = 2.0 * re.hypot(im) / WINDOW as f64;
            if strength > 0.2 {
                return start;
            }
            start += STEP;
        }
        panic!("2 kHz marker not found near tick {from_tick}")
    }

    #[test]
    fn arrival_diagnostics_distinguish_reordering_missing_and_late_packets() {
        let io = Voice::pair();
        io.voice.set_devices(false, true, false, false);
        let enc = encoder().unwrap();
        for id in [100, 102] {
            deliver(&io.voice, tone_packet(&enc, id, 7, 440.0), 10);
        }
        assert_eq!(io.voice.diagnostics().rx_gap_slots, 1);
        deliver(&io.voice, tone_packet(&enc, 101, 7, 440.0), 10);
        assert_eq!(io.voice.diagnostics().rx_gap_fills, 1);
        deliver(&io.voice, tone_packet(&enc, 104, 7, 440.0), 10);
        for _ in 0..5 {
            io.voice.playback_frame();
        }
        let before = io.voice.diagnostics();
        assert_eq!(
            (before.rx_gap_slots, before.rx_gap_fills, before.rx_late),
            (2, 1, 0)
        );
        deliver(&io.voice, tone_packet(&enc, 103, 7, 440.0), 10);
        let after = io.voice.diagnostics();
        assert_eq!(
            (after.rx_packets, after.rx_gap_fills, after.rx_late),
            (5, 2, 1)
        );
        assert_eq!((after.tx_full, after.rx_other_rejected), (0, 0));
        // Simultaneous source, wrap-around, and a new talk spurt after mute.
        for id in [65534, 0, 65535] {
            deliver(&io.voice, tone_packet(&enc, id, 8, 440.0), 11);
        }
        assert_eq!(
            (
                io.voice.diagnostics().rx_gap_slots,
                io.voice.diagnostics().rx_gap_fills
            ),
            (3, 3)
        );
        io.voice.set_devices(false, false, false, true);
        io.voice.set_devices(false, true, false, false);
        deliver(&io.voice, tone_packet(&enc, 220, 7, 440.0), 10);
        assert_eq!(io.voice.diagnostics().rx_gap_slots, 3);
    }

    #[test]
    fn member_activity_uses_audible_pcm_and_expires_after_playback_stops() {
        let io = Voice::pair();
        let voice = io.voice;
        voice.set_devices(false, true, false, false);
        let encoder = encoder().unwrap();
        let silence = vec![0.0; FRAME];
        for id in 0..8 {
            deliver(&voice, pcm_packet(&encoder, id, 7, &silence), 10);
            voice.playback_frame();
            assert!(!voice.member_is_speaking(7, 10));
        }

        for id in 8..16 {
            deliver(&voice, tone_packet(&encoder, id, 7, 440.0), 10);
            voice.playback_frame();
        }
        assert!(voice.member_is_speaking(7, 10));
        let now = Instant::now();
        assert!(voice
            .playback
            .lock()
            .unwrap()
            .member_is_speaking_at(7, 10, now));
        assert!(!voice.playback.lock().unwrap().member_is_speaking_at(
            7,
            10,
            now + SPEAKING_HOLD + Duration::from_millis(1)
        ));
        assert!(!voice.member_is_speaking(8, 11));

        assert!(!voice.is_locally_speaking());
        voice.audio_sent(true);
        assert!(voice.is_locally_speaking());
        assert!(!voice
            .is_locally_speaking_at(Instant::now() + SPEAKING_HOLD + Duration::from_millis(1)));
    }

    #[test]
    fn receive_recovers_after_two_missing_ticks_without_delaying_other_speaker() {
        const TICKS: u16 = 250; // 5 s at 20 ms per playback tick.
        const MARKER_TICK: u16 = 200;
        const LONG_GAP_TICK: u16 = 220;
        let normal = Voice::pair();
        let delayed = Voice::pair();
        for voice in [&normal.voice, &delayed.voice] {
            voice.set_devices(false, true, false, false);
            voice.set_speaker_mix(
                10,
                SpeakerMix {
                    pan: -1.0,
                    ..Default::default()
                },
            );
            voice.set_speaker_mix(
                11,
                SpeakerMix {
                    pan: 1.0,
                    ..Default::default()
                },
            );
        }
        let (a, b) = (encoder().unwrap(), encoder().unwrap());
        let mut held = [None, None];
        let mut normal_frames = Vec::with_capacity(usize::from(TICKS));
        let mut delayed_frames = Vec::with_capacity(usize::from(TICKS));
        let mut short_gap_nonzero = 0;
        let mut prolonged_nonzero = 0;
        let mut recovered_ms = Vec::new();

        for id in 0..TICKS {
            let hz = if id == MARKER_TICK { 2_000.0 } else { 440.0 };
            let delayed_a_packet = tone_packet(&a, id, 7, hz);
            let b_packet = tone_packet(&b, id, 8, hz);
            deliver(&normal.voice, delayed_a_packet.clone(), 10);
            deliver(&normal.voice, b_packet.clone(), 11);
            deliver(&delayed.voice, b_packet, 11);

            match id {
                40 | 41 => held[usize::from(id - 40)] = Some(delayed_a_packet),
                42 => {
                    deliver(&delayed.voice, held[0].take().unwrap(), 10);
                    deliver(&delayed.voice, held[1].take().unwrap(), 10);
                    deliver(&delayed.voice, delayed_a_packet, 10);
                }
                LONG_GAP_TICK.. => {}
                _ => deliver(&delayed.voice, delayed_a_packet, 10),
            }

            normal_frames.push(normal.voice.playback_frame());
            let delayed_frame = delayed.voice.playback_frame();
            if (40..42).contains(&id) && channel_rms(&delayed_frame, 0) >= 0.001 {
                short_gap_nonzero += 1;
            }
            if id >= LONG_GAP_TICK && channel_rms(&delayed_frame, 0) >= 0.001 {
                prolonged_nonzero += 1;
            }
            assert!(delayed_frame.iter().skip(1).step_by(2).eq(normal_frames
                .last()
                .unwrap()
                .iter()
                .skip(1)
                .step_by(2)));
            if matches!(id, 42 | 67 | 92 | 142 | 199) {
                recovered_ms.push(delayed.voice.diagnostics().rx_recovered_frames as f64 / 48.0);
            }
            delayed_frames.push(delayed_frame);
        }

        let normal_a_marker = marker_onset(&normal_frames, 0, usize::from(MARKER_TICK));
        let normal_b_marker = marker_onset(&normal_frames, 1, usize::from(MARKER_TICK));
        let delayed_a_marker = marker_onset(&delayed_frames, 0, usize::from(MARKER_TICK));
        let delayed_b_marker = marker_onset(&delayed_frames, 1, usize::from(MARKER_TICK));
        let baseline_skew = normal_a_marker as isize - normal_b_marker as isize;
        let recovered_skew = delayed_a_marker as isize - delayed_b_marker as isize;
        let recovery_delay_samples = recovered_skew - baseline_skew;
        let recovered_hz = measured_frequency(&delayed_frames[60..190], 0);
        let other_hz = measured_frequency(&delayed_frames[60..190], 1);
        let prolonged_tail_silent = delayed_frames[240..]
            .iter()
            .all(|frame| channel_rms(frame, 0) < 0.001);
        let other_marker_shift = delayed_b_marker as isize - normal_b_marker as isize;

        eprintln!(
            "gap PLC={short_gap_nonzero}/2 frames, marker recovery delay={recovery_delay_samples} samples ({:.2} ms), other marker shift={other_marker_shift} samples, recovered={recovered_hz:.2} Hz, other={other_hz:.2} Hz, long-gap nonzero={prolonged_nonzero}/30, final silence={prolonged_tail_silent}",
            recovery_delay_samples as f64 * 1000.0 / 48_000.0
        );
        eprintln!("Recovered ms at 0, 0.5, 1, 2 and 3.14 seconds: {recovered_ms:?}");
        assert_eq!(short_gap_nonzero, 2);
        assert_eq!(recovered_ms[0], 0.0);
        assert!(recovered_ms.windows(2).all(|step| step[0] <= step[1]));
        assert!(0.0 < recovered_ms[2] && recovered_ms[2] < recovered_ms[3]);
        assert!((30.0..=40.0).contains(&recovered_ms[4]));
        assert_eq!(normal.voice.diagnostics().rx_recovered_frames, 0);
        assert!(recovery_delay_samples.abs() <= 480);
        assert!(
            other_marker_shift.abs() <= 480,
            "other stream marker shifted by {other_marker_shift} samples"
        );
        assert!(
            (430.0..=450.0).contains(&recovered_hz),
            "{recovered_hz:.2} Hz"
        );
        assert!((430.0..=450.0).contains(&other_hz), "{other_hz:.2} Hz");
        assert!(prolonged_nonzero > 0 && prolonged_nonzero < 30);
        assert!(prolonged_tail_silent);
    }

    #[test]
    fn receive_tone_is_stable_for_uniform_and_three_packet_bursts() {
        // This is a deterministic offline comparison: each case receives the same
        // ordered Opus stream and renders one frame per packet. It does not model
        // wall-clock network jitter or a real 20 ms audio callback.
        fn measure(batch: u16) -> (f64, usize, usize, VoiceDiagnostics) {
            const FRAMES: u16 = 660;
            const WARMUP: u16 = 60;
            let io = Voice::pair();
            io.voice.set_devices(false, true, false, false);
            let enc = encoder().unwrap();
            let mut crossings = 0;
            let mut previous = 0.0;
            let mut silent_frames = 0;
            let mut clipped_samples = 0;
            for first in (0..FRAMES).step_by(usize::from(batch)) {
                for id in first..first + batch {
                    deliver(&io.voice, tone_packet(&enc, id, 7, 1_000.0), 10);
                }
                for id in first..first + batch {
                    let frame = io.voice.playback_frame();
                    if id < WARMUP {
                        continue;
                    }
                    let mut power = 0.0;
                    for &sample in frame.iter().step_by(2) {
                        power += f64::from(sample).powi(2);
                        crossings += usize::from(previous < 0.0 && sample >= 0.0);
                        previous = sample;
                        clipped_samples += usize::from(sample.abs() >= 0.999);
                    }
                    silent_frames += usize::from((power / FRAME as f64).sqrt() < 0.001);
                }
            }
            let seconds = f64::from(FRAMES - WARMUP) * FRAME as f64 / 48_000.0;
            (
                crossings as f64 / seconds,
                silent_frames,
                clipped_samples,
                io.voice.diagnostics(),
            )
        }

        let uniform = measure(1);
        let burst = measure(3);
        for (label, (hz, silent, clipped, stats)) in
            [("uniform", uniform), ("three-packet burst", burst)]
        {
            eprintln!(
                "{label}: {hz:.2} Hz, {silent} silent frames, {clipped} clipped samples, {} received packets, {} missing slots, {} late packets",
                stats.rx_packets, stats.rx_gap_slots, stats.rx_late
            );
            assert!((999.0..=1_001.0).contains(&hz), "{label}: {hz:.2} Hz");
            assert_eq!(silent, 0, "{label}: silent frames");
            assert_eq!(clipped, 0, "{label}: clipped samples");
            assert_eq!(stats.rx_packets, 660, "{label}: packet count");
            assert_eq!(stats.rx_gap_slots, 0, "{label}: missing slots");
            assert_eq!(stats.rx_late, 0, "{label}: late packets");
        }
    }

    #[test]
    fn five_frame_input_batches_are_sent_at_a_steady_cadence() {
        let mut io = Voice::pair();
        io.set_room(Some((1, CodecType::OpusVoice))).unwrap();
        io.voice.set_devices(true, true, false, false);
        let mut clock = CaptureClock::default();
        let origin = tokio::time::Instant::now();
        let mut next = clock.deadline(origin);
        assert_eq!(next, origin + CAPTURE_START_BUFFER);
        let mut sent = 0;
        for elapsed in 0..1_300 {
            let now = origin + Duration::from_millis(elapsed);
            // Typical five-frame iOS callbacks alternate between 92 and 108 ms.
            if elapsed < 1_200 && (elapsed % 200 == 0 || elapsed % 200 == 92) {
                for _ in 0..5 {
                    io.voice.submit_capture(vec![0.1; FRAME]);
                }
            }
            if now == next && sent < 60 {
                let frame = io.capture.try_recv().unwrap();
                assert!(frame.is_current(&io.voice));
                let actual = now + Duration::from_millis(1);
                clock.sent(next, actual);
                next = clock.deadline(actual);
                assert_eq!(next, now + CAPTURE_FRAME_INTERVAL);
                sent += 1;
            }
        }
        assert_eq!(sent, 60);
        assert_eq!(io.voice.diagnostics().tx_full, 0);
        assert!(io.capture.try_recv().is_err());
        let late = origin + Duration::from_secs(2);
        clock.sent(origin + Duration::from_secs(1), late);
        assert_eq!(clock.deadline(late), late + CAPTURE_FRAME_INTERVAL / 2);
        clock.reset();
        assert_eq!(clock.deadline(late), late + CAPTURE_START_BUFFER);
    }

    #[test]
    fn full_capture_queue_counts_only_eligible_frames() {
        let mut io = Voice::pair();
        io.set_room(Some((1, CodecType::OpusVoice))).unwrap();
        io.voice.set_devices(true, true, false, false);
        for _ in 0..6 {
            io.voice.submit_capture(vec![0.1; FRAME]);
        }
        assert_eq!(io.voice.diagnostics().tx_full, 0);
        for _ in 6..CAPTURE_QUEUE_FRAMES + 3 {
            io.voice.submit_capture(vec![0.1; FRAME]);
        }
        let capacity = CAPTURE_QUEUE_FRAMES as u64;
        let stats = io.voice.diagnostics();
        assert_eq!((stats.tx_enqueued, stats.tx_full, stats.tx_sent), (capacity, 3, 0));
        io.capture.try_recv().unwrap();
        io.voice.submit_capture(vec![0.1; FRAME]);
        io.voice.set_devices(true, true, true, false);
        io.voice.submit_capture(vec![0.1; FRAME]);
        let stats = io.voice.diagnostics();
        assert_eq!(
            (stats.tx_enqueued, stats.tx_full, stats.rx_packets),
            (capacity + 1, 3, 0)
        );
    }

    #[test]
    fn capture_restart_rejects_queued_frames_and_callbacks_from_the_previous_epoch() {
        let mut io = Voice::pair();
        io.set_room(Some((1, CodecType::OpusVoice))).unwrap();
        io.voice.set_devices(true, true, false, false);

        for (microphone, mic_muted) in [(false, false), (true, true)] {
            let old_epoch = io.voice.capture_epoch();
            io.voice.submit_pcm(old_epoch, vec![0.1; FRAME]);
            io.voice.set_devices(microphone, true, mic_muted, false);
            assert_eq!(io.voice.capture_epoch(), 0);
            io.voice.set_devices(true, true, false, false);

            let new_epoch = io.voice.capture_epoch();
            assert_ne!(new_epoch, 0);
            assert_ne!(new_epoch, old_epoch);
            let queued = io.capture.try_recv().unwrap();
            assert!(io.packet(queued).unwrap().is_none());
            io.voice.submit_pcm(old_epoch, vec![0.2; FRAME]);
            assert!(io.capture.try_recv().is_err());
            io.voice.submit_pcm(new_epoch, vec![0.3; FRAME]);
            let fresh = io.capture.try_recv().unwrap();
            assert!(io.packet(fresh).unwrap().is_some());
        }
        io.set_room(None).unwrap();
        assert_eq!(io.voice.capture_epoch(), 0);
    }

    #[test]
    fn group_whisper_preserves_room_suppression_until_release() {
        let mut io = Voice::pair();
        io.set_room(Some((1, CodecType::OpusVoice))).unwrap();
        io.voice.set_devices(true, true, false, false);
        let old_epoch = io.voice.capture_epoch();
        io.voice.submit_pcm(old_epoch, vec![0.1; FRAME]);
        io.voice.set_room_capture_suppressed(true);
        assert_eq!(io.voice.capture_epoch(), 0);
        let stale = io.capture.try_recv().unwrap();
        assert!(io.packet(stale).unwrap().is_none());
        let token = io.voice.begin_group_whisper(WhisperTargets {
            rooms: vec![8],
            client_uids: vec![],
        });
        assert!(io.voice.group_whisper_active(token));
        assert!(!io.voice.group_whisper_has_sent(token));
        io.voice.submit_pcm(token, vec![0.2; FRAME]);
        assert!(!io.voice.group_whisper_has_sent(token));
        io.voice.end_group_whisper(token);
        assert!(!io.voice.group_whisper_has_sent(token));
        assert_eq!(io.voice.capture_epoch(), 0);
        let stale = io.capture.try_recv().unwrap();
        assert!(io.packet(stale).unwrap().is_none());
        io.voice.set_room_capture_suppressed(false);
        let new_epoch = io.voice.capture_epoch();
        assert_ne!(new_epoch, 0);
        assert_ne!(new_epoch, old_epoch);
    }

    #[test]
    fn group_whisper_does_not_enable_room_on_background_route() {
        let mut io = Voice::pair();
        io.set_room(Some((1, CodecType::OpusVoice))).unwrap();
        assert_eq!(io.voice.capture_epoch(), 0);
        let token = io.voice.begin_group_whisper(WhisperTargets {
            rooms: vec![8],
            client_uids: vec![],
        });
        assert_ne!(token, 0);
        assert!(io.voice.group_whisper_active(token));
        assert!(io.enabled.borrow().microphone);
        io.set_room(Some((2, CodecType::OpusVoice))).unwrap();
        assert!(!io.voice.group_whisper_active(token));
        assert_eq!(io.voice.capture_epoch(), 0);
        io.voice.end_group_whisper(token);
        assert!(!io.enabled.borrow().microphone);
        assert_eq!(io.voice.capture_epoch(), 0);
    }

    #[test]
    fn switching_whisper_routes_drops_retired_frames_and_never_falls_back() {
        let mut io = Voice::pair();
        io.set_room(Some((1, CodecType::OpusVoice))).unwrap();
        io.voice.set_devices(true, true, false, false);
        let packet = |io: &mut AudioIo| {
            let frame = io.capture.try_recv().unwrap();
            io.with_encoded_frame(
                frame,
                |route| match route {
                    CaptureDestination::Room => Some(PacketDestination::Room),
                    CaptureDestination::Whisper { rooms, .. } => {
                        Some(PacketDestination::Whisper {
                            rooms: rooms.clone(),
                            clients: vec![],
                        })
                    }
                    CaptureDestination::Unavailable => None,
                },
                |_, packet, _| packet.header().packet_type(),
            )
            .unwrap()
        };

        io.voice.submit_capture(vec![0.1; FRAME]);
        io.voice.set_room_capture_suppressed(true);
        let token = io.voice.begin_group_whisper(WhisperTargets {
            rooms: vec![8],
            client_uids: vec![],
        });
        assert_ne!(token, 0);
        assert!(packet(&mut io).is_none());
        io.voice.submit_pcm(token, vec![0.1; FRAME]);
        assert_eq!(
            packet(&mut io),
            Some(tsproto_packets::packets::PacketType::VoiceWhisper)
        );

        // A room change invalidates the held whisper and any queued frames.
        io.voice.submit_pcm(token, vec![0.1; FRAME]);
        io.set_room(Some((2, CodecType::OpusVoice))).unwrap();
        assert!(packet(&mut io).is_none());
        io.voice.submit_capture(vec![0.1; FRAME]);
        assert!(io.capture.try_recv().is_err());
        io.voice.end_group_whisper(token);

        // A wholly unavailable group also keeps ordinary capture closed.
        let unavailable = io.voice.begin_group_whisper(WhisperTargets {
            rooms: vec![],
            client_uids: vec![],
        });
        assert_eq!(unavailable, 0);
        io.voice.submit_capture(vec![0.1; FRAME]);
        assert!(io.capture.try_recv().is_err());
        io.voice.set_room_capture_suppressed(false);
        io.voice.submit_capture(vec![0.1; FRAME]);
        assert_eq!(
            packet(&mut io),
            Some(tsproto_packets::packets::PacketType::Voice)
        );
    }

    #[test]
    fn priority_attenuates_ordinary_audio_without_ducking_whispers() {
        let mixed = Voice::pair().voice;
        let ordinary = Voice::pair().voice;
        let priority = Voice::pair().voice;
        let whisper = Voice::pair().voice;
        for voice in [&mixed, &ordinary, &priority, &whisper] {
            voice.set_devices(false, true, false, false);
        }
        let dim = 0.125;
        {
            let mut playback = mixed.playback.lock().unwrap();
            playback.priority.remote.insert((ClientId(2), 2));
            playback.priority.gain = Some(dim);
        }
        let (ordinary_encoder, priority_encoder, whisper_encoder) =
            (encoder().unwrap(), encoder().unwrap(), encoder().unwrap());
        for id in 0..8 {
            let tone = |encoder: &Encoder, from: u16, hz: f32| {
                let samples: Vec<_> = (0..FRAME)
                    .map(|i| {
                        let t = (usize::from(id) * FRAME + i) as f32 / 48000.0;
                        (t * std::f32::consts::TAU * hz).sin() * 0.22
                    })
                    .collect();
                pcm_packet(encoder, id, from, &samples)
            };
            let normal = tone(&ordinary_encoder, 1, 440.0);
            let special = tone(&priority_encoder, 2, 660.0);
            let whispered = tone(&whisper_encoder, 3, 880.0);
            let normal_packet = InAudioBuf::try_new(Direction::S2C, whispered).unwrap();
            let whispered = OutAudio::new(&AudioData::S2CWhisper {
                id,
                from: 3,
                codec: CodecType::OpusVoice,
                data: normal_packet.data().data().data(),
            })
            .into_vec();
            deliver(&mixed, normal.clone(), 1);
            deliver(&mixed, special.clone(), 2);
            deliver(&mixed, whispered.clone(), 3);
            deliver(&ordinary, normal, 1);
            deliver(&priority, special, 2);
            deliver(&whisper, whispered, 3);
        }
        let mut compared = 0;
        for _ in 0..8 {
            let mixed = mixed.playback_frame();
            let ordinary = ordinary.playback_frame();
            let priority = priority.playback_frame();
            let whisper = whisper.playback_frame();
            if channel_rms(&priority, 0) <= SPEAKING_RMS_THRESHOLD {
                continue;
            }
            compared += 1;
            for (((actual, normal), priority), whisper) in
                mixed.iter().zip(ordinary).zip(priority).zip(whisper)
            {
                let expected = (normal * dim + priority + whisper).clamp(-1.0, 1.0);
                assert!((actual - expected).abs() < 0.00001);
            }
        }
        assert!(compared > 2);
    }

    #[test]
    fn two_speaker_mute_gain_clip_and_session_isolation() {
        let mut io = Voice::pair();
        let original = io.voice.clone();
        let current = Mutex::new(original.clone());
        let reference = Voice::pair().voice;
        for voice in [&original, &reference] {
            voice.set_devices(false, true, false, false);
        }
        original.set_speaker_mix(
            81,
            SpeakerMix {
                muted: true,
                ..Default::default()
            },
        );
        let a = encoder().unwrap();
        let b = encoder().unwrap();
        let mut audible = false;
        let mut clipped = false;
        for id in 0..120 {
            let second = tone_packet(&b, id, 9, 700.0);
            deliver(&reference, second.clone(), 82);
            deliver(&original, second, 82);
            deliver(&original, tone_packet(&a, id, 7, 440.0), 81);
            if id == 80 {
                original.set_speaker_mix(
                    82,
                    SpeakerMix {
                        gain: 2.0,
                        pan: -1.0,
                        muted: false,
                    },
                );
            }
            let mixed = original.playback_frame();
            let other = reference.playback_frame();
            if id < 80 {
                assert_eq!(mixed, other);
                audible |= other.iter().any(|x| x.abs() > 0.1);
            } else {
                for (actual, baseline) in mixed.chunks_exact(2).zip(other.chunks_exact(2)) {
                    assert_eq!(actual[0], (2.0 * baseline[0]).clamp(-1.0, 1.0));
                    assert_eq!(actual[1], 0.0);
                    clipped |= actual[0].abs() == 1.0;
                }
            }
        }
        assert!(audible && clipped);
        io = crate::replace_audio(&io, &current);
        io.voice.set_devices(false, true, false, false);
        original.set_devices(false, true, false, false);
        for id in 120..155 {
            deliver(&original, tone_packet(&a, id, 7, 440.0), 81);
            assert!(io.voice.playback_frame().iter().all(|x| *x == 0.0));
        }
        assert!(io.voice.speaker_mix(81) == SpeakerMix::default());
        let other_server = Voice::pair().voice;
        other_server.set_devices(false, true, false, false);
        let fresh_encoder = encoder().unwrap();
        let mut new_speaker_audible = false;
        for id in 0..40 {
            deliver(&original, tone_packet(&a, id + 155, 7, 440.0), 81);
            if id < 10 {
                assert!(other_server.playback_frame().iter().all(|x| *x == 0.0));
            } else {
                deliver(&other_server, tone_packet(&fresh_encoder, id, 7, 330.0), 81);
                new_speaker_audible |= other_server.playback_frame().iter().any(|x| x.abs() > 0.1);
            }
        }
        assert!(new_speaker_audible);
    }

    #[test]
    fn blocking_by_uid_discards_only_that_voice_and_keeps_speaker_mix() {
        let voice = Voice::pair().voice;
        voice.set_devices(false, true, false, false);
        let original_mix = SpeakerMix {
            gain: 0.5,
            pan: -1.0,
            muted: false,
        };
        voice.set_speaker_mix(81, original_mix);
        let blocked_uid = [1; 20];
        let other_uid = [2; 20];
        let deliver_uid = |packet: Vec<u8>, uid: &[u8]| {
            voice.receive(
                InAudioBuf::try_new(Direction::S2C, packet).unwrap(),
                81,
                Some(Uid::from_bytes(uid)),
            );
        };
        let a = encoder().unwrap();
        for id in 0..3 {
            deliver_uid(tone_packet(&a, id, 7, 440.0), &blocked_uid);
        }
        voice.set_blocked_speaker_uids(vec![STANDARD.encode(blocked_uid)]);
        assert!(voice.playback_frame().iter().all(|sample| *sample == 0.0));
        for id in 3..35 {
            deliver_uid(tone_packet(&a, id, 7, 440.0), &blocked_uid);
            assert!(voice.playback_frame().iter().all(|sample| *sample == 0.0));
        }
        assert!(!voice.member_is_speaking(7, 81));
        // The same transport/database IDs can be used by a different UID.
        let b = encoder().unwrap();
        let mut heard_other = false;
        for id in 0..40 {
            deliver_uid(tone_packet(&b, id, 7, 660.0), &other_uid);
            heard_other |= voice.playback_frame().iter().any(|x| x.abs() > 0.05);
        }
        assert!(heard_other);
        voice.set_blocked_speaker_uids(Vec::new());
        assert!(voice.speaker_mix(81) == original_mix);
        let mut heard_original = false;
        for id in 35..75 {
            deliver_uid(tone_packet(&a, id, 7, 440.0), &blocked_uid);
            let frame = voice.playback_frame();
            assert!(frame.iter().skip(1).step_by(2).all(|sample| *sample == 0.0));
            heard_original |= frame.iter().any(|x| x.abs() > 0.05);
        }
        assert!(heard_original);
    }

    #[test]
    fn resolving_a_blocked_speaker_discards_its_unidentified_buffer() {
        let voice = Voice::pair().voice;
        voice.set_devices(false, true, false, false);
        let blocked = [1; 20];
        voice.set_blocked_speaker_uids(vec![STANDARD.encode(blocked)]);
        let encoder = encoder().unwrap();
        for id in 0..8 {
            deliver(&voice, tone_packet(&encoder, id, 7, 440.0), 0);
        }
        assert!(voice
            .playback
            .lock()
            .unwrap()
            .streams
            .contains_key(&(ClientId(7), 0, false)));
        voice.receive(
            InAudioBuf::try_new(Direction::S2C, tone_packet(&encoder, 8, 7, 440.0)).unwrap(),
            81,
            Some(Uid::from_bytes(&blocked)),
        );
        for _ in 0..8 {
            assert!(voice.playback_frame().iter().all(|sample| *sample == 0.0));
        }
        assert!(!voice
            .playback
            .lock()
            .unwrap()
            .streams
            .contains_key(&(ClientId(7), 0, false)));
    }

    #[test]
    fn opus_voice_round_trip_and_output_mute() {
        let io = Voice::pair();
        let encoder = encoder().unwrap();
        io.voice.set_devices(true, true, false, false);
        let mut power = 0.0_f64;
        let mut crossings = 0;
        let mut previous = 0.0;
        for id in 0..80u16 {
            let samples: Vec<f32> = (0..FRAME)
                .map(|n| {
                    let t = (usize::from(id) * FRAME + n) as f32 / 48_000.0;
                    (t * std::f32::consts::TAU * 440.0).sin() * 0.2
                })
                .collect();
            let outgoing = encode(&encoder, &samples, CodecType::OpusVoice).unwrap();
            let outgoing = InAudioBuf::try_new(Direction::C2S, outgoing.into_vec()).unwrap();
            let forwarded = OutAudio::new(&AudioData::S2C {
                id,
                from: 7,
                codec: CodecType::OpusVoice,
                data: outgoing.data().data().data(),
            });
            io.voice.receive(
                InAudioBuf::try_new(Direction::S2C, forwarded.into_vec()).unwrap(),
                77,
                None,
            );
            let decoded = io.voice.playback_frame();
            if id >= 30 {
                for &sample in decoded.iter().step_by(2) {
                    if previous < 0.0 && sample >= 0.0 {
                        crossings += 1;
                    }
                    previous = sample;
                    power += f64::from(sample).powi(2);
                }
            }
        }
        // The final 50 frames represent one second of decoded audio.
        assert!((425..=455).contains(&crossings), "{crossings} Hz");
        assert!((power / 48000.0).sqrt() > 0.05);
        io.voice.set_devices(true, true, true, true);
        assert!(io.voice.playback_frame().iter().all(|s| *s == 0.0));
    }
}
