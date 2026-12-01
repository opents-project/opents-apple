use tokio::sync::oneshot;
use tsclientlib::data;
use tsclientlib::messages::c2s::{OutChannelClientAddPermPart, OutClientEditPart};
use tsclientlib::prelude::*;
use tsclientlib::{ClientId, ClientType, Connection, MessageHandle, TsError};
use tsproto_packets::packets::OutCommand;

#[derive(uniffi::Enum)]
pub enum TalkPowerChange {
    Request {
        reason: Option<String>,
    },
    Member {
        client_id: u16,
        database_id: u64,
        uid: String,
        granted: bool,
    },
    PrioritySpeaker {
        client_id: u16,
        database_id: u64,
        uid: String,
        enabled: bool,
    },
    Recording {
        enabled: bool,
    },
    Avatar {
        revision: String,
    },
}

#[derive(Debug, PartialEq, Eq, uniffi::Enum)]
pub enum TalkPowerFailure {
    PermissionDenied { permission: Option<u32> },
    ServerRejected { code: u32, reason: String },
    NotConfirmed,
    Interrupted,
    Busy,
    ChannelChanged,
    MemberUnavailable,
    Other { message: String },
}

pub(crate) struct Request {
    pub(crate) change: TalkPowerChange,
    pub(crate) channel: u64,
    pub(crate) generation: u64,
    pub(crate) reply: oneshot::Sender<Option<TalkPowerFailure>>,
}

impl Request {
    fn target<'a>(&self, book: &'a data::Connection) -> Result<&'a data::Client, TalkPowerFailure> {
        let me = book
            .clients
            .get(&book.own_client)
            .ok_or(TalkPowerFailure::Interrupted)?;
        if me.channel.0 != self.channel && !matches!(&self.change, TalkPowerChange::Avatar { .. }) {
            return Err(TalkPowerFailure::ChannelChanged);
        }
        match &self.change {
            TalkPowerChange::Request { .. } | TalkPowerChange::Recording { .. } | TalkPowerChange::Avatar { .. } => Ok(me),
            TalkPowerChange::Member {
                client_id,
                database_id,
                uid,
                ..
            }
            | TalkPowerChange::PrioritySpeaker {
                client_id,
                database_id,
                uid,
                ..
            } => {
                let id = ClientId(*client_id);
                let self_allowed = matches!(self.change, TalkPowerChange::PrioritySpeaker { .. });
                book.clients
                    .get(&id)
                    .filter(|client| {
                        (id != book.own_client || self_allowed)
                            && client.channel == me.channel
                            && *database_id != 0
                            && client.database_id.0 == *database_id
                            && client.client_type == ClientType::Normal
                            && !uid.is_empty()
                            && client
                                .uid
                                .as_ref()
                                .is_some_and(|actual| actual.to_string() == *uid)
                    })
                    .ok_or(TalkPowerFailure::MemberUnavailable)
            }
        }
    }

    fn matches(&self, target: &data::Client) -> bool {
        match &self.change {
            TalkPowerChange::Request { reason } => {
                target
                    .talk_power_request
                    .as_ref()
                    .map(|request| request.message.as_str())
                    == reason.as_deref()
            }
            TalkPowerChange::Member { granted, .. } => target.talk_power_granted == *granted,
            TalkPowerChange::PrioritySpeaker { enabled, .. } => {
                target.is_priority_speaker == *enabled
            }
            TalkPowerChange::Recording { enabled } => target.is_recording == *enabled,
            TalkPowerChange::Avatar { revision } => target.avatar_hash == *revision,
        }
    }

    fn command(&self, book: &data::Connection, target: &data::Client) -> OutCommand {
        match &self.change {
            TalkPowerChange::Request { reason } => book
                .client_update()
                .set_talk_power_request(reason.as_deref())
                .to_packet(),
            TalkPowerChange::Member { granted, .. } => OutClientEditPart {
                client_id: target.id,
                description: None,
                talk_power_granted: Some(*granted),
            }
            .to_packet(),
            TalkPowerChange::PrioritySpeaker { enabled, .. } => OutChannelClientAddPermPart {
                channel_id: target.channel,
                client_db_id: target.database_id,
                permission_id: None,
                permission_name_id: Some("b_client_is_priority_speaker".into()),
                permission_value: i32::from(*enabled),
            }
            .to_packet(),
            TalkPowerChange::Recording { enabled } => {
                book.client_update().set_is_recording(*enabled).to_packet()
            }
            TalkPowerChange::Avatar { revision } => {
                book.client_update().set_avatar_hash(revision).to_packet()
            }
        }
    }

    pub(crate) fn start(self, con: &mut Connection) -> Option<Pending> {
        if let TalkPowerChange::Avatar { revision } = &self.change {
            if !revision.is_empty()
                && (revision.len() != 32 || !revision.bytes().all(|byte| byte.is_ascii_hexdigit()))
            {
                let _ = self.reply.send(Some(TalkPowerFailure::Other {
                    message: "Invalid avatar revision".into(),
                }));
                return None;
            }
        }
        let command = (|| {
            let book = con.get_state().map_err(|_| TalkPowerFailure::Interrupted)?;
            let target = self.target(book)?;
            Ok((!self.matches(target)).then(|| self.command(book, target)))
        })();
        let failure = match command {
            Ok(Some(command)) => match command.send_with_result(con) {
                Ok(handle) => {
                    return Some(Pending {
                        handle,
                        request: self,
                        accepted: false,
                    })
                }
                Err(error) => Some(TalkPowerFailure::Other {
                    message: error.to_string(),
                }),
            },
            Ok(None) => None,
            Err(error) => Some(error),
        };
        let _ = self.reply.send(failure);
        None
    }
}

pub(crate) struct Pending {
    pub(crate) handle: MessageHandle,
    request: Request,
    pub(crate) accepted: bool,
}

impl Pending {
    pub(crate) fn observed(&self, book: &data::Connection) -> Option<Option<TalkPowerFailure>> {
        match self.request.target(book) {
            Ok(target) if self.accepted && self.request.matches(target) => Some(None),
            Ok(_) => None,
            Err(error) => Some(Some(error)),
        }
    }

    pub(crate) fn finish(self, failure: Option<TalkPowerFailure>) {
        let _ = self.request.reply.send(failure);
    }
}

pub(crate) fn server_failure(error: tsclientlib::CommandError) -> TalkPowerFailure {
    match error.error {
        TsError::PermissionsClientInsufficient => TalkPowerFailure::PermissionDenied {
            permission: error.missing_permission.map(|permission| permission.0),
        },
        reason => TalkPowerFailure::ServerRejected {
            code: reason as u32,
            reason: reason.to_string(),
        },
    }
}
