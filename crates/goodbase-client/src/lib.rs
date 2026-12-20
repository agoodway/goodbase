pub const ACCOUNT_HEADER: &str = "X-Goodbase-Account";

pub mod client;
pub mod error;
pub mod generated;
pub mod resources;
pub mod transport;
pub mod types;

pub use crate::client::{
    AccountClient, Client, StaticTokenProvider, TokenProvider, TokenRefresher,
    is_account_scoped_path, is_user_scoped_path,
};
pub use crate::error::ApiError;
pub use crate::generated::{
    CursorPage, DataEnvelope, FileConfirmRequest, FileCreateRequest, FilePresignData,
    FilePresignRequest, FilePresignUpload, FileUrlData, NotificationChannel,
    NotificationChannelPreference, NotificationDelivery, NotificationDigest,
    NotificationDigestCadence, NotificationDigestUpdateRequest, NotificationKind,
    NotificationKindDefaults, NotificationPreference, NotificationPreferenceSource,
    NotificationPreferenceUpdateEntry, StoredFile, StoredFileVariant,
};
pub use crate::resources::{
    AccountSettingsUpdate, FilesListParams, NotificationListParams, NotificationPreferenceUpdate,
    UserPreferencesUpdate,
};
#[cfg(feature = "reqwest")]
pub use crate::transport::ReqwestTransport;
pub use crate::transport::{
    BoxFuture, HttpMethod, HttpRequest, HttpResponse, StubTransport, Transport,
};
pub use crate::types::{
    Account, AccountSettings, Credential, FileRecord, Me, Notification, NotificationSubject,
    ServiceAccountIdentity, SessionTokens, SocketToken, User, UserPreferences,
};
