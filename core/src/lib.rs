mod app_metadata;
mod room_management;
mod room_subscriptions;
pub use room_subscriptions::SubscriptionFailure;
mod chat;
pub use room_management::{RoomCapacity, RoomChange, RoomLifetime, ManagedCodec};
mod files;
pub use files::{RoomFileJob, RoomFileResult, RemoteRoomFile};
mod identity;
pub use identity::{export_identity_backup, parse_identity_export, stored_identity_uid, ImportedIdentity};
mod group_management;
pub use group_management::{
    GroupPermission, GroupPermissionResponse, MemberModeration, PermissionDefinition, ServerBan, ServerBanResponse, ServerGroupMember,
    ServerPropertyPatch,
    ServerMemberPage, ServerMemberRecord,
};
mod member_quality;
mod permissions;
pub use permissions::{
    DirectPermissionTarget,
    EffectivePermission, GroupKind, ListedGroup, PermissionAssignment, PermissionOverview, PermissionOverviewResponse,
    PermissionSource,
};
mod receive_audio;
mod server_log;
mod sound_pack;
pub use sound_pack::{sound_pack_import, sound_pack_export};
mod offline_messages;
pub use offline_messages::{
    OfflineMessageAction, OfflineMessageBody, OfflineMessageHeader, OfflineMessageResponse,
};
pub use server_log::ServerLogResponse;
mod talk_power;
pub use talk_power::{TalkPowerChange, TalkPowerFailure};
mod voice;
pub use chat::{ChatLine, ChatScope, ClientPoke};
use futures::StreamExt;
use tsclientlib::Identity;

/// The returned private identity belongs only in the platform credential store.
#[uniffi::export]
pub fn generate_identity() -> String {
    let id = Identity::create();
    format!("{}V{}", id.counter(), id.key().to_ts())
}
use std::collections::HashSet;
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;
use tokio::sync::{mpsc, oneshot, watch};
use tsclientlib::prelude::*;
use tsclientlib::{Connection, DisconnectOptions, InMessage, StreamItem};
use tsproto_packets::packets::{AudioData, CodecType, Direction, Flags, OutCommand, PacketType};
pub use voice::{
    ConnectionQuality, SpeakerMix, SpeakerSpatialPosition, Voice, VoiceDiagnostics, WhisperTargets,
};

uniffi::setup_scaffolding!();

#[derive(Clone, uniffi::Record)]
pub struct RoomMember {
    pub client_id: u16,
    pub database_id: u64,
    pub name: String,
    pub is_self: bool,
    pub uid: Option<String>,
    pub avatar_revision: Option<String>,
    pub icon_id: u32,
    pub away_message: Option<String>,
    pub talk_power: i32,
    pub talk_power_granted: bool,
    pub talk_power_request: Option<String>,
    pub priority_speaker: bool,
    pub is_recording: bool,
    pub server_groups: Vec<ListedGroup>,
    pub room_group: Option<ListedGroup>,
    pub client_version: Option<String>,
    pub opents_version: Option<String>,
    pub client_platform: Option<String>,
    pub connected_seconds: Option<u64>,
    pub inherited_room_group_from: Option<u64>,
    pub microphone_enabled: bool,
    pub microphone_muted: bool,
    pub output_enabled: bool,
    pub output_muted: bool,
}

#[derive(Clone, uniffi::Record)]
pub struct Room {
    pub id: u64,
    pub parent: u64,
    pub predecessor: u64,
    pub name: String,
    pub icon_id: u32,
    pub codec: String,
    pub audio_supported: bool,
    pub kind: String,
    pub members: Vec<String>,
    pub member_details: Vec<RoomMember>,
    pub subscribed: bool,
    pub password_required: bool,
    pub topic: Option<String>,
    pub description: Option<String>,
    pub capacity: Option<RoomCapacity>,
    pub needed_talk_power: Option<i32>,
}

#[derive(Clone, Default, uniffi::Record)]
pub struct Snapshot {
    pub server: String,
    pub server_key: Option<String>,
    pub reconnecting: bool,
    pub audio_generation: u64,
    pub rooms: Vec<Room>,
    pub room_groups: Vec<ListedGroup>,
    pub current_room: Option<u64>,
    pub peer_ids: Vec<u16>,
    pub identity_uid: String,
    pub error: Option<String>,
}

/// Session-local cursor. Comparing and cloning under the same lock keeps a
/// publication racing a poll visible to that poll or to the next one.
#[derive(Clone, Default, uniffi::Record)]
pub struct SnapshotUpdate {
    pub revision: u64,
    pub snapshot: Snapshot,
    /// Reason for entering the current room (or leaving the server). Only
    /// consume when the room/connection changes, including a terminal error.
    pub self_movement: Option<String>,
}

fn self_movement(events: &[tsclientlib::events::Event], own: tsclientlib::ClientId) -> Option<&'static str> {
    use tsclientlib::events::{Event, PropertyId};
    use tsproto_types::Reason;
    events.iter().rev().find_map(|event| match event {
        Event::PropertyChanged { id: PropertyId::ClientChannel(id), extra, invoker, .. } if *id == own => {
            match extra.reason {
                Some(Reason::KickChannel) => Some("self.kicked"),
                Some(Reason::Moved) if !invoker.as_ref().is_some_and(|actor| actor.id == own) => Some("self.moved"),
                _ => None,
            }
        }
        Event::PropertyRemoved { id: PropertyId::Client(id), extra, .. }
            if *id == own && matches!(extra.reason, Some(Reason::KickServer | Reason::KickServerBan)) =>
        {
            Some("self.kicked")
        }
        _ => None,
    })
}

impl SnapshotUpdate {
    fn publish(&mut self, snapshot: Snapshot) {
        self.publish_with_movement(snapshot, None);
    }

    fn publish_with_movement(&mut self, snapshot: Snapshot, movement: Option<&str>) {
        // Preserve the cause across intervening updates, including the error
        // published immediately after a server kick, until another transition.
        if movement.is_some() || snapshot.reconnecting || snapshot.current_room != self.snapshot.current_room {
            self.self_movement = movement.map(str::to_owned);
        }
        self.snapshot = snapshot;
        self.revision = self.revision.wrapping_add(1);
    }

    fn remove_room_group(&mut self, id: u64) {
        let groups = &mut self.snapshot.room_groups;
        let count = groups.len();
        groups.retain(|entry| entry.id != id);
        if groups.len() != count {
            self.revision = self.revision.wrapping_add(1);
        }
    }

    fn changed_since(&self, after: Option<u64>) -> Option<Self> {
        (after != Some(self.revision)).then(|| self.clone())
    }
}

#[derive(uniffi::Enum)]
pub enum JoinFailure {
    PermissionDenied { permission: Option<u32> },
    ServerRejected { code: u32, reason: String },
    Other { message: String },
}

impl From<&str> for JoinFailure {
    fn from(message: &str) -> Self {
        Self::Other {
            message: message.into(),
        }
    }
}

struct JoinRequest {
    room: u64,
    password: String,
    reply: oneshot::Sender<Option<JoinFailure>>,
}

#[derive(Clone, Copy)]
struct MemberDetailsRequest {
    client_id: u16,
    database_id: u64,
    generation: u64,
}

impl MemberDetailsRequest {
    fn send(self, con: &mut Connection) {
        let Ok(book) = con.get_state() else { return };
        let Some(client) = book
            .clients
            .get(&tsclientlib::ClientId(self.client_id))
            .filter(|c| c.database_id.0 == self.database_id)
        else {
            return;
        };
        let variables = client.variables();
        let connection_info = client.connection_info();
        // The book records whichever details the server makes available.
        let _ = variables.send(con);
        let _ = connection_info.send(con);
    }
}

struct AwayRequest {
    reason: Option<String>,
    generation: u64,
    reply: oneshot::Sender<Option<String>>,
}

struct NicknameRequest {
    nickname: String,
    generation: u64,
    reply: oneshot::Sender<Option<String>>,
}

struct PendingNickname {
    handle: tsclientlib::MessageHandle,
    request: NicknameRequest,
    accepted: bool,
}

mod recovery;
pub use recovery::ReconnectStatus;

#[derive(uniffi::Object)]
pub struct Session {
    recovery: recovery::Recovery,
    state: Arc<Mutex<SnapshotUpdate>>,
    voice: Arc<Mutex<Arc<Voice>>>,
    inbox: Arc<Mutex<chat::Inbox>>,
    messages: mpsc::Sender<chat::SendRequest>,
    group_requests: mpsc::Sender<group_management::Request>,
    group_preflight: tokio::sync::Mutex<()>,
    group_power_hints: Arc<Mutex<group_management::GroupPowerHints>>,
    log_requests: mpsc::Sender<server_log::Request>,
    offline_message_requests: mpsc::Sender<offline_messages::Request>,
    member_details: watch::Sender<Option<MemberDetailsRequest>>,
    file_requests: mpsc::Sender<files::Request>,
    joins: mpsc::Sender<JoinRequest>,
    room_changes: mpsc::Sender<room_management::Request>,
    subscription_changes: mpsc::Sender<room_subscriptions::Request>,
    away_requests: mpsc::Sender<AwayRequest>,
    nickname_requests: mpsc::Sender<NicknameRequest>,
    talk_power_requests: mpsc::Sender<talk_power::Request>,
    stop: Mutex<Option<oneshot::Sender<()>>>,
    stopped: Arc<(Mutex<bool>, Condvar)>,
}

#[derive(Default, uniffi::Record)]
pub struct LoginOptions {
    pub server_password: String,
    pub default_room: String,
    pub room_password: String,
}

#[uniffi::export]
impl Session {
    #[uniffi::constructor]
    pub fn new(
        address: String,
        nickname: String,
        identity: String,
        app_version: Option<String>,
    ) -> Arc<Self> {
        Self::with_login_options(
            address,
            nickname,
            identity,
            app_version,
            LoginOptions::default(),
        )
    }

    #[uniffi::constructor]
    pub fn with_login_options(
        address: String,
        nickname: String,
        identity: String,
        app_version: Option<String>,
        login: LoginOptions,
    ) -> Arc<Self> {
        Self::with_blocked_senders(address, nickname, identity, app_version, login, Vec::new())
    }

    #[uniffi::constructor]
    pub fn with_blocked_senders(
        address: String,
        nickname: String,
        identity: String,
        app_version: Option<String>,
        login: LoginOptions,
        blocked_senders: Vec<String>,
    ) -> Arc<Self> {
        let state = Arc::new(Mutex::new(SnapshotUpdate::default()));
        let worker = state.clone();
        let io = Voice::pair();
        let voice = Arc::new(Mutex::new(io.voice.clone()));
        let current_voice = voice.clone();
        let mut inbox = chat::Inbox::default();
        inbox.set_blocked_senders(blocked_senders);
        let inbox = Arc::new(Mutex::new(inbox));
        let worker_inbox = inbox.clone();
        let (messages, chat_requests) = mpsc::channel(1);
        let (room_changes, changes) = mpsc::channel(1);
        let (subscription_changes, subscription_receiver) = mpsc::channel(1);
        let (away_requests, away_receiver) = mpsc::channel(1);
        let (nickname_requests, nickname_receiver) = mpsc::channel(1);
        let (talk_power_requests, talk_power_receiver) = mpsc::channel(1);
        let (group_requests, group_receiver) = mpsc::channel(1);
        let (log_requests, log_receiver) = mpsc::channel(1);
        let (offline_message_requests, offline_message_receiver) = mpsc::channel(1);
        let (member_details, member_details_rx) = watch::channel(None);
        let (file_requests, file_rx) = mpsc::channel(4);
        let (joins, requests) = mpsc::channel(1);
        let (stop, closed) = oneshot::channel();
        let (recovery, path) = recovery::Recovery::new();
        let worker_recovery = recovery.clone();
        let stopped = Arc::new((Mutex::new(false), Condvar::new()));
        let worker_stopped = stopped.clone();
        let group_power_hints = Arc::<Mutex<group_management::GroupPowerHints>>::default();
        let worker_group_power_hints = group_power_hints.clone();
        std::thread::spawn(move || {
            let result = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|e| e.to_string())
                .and_then(|rt| {
                    rt.block_on(run(
                        address,
                        nickname,
                        identity,
                        app_version,
                        login,
                        closed,
                        &worker_recovery,
                        path,
                        requests,
                        changes,
                        subscription_receiver,
                        away_receiver,
                        nickname_receiver,
                        talk_power_receiver,
                        chat_requests,
                        group_receiver,
                        log_receiver,
                        offline_message_receiver,
                        member_details_rx,
                        file_rx,
                        &worker_inbox,
                        &worker_group_power_hints,
                        io,
                        &current_voice,
                        &worker,
                    ))
                });
            worker_recovery.clear();
            if let Err(error) = result {
                worker.lock().unwrap().publish(Snapshot {
                    error: Some(error),
                    ..Default::default()
                });
            }
            let (finished, signal) = &*worker_stopped;
            *finished.lock().unwrap() = true;
            signal.notify_all();
        });
        Arc::new(Self {
            state,
            voice,
            inbox,
            messages,
            group_requests,
            group_preflight: tokio::sync::Mutex::new(()),
            group_power_hints,
            log_requests,
            offline_message_requests,
            member_details,
            file_requests,
            joins,
            room_changes,
            subscription_changes,
            away_requests,
            nickname_requests,
            talk_power_requests,
            recovery,
            stop: Mutex::new(Some(stop)),
            stopped,
        })
    }

    pub fn room_file_job(&self, room: u64, password: String) -> Arc<RoomFileJob> {
        let generation = self.state.lock().unwrap().snapshot.audio_generation;
        self.room_file_job_for_generation(room, password, generation)
    }

    pub fn room_file_job_for_generation(
        &self,
        room: u64,
        password: String,
        generation: u64,
    ) -> Arc<RoomFileJob> {
        files::job(room, password, generation, self.file_requests.clone())
    }

    pub fn audio(&self) -> Arc<Voice> {
        self.voice.lock().unwrap().clone()
    }

    pub fn set_blocked_senders(&self, uids: Vec<String>) {
        self.inbox.lock().unwrap().set_blocked_senders(uids);
    }

    pub fn snapshot(&self) -> Snapshot {
        self.state.lock().unwrap().snapshot.clone()
    }

    /// Pass None for the initial snapshot, then the last revision from this session.
    pub fn snapshot_if_changed(&self, after: Option<u64>) -> Option<SnapshotUpdate> {
        self.state.lock().unwrap().changed_since(after)
    }

    pub fn request_member_details(&self, client_id: u16, database_id: u64, generation: u64) {
        if client_id != 0 && database_id != 0 {
            // Keep the newest selection if several arrive before the worker can send.
            self.member_details.send_replace(Some(MemberDetailsRequest {
                client_id,
                database_id,
                generation,
            }));
        }
    }

    pub fn take_host_message(&self, generation: u64) -> Option<String> {
        self.inbox.lock().unwrap().take_host_message(generation)
    }

    pub fn take_chat(&self) -> Vec<ChatLine> {
        self.inbox.lock().unwrap().drain()
    }

    pub fn take_pokes(&self, generation: u64) -> Vec<ClientPoke> {
        self.inbox.lock().unwrap().drain_pokes(generation)
    }

    pub async fn send_chat(
        &self,
        scope: ChatScope,
        text: String,
        generation: u64,
    ) -> Option<String> {
        if text.trim().is_empty() {
            return Some("Enter a message.".into());
        }
        self.send_message(chat::SendTarget::Chat(scope), text, generation).await
    }

    pub async fn send_poke(
        &self,
        client_id: u16,
        uid: String,
        message: String,
        generation: u64,
    ) -> Option<String> {
        self.send_message(chat::SendTarget::Poke { client_id, uid }, message, generation).await
    }

    pub async fn change_room(&self, change: RoomChange, generation: u64) -> Option<String> {
        let (reply, result) = oneshot::channel();
        if self
            .room_changes
            .try_send(room_management::Request {
                change,
                generation,
                reply,
            })
            .is_err()
        {
            return Some("Unable to queue the room change.".into());
        }
        result
            .await
            .unwrap_or_else(|_| Some("Connection closed".into()))
    }

    pub async fn change_room_subscription(
        &self,
        room: u64,
        subtree: bool,
        subscribed: bool,
        generation: u64,
    ) -> Option<SubscriptionFailure> {
        let (reply, result) = oneshot::channel();
        let request = room_subscriptions::Request {
            room,
            subtree,
            subscribed,
            generation,
            reply,
        };
        match self.subscription_changes.try_send(request) {
            Ok(()) => result.await.unwrap_or(Some(SubscriptionFailure::Interrupted)),
            Err(mpsc::error::TrySendError::Full(_)) => Some(SubscriptionFailure::Busy),
            Err(mpsc::error::TrySendError::Closed(_)) => Some(SubscriptionFailure::Interrupted),
        }
    }

    /// Some(reason) sets Away, including an empty reason. None clears Away.
    pub async fn set_away(&self, reason: Option<String>, generation: u64) -> Option<String> {
        let (reply, result) = oneshot::channel();
        if self.away_requests.try_send(AwayRequest { reason, generation, reply }).is_err() {
            return Some("Unable to queue the away status change.".into());
        }
        result.await.unwrap_or_else(|_| Some("Connection closed".into()))
    }

    pub async fn set_automatic_away(&self, away: bool, generation: u64) -> Option<String> {
        self.set_away(away.then(String::new), generation).await
    }

    pub async fn change_nickname(&self, nickname: String, generation: u64) -> Option<String> {
        let nickname = nickname.trim();
        if nickname.is_empty() {
            return Some("Enter a nickname.".into());
        }
        let (reply, result) = oneshot::channel();
        let request = NicknameRequest { nickname: nickname.into(), generation, reply };
        if self.nickname_requests.try_send(request).is_err() {
            return Some("Unable to queue the nickname change.".into());
        }
        result.await.unwrap_or_else(|_| Some("Connection closed".into()))
    }

    pub async fn set_avatar_revision(&self, revision: String, generation: u64) -> Option<TalkPowerFailure> {
        self.change_talk_power(TalkPowerChange::Avatar { revision }, 0, generation).await
    }

    pub async fn change_talk_power(
        &self,
        change: TalkPowerChange,
        room: u64,
        generation: u64,
    ) -> Option<TalkPowerFailure> {
        let (reply, result) = oneshot::channel();
        let request = talk_power::Request { change, room, generation, reply };
        match self.talk_power_requests.try_send(request) {
            Ok(()) => result.await.unwrap_or(Some(TalkPowerFailure::Interrupted)),
            Err(mpsc::error::TrySendError::Full(_)) => Some(TalkPowerFailure::Busy),
            Err(mpsc::error::TrySendError::Closed(_)) => Some(TalkPowerFailure::Interrupted),
        }
    }

    pub async fn join_room(&self, room: u64, password: String) -> Option<JoinFailure> {
        let (reply, result) = oneshot::channel();
        if self
            .joins
            .send(JoinRequest {
                room,
                password,
                reply,
            })
            .await
            .is_err()
        {
            return Some("Connection closed".into());
        }
        result
            .await
            .unwrap_or_else(|_| Some("Connection closed".into()))
    }

    pub fn network_changed(&self, available: bool) {
        self.recovery.changed(available);
    }

    pub fn reconnect_status(&self) -> Option<ReconnectStatus> {
        self.recovery.status()
    }

    pub fn disconnect(&self) {
        if let Some(sender) = self.stop.lock().unwrap().take() {
            let _ = sender.send(());
        }
    }

    /// Wait for the worker to finish its existing disconnect path.
    pub fn wait_for_disconnect(&self, timeout_millis: u32) -> bool {
        let (finished, signal) = &*self.stopped;
        let (finished, _) = signal
            .wait_timeout_while(
                finished.lock().unwrap(),
                Duration::from_millis(u64::from(timeout_millis)),
                |finished| !*finished,
            )
            .unwrap();
        *finished
    }
}

impl Session {
    async fn send_message(
        &self,
        target: chat::SendTarget,
        text: String,
        generation: u64,
    ) -> Option<String> {
        let (reply, result) = oneshot::channel();
        if self
            .messages
            .try_send(chat::SendRequest {
                target,
                text,
                generation,
                reply,
            })
            .is_err()
        {
            return Some("Unable to queue the message.".into());
        }
        result
            .await
            .unwrap_or_else(|_| Some("Connection closed".into()))
    }
}

struct PendingJoin {
    password: String,
    handle: tsclientlib::MessageHandle,
    target: u64,
    accepted: bool,
    reply: oneshot::Sender<Option<JoinFailure>>,
}

impl PendingJoin {
    fn finish_with_error(pending: &mut Option<Self>, error: JoinFailure) {
        if let Some(join) = pending.take() {
            let _ = join.reply.send(Some(error));
        }
    }

    fn result(
        pending: &mut Option<Self>,
        handle: tsclientlib::MessageHandle,
        error: Option<JoinFailure>,
    ) {
        let Some(join) = pending.as_mut().filter(|join| join.handle == handle) else {
            return;
        };
        if let Some(error) = error {
            Self::finish_with_error(pending, error);
        } else {
            join.accepted = true;
        }
    }
}

fn supported_codec(codec: tsclientlib::Codec) -> Option<CodecType> {
    match codec {
        tsclientlib::Codec::OpusVoice => Some(CodecType::OpusVoice),
        tsclientlib::Codec::OpusMusic => Some(CodecType::OpusMusic),
        _ => None,
    }
}

// Command results and the own-client room update can arrive in either order.
fn capture_room(
    pending: &mut Option<PendingJoin>,
    current: Option<(u64, tsclientlib::Codec)>,
) -> Option<(u64, CodecType)> {
    if let Some(join) = pending {
        if !join.accepted || current.map(|c| c.0) != Some(join.target) {
            return None;
        }
        let _ = pending.take().unwrap().reply.send(None);
    }
    let (id, codec) = current?;
    Some((id, supported_codec(codec)?))
}

const CONNECTION_TIMEOUT: Duration = Duration::from_secs(35);

// A completed login owns its session until explicitly closed or refused by the server.
fn retryable(error: &tsclientlib::Error) -> bool {
    use tsclientlib::Error::*;
    match error {
        ConnectFailed { errors, .. } => errors.iter().all(retryable),
        Io(e) => e.kind() != std::io::ErrorKind::PermissionDenied,
        Connect(_) | ConnectionFailed(_) | ResolveAddress(_) | InitserverTimeout
        | InitserverWait(_) | SendClientinit(_) => true,
        _ => false,
    }
}

const HOST_MESSAGE_DISCONNECT: &str = "The server ended the connection with a host message.";

fn host_message_disconnect(message: &str) -> String {
    if message.trim().is_empty() {
        HOST_MESSAGE_DISCONNECT.into()
    } else {
        format!("{HOST_MESSAGE_DISCONNECT}\n{message}")
    }
}

fn connection_event_error(error: tsclientlib::Error) -> String {
    if matches!(error, tsclientlib::Error::ConnectTs(tsclientlib::TsError::ServerModalQuit)) {
        host_message_disconnect("")
    } else {
        error.to_string()
    }
}

async fn run(
    address: String,
    nickname: String,
    identity: String,
    app_version: Option<String>,
    login: LoginOptions,
    mut closed: oneshot::Receiver<()>,
    recovery: &recovery::Recovery,
    mut path: watch::Receiver<bool>,
    mut requests: mpsc::Receiver<JoinRequest>,
    mut changes: mpsc::Receiver<room_management::Request>,
    mut subscription_receiver: mpsc::Receiver<room_subscriptions::Request>,
    mut away_receiver: mpsc::Receiver<AwayRequest>,
    mut nickname_receiver: mpsc::Receiver<NicknameRequest>,
    mut talk_power_receiver: mpsc::Receiver<talk_power::Request>,
    mut chat_requests: mpsc::Receiver<chat::SendRequest>,
    mut group_receiver: mpsc::Receiver<group_management::Request>,
    mut log_receiver: mpsc::Receiver<server_log::Request>,
    mut offline_message_receiver: mpsc::Receiver<offline_messages::Request>,
    mut member_details_rx: watch::Receiver<Option<MemberDetailsRequest>>,
    mut file_rx: mpsc::Receiver<files::Request>,
    inbox: &Mutex<chat::Inbox>,
    group_power_hints: &Mutex<group_management::GroupPowerHints>,
    mut io: voice::AudioIo,
    current_voice: &Mutex<Arc<Voice>>,
    state: &Mutex<SnapshotUpdate>,
) -> Result<(), String> {
    let identity = identity::read_stored(&identity)
        .ok_or_else(|| "Saved OpenTS identity is invalid".to_string())?;
    let identity_uid = identity.key().to_pub().get_uid();
    let options = Connection::build(address)
        .identity(identity)
        .name(nickname)
        .input_hardware_enabled(false)
        .output_hardware_enabled(false);
    let options = if login.server_password.is_empty() {
        options
    } else {
        options.password(login.server_password)
    };
    let options = if login.default_room.is_empty() {
        options
    } else {
        let options = options.channel(login.default_room);
        if login.room_password.is_empty() {
            options
        } else {
            options.channel_password(login.room_password)
        }
    };
    // Keep the signed TS3 compatibility version and report the actual Apple platform.
    #[cfg(target_os = "macos")]
    let options = options.version(tsproto_types::versions::Version::OS_X_3_X_X);
    #[cfg(target_os = "ios")]
    let options = options.version(tsproto_types::versions::Version::iOS_3_X_X);
    let mut con = options.connect().map_err(|e| e.to_string())?;
    let deadline = tokio::time::sleep(CONNECTION_TIMEOUT);
    tokio::pin!(deadline);
    let mut files = files::Worker::default();
    let mut last_audio = None;
    let mut pending_capture: Option<voice::CapturedFrame> = None;
    let mut capture_clock = voice::CaptureClock::default();
    let send_capture = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(send_capture);
    let end_talk = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(end_talk);
    let mut ready = false;
    let mut server_key = None;
    let mut audio_generation = 0;
    let mut pending_group: Option<group_management::Pending> = None;
    let mut deleted_room_groups = HashSet::new();
    let group_deadline = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(group_deadline);
    let mut pending_log: Option<server_log::Pending> = None;
    let log_deadline = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(log_deadline);
    let mut pending_offline_messages: Option<offline_messages::Pending> = None;
    let offline_message_deadline = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(offline_message_deadline);
    let mut pending_chat: Option<(tsclientlib::MessageHandle, chat::SendRequest, String)> = None;
    let chat_deadline = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(chat_deadline);
    let mut editing: Option<(tsclientlib::MessageHandle, oneshot::Sender<Option<String>>)> = None;
    let edit_deadline = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(edit_deadline);
    let mut subscription_policy = room_subscriptions::Policy::default();
    let mut pending_subscription: Option<room_subscriptions::Pending> = None;
    let subscription_deadline = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(subscription_deadline);
    let mut pending_away: Option<(String, AwayRequest)> = None;
    let mut away_sequence = 0u64;
    let mut confirmed_away = None;
    let away_deadline = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(away_deadline);
    let mut pending_nickname: Option<PendingNickname> = None;
    let nickname_deadline = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(nickname_deadline);
    let mut pending_talk_power: Option<talk_power::Pending> = None;
    let talk_power_deadline = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(talk_power_deadline);
    let mut pending: Option<PendingJoin> = None;
    let mut resume_room = None;
    let mut resume_password = con.get_options().get_channel_password().unwrap_or_default().to_owned();
    let mut retry_delay = Duration::from_secs(2);
    let join_deadline = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(join_deadline);
    loop {
        // On server shutdown, tsclientlib can enqueue bookkeeping and audio changes before
        // DisconnectedTemporarily, after it has already cleared the connection state.
        if ready && con.get_state().is_ok() {
            files.resume(&mut con, audio_generation);
        }
        group_power_hints.lock().unwrap().set_scope(con.get_state().ok().and_then(|book| {
            book.clients.get(&book.own_client).map(|client| (audio_generation, client.channel.0))
        }));
        let book = con.get_state().ok().filter(|_| ready);
        let connected = book.is_some();
        let current = book.and_then(|book| {
            book.clients
                .get(&book.own_client)
                .and_then(|me| book.channels.get(&me.channel))
                .map(|room| (room.id.0, room.codec))
        });
        if io.set_room(capture_room(&mut pending, current))? {
            last_audio = None;
            pending_capture = None;
            capture_clock.reset();
        }
        let event = tokio::select! {
            _ = &mut closed => break,
            // Keep healthy connections intact. Only restart a stale recovery handshake.
            changed = path.changed() => {
                if changed.is_err() { break; }
                if ready || server_key.is_none() { continue; }
                retry_delay = Duration::ZERO;
                Some(Err(tsclientlib::Error::InitserverTimeout))
            },
            _ = deadline.as_mut(), if !ready => {
                if server_key.is_none() {
                    return Err("Server connection timed out".into());
                }
                Some(Err(tsclientlib::Error::InitserverTimeout))
            },
            frame = io.capture.recv(), if connected && pending_capture.is_none() => {
                let Some(frame) = frame else { break };
                if confirmed_away.is_some() || !con.can_send_audio() || !frame.is_current(&io.voice) {
                    continue;
                }
                pending_capture = Some(frame);
                send_capture.as_mut().reset(capture_clock.deadline(tokio::time::Instant::now()));
                continue;
            }
            _ = &mut send_capture, if connected && pending_capture.is_some() => {
                let frame = pending_capture.take().unwrap();
                if confirmed_away.is_some() || !con.can_send_audio() { continue; }
                if io.send_frame(frame, &mut con, &mut last_audio)? {
                    let now = tokio::time::Instant::now();
                    capture_clock.sent(send_capture.deadline(), now);
                    io.voice.audio_sent(last_audio.as_ref().is_some_and(voice::SentAudio::is_room));
                    end_talk.as_mut().reset(now + Duration::from_millis(65));
                }
                continue;
            }
            _ = &mut end_talk, if connected && last_audio.is_some() => {
                capture_clock.reset();
                if let Some(sent) = last_audio.take() {
                    sent.finish(&mut con)?;
                }
                continue;
            }
            Ok(()) = io.enabled.changed(), if connected => {
                let devices = *io.enabled.borrow_and_update();
                let cmd = con.get_state().map_err(|e| e.to_string())?.client_update()
                    .set_input_hardware_enabled(devices.microphone).set_output_hardware_enabled(devices.output)
                    .set_input_muted(devices.mic_muted).set_output_muted(devices.output_muted);
                cmd.send(&mut con).map_err(|e| e.to_string())?;
                continue;
            }
            _ = &mut join_deadline, if pending.is_some() => {
                PendingJoin::finish_with_error(&mut pending, "Room change timed out".into());
                continue;
            }
            _ = &mut chat_deadline, if pending_chat.is_some() => {
                if let Some((_, request, _)) = pending_chat.take() {
                    let _ = request.reply.send(Some("The server did not confirm delivery.".into()));
                }
                continue;
            }
            _ = &mut group_deadline, if pending_group.as_ref().is_some_and(|p| p.waiting()) => {
                if let Some(p) = &mut pending_group { p.expire(); }
                continue;
            }
            request = group_receiver.recv() => {
                let Some(request) = request else { break };
                let idle = pending_group.is_none();
                group_management::Pending::start(request, &mut con, connected, audio_generation, &mut pending_group);
                if idle {
                    group_deadline.as_mut().reset(tokio::time::Instant::now() + Duration::from_secs(10));
                }
                continue;
            }
            _ = &mut log_deadline, if pending_log.as_ref().is_some_and(|log| log.waiting()) => {
                if let Some(log) = &mut pending_log {
                    log.fail("Server log request timed out");
                }
                continue;
            }
            Some(request) = log_receiver.recv() => {
                let idle = pending_log.is_none();
                server_log::Pending::start(request, &mut con, connected, audio_generation, &mut pending_log);
                if idle && pending_log.is_some() {
                    log_deadline.as_mut().reset(tokio::time::Instant::now() + Duration::from_secs(10));
                }
                continue;
            }
            _ = &mut offline_message_deadline, if pending_offline_messages.as_ref().is_some_and(|request| request.waiting()) => {
                if let Some(request) = &mut pending_offline_messages {
                    request.fail("Offline message request timed out.");
                }
                continue;
            }
            Some(request) = offline_message_receiver.recv() => {
                let idle = pending_offline_messages.is_none();
                offline_messages::Pending::start(request, &mut con, connected, audio_generation, &mut pending_offline_messages);
                if idle && pending_offline_messages.is_some() {
                    offline_message_deadline.as_mut().reset(tokio::time::Instant::now() + Duration::from_secs(10));
                }
                continue;
            }
            Ok(()) = member_details_rx.changed() => {
                let request = *member_details_rx.borrow_and_update();
                if let Some(request) = request.filter(|r| connected && r.generation == audio_generation) {
                    request.send(&mut con);
                }
                continue;
            }
            request = chat_requests.recv(), if pending_chat.is_none() => {
                let Some(request) = request else { break };
                let sent = (|| {
                    if !connected || request.generation != audio_generation { return Err("Connection interrupted".into()); }
                    let book = con.get_state().map_err(|e| e.to_string())?;
                    let me = book.clients.get(&book.own_client).ok_or("Client is not ready")?;
                    let target = request.target.resolve(book.own_client, me.channel.0, |id| {
                        book.clients.get(&id).and_then(|client| client.uid.as_ref()).map(|uid| uid.to_string())
                    })?;
                    let sender = me.name.clone();
                    let handle = book.send_message(target, &request.text).send_with_result(&mut con).map_err(|e| e.to_string())?;
                    Ok((handle, sender))
                })();
                match sent {
                    Ok((handle,sender)) => {
                        pending_chat = Some((handle, request, sender));
                        chat_deadline.as_mut().reset(tokio::time::Instant::now() + Duration::from_secs(10));
                    }
                    Err(error) => { let _ = request.reply.send(Some(error)); }
                }
                continue;
            }
            _ = &mut edit_deadline, if editing.is_some() => {
                if let Some((_, reply)) = editing.take() {
                    let _ = reply.send(Some("No confirmation. Check the room list before retrying.".into()));
                }
                continue;
            }
            _ = &mut subscription_deadline, if pending_subscription.is_some() => {
                if let Some(pending) = pending_subscription.take() {
                    pending.finish(&con, &mut subscription_policy, Some(SubscriptionFailure::NotConfirmed));
                }
                continue;
            }
            Some(request) = subscription_receiver.recv() => {
                if !connected || request.generation != audio_generation {
                    let _ = request.reply.send(Some(SubscriptionFailure::Interrupted));
                } else if pending_subscription.is_some() {
                    let _ = request.reply.send(Some(SubscriptionFailure::Busy));
                } else {
                    pending_subscription = request.start(&mut con, &mut subscription_policy);
                    if pending_subscription.is_some() {
                        subscription_deadline.as_mut().reset(tokio::time::Instant::now() + Duration::from_secs(10));
                    }
                }
                continue;
            }
            _ = &mut away_deadline, if pending_away.is_some() => {
                if let Some((_, request)) = pending_away.take() {
                    let _ = request.reply.send(Some("The server did not confirm the away status change.".into()));
                }
                continue;
            }
            Some(request) = away_receiver.recv(), if pending_away.is_none() => {
                if !connected || request.generation != audio_generation {
                    let _ = request.reply.send(Some("Connection interrupted".into()));
                    continue;
                }
                away_sequence += 1;
                let code = format!("opents-away-{away_sequence}");
                // tsclientlib applies outgoing Away updates optimistically and replays them
                // on reconnect, even when rejected. Send this command without those side effects.
                let mut command = OutCommand::new(
                    Direction::C2S, Flags::empty(), PacketType::Command, "clientupdate",
                );
                command.write_arg("client_away", &u8::from(request.reason.is_some()));
                command.write_arg("client_away_message", &request.reason.as_deref().unwrap_or(""));
                command.write_arg("return_code", &code);
                let sent = con.get_tsproto_client_mut().map_err(|e| e.to_string()).and_then(|client|
                    client.send_packet(command.into_packet()).map_err(|e| e.to_string())
                );
                match sent {
                    Ok(_) => {
                        pending_away = Some((code, request));
                        away_deadline.as_mut().reset(tokio::time::Instant::now() + Duration::from_secs(10));
                    }
                    Err(error) => { let _ = request.reply.send(Some(error)); }
                }
                continue;
            }
            _ = &mut nickname_deadline, if pending_nickname.is_some() => {
                if let Some(change) = pending_nickname.take() {
                    let _ = change.request.reply.send(Some("The server did not confirm the nickname change.".into()));
                }
                continue;
            }
            Some(request) = nickname_receiver.recv(), if pending_nickname.is_none() => {
                if !connected || request.generation != audio_generation {
                    let _ = request.reply.send(Some("Connection interrupted".into()));
                    continue;
                }
                let book = con.get_state().map_err(|e| e.to_string())?;
                if book.clients.get(&book.own_client).is_some_and(|me| me.name == request.nickname) {
                    let _ = request.reply.send(None);
                    continue;
                }
                let command = book.client_update().set_name(request.nickname.as_str());
                match command.send_with_result(&mut con) {
                    Ok(handle) => {
                        pending_nickname = Some(PendingNickname { handle, request, accepted: false });
                        nickname_deadline.as_mut().reset(tokio::time::Instant::now() + Duration::from_secs(10));
                    }
                    Err(error) => { let _ = request.reply.send(Some(error.to_string())); }
                }
                continue;
            }
            _ = &mut talk_power_deadline, if pending_talk_power.is_some() => {
                if let Some(change) = pending_talk_power.take() {
                    change.finish(Some(TalkPowerFailure::NotConfirmed));
                }
                continue;
            }
            Some(request) = talk_power_receiver.recv() => {
                if !connected || request.generation != audio_generation {
                    let _ = request.reply.send(Some(TalkPowerFailure::Interrupted));
                } else if pending_talk_power.is_some() {
                    let _ = request.reply.send(Some(TalkPowerFailure::Busy));
                } else {
                    pending_talk_power = request.start(&mut con);
                    if pending_talk_power.is_some() {
                        talk_power_deadline.as_mut().reset(tokio::time::Instant::now() + Duration::from_secs(10));
                    }
                }
                continue;
            }
            request = changes.recv(), if editing.is_none() => {
                let Some(request) = request else { break };
                if !connected || request.generation != audio_generation {
                    let _ = request.reply.send(Some("Connection interrupted".into()));
                    continue;
                }
                match request.change.send(&mut con) {
                    Ok(handle) => {
                        editing = Some((handle, request.reply));
                        edit_deadline.as_mut().reset(tokio::time::Instant::now() + Duration::from_secs(10));
                    }
                    Err(error) => { let _ = request.reply.send(Some(error)); }
                }
                continue;
            }
            request = requests.recv(), if pending.is_none() => {
                let Some(request) = request else { break };
                let sent = con.get_state().map_err(|e| e.to_string()).and_then(|book| {
                    let me = book.clients.get(&book.own_client).ok_or("Client is not ready")?;
                    let cmd = me.client_move(tsclientlib::ChannelId(request.room));
                    Ok(if request.password.is_empty() { cmd } else { cmd.set_password(&request.password) })
                }).and_then(|cmd| cmd.send_with_result(&mut con).map_err(|e| e.to_string()));
                match sent {
                    Ok(handle) => {
                        pending = Some(PendingJoin { password: request.password, handle, target: request.room, accepted: false, reply: request.reply });
                        join_deadline.as_mut().reset(tokio::time::Instant::now() + Duration::from_secs(10));
                    }
                    Err(error) => { let _ = request.reply.send(Some(JoinFailure::Other { message: error })); }
                }
                continue;
            }
            Some(request) = file_rx.recv() => {
                files.start(request, &mut con, connected, audio_generation);
                continue;
            }
            _ = files.poll() => continue,
            event = async { con.events().next().await } => event,
        };
        let event = match event.ok_or("Connection closed")? {
            Ok(StreamItem::DisconnectedTemporarily(_)) if server_key.is_some() => None,
            Err(error) if server_key.is_some() && retryable(&error) => None,
            Err(error) => return Err(connection_event_error(error)),
            Ok(event) => Some(event),
        };
        let Some(event) = event else {
            // Repeated failures during the same outage must not reset audio or notify twice.
            if ready {
                files.disconnected();
                if let Some((_, reply)) = editing.take() {
                    let _ = reply.send(Some("Connection interrupted".into()));
                }
                if let Some(pending) = pending_subscription.take() {
                    pending.finish(&con, &mut subscription_policy, Some(SubscriptionFailure::Interrupted));
                }
                if let Some((_, request)) = pending_away.take() {
                    let _ = request.reply.send(Some("Connection interrupted".into()));
                }
                if let Some(change) = pending_nickname.take() {
                    let _ = change.request.reply.send(Some("Connection interrupted".into()));
                }
                if let Some(change) = pending_talk_power.take() {
                    change.finish(Some(TalkPowerFailure::Interrupted));
                }
                if let Some(mut p) = pending_group.take() {
                    p.fail("Connection interrupted");
                }
                if let Some(mut log) = pending_log.take() {
                    log.fail("Connection interrupted");
                }
                if let Some(mut request) = pending_offline_messages.take() {
                    request.fail("Connection interrupted");
                }
                confirmed_away = None;
                deleted_room_groups.clear();
                ready = false;
                last_audio = None;
                PendingJoin::finish_with_error(&mut pending, "Connection interrupted".into());
                if let Some((_, request, _)) = pending_chat.take() {
                    let _ = request.reply.send(Some("Connection interrupted".into()));
                }
                pending_capture = None;
                capture_clock.reset();
                io = replace_audio(&io, current_voice);
                audio_generation += 1;
                {
                    let mut inbox = inbox.lock().unwrap();
                    inbox.reset_pokes(audio_generation);
                    inbox.host_message(audio_generation, None);
                }
                state.lock().unwrap().publish(Snapshot {
                    server_key: server_key.clone(),
                    reconnecting: true,
                    audio_generation,
                    ..Default::default()
                });
            }
            let mut next = con.get_options().clone();
            if let Some(room) = resume_room {
                next = next.channel_id(room).channel_password(resume_password.clone());
            }
            drop(con);
            if !recovery.wait(&mut closed, &mut path, retry_delay).await {
                return Ok(());
            }
            retry_delay = (retry_delay * 2).clamp(Duration::from_secs(2), Duration::from_secs(15));
            con = next.connect().map_err(connection_event_error)?;
            deadline.as_mut().reset(tokio::time::Instant::now() + CONNECTION_TIMEOUT);
            continue;
        };
        if !ready {
            let mut host_quit = None;
            if let Ok(book) = con.get_state() {
                if book.server.hostmessage_mode == ts_bookkeeping::HostMessageMode::Modalquit {
                    host_quit = Some(host_message_disconnect(&book.server.hostmessage));
                }
            }
            if let Some(reason) = host_quit {
                if con.disconnect(DisconnectOptions::new()).is_ok() {
                    let _ = tokio::time::timeout(Duration::from_secs(2), async {
                        while con.events().next().await.is_some() {}
                    }).await;
                }
                return Err(reason);
            }
        }
        if ready
            && !matches!(event, StreamItem::DisconnectedTemporarily(_))
            && con.get_state().is_err()
        {
            continue;
        }
        let mut movement = None;
        let Some(event) = files.observe(event) else {
            continue;
        };
        match event {
            StreamItem::MessageEvent(InMessage::ClientNeededPermissions(list)) => {
                let scope = con.get_state().ok().and_then(|book| {
                    book.clients.get(&book.own_client).map(|client| (audio_generation, client.channel.0))
                });
                let mut hints = group_power_hints.lock().unwrap();
                hints.set_scope(scope);
                for power in list.iter() {
                    hints.observe(power.permission_id.0, power.permission_value);
                }
                continue;
            }
            StreamItem::MessageEvent(InMessage::ChannelListFinished(_)) => {
                let first = !ready;
                if first {
                    if let Some(command) =
                        app_version.as_deref().and_then(app_metadata::announcement)
                    {
                        let _ = command.send(&mut con);
                    }
                }
                ready = true;
                recovery.clear();
                retry_delay = Duration::from_secs(2);
                let server = &con.get_state().map_err(|e| e.to_string())?.server;
                // The handshake key and virtual server ID are independent of its address and name.
                let key = format!("ts3:{}:{}", server.public_key.get_uid(), server.id);
                if server_key.as_deref().is_some_and(|previous| previous != key.as_str()) {
                    io.voice.clear_spatial_positions();
                }
                files.set_server_key(&key);
                {
                    let mut inbox = inbox.lock().unwrap();
                    inbox.set_server(key.clone());
                    if first && !server.hostmessage.trim().is_empty() {
                        match server.hostmessage_mode {
                            ts_bookkeeping::HostMessageMode::Log =>
                                inbox.log_host_message(server.name.clone(), server.hostmessage.clone()),
                            ts_bookkeeping::HostMessageMode::Modal =>
                                inbox.host_message(audio_generation, Some(server.hostmessage.clone())),
                            ts_bookkeeping::HostMessageMode::None | ts_bookkeeping::HostMessageMode::Modalquit => {}
                        }
                    }
                }
                subscription_policy.connect(&mut con, &key).map_err(|e| e.to_string())?;
                server_key = Some(key);
            }
            StreamItem::MessageEvent(
                message @ (InMessage::ServerGroupPermList(_)
                | InMessage::ChannelGroupPermList(_)
                | InMessage::ClientPermList(_)
                | InMessage::ChannelPermList(_)
                | InMessage::ChannelClientPermList(_)
                | InMessage::ClientDbList(_)
                | InMessage::ServerGroupClientList(_)
                | InMessage::PermList(_)
                | InMessage::PermOverview(_)
                | InMessage::BanList(_)
                | InMessage::ComplainList(_)
                | InMessage::TokenList(_)
                | InMessage::TokenAdd(_)
                | InMessage::ServerTempPasswordList(_)),
            ) => {
                if let Some(p) = &mut pending_group {
                    p.observe(&message);
                }
                continue;
            }
            StreamItem::MessageResult(handle, result)
                if pending_group.as_ref().is_some_and(|p| p.handle == handle) =>
            {
                if let Some(p) = pending_group.take() {
                    if let Some(group) = p.confirmed_room_deletion(&result) {
                        deleted_room_groups.insert(group);
                        state.lock().unwrap().remove_room_group(group);
                    }
                    p.finish(&con, result);
                }
                continue;
            }
            StreamItem::MessageEvent(InMessage::ServerLog(page)) => {
                if let Some(log) = &mut pending_log {
                    log.observe(&page);
                }
                continue;
            }
            StreamItem::MessageResult(handle, result)
                if pending_log.as_ref().is_some_and(|log| log.handle == handle) =>
            {
                if let Some(log) = pending_log.take() {
                    log.finish(result);
                }
                continue;
            }
            StreamItem::MessageEvent(InMessage::OfflineMessageList(list)) => {
                if let Some(request) = &mut pending_offline_messages { request.observe_inbox(&list); }
                continue;
            }
            StreamItem::MessageEvent(InMessage::OfflineMessage(message)) => {
                if let Some(request) = &mut pending_offline_messages { request.observe_body(&message); }
                continue;
            }
            StreamItem::MessageResult(handle, result)
                if pending_offline_messages.as_ref().is_some_and(|request| request.handle == handle) =>
            {
                if let Some(request) = pending_offline_messages.take() { request.finish(result); }
                continue;
            }
            StreamItem::NetworkStatsUpdated => {
                if let Ok(stats) = con.get_network_stats() {
                    io.voice.update_quality(stats);
                    io.voice
                        .member_quality
                        .lock()
                        .unwrap()
                        .poll(&mut con, std::time::Instant::now());
                }
                continue;
            }
            StreamItem::Audio(packet) => {
                let from = match packet.data().data() {
                    AudioData::S2C { from, .. } | AudioData::S2CWhisper { from, .. } => *from,
                    _ => continue,
                };
                let client = con
                    .get_state()
                    .ok()
                    .and_then(|book| book.clients.get(&tsclientlib::ClientId(from)));
                let db_id = client.map_or(0, |client| client.database_id.0);
                let uid = client.and_then(|client| client.uid.as_deref());
                let sender = client.filter(|client| client.client_type == tsclientlib::ClientType::Normal)
                    .map(|client| client.name.as_str());
                io.voice.receive_named(packet, db_id, uid, sender);
                continue;
            }
            StreamItem::MessageResult(handle, result)
                if pending.as_ref().is_some_and(|join| join.handle == handle) =>
            {
                let error = result.err().map(|e| match e.error {
                    tsclientlib::TsError::PermissionsClientInsufficient => {
                        JoinFailure::PermissionDenied {
                            permission: e.missing_permission.map(|p| p.0),
                        }
                    }
                    other => JoinFailure::ServerRejected {
                        code: other as u32,
                        reason: other.to_string(),
                    },
                });
                PendingJoin::result(&mut pending, handle, error);
            }
            StreamItem::MessageResult(handle, result)
                if pending_chat.as_ref().is_some_and(|p| p.0 == handle) =>
            {
                if let Some((_, request, sender)) = pending_chat.take() {
                    let failure = result.err().map(|error| request.target.command_error(error));
                    inbox.lock().unwrap().finish(request, sender, failure);
                }
                continue;
            }
            StreamItem::MessageResult(handle, result)
                if editing.as_ref().is_some_and(|e| e.0 == handle) =>
            {
                if let Some((_, reply)) = editing.take() {
                    let failure = result.err().map(|error| match error.missing_permission {
                        Some(permission) => {
                            format!("{} (permission {})", error.error, permission.0)
                        }
                        None => error.to_string(),
                    });
                    let _ = reply.send(failure);
                }
                continue;
            }
            StreamItem::MessageResult(handle, result)
                if pending_nickname.as_ref().is_some_and(|change| change.handle == handle) =>
            {
                match result {
                    Ok(()) => pending_nickname.as_mut().unwrap().accepted = true,
                    Err(error) => {
                        let change = pending_nickname.take().unwrap();
                        let failure = match error.error {
                            tsclientlib::TsError::ParameterInvalidSize => "The server rejected the nickname length.".into(),
                            tsclientlib::TsError::ClientNicknameInuse => "This nickname is already in use.".into(),
                            tsclientlib::TsError::PermissionsClientInsufficient => "The server did not allow this nickname change.".into(),
                            other => other.to_string(),
                        };
                        let _ = change.request.reply.send(Some(failure));
                        continue;
                    }
                }
            }
            StreamItem::MessageResult(handle, result)
                if pending_subscription.as_ref().is_some_and(|p| p.handle == handle) =>
            {
                if let Some(mut pending) = pending_subscription.take() {
                    match result {
                        Ok(_) => {
                            pending.accepted = true;
                            pending_subscription = Some(pending);
                            // The server can acknowledge a batch while leaving some
                            // rooms unchanged, without supplying per-room errors.
                            subscription_deadline.as_mut().reset(tokio::time::Instant::now() + Duration::from_secs(2));
                        }
                        Err(error) => {
                            let failure = if error.error == tsclientlib::TsError::PermissionsClientInsufficient {
                                SubscriptionFailure::PermissionDenied {
                                    permission: error.missing_permission.map(|permission| permission.0),
                                }
                            } else {
                                SubscriptionFailure::ServerRejected {
                                    code: error.error as u32,
                                    reason: error.error.to_string(),
                                }
                            };
                            pending.finish(&con, &mut subscription_policy, Some(failure));
                        }
                    }
                }
            }
            StreamItem::MessageResult(handle, result)
                if pending_talk_power.as_ref().is_some_and(|change| change.handle == handle) =>
            {
                match result {
                    Ok(()) => pending_talk_power.as_mut().unwrap().accepted = true,
                    Err(error) => pending_talk_power.take().unwrap().finish(Some(talk_power::server_failure(error))),
                }
            }
            StreamItem::MessageEvent(InMessage::CommandError(errors)) => {
                let Some((code, _)) = &pending_away else { continue };
                // Non-numeric return codes are delivered as CommandError messages by tsclientlib.
                let Some(result) = errors.iter().find(|part| part.return_code.as_deref() == Some(code.as_str()))
                    else { continue };
                let (_, request) = pending_away.take().unwrap();
                let failure = if result.id == tsclientlib::TsError::Ok {
                    confirmed_away = request.reason;
                    None
                } else {
                    Some(result.id.to_string())
                };
                let _ = request.reply.send(failure);
            }
            StreamItem::MessageResult(handle, result) => {
                io.voice.member_quality.lock().unwrap().reply(
                    handle,
                    result.is_err(),
                    std::time::Instant::now(),
                );
                continue;
            }
            StreamItem::BookEvents(events) if ready => {
                subscription_policy.observe(&mut con, &events);
                if let Some(p) = &mut pending_group {
                    p.observe_book_events(&events);
                }
                io.voice.member_quality.lock().unwrap().observe(
                    &con,
                    &events,
                    std::time::Instant::now(),
                );
                let book = con.get_state().map_err(|e| e.to_string())?;
                let current = book.clients.get(&book.own_client).map(|me| me.channel.0);
                movement = self_movement(&events, book.own_client);
                inbox.lock().unwrap().receive(events, book.own_client, current, |id| {
                    book.clients.get(&id)
                        .and_then(|client| client.uid.as_ref())
                        .map(|uid| uid.to_string())
                });
            }
            _ => continue,
        }
        if pending_subscription.as_ref().is_some_and(|pending| pending.confirmed(&con)) {
            if let Some(pending) = pending_subscription.take() {
                pending.finish(&con, &mut subscription_policy, None);
            }
        }
        let book = con.get_state().map_err(|e| e.to_string())?;
        let current_room = room_subscriptions::current_room(book);
        // Only follow authoritative membership, never a pending or rejected move.
        if let Some(room) = current_room.filter(|id| id.0 != 0) {
            if resume_room != Some(room) {
                if let Some(join) = pending.as_ref().filter(|j| j.target == room.0) {
                    resume_password.clone_from(&join.password);
                } else if resume_room.is_some() || !book.channels.get(&room).is_some_and(|c| c.has_password == Some(true)) {
                    resume_password.clear();
                }
                resume_room = Some(room);
            }
        }
        io.voice.sync_priority_speakers(book, current_room);
        let mut members = std::collections::HashMap::<_, Vec<RoomMember>>::new();
        let mut peer_ids = Vec::new();
        for client in book.clients.values() {
            if Some(client.channel) == current_room {
                if client.id != book.own_client {
                    peer_ids.push(client.id.0);
                }
            } else if !book.channels.get(&client.channel).is_some_and(|room| room.subscribed) {
                // The room snapshot omits these details. Avoid copying names, groups and icons.
                continue;
            }
            let mut server_groups: Vec<_> = client
                .server_groups
                .iter()
                .map(|id| {
                    let group = book.server_groups.get(id);
                    ListedGroup {
                        kind: GroupKind::Server,
                        id: id.0,
                        icon_id: group.map_or(0, |group| group.icon.0),
                        name: group.map_or_else(|| format!("#{}", id.0), |group| group.name.clone()),
                    }
                })
                .collect();
            server_groups.sort_unstable_by_key(|group| group.id);
            let room_group = client.channel_group;
            let inherited_from = client.inherited_channel_group_from_channel.0;
            members.entry(client.channel).or_default().push(RoomMember {
                client_id: client.id.0,
                database_id: client.database_id.0,
                name: client.name.clone(),
                is_self: client.id == book.own_client,
                uid: client.uid.as_ref().map(|uid| uid.to_string()),
                avatar_revision: (!client.avatar_hash.is_empty()).then(|| client.avatar_hash.clone()),
                icon_id: client.icon.0,
                away_message: if client.id == book.own_client {
                    confirmed_away.clone()
                } else {
                    client.away_message.clone()
                },
                talk_power: client.talk_power,
                talk_power_granted: client.talk_power_granted,
                talk_power_request: client.talk_power_request.as_ref().map(|request| request.message.clone()),
                priority_speaker: client.is_priority_speaker,
                is_recording: client.is_recording,
                server_groups,
                room_group: (room_group.0 != 0).then(|| ListedGroup {
                    kind: GroupKind::Room,
                    id: room_group.0,
                    icon_id: book.channel_groups.get(&room_group).map_or(0, |group| group.icon.0),
                    name: book.channel_groups.get(&room_group).map_or_else(
                        || format!("#{}", room_group.0),
                        |group| group.name.clone(),
                    ),
                }),
                client_version: client
                    .optional_data
                    .as_ref()
                    .map(|data| &data.version)
                    .filter(|value| !value.trim().is_empty())
                    .cloned(),
                opents_version: app_metadata::version(&client.metadata),
                client_platform: client
                    .optional_data
                    .as_ref()
                    .map(|data| &data.platform)
                    .filter(|value| !value.trim().is_empty())
                    .cloned(),
                connected_seconds: client
                    .connection_data
                    .as_ref()
                    .and_then(|data| data.connected_time)
                    .filter(|duration| !duration.is_negative())
                    .map(|duration| duration.whole_seconds() as u64),
                inherited_room_group_from: (inherited_from != 0
                    && inherited_from != client.channel.0)
                    .then_some(inherited_from),
                microphone_enabled: client.input_hardware_enabled,
                microphone_muted: client.input_muted,
                output_enabled: client.output_hardware_enabled,
                output_muted: client.output_muted || client.output_only_muted,
            });
        }
        for names in members.values_mut() {
            names.sort_by(|a, b| a.name.cmp(&b.name).then(a.client_id.cmp(&b.client_id)));
        }
        let rooms = book
            .channels
            .values()
            .map(|room| {
                let member_details = if room.subscribed || Some(room.id) == current_room {
                    members.remove(&room.id).unwrap_or_default()
                } else {
                    Vec::new()
                };
                Room {
                    icon_id: room.icon.map_or(0, |icon| icon.0),
                    id: room.id.0,
                    parent: room.parent.0,
                    predecessor: room.order.0,
                    name: room.name.clone(),
                    codec: format!("{:?}", room.codec),
                    audio_supported: supported_codec(room.codec).is_some(),
                    kind: format!("{:?}", room.channel_type),
                    members: member_details
                        .iter()
                        .map(|member| member.name.clone())
                        .collect(),
                    member_details,
                    subscribed: room.subscribed,
                    password_required: room.has_password.unwrap_or(false),
                    topic: room.topic.clone(),
                    description: room.optional_data.as_ref().map(|data| data.description.clone()),
                    capacity: room.client_limit().map(RoomCapacity::from_book),
                    needed_talk_power: room.needed_talk_power,
                }
            })
            .collect();
        let self_client = book.clients.get(&book.own_client);
        peer_ids.sort_unstable();
        let mut room_groups = group_management::listed_groups(book, GroupKind::Room, true);
        // The pinned bookkeeping library keeps old list entries until reconnect.
        room_groups.retain(|group| !deleted_room_groups.contains(&group.id));
        state.lock().unwrap().publish_with_movement(Snapshot {
            server: book.server.name.clone(),
            server_key: server_key.clone(),
            identity_uid: identity_uid.clone(),
            reconnecting: false,
            audio_generation,
            rooms,
            room_groups,
            current_room: current_room.map(|room| room.0),
            peer_ids,
            error: None,
        }, movement);
        // ClientUpdated supplies the confirmed name and also updates tsclientlib's reconnect options.
        if pending_nickname.as_ref().is_some_and(|change| {
            change.accepted && self_client.is_some_and(|me| me.name == change.request.nickname)
        }) {
            let change = pending_nickname.take().unwrap();
            let _ = change.request.reply.send(None);
        }
        if let Some(result) = pending_talk_power.as_ref().and_then(|change| change.observed(book)) {
            pending_talk_power.take().unwrap().finish(result);
        }
    }
    if con.get_state().is_ok() {
        con.disconnect(DisconnectOptions::new())
            .map_err(|e| e.to_string())?;
        let _ = tokio::time::timeout(Duration::from_secs(2), async {
            while con.events().next().await.is_some() {}
        })
        .await;
    }
    Ok(())
}

fn replace_audio(previous: &voice::AudioIo, current: &Mutex<Arc<Voice>>) -> voice::AudioIo {
    previous.voice.set_devices(false, false, false, false);
    let next = Voice::pair();
    let mut current = current.lock().unwrap();
    next.voice.copy_spatial_positions_from(&current);
    next.voice.inherit_talk_filter(&current);
    *current = next.voice.clone();
    next
}

#[cfg(test)]
mod snapshot_tests {
    use super::*;

    #[test]
    fn movement_is_scoped_to_the_affected_room_or_disconnect() {
        use tsclientlib::events::{Event, ExtraInfo, PropertyId, PropertyValue};
        use tsclientlib::{ChannelId, ClientId};
        use tsproto_types::Reason;
        let own = ClientId(1);
        let event = |id, reason| Event::PropertyChanged {
            id: PropertyId::ClientChannel(id),
            old: PropertyValue::ChannelId(ChannelId(2)),
            extra: ExtraInfo { reason: Some(reason) },
            invoker: None,
        };
        assert_eq!(self_movement(&[event(ClientId(2), Reason::Moved)], own), None);
        assert_eq!(self_movement(&[event(own, Reason::None)], own), None);
        assert_eq!(self_movement(&[event(own, Reason::Moved)], own), Some("self.moved"));
        assert_eq!(self_movement(&[event(own, Reason::KickChannel)], own), Some("self.kicked"));

        let mut state = SnapshotUpdate::default();
        let room = |id| Snapshot { current_room: Some(id), ..Default::default() };
        state.publish_with_movement(room(2), Some("self.moved"));
        state.publish(room(2));
        assert_eq!(state.self_movement.as_deref(), Some("self.moved"));
        state.publish(room(3));
        assert!(state.self_movement.is_none());
        state.publish_with_movement(Snapshot::default(), Some("self.kicked"));
        state.publish(Snapshot { error: Some("closed".into()), ..Default::default() });
        assert_eq!(state.self_movement.as_deref(), Some("self.kicked"));
        state.publish(Snapshot { reconnecting: true, ..Default::default() });
        assert!(state.self_movement.is_none());
    }

    #[test]
    fn cursors_are_independent_and_include_in_place_changes() {
        let mut state = SnapshotUpdate::default();
        let first = state.changed_since(None).unwrap();
        assert!(state.changed_since(Some(first.revision)).is_none());
        state.publish(Snapshot {
            room_groups: vec![ListedGroup {
                kind: GroupKind::Room,
                id: 7,
                name: "guest".into(),
                icon_id: 0,
            }],
            ..Default::default()
        });
        let ready = state.changed_since(Some(first.revision)).unwrap();
        assert_eq!(ready.snapshot.room_groups.len(), 1);
        state.remove_room_group(8);
        assert!(state.changed_since(Some(ready.revision)).is_none());
        state.remove_room_group(7);
        let next = state.changed_since(Some(ready.revision)).unwrap();
        assert!(next.snapshot.room_groups.is_empty());
        assert_eq!(state.changed_since(Some(first.revision)).unwrap().revision, next.revision);
        state.publish(Snapshot {
            reconnecting: true,
            audio_generation: 2,
            ..Default::default()
        });
        let reconnect = state.changed_since(Some(next.revision)).unwrap();
        assert!(reconnect.snapshot.reconnecting);
        state.publish(Snapshot {
            error: Some("closed".into()),
            ..Default::default()
        });
        let failed = state.changed_since(Some(reconnect.revision)).unwrap();
        assert_eq!(failed.snapshot.error.as_deref(), Some("closed"));
    }
}

#[cfg(test)]
mod reconnect_tests {
    use super::*;

    #[tokio::test(start_paused = true)]
    async fn recovery_outlives_initial_timeout_and_can_be_cancelled() {
        let (recovery, mut path) = recovery::Recovery::new();
        let (cancel, mut closed) = oneshot::channel();
        let start = tokio::time::Instant::now();
        for _ in 0..4 {
            assert!(recovery.wait(&mut closed, &mut path, Duration::from_secs(15)).await);
        }
        assert!(start.elapsed() > CONNECTION_TIMEOUT);
        cancel.send(()).unwrap();
        assert!(!recovery.wait(&mut closed, &mut path, Duration::from_secs(15)).await);
        assert_eq!(start.elapsed(), Duration::from_secs(60));
    }

    #[test]
    fn retry_transport_errors_but_never_server_refusal() {
        use tsclientlib::Error::*;
        let failed = |e| ConnectFailed { address: "localhost".into(), errors: vec![e] };
        assert!(retryable(&failed(InitserverTimeout)));
        assert!(!retryable(&failed(ConnectTs(tsclientlib::TsError::ServerModalQuit))));
        assert!(!retryable(&Io(std::io::ErrorKind::PermissionDenied.into())));
    }

    #[test]
    fn old_microphone_cannot_send_on_reconnected_session() {
        let mut io = Voice::pair();
        let old = io.voice.clone();
        let current = Mutex::new(old.clone());
        io.set_room(Some((1, CodecType::OpusVoice))).unwrap();
        old.set_devices(true, true, false, false);
        old.submit_capture(vec![0.25; voice::FRAME]);
        io = replace_audio(&io, &current);
        old.set_devices(true, true, false, false);
        old.submit_capture(vec![0.5; voice::FRAME]);
        io.set_room(Some((1, CodecType::OpusVoice))).unwrap();
        let new = current.lock().unwrap().clone();
        new.submit_capture(vec![0.75; voice::FRAME]);
        assert!(io.capture.try_recv().is_err());
        new.set_devices(true, true, false, false);
        new.submit_capture(vec![1.0; voice::FRAME]);
        let frame = io.capture.try_recv().unwrap();
        assert!(io.packet(frame).unwrap().is_some());
    }
}

#[cfg(test)]
mod room_audio_tests;
