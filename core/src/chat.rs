use std::collections::VecDeque;
use tokio::sync::oneshot;
use tsclientlib::{events::Event, ClientId, MessageTarget};

#[derive(Clone, Debug, Eq, PartialEq, uniffi::Enum)]
pub enum ChatScope {
    Server,
    Channel { id: u64 },
    Direct { client_id: u16, uid: String },
}

impl ChatScope {
    pub(crate) fn target(
        &self,
        current: Option<u64>,
        peer_uid: Option<&str>,
    ) -> Result<MessageTarget, String> {
        match self {
            Self::Server => Ok(MessageTarget::Server),
            Self::Channel { id } if current == Some(*id) => Ok(MessageTarget::Channel),
            Self::Direct { client_id, uid } if same_peer(uid, peer_uid) => {
                Ok(MessageTarget::Client(ClientId(*client_id)))
            }
            Self::Direct { .. } => Err("The recipient is no longer available.".into()),
            Self::Channel { .. } => Err("Your current channel has changed.".into()),
        }
    }
}

fn same_peer(expected: &str, current: Option<&str>) -> bool {
    !expected.is_empty() && current == Some(expected)
}

#[derive(Clone, uniffi::Record)]
pub struct ChatLine {
    pub id: u64,
    pub server_key: String,
    pub outgoing: bool,
    pub scope: ChatScope,
    pub sender: String,
    pub text: String,
}

#[derive(Clone, uniffi::Record)]
pub struct ClientPoke {
    pub sender: String,
    pub message: String,
}

const POKE_INBOX_LIMIT: usize = 20;

pub(crate) enum SendTarget {
    Chat(ChatScope),
    Poke { client_id: u16, uid: String },
}

impl SendTarget {
    pub(crate) fn resolve(
        &self,
        own: ClientId,
        current_channel: u64,
        peer_uid: impl Fn(ClientId) -> Option<String>,
    ) -> Result<MessageTarget, String> {
        match self {
            Self::Chat(scope) => {
                let uid = match scope {
                    ChatScope::Direct { client_id, .. } => peer_uid(ClientId(*client_id)),
                    _ => None,
                };
                scope.target(Some(current_channel), uid.as_deref())
            }
            Self::Poke { client_id, uid } => {
                let id = ClientId(*client_id);
                if id != own && same_peer(uid, peer_uid(id).as_deref()) {
                    Ok(MessageTarget::Poke(id))
                } else {
                    Err("The recipient is no longer available.".into())
                }
            }
        }
    }

    pub(crate) fn command_error(&self, error: tsclientlib::CommandError) -> String {
        match self {
            Self::Chat(_) if error.error == tsclientlib::TsError::PermissionsClientInsufficient => {
                "You lack permission to send this message.".into()
            }
            Self::Poke { .. }
                if error.error == tsclientlib::TsError::PermissionsClientInsufficient =>
            {
                "You lack permission to poke this member.".into()
            }
            _ => error.to_string(),
        }
    }
}

pub(crate) struct SendRequest {
    pub target: SendTarget,
    pub text: String,
    pub generation: u64,
    pub reply: oneshot::Sender<Option<String>>,
}

#[derive(Default)]
pub(crate) struct Inbox {
    sequence: u64,
    server_key: String,
    lines: VecDeque<ChatLine>,
    poke_generation: u64,
    pokes: VecDeque<ClientPoke>,
}

impl Inbox {
    pub(crate) fn set_server(&mut self, key: String) {
        self.server_key = key;
    }

    fn append(&mut self, scope: ChatScope, sender: String, text: String, outgoing: bool) {
        self.sequence += 1;
        if self.lines.len() == 500 {
            self.lines.pop_front();
        }
        self.lines.push_back(ChatLine {
            id: self.sequence,
            server_key: self.server_key.clone(),
            outgoing,
            scope,
            sender,
            text,
        });
    }

    pub fn receive(
        &mut self,
        events: Vec<Event>,
        own: ClientId,
        channel: Option<u64>,
        peer_uid: impl Fn(ClientId) -> Option<String>,
    ) {
        for event in events {
            if let Event::Message {
                target,
                invoker,
                message,
            } = event
            {
                if invoker.id == own {
                    continue;
                }
                let scope = match (target, channel) {
                    (MessageTarget::Poke(_), _) => {
                        if self.pokes.len() == POKE_INBOX_LIMIT {
                            self.pokes.pop_front();
                        }
                        self.pokes.push_back(ClientPoke {
                            sender: invoker.name,
                            message,
                        });
                        continue;
                    }
                    (MessageTarget::Server, _) => ChatScope::Server,
                    (MessageTarget::Channel, Some(id)) => ChatScope::Channel { id },
                    (MessageTarget::Client(to), _) if to == own => {
                        let Some(uid) = invoker
                            .uid
                            .as_ref()
                            .map(|u| u.to_string())
                            .or_else(|| peer_uid(invoker.id))
                        else {
                            continue;
                        };
                        ChatScope::Direct {
                            client_id: invoker.id.0,
                            uid,
                        }
                    }
                    _ => continue,
                };
                self.append(scope, invoker.name, message, false);
            }
        }
    }

    pub fn finish(&mut self, request: SendRequest, sender: String, failure: Option<String>) {
        if let (None, SendTarget::Chat(scope)) = (&failure, request.target) {
            self.append(scope, sender, request.text, true);
        }
        let _ = request.reply.send(failure);
    }

    pub fn drain(&mut self) -> Vec<ChatLine> {
        self.lines.drain(..).collect()
    }

    pub(crate) fn reset_pokes(&mut self, generation: u64) {
        self.pokes.clear();
        self.poke_generation = generation;
    }

    pub(crate) fn drain_pokes(&mut self, generation: u64) -> Vec<ClientPoke> {
        if generation == self.poke_generation {
            self.pokes.drain(..).collect()
        } else {
            Vec::new()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tsclientlib::Invoker;

    fn message(target: MessageTarget, from: u16) -> Event {
        Event::Message {
            target,
            invoker: Invoker {
                name: "Guest".into(),
                id: ClientId(from),
                uid: None,
            },
            message: "测试 text".into(),
        }
    }

    #[test]
    fn incoming_targets_stay_separate_and_own_echo_is_ignored() {
        let mut inbox = Inbox::default();
        inbox.set_server("original-server".into());
        inbox.receive(
            vec![
                message(MessageTarget::Server, 2),
                message(MessageTarget::Channel, 2),
                message(MessageTarget::Client(ClientId(1)), 2),
                message(MessageTarget::Channel, 1),
                message(MessageTarget::Poke(ClientId(2)), 2),
                message(MessageTarget::Poke(ClientId(1)), 1),
            ],
            ClientId(1),
            Some(42),
            |_| Some("peer".into()),
        );
        inbox.set_server("reconnected-server".into());
        inbox.receive(
            vec![message(MessageTarget::Channel, 2)],
            ClientId(1),
            Some(7),
            |_| None,
        );
        let lines = inbox.drain();
        assert_eq!(
            lines
                .iter()
                .map(|line| line.scope.clone())
                .collect::<Vec<_>>(),
            vec![
                ChatScope::Server,
                ChatScope::Channel { id: 42 },
                ChatScope::Direct {
                    client_id: 2,
                    uid: "peer".into()
                },
                ChatScope::Channel { id: 7 }
            ]
        );
        assert_eq!(lines[2].text, "测试 text");
        assert!(lines.iter().all(|line| !line.outgoing));
        assert_eq!(lines[2].server_key, "original-server");
        assert_eq!(lines[3].server_key, "reconnected-server");
        assert!(inbox.drain().is_empty());
        let pokes = inbox.drain_pokes(0);
        assert_eq!(pokes.len(), 1);
        assert_eq!(pokes[0].sender, "Guest");
        assert_eq!(pokes[0].message, "测试 text");
    }

    #[test]
    fn poke_queue_is_bounded_and_scoped_to_its_connection_generation() {
        let mut inbox = Inbox::default();
        let receive = |inbox: &mut Inbox, count| {
            inbox.receive(
                (0..count)
                    .map(|_| message(MessageTarget::Poke(ClientId(2)), 2))
                    .collect(),
                ClientId(1),
                None,
                |_| None,
            );
        };
        receive(&mut inbox, 1);
        inbox.reset_pokes(1);
        assert!(inbox.drain_pokes(1).is_empty());
        receive(&mut inbox, POKE_INBOX_LIMIT + 3);
        assert!(inbox.drain_pokes(0).is_empty());
        assert_eq!(inbox.drain_pokes(1).len(), POKE_INBOX_LIMIT);
        assert!(inbox.drain_pokes(1).is_empty());
    }

    #[test]
    fn send_confirmed_or_rejected_by_mock_server() {
        let scope = ChatScope::Channel { id: 42 };
        assert!(scope.target(Some(7), None).is_err());
        assert!(matches!(
            scope.target(Some(42), None),
            Ok(MessageTarget::Channel)
        ));
        assert!(matches!(
            ChatScope::Server.target(None, None),
            Ok(MessageTarget::Server)
        ));
        let direct = ChatScope::Direct {
            client_id: 2,
            uid: "peer".into(),
        };
        assert!(direct.target(None, Some("reused")).is_err());
        assert!(matches!(
            direct.target(None, Some("peer")),
            Ok(MessageTarget::Client(ClientId(2)))
        ));
        let mut inbox = Inbox::default();
        for failure in [None, Some("Insufficient permissions".to_owned())] {
            let (reply, mut result) = oneshot::channel();
            inbox.finish(
                SendRequest {
                    target: SendTarget::Chat(scope.clone()),
                    text: "hello".into(),
                    generation: 0,
                    reply,
                },
                "self".into(),
                failure.clone(),
            );
            assert_eq!(result.try_recv().unwrap(), failure);
        }
        let lines = inbox.drain();
        assert_eq!(lines.len(), 1);
        assert!(lines[0].outgoing);
        assert_eq!(
            (lines[0].scope.clone(), lines[0].text.as_str()),
            (scope, "hello")
        );
    }
}
