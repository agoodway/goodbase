use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionTokens {
    pub access_token: String,
    pub refresh_token: Option<String>,
    pub expires_at: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct User {
    pub id: String,
    pub email: String,
    pub time_zone: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Account {
    pub id: String,
    pub name: String,
    pub slug: String,
    pub time_zone: Option<String>,
    #[serde(default)]
    pub owner: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServiceAccountIdentity {
    pub id: String,
    pub name: String,
}

/// The credential that authorized a request.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Credential {
    /// `human_oauth` or `api_key`.
    pub kind: String,
    pub id: String,
    /// The user's OAuth grant, the same across token refreshes.
    pub grant_id: Option<String>,
    pub name: String,
    pub scopes: Vec<String>,
    pub expires_at: String,
}

/// Who is calling, with which credential, and what it may do in the account.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Me {
    /// `user` or `service_account`. The matching field below is set and the other is `None`.
    pub principal_kind: String,
    pub user: Option<User>,
    pub service_account: Option<ServiceAccountIdentity>,
    pub credential: Credential,
    pub account: Account,
    #[serde(default)]
    pub owner: bool,
    #[serde(default)]
    pub permissions: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileRecord {
    pub id: String,
    pub filename: String,
    pub content_type: Option<String>,
    pub byte_size: u64,
    pub inserted_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NotificationSubject {
    #[serde(rename = "type")]
    pub kind: String,
    pub id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Notification {
    pub id: String,
    pub kind: String,
    pub kind_label: String,
    pub title: String,
    pub body: Option<String>,
    pub path: Option<String>,
    pub subject: Option<NotificationSubject>,
    pub read_at: Option<String>,
    pub inserted_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AccountSettings {
    pub time_zone: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UserPreferences {
    pub time_zone: Option<String>,
    pub effective_time_zone: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SocketToken {
    pub token: String,
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn me_serde_round_trip_and_defaults() {
        let minimal = json!({
            "principal_kind": "user",
            "user": {
                "id": "usr_1",
                "email": "ada@example.com",
                "time_zone": null
            },
            "service_account": null,
            "credential": {
                "kind": "human_oauth",
                "id": "grt_1",
                "grant_id": "grt_1",
                "name": "Goodbase Desktop",
                "scopes": [],
                "expires_at": "2026-12-31T00:00:00Z"
            },
            "account": {
                "id": "acc_1",
                "name": "Acme",
                "slug": "acme",
                "time_zone": "UTC"
            }
        });

        let parsed: Me = serde_json::from_value(minimal).expect("deserialize Me");
        assert!(!parsed.owner);
        assert!(!parsed.account.owner);
        assert!(parsed.permissions.is_empty());

        let full = Me {
            principal_kind: "user".to_string(),
            user: Some(User {
                id: "usr_1".to_string(),
                email: "ada@example.com".to_string(),
                time_zone: Some("America/New_York".to_string()),
            }),
            service_account: None,
            credential: Credential {
                kind: "human_oauth".to_string(),
                id: "grt_1".to_string(),
                grant_id: Some("grt_1".to_string()),
                name: "Goodbase Desktop".to_string(),
                scopes: vec!["api:read".to_string()],
                expires_at: "2026-12-31T00:00:00Z".to_string(),
            },
            account: Account {
                id: "acc_1".to_string(),
                name: "Acme".to_string(),
                slug: "acme".to_string(),
                time_zone: Some("UTC".to_string()),
                owner: true,
            },
            owner: true,
            permissions: vec!["account:manage".to_string()],
        };

        let encoded = serde_json::to_string(&full).expect("serialize Me");
        let decoded: Me = serde_json::from_str(&encoded).expect("deserialize Me");
        assert_eq!(decoded, full);
    }

    #[test]
    fn notification_serde_round_trip_renames_subject_type() {
        let notification = Notification {
            id: "ntf_1".to_string(),
            kind: "issue.assigned".to_string(),
            kind_label: "Issue assigned".to_string(),
            title: "Assigned to you".to_string(),
            body: Some("Please review #42".to_string()),
            path: Some("/issues/42".to_string()),
            subject: Some(NotificationSubject {
                kind: "issue".to_string(),
                id: "iss_42".to_string(),
            }),
            read_at: None,
            inserted_at: "2026-12-14T12:00:00Z".to_string(),
        };

        let value = serde_json::to_value(&notification).expect("serialize Notification");
        assert_eq!(value["subject"]["type"], json!("issue"));

        let decoded: Notification =
            serde_json::from_value(value).expect("deserialize Notification");
        assert_eq!(decoded, notification);
    }
}
