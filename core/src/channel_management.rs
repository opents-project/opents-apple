use crate::group_management::MemberTarget;
use tokio::sync::oneshot;
use tsclientlib::data::{ChannelClientLimit, ChannelOptions};
use tsclientlib::prelude::*;
use tsclientlib::{ChannelId, ChannelType, ClientId, Codec, Connection, MessageHandle};

#[derive(uniffi::Enum)]
pub enum ChannelLifetime {
    Temporary,
    SemiPermanent,
    Permanent,
}

impl From<ChannelLifetime> for ChannelType {
    fn from(value: ChannelLifetime) -> Self {
        match value {
            ChannelLifetime::Temporary => Self::Temporary,
            ChannelLifetime::SemiPermanent => Self::SemiPermanent,
            ChannelLifetime::Permanent => Self::Permanent,
        }
    }
}

#[derive(uniffi::Enum)]
pub enum ManagedCodec {
    Voice,
    Music,
}

impl From<ManagedCodec> for Codec {
    fn from(value: ManagedCodec) -> Self {
        match value {
            ManagedCodec::Voice => Self::OpusVoice,
            ManagedCodec::Music => Self::OpusMusic,
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, uniffi::Enum)]
pub enum ChannelCapacity {
    Unlimited,
    Limited { maximum: u32 },
}

impl ChannelCapacity {
    pub(crate) fn from_book(value: ChannelClientLimit) -> Self {
        match value {
            ChannelClientLimit::Unlimited => Self::Unlimited,
            ChannelClientLimit::Limited(maximum) => Self::Limited {
                maximum: maximum as u32,
            },
        }
    }

    fn to_book(self) -> Result<ChannelClientLimit, String> {
        match self {
            Self::Unlimited => Ok(ChannelClientLimit::Unlimited),
            Self::Limited { maximum } => i32::try_from(maximum)
                .map(ChannelClientLimit::Limited)
                .map_err(|_| "Enter a whole number from 0 to 2,147,483,647.".to_owned()),
        }
    }
}

fn validate_topic(topic: &str) -> Result<(), String> {
    if topic.len() > 255 || topic.contains(['\r', '\n']) {
        return Err("Enter a single-line topic of up to 255 UTF-8 bytes.".into());
    }
    Ok(())
}

#[derive(uniffi::Enum)]
pub enum ChannelChange {
    ReadDescription {
        channel: u64,
    },
    Create {
        parent: u64,
        name: String,
        lifetime: ChannelLifetime,
        codec: Option<ManagedCodec>,
        password: String,
        topic: String,
        description: String,
        // None leaves the choice to the server.
        capacity: Option<ChannelCapacity>,
    },
    Edit {
        channel: u64,
        name: Option<String>,
        lifetime: Option<ChannelLifetime>,
        codec: Option<ManagedCodec>,
        // None preserves the password. An empty value explicitly clears it.
        password: Option<String>,
        // None preserves the topic. An empty value explicitly clears it.
        topic: Option<String>,
        description: Option<String>,
        // None preserves the existing capacity.
        capacity: Option<ChannelCapacity>,
    },
    Move {
        channel: u64,
        parent: u64,
        predecessor: u64,
    },
    Delete {
        channel: u64,
    },
    MoveMember {
        client_id: u16,
        database_id: u64,
        source: u64,
        destination: u64,
    },
}

pub struct Request {
    pub change: ChannelChange,
    pub generation: u64,
    pub reply: oneshot::Sender<Option<String>>,
}

impl ChannelChange {
    pub fn send(self, con: &mut Connection) -> Result<MessageHandle, String> {
        let book = con.get_state().map_err(|error| error.to_string())?;
        let command = match self {
            Self::ReadDescription { channel } => {
                if !book.channels.contains_key(&ChannelId(channel)) {
                    return Err("Channel is unavailable.".into());
                }
                return ts_bookkeeping::messages::c2s::OutChannelDescriptionRequestPart {
                    channel_id: ChannelId(channel),
                }
                .send_with_result(con)
                .map_err(|error| error.to_string());
            }
            Self::Create {
                parent,
                name,
                lifetime,
                codec,
                password,
                topic,
                description,
                capacity,
            } => {
                if name.trim().is_empty() {
                    return Err("Enter a channel name.".into());
                }
                if parent != 0 && !book.channels.contains_key(&ChannelId(parent)) {
                    return Err("The parent channel is unavailable.".into());
                }
                let mut options = ChannelOptions::new(&name)
                    .parent_id(ChannelId(parent))
                    .channel_type(lifetime.into());
                if let Some(codec) = codec {
                    options = options.codec(codec.into());
                }
                if !password.is_empty() {
                    options = options.password(&password);
                }
                if !topic.is_empty() {
                    validate_topic(&topic)?;
                    options = options.topic(&topic);
                }
                if !description.is_empty() {
                    options = options.description(&description);
                }
                if let Some(capacity) = capacity {
                    options = options.client_limit(capacity.to_book()?);
                }
                book.server.add_channel(options)
            }
            Self::Edit {
                channel,
                name,
                lifetime,
                codec,
                password,
                topic,
                description,
                capacity,
            } => {
                let room = book
                    .channels
                    .get(&ChannelId(channel))
                    .ok_or("Channel is unavailable.")?;
                let mut update = room.edit();
                if let Some(name) = &name {
                    if name.trim().is_empty() {
                        return Err("Enter a channel name.".into());
                    }
                    update = update.set_name(name);
                }
                if let Some(lifetime) = lifetime {
                    update = update.set_channel_type(lifetime.into());
                }
                if let Some(codec) = codec {
                    update = update.set_codec(codec.into());
                }
                if let Some(password) = &password {
                    update =
                        update.set_password((!password.is_empty()).then_some(password.as_str()));
                }
                if let Some(topic) = &topic {
                    validate_topic(topic)?;
                    update = update.set_topic(topic);
                }
                if let Some(description) = &description {
                    update = update.set_description(description);
                }
                if let Some(capacity) = capacity {
                    let (maximum, unlimited) = match capacity.to_book()? {
                        ChannelClientLimit::Unlimited => (0, true),
                        ChannelClientLimit::Limited(maximum) => (maximum, false),
                    };
                    update.max_clients = Some(maximum);
                    update.is_max_clients_unlimited = Some(unlimited);
                }
                update.to_packet()
            }
            Self::Move {
                channel,
                parent,
                predecessor,
            } => {
                let channel = ChannelId(channel);
                let parent = ChannelId(parent);
                let predecessor = ChannelId(predecessor);
                let room = book
                    .channels
                    .get(&channel)
                    .ok_or("Channel is unavailable.")?;
                let mut ancestor = parent;
                for _ in 0..=book.channels.len() {
                    if ancestor == ChannelId(0) {
                        break;
                    }
                    if ancestor == channel {
                        return Err("A channel cannot be moved inside itself.".into());
                    }
                    ancestor = book
                        .channels
                        .get(&ancestor)
                        .ok_or("The parent channel is unavailable.")?
                        .parent;
                }
                if ancestor != ChannelId(0) {
                    return Err("The parent channel is unavailable.".into());
                }
                if predecessor != ChannelId(0)
                    && (predecessor == channel
                        || !book
                            .channels
                            .get(&predecessor)
                            .is_some_and(|sibling| sibling.parent == parent))
                {
                    return Err("The selected channel position is unavailable.".into());
                }
                if room.parent == parent {
                    room.edit().set_order(predecessor).to_packet()
                } else {
                    ts_bookkeeping::messages::c2s::OutChannelMovePart {
                        channel_id: channel,
                        parent_id: parent,
                        order: Some(predecessor),
                    }
                    .to_packet()
                }
            }
            Self::Delete { channel } => {
                let channel = ChannelId(channel);
                if !book.channels.contains_key(&channel) {
                    return Err("Channel is unavailable.".into());
                }
                ts_bookkeeping::messages::c2s::OutChannelDeletePart {
                    channel_id: channel,
                    force: false,
                }
                .to_packet()
            }
            Self::MoveMember {
                client_id,
                database_id,
                source,
                destination,
            } => {
                let destination = ChannelId(destination);
                if !book.channels.contains_key(&destination) {
                    return Err("Channel is unavailable.".into());
                }
                MemberTarget::new(client_id, database_id)
                    .validate_online(con, ChannelId(source))?;
                if ChannelId(source) == destination {
                    return Err("The member is already in this channel.".into());
                }
                ts_bookkeeping::messages::c2s::OutClientMovePart {
                    client_id: ClientId(client_id),
                    channel_id: destination,
                    channel_password: None,
                }
                .to_packet()
            }
        };
        command
            .send_with_result(con)
            .map_err(|error| error.to_string())
    }
}
