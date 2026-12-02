//! Permission and moderation commands share one ordered request stream. The command's
//! acknowledgement ends responses that arrive as separate list notifications.
use super::{GroupKind, ListedGroup, PermissionOverviewResponse, Session};
use crate::permissions::{
    DirectPermissionTarget, OverviewRows, PermissionOverview, PermissionSource, WireAssignment,
};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::time::Duration;
use tokio::sync::oneshot;
use tsclientlib::events::{Event, PropertyId};
use tsclientlib::messages::c2s::*;
use tsclientlib::prelude::*;
use tsclientlib::{ClientType, Connection, GroupType, InMessage, MessageHandle, TokenType};
use tsproto_packets::packets::{Direction, Flags, OutCommand, PacketType};
use tsproto_types::{ChannelGroupId, ChannelId, ClientDbId, ClientId, Permission, ServerGroupId};

pub(crate) fn listed_groups(
    book: &tsclientlib::data::Connection,
    kind: GroupKind,
    assignable_only: bool,
) -> Vec<ListedGroup> {
    project_groups(book, kind, assignable_only, assignable_only)
}

fn project_groups(
    book: &tsclientlib::data::Connection,
    kind: GroupKind,
    regular_only: bool,
    exclude_default: bool,
) -> Vec<ListedGroup> {
    let mut groups: Vec<_> = match kind {
        GroupKind::Server => book
            .server_groups
            .values()
            .filter(|group| {
                (!regular_only || group.group_type == GroupType::Regular)
                    && (!exclude_default || group.id != book.server.default_server_group)
            })
            .map(|group| ListedGroup {
                kind: GroupKind::Server,
                id: group.id.0,
                name: group.name.clone(),
                icon_id: group.icon.0,
            })
            .collect(),
        GroupKind::Channel => book
            .channel_groups
            .values()
            .filter(|group| !regular_only || group.group_type == GroupType::Regular)
            .map(|group| ListedGroup {
                kind: GroupKind::Channel,
                id: group.id.0,
                name: group.name.clone(),
                icon_id: group.icon.0,
            })
            .collect(),
    };
    groups.sort_unstable_by_key(|group| group.id);
    groups
}

#[derive(Clone, uniffi::Record)]
pub struct GroupPermission {
    pub id: u32,
    pub name: Option<String>,
    pub value: i32,
    pub negated: bool,
    pub skip: bool,
}

#[derive(Default, uniffi::Record)]
pub struct GroupPermissionResponse {
    pub groups: Vec<ListedGroup>,
    pub permissions: Vec<GroupPermission>,
    pub definitions: Vec<PermissionDefinition>,
    pub default_group: Option<u64>,
    pub members: Vec<ServerGroupMember>,
    pub error: Option<String>,
}

#[derive(uniffi::Record)]
pub struct ServerBanResponse {
    pub bans: Vec<ServerBan>,
    pub error: Option<String>,
}

#[derive(uniffi::Record)]
pub struct ServerBan {
    pub id: u32,
    pub nickname: String,
    pub ip: String,
    pub name: String,
    pub uid: String,
    pub reason: String,
}

#[derive(uniffi::Record)]
pub struct ServerComplaint {
    pub target_database_id: u64,
    pub target_name: String,
    pub reporter_database_id: u64,
    pub reporter_name: String,
    pub reason: String,
    pub submitted_at: i64,
}

#[derive(uniffi::Record)]
pub struct ServerComplaintResponse {
    pub complaints: Vec<ServerComplaint>,
    pub error: Option<String>,
}

#[derive(uniffi::Record)]
pub struct ServerProperties {
    pub name: String,
    pub welcome_message: String,
    pub max_clients: u16,
    pub file_quota: Option<ServerFileQuota>,
}

#[derive(uniffi::Record)]
pub struct ServerFileQuota {
    pub downloaded_this_month: u64,
    pub uploaded_this_month: u64,
    pub download_limit_mib: Option<u64>,
    pub upload_limit_mib: Option<u64>,
}

#[derive(uniffi::Record)]
pub struct ServerPropertiesResponse {
    pub properties: Option<ServerProperties>,
    pub error: Option<String>,
}

#[derive(uniffi::Record)]
pub struct ServerPropertyPatch {
    pub name: Option<String>,
    pub welcome_message: Option<String>,
    pub max_clients: Option<u16>,
}

#[derive(uniffi::Record)]
pub struct ServerPrivilegeKey {
    pub key: String,
    pub kind: GroupKind,
    pub group_id: u64,
    pub channel_id: u64,
    pub description: String,
    pub created_at: i64,
}

#[derive(uniffi::Record)]
pub struct ServerPrivilegeKeyList {
    pub keys: Vec<ServerPrivilegeKey>,
    pub error: Option<String>,
}

#[derive(uniffi::Record)]
pub struct CreatedPrivilegeKey {
    pub key: Option<String>,
    pub error: Option<String>,
}

#[derive(uniffi::Record)]
pub struct TemporaryServerPassword {
    pub password: String,
    pub description: String,
    pub creator: String,
    pub expires_at: i64,
    pub channel_id: u64,
}

#[derive(uniffi::Record)]
pub struct TemporaryServerPasswordResponse {
    pub passwords: Vec<TemporaryServerPassword>,
    pub error: Option<String>,
}

#[derive(uniffi::Enum)]
pub enum MemberModeration {
    KickChannel,
    KickServer,
    BanOneHour,
}

#[derive(uniffi::Record)]
pub struct ServerGroupMember {
    pub database_id: u64,
    pub name: String,
    pub is_self: bool,
}

#[derive(uniffi::Record)]
pub struct ServerMemberRecord {
    pub database_id: u64,
    pub name: String,
    pub last_connected: i64,
}

#[derive(uniffi::Record)]
pub struct ServerMemberPage {
    pub members: Vec<ServerMemberRecord>,
    pub next_offset: Option<u32>,
    pub error: Option<String>,
}

const MEMBER_PAGE_SIZE: u32 = 50;

// The native permission list contains base definitions only. TS3 assigns each Grant
// the same permission ID with bit 15 set and uses the suffix of the base permission name.
const GRANT_PERMISSION_FLAG: u32 = 0x8000;

fn append_grant_definitions(definitions: &mut Vec<PermissionDefinition>) {
    let ids: HashSet<_> = definitions.iter().map(|entry| entry.id).collect();
    let grants: Vec<_> = definitions
        .iter()
        .filter_map(|entry| {
            let grant_id = entry.id | GRANT_PERMISSION_FLAG;
            let (kind, name) = entry.name.split_once('_')?;
            (entry.id < GRANT_PERMISSION_FLAG
                && !ids.contains(&grant_id)
                && matches!(kind, "b" | "i"))
            .then(|| PermissionDefinition {
                id: grant_id,
                name: format!("i_needed_modify_power_{name}"),
                description: None,
            })
        })
        .collect();
    definitions.extend(grants);
}

#[derive(uniffi::Record)]
pub struct PermissionDefinition {
    pub id: u32,
    pub name: String,
    pub description: Option<String>,
}

impl GroupPermissionResponse {
    fn failed(message: impl Into<String>) -> Self {
        Self {
            error: Some(message.into()),
            ..Default::default()
        }
    }
}

enum Action {
    Moderate {
        target: MemberTarget,
        channel: ChannelId,
        operation: MemberModeration,
    },
    Complain {
        target: MemberTarget,
        message: String,
    },
    ListComplaints,
    RemoveComplaint {
        target: ClientDbId,
        reporter: ClientDbId,
    },
    ReadServerProperties,
    EditServerProperties(ServerPropertyPatch),
    ListBans,
    RemoveBan(u32),
    TemporaryPassword(TemporaryPasswordAction),
    RedeemPrivilegeKey(String),
    ListPrivilegeKeys,
    CreatePrivilegeKey {
        channel: ChannelId,
        description: String,
    },
    RevokePrivilegeKey(String),
    Groups,
    AssignableGroups,
    DirectoryGroups,
    ListServerGroupMembers,
    ListServerMembers(u32),
    RemoveServerGroupMember(ClientDbId),
    Create(String),
    Rename(String),
    Copy(String),
    Delete,
    Catalog,
    Overview {
        target: MemberTarget,
        channel: ChannelId,
        allow_self_outside_channel: bool,
    },
    Read,
    Set(GroupPermission),
    Remove(u32),
    DirectPermission(DirectPermissionTarget, DirectPermissionChange),
    ServerMembership {
        target: MemberTarget,
        member: bool,
    },
    ChannelMembership {
        target: MemberTarget,
        channel: ChannelId,
    },
}

enum DirectPermissionChange {
    Read,
    Set(GroupPermission),
    Remove(u32),
}

enum TemporaryPasswordAction {
    List,
    Create {
        password: String,
        description: String,
        duration: Duration,
        channel: ChannelId,
        channel_password: String,
    },
    Revoke(String),
    AwaitingMutation,
}

impl TemporaryPasswordAction {
    fn command(&self) -> Result<OutCommand, String> {
        Ok(match self {
            Self::List => OutServerTempPasswordListRequestMessage::new(),
            Self::Create {
                password,
                description,
                duration,
                channel,
                channel_password,
            } => OutServerTempPasswordAddPart {
                password: password.as_str().into(),
                description: description.as_str().into(),
                duration: (*duration)
                    .try_into()
                    .map_err(|_| "Invalid validity period")?,
                target_channel_id: *channel,
                target_channel_password: channel_password.as_str().into(),
            }
            .to_packet(),
            Self::Revoke(password) => OutServerTempPasswordDelPart {
                password: password.as_str().into(),
            }
            .to_packet(),
            Self::AwaitingMutation => return Err("Temporary password request already sent".into()),
        })
    }
}

pub(crate) struct MemberTarget {
    client_id: ClientId,
    database_id: ClientDbId,
}

impl MemberTarget {
    pub(crate) fn new(client_id: u16, database_id: u64) -> Self {
        Self {
            client_id: ClientId(client_id),
            database_id: ClientDbId(database_id),
        }
    }

    pub(crate) fn validate_online(
        &self,
        con: &Connection,
        channel: ChannelId,
    ) -> Result<(), String> {
        let book = con.get_state().map_err(|error| error.to_string())?;
        let client = book
            .clients
            .get(&self.client_id)
            .map(|client| (client.database_id, client.channel, client.client_type));
        self.validate(client, Some(channel)).map_err(str::to_owned)
    }

    fn validate_overview(
        &self,
        con: &Connection,
        channel: ChannelId,
        allow_self_outside_channel: bool,
    ) -> Result<(), String> {
        if !allow_self_outside_channel { return self.validate_online(con, channel); }
        let book = con.get_state().map_err(|error| error.to_string())?;
        if self.client_id != book.own_client || !book.channels.contains_key(&channel) {
            return Err("Invalid permission overview context".into());
        }
        let client = book.clients.get(&self.client_id)
            .map(|client| (client.database_id, client.channel, client.client_type));
        self.validate(client, None).map_err(str::to_owned)
    }

    fn validate(
        &self,
        client: Option<(ClientDbId, ChannelId, ClientType)>,
        expected_channel: Option<ChannelId>,
    ) -> Result<(), &'static str> {
        let Some((database_id, channel, ClientType::Normal)) = client else {
            return Err("Member is no longer available");
        };
        if database_id != self.database_id {
            return Err("Member is no longer available");
        }
        if expected_channel.is_some_and(|expected| expected != channel) {
            return Err("Member changed channels");
        }
        Ok(())
    }
}

#[derive(Default)]
struct PendingResponse {
    bans: Vec<ServerBan>,
    complaints: Vec<ServerComplaint>,
    temporary_passwords: Vec<TemporaryServerPassword>,
    privilege_keys: Vec<ServerPrivilegeKey>,
    created_privilege_key: Option<String>,
    server_properties: Option<ServerProperties>,
    group: GroupPermissionResponse,
    overview: Option<PermissionOverviewResponse>,
    assignment_requirements: HashMap<u64, (i32, Option<i32>)>,
    server_members: Vec<ServerMemberRecord>,
    next_member_offset: Option<u32>,
}

impl From<GroupPermissionResponse> for PendingResponse {
    fn from(group: GroupPermissionResponse) -> Self {
        Self {
            group,
            ..Default::default()
        }
    }
}

pub(crate) struct Request {
    kind: GroupKind,
    group: u64,
    generation: u64,
    action: Action,
    reply: oneshot::Sender<PendingResponse>,
}

#[uniffi::export]
impl Session {
    pub async fn read_server_properties(&self, generation: u64) -> ServerPropertiesResponse {
        let response = self
            .permission_request(
                GroupKind::Server,
                0,
                generation,
                Action::ReadServerProperties,
            )
            .await;
        ServerPropertiesResponse {
            properties: response.server_properties,
            error: response.group.error,
        }
    }

    pub async fn edit_server_properties(
        &self,
        patch: ServerPropertyPatch,
        generation: u64,
    ) -> Option<String> {
        if patch.name.is_none() && patch.welcome_message.is_none() && patch.max_clients.is_none() {
            return None;
        }
        self.group_request(
            GroupKind::Server,
            0,
            generation,
            Action::EditServerProperties(patch),
        )
        .await
        .error
    }

    pub async fn list_privilege_keys(&self, generation: u64) -> ServerPrivilegeKeyList {
        let response = self
            .permission_request(GroupKind::Server, 0, generation, Action::ListPrivilegeKeys)
            .await;
        ServerPrivilegeKeyList {
            keys: response.privilege_keys,
            error: response.group.error,
        }
    }

    pub async fn create_privilege_key(
        &self,
        kind: GroupKind,
        group_id: u64,
        channel_id: u64,
        description: String,
        generation: u64,
    ) -> CreatedPrivilegeKey {
        let response = self
            .permission_request(
                kind,
                group_id,
                generation,
                Action::CreatePrivilegeKey {
                    channel: ChannelId(channel_id),
                    description,
                },
            )
            .await;
        CreatedPrivilegeKey {
            key: response.created_privilege_key,
            error: response.group.error,
        }
    }

    pub async fn revoke_privilege_key(&self, key: String, generation: u64) -> Option<String> {
        self.group_request(
            GroupKind::Server,
            0,
            generation,
            Action::RevokePrivilegeKey(key),
        )
        .await
        .error
    }

    pub async fn redeem_privilege_key(&self, key: String, generation: u64) -> Option<String> {
        let key = key.trim();
        if key.is_empty() || key.chars().any(|c| c.is_whitespace() || c.is_control()) {
            return Some("Enter a single privilege key.".into());
        }
        self.group_request(
            GroupKind::Server,
            0,
            generation,
            Action::RedeemPrivilegeKey(key.into()),
        )
        .await
        .error
    }

    pub async fn moderate_member(
        &self,
        operation: MemberModeration,
        client_id: u16,
        database_id: u64,
        channel: u64,
        generation: u64,
    ) -> Option<String> {
        self.group_request(
            GroupKind::Server,
            0,
            generation,
            Action::Moderate {
                target: MemberTarget::new(client_id, database_id),
                channel: ChannelId(channel),
                operation,
            },
        )
        .await
        .error
    }

    pub async fn complain_about_member(
        &self,
        client_id: u16,
        database_id: u64,
        message: String,
        generation: u64,
    ) -> Option<String> {
        let message = message.trim();
        if message.is_empty() {
            return Some("Enter a reason for the complaint.".into());
        }
        self.group_request(
            GroupKind::Server,
            0,
            generation,
            Action::Complain {
                target: MemberTarget::new(client_id, database_id),
                message: message.into(),
            },
        )
        .await
        .error
    }

    pub async fn list_server_complaints(&self, generation: u64) -> ServerComplaintResponse {
        let response = self
            .permission_request(GroupKind::Server, 0, generation, Action::ListComplaints)
            .await;
        ServerComplaintResponse {
            complaints: response.complaints,
            error: response.group.error,
        }
    }

    pub async fn remove_server_complaint(
        &self,
        target_database_id: u64,
        reporter_database_id: u64,
        generation: u64,
    ) -> Option<String> {
        self.group_request(
            GroupKind::Server,
            0,
            generation,
            Action::RemoveComplaint {
                target: ClientDbId(target_database_id),
                reporter: ClientDbId(reporter_database_id),
            },
        )
        .await
        .error
    }

    pub async fn list_server_bans(&self, generation: u64) -> ServerBanResponse {
        let response = self
            .permission_request(GroupKind::Server, 0, generation, Action::ListBans)
            .await;
        ServerBanResponse {
            bans: response.bans,
            error: response.group.error,
        }
    }

    pub async fn remove_server_ban(&self, id: u32, generation: u64) -> Option<String> {
        self.group_request(GroupKind::Server, 0, generation, Action::RemoveBan(id))
            .await
            .error
    }

    pub async fn list_temporary_server_passwords(
        &self,
        generation: u64,
    ) -> TemporaryServerPasswordResponse {
        let response = self
            .permission_request(
                GroupKind::Server,
                0,
                generation,
                Action::TemporaryPassword(TemporaryPasswordAction::List),
            )
            .await;
        TemporaryServerPasswordResponse {
            passwords: response.temporary_passwords,
            error: response.group.error,
        }
    }

    pub async fn create_temporary_server_password(
        &self,
        password: String,
        description: String,
        duration_seconds: u32,
        channel_id: u64,
        channel_password: String,
        generation: u64,
    ) -> Option<String> {
        if password.trim().is_empty() {
            return Some("Enter a temporary server password.".into());
        }
        if duration_seconds == 0 {
            return Some("Enter a positive validity period.".into());
        }
        self.group_request(
            GroupKind::Server,
            0,
            generation,
            Action::TemporaryPassword(TemporaryPasswordAction::Create {
                password,
                description,
                duration: Duration::from_secs(duration_seconds.into()),
                channel: ChannelId(channel_id),
                channel_password: if channel_id == 0 {
                    String::new()
                } else {
                    channel_password
                },
            }),
        )
        .await
        .error
    }

    pub async fn revoke_temporary_server_password(
        &self,
        password: String,
        generation: u64,
    ) -> Option<String> {
        if password.is_empty() {
            return Some("Enter a temporary server password.".into());
        }
        self.group_request(
            GroupKind::Server,
            0,
            generation,
            Action::TemporaryPassword(TemporaryPasswordAction::Revoke(password)),
        )
        .await
        .error
    }

    pub async fn list_permission_directory_groups(
        &self,
        kind: GroupKind,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(kind, 0, generation, Action::DirectoryGroups)
            .await
    }

    pub async fn list_server_group_members(
        &self,
        group: u64,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(
            GroupKind::Server,
            group,
            generation,
            Action::ListServerGroupMembers,
        )
        .await
    }

    pub async fn remove_server_group_member(
        &self,
        group: u64,
        database_id: u64,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(
            GroupKind::Server,
            group,
            generation,
            Action::RemoveServerGroupMember(ClientDbId(database_id)),
        )
        .await
    }

    pub async fn create_group(
        &self,
        kind: GroupKind,
        name: String,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(kind, 0, generation, Action::Create(name))
            .await
    }

    pub async fn rename_group(
        &self,
        kind: GroupKind,
        group: u64,
        name: String,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(kind, group, generation, Action::Rename(name))
            .await
    }

    pub async fn copy_group(
        &self,
        kind: GroupKind,
        group: u64,
        name: String,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(kind, group, generation, Action::Copy(name))
            .await
    }

    pub async fn delete_group(
        &self,
        kind: GroupKind,
        group: u64,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(kind, group, generation, Action::Delete)
            .await
    }

    pub async fn member_permission_overview(
        &self,
        client_id: u16,
        database_id: u64,
        channel: u64,
        generation: u64,
    ) -> PermissionOverviewResponse {
        let mut response = self
            .read_permission_overview(client_id, database_id, channel, generation)
            .await;
        if let Some(data) = response
            .overview
            .as_mut()
            .filter(|data| !data.permissions.is_empty())
        {
            let catalog = self.permission_catalog(generation).await;
            data.resolve(&catalog.definitions);
        }
        if response.overview.is_some() {
            let snapshot = self.snapshot();
            if snapshot.reconnecting || snapshot.audio_generation != generation {
                return PermissionOverviewResponse {
                    error: Some("Connection interrupted".into()),
                    ..Default::default()
                };
            }
            let target_is_present = snapshot
                .rooms
                .iter()
                .find(|room| room.id == channel)
                .is_some_and(|room| {
                    room.member_details.iter().any(|member| {
                        member.client_id == client_id && member.database_id == database_id
                    })
                });
            if !target_is_present {
                return PermissionOverviewResponse {
                    error: Some("Member is no longer available in this channel".into()),
                    ..Default::default()
                };
            }
        }
        response
    }

    pub async fn can_change_priority_speaker(
        &self,
        client_id: u16,
        database_id: u64,
        channel: u64,
        generation: u64,
    ) -> bool {
        let _preflight = self.group_preflight.lock().await;
        self.priority_speaker_permission(client_id, database_id, channel, generation)
            .await
            .is_some()
    }

    pub async fn permission_catalog(&self, generation: u64) -> GroupPermissionResponse {
        let mut response = self
            .group_request(GroupKind::Server, 0, generation, Action::Catalog)
            .await;
        append_grant_definitions(&mut response.definitions);
        response
    }

    pub async fn list_groups(&self, kind: GroupKind, generation: u64) -> GroupPermissionResponse {
        self.group_request(kind, 0, generation, Action::Groups)
            .await
    }

    pub async fn member_group_assignment_options(
        &self,
        kind: GroupKind,
        client_id: u16,
        database_id: u64,
        channel: u64,
        generation: u64,
    ) -> Vec<ListedGroup> {
        let _preflight = self.group_preflight.lock().await;
        self.confirmed_group_assignment_options(kind, client_id, database_id, channel, generation)
            .await
            .unwrap_or_default()
    }

    pub async fn list_assignable_groups(
        &self,
        kind: GroupKind,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(kind, 0, generation, Action::AssignableGroups)
            .await
    }

    pub async fn set_member_server_group(
        &self,
        group: u64,
        client_id: u16,
        database_id: u64,
        member: bool,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(
            GroupKind::Server,
            group,
            generation,
            Action::ServerMembership {
                target: MemberTarget::new(client_id, database_id),
                member,
            },
        )
        .await
    }

    pub async fn set_member_channel_group(
        &self,
        group: u64,
        client_id: u16,
        database_id: u64,
        channel: u64,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(
            GroupKind::Channel,
            group,
            generation,
            Action::ChannelMembership {
                target: MemberTarget::new(client_id, database_id),
                channel: ChannelId(channel),
            },
        )
        .await
    }

    pub async fn list_group_permissions(
        &self,
        kind: GroupKind,
        group: u64,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(kind, group, generation, Action::Read)
            .await
    }

    pub async fn list_server_members(&self, offset: u32, generation: u64) -> ServerMemberPage {
        let response = self
            .permission_request(
                GroupKind::Server,
                0,
                generation,
                Action::ListServerMembers(offset),
            )
            .await;
        ServerMemberPage {
            members: response.server_members,
            next_offset: response.next_member_offset,
            error: response.group.error,
        }
    }

    pub async fn list_direct_permissions(
        &self,
        target: DirectPermissionTarget,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(
            GroupKind::Server,
            0,
            generation,
            Action::DirectPermission(target, DirectPermissionChange::Read),
        )
        .await
    }

    pub async fn set_direct_permission(
        &self,
        target: DirectPermissionTarget,
        permission: GroupPermission,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(
            GroupKind::Server,
            0,
            generation,
            Action::DirectPermission(target, DirectPermissionChange::Set(permission)),
        )
        .await
    }

    pub async fn remove_direct_permission(
        &self,
        target: DirectPermissionTarget,
        permission_id: u32,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(
            GroupKind::Server,
            0,
            generation,
            Action::DirectPermission(target, DirectPermissionChange::Remove(permission_id)),
        )
        .await
    }

    pub async fn set_group_permission(
        &self,
        kind: GroupKind,
        group: u64,
        permission: GroupPermission,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(kind, group, generation, Action::Set(permission))
            .await
    }

    pub async fn remove_group_permission(
        &self,
        kind: GroupKind,
        group: u64,
        permission_id: u32,
        generation: u64,
    ) -> GroupPermissionResponse {
        self.group_request(kind, group, generation, Action::Remove(permission_id))
            .await
    }
}

impl Session {
    async fn read_permission_overview(
        &self,
        client_id: u16,
        database_id: u64,
        channel: u64,
        generation: u64,
    ) -> PermissionOverviewResponse {
        self.read_scoped_permission_overview(client_id, database_id, channel, generation, false).await
    }

    async fn read_scoped_permission_overview(
        &self,
        client_id: u16,
        database_id: u64,
        channel: u64,
        generation: u64,
        allow_self_outside_channel: bool,
    ) -> PermissionOverviewResponse {
        let response = self
            .permission_request(
                GroupKind::Server,
                0,
                generation,
                Action::Overview {
                    target: MemberTarget::new(client_id, database_id),
                    channel: ChannelId(channel),
                    allow_self_outside_channel,
                },
            )
            .await;
        response.overview.unwrap_or(PermissionOverviewResponse {
            error: response.group.error,
            ..Default::default()
        })
    }

    async fn priority_speaker_permission(
        &self,
        client_id: u16,
        database_id: u64,
        channel: u64,
        generation: u64,
    ) -> Option<()> {
        let context = || {
            let snapshot = self.snapshot();
            if snapshot.reconnecting
                || snapshot.audio_generation != generation
                || snapshot.current_channel != Some(channel)
                || database_id == 0
            {
                return None;
            }
            let room = snapshot.rooms.iter().find(|room| room.id == channel)?;
            let actor = room.member_details.iter().find(|member| member.is_self)?;
            let target = room.member_details.iter().find(|member| {
                member.client_id == client_id && member.database_id == database_id
            })?;
            let target_uid = target.uid.clone().filter(|uid| !uid.is_empty())?;
            (actor.database_id != 0).then_some((actor.client_id, actor.database_id, target_uid))
        };

        let (actor_id, actor_database_id, target_uid) = context()?;
        let actor = self
            .read_permission_overview(actor_id, actor_database_id, channel, generation)
            .await
            .overview?;
        let catalog = self.permission_catalog(generation).await;
        if catalog.error.is_some() {
            return None;
        }
        let mut actor = actor;
        actor.resolve(&catalog.definitions);
        let ids = PrioritySpeakerPermissionIds::from_catalog(&catalog.definitions)?;
        if !ids.has_grant(&actor)? {
            return None;
        }

        let mut other_target;
        let target = if client_id == actor_id {
            &actor
        } else {
            other_target = self
                .read_permission_overview(client_id, database_id, channel, generation)
                .await
                .overview?;
            other_target.resolve(&catalog.definitions);
            &other_target
        };
        let channel_permissions = self
            .list_direct_permissions(
                DirectPermissionTarget::Channel {
                    channel_id: channel,
                },
                generation,
            )
            .await;
        if channel_permissions.error.is_some() {
            return None;
        }
        (ids.can_modify(&actor, target, &channel_permissions.permissions)?
            && context() == Some((actor_id, actor_database_id, target_uid)))
        .then_some(())
    }

    async fn confirmed_group_assignment_options(
        &self,
        kind: GroupKind,
        client_id: u16,
        database_id: u64,
        channel: u64,
        generation: u64,
    ) -> Option<Vec<ListedGroup>> {
        let snapshot = self.snapshot();
        let context = GroupAssignmentContext::read(&snapshot, client_id, database_id, channel, generation)?;
        let actor_channel = match kind {
            GroupKind::Server => context.actor_channel,
            GroupKind::Channel => channel,
        };
        let actor = self.read_scoped_permission_overview(
            context.actor_id, context.actor_database_id, actor_channel, generation, true,
        ).await;
        if actor.overview.is_none()
            && (!actor.denied || !matches!(kind, GroupKind::Channel) || channel != context.actor_channel)
        {
            return None;
        }
        let catalog = self.permission_catalog(generation).await;
        if catalog.error.is_some() { return None; }
        let ids = GroupAssignmentPermissionIds::from_catalog(&catalog.definitions)?;
        let (add, remove) = if let Some(mut actor) = actor.overview {
            actor.resolve(&catalog.definitions);
            let mut add = effective_permission_value(&actor, ids.add)?;
            let mut remove = effective_permission_value(&actor, ids.remove)?;
            if matches!(kind, GroupKind::Server) {
                // A room delegation alone is insufficient to advertise virtual-server administration.
                actor.permissions.retain_mut(|permission| {
                    permission.assignments.retain(|assignment| matches!(
                        assignment.source, PermissionSource::ServerGroup { .. } | PermissionSource::Client { .. }
                    ));
                    permission.effective_value = None;
                    !permission.assignments.is_empty()
                });
                actor.resolve(&catalog.definitions);
                add = add.min(effective_permission_value(&actor, ids.add)?);
                remove = remove.min(effective_permission_value(&actor, ids.remove)?);
            }
            (add, remove)
        } else {
            // Stock channel administrators may not read anyone's permission overview.
            // The server pushes their own effective powers for the current channel.
            self.group_power_hints.lock().unwrap().powers(generation, channel, &ids)?
        };
        if add <= 0 && remove <= 0 { return Some(Vec::new()); }
        let response = self.permission_request(kind.clone(), 0, generation, Action::AssignableGroups).await;
        if response.group.error.is_some() { return None; }
        if matches!(kind, GroupKind::Channel) {
            let old = context.channel_group?;
            let (_, needed_remove) = response.assignment_requirements.get(&old)?;
            if !has_group_membership_power(remove, (*needed_remove)?) || add <= 0 {
                return Some(Vec::new());
            }
        }
        let available = response.group.groups.into_iter().filter(|group| {
            let Some(&(needed_add, needed_remove)) = response.assignment_requirements.get(&group.id) else {
                return false;
            };
            match kind {
                GroupKind::Server if context.server_groups.contains(&group.id) => {
                    needed_remove.is_some_and(|needed| has_group_membership_power(remove, needed))
                }
                GroupKind::Channel if context.channel_group == Some(group.id) => false,
                _ => has_group_membership_power(add, needed_add),
            }
        }).collect();
        (GroupAssignmentContext::read(&self.snapshot(), client_id, database_id, channel, generation).as_ref() == Some(&context))
            .then_some(available)
    }

    async fn group_request(
        &self,
        kind: GroupKind,
        group: u64,
        generation: u64,
        action: Action,
    ) -> GroupPermissionResponse {
        self.permission_request(kind, group, generation, action)
            .await
            .group
    }

    async fn permission_request(
        &self,
        kind: GroupKind,
        group: u64,
        generation: u64,
        action: Action,
    ) -> PendingResponse {
        let (reply, received) = oneshot::channel();
        if self
            .group_requests
            .send(Request {
                kind,
                group,
                generation,
                action,
                reply,
            })
            .await
            .is_err()
        {
            return GroupPermissionResponse::failed("Connection closed").into();
        }
        received
            .await
            .unwrap_or_else(|_| GroupPermissionResponse::failed("Connection closed").into())
    }
}

#[derive(Default)]
pub(crate) struct GroupPowerHints {
    scope: Option<(u64, u64)>,
    values: HashMap<u32, i32>,
}

impl GroupPowerHints {
    pub(crate) fn set_scope(&mut self, scope: Option<(u64, u64)>) {
        if self.scope != scope {
            self.scope = scope;
            self.values.clear();
        }
    }

    pub(crate) fn observe(&mut self, id: u32, value: Option<i32>) {
        if self.scope.is_none() { return; }
        if let Some(value) = value {
            self.values.insert(id, value);
        } else {
            self.values.remove(&id);
        }
    }

    fn powers(&self, generation: u64, channel: u64, ids: &GroupAssignmentPermissionIds) -> Option<(i32, i32)> {
        if self.scope != Some((generation, channel)) { return None; }
        Some((*self.values.get(&ids.add)?, *self.values.get(&ids.remove)?))
    }
}

#[derive(PartialEq, Eq)]
struct GroupAssignmentContext {
    actor_id: u16,
    actor_database_id: u64,
    actor_channel: u64,
    actor_server_groups: Vec<u64>,
    actor_channel_group: Option<u64>,
    actor_group_inherited_from: Option<u64>,
    recipient_uid: String,
    server_groups: Vec<u64>,
    channel_group: Option<u64>,
    group_inherited_from: Option<u64>,
}

impl GroupAssignmentContext {
    fn read(
        snapshot: &crate::Snapshot, client_id: u16, database_id: u64, channel: u64, generation: u64,
    ) -> Option<Self> {
        if snapshot.reconnecting || snapshot.audio_generation != generation || database_id == 0 {
            return None;
        }
        let actor_channel = snapshot.current_channel?;
        let actor = snapshot.rooms.iter().find(|room| room.id == actor_channel)?
            .member_details.iter().find(|member| member.is_self && member.database_id != 0)?;
        let recipient = snapshot.rooms.iter().find(|room| room.id == channel)?
            .member_details.iter().find(|member| member.client_id == client_id && member.database_id == database_id)?;
        let recipient_uid = recipient.uid.clone().filter(|uid| !uid.is_empty())?;
        let group_ids = |member: &crate::RoomMember| {
            let mut groups: Vec<_> = member.server_groups.iter().map(|group| group.id).collect();
            groups.sort_unstable();
            groups
        };
        Some(Self {
            actor_id: actor.client_id, actor_database_id: actor.database_id, actor_channel,
            actor_server_groups: group_ids(actor),
            actor_channel_group: actor.channel_group.as_ref().map(|group| group.id),
            actor_group_inherited_from: actor.inherited_channel_group_from,
            recipient_uid, server_groups: group_ids(recipient),
            channel_group: recipient.channel_group.as_ref().map(|group| group.id),
            group_inherited_from: recipient.inherited_channel_group_from,
        })
    }
}

struct GroupAssignmentPermissionIds {
    add: u32,
    remove: u32,
}

impl GroupAssignmentPermissionIds {
    fn from_catalog(catalog: &[PermissionDefinition]) -> Option<Self> {
        Some(Self {
            add: permission_id(catalog, "i_group_member_add_power")?,
            remove: permission_id(catalog, "i_group_member_remove_power")?,
        })
    }
}

fn permission_id(catalog: &[PermissionDefinition], name: &str) -> Option<u32> {
    let mut matches = catalog.iter().filter(|permission| permission.name == name);
    let id = matches.next()?.id;
    (id != 0 && matches.next().is_none()
        && catalog.iter().filter(|permission| permission.id == id).count() == 1)
        .then_some(id)
}

fn effective_permission_value(overview: &PermissionOverview, id: u32) -> Option<i32> {
    // An absent permission in a successful unfiltered overview defaults to zero.
    // A present but unresolved permission has an unknown value.
    overview
        .permissions
        .iter()
        .find(|permission| permission.id == id)
        .map_or(Some(0), |permission| permission.effective_value)
}

fn has_group_membership_power(power: i32, needed: i32) -> bool {
    power > 0 && power >= needed
}

// TS3 permissiondoc.txt describes priority speaker as a tier 5 assignment. The
// server checks both the actor's grant and the target member/channel hierarchy.
struct PrioritySpeakerPermissionIds {
    ignore_grant: u32,
    permission_power: u32,
    priority_speaker_grant: u32,
    client_power: u32,
    needed_client_power: u32,
    channel_power: u32,
    needed_channel_power: u32,
}

impl PrioritySpeakerPermissionIds {
    fn from_catalog(catalog: &[PermissionDefinition]) -> Option<Self> {
        let id = |name| permission_id(catalog, name);
        Some(Self {
            ignore_grant: id("b_permission_modify_power_ignore")?,
            permission_power: id("i_permission_modify_power")?,
            priority_speaker_grant: id("i_needed_modify_power_client_is_priority_speaker")?,
            client_power: id("i_client_permission_modify_power")?,
            needed_client_power: id("i_client_needed_permission_modify_power")?,
            channel_power: id("i_channel_permission_modify_power")?,
            needed_channel_power: id("i_channel_needed_permission_modify_power")?,
        })
    }

    fn has_grant(&self, actor: &PermissionOverview) -> Option<bool> {
        if effective_permission_value(actor, self.ignore_grant)? > 0 {
            return Some(true);
        }
        let grant = effective_permission_value(actor, self.priority_speaker_grant)?;
        Some(grant != 0 && effective_permission_value(actor, self.permission_power)? >= grant)
    }

    fn can_modify(
        &self,
        actor: &PermissionOverview,
        target: &PermissionOverview,
        channel: &[GroupPermission],
    ) -> Option<bool> {
        let mut needed_channel = channel
            .iter()
            .filter(|permission| permission.id == self.needed_channel_power);
        let needed_channel_power = needed_channel
            .next()
            .map_or(0, |permission| permission.value);
        if needed_channel.next().is_some() {
            return None;
        }
        Some(
            effective_permission_value(actor, self.client_power)?
                >= effective_permission_value(target, self.needed_client_power)?
                && effective_permission_value(actor, self.channel_power)? >= needed_channel_power,
        )
    }
}

impl Request {
    fn validate(&self) -> Result<(), &'static str> {
        if !matches!(
            self.action,
            Action::Groups
                | Action::Moderate { .. }
                | Action::Complain { .. }
                | Action::ListComplaints
                | Action::RemoveComplaint { .. }
                | Action::ReadServerProperties
                | Action::EditServerProperties(_)
                | Action::ListBans
                | Action::RemoveBan(_)
                | Action::TemporaryPassword(_)
                | Action::RedeemPrivilegeKey(_)
                | Action::ListPrivilegeKeys
                | Action::RevokePrivilegeKey(_)
                | Action::AssignableGroups
                | Action::DirectoryGroups
                | Action::Catalog
                | Action::Overview { .. }
                | Action::ListServerMembers(_)
                | Action::DirectPermission(..)
                | Action::Create(_)
        ) && self.group == 0
        {
            return Err("Invalid group ID");
        }
        match &self.action {
            Action::DirectPermission(target, change) => {
                use DirectPermissionTarget::*;
                match (target, change) {
                    (Client { database_id: 0 } | ChannelClient { database_id: 0, .. }, _) => {
                        Err("Invalid member ID")
                    }
                    (Channel { channel_id: 0 } | ChannelClient { channel_id: 0, .. }, _) => {
                        Err("Invalid channel ID")
                    }
                    (
                        _,
                        DirectPermissionChange::Set(GroupPermission { id: 0, .. })
                        | DirectPermissionChange::Remove(0),
                    ) => Err("Invalid permission ID"),
                    (_, DirectPermissionChange::Set(p)) if p.negated => {
                        Err("Only server group permissions support Negated")
                    }
                    (Channel { .. } | ChannelClient { .. }, DirectPermissionChange::Set(p))
                        if p.skip =>
                    {
                        Err("Channel permissions do not support Skip")
                    }
                    _ => Ok(()),
                }
            }
            Action::EditServerProperties(patch)
                if patch.name.as_ref().is_some_and(|name| {
                    name.trim().is_empty() || name.chars().any(char::is_control)
                }) =>
            {
                Err("Enter a valid server name.")
            }
            Action::Create(name) | Action::Rename(name) | Action::Copy(name)
                if name.trim().is_empty()
                    || name.chars().any(char::is_control)
                    || name.chars().count() > 30 =>
            {
                Err("Group name must contain 1 to 30 characters")
            }
            Action::RemoveServerGroupMember(ClientDbId(0)) => Err("Invalid member ID"),
            Action::Set(p) if p.id == 0 => Err("Invalid permission ID"),
            Action::RemoveBan(0) => Err("Invalid ban ID"),
            Action::CreatePrivilegeKey { channel, .. }
                if matches!(self.kind, GroupKind::Channel) != (channel.0 != 0) =>
            {
                Err("Invalid channel ID")
            }
            Action::RevokePrivilegeKey(key)
                if key.is_empty() || key.chars().any(|c| c.is_whitespace() || c.is_control()) =>
            {
                Err("Enter a valid privilege key.")
            }
            Action::RemoveComplaint {
                target: ClientDbId(0),
                ..
            }
            | Action::RemoveComplaint {
                reporter: ClientDbId(0),
                ..
            } => Err("Invalid complaint"),
            Action::Remove(0) => Err("Invalid permission ID"),
            Action::Set(p) if matches!(self.kind, GroupKind::Channel) && (p.negated || p.skip) => {
                Err("Channel group permissions do not support Negated or Skip")
            }
            Action::ServerMembership { target, .. }
            | Action::ChannelMembership { target, .. }
            | Action::Overview { target, .. }
                if target.client_id.0 == 0 || target.database_id.0 == 0 =>
            {
                Err("Invalid member ID")
            }
            Action::ChannelMembership {
                channel: ChannelId(0),
                ..
            }
            | Action::Overview {
                channel: ChannelId(0),
                ..
            } => Err("Invalid channel ID"),
            _ => Ok(()),
        }
    }

    fn needs_server_command(&self, con: &Connection) -> Result<bool, String> {
        if !matches!(
            self.action,
            Action::ListServerGroupMembers
                | Action::RemoveServerGroupMember(_)
                | Action::Rename(_)
                | Action::Copy(_)
                | Action::Delete
        ) {
            return Ok(true);
        }
        let book = con.get_state().map_err(|error| error.to_string())?;
        let (regular, default) = match self.kind {
            GroupKind::Server => (
                book.server_groups
                    .get(&ServerGroupId(self.group))
                    .is_some_and(|group| group.group_type == GroupType::Regular),
                self.group == book.server.default_server_group.0,
            ),
            GroupKind::Channel => (
                book.channel_groups
                    .get(&ChannelGroupId(self.group))
                    .is_some_and(|group| group.group_type == GroupType::Regular),
                self.group == book.server.default_channel_group.0
                    || book
                        .server
                        .optional_data
                        .as_ref()
                        .is_some_and(|data| data.default_channel_admin_group.0 == self.group),
            ),
        };
        if default && matches!(self.action, Action::ListServerGroupMembers) {
            // Default server-group membership is implicit, with no explicit roster.
            return Ok(false);
        }
        if !regular {
            return Err("Group is no longer available".into());
        }
        if default
            && matches!(
                self.action,
                Action::Delete | Action::RemoveServerGroupMember(_)
            )
        {
            return Err("The default group cannot be removed or have members removed".into());
        }
        Ok(true)
    }

    fn validate_assignment(&self, con: &Connection) -> Result<(), String> {
        let moderation_target = match &self.action {
            Action::Moderate {
                target,
                channel,
                operation,
            } => Some((
                target,
                matches!(operation, MemberModeration::KickChannel).then_some(*channel),
            )),
            Action::Complain { target, .. } => Some((target, None)),
            _ => None,
        };
        if let Some((target, expected_channel)) = moderation_target {
            let book = con.get_state().map_err(|error| error.to_string())?;
            if target.client_id == book.own_client || target.database_id.0 == 0 {
                return Err("Invalid moderation target".into());
            }
            let client = book
                .clients
                .get(&target.client_id)
                .map(|client| (client.database_id, client.channel, client.client_type));
            return target
                .validate(client, expected_channel)
                .map_err(str::to_owned);
        }
        if let Action::Overview { target, channel, allow_self_outside_channel } = &self.action {
            return target.validate_overview(con, *channel, *allow_self_outside_channel);
        }
        let (target, channel) = match &self.action {
            Action::ServerMembership { target, .. } => (target, None),
            Action::ChannelMembership { target, channel } => (target, Some(*channel)),
            _ => return Ok(()),
        };
        let book = con.get_state().map_err(|e| e.to_string())?;
        let client = book
            .clients
            .get(&target.client_id)
            .map(|client| (client.database_id, client.channel, client.client_type));
        target.validate(client, channel)?;
        let assignable = match self.kind {
            GroupKind::Server => book
                .server_groups
                .get(&ServerGroupId(self.group))
                .is_some_and(|g| {
                    g.group_type == GroupType::Regular && g.id != book.server.default_server_group
                }),
            GroupKind::Channel => book
                .channel_groups
                .get(&ChannelGroupId(self.group))
                .is_some_and(|g| g.group_type == GroupType::Regular),
        };
        if !assignable {
            return Err("Group is no longer available for assignment".into());
        }
        Ok(())
    }

    fn command(&self) -> Result<OutCommand, String> {
        self.validate()?;
        let server_group_id = ServerGroupId(self.group);
        let channel_group = ChannelGroupId(self.group);
        Ok(match (&self.kind, &self.action) {
            (_, Action::ListBans) => OutBanListRequestMessage::new(),
            (_, Action::RemoveBan(id)) => OutBanDelPart { ban_id: *id }.to_packet(),
            (_, Action::ReadServerProperties) => OutServerVariablesRequestMessage::new(),
            (_, Action::EditServerProperties(patch)) => {
                let mut command = OutCommand::new(
                    Direction::C2S,
                    Flags::empty(),
                    PacketType::Command,
                    "serveredit",
                );
                if let Some(name) = &patch.name {
                    command.write_arg("virtualserver_name", name);
                }
                if let Some(welcome) = &patch.welcome_message {
                    command.write_arg("virtualserver_welcomemessage", welcome);
                }
                if let Some(maximum) = patch.max_clients {
                    command.write_arg("virtualserver_maxclients", &maximum);
                }
                command
            }
            (_, Action::ListComplaints) => OutComplainListRequestPart {
                target_client_db_id: None,
            }
            .to_packet(),
            (_, Action::RemoveComplaint { target, reporter }) => OutComplainDelPart {
                target_client_db_id: *target,
                from_client_db_id: *reporter,
            }
            .to_packet(),
            (_, Action::TemporaryPassword(action)) => action.command()?,
            (_, Action::Complain { target, message }) => OutComplainAddPart {
                target_client_db_id: target.database_id,
                message: message.as_str().into(),
            }
            .to_packet(),
            (_, Action::RedeemPrivilegeKey(key)) => OutPrivilegeKeyUsePart {
                token: key.as_str().into(),
            }
            .to_packet(),
            (_, Action::ListPrivilegeKeys) => OutPrivilegeKeyListRequestMessage::new(),
            (
                kind,
                Action::CreatePrivilegeKey {
                    channel,
                    description,
                },
            ) => OutPrivilegeKeyAddRequestPart {
                token_type: match kind {
                    GroupKind::Server => TokenType::ServerGroup,
                    GroupKind::Channel => TokenType::ChannelGroup,
                },
                token_id1: self.group,
                token_id2: *channel,
                token_description: Some(description.as_str().into()),
                token_custom_set: None,
            }
            .to_packet(),
            (_, Action::RevokePrivilegeKey(key)) => OutPrivilegeKeyDeletePart {
                token: key.as_str().into(),
            }
            .to_packet(),
            (
                _,
                Action::Moderate {
                    target, operation, ..
                },
            ) => match operation {
                MemberModeration::BanOneHour => OutBanClientPart {
                    client_id: target.client_id,
                    time: Some(Duration::from_secs(3600).try_into().expect("one hour fits")),
                    ban_reason: None,
                }
                .to_packet(),
                MemberModeration::KickChannel | MemberModeration::KickServer => OutClientKickPart {
                    client_id: target.client_id,
                    reason: if matches!(operation, MemberModeration::KickChannel) {
                        tsproto_types::Reason::KickChannel
                    } else {
                        tsproto_types::Reason::KickServer
                    },
                    reason_message: None,
                }
                .to_packet(),
            },
            (_, Action::Catalog) => OutPermListRequestMessage::new(),
            (_, Action::ListServerMembers(offset)) => OutClientDbListRequestPart {
                offset: Some(*offset),
                limit: Some(MEMBER_PAGE_SIZE),
            }
            .to_packet(),
            (_, Action::DirectPermission(target, change)) => {
                direct_permission_command(target, change)
            }
            (_, Action::Overview { target, channel, .. }) => OutPermOverviewRequestPart {
                channel_id: *channel,
                client_db_id: target.database_id,
                permission_id: Some(Permission(0)),
                permission_name_id: None,
            }
            .to_packet(),
            (
                GroupKind::Server,
                Action::Groups | Action::AssignableGroups | Action::DirectoryGroups,
            ) => OutServerGroupListRequestMessage::new(),
            (
                GroupKind::Channel,
                Action::Groups | Action::AssignableGroups | Action::DirectoryGroups,
            ) => OutChannelGroupListRequestMessage::new(),
            (_, Action::ListServerGroupMembers) => {
                let mut command =
                    OutServerGroupClientListRequestPart { server_group_id }.to_packet();
                command.write_arg("-names", &"");
                command
            }
            (_, Action::RemoveServerGroupMember(client_db_id)) => OutServerGroupDelClientPart {
                server_group_id,
                client_db_id: *client_db_id,
            }
            .to_packet(),
            (GroupKind::Server, Action::Create(name)) => OutServerGroupAddPart {
                name: name.trim().into(),
                group_type: Some(GroupType::Regular),
            }
            .to_packet(),
            (GroupKind::Channel, Action::Create(name)) => OutChannelGroupAddPart {
                name: name.trim().into(),
                group_type: Some(GroupType::Regular),
            }
            .to_packet(),
            (GroupKind::Server, Action::Rename(name)) => OutServerGroupRenamePart {
                server_group_id,
                name: name.trim().into(),
            }
            .to_packet(),
            (GroupKind::Channel, Action::Rename(name)) => OutChannelGroupRenamePart {
                channel_group,
                name: name.trim().into(),
            }
            .to_packet(),
            (GroupKind::Server, Action::Copy(name)) => OutServerGroupCopyPart {
                source_server_group_id: server_group_id,
                target_server_group_id: ServerGroupId(0),
                name: name.trim().into(),
                group_type: GroupType::Regular,
            }
            .to_packet(),
            (GroupKind::Channel, Action::Copy(name)) => OutChannelGroupCopyPart {
                source_channel_group_id: channel_group,
                target_channel_group_id: ChannelGroupId(0),
                name: name.trim().into(),
                group_type: GroupType::Regular,
            }
            .to_packet(),
            (GroupKind::Server, Action::Delete) => OutServerGroupDelPart {
                server_group_id,
                force: false,
            }
            .to_packet(),
            (GroupKind::Channel, Action::Delete) => OutChannelGroupDelPart {
                channel_group,
                force: false,
            }
            .to_packet(),
            (GroupKind::Server, Action::Read) => {
                OutServerGroupPermListRequestPart { server_group_id }.to_packet()
            }
            (GroupKind::Channel, Action::Read) => {
                OutChannelGroupPermListRequestPart { channel_group }.to_packet()
            }
            (GroupKind::Server, Action::Set(p)) => OutServerGroupAddPermPart {
                server_group_id,
                permission_id: Some(Permission(p.id)),
                permission_name_id: None,
                permission_value: p.value,
                permission_negated: p.negated,
                permission_skip: p.skip,
            }
            .to_packet(),
            (GroupKind::Channel, Action::Set(p)) => OutChannelGroupAddPermPart {
                channel_group,
                permission_id: Some(Permission(p.id)),
                permission_name_id: None,
                permission_value: p.value,
            }
            .to_packet(),
            (GroupKind::Server, Action::Remove(id)) => OutServerGroupDelPermPart {
                server_group_id,
                permission_id: Some(Permission(*id)),
                permission_name_id: None,
            }
            .to_packet(),
            (GroupKind::Channel, Action::Remove(id)) => OutChannelGroupDelPermPart {
                channel_group,
                permission_id: Some(Permission(*id)),
                permission_name_id: None,
            }
            .to_packet(),
            (
                _,
                Action::ServerMembership {
                    target,
                    member: true,
                },
            ) => OutServerGroupAddClientPart {
                server_group_id,
                client_db_id: target.database_id,
            }
            .to_packet(),
            (
                _,
                Action::ServerMembership {
                    target,
                    member: false,
                },
            ) => OutServerGroupDelClientPart {
                server_group_id,
                client_db_id: target.database_id,
            }
            .to_packet(),
            (_, Action::ChannelMembership { target, channel }) => OutSetClientChannelGroupPart {
                channel_group,
                channel_id: *channel,
                client_db_id: target.database_id,
            }
            .to_packet(),
        })
    }
}

fn direct_permission_command(
    target: &DirectPermissionTarget,
    change: &DirectPermissionChange,
) -> OutCommand {
    use DirectPermissionChange::*;
    use DirectPermissionTarget::*;
    match (target, change) {
        (Client { database_id }, Read) => OutClientPermListRequestPart {
            client_db_id: ClientDbId(*database_id),
        }
        .to_packet(),
        (Channel { channel_id }, Read) => OutChannelPermListRequestPart {
            channel_id: ChannelId(*channel_id),
        }
        .to_packet(),
        (
            ChannelClient {
                channel_id,
                database_id,
            },
            Read,
        ) => OutChannelClientPermListRequestPart {
            channel_id: ChannelId(*channel_id),
            client_db_id: ClientDbId(*database_id),
        }
        .to_packet(),
        (Client { database_id }, Set(permission)) => OutClientAddPermPart {
            client_db_id: ClientDbId(*database_id),
            permission_id: Some(Permission(permission.id)),
            permission_name_id: None,
            permission_value: permission.value,
            permission_skip: permission.skip,
        }
        .to_packet(),
        (Channel { channel_id }, Set(permission)) => OutChannelAddPermPart {
            channel_id: ChannelId(*channel_id),
            permission_id: Some(Permission(permission.id)),
            permission_name_id: None,
            permission_value: permission.value,
        }
        .to_packet(),
        (
            ChannelClient {
                channel_id,
                database_id,
            },
            Set(permission),
        ) => OutChannelClientAddPermPart {
            channel_id: ChannelId(*channel_id),
            client_db_id: ClientDbId(*database_id),
            permission_id: Some(Permission(permission.id)),
            permission_name_id: None,
            permission_value: permission.value,
        }
        .to_packet(),
        (Client { database_id }, Remove(id)) => OutClientDelPermPart {
            client_db_id: ClientDbId(*database_id),
            permission_id: Some(Permission(*id)),
            permission_name_id: None,
        }
        .to_packet(),
        (Channel { channel_id }, Remove(id)) => OutChannelDelPermPart {
            channel_id: ChannelId(*channel_id),
            permission_id: Some(Permission(*id)),
            permission_name_id: None,
        }
        .to_packet(),
        (
            ChannelClient {
                channel_id,
                database_id,
            },
            Remove(id),
        ) => OutChannelClientDelPermPart {
            channel_id: ChannelId(*channel_id),
            client_db_id: ClientDbId(*database_id),
            permission_id: Some(Permission(*id)),
            permission_name_id: None,
        }
        .to_packet(),
    }
}

pub(crate) struct Pending {
    pub handle: MessageHandle,
    kind: GroupKind,
    group: u64,
    action: Action,
    rows: Vec<GroupPermission>,
    bans: BTreeMap<u32, ServerBan>,
    complaints: Vec<ServerComplaint>,
    temporary_passwords: Vec<TemporaryServerPassword>,
    privilege_keys: Vec<ServerPrivilegeKey>,
    created_privilege_keys: Vec<String>,
    saw_server_variables: bool,
    overview_rows: OverviewRows,
    definitions: Vec<PermissionDefinition>,
    next_permission_id: u32,
    directory_ids: HashSet<u64>,
    members: BTreeMap<u64, Option<String>>,
    server_members: BTreeMap<u64, Option<ServerMemberRecord>>,
    reply: Option<oneshot::Sender<PendingResponse>>,
}

impl Pending {
    pub fn start(
        mut request: Request,
        con: &mut Connection,
        ready: bool,
        generation: u64,
        pending: &mut Option<Self>,
    ) {
        let result = if !ready || request.generation != generation {
            Err("Connection interrupted".into())
        } else if pending.is_some() {
            Err("A permission request is still pending".into())
        } else {
            request.command().and_then(|cmd| {
                request.validate_assignment(con)?;
                if request.needs_server_command(con)? {
                    cmd.send_with_result(con)
                        .map(Some)
                        .map_err(|error| error.to_string())
                } else {
                    Ok(None)
                }
            })
        };
        match result {
            Ok(Some(handle)) => {
                if let Action::RedeemPrivilegeKey(key) | Action::RevokePrivilegeKey(key) =
                    &mut request.action
                {
                    *key = String::new();
                }
                if let Action::TemporaryPassword(action) = &mut request.action {
                    if !matches!(action, TemporaryPasswordAction::List) {
                        *action = TemporaryPasswordAction::AwaitingMutation;
                    }
                }
                *pending = Some(Self {
                    handle,
                    kind: request.kind,
                    group: request.group,
                    action: request.action,
                    rows: Vec::new(),
                    bans: BTreeMap::new(),
                    complaints: Vec::new(),
                    temporary_passwords: Vec::new(),
                    privilege_keys: Vec::new(),
                    created_privilege_keys: Vec::new(),
                    saw_server_variables: false,
                    overview_rows: OverviewRows::default(),
                    definitions: Vec::new(),
                    next_permission_id: 1,
                    directory_ids: HashSet::new(),
                    members: BTreeMap::new(),
                    server_members: BTreeMap::new(),
                    reply: Some(request.reply),
                })
            }
            Ok(None) => {
                let _ = request.reply.send(PendingResponse::default());
            }
            Err(e) => {
                let _ = request
                    .reply
                    .send(GroupPermissionResponse::failed(e).into());
            }
        }
    }

    pub fn waiting(&self) -> bool {
        self.reply.is_some()
    }

    pub fn expire(&mut self) {
        let message = if matches!(self.action, Action::RedeemPrivilegeKey(_)) {
            "The server did not confirm whether the privilege key was used."
        } else if matches!(
            self.action,
            Action::CreatePrivilegeKey { .. } | Action::RevokePrivilegeKey(_)
        ) {
            "The server did not confirm the privilege key change. Refresh before retrying."
        } else if matches!(
            self.action,
            Action::TemporaryPassword(TemporaryPasswordAction::AwaitingMutation)
        ) {
            "The server did not confirm the temporary password change. Refresh before retrying."
        } else if matches!(self.action, Action::EditServerProperties(_)) {
            "The server did not confirm the property changes. Refresh before retrying."
        } else {
            "Permission request timed out"
        };
        self.fail(message);
    }

    pub fn confirmed_channel_deletion(
        &self,
        result: &Result<(), tsclientlib::CommandError>,
    ) -> Option<u64> {
        (result.is_ok()
            && matches!(
                (&self.kind, &self.action),
                (GroupKind::Channel, Action::Delete)
            ))
        .then_some(self.group)
    }

    pub fn fail(&mut self, reason: &str) {
        if let Some(reply) = self.reply.take() {
            let _ = reply.send(GroupPermissionResponse::failed(reason).into());
        }
    }

    fn matches_return_code(&self, code: Option<&str>) -> bool {
        code.is_none_or(|code| code.parse::<u16>() == Ok(self.handle.0))
    }

    pub fn observe(&mut self, message: &InMessage) {
        if !self.waiting() {
            return;
        }
        match (&self.action, message) {
            (Action::ListServerMembers(_), InMessage::ClientDbList(list))
                if self.matches_return_code(list.return_code.as_deref()) =>
            {
                for row in list.iter().filter(|row| row.client_db_id.0 != 0) {
                    let database_id = row.client_db_id.0;
                    // Reserved database rows still occupy a place in the server's pagination.
                    let member = (row.uid.0.len() == 20).then(|| ServerMemberRecord {
                        database_id,
                        name: row.name.clone(),
                        last_connected: row.last_connected.unix_timestamp(),
                    });
                    self.server_members.insert(database_id, member);
                }
            }
            (
                Action::DirectPermission(
                    DirectPermissionTarget::Client { database_id },
                    DirectPermissionChange::Read,
                ),
                InMessage::ClientPermList(list),
            ) if self.matches_return_code(list.return_code.as_deref()) => {
                self.rows.extend(
                    list.iter()
                        .filter(|row| row.client_db_id.0 == *database_id)
                        .filter_map(|row| {
                            Some(GroupPermission {
                                id: row.permission_id?.0,
                                name: row.permission_name_id.clone(),
                                value: row.permission_value,
                                negated: row.permission_negated,
                                skip: row.permission_skip,
                            })
                        }),
                );
            }
            (
                Action::DirectPermission(
                    DirectPermissionTarget::Channel { channel_id },
                    DirectPermissionChange::Read,
                ),
                InMessage::ChannelPermList(list),
            ) if self.matches_return_code(list.return_code.as_deref()) => {
                self.rows.extend(
                    list.iter()
                        .filter(|row| row.channel_id.0 == *channel_id)
                        .map(|row| GroupPermission {
                            id: row.permission_id.0,
                            name: None,
                            value: row.permission_value,
                            negated: row.permission_negated,
                            skip: row.permission_skip,
                        }),
                );
            }
            (
                Action::DirectPermission(
                    DirectPermissionTarget::ChannelClient {
                        channel_id,
                        database_id,
                    },
                    DirectPermissionChange::Read,
                ),
                InMessage::ChannelClientPermList(list),
            ) if self.matches_return_code(list.return_code.as_deref()) => {
                self.rows.extend(
                    list.iter()
                        .filter(|row| {
                            row.channel_id.0 == *channel_id && row.client_db_id.0 == *database_id
                        })
                        .filter_map(|row| {
                            Some(GroupPermission {
                                id: row.permission_id?.0,
                                name: row.permission_name_id.clone(),
                                value: row.permission_value,
                                negated: row.permission_negated,
                                skip: row.permission_skip,
                            })
                        }),
                );
            }
            (Action::ListPrivilegeKeys, InMessage::TokenList(list))
                if self.matches_return_code(list.return_code.as_deref()) =>
            {
                self.privilege_keys
                    .extend(list.iter().map(|row| ServerPrivilegeKey {
                        key: row.token.clone(),
                        kind: match row.token_type {
                            TokenType::ServerGroup => GroupKind::Server,
                            TokenType::ChannelGroup => GroupKind::Channel,
                        },
                        group_id: row.token_id1,
                        channel_id: row.token_id2.0,
                        description: row.token_description.clone(),
                        created_at: row.token_create_time.unix_timestamp(),
                    }));
                return;
            }
            (Action::CreatePrivilegeKey { .. }, InMessage::TokenAdd(add))
                if self.matches_return_code(add.return_code.as_deref()) =>
            {
                self.created_privilege_keys
                    .extend(add.iter().map(|row| row.token.clone()));
                return;
            }
            _ => {}
        }
        if matches!(self.action, Action::ListComplaints) {
            if let InMessage::ComplainList(list) = message {
                if !self.matches_return_code(list.return_code.as_deref()) {
                    return;
                }
                self.complaints
                    .extend(list.iter().map(|row| ServerComplaint {
                        target_database_id: row.target_client_db_id.0,
                        target_name: row.target_name.clone(),
                        reporter_database_id: row.from_client_db_id.0,
                        reporter_name: row.from_name.clone(),
                        reason: row.message.clone(),
                        submitted_at: row.timestamp.unix_timestamp(),
                    }));
            }
            return;
        }
        if matches!(
            self.action,
            Action::TemporaryPassword(TemporaryPasswordAction::List)
        ) {
            if let InMessage::ServerTempPasswordList(list) = message {
                self.temporary_passwords
                    .extend(list.iter().map(|row| TemporaryServerPassword {
                        password: row.password_clear.clone(),
                        description: row.description.clone(),
                        creator: row.nickname.clone(),
                        expires_at: row.end.unix_timestamp(),
                        channel_id: row.target_channel_id.0,
                    }));
            }
            return;
        }
        if matches!(self.action, Action::ListBans) {
            if let InMessage::BanList(list) = message {
                if !self.matches_return_code(list.return_code.as_deref()) {
                    return;
                }
                for row in list.iter() {
                    self.bans.insert(
                        row.ban_id,
                        ServerBan {
                            id: row.ban_id,
                            nickname: row.last_nickname.clone(),
                            ip: row.ip.clone(),
                            name: row.name.clone(),
                            uid: row.uid.to_string(),
                            reason: row.reason.clone(),
                        },
                    );
                }
            }
            return;
        }
        if let Action::Overview { target, channel, .. } = &self.action {
            if let InMessage::PermOverview(list) = message {
                for row in list.iter().filter(|row| {
                    row.client_db_id == target.database_id && row.channel_id == *channel
                }) {
                    self.overview_rows.push(WireAssignment {
                        id: row.permission_id.0,
                        kind: row.permission_type,
                        id1: row.id1,
                        id2: row.id2,
                        value: row.permission_value,
                        negated: row.permission_negated,
                        skip: row.permission_skip,
                    });
                }
            }
            return;
        }
        if matches!(self.action, Action::ListServerGroupMembers) {
            if let InMessage::ServerGroupClientList(list) = message {
                if self.matches_return_code(list.return_code.as_deref()) {
                    let first = list.iter().next();
                    for row in list.iter().filter(|row| {
                        row.server_group_id.0 == self.group && row.client_db_id.0 != 0
                    }) {
                        // Missing names and UIDs inherit the first row in the pinned parser.
                        // A distinct UID lets genuinely same-named members keep their name.
                        let name = row.name.as_ref().filter(|name| {
                            !name.trim().is_empty()
                                && !first.is_some_and(|first| {
                                    row.client_db_id != first.client_db_id
                                        && first.name.as_ref() == Some(*name)
                                        && !row
                                            .uid
                                            .as_ref()
                                            .zip(first.uid.as_ref())
                                            .is_some_and(|(uid, first_uid)| uid != first_uid)
                                })
                        });
                        let member = self.members.entry(row.client_db_id.0).or_default();
                        if member.is_none() {
                            *member = name.cloned();
                        }
                    }
                }
            }
            return;
        }
        if matches!(self.action, Action::Catalog) {
            if let InMessage::PermList(list) = message {
                if self.matches_return_code(list.return_code.as_deref()) {
                    for row in list.iter() {
                        let Some(name) =
                            row.permission_name.as_ref().filter(|name| !name.is_empty())
                        else {
                            continue;
                        };
                        // TS3 sends unnamed group boundaries before the indexed permission rows.
                        let id = row.permission_id.map_or(self.next_permission_id, |id| id.0);
                        self.next_permission_id = id.saturating_add(1);
                        if id > 0 {
                            self.definitions.push(PermissionDefinition {
                                id,
                                name: name.clone(),
                                description: row.permission_description.clone(),
                            });
                        }
                    }
                }
            }
            return;
        }
        if !matches!(self.action, Action::Read) {
            return;
        }
        match (&self.kind, message) {
            (GroupKind::Server, InMessage::ServerGroupPermList(list))
                if self.matches_return_code(list.return_code.as_deref()) =>
            {
                for p in list.iter().filter(|p| p.server_group_id.0 == self.group) {
                    if let Some(id) = p.permission_id {
                        self.rows.push(GroupPermission {
                            id: id.0,
                            name: p.permission_name_id.clone(),
                            value: p.permission_value,
                            negated: p.permission_negated,
                            skip: p.permission_skip,
                        });
                    }
                }
            }
            (GroupKind::Channel, InMessage::ChannelGroupPermList(list))
                if self.matches_return_code(list.return_code.as_deref()) =>
            {
                for p in list.iter().filter(|p| p.channel_group.0 == self.group) {
                    if let Some(id) = p.permission_id {
                        self.rows.push(GroupPermission {
                            id: id.0,
                            name: p.permission_name_id.clone(),
                            value: p.permission_value,
                            negated: p.permission_negated,
                            skip: p.permission_skip,
                        });
                    }
                }
            }
            _ => {}
        }
    }

    pub fn observe_book_events(&mut self, events: &[Event]) {
        if !self.waiting() {
            return;
        }
        if matches!(self.action, Action::AssignableGroups) {
            self.directory_ids.extend(events.iter().filter_map(|event| match (&self.kind, event) {
                (GroupKind::Server, Event::PropertyAdded { id: PropertyId::ServerGroup(group), .. }) => Some(group.0),
                (GroupKind::Channel, Event::PropertyAdded { id: PropertyId::ChannelGroup(group), .. }) => Some(group.0),
                _ => None,
            }));
        }
        if matches!(self.action, Action::ReadServerProperties) {
            // Bookkeeping consumes notifyserverupdated and emits both properties together.
            self.saw_server_variables |= events.iter().any(|event| {
                matches!(
                    event,
                    Event::PropertyChanged {
                        id: PropertyId::ServerMaxClients,
                        ..
                    }
                )
            }) && events.iter().any(|event| {
                matches!(
                    event,
                    Event::PropertyChanged {
                        id: PropertyId::ServerWelcomeMessage,
                        ..
                    }
                )
            });
            return;
        }
        if !matches!(self.action, Action::DirectoryGroups) {
            return;
        }
        // tsclientlib consumes notify{server,channel}grouplist into BookEvents but retains
        // previously known IDs. Record the IDs from this query so deletions are visible.
        for event in events {
            if let Event::PropertyAdded { id, .. } = event {
                match (&self.kind, id) {
                    (GroupKind::Server, PropertyId::ServerGroup(id)) => {
                        self.directory_ids.insert(id.0);
                    }
                    (GroupKind::Channel, PropertyId::ChannelGroup(id)) => {
                        self.directory_ids.insert(id.0);
                    }
                    _ => {}
                }
            }
        }
    }

    pub fn finish(self, con: &Connection, result: Result<(), tsclientlib::CommandError>) {
        let Some(reply) = self.reply else {
            return;
        };
        if let Action::Overview { target, channel, allow_self_outside_channel } = &self.action {
            let mut response = PermissionOverviewResponse::default();
            let accepted = match result {
                Ok(()) => true,
                Err(error)
                    if matches!(
                        error.error,
                        tsclientlib::TsError::PermissionEmptyResult
                            | tsclientlib::TsError::DatabaseEmptyResult
                    ) =>
                {
                    true
                }
                Err(error) => {
                    response.denied = matches!(
                        error.error,
                        tsclientlib::TsError::PermissionsClientInsufficient
                    ) || error.missing_permission.is_some();
                    response.missing_permission =
                        error.missing_permission.map(|permission| permission.0);
                    response.error = Some(error.to_string());
                    false
                }
            };
            if accepted {
                match target.validate_overview(con, *channel, *allow_self_outside_channel) {
                    Ok(()) => {
                        response.overview =
                            Some(self.overview_rows.finish(target.database_id.0, channel.0))
                    }
                    Err(error) => response.error = Some(error),
                }
            }
            let _ = reply.send(PendingResponse {
                overview: Some(response),
                ..Default::default()
            });
            return;
        }
        let mut response = GroupPermissionResponse::default();
        if matches!(self.action, Action::ReadServerProperties) {
            let properties = match result {
                Ok(()) => match (self.saw_server_variables, con.get_state()) {
                    (true, Ok(book)) => Some(ServerProperties {
                        name: book.server.name.clone(),
                        welcome_message: book.server.welcome_message.clone(),
                        max_clients: book.server.max_clients,
                        file_quota: book.server.optional_data.as_ref().map(|data| {
                            ServerFileQuota {
                                downloaded_this_month: data.bytes_downloaded_month,
                                uploaded_this_month: data.bytes_uploaded_month,
                                download_limit_mib: (data.download_quota != u64::MAX)
                                    .then_some(data.download_quota),
                                upload_limit_mib: (data.upload_quota != u64::MAX)
                                    .then_some(data.upload_quota),
                            }
                        }),
                    }),
                    _ => {
                        response.error = Some("The server did not return its properties.".into());
                        None
                    }
                },
                Err(error) => {
                    response.error = Some(moderation_error(error));
                    None
                }
            };
            let _ = reply.send(PendingResponse {
                server_properties: properties,
                group: response,
                ..Default::default()
            });
            return;
        }
        if matches!(
            self.action,
            Action::ListPrivilegeKeys
                | Action::CreatePrivilegeKey { .. }
                | Action::RevokePrivilegeKey(_)
        ) {
            let mut key_response = PendingResponse::default();
            match result {
                Ok(()) => match self.action {
                    Action::ListPrivilegeKeys => {
                        key_response.privilege_keys = self.privilege_keys;
                        key_response
                            .privilege_keys
                            .sort_unstable_by_key(|key| std::cmp::Reverse(key.created_at));
                    }
                    Action::CreatePrivilegeKey { .. } => {
                        let mut keys = self.created_privilege_keys.into_iter();
                        match (keys.next(), keys.next()) {
                            (Some(key), None) if !key.is_empty() => key_response.created_privilege_key = Some(key),
                            _ => response.error = Some("The server did not return the new privilege key. Refresh before retrying.".into()),
                        }
                    }
                    _ => {}
                },
                Err(error)
                    if matches!(self.action, Action::ListPrivilegeKeys)
                        && error.error == tsclientlib::TsError::DatabaseEmptyResult => {}
                Err(error) => response.error = Some(moderation_error(error)),
            }
            key_response.group = response;
            let _ = reply.send(key_response);
            return;
        }
        if matches!(self.action, Action::ListComplaints) {
            let mut complaints = match result {
                Ok(()) => self.complaints,
                Err(error) if error.error == tsclientlib::TsError::DatabaseEmptyResult => {
                    Vec::new()
                }
                Err(error) => {
                    response.error = Some(moderation_error(error));
                    Vec::new()
                }
            };
            complaints.sort_unstable_by_key(|row| std::cmp::Reverse(row.submitted_at));
            let _ = reply.send(PendingResponse {
                complaints,
                group: response,
                ..Default::default()
            });
            return;
        }
        if let Action::TemporaryPassword(action) = &self.action {
            let mut passwords = Vec::new();
            match result {
                Ok(()) => passwords = self.temporary_passwords,
                Err(error)
                    if matches!(action, TemporaryPasswordAction::List)
                        && error.error == tsclientlib::TsError::DatabaseEmptyResult => {}
                Err(error) => response.error = Some(moderation_error(error)),
            }
            passwords.sort_unstable_by_key(|row| row.expires_at);
            let _ = reply.send(PendingResponse {
                temporary_passwords: passwords,
                group: response,
                ..Default::default()
            });
            return;
        }
        if matches!(self.action, Action::RedeemPrivilegeKey(_)) {
            response.error = result.err().map(|error| match error.error {
                tsclientlib::TsError::PrivilegeKeyInvalid => {
                    "This privilege key is invalid or has already been used.".into()
                }
                _ => match error.missing_permission {
                    Some(permission) => format!("{} (#{})", error.error, permission.0),
                    None => error.error.to_string(),
                },
            });
            let _ = reply.send(response.into());
            return;
        }
        if matches!(self.action, Action::ListBans) {
            let bans = match result {
                Ok(()) if self.bans.is_empty() => {
                    response.error = Some("Incomplete server ban list response".into());
                    Vec::new()
                }
                Ok(()) => self.bans.into_values().collect(),
                Err(e) if e.error == tsclientlib::TsError::DatabaseEmptyResult => Vec::new(),
                Err(e) => {
                    response.error = Some(moderation_error(e));
                    Vec::new()
                }
            };
            let _ = reply.send(PendingResponse {
                bans,
                group: response,
                ..Default::default()
            });
            return;
        }
        if let Action::ListServerMembers(offset) = self.action {
            let mut members = Vec::new();
            let mut next_offset = None;
            match result {
                Ok(()) => {
                    if self.server_members.len() >= MEMBER_PAGE_SIZE as usize {
                        next_offset = offset.checked_add(MEMBER_PAGE_SIZE);
                    }
                    members = self.server_members.into_values().flatten().collect();
                }
                Err(error) if error.error == tsclientlib::TsError::DatabaseEmptyResult => {}
                Err(error) => response.error = Some(moderation_error(error)),
            }
            let _ = reply.send(PendingResponse {
                server_members: members,
                next_member_offset: next_offset,
                group: response,
                ..Default::default()
            });
            return;
        }
        if matches!(
            self.action,
            Action::Moderate { .. }
                | Action::Complain { .. }
                | Action::RemoveBan(_)
                | Action::RemoveComplaint { .. }
                | Action::EditServerProperties(_)
        ) {
            response.error = result.err().map(moderation_error);
            let _ = reply.send(response.into());
            return;
        }
        match result {
            Err(e)
                if matches!(
                    self.action,
                    Action::Read
                        | Action::DirectPermission(_, DirectPermissionChange::Read)
                        | Action::Groups
                        | Action::AssignableGroups
                        | Action::DirectoryGroups
                        | Action::ListServerGroupMembers
                ) && matches!(
                    e.error,
                    tsclientlib::TsError::DatabaseEmptyResult
                        | tsclientlib::TsError::PermissionEmptyResult
                ) => {}
            Err(e) => {
                response.error = Some(match e.missing_permission {
                    Some(p) => format!("{} (#{})", e.error, p.0),
                    None => e.to_string(),
                })
            }
            Ok(()) if matches!(self.action, Action::Catalog) => {
                response.definitions = self.definitions
            }
            Ok(()) if matches!(self.action, Action::DirectoryGroups) => match con.get_state() {
                Ok(book) => {
                    let default = match self.kind {
                        GroupKind::Server => book.server.default_server_group.0,
                        GroupKind::Channel => book.server.default_channel_group.0,
                    };
                    response.default_group = (default != 0).then_some(default);
                    response.groups = project_groups(book, self.kind, true, false);
                    response
                        .groups
                        .retain(|group| self.directory_ids.contains(&group.id));
                }
                Err(error) => response.error = Some(error.to_string()),
            },
            Ok(()) if matches!(self.action, Action::ListServerGroupMembers) => {
                match con.get_state() {
                    Ok(book) => {
                        let own_db = book
                            .clients
                            .get(&book.own_client)
                            .map(|client| client.database_id.0);
                        let visible_names: HashMap<_, _> = book
                            .clients
                            .values()
                            .map(|client| (client.database_id.0, client.name.as_str()))
                            .collect();
                        response.members = self
                            .members
                            .into_iter()
                            .map(|(database_id, name)| ServerGroupMember {
                                database_id,
                                name: name
                                    .or_else(|| {
                                        visible_names
                                            .get(&database_id)
                                            .map(|name| (*name).to_owned())
                                    })
                                    .unwrap_or_else(|| format!("#{database_id}")),
                                is_self: own_db == Some(database_id),
                            })
                            .collect();
                    }
                    Err(error) => response.error = Some(error.to_string()),
                }
            }
            Ok(()) if matches!(self.action, Action::Groups | Action::AssignableGroups) => {
                match con.get_state() {
                    Ok(book) => {
                        let assignable_only = matches!(self.action, Action::AssignableGroups);
                        response.groups = listed_groups(book, self.kind.clone(), assignable_only);
                        let assignment_requirements = match self.kind {
                            GroupKind::Server => book.server_groups.values()
                                .filter(|group| self.directory_ids.contains(&group.id.0))
                                .map(|group| (group.id.0, (group.needed_member_add_power, group.needed_member_remove_power)))
                                .collect(),
                            GroupKind::Channel => book.channel_groups.values()
                                .filter(|group| self.directory_ids.contains(&group.id.0))
                                .map(|group| (group.id.0, (group.needed_member_add_power, group.needed_member_remove_power)))
                                .collect(),
                        };
                        let _ = reply.send(PendingResponse {
                            group: response,
                            assignment_requirements,
                            ..Default::default()
                        });
                        return;
                    }
                    Err(e) => response.error = Some(e.to_string()),
                }
            }
            Ok(()) => {
                response.permissions = self.rows;
                response.permissions.sort_by_key(|p| p.id);
            }
        }
        let _ = reply.send(response.into());
    }
}

fn moderation_error(error: tsclientlib::CommandError) -> String {
    if let Some(permission) = error.missing_permission {
        return format!("Server denied permission (#{})", permission.0);
    }
    match error.error {
        tsclientlib::TsError::PermissionsClientInsufficient => "Server denied permission".into(),
        tsclientlib::TsError::BanInvalidId => "Ban rule is no longer available".into(),
        _ => error.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::permissions::EffectivePermission;
    use tsproto_packets::packets::{Direction, InHeader, PacketType};

    fn overview(values: &[(u32, Option<i32>)]) -> PermissionOverview {
        PermissionOverview {
            client_db_id: 1,
            channel_id: 2,
            permissions: values
                .iter()
                .map(|&(id, effective_value)| EffectivePermission {
                    id,
                    name: None,
                    effective_value,
                    assignments: Vec::new(),
                })
                .collect(),
        }
    }

    const PRIORITY_SPEAKER_IDS: PrioritySpeakerPermissionIds = PrioritySpeakerPermissionIds {
        ignore_grant: 1,
        permission_power: 2,
        priority_speaker_grant: 3,
        client_power: 4,
        needed_client_power: 5,
        channel_power: 6,
        needed_channel_power: 7,
    };

    #[test]
    fn priority_speaker_requires_a_nonzero_grant_covered_by_modify_power() {
        let ids = PRIORITY_SPEAKER_IDS;
        let cases = [
            (overview(&[(2, Some(75))]), Some(false)),
            (overview(&[(2, Some(74)), (3, Some(75))]), Some(false)),
            (overview(&[(2, Some(75)), (3, Some(75))]), Some(true)),
            (overview(&[(2, Some(75)), (3, None)]), None),
            (overview(&[(1, Some(1)), (3, None)]), Some(true)),
        ];
        for (actor, expected) in cases {
            assert_eq!(ids.has_grant(&actor), expected);
        }
    }

    #[test]
    fn priority_speaker_checks_member_and_channel_modify_power() {
        let ids = PRIORITY_SPEAKER_IDS;
        let actor = overview(&[(4, Some(25)), (6, Some(50))]);
        let target = overview(&[(5, Some(25))]);
        let channel = |value| {
            [GroupPermission {
                id: 7,
                name: None,
                value,
                negated: false,
                skip: false,
            }]
        };
        assert_eq!(ids.can_modify(&actor, &target, &channel(50)), Some(true));
        assert_eq!(ids.can_modify(&actor, &target, &channel(51)), Some(false));
        assert_eq!(
            ids.can_modify(&actor, &overview(&[(5, Some(26))]), &[]),
            Some(false)
        );
        assert_eq!(ids.can_modify(&actor, &overview(&[(5, None)]), &[]), None);
        assert_eq!(
            ids.can_modify(&overview(&[]), &overview(&[]), &[]),
            Some(true)
        );
    }

    #[test]
    fn server_ban_list_accepts_empty_and_regex_ip_criteria() {
        let mut bytes = [0u8; 11];
        bytes[10] = PacketType::Command as u8;
        let header = InHeader::new(Direction::S2C, &bytes);
        for (wire_ip, expected) in [(r"192\\.0\\.2\\.17", r"192\.0\.2\.17"), ("", "")] {
            let wire = format!(
                "notifybanlist banid=7 ip={wire_ip} name= uid= lastnickname=QA created=1538835372 duration=60 invokercldbid=2 invokername=Admin reason= enforcements=0"
            );
            let InMessage::BanList(list) = InMessage::new(&header, wire.as_bytes()).unwrap() else {
                panic!("expected a ban list");
            };
            let row = list.iter().next().unwrap();
            assert_eq!(row.ban_id, 7);
            assert_eq!(row.ip, expected);
        }
    }

    #[test]
    fn temporary_password_notification_can_omit_the_channel_password() {
        let mut bytes = [0u8; 11];
        bytes[10] = PacketType::Command as u8;
        let header = InHeader::new(Direction::S2C, &bytes);
        let wire = br"notifyservertemppasswordlist nickname=QA uid=serveradmin desc= pw_clear=A\sB start=1539346669 end=1539346711 tcid=0";
        let InMessage::ServerTempPasswordList(rows) = InMessage::new(&header, wire).unwrap() else {
            panic!("expected a temporary password list");
        };
        let row = rows.iter().next().unwrap();
        assert_eq!(row.password_clear, "A B");
        assert_eq!(row.end.unix_timestamp(), 1539346711);
        assert!(row.target_channel_password.is_none());
    }

    fn request(kind: GroupKind, action: Action) -> Request {
        Request {
            kind,
            group: 17,
            generation: 1,
            action,
            reply: oneshot::channel().0,
        }
    }

    fn wire(request: Request) -> String {
        String::from_utf8(request.command().unwrap().0.content().to_vec()).unwrap()
    }

    #[test]
    fn privilege_key_uses_the_native_command_without_a_group_id() {
        let request = Request {
            group: 0,
            ..request(
                GroupKind::Server,
                Action::RedeemPrivilegeKey("QA+/some==".into()),
            )
        };
        assert_eq!(wire(request), r"privilegekeyuse token=QA+\/some==");
    }

    #[test]
    fn group_directory_uses_native_roster_and_non_forced_group_commands() {
        assert_eq!(
            wire(request(GroupKind::Server, Action::DirectoryGroups)),
            "servergrouplist"
        );
        assert_eq!(
            wire(request(GroupKind::Channel, Action::DirectoryGroups)),
            "channelgrouplist"
        );
        assert_eq!(
            wire(request(GroupKind::Server, Action::ListServerGroupMembers)),
            "servergroupclientlist sgid=17 -names"
        );
        assert_eq!(
            wire(request(
                GroupKind::Server,
                Action::RemoveServerGroupMember(ClientDbId(903))
            )),
            "servergroupdelclient sgid=17 cldbid=903"
        );
        assert!(request(
            GroupKind::Server,
            Action::RemoveServerGroupMember(ClientDbId(0))
        )
        .command()
        .is_err());
        for (kind, create, rename, copy, delete) in [
            (
                GroupKind::Server,
                "servergroupadd name=QA\\sGroup type=1",
                "servergrouprename sgid=17 name=QA\\sGroup",
                "servergroupcopy ssgid=17 tsgid=0 name=QA\\sGroup type=1",
                "servergroupdel sgid=17 force=0",
            ),
            (
                GroupKind::Channel,
                "channelgroupadd name=QA\\sGroup type=1",
                "channelgrouprename cgid=17 name=QA\\sGroup",
                "channelgroupcopy scgid=17 tcgid=0 name=QA\\sGroup type=1",
                "channelgroupdel cgid=17 force=0",
            ),
        ] {
            assert_eq!(
                wire(request(kind.clone(), Action::Create(" QA Group ".into()))),
                create
            );
            assert_eq!(
                wire(request(kind.clone(), Action::Rename("QA Group".into()))),
                rename
            );
            assert_eq!(
                wire(request(kind.clone(), Action::Copy("QA Group".into()))),
                copy
            );
            assert_eq!(wire(request(kind, Action::Delete)), delete);
        }
        assert!(request(GroupKind::Server, Action::Create(" ".into()))
            .command()
            .is_err());
        assert!(request(GroupKind::Channel, Action::Rename("字".repeat(31)))
            .command()
            .is_err());
    }

    #[test]
    fn roster_only_collects_the_selected_group_and_matching_reply() {
        let mut bytes = [0u8; 11];
        bytes[10] = PacketType::Command as u8;
        let header = InHeader::new(Direction::S2C, &bytes);
        let (reply, _response) = oneshot::channel();
        let mut pending = Pending {
            handle: MessageHandle(55),
            kind: GroupKind::Server,
            group: 17,
            action: Action::ListServerGroupMembers,
            rows: Vec::new(),
            bans: BTreeMap::new(),
            complaints: Vec::new(),
            temporary_passwords: Vec::new(),
            privilege_keys: Vec::new(),
            created_privilege_keys: Vec::new(),
            saw_server_variables: false,
            overview_rows: OverviewRows::default(),
            definitions: Vec::new(),
            next_permission_id: 1,
            directory_ids: HashSet::new(),
            members: BTreeMap::new(),
            server_members: BTreeMap::new(),
            reply: Some(reply),
        };
        for wire in [
            "notifyservergroupclientlist sgid=21 cldbid=3 client_nickname=Wrong",
            "notifyservergroupclientlist sgid=17 cldbid=3 client_nickname=Old return_code=54",
            concat!(
                "notifyservergroupclientlist sgid=17 cldbid=2 client_nickname=Member\\s2 client_unique_identifier=uA0U7t4PBxdJ5TLnarsOHQh4\\/tY=",
                "|cldbid=9|cldbid=11 client_nickname=Member\\s2 client_unique_identifier=b+P0CqXms5I0C+A66HZ4Sbu\\/PNw=",
                "|cldbid=0 return_code=55",
            ),
        ] {
            pending.observe(&InMessage::new(&header, wire.as_bytes()).unwrap());
        }
        assert_eq!(
            pending.members,
            BTreeMap::from([
                (2, Some("Member 2".into())),
                (9, None),
                (11, Some("Member 2".into()))
            ])
        );
        pending.fail("Permission request timed out");
        pending.observe(
            &InMessage::new(&header, b"notifyservergroupclientlist sgid=17 cldbid=10").unwrap(),
        );
        assert_eq!(pending.members.len(), 3);
    }

    #[test]
    fn only_confirmed_local_channel_group_deletions_change_the_menu() {
        let mut pending = Pending {
            handle: MessageHandle(55),
            kind: GroupKind::Channel,
            group: 17,
            action: Action::Delete,
            rows: Vec::new(),
            bans: BTreeMap::new(),
            complaints: Vec::new(),
            temporary_passwords: Vec::new(),
            privilege_keys: Vec::new(),
            created_privilege_keys: Vec::new(),
            saw_server_variables: false,
            overview_rows: OverviewRows::default(),
            definitions: Vec::new(),
            next_permission_id: 1,
            directory_ids: HashSet::new(),
            members: BTreeMap::new(),
            server_members: BTreeMap::new(),
            reply: None,
        };
        assert_eq!(pending.confirmed_channel_deletion(&Ok(())), Some(17));
        assert_eq!(
            pending.confirmed_channel_deletion(&Err(tsclientlib::CommandError {
                error: tsclientlib::TsError::PermissionsClientInsufficient,
                missing_permission: None,
            })),
            None
        );
        pending.kind = GroupKind::Server;
        assert_eq!(pending.confirmed_channel_deletion(&Ok(())), None);
        pending.kind = GroupKind::Channel;
        pending.action = Action::Rename("New name".into());
        assert_eq!(pending.confirmed_channel_deletion(&Ok(())), None);
    }

    #[test]
    fn member_permissions_use_native_overview_and_match_both_target_ids() {
        let action = || Action::Overview {
            target: MemberTarget::new(7, 902),
            channel: ChannelId(54),
            allow_self_outside_channel: false,
        };
        assert_eq!(
            wire(request(GroupKind::Server, action())),
            "permoverview cid=54 cldbid=902 permid=0"
        );
        let mut bytes = [0u8; 11];
        bytes[10] = PacketType::Command as u8;
        let header = InHeader::new(Direction::S2C, &bytes);
        let mut pending = Pending {
            handle: MessageHandle(55),
            kind: GroupKind::Server,
            group: 0,
            action: action(),
            rows: Vec::new(),
            bans: BTreeMap::new(),
            complaints: Vec::new(),
            temporary_passwords: Vec::new(),
            privilege_keys: Vec::new(),
            created_privilege_keys: Vec::new(),
            saw_server_variables: false,
            overview_rows: OverviewRows::default(),
            definitions: Vec::new(),
            next_permission_id: 1,
            directory_ids: HashSet::new(),
            members: BTreeMap::new(),
            server_members: BTreeMap::new(),
            reply: Some(oneshot::channel().0),
        };
        let wire = concat!(
            "notifypermoverview cldbid=902 cid=54 t=0 id1=6 id2=0 p=41 v=50 n=0 s=0",
            "|t=1 id1=902 id2=0 p=41 v=-1 n=0 s=1",
            "|t=2 id1=54 id2=0 p=41 v=5 n=0 s=0",
            "|t=3 id1=54 id2=9 p=41 v=10 n=0 s=0",
            "|t=4 id1=54 id2=902 p=41 v=0 n=0 s=0",
            "|cldbid=903 t=4 id1=54 id2=903 p=42 v=70 n=0 s=0",
            "|cid=55 t=0 id1=99 id2=0 p=43 v=70 n=0 s=0",
        );
        pending.observe(&InMessage::new(&header, wire.as_bytes()).unwrap());
        pending.fail("Permission request timed out");
        pending.observe(&InMessage::new(&header, wire.as_bytes()).unwrap());
        let mut overview = pending.overview_rows.finish(902, 54);
        overview.resolve(&[]);
        let [permission] = overview.permissions.as_slice() else {
            panic!("unexpected permission rows")
        };
        assert_eq!(permission.id, 41);
        assert_eq!(permission.effective_value, Some(0));
        let [group, client, channel, channel_group, channel_client] =
            permission.assignments.as_slice()
        else {
            panic!("expected five source assignments")
        };
        use super::super::PermissionSource;
        assert!(matches!(
            group.source,
            PermissionSource::ServerGroup { group_id: 6 }
        ));
        assert!(matches!(
            client.source,
            PermissionSource::Client { client_db_id: 902 }
        ));
        assert!(matches!(
            channel.source,
            PermissionSource::Channel { channel_id: 54 }
        ));
        assert!(matches!(
            channel_group.source,
            PermissionSource::ChannelGroup {
                channel_id: 54,
                group_id: 9
            }
        ));
        assert!(matches!(
            channel_client.source,
            PermissionSource::ChannelClient {
                channel_id: 54,
                client_db_id: 902
            }
        ));
        assert!(channel_client.sets_effective_value);
        assert_eq!(
            (client.value, client.negated, client.skip),
            (-1, false, true)
        );
    }

    #[test]
    fn member_assignments_use_native_database_and_channel_ids() {
        assert_eq!(
            wire(request(GroupKind::Server, Action::AssignableGroups)),
            "servergrouplist"
        );
        assert_eq!(
            wire(request(GroupKind::Channel, Action::AssignableGroups)),
            "channelgrouplist"
        );
        for (member, expected) in [
            (true, "servergroupaddclient sgid=17 cldbid=902"),
            (false, "servergroupdelclient sgid=17 cldbid=902"),
        ] {
            assert_eq!(
                wire(request(
                    GroupKind::Server,
                    Action::ServerMembership {
                        target: MemberTarget::new(7, 902),
                        member,
                    }
                )),
                expected
            );
        }
        assert_eq!(
            wire(request(
                GroupKind::Channel,
                Action::ChannelMembership {
                    target: MemberTarget::new(7, 902),
                    channel: ChannelId(54),
                }
            )),
            "setclientchannelgroup cgid=17 cid=54 cldbid=902"
        );
    }

    #[test]
    fn assignments_reject_invalid_or_stale_targets() {
        for (client_id, database_id, channel) in [(0, 902, 54), (7, 0, 54), (7, 902, 0)] {
            assert!(request(
                GroupKind::Channel,
                Action::ChannelMembership {
                    target: MemberTarget::new(client_id, database_id),
                    channel: ChannelId(channel),
                }
            )
            .command()
            .is_err());
        }
        let target = MemberTarget::new(7, 902);
        let visible = Some((ClientDbId(902), ChannelId(54), ClientType::Normal));
        assert_eq!(target.validate(visible, Some(ChannelId(54))), Ok(()));
        assert_eq!(target.validate(visible, None), Ok(()));
        assert_eq!(
            target.validate(visible, Some(ChannelId(55))),
            Err("Member changed channels")
        );
        for stale in [
            None,
            Some((ClientDbId(903), ChannelId(54), ClientType::Normal)),
            Some((
                ClientDbId(902),
                ChannelId(54),
                ClientType::Query { admin: false },
            )),
        ] {
            assert_eq!(
                target.validate(stale, None),
                Err("Member is no longer available")
            );
        }
    }

    #[test]
    fn catalogs_resolve_native_positional_and_explicit_ids() {
        assert_eq!(
            wire(request(GroupKind::Server, Action::Catalog)),
            "permissionlist"
        );
        let mut bytes = [0u8; 11];
        bytes[10] = PacketType::Command as u8;
        let header = InHeader::new(Direction::S2C, &bytes);
        let mut pending = Pending {
            handle: MessageHandle(55),
            kind: GroupKind::Server,
            group: 0,
            action: Action::Catalog,
            rows: Vec::new(),
            bans: BTreeMap::new(),
            complaints: Vec::new(),
            temporary_passwords: Vec::new(),
            privilege_keys: Vec::new(),
            created_privilege_keys: Vec::new(),
            saw_server_variables: false,
            overview_rows: OverviewRows::default(),
            definitions: Vec::new(),
            next_permission_id: 1,
            directory_ids: HashSet::new(),
            members: BTreeMap::new(),
            server_members: BTreeMap::new(),
            reply: Some(oneshot::channel().0),
        };
        let message = InMessage::new(&header, br"notifypermissionlist group_id_end=0|group_id_end=2|permname=b_first permdesc=First\spermission|permname=i_second|permid=40 permname=b_explicit return_code=55").unwrap();
        pending.observe(&message);
        assert_eq!(
            pending
                .definitions
                .iter()
                .map(|p| (p.id, p.name.as_str(), p.description.as_deref()))
                .collect::<Vec<_>>(),
            vec![
                (1, "b_first", Some("First permission")),
                (2, "i_second", None),
                (40, "b_explicit", None)
            ]
        );
    }

    #[test]
    fn writes_use_exact_group_and_only_supported_flags() {
        let mut permission = GroupPermission {
            id: 52,
            name: None,
            value: -3,
            negated: true,
            skip: true,
        };
        assert_eq!(
            wire(request(GroupKind::Server, Action::Set(permission.clone()))),
            "servergroupaddperm sgid=17 permid=52 permvalue=-3 permnegated=1 permskip=1"
        );
        assert!(request(GroupKind::Channel, Action::Set(permission.clone()))
            .command()
            .is_err());
        permission.negated = false;
        permission.skip = false;
        assert_eq!(
            wire(request(GroupKind::Channel, Action::Set(permission))),
            "channelgroupaddperm cgid=17 permid=52 permvalue=-3"
        );
        assert_eq!(
            wire(request(GroupKind::Server, Action::Remove(52))),
            "servergroupdelperm sgid=17 permid=52"
        );
        assert_eq!(
            wire(request(GroupKind::Channel, Action::Remove(52))),
            "channelgroupdelperm cgid=17 permid=52"
        );
        assert!(request(GroupKind::Server, Action::Remove(0))
            .command()
            .is_err());
    }

    #[test]
    fn only_matching_notifications_fill_the_current_query() {
        let mut bytes = [0u8; 11];
        bytes[10] = PacketType::Command as u8;
        let header = InHeader::new(Direction::S2C, &bytes);
        let (reply, mut receiver) = oneshot::channel();
        let mut pending = Pending {
            handle: MessageHandle(55),
            kind: GroupKind::Server,
            group: 17,
            action: Action::Read,
            rows: Vec::new(),
            bans: BTreeMap::new(),
            complaints: Vec::new(),
            temporary_passwords: Vec::new(),
            privilege_keys: Vec::new(),
            created_privilege_keys: Vec::new(),
            saw_server_variables: false,
            overview_rows: OverviewRows::default(),
            definitions: Vec::new(),
            next_permission_id: 1,
            directory_ids: HashSet::new(),
            members: BTreeMap::new(),
            server_members: BTreeMap::new(),
            reply: Some(reply),
        };
        for wire in [
            "notifychannelgrouppermlist cgid=17 permid=1 permvalue=2 permnegated=0 permskip=0",
            "notifyservergrouppermlist sgid=9 permid=1 permvalue=2 permnegated=0 permskip=0",
            "notifyservergrouppermlist sgid=17 permid=1 permvalue=2 permnegated=0 permskip=0 return_code=54",
            "notifyservergrouppermlist sgid=17 permid=24 permvalue=-3 permnegated=1 permskip=0|permid=25 permvalue=50 permnegated=0 permskip=1",
        ] {
            pending.observe(&InMessage::new(&header,wire.as_bytes()).unwrap());
        }
        assert_eq!(
            pending
                .rows
                .iter()
                .map(|p| (p.id, p.value, p.negated, p.skip))
                .collect::<Vec<_>>(),
            vec![(24, -3, true, false), (25, 50, false, true)]
        );
        pending.fail("Permission request timed out");
        assert!(receiver.try_recv().unwrap().group.error.is_some());
        pending.observe(
            &InMessage::new(
                &header,
                b"notifyservergrouppermlist sgid=17 permid=9 permvalue=7 permnegated=0 permskip=0",
            )
            .unwrap(),
        );
        assert_eq!(pending.rows.len(), 2);
    }
}
