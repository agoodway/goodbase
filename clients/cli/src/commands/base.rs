//! The commands that come with the starter. Upstream maintains this file:
//! put your own commands in `app.rs`, so a rebase on upstream stays clean.

use super::{
    Args, CliError, CommandContext, CommandOutput,
    Method::{Delete, Get, Patch, Post, Put},
    Resource, op,
};

mod admin;
mod crm;
mod integrations;
mod plugins;

// Neither operation returns data. Don't print a device token echoed by a server.
fn push_device(ctx: &CommandContext, args: &Args) -> Result<CommandOutput, CliError> {
    match ctx.client.execute(&ctx.request, args) {
        Ok(body) if !body.is_empty() => Err("Unexpected push device response body.".into()),
        Err(CliError::Message(ref msg))
            if let Some(status @ 300..=599) = msg
                .split_whitespace()
                .next()
                .and_then(|s| s.parse::<u16>().ok()) =>
        {
            Err(format!("{status} Push device request failed.").into())
        }
        result => result,
    }
}

pub static RUNTIME: Resource = Resource {
    name: "runtime",
    summary: "Local Runtime tools and audited production reads",
    default: "discover",
    help: include_str!("../../help/runtime.txt"),
    operations: &[
        op("nodes", Get, "/runtime/production/nodes"),
        op(
            "observations",
            Get,
            "/runtime/production/nodes/{node}/observations",
        ),
        op(
            "observation",
            Get,
            "/runtime/production/nodes/{node}/observations/{id}",
        ),
        op("incidents", Get, "/runtime/production/incidents"),
        op("incident", Get, "/runtime/production/incidents/{id}"),
        op(
            "operation-examples",
            Get,
            "/runtime/production/operation-examples",
        ),
    ],
};

pub const RESOURCES: &[Resource] = &[
    Resource {
        name: "account-profile",
        summary: "Read your effective profile, usage and API documentation",
        default: "show",
        help: include_str!("../../help/account-profile.txt"),
        operations: &[
            op("show", Get, "/account/profile").query(),
            op("usage", Get, "/account/usage").query(),
            op("openapi", Get, "/account/openapi"),
        ],
    },
    Resource {
        name: "admin-profiles",
        summary: "Inspect and change account policies with an admin key",
        default: "query",
        help: include_str!("../../help/admin-profiles.txt"),
        operations: &[
            op("query", Post, "/admin/account-profiles/query")
                .body()
                .superadmin(),
            op("preview", Post, "/admin/account-profiles/preview")
                .body()
                .superadmin(),
            op("apply", Post, "/admin/account-profiles/apply")
                .body()
                .superadmin(),
        ],
    },
    Resource {
        name: "users",
        summary: "Find the installation's users with an admin key",
        default: "list",
        help: include_str!("../../help/users.txt"),
        operations: &[
            op("list", Get, "/admin/users")
                .superadmin()
                .flags(admin::USER_FLAGS)
                .handler(admin::users),
            op("get", Get, "/admin/users/{id_or_email}")
                .superadmin()
                .view(admin::user),
        ],
    },
    Resource {
        name: "feature-flags",
        summary: "Inspect and change feature flags with an admin key",
        default: "list",
        help: include_str!("../../help/feature-flags.txt"),
        operations: &[
            op("list", Get, "/admin/feature-flags")
                .superadmin()
                .view(admin::flags),
            op("get", Get, "/admin/feature-flags/{name}")
                .superadmin()
                .view(admin::flag),
            op("groups", Get, "/admin/feature-flag-groups")
                .superadmin()
                .view(admin::flag_groups),
            op("evaluate", Get, "/admin/feature-flags/{name}/evaluation")
                .superadmin()
                .flags(admin::EVALUATE_FLAGS)
                .handler(admin::evaluate_flag),
            op("create", Post, "/admin/feature-flags")
                .superadmin()
                .arguments(1)
                .flags(admin::CREATE_FLAGS)
                .handler(admin::create_flag),
            op("update", Patch, "/admin/feature-flags/{name}")
                .superadmin()
                .flags(admin::UPDATE_FLAGS)
                .handler(admin::update_flag),
            op("enable", Put, "/admin/feature-flags/{name}/enabled")
                .superadmin()
                .handler(admin::enable_flag),
            op("disable", Put, "/admin/feature-flags/{name}/enabled")
                .superadmin()
                .handler(admin::disable_flag),
            op("rollout", Put, "/admin/feature-flags/{name}/rollout")
                .superadmin()
                .arguments(2)
                .handler(admin::rollout_flag),
            op("override", Put, "/admin/feature-flags/{name}")
                .superadmin()
                .arguments(1)
                .flags(admin::OVERRIDE_FLAGS)
                .routes(&[
                    (Put, "/admin/feature-flags/{name}/accounts/{slug}"),
                    (Delete, "/admin/feature-flags/{name}/accounts/{slug}"),
                    (Put, "/admin/feature-flags/{name}/users/{email}"),
                    (Delete, "/admin/feature-flags/{name}/users/{email}"),
                    (Put, "/admin/feature-flags/{name}/groups/{key}"),
                    (Delete, "/admin/feature-flags/{name}/groups/{key}"),
                ])
                .handler(admin::override_flag),
            op("delete", Delete, "/admin/feature-flags/{name}")
                .superadmin()
                .flags(admin::DELETE_FLAGS)
                .handler(admin::delete_flag),
        ],
    },
    Resource {
        name: "settings",
        summary: "Read and change installation settings with an admin key",
        default: "list",
        help: include_str!("../../help/settings.txt"),
        operations: &[
            op("list", Get, "/admin/settings")
                .superadmin()
                .flags(admin::SETTINGS_FLAGS)
                .handler(admin::settings),
            op("get", Get, "/admin/settings/{key}")
                .superadmin()
                .view(admin::setting),
            op("set", Patch, "/admin/settings")
                .superadmin()
                .arguments(2)
                .handler(admin::set_setting),
            op("reset", Patch, "/admin/settings")
                .superadmin()
                .arguments(1)
                .handler(admin::reset_setting),
            op("apply", Patch, "/admin/settings")
                .superadmin()
                .body()
                .view(admin::changed_settings),
        ],
    },
    Resource {
        name: "plugins",
        summary: "Discover and run account operations or manage installed plugins",
        default: "list",
        help: include_str!("../../help/plugins.txt"),
        operations: &[
            op("list", Get, "/plugins").handler(plugins::member),
            op("read", Get, "/plugins/{id}/reads/{operation}")
                .query()
                .handler(plugins::member),
            op("run", Post, "/plugins/{id}/actions/{operation}")
                .body()
                .handler(plugins::member),
            op("installed", Get, "/plugin-management").handler(plugins::manage),
            op("inspect", Get, "/plugin-management/{id}").handler(plugins::manage),
            op("update", Patch, "/plugin-management/{id}")
                .body()
                .handler(plugins::manage),
        ],
    },
    Resource {
        name: "integrations",
        summary: "Account integration providers and connection status",
        default: "providers",
        help: include_str!("../../help/integrations.txt"),
        operations: &[
            op("providers", Get, "/integrations/providers")
                .flags(integrations::FLAGS)
                .handler(integrations::read),
            op("connections", Get, "/integrations/connections")
                .query()
                .handler(integrations::read),
            op("show", Get, "/integrations/connections/{id}").handler(integrations::read),
        ],
    },
    Resource {
        name: "accounts",
        summary: "Active accounts accessible to the credential",
        default: "list",
        help: include_str!("../../help/accounts.txt"),
        operations: &[op("list", Get, "/accounts").user_scoped()],
    },
    Resource {
        name: "socket-token",
        summary: "Mint a short-lived WebSocket handshake token",
        default: "create",
        help: include_str!("../../help/socket-token.txt"),
        operations: &[op("create", Post, "/socket_token").user_scoped()],
    },
    Resource {
        name: "me",
        summary: "Who the credential acts as",
        default: "get",
        help: include_str!("../../help/me.txt"),
        operations: &[op("get", Get, "/me").view(crate::format::me)],
    },
    Resource {
        name: "service-accounts",
        summary: "Service accounts, their API keys and OAuth clients",
        default: "list",
        help: include_str!("../../help/service-accounts.txt"),
        operations: &[
            op("list", Get, "/service-accounts")
                .query()
                .view(crate::format::service_accounts),
            op("get", Get, "/service-accounts/{id}").view(crate::format::service_account),
            op("create", Post, "/service-accounts")
                .body()
                .view(crate::format::service_account),
            op("update", Patch, "/service-accounts/{id}")
                .body()
                .view(crate::format::service_account),
            op("permissions", Put, "/service-accounts/{id}/permissions")
                .body()
                .view(crate::format::service_account),
            op("suspend", Post, "/service-accounts/{id}/suspend")
                .body()
                .view(crate::format::service_account),
            op("resume", Post, "/service-accounts/{id}/resume")
                .body()
                .view(crate::format::service_account),
            op("revoke", Post, "/service-accounts/{id}/revoke")
                .body()
                .view(crate::format::service_account),
            op("credential list", Get, "/service-accounts/{id}/credentials")
                .view(crate::format::service_account_keys),
            op(
                "credential create",
                Post,
                "/service-accounts/{id}/credentials",
            )
            .body()
            .view(crate::format::service_account_key),
            op(
                "credential revoke",
                Delete,
                "/service-accounts/{id}/credentials/{credential_id}",
            ),
        ],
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
        name: "push-devices",
        summary: "Register or remove a device for push notifications",
        default: "register",
        help: include_str!("../../help/push-devices.txt"),
        operations: &[
            op("register", Put, "/me/push-devices/{installation_id}")
                .user_scoped()
                .body()
                .handler(push_device),
            op("delete", Delete, "/me/push-devices/{installation_id}")
                .user_scoped()
                .handler(push_device),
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
        name: "search",
        summary: "Search, suggest and resolve records (optional Search app)",
        default: "query",
        help: include_str!("../../help/search.txt"),
        operations: &[
            op("resources", Get, "/search/resources").view(crate::format::search_resources),
            op("query", Post, "/search")
                .body()
                .view(crate::format::search_results),
            op("suggest", Post, "/search/suggest")
                .body()
                .view(crate::format::search_results),
            op("resolve", Post, "/search/resolve")
                .body()
                .view(crate::format::search_results),
            op("retrieve", Post, "/search/retrieve").body(),
            op("similar", Post, "/search/similar").body(),
        ],
    },
    Resource {
        name: "crm-contacts",
        summary: "Contacts in the account (optional CRM app)",
        default: "list",
        help: include_str!("../../help/crm-contacts.txt"),
        operations: &[
            op("list", Get, "/crm/contacts").query(),
            op("get", Get, "/crm/contacts/{id}"),
            op("vcard", Get, "/crm/contacts/{id}/vcard").handler(crm::vcard),
            op("note add", Post, "/crm/contacts/{id}/notes")
                .flags(crm::NOTE_FLAGS)
                .handler(crm::add_note),
            op("note delete", Delete, "/crm/contacts/{id}/notes/{note_id}"),
            op("create", Post, "/crm/contacts")
                .optional_body()
                .flags(crm::CONTACT_FLAGS)
                .handler(crm::write),
            op("upsert", Post, "/crm/contacts/upsert")
                .optional_body()
                .flags(crm::CONTACT_FLAGS)
                .handler(crm::write),
            op("update", Patch, "/crm/contacts/{id}")
                .optional_body()
                .flags(crm::CONTACT_FLAGS)
                .handler(crm::write),
            op("delete", Delete, "/crm/contacts/{id}"),
            op("merge", Post, "/crm/contacts/{id}/merge").body(),
            op("tag", Post, "/crm/contacts/tags").body(),
            op("dnc", Put, "/crm/contacts/{id}/do_not_contact").body(),
        ],
    },
    Resource {
        name: "crm-companies",
        summary: "Companies in the account (optional CRM app)",
        default: "list",
        help: include_str!("../../help/crm-companies.txt"),
        operations: &[
            op("list", Get, "/crm/companies").query(),
            op("get", Get, "/crm/companies/{id}"),
            op("create", Post, "/crm/companies").body(),
            op("update", Patch, "/crm/companies/{id}").body(),
            op("delete", Delete, "/crm/companies/{id}"),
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
