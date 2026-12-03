use base64::{engine::general_purpose::STANDARD, Engine};
use std::collections::{HashSet, VecDeque};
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
    pub sender_uid: Option<String>,
    pub message: String,
}

const CHAT_INBOX_LIMIT: usize = 500;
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
    host_message: Option<(u64, String)>,
    poke_generation: u64,
    pokes: VecDeque<ClientPoke>,
    blocked_senders: HashSet<String>,
}

impl Inbox {
    pub(crate) fn set_server(&mut self, key: String) {
        self.server_key = key;
    }

    pub(crate) fn host_message(&mut self, generation: u64, message: Option<String>) {
        self.host_message = message.map(|text| (generation, text));
    }

    pub(crate) fn take_host_message(&mut self, generation: u64) -> Option<String> {
        if self.host_message.as_ref()?.0 == generation {
            self.host_message.take().map(|(_, text)| text)
        } else {
            None
        }
    }

    pub(crate) fn log_host_message(&mut self, server: String, text: String) {
        self.append(ChatScope::Server, server, text, false);
    }

    pub(crate) fn set_blocked_senders(&mut self, uids: Vec<String>) {
        self.blocked_senders = uids
            .into_iter()
            .filter(|uid| STANDARD.decode(uid).is_ok_and(|bytes| bytes.len() == 20))
            .collect();
    }

    fn append(&mut self, scope: ChatScope, sender: String, text: String, outgoing: bool) {
        self.sequence += 1;
        if self.lines.len() == CHAT_INBOX_LIMIT {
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
                let sender_uid = || {
                    invoker
                        .uid
                        .as_ref()
                        .map(|uid| uid.to_string())
                        .or_else(|| peer_uid(invoker.id))
                };
                let scope = match (target, channel) {
                    (MessageTarget::Poke(_), _) => {
                        let sender_uid = sender_uid();
                        if sender_uid
                            .as_ref()
                            .is_some_and(|uid| self.blocked_senders.contains(uid))
                        {
                            continue;
                        }
                        if self.pokes.len() == POKE_INBOX_LIMIT {
                            self.pokes.pop_front();
                        }
                        self.pokes.push_back(ClientPoke {
                            sender: invoker.name,
                            sender_uid,
                            message,
                        });
                        continue;
                    }
                    (MessageTarget::Server, _) => ChatScope::Server,
                    (MessageTarget::Channel, Some(id)) => ChatScope::Channel { id },
                    (MessageTarget::Client(to), _) if to == own => {
                        let Some(uid) = sender_uid() else {
                            continue;
                        };
                        if self.blocked_senders.contains(&uid) {
                            continue;
                        }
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
        assert_eq!(pokes[0].sender_uid.as_deref(), Some("peer"));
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
        let retained = inbox.drain_pokes(1);
        assert_eq!(retained.len(), POKE_INBOX_LIMIT);
        assert!(retained.iter().all(|poke| poke.sender_uid.is_none()));
        assert!(inbox.drain_pokes(1).is_empty());
    }

    #[test]
    fn blocking_filters_on_receive_without_evicting_preexisting_messages() {
        let mut inbox = Inbox::default();
        let blocked = STANDARD.encode([1; 20]);
        let other = STANDARD.encode([2; 20]);
        let peer_uid = |id| match id {
            ClientId(2) => Some(blocked.clone()),
            ClientId(3) => Some(other.clone()),
            _ => None,
        };
        let direct = |from| message(MessageTarget::Client(ClientId(1)), from);
        let poke = |from| message(MessageTarget::Poke(ClientId(from)), from);
        inbox.receive(vec![direct(2), poke(2)], ClientId(1), Some(7), peer_uid);
        inbox.set_blocked_senders(vec![blocked.clone()]);
        let ignored = (0..CHAT_INBOX_LIMIT)
            .map(|_| direct(2))
            .chain((0..POKE_INBOX_LIMIT).map(|_| poke(2)))
            .collect();
        inbox.receive(ignored, ClientId(1), Some(7), peer_uid);

        inbox.receive(
            vec![
                direct(3),
                poke(3),
                poke(4),
                message(MessageTarget::Channel, 2),
            ],
            ClientId(1),
            Some(7),
            peer_uid,
        );
        inbox.set_blocked_senders(Vec::new());
        let lines = inbox.drain();
        assert_eq!(
            lines.iter().map(|line| line.id).collect::<Vec<_>>(),
            vec![1, 2, 3]
        );
        assert!(matches!(&lines[0].scope, ChatScope::Direct { uid, .. } if uid == &blocked));
        assert!(matches!(&lines[1].scope, ChatScope::Direct { uid, .. } if uid == &other));
        assert_eq!(lines[2].scope, ChatScope::Channel { id: 7 });
        let pokes = inbox.drain_pokes(0);
        assert_eq!(
            pokes
                .iter()
                .map(|poke| poke.sender_uid.as_deref())
                .collect::<Vec<_>>(),
            vec![Some(blocked.as_str()), Some(other.as_str()), None]
        );
        inbox.receive(vec![direct(2), poke(2)], ClientId(1), Some(7), peer_uid);
        assert_eq!(inbox.drain().len(), 1);
        assert_eq!(inbox.drain_pokes(0).len(), 1);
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
