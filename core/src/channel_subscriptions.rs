use std::collections::{HashMap, HashSet};
use tokio::sync::oneshot;
use ts_bookkeeping::messages::c2s;
use tsclientlib::data;
use tsclientlib::events::{Event, PropertyId};
use tsclientlib::prelude::*;
use tsclientlib::{ChannelId, Connection, MessageHandle};
use tsproto_packets::packets::OutCommand;

#[derive(Debug, PartialEq, Eq, uniffi::Enum)]
pub enum SubscriptionFailure {
    PermissionDenied { permission: Option<u32> },
    ServerRejected { code: u32, reason: String },
    NotConfirmed,
    Interrupted,
    Busy,
    Unavailable,
    Other { message: String },
}

pub(crate) struct Request {
    pub(crate) channel: u64,
    pub(crate) subtree: bool,
    pub(crate) subscribed: bool,
    pub(crate) generation: u64,
    pub(crate) reply: oneshot::Sender<Option<SubscriptionFailure>>,
}

impl Request {
    pub(crate) fn start(self, con: &mut Connection, policy: &mut Policy) -> Option<Pending> {
        let plans = self.plan(con);
        match plans {
            Err(error) => {
                let _ = self.reply.send(Some(error));
            }
            Ok((targets, changes)) if changes.is_empty() => {
                if let Ok(book) = con.get_state() {
                    policy.confirm(book, &targets, self.subscribed);
                }
                let _ = self.reply.send(None);
            }
            Ok((targets, changes)) => {
                match command(&changes, self.subscribed).send_with_result(con) {
                    Ok(handle) => {
                        return Some(Pending {
                            handle,
                            targets,
                            subscribed: self.subscribed,
                            reply: self.reply,
                            accepted: false,
                        })
                    }
                    Err(error) => {
                        let _ = self.reply.send(Some(SubscriptionFailure::Other {
                            message: error.to_string(),
                        }));
                    }
                }
            }
        }
        None
    }

    fn plan(
        &self,
        con: &Connection,
    ) -> Result<(Vec<ChannelId>, Vec<ChannelId>), SubscriptionFailure> {
        let book = con
            .get_state()
            .map_err(|_| SubscriptionFailure::Interrupted)?;
        let root = ChannelId(self.channel);
        if !book.channels.contains_key(&root) {
            return Err(SubscriptionFailure::Unavailable);
        }
        let mut targets = if self.subtree {
            subtree(
                root,
                book.channels
                    .values()
                    .map(|channel| (channel.parent, channel.id)),
            )
        } else {
            vec![root]
        };
        // TS3 always shows members of the current channel. In particular, do not
        // unsubscribe it when the user acts on an ancestor channel.
        if !self.subscribed {
            let current = current_channel(book);
            targets.retain(|id| Some(*id) != current);
        }
        let changes = targets
            .iter()
            .copied()
            .filter(|id| !matches_subscription(book, *id, self.subscribed))
            .collect();
        Ok((targets, changes))
    }
}

pub(crate) struct Pending {
    pub(crate) handle: MessageHandle,
    pub(crate) accepted: bool,
    targets: Vec<ChannelId>,
    subscribed: bool,
    reply: oneshot::Sender<Option<SubscriptionFailure>>,
}

impl Pending {
    pub(crate) fn confirmed(&self, con: &Connection) -> bool {
        self.accepted
            && con.get_state().is_ok_and(|book| {
                self.targets
                    .iter()
                    .all(|&id| matches_subscription(book, id, self.subscribed))
            })
    }

    pub(crate) fn finish(
        self,
        con: &Connection,
        policy: &mut Policy,
        failure: Option<SubscriptionFailure>,
    ) {
        // A batch may affect some channels even if another target was rejected.
        // Record only states received from the server and keep the tree authoritative.
        if !matches!(failure, Some(SubscriptionFailure::Interrupted)) {
            if let Ok(book) = con.get_state() {
                policy.confirm(book, &self.targets, self.subscribed);
            }
        }
        let _ = self.reply.send(failure);
    }
}

#[derive(Default)]
pub(crate) struct Policy {
    server_key: Option<String>,
    // New channels continue to follow the server-wide default subscription.
    excluded: HashSet<ChannelId>,
    current: Option<ChannelId>,
    subscribe_on_leave: Option<ChannelId>,
}

impl Policy {
    pub(crate) fn connect(
        &mut self,
        con: &mut Connection,
        server_key: &str,
    ) -> Result<(), tsclientlib::Error> {
        if self.server_key.as_deref() != Some(server_key) {
            self.server_key = Some(server_key.to_owned());
            self.excluded.clear();
        }
        let book = con.get_state()?;
        self.current = current_channel(book);
        self.subscribe_on_leave = None;
        self.excluded.retain(|id| book.channels.contains_key(id));
        let default_subscription = book.server.set_subscribed(true);
        default_subscription.send(con)?;
        let exclusions: Vec<_> = self
            .excluded
            .iter()
            .copied()
            .filter(|id| Some(*id) != self.current)
            .collect();
        if !exclusions.is_empty() {
            command(&exclusions, false).send(con)?;
        }
        Ok(())
    }

    pub(crate) fn observe(&mut self, con: &mut Connection, events: &[Event]) {
        for event in events {
            if let Event::PropertyRemoved {
                id: PropertyId::Channel(channel),
                ..
            } = event
            {
                self.excluded.remove(channel);
            }
        }
        let Ok(book) = con.get_state() else { return };
        let current = current_channel(book);
        if current == self.current {
            return;
        }
        let subscribe_on_leave = self.subscribe_on_leave.take();
        if let Some(previous) = self.current.and_then(|id| book.channels.get(&id)) {
            if subscribe_on_leave == Some(previous.id) {
                let _ = previous.set_subscribed(true).send(con);
            } else if self.excluded.contains(&previous.id) && previous.subscribed {
                let _ = previous.set_subscribed(false).send(con);
            }
        }
        self.current = current;
    }

    fn confirm(&mut self, book: &data::Connection, targets: &[ChannelId], subscribed: bool) {
        for id in targets
            .iter()
            .copied()
            .filter(|&id| matches_subscription(book, id, subscribed))
        {
            if subscribed {
                if self.excluded.remove(&id) && current_channel(book) == Some(id) {
                    // The current channel is implicitly visible. Apply the explicit
                    // resubscribe once TS3's membership no longer supplies visibility.
                    self.subscribe_on_leave = Some(id);
                }
            } else {
                self.excluded.insert(id);
            }
        }
    }
}

pub(crate) fn current_channel(book: &data::Connection) -> Option<ChannelId> {
    book.clients
        .get(&book.own_client)
        .map(|client| client.channel)
}

fn matches_subscription(book: &data::Connection, id: ChannelId, subscribed: bool) -> bool {
    book.channels.get(&id).is_some_and(|channel| {
        (channel.subscribed || current_channel(book) == Some(id)) == subscribed
    })
}

fn command(ids: &[ChannelId], subscribed: bool) -> OutCommand {
    if subscribed {
        c2s::OutChannelSubscribeMessage::new(
            &mut ids
                .iter()
                .copied()
                .map(|channel_id| c2s::OutChannelSubscribePart { channel_id }),
        )
    } else {
        c2s::OutChannelUnsubscribeMessage::new(
            &mut ids
                .iter()
                .copied()
                .map(|channel_id| c2s::OutChannelUnsubscribePart { channel_id }),
        )
    }
}

fn subtree(
    root: ChannelId,
    edges: impl IntoIterator<Item = (ChannelId, ChannelId)>,
) -> Vec<ChannelId> {
    let mut children: HashMap<ChannelId, Vec<ChannelId>> = HashMap::new();
    for (parent, channel) in edges {
        children.entry(parent).or_default().push(channel);
    }
    let mut targets = vec![root];
    let mut visited = HashSet::from([root]);
    let mut index = 0;
    while index < targets.len() {
        if let Some(children) = children.remove(&targets[index]) {
            targets.extend(children.into_iter().filter(|&id| visited.insert(id)));
        }
        index += 1;
    }
    targets
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn subtree_includes_root_and_descendants_without_siblings_or_cycles() {
        let edges = [(0, 1), (1, 2), (2, 3), (0, 4), (3, 1)];
        let targets = subtree(
            ChannelId(1),
            edges.map(|(p, c)| (ChannelId(p), ChannelId(c))),
        );
        assert_eq!(targets, vec![ChannelId(1), ChannelId(2), ChannelId(3)]);
    }
}
