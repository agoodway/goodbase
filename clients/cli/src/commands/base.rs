//! The commands that come with the starter. Upstream maintains this file:
//! put your own commands in `app.rs`, so a rebase on upstream stays clean.

use super::{
    Method::{Delete, Get, Patch, Post},
    Resource, op,
};

pub const RESOURCES: &[Resource] = &[
    Resource {
        name: "me",
        summary: "Who the API key acts as",
        default: "get",
        help: include_str!("../../help/me.txt"),
        operations: &[op("get", Get, "/me").view(crate::format::me)],
    },
    Resource {
        name: "preferences",
        summary: "Your personal preferences",
        default: "get",
        help: include_str!("../../help/preferences.txt"),
        operations: &[
            op("get", Get, "/me/preferences").view(crate::format::preferences),
            op("set", Patch, "/me/preferences")
                .body()
                .view(crate::format::preferences),
        ],
    },
    Resource {
        name: "account-settings",
        summary: "The account's default settings",
        default: "get",
        help: include_str!("../../help/account-settings.txt"),
        operations: &[
            op("get", Get, "/account/settings").view(crate::format::account_settings),
            op("set", Patch, "/account/settings")
                .body()
                .view(crate::format::account_settings),
        ],
    },
    Resource {
        name: "notifications",
        summary: "Your notifications in the account",
        default: "list",
        help: include_str!("../../help/notifications.txt"),
        operations: &[
            op("list", Get, "/me/notifications")
                .query()
                .view(crate::format::notifications),
            op("read", Post, "/me/notifications/read").body(),
        ],
    },
    Resource {
        name: "notification-kinds",
        summary: "The kinds of notification and which you receive",
        default: "list",
        help: include_str!("../../help/notification-kinds.txt"),
        operations: &[
            op("list", Get, "/notification-kinds").view(crate::format::notification_kinds)
        ],
    },
    Resource {
        name: "notification-preferences",
        summary: "How each kind of notification reaches you",
        default: "get",
        help: include_str!("../../help/notification-preferences.txt"),
        operations: &[
            op("get", Get, "/me/notification-preferences")
                .view(crate::format::notification_preferences),
            op("set", Patch, "/me/notification-preferences")
                .body()
                .view(crate::format::notification_preferences),
        ],
    },
    Resource {
        name: "notification-digest",
        summary: "When your digest email is sent",
        default: "get",
        help: include_str!("../../help/notification-digest.txt"),
        operations: &[
            op("get", Get, "/me/notification-digest").view(crate::format::notification_digest),
            op("set", Patch, "/me/notification-digest")
                .body()
                .view(crate::format::notification_digest),
        ],
    },
    Resource {
        name: "files",
        summary: "Files stored in the account",
        default: "list",
        help: include_str!("../../help/files.txt"),
        operations: &[
            op("list", Get, "/files").query().view(crate::format::files),
            op("get", Get, "/files/{id}").view(crate::format::file),
            op("url", Get, "/files/{id}/url")
                .query()
                .view(crate::format::file_url),
            op("create", Post, "/files")
                .body()
                .view(crate::format::file),
            op("presign", Post, "/files/presign")
                .body()
                .view(crate::format::file_presign),
            op("confirm", Post, "/files/{id}/confirm")
                .optional_body()
                .view(crate::format::file),
            op("delete", Delete, "/files/{id}"),
        ],
    },
    Resource {
        name: "openapi",
        summary: "Print the API's OpenAPI document",
        default: "get",
        help: include_str!("../../help/openapi.txt"),
        operations: &[op("get", Get, "/openapi").public()],
    },
];
