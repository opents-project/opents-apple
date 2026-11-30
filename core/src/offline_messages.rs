use crate::Session;
use base64::{engine::general_purpose::STANDARD, Engine as _};
use tokio::sync::oneshot;
use tsclientlib::messages::{
    c2s::{
        OutOfflineMessageAddPart, OutOfflineMessageDelPart, OutOfflineMessageGetPart,
        OutOfflineMessageListRequestMessage, OutOfflineMessageUpdateFlagPart,
    },
    s2c::{InOfflineMessage, InOfflineMessageList},
};
use tsclientlib::prelude::*;
use tsclientlib::{CommandError, Connection, MessageHandle, TsError};
use tsproto_packets::packets::OutCommand;
use tsproto_types::Uid;

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct OfflineMessageHeader {
    pub id: u32,
    pub sender_uid: String,
    pub subject: String,
    pub timestamp: i64,
    pub is_read: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct OfflineMessageBody {
    pub id: u32,
    pub sender_uid: String,
    pub subject: String,
    pub timestamp: i64,
    pub text: String,
}

#[derive(Debug, PartialEq, Eq, uniffi::Enum)]
pub enum OfflineMessageResponse {
    Inbox { messages: Vec<OfflineMessageHeader> },
    Message { body: OfflineMessageBody },
    Confirmed,
    PermissionDenied { permission: Option<u32> },
    Failed { message: String },
}

impl OfflineMessageResponse {
    pub(crate) fn failed(message: impl Into<String>) -> Self {
        Self::Failed {
            message: message.into(),
        }
    }
}

#[derive(uniffi::Enum)]
pub enum OfflineMessageAction {
    List,
    Read {
        id: u32,
    },
    MarkRead {
        id: u32,
    },
    Delete {
        id: u32,
    },
    Send {
        recipient_uid: String,
        subject: String,
        text: String,
    },
}

impl OfflineMessageAction {
    fn command(&self) -> Result<OutCommand, &'static str> {
        Ok(match self {
            Self::List => OutOfflineMessageListRequestMessage::new(),
            Self::Read { id } => OutOfflineMessageGetPart { message_id: *id }.to_packet(),
            Self::MarkRead { id } => OutOfflineMessageUpdateFlagPart {
                message_id: *id,
                is_read: true,
            }
            .to_packet(),
            Self::Delete { id } => OutOfflineMessageDelPart { message_id: *id }.to_packet(),
            Self::Send {
                recipient_uid,
                subject,
                text,
            } => {
                let uid = STANDARD
                    .decode(recipient_uid.trim())
                    .map_err(|_| "Enter a valid TeamSpeak user ID.")?;
                if uid.len() != 20 {
                    return Err("Enter a valid TeamSpeak user ID.");
                }
                if subject.trim().is_empty() || text.trim().is_empty() {
                    return Err("Enter a subject and message.");
                }
                OutOfflineMessageAddPart {
                    client_uid: Uid::from_bytes(&uid).into(),
                    subject: subject.as_str().into(),
                    message: text.as_str().into(),
                }
                .to_packet()
            }
        })
    }
}

pub(crate) struct Request {
    action: OfflineMessageAction,
    generation: u64,
    reply: oneshot::Sender<OfflineMessageResponse>,
}

#[uniffi::export]
impl Session {
    pub async fn offline_message(
        &self,
        action: OfflineMessageAction,
        generation: u64,
    ) -> OfflineMessageResponse {
        let (reply, received) = oneshot::channel();
        let request = Request {
            action,
            generation,
            reply,
        };
        if let Err(error) = self.offline_message_requests.try_send(request) {
            let message = match error {
                tokio::sync::mpsc::error::TrySendError::Full(_) => {
                    "An offline message request is still pending."
                }
                tokio::sync::mpsc::error::TrySendError::Closed(_) => "Connection closed",
            };
            return OfflineMessageResponse::failed(message);
        }
        received
            .await
            .unwrap_or_else(|_| OfflineMessageResponse::failed("Connection closed"))
    }
}

pub(crate) struct Pending {
    pub handle: MessageHandle,
    action: OfflineMessageAction,
    messages: Vec<OfflineMessageHeader>,
    body: Option<OfflineMessageBody>,
    reply: Option<oneshot::Sender<OfflineMessageResponse>>,
}

impl Pending {
    pub(crate) fn start(
        request: Request,
        connection: &mut Connection,
        connected: bool,
        generation: u64,
        pending: &mut Option<Self>,
    ) {
        let result = if !connected || request.generation != generation {
            Err("Connection interrupted".into())
        } else if pending.is_some() {
            Err("An offline message request is still pending.".into())
        } else {
            request
                .action
                .command()
                .map_err(str::to_owned)
                .and_then(|command| {
                    command
                        .send_with_result(connection)
                        .map_err(|error| error.to_string())
                })
        };
        match result {
            Ok(handle) => {
                *pending = Some(Self {
                    handle,
                    action: request.action,
                    messages: Vec::new(),
                    body: None,
                    reply: Some(request.reply),
                })
            }
            Err(error) => {
                let _ = request.reply.send(OfflineMessageResponse::failed(error));
            }
        }
    }

    fn accepts_data(&self, return_code: Option<&str>) -> bool {
        self.waiting() && return_code.is_none_or(|code| code.parse::<u16>() == Ok(self.handle.0))
    }

    pub(crate) fn waiting(&self) -> bool {
        self.reply.is_some()
    }

    pub(crate) fn observe_inbox(&mut self, list: &InOfflineMessageList) {
        if matches!(self.action, OfflineMessageAction::List)
            && self.accepts_data(list.return_code.as_deref())
        {
            self.messages
                .extend(list.into_iter().map(|part| OfflineMessageHeader {
                    id: part.message_id,
                    sender_uid: part.client_uid.to_string(),
                    subject: part.subject.clone(),
                    timestamp: part.timestamp.unix_timestamp(),
                    is_read: part.is_read,
                }));
        }
    }

    pub(crate) fn observe_body(&mut self, message: &InOfflineMessage) {
        let OfflineMessageAction::Read { id } = self.action else {
            return;
        };
        if !self.accepts_data(message.return_code.as_deref()) {
            return;
        }
        if let Some(part) = message.into_iter().find(|part| part.message_id == id) {
            self.body = Some(OfflineMessageBody {
                id: part.message_id,
                sender_uid: part.client_uid.to_string(),
                subject: part.subject.clone(),
                timestamp: part.timestamp.unix_timestamp(),
                text: part.message.clone(),
            });
        }
    }

    pub(crate) fn fail(&mut self, message: &str) {
        if let Some(reply) = self.reply.take() {
            let _ = reply.send(OfflineMessageResponse::failed(message));
        }
    }

    pub(crate) fn finish(self, result: Result<(), CommandError>) {
        let Some(reply) = self.reply else { return };
        let response = match result {
            Ok(()) => match self.action {
                OfflineMessageAction::List => OfflineMessageResponse::Inbox {
                    messages: self.messages,
                },
                OfflineMessageAction::Read { .. } => self.body.map_or_else(
                    || {
                        OfflineMessageResponse::failed(
                            "The server did not return the requested message.",
                        )
                    },
                    |body| OfflineMessageResponse::Message { body },
                ),
                _ => OfflineMessageResponse::Confirmed,
            },
            Err(error)
                if error.error == TsError::DatabaseEmptyResult
                    && matches!(self.action, OfflineMessageAction::List) =>
            {
                OfflineMessageResponse::Inbox {
                    messages: self.messages,
                }
            }
            Err(error) if error.error == TsError::PermissionsClientInsufficient => {
                OfflineMessageResponse::PermissionDenied {
                    permission: error.missing_permission.map(|permission| permission.0),
                }
            }
            Err(error) => OfflineMessageResponse::failed(match error.error {
                TsError::ClientIsFlooding => {
                    "Too many requests. Wait a moment and try again.".into()
                }
                TsError::MessageInvalidId => "This offline message no longer exists.".into(),
                TsError::ParameterInvalidSize => "The subject or message is too long.".into(),
                _ => error.to_string(),
            }),
        };
        let _ = reply.send(response);
    }
}
