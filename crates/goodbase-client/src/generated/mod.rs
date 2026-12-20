//! Generated OpenAPI wire types and operation metadata for upstream Goodbase
//! `/api/v1` endpoints.
//!
//! Snapshotted from `crates/goodbase-client/openapi.json` and checked by the
//! OpenAPI drift tests in this module.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::transport::HttpMethod;
use crate::types::FileRecord;

/// Upstream Goodbase `/api/v1` OpenAPI snapshot shared across Rust clients.
pub const UPSTREAM_OPENAPI_JSON: &str = include_str!("../../openapi.json");

/// Static metadata for an upstream Goodbase `/api/v1` OpenAPI operation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Operation {
    pub id: &'static str,
    pub method: HttpMethod,
    pub path: &'static str,
    pub user_scoped: bool,
}

/// Operation metadata constants matching `crates/goodbase-client/openapi.json`.
pub mod operations {
    use super::Operation;
    use crate::transport::HttpMethod;

    pub const ME_SHOW: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.MeController.show",
        method: HttpMethod::Get,
        path: "/api/v1/me",
        user_scoped: false,
    };

    pub const ACCOUNTS_LIST: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.AccountController.index",
        method: HttpMethod::Get,
        path: "/api/v1/accounts",
        user_scoped: true,
    };

    pub const FILES_LIST: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.FileController.index",
        method: HttpMethod::Get,
        path: "/api/v1/files",
        user_scoped: false,
    };

    pub const FILES_CREATE: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.FileController.create",
        method: HttpMethod::Post,
        path: "/api/v1/files",
        user_scoped: false,
    };

    pub const FILES_SHOW: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.FileController.show",
        method: HttpMethod::Get,
        path: "/api/v1/files/{id}",
        user_scoped: false,
    };

    pub const FILES_DELETE: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.FileController.delete",
        method: HttpMethod::Delete,
        path: "/api/v1/files/{id}",
        user_scoped: false,
    };

    pub const FILES_URL: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.FileController.url",
        method: HttpMethod::Get,
        path: "/api/v1/files/{id}/url",
        user_scoped: false,
    };

    pub const FILES_PRESIGN: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.FileController.presign",
        method: HttpMethod::Post,
        path: "/api/v1/files/presign",
        user_scoped: false,
    };

    pub const FILES_CONFIRM: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.FileController.confirm",
        method: HttpMethod::Post,
        path: "/api/v1/files/{id}/confirm",
        user_scoped: false,
    };

    pub const NOTIFICATIONS_LIST: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.NotificationController.index",
        method: HttpMethod::Get,
        path: "/api/v1/me/notifications",
        user_scoped: false,
    };

    pub const NOTIFICATIONS_READ: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.NotificationController.read",
        method: HttpMethod::Post,
        path: "/api/v1/me/notifications/read",
        user_scoped: false,
    };

    pub const NOTIFICATION_PREFERENCES_SHOW: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.NotificationPreferenceController.show",
        method: HttpMethod::Get,
        path: "/api/v1/me/notification-preferences",
        user_scoped: false,
    };

    pub const NOTIFICATION_PREFERENCES_UPDATE: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.NotificationPreferenceController.update",
        method: HttpMethod::Patch,
        path: "/api/v1/me/notification-preferences",
        user_scoped: false,
    };

    pub const NOTIFICATION_DIGEST_SHOW: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.NotificationDigestController.show",
        method: HttpMethod::Get,
        path: "/api/v1/me/notification-digest",
        user_scoped: false,
    };

    pub const NOTIFICATION_DIGEST_UPDATE: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.NotificationDigestController.update",
        method: HttpMethod::Patch,
        path: "/api/v1/me/notification-digest",
        user_scoped: false,
    };

    pub const NOTIFICATION_KINDS_LIST: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.NotificationKindController.index",
        method: HttpMethod::Get,
        path: "/api/v1/notification-kinds",
        user_scoped: false,
    };

    pub const ACCOUNT_SETTINGS_SHOW: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.AccountSettingsController.show",
        method: HttpMethod::Get,
        path: "/api/v1/account/settings",
        user_scoped: false,
    };

    pub const ACCOUNT_SETTINGS_UPDATE: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.AccountSettingsController.update",
        method: HttpMethod::Patch,
        path: "/api/v1/account/settings",
        user_scoped: false,
    };

    pub const PREFERENCES_SHOW: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.PreferencesController.show",
        method: HttpMethod::Get,
        path: "/api/v1/me/preferences",
        user_scoped: false,
    };

    pub const PREFERENCES_UPDATE: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.PreferencesController.update",
        method: HttpMethod::Patch,
        path: "/api/v1/me/preferences",
        user_scoped: false,
    };

    pub const SOCKET_TOKEN_CREATE: Operation = Operation {
        id: "GoodBaseWeb.Api.V1.SocketTokenController.create",
        method: HttpMethod::Post,
        path: "/api/v1/socket_token",
        user_scoped: true,
    };
}

/// Complete registry of generated upstream operations verified against `openapi.json`.
pub const OPERATIONS: &[Operation] = &[
    operations::ME_SHOW,
    operations::ACCOUNTS_LIST,
    operations::FILES_LIST,
    operations::FILES_CREATE,
    operations::FILES_SHOW,
    operations::FILES_DELETE,
    operations::FILES_URL,
    operations::FILES_PRESIGN,
    operations::FILES_CONFIRM,
    operations::NOTIFICATIONS_LIST,
    operations::NOTIFICATIONS_READ,
    operations::NOTIFICATION_PREFERENCES_SHOW,
    operations::NOTIFICATION_PREFERENCES_UPDATE,
    operations::NOTIFICATION_DIGEST_SHOW,
    operations::NOTIFICATION_DIGEST_UPDATE,
    operations::NOTIFICATION_KINDS_LIST,
    operations::ACCOUNT_SETTINGS_SHOW,
    operations::ACCOUNT_SETTINGS_UPDATE,
    operations::PREFERENCES_SHOW,
    operations::PREFERENCES_UPDATE,
    operations::SOCKET_TOKEN_CREATE,
];

/// Standard Goodbase JSON response envelope `{"data": ...}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DataEnvelope<T> {
    pub data: T,
}

/// Standard Goodbase cursor-paginated list envelope `{"data": [...], "next_after": ...}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CursorPage<T> {
    pub data: Vec<T>,
    #[serde(default)]
    pub next_after: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredFileVariant {
    pub byte_size: Option<u64>,
    pub content_type: Option<String>,
}

/// Full wire schema for `StoredFile` from OpenAPI.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredFile {
    pub id: String,
    pub uploader: String,
    pub status: String,
    pub storage_provider: String,
    pub filename: String,
    pub content_type: Option<String>,
    pub byte_size: u64,
    pub visibility: String,
    #[serde(default)]
    pub variants: BTreeMap<String, StoredFileVariant>,
    #[serde(default)]
    pub metadata: BTreeMap<String, Value>,
    #[serde(default)]
    pub checksum_sha256: Option<String>,
    #[serde(default)]
    pub etag: Option<String>,
    #[serde(default)]
    pub confirmed_at: Option<String>,
    #[serde(default)]
    pub uploaded_by_id: Option<String>,
    #[serde(default)]
    pub uploaded_by_service_account_id: Option<String>,
    pub inserted_at: String,
}

impl From<StoredFile> for FileRecord {
    fn from(file: StoredFile) -> Self {
        Self {
            id: file.id,
            filename: file.filename,
            content_type: file.content_type,
            byte_size: file.byte_size,
            inserted_at: file.inserted_at,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileCreateRequest {
    pub filename: String,
    pub content_base64: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub content_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub uploader: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub metadata: Option<BTreeMap<String, Value>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FilePresignRequest {
    pub filename: String,
    pub content_type: String,
    pub byte_size: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub uploader: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub metadata: Option<BTreeMap<String, Value>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FilePresignUpload {
    pub method: String,
    pub url: String,
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    pub expires_in: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FilePresignData {
    pub file: FileRecord,
    pub upload: FilePresignUpload,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileConfirmRequest {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub metadata: Option<BTreeMap<String, Value>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileUrlData {
    pub url: String,
    pub expires_in: Option<u64>,
    pub disposition: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum NotificationReadRequest {
    Ids { ids: Vec<String> },
    All { all: bool },
}

impl NotificationReadRequest {
    pub fn ids(ids: Vec<String>) -> Self {
        Self::Ids { ids }
    }

    pub fn all() -> Self {
        Self::All { all: true }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NotificationReadData {
    pub read_count: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NotificationDelivery {
    Immediate,
    Digest,
    Off,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NotificationChannel {
    InApp,
    Email,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NotificationPreferenceSource {
    Default,
    Override,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NotificationChannelPreference {
    pub delivery: NotificationDelivery,
    pub source: NotificationPreferenceSource,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NotificationPreference {
    pub kind: String,
    pub allowed: bool,
    pub in_app: NotificationChannelPreference,
    pub email: NotificationChannelPreference,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NotificationPreferenceUpdateEntry {
    pub kind: String,
    pub channel: NotificationChannel,
    pub delivery: Option<NotificationDelivery>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NotificationPreferencesUpdateRequest {
    pub entries: Vec<NotificationPreferenceUpdateEntry>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NotificationDigestCadence {
    Daily,
    Weekdays,
    Weekly,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NotificationDigest {
    pub cadence: NotificationDigestCadence,
    pub weekday: u8,
    pub send_time: String,
    pub time_zone: String,
    pub enabled: bool,
    pub next_send_at: String,
    pub active: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct NotificationDigestUpdateRequest {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cadence: Option<NotificationDigestCadence>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub weekday: Option<u8>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub send_time: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub time_zone: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NotificationKindDefaults {
    pub in_app: NotificationDelivery,
    pub email: NotificationDelivery,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NotificationKind {
    pub name: String,
    pub label: String,
    pub description: String,
    pub source: String,
    pub permission: Option<String>,
    pub defaults: NotificationKindDefaults,
    pub allowed: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AccountSettingsUpdateRequest {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub time_zone: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct UserPreferencesUpdateRequest {
    pub time_zone: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SocketTokenData {
    pub token: String,
    #[serde(default)]
    pub expires_in: Option<u64>,
}

#[cfg(test)]
mod tests {
    use serde_json::Value;

    use crate::ACCOUNT_HEADER;

    use super::*;

    const UPSTREAM_OPENAPI: &str = include_str!("../../openapi.json");

    #[test]
    fn generated_operations_match_upstream_openapi_snapshot() {
        let spec: Value = serde_json::from_str(UPSTREAM_OPENAPI)
            .expect("parse crates/goodbase-client/openapi.json");
        let paths = spec
            .get("paths")
            .and_then(Value::as_object)
            .expect("OpenAPI spec must define `paths`");

        for op in OPERATIONS {
            let path_item = paths
                .get(op.path)
                .and_then(Value::as_object)
                .unwrap_or_else(|| {
                    panic!(
                        "OpenAPI drift: path `{}` is missing from openapi.json",
                        op.path
                    )
                });

            let method_key = op.method.as_openapi_key();
            let operation = path_item
                .get(method_key)
                .and_then(Value::as_object)
                .unwrap_or_else(|| {
                    panic!(
                        "OpenAPI drift: {} `{}` is missing from openapi.json",
                        op.method.as_str(),
                        op.path
                    )
                });

            let spec_id = operation
                .get("operationId")
                .and_then(Value::as_str)
                .unwrap_or_else(|| {
                    panic!(
                        "OpenAPI drift: {} `{}` has no operationId",
                        op.method.as_str(),
                        op.path
                    )
                });
            assert_eq!(
                spec_id,
                op.id,
                "OpenAPI drift: operationId mismatch for {} `{}`",
                op.method.as_str(),
                op.path
            );

            let spec_user_scoped = operation
                .get("x-access")
                .and_then(Value::as_object)
                .and_then(|access| access.get("user_scoped"))
                .and_then(Value::as_bool)
                .unwrap_or(false);
            assert_eq!(
                spec_user_scoped,
                op.user_scoped,
                "OpenAPI drift: user_scoped mismatch for {} `{}`",
                op.method.as_str(),
                op.path
            );

            let has_account_header = operation
                .get("parameters")
                .and_then(Value::as_array)
                .map(|params| {
                    params.iter().any(|param| {
                        param.get("in").and_then(Value::as_str) == Some("header")
                            && param.get("name").and_then(Value::as_str) == Some(ACCOUNT_HEADER)
                    })
                })
                .unwrap_or(false);

            assert_eq!(
                has_account_header,
                !op.user_scoped,
                "OpenAPI drift: {ACCOUNT_HEADER} header declaration mismatch for {} `{}`",
                op.method.as_str(),
                op.path
            );
        }
    }
}
