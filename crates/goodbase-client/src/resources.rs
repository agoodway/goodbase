//! Handwritten typed resource APIs built on top of [`Client`] and [`AccountClient`].

use std::fmt::Write as _;

use url::form_urlencoded;

use crate::client::{AccountClient, Client};
use crate::error::ApiError;
use crate::generated::{
    AccountSettingsUpdateRequest, CursorPage, DataEnvelope, FileConfirmRequest, FilePresignData,
    FilePresignRequest, FileUrlData, NotificationChannel, NotificationDelivery, NotificationDigest,
    NotificationDigestUpdateRequest, NotificationKind, NotificationPreference,
    NotificationPreferenceUpdateEntry, NotificationPreferencesUpdateRequest, NotificationReadData,
    NotificationReadRequest, UserPreferencesUpdateRequest, operations,
};
use crate::types::{
    Account, AccountSettings, FileRecord, Me, Notification, SocketToken, UserPreferences,
};

pub type AccountSettingsUpdate = AccountSettingsUpdateRequest;
pub type UserPreferencesUpdate = UserPreferencesUpdateRequest;

impl AccountSettingsUpdateRequest {
    pub fn with_time_zone(time_zone: impl Into<String>) -> Self {
        Self {
            time_zone: Some(time_zone.into()),
        }
    }
}

impl UserPreferencesUpdateRequest {
    pub fn with_time_zone(time_zone: Option<impl Into<String>>) -> Self {
        Self {
            time_zone: time_zone.map(Into::into),
        }
    }

    pub fn inherit_account_default() -> Self {
        Self { time_zone: None }
    }
}

/// Query parameters for `GET /api/v1/files`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct FilesListParams {
    pub uploader: Option<String>,
    pub filename: Option<String>,
    pub limit: Option<u32>,
    pub after: Option<String>,
}

impl FilesListParams {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn uploader(mut self, uploader: impl Into<String>) -> Self {
        self.uploader = Some(uploader.into());
        self
    }

    pub fn filename(mut self, filename: impl Into<String>) -> Self {
        self.filename = Some(filename.into());
        self
    }

    pub fn limit(mut self, limit: u32) -> Self {
        self.limit = Some(limit);
        self
    }

    pub fn after(mut self, after: impl Into<String>) -> Self {
        self.after = Some(after.into());
        self
    }

    fn to_query_pairs(&self) -> Vec<(&'static str, String)> {
        let mut pairs = Vec::new();
        if let Some(ref uploader) = self.uploader {
            pairs.push(("uploader", uploader.clone()));
        }
        if let Some(ref filename) = self.filename {
            pairs.push(("filename", filename.clone()));
        }
        if let Some(limit) = self.limit {
            pairs.push(("limit", limit.to_string()));
        }
        if let Some(ref after) = self.after {
            pairs.push(("after", after.clone()));
        }
        pairs
    }
}

/// Query parameters for `GET /api/v1/me/notifications`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct NotificationListParams {
    pub unread: Option<bool>,
    pub kind: Option<String>,
    pub limit: Option<u32>,
    pub after: Option<String>,
}

impl NotificationListParams {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn unread(mut self, unread: bool) -> Self {
        self.unread = Some(unread);
        self
    }

    pub fn kind(mut self, kind: impl Into<String>) -> Self {
        self.kind = Some(kind.into());
        self
    }

    pub fn limit(mut self, limit: u32) -> Self {
        self.limit = Some(limit);
        self
    }

    pub fn after(mut self, after: impl Into<String>) -> Self {
        self.after = Some(after.into());
        self
    }

    fn to_query_pairs(&self) -> Vec<(&'static str, String)> {
        let mut pairs = Vec::new();
        if let Some(unread) = self.unread {
            pairs.push(("unread", unread.to_string()));
        }
        if let Some(ref kind) = self.kind {
            pairs.push(("kind", kind.clone()));
        }
        if let Some(limit) = self.limit {
            pairs.push(("limit", limit.to_string()));
        }
        if let Some(ref after) = self.after {
            pairs.push(("after", after.clone()));
        }
        pairs
    }
}

/// Channel override changes for a single notification kind passed to
/// [`NotificationPreferencesResource::update`].
///
/// - `Some(Some(delivery))` sets an explicit override for that channel.
/// - `Some(None)` resets that channel back to its catalog default.
/// - `None` leaves that channel untouched.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct NotificationPreferenceUpdate {
    pub in_app: Option<Option<NotificationDelivery>>,
    pub email: Option<Option<NotificationDelivery>>,
}

impl NotificationPreferenceUpdate {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn in_app(mut self, delivery: Option<NotificationDelivery>) -> Self {
        self.in_app = Some(delivery);
        self
    }

    pub fn email(mut self, delivery: Option<NotificationDelivery>) -> Self {
        self.email = Some(delivery);
        self
    }
}

/// User-scoped accounts resource (`GET /api/v1/accounts`).
#[derive(Debug, Clone, Copy)]
pub struct AccountsResource<'a> {
    client: &'a Client,
}

impl<'a> AccountsResource<'a> {
    pub(crate) fn new(client: &'a Client) -> Self {
        Self { client }
    }

    pub async fn list(&self) -> Result<Vec<Account>, ApiError> {
        let envelope: DataEnvelope<Vec<Account>> =
            self.client.get_json(operations::ACCOUNTS_LIST.path).await?;
        Ok(envelope.data)
    }
}

/// User-scoped WebSocket handshake token resource (`POST /api/v1/socket_token`).
#[derive(Debug, Clone, Copy)]
pub struct SocketTokenResource<'a> {
    client: &'a Client,
}

impl<'a> SocketTokenResource<'a> {
    pub(crate) fn new(client: &'a Client) -> Self {
        Self { client }
    }

    pub async fn create(&self) -> Result<SocketToken, ApiError> {
        let envelope: DataEnvelope<SocketToken> = self
            .client
            .post_empty_json(operations::SOCKET_TOKEN_CREATE.path)
            .await?;
        Ok(envelope.data)
    }
}

/// Account-scoped identity resource (`GET /api/v1/me`).
#[derive(Debug, Clone, Copy)]
pub struct MeResource<'a> {
    account: &'a AccountClient,
}

impl<'a> MeResource<'a> {
    pub(crate) fn new(account: &'a AccountClient) -> Self {
        Self { account }
    }

    pub async fn show(&self) -> Result<Me, ApiError> {
        let envelope: DataEnvelope<Me> = self.account.get_json(operations::ME_SHOW.path).await?;
        Ok(envelope.data)
    }
}

/// Account-scoped files resource (`/api/v1/files`).
#[derive(Debug, Clone, Copy)]
pub struct FilesResource<'a> {
    account: &'a AccountClient,
}

impl<'a> FilesResource<'a> {
    pub(crate) fn new(account: &'a AccountClient) -> Self {
        Self { account }
    }

    pub async fn list(&self) -> Result<Vec<FileRecord>, ApiError> {
        Ok(self.list_page(&FilesListParams::default()).await?.data)
    }

    pub async fn list_page(
        &self,
        params: &FilesListParams,
    ) -> Result<CursorPage<FileRecord>, ApiError> {
        let path = append_query(operations::FILES_LIST.path, &params.to_query_pairs());
        self.account.get_json(&path).await
    }

    pub async fn get(&self, id: &str) -> Result<FileRecord, ApiError> {
        let path = format!("/api/v1/files/{}", encode_path_segment(id));
        let envelope: DataEnvelope<FileRecord> = self.account.get_json(&path).await?;
        Ok(envelope.data)
    }

    pub async fn delete(&self, id: &str) -> Result<(), ApiError> {
        let path = format!("/api/v1/files/{}", encode_path_segment(id));
        self.account.delete(&path).await
    }

    pub async fn download_url(
        &self,
        id: &str,
        disposition: Option<&str>,
        version: Option<&str>,
    ) -> Result<FileUrlData, ApiError> {
        let mut pairs = Vec::new();
        if let Some(disposition) = disposition {
            pairs.push(("disposition", disposition.to_string()));
        }
        if let Some(version) = version {
            pairs.push(("version", version.to_string()));
        }
        let base = format!("/api/v1/files/{}/url", encode_path_segment(id));
        let path = append_query(&base, &pairs);
        let envelope: DataEnvelope<FileUrlData> = self.account.get_json(&path).await?;
        Ok(envelope.data)
    }

    pub async fn presign(&self, input: &FilePresignRequest) -> Result<FilePresignData, ApiError> {
        let envelope: DataEnvelope<FilePresignData> = self
            .account
            .post_json(operations::FILES_PRESIGN.path, input)
            .await?;
        Ok(envelope.data)
    }

    pub async fn confirm(
        &self,
        id: &str,
        input: &FileConfirmRequest,
    ) -> Result<FileRecord, ApiError> {
        let path = format!("/api/v1/files/{}/confirm", encode_path_segment(id));
        let envelope: DataEnvelope<FileRecord> = self.account.post_json(&path, input).await?;
        Ok(envelope.data)
    }
}

/// Account-scoped notifications resource (`/api/v1/me/notifications`).
#[derive(Debug, Clone, Copy)]
pub struct NotificationsResource<'a> {
    account: &'a AccountClient,
}

impl<'a> NotificationsResource<'a> {
    pub(crate) fn new(account: &'a AccountClient) -> Self {
        Self { account }
    }

    pub async fn list(
        &self,
        params: NotificationListParams,
    ) -> Result<Vec<Notification>, ApiError> {
        Ok(self.list_page(params).await?.data)
    }

    pub async fn list_page(
        &self,
        params: NotificationListParams,
    ) -> Result<CursorPage<Notification>, ApiError> {
        let path = append_query(
            operations::NOTIFICATIONS_LIST.path,
            &params.to_query_pairs(),
        );
        self.account.get_json(&path).await
    }

    pub async fn unread(&self) -> Result<Vec<Notification>, ApiError> {
        self.list(NotificationListParams::new().unread(true)).await
    }

    pub async fn mark_read<I, S>(&self, ids: I) -> Result<u64, ApiError>
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        let body = NotificationReadRequest::ids(ids.into_iter().map(Into::into).collect());
        let envelope: DataEnvelope<NotificationReadData> = self
            .account
            .post_json(operations::NOTIFICATIONS_READ.path, &body)
            .await?;
        Ok(envelope.data.read_count)
    }

    pub async fn mark_all_read(&self) -> Result<u64, ApiError> {
        let body = NotificationReadRequest::all();
        let envelope: DataEnvelope<NotificationReadData> = self
            .account
            .post_json(operations::NOTIFICATIONS_READ.path, &body)
            .await?;
        Ok(envelope.data.read_count)
    }
}

/// Account-scoped notification preferences resource (`/api/v1/me/notification-preferences`).
#[derive(Debug, Clone, Copy)]
pub struct NotificationPreferencesResource<'a> {
    account: &'a AccountClient,
}

impl<'a> NotificationPreferencesResource<'a> {
    pub(crate) fn new(account: &'a AccountClient) -> Self {
        Self { account }
    }

    pub async fn list(&self) -> Result<Vec<NotificationPreference>, ApiError> {
        let envelope: DataEnvelope<Vec<NotificationPreference>> = self
            .account
            .get_json(operations::NOTIFICATION_PREFERENCES_SHOW.path)
            .await?;
        Ok(envelope.data)
    }

    pub async fn update(
        &self,
        kind: &str,
        input: NotificationPreferenceUpdate,
    ) -> Result<Vec<NotificationPreference>, ApiError> {
        let mut entries = Vec::new();
        if let Some(delivery) = input.in_app {
            entries.push(NotificationPreferenceUpdateEntry {
                kind: kind.to_string(),
                channel: NotificationChannel::InApp,
                delivery,
            });
        }
        if let Some(delivery) = input.email {
            entries.push(NotificationPreferenceUpdateEntry {
                kind: kind.to_string(),
                channel: NotificationChannel::Email,
                delivery,
            });
        }
        if entries.is_empty() {
            return Err(ApiError::InvalidConfig(
                "at least one notification channel update is required".to_string(),
            ));
        }
        self.update_entries(entries).await
    }

    pub async fn update_entries(
        &self,
        entries: Vec<NotificationPreferenceUpdateEntry>,
    ) -> Result<Vec<NotificationPreference>, ApiError> {
        let body = NotificationPreferencesUpdateRequest { entries };
        let envelope: DataEnvelope<Vec<NotificationPreference>> = self
            .account
            .patch_json(operations::NOTIFICATION_PREFERENCES_UPDATE.path, &body)
            .await?;
        Ok(envelope.data)
    }
}

/// Account-scoped notification digest schedule resource (`/api/v1/me/notification-digest`).
#[derive(Debug, Clone, Copy)]
pub struct NotificationDigestResource<'a> {
    account: &'a AccountClient,
}

impl<'a> NotificationDigestResource<'a> {
    pub(crate) fn new(account: &'a AccountClient) -> Self {
        Self { account }
    }

    pub async fn show(&self) -> Result<NotificationDigest, ApiError> {
        let envelope: DataEnvelope<NotificationDigest> = self
            .account
            .get_json(operations::NOTIFICATION_DIGEST_SHOW.path)
            .await?;
        Ok(envelope.data)
    }

    pub async fn update(
        &self,
        input: &NotificationDigestUpdateRequest,
    ) -> Result<NotificationDigest, ApiError> {
        let envelope: DataEnvelope<NotificationDigest> = self
            .account
            .patch_json(operations::NOTIFICATION_DIGEST_UPDATE.path, input)
            .await?;
        Ok(envelope.data)
    }
}

/// Account-scoped notification kind catalog resource (`/api/v1/notification-kinds`).
#[derive(Debug, Clone, Copy)]
pub struct NotificationKindsResource<'a> {
    account: &'a AccountClient,
}

impl<'a> NotificationKindsResource<'a> {
    pub(crate) fn new(account: &'a AccountClient) -> Self {
        Self { account }
    }

    pub async fn list(&self) -> Result<Vec<NotificationKind>, ApiError> {
        let envelope: DataEnvelope<Vec<NotificationKind>> = self
            .account
            .get_json(operations::NOTIFICATION_KINDS_LIST.path)
            .await?;
        Ok(envelope.data)
    }
}

/// Account-scoped account settings resource (`/api/v1/account/settings`).
#[derive(Debug, Clone, Copy)]
pub struct AccountSettingsResource<'a> {
    account: &'a AccountClient,
}

impl<'a> AccountSettingsResource<'a> {
    pub(crate) fn new(account: &'a AccountClient) -> Self {
        Self { account }
    }

    pub async fn show(&self) -> Result<AccountSettings, ApiError> {
        let envelope: DataEnvelope<AccountSettings> = self
            .account
            .get_json(operations::ACCOUNT_SETTINGS_SHOW.path)
            .await?;
        Ok(envelope.data)
    }

    pub async fn update(&self, input: AccountSettingsUpdate) -> Result<AccountSettings, ApiError> {
        let envelope: DataEnvelope<AccountSettings> = self
            .account
            .patch_json(operations::ACCOUNT_SETTINGS_UPDATE.path, &input)
            .await?;
        Ok(envelope.data)
    }
}

/// Account-scoped personal preferences resource (`/api/v1/me/preferences`).
#[derive(Debug, Clone, Copy)]
pub struct PreferencesResource<'a> {
    account: &'a AccountClient,
}

impl<'a> PreferencesResource<'a> {
    pub(crate) fn new(account: &'a AccountClient) -> Self {
        Self { account }
    }

    pub async fn show(&self) -> Result<UserPreferences, ApiError> {
        let envelope: DataEnvelope<UserPreferences> = self
            .account
            .get_json(operations::PREFERENCES_SHOW.path)
            .await?;
        Ok(envelope.data)
    }

    pub async fn update(&self, input: UserPreferencesUpdate) -> Result<UserPreferences, ApiError> {
        let envelope: DataEnvelope<UserPreferences> = self
            .account
            .patch_json(operations::PREFERENCES_UPDATE.path, &input)
            .await?;
        Ok(envelope.data)
    }
}

fn append_query(base: &str, pairs: &[(&str, String)]) -> String {
    if pairs.is_empty() {
        return base.to_string();
    }

    let mut serializer = form_urlencoded::Serializer::new(String::new());
    for (key, value) in pairs {
        serializer.append_pair(key, value);
    }
    let query = serializer.finish();
    format!("{base}?{query}")
}

fn encode_path_segment(segment: &str) -> String {
    let mut encoded = String::with_capacity(segment.len());
    for byte in segment.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
            encoded.push(byte as char);
        } else {
            let _ = write!(encoded, "%{byte:02X}");
        }
    }
    encoded
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use serde_json::{Value, json};

    use crate::ACCOUNT_HEADER;
    use crate::generated::{NotificationDigestCadence, NotificationPreferenceSource};
    use crate::transport::{HttpMethod, HttpResponse, StubTransport};

    use super::*;

    fn test_client(stub: &Arc<StubTransport>) -> Client {
        Client::new("https://api.example.com", stub.clone()).with_static_token("tok_test")
    }

    #[tokio::test]
    async fn user_scoped_resources_omit_account_header() {
        let stub = Arc::new(
            StubTransport::new()
                .with_json(
                    HttpMethod::Get,
                    "/api/v1/accounts",
                    json!({
                        "data": [
                            {
                                "id": "acc_1",
                                "name": "Acme",
                                "slug": "acme",
                                "time_zone": "UTC",
                                "owner": true
                            }
                        ]
                    }),
                )
                .with_json(
                    HttpMethod::Post,
                    "/api/v1/socket_token",
                    json!({
                        "data": {
                            "token": "signed_ws_token",
                            "expires_in": 60
                        }
                    }),
                ),
        );

        let client = test_client(&stub);

        let accounts = client.accounts().list().await.expect("list accounts");
        assert_eq!(accounts.len(), 1);
        assert_eq!(accounts[0].slug, "acme");
        assert!(accounts[0].owner);

        let socket = client
            .socket_token()
            .create()
            .await
            .expect("create socket token");
        assert_eq!(socket.token, "signed_ws_token");

        for req in stub.requests() {
            assert!(
                !req.headers
                    .iter()
                    .any(|(k, _)| k.eq_ignore_ascii_case(ACCOUNT_HEADER)),
                "user-scoped endpoint `{}` must not send {ACCOUNT_HEADER}",
                req.path
            );
        }
    }

    #[tokio::test]
    async fn me_show_reads_the_user_and_credential_and_sends_account_header() {
        let stub = Arc::new(StubTransport::new().with_json(
            HttpMethod::Get,
            "/api/v1/me",
            json!({
                "data": {
                    "principal_kind": "user",
                    "service_account": null,
                    "user": {
                        "id": "usr_1",
                        "email": "ada@example.com",
                        "time_zone": "America/New_York"
                    },
                    "account": {
                        "id": "acc_1",
                        "name": "Acme",
                        "slug": "acme",
                        "time_zone": "UTC"
                    },
                    "credential": {
                        "kind": "human_oauth",
                        "id": "grt_1",
                        "grant_id": "grt_1",
                        "name": "Goodbase Desktop",
                        "scopes": ["api:read", "api:write"],
                        "expires_at": "2026-12-15T00:00:00Z"
                    },
                    "owner": true,
                    "permissions": ["account:manage"]
                }
            }),
        ));

        let account = test_client(&stub).for_account("acme");
        let me = account.me().show().await.expect("show me");
        assert_eq!(me.principal_kind, "user");
        assert_eq!(me.user.expect("user").email, "ada@example.com");
        assert!(me.service_account.is_none());
        assert_eq!(me.account.slug, "acme");
        assert!(me.owner);
        assert_eq!(me.permissions, vec!["account:manage"]);
        assert_eq!(me.credential.kind, "human_oauth");
        assert_eq!(me.credential.grant_id.as_deref(), Some("grt_1"));
        assert_eq!(me.credential.scopes, vec!["api:read", "api:write"]);

        let reqs = stub.requests();
        assert_eq!(reqs.len(), 1);
        assert!(
            reqs[0]
                .headers
                .iter()
                .any(|(k, v)| k == ACCOUNT_HEADER && v == "acme")
        );
    }

    #[tokio::test]
    async fn service_account_me_has_no_user_and_sends_no_account_header() {
        let stub = Arc::new(StubTransport::new().with_json(
            HttpMethod::Get,
            "/api/v1/me",
            json!({
                "data": {
                    "principal_kind": "service_account",
                    "user": null,
                    "service_account": { "id": "sa_1", "name": "Export" },
                    "credential": {
                        "kind": "api_key",
                        "id": "crd_1",
                        "grant_id": null,
                        "name": "CI",
                        "scopes": ["api:read"],
                        "expires_at": "2027-03-19T04:00:00.000000Z"
                    },
                    "account": {
                        "id": "acc_1",
                        "name": "Acme",
                        "slug": "acme",
                        "time_zone": "UTC"
                    },
                    "owner": false,
                    "permissions": ["files:view"]
                }
            }),
        ));

        let account = test_client(&stub).for_bound_account();
        let me = account.me().show().await.expect("show me");
        assert_eq!(me.principal_kind, "service_account");
        assert!(me.user.is_none());
        assert_eq!(me.service_account.expect("service account").name, "Export");
        assert_eq!(me.credential.kind, "api_key");
        assert!(me.credential.grant_id.is_none());
        assert!(!me.owner);
        assert_eq!(me.account.slug, "acme");

        let reqs = stub.requests();
        assert_eq!(reqs.len(), 1);
        assert!(
            !reqs[0]
                .headers
                .iter()
                .any(|(name, _)| name.eq_ignore_ascii_case(ACCOUNT_HEADER))
        );
    }

    #[tokio::test]
    async fn files_resource_list_get_delete_url_presign_confirm() {
        let file_json = json!({
            "id": "fil_1",
            "uploader": "general",
            "status": "ready",
            "storage_provider": "local",
            "filename": "report.pdf",
            "content_type": "application/pdf",
            "byte_size": 2048,
            "visibility": "private",
            "variants": {},
            "metadata": {},
            "inserted_at": "2026-12-14T10:00:00Z"
        });

        let stub = Arc::new(
            StubTransport::new()
                .with_json(
                    HttpMethod::Get,
                    "/api/v1/files",
                    json!({ "data": [file_json], "next_after": null }),
                )
                .with_json(
                    HttpMethod::Get,
                    "/api/v1/files/fil_1",
                    json!({ "data": file_json }),
                )
                .with_response(
                    HttpMethod::Delete,
                    "/api/v1/files/fil_1",
                    HttpResponse::empty(204),
                )
                .with_json(
                    HttpMethod::Get,
                    "/api/v1/files/fil_1/url?disposition=attachment&version=original",
                    json!({
                        "data": {
                            "url": "https://cdn.example.com/signed",
                            "expires_in": 300,
                            "disposition": "attachment"
                        }
                    }),
                )
                .with_response(
                    HttpMethod::Post,
                    "/api/v1/files/presign",
                    HttpResponse::json(
                        201,
                        json!({
                            "data": {
                                "file": file_json,
                                "upload": {
                                    "method": "PUT",
                                    "url": "https://s3.example.com/upload",
                                    "headers": { "content-type": "application/pdf" },
                                    "expires_in": 600
                                }
                            }
                        }),
                    ),
                )
                .with_json(
                    HttpMethod::Post,
                    "/api/v1/files/fil_1/confirm",
                    json!({ "data": file_json }),
                ),
        );

        let account = test_client(&stub).for_account("acme");

        let files = account.files().list().await.expect("list files");
        assert_eq!(files.len(), 1);
        assert_eq!(files[0].filename, "report.pdf");

        let fetched = account.files().get("fil_1").await.expect("get file");
        assert_eq!(fetched.id, "fil_1");

        account.files().delete("fil_1").await.expect("delete file");

        let url = account
            .files()
            .download_url("fil_1", Some("attachment"), Some("original"))
            .await
            .expect("download url");
        assert_eq!(url.url, "https://cdn.example.com/signed");

        let presigned = account
            .files()
            .presign(&FilePresignRequest {
                filename: "report.pdf".to_string(),
                content_type: "application/pdf".to_string(),
                byte_size: 2048,
                uploader: None,
                metadata: None,
            })
            .await
            .expect("presign");
        assert_eq!(presigned.upload.method, "PUT");

        let confirmed = account
            .files()
            .confirm("fil_1", &FileConfirmRequest::default())
            .await
            .expect("confirm");
        assert_eq!(confirmed.id, "fil_1");
    }

    #[tokio::test]
    async fn notifications_resource_list_unread_and_mark_read() {
        let notif_json = json!({
            "id": "ntf_1",
            "kind": "members:added",
            "kind_label": "Member added",
            "title": "New teammate",
            "body": "Ada joined Acme",
            "path": "https://app.example.com/members",
            "subject": { "type": "user", "id": "usr_2" },
            "read_at": null,
            "inserted_at": "2026-12-14T11:00:00Z"
        });

        let stub = Arc::new(
            StubTransport::new()
                .with_json(
                    HttpMethod::Get,
                    "/api/v1/me/notifications?kind=members%3Aadded&limit=25",
                    json!({ "data": [notif_json], "next_after": "ntf_1" }),
                )
                .with_json(
                    HttpMethod::Get,
                    "/api/v1/me/notifications?unread=true",
                    json!({ "data": [notif_json], "next_after": null }),
                )
                .with_json(
                    HttpMethod::Post,
                    "/api/v1/me/notifications/read",
                    json!({ "data": { "read_count": 2 } }),
                ),
        );

        let account = test_client(&stub).for_account("acme");

        let page = account
            .notifications()
            .list_page(
                NotificationListParams::new()
                    .kind("members:added")
                    .limit(25),
            )
            .await
            .expect("list notifications");
        assert_eq!(page.data.len(), 1);
        assert_eq!(page.next_after.as_deref(), Some("ntf_1"));

        let unread = account
            .notifications()
            .unread()
            .await
            .expect("unread notifications");
        assert_eq!(unread.len(), 1);
        assert_eq!(unread[0].id, "ntf_1");

        let marked = account
            .notifications()
            .mark_read(["ntf_1", "ntf_2"])
            .await
            .expect("mark read");
        assert_eq!(marked, 2);

        let marked_all = account
            .notifications()
            .mark_all_read()
            .await
            .expect("mark all read");
        assert_eq!(marked_all, 2);

        let reqs = stub.requests();
        let ids_body: Value = serde_json::from_slice(reqs[2].body.as_ref().unwrap()).unwrap();
        assert_eq!(ids_body, json!({ "ids": ["ntf_1", "ntf_2"] }));

        let all_body: Value = serde_json::from_slice(reqs[3].body.as_ref().unwrap()).unwrap();
        assert_eq!(all_body, json!({ "all": true }));
    }

    #[tokio::test]
    async fn notification_preferences_digest_kinds_settings_and_user_preferences() {
        let pref_json = json!({
            "kind": "members:added",
            "allowed": true,
            "in_app": { "delivery": "immediate", "source": "default" },
            "email": { "delivery": "off", "source": "override" }
        });

        let digest_json = json!({
            "cadence": "daily",
            "weekday": 1,
            "send_time": "09:00",
            "time_zone": "UTC",
            "enabled": true,
            "next_send_at": "2026-12-15T09:00:00Z",
            "active": true
        });

        let kind_json = json!({
            "name": "members:added",
            "label": "Member added",
            "description": "When someone joins",
            "source": "account",
            "permission": null,
            "defaults": { "in_app": "immediate", "email": "digest" },
            "allowed": true
        });

        let stub = Arc::new(
            StubTransport::new()
                .with_json(
                    HttpMethod::Get,
                    "/api/v1/me/notification-preferences",
                    json!({ "data": [pref_json] }),
                )
                .with_json(
                    HttpMethod::Patch,
                    "/api/v1/me/notification-preferences",
                    json!({ "data": [pref_json] }),
                )
                .with_json(
                    HttpMethod::Get,
                    "/api/v1/me/notification-digest",
                    json!({ "data": digest_json }),
                )
                .with_json(
                    HttpMethod::Patch,
                    "/api/v1/me/notification-digest",
                    json!({ "data": digest_json }),
                )
                .with_json(
                    HttpMethod::Get,
                    "/api/v1/notification-kinds",
                    json!({ "data": [kind_json] }),
                )
                .with_json(
                    HttpMethod::Get,
                    "/api/v1/account/settings",
                    json!({ "data": { "time_zone": "UTC" } }),
                )
                .with_json(
                    HttpMethod::Patch,
                    "/api/v1/account/settings",
                    json!({ "data": { "time_zone": "America/Chicago" } }),
                )
                .with_json(
                    HttpMethod::Get,
                    "/api/v1/me/preferences",
                    json!({
                        "data": {
                            "time_zone": null,
                            "effective_time_zone": "America/Chicago"
                        }
                    }),
                )
                .with_json(
                    HttpMethod::Patch,
                    "/api/v1/me/preferences",
                    json!({
                        "data": {
                            "time_zone": "Europe/London",
                            "effective_time_zone": "Europe/London"
                        }
                    }),
                ),
        );

        let account = test_client(&stub).for_account("acme");

        let prefs = account
            .notification_preferences()
            .list()
            .await
            .expect("list notification preferences");
        assert_eq!(prefs.len(), 1);
        assert_eq!(
            prefs[0].email.source,
            NotificationPreferenceSource::Override
        );

        let updated_prefs = account
            .notification_preferences()
            .update(
                "members:added",
                NotificationPreferenceUpdate::new()
                    .email(Some(NotificationDelivery::Off))
                    .in_app(None),
            )
            .await
            .expect("update notification preference");
        assert_eq!(updated_prefs.len(), 1);

        let digest = account
            .notification_digest()
            .show()
            .await
            .expect("show digest");
        assert_eq!(digest.cadence, NotificationDigestCadence::Daily);

        let updated_digest = account
            .notification_digest()
            .update(&NotificationDigestUpdateRequest {
                enabled: Some(true),
                ..Default::default()
            })
            .await
            .expect("update digest");
        assert!(updated_digest.enabled);

        let kinds = account
            .notification_kinds()
            .list()
            .await
            .expect("list notification kinds");
        assert_eq!(kinds[0].name, "members:added");

        let settings = account
            .account_settings()
            .show()
            .await
            .expect("show account settings");
        assert_eq!(settings.time_zone.as_deref(), Some("UTC"));

        let updated_settings = account
            .account_settings()
            .update(AccountSettingsUpdate::with_time_zone("America/Chicago"))
            .await
            .expect("update account settings");
        assert_eq!(
            updated_settings.time_zone.as_deref(),
            Some("America/Chicago")
        );

        let user_prefs = account
            .preferences()
            .show()
            .await
            .expect("show preferences");
        assert_eq!(
            user_prefs.effective_time_zone.as_deref(),
            Some("America/Chicago")
        );

        let updated_user_prefs = account
            .preferences()
            .update(UserPreferencesUpdate::with_time_zone(Some("Europe/London")))
            .await
            .expect("update preferences");
        assert_eq!(
            updated_user_prefs.time_zone.as_deref(),
            Some("Europe/London")
        );

        let reqs = stub.requests();
        let pref_patch_body: Value =
            serde_json::from_slice(reqs[1].body.as_ref().unwrap()).unwrap();
        assert_eq!(
            pref_patch_body,
            json!({
                "entries": [
                    { "kind": "members:added", "channel": "in_app", "delivery": null },
                    { "kind": "members:added", "channel": "email", "delivery": "off" }
                ]
            })
        );
    }

    #[tokio::test]
    async fn encodes_path_segments_safely() {
        let file_json = json!({
            "id": "fil_1",
            "filename": "report.pdf",
            "content_type": "application/pdf",
            "byte_size": 128,
            "inserted_at": "2026-12-14T10:00:00Z"
        });
        let stub = Arc::new(
            StubTransport::new()
                .with_json(
                    HttpMethod::Get,
                    "/api/v1/files/abc-123_4.5~",
                    json!({ "data": file_json }),
                )
                .with_json(
                    HttpMethod::Get,
                    "/api/v1/files/..%2Fsecret%3Fx%3D1",
                    json!({ "data": file_json }),
                )
                .with_response(
                    HttpMethod::Delete,
                    "/api/v1/files/..%2Fsecret%3Fx%3D1",
                    HttpResponse::empty(204),
                )
                .with_json(
                    HttpMethod::Get,
                    "/api/v1/files/..%2Fsecret%3Fx%3D1/url",
                    json!({
                        "data": {
                            "url": "https://cdn.example.com/signed",
                            "expires_in": 300,
                            "disposition": "inline"
                        }
                    }),
                )
                .with_json(
                    HttpMethod::Post,
                    "/api/v1/files/..%2Fsecret%3Fx%3D1/confirm",
                    json!({ "data": file_json }),
                ),
        );

        let account = test_client(&stub).for_account("acme");

        account.files().get("abc-123_4.5~").await.unwrap();
        account.files().get("../secret?x=1").await.unwrap();
        account.files().delete("../secret?x=1").await.unwrap();
        account
            .files()
            .download_url("../secret?x=1", None, None)
            .await
            .unwrap();
        account
            .files()
            .confirm("../secret?x=1", &FileConfirmRequest::default())
            .await
            .unwrap();

        let paths: Vec<_> = stub.requests().into_iter().map(|r| r.path).collect();
        assert_eq!(
            paths,
            [
                "/api/v1/files/abc-123_4.5~",
                "/api/v1/files/..%2Fsecret%3Fx%3D1",
                "/api/v1/files/..%2Fsecret%3Fx%3D1",
                "/api/v1/files/..%2Fsecret%3Fx%3D1/url",
                "/api/v1/files/..%2Fsecret%3Fx%3D1/confirm",
            ]
        );
    }
}
