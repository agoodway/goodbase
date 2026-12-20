//! Commands for the optional webhooks app (`apps/goodbase_webhooks`).
//! Upstream maintains this file. The routes exist only on a server whose
//! product mounts `webhook_api_routes()`; elsewhere they answer 404.

use super::{
    Method::{Delete, Get, Patch, Post},
    Resource, op,
};

pub const RESOURCES: &[Resource] = &[
    Resource {
        name: "webhook-endpoints",
        summary: "The account's webhook endpoints",
        default: "list",
        help: include_str!("../../help/webhook-endpoints.txt"),
        operations: &[
            op("list", Get, "/webhook-endpoints"),
            op("get", Get, "/webhook-endpoints/{id}"),
            op("create", Post, "/webhook-endpoints").body(),
            op("update", Patch, "/webhook-endpoints/{id}").body(),
            op("delete", Delete, "/webhook-endpoints/{id}"),
            op("secret", Get, "/webhook-endpoints/{id}/secret"),
            op(
                "rotate-secret",
                Post,
                "/webhook-endpoints/{id}/secret/rotate",
            ),
            op("test", Post, "/webhook-endpoints/{id}/test").body(),
        ],
    },
    Resource {
        name: "webhook-deliveries",
        summary: "Webhook deliveries and their attempts",
        default: "list",
        help: include_str!("../../help/webhook-deliveries.txt"),
        operations: &[
            op("list", Get, "/webhook-deliveries").query(),
            op("get", Get, "/webhook-deliveries/{id}"),
            op("redeliver", Post, "/webhook-deliveries/{id}/redeliver"),
        ],
    },
    Resource {
        name: "webhook-event-types",
        summary: "The event types webhook endpoints can subscribe to",
        default: "list",
        help: include_str!("../../help/webhook-event-types.txt"),
        operations: &[op("list", Get, "/webhook-event-types")],
    },
    Resource {
        name: "inbound-webhook-handlers",
        summary: "Registered inbound webhook handlers (superadmin)",
        default: "list",
        help: include_str!("../../help/inbound-webhook-handlers.txt"),
        operations: &[op("list", Get, "/admin/inbound-webhooks/handlers").superadmin()],
    },
    Resource {
        name: "inbound-webhook-endpoints",
        summary: "Installation-wide inbound webhook endpoints (superadmin)",
        default: "list",
        help: include_str!("../../help/inbound-webhook-endpoints.txt"),
        operations: &[
            op("list", Get, "/admin/inbound-webhooks/endpoints").superadmin(),
            op("get", Get, "/admin/inbound-webhooks/endpoints/{id}").superadmin(),
            op("create", Post, "/admin/inbound-webhooks/endpoints")
                .body()
                .superadmin(),
            op("update", Patch, "/admin/inbound-webhooks/endpoints/{id}")
                .body()
                .superadmin(),
            op("delete", Delete, "/admin/inbound-webhooks/endpoints/{id}").superadmin(),
            op(
                "secret",
                Get,
                "/admin/inbound-webhooks/endpoints/{id}/secret",
            )
            .superadmin(),
            op(
                "rotate-secret",
                Post,
                "/admin/inbound-webhooks/endpoints/{id}/secret/rotate",
            )
            .optional_body()
            .superadmin(),
        ],
    },
    Resource {
        name: "inbound-webhook-events",
        summary: "Received inbound webhook events and replay (superadmin)",
        default: "list",
        help: include_str!("../../help/inbound-webhook-events.txt"),
        operations: &[
            op("list", Get, "/admin/inbound-webhooks/events")
                .query()
                .superadmin(),
            op("get", Get, "/admin/inbound-webhooks/events/{id}").superadmin(),
            op("replay", Post, "/admin/inbound-webhooks/events/{id}/replay").superadmin(),
        ],
    },
    Resource {
        name: "account-inbound-webhook-handlers",
        summary: "Account-eligible inbound webhook handlers",
        default: "list",
        help: include_str!("../../help/account-inbound-webhook-handlers.txt"),
        operations: &[op("list", Get, "/inbound-webhooks/handlers")],
    },
    Resource {
        name: "account-inbound-webhook-endpoints",
        summary: "The account's inbound webhook endpoints",
        default: "list",
        help: include_str!("../../help/account-inbound-webhook-endpoints.txt"),
        operations: &[
            op("list", Get, "/inbound-webhooks/endpoints"),
            op("get", Get, "/inbound-webhooks/endpoints/{id}"),
            op("create", Post, "/inbound-webhooks/endpoints").body(),
            op("update", Patch, "/inbound-webhooks/endpoints/{id}").body(),
            op("delete", Delete, "/inbound-webhooks/endpoints/{id}"),
            op("secret", Get, "/inbound-webhooks/endpoints/{id}/secret"),
            op(
                "rotate-secret",
                Post,
                "/inbound-webhooks/endpoints/{id}/secret/rotate",
            )
            .optional_body(),
            op(
                "grants",
                Get,
                "/inbound-webhooks/endpoints/{endpoint_id}/grants",
            ),
            op(
                "bind",
                Post,
                "/inbound-webhooks/endpoints/{endpoint_id}/grants",
            )
            .body(),
            op(
                "revoke-grant",
                Post,
                "/inbound-webhooks/endpoints/{endpoint_id}/grants/{grant_id}/revoke",
            )
            .body(),
        ],
    },
    Resource {
        name: "account-inbound-webhook-events",
        summary: "The account's received inbound webhook events and replay",
        default: "list",
        help: include_str!("../../help/account-inbound-webhook-events.txt"),
        operations: &[
            op("list", Get, "/inbound-webhooks/events").query(),
            op("get", Get, "/inbound-webhooks/events/{id}"),
            op("replay", Post, "/inbound-webhooks/events/{id}/replay"),
        ],
    },
];

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        args::{Args, strings},
        request::build,
    };

    /// The request `<resource> <argv...>` sends.
    fn request(resource: &str, argv: &[&str]) -> crate::request::Request {
        let resource = RESOURCES.iter().find(|r| r.name == resource).unwrap();
        let argv = strings(argv);
        let args = Args::parse(&argv);
        let name = args.positional(0).unwrap_or(resource.default);
        let operation = resource.operation(name).unwrap();
        args.validate(
            resource.name,
            |flag| operation.accepts(flag),
            1 + operation.id_count(),
        )
        .unwrap();
        build(operation, &args).unwrap()
    }

    #[test]
    fn commands_build_the_requests_the_api_expects() {
        let redeliver = request("webhook-deliveries", &["redeliver", "d1"]);
        assert_eq!(redeliver.method, Post);
        assert_eq!(redeliver.path, "/api/v1/webhook-deliveries/d1/redeliver");

        let rotate = request("webhook-endpoints", &["rotate-secret", "e1"]);
        assert_eq!(rotate.path, "/api/v1/webhook-endpoints/e1/secret/rotate");

        let test = request(
            "webhook-endpoints",
            &["test", "e1", "--body", r#"{"type":"x:y"}"#],
        );
        assert_eq!(test.path, "/api/v1/webhook-endpoints/e1/test");
        assert_eq!(test.body.as_deref(), Some(br#"{"type":"x:y"}"#.as_slice()));

        let list = request("webhook-deliveries", &["--query", "status=failed"]);
        assert_eq!(list.method, Get);
        assert_eq!(list.path, "/api/v1/webhook-deliveries?status=failed");

        let handlers = request("inbound-webhook-handlers", &[]);
        assert_eq!(handlers.method, Get);
        assert_eq!(handlers.path, "/api/v1/admin/inbound-webhooks/handlers");

        let replay = request("inbound-webhook-events", &["replay", "ev1"]);
        assert_eq!(replay.method, Post);
        assert_eq!(
            replay.path,
            "/api/v1/admin/inbound-webhooks/events/ev1/replay"
        );

        let rotate_in = request(
            "inbound-webhook-endpoints",
            &["rotate-secret", "ep1", "--body", r#"{"overlap_hours":0}"#],
        );
        assert_eq!(rotate_in.method, Post);
        assert_eq!(
            rotate_in.path,
            "/api/v1/admin/inbound-webhooks/endpoints/ep1/secret/rotate"
        );
        assert_eq!(
            rotate_in.body.as_deref(),
            Some(br#"{"overlap_hours":0}"#.as_slice())
        );

        let rotate_in_default = request("inbound-webhook-endpoints", &["rotate-secret", "ep1"]);
        assert_eq!(rotate_in_default.method, Post);
        assert_eq!(
            rotate_in_default.path,
            "/api/v1/admin/inbound-webhooks/endpoints/ep1/secret/rotate"
        );
        assert_eq!(rotate_in_default.body, None);

        let events = request(
            "inbound-webhook-events",
            &["--query", "status=failed&handler=example"],
        );
        assert_eq!(events.method, Get);
        assert_eq!(
            events.path,
            "/api/v1/admin/inbound-webhooks/events?status=failed&handler=example"
        );

        let acct_handlers = request("account-inbound-webhook-handlers", &[]);
        assert_eq!(acct_handlers.method, Get);
        assert_eq!(acct_handlers.path, "/api/v1/inbound-webhooks/handlers");

        let acct_list = request("account-inbound-webhook-endpoints", &[]);
        assert_eq!(acct_list.method, Get);
        assert_eq!(acct_list.path, "/api/v1/inbound-webhooks/endpoints");

        let acct_create = request(
            "account-inbound-webhook-endpoints",
            &["create", "--body", r#"{"name":"A","handler":"example"}"#],
        );
        assert_eq!(acct_create.method, Post);
        assert_eq!(acct_create.path, "/api/v1/inbound-webhooks/endpoints");
        assert_eq!(
            acct_create.body.as_deref(),
            Some(br#"{"name":"A","handler":"example"}"#.as_slice())
        );

        let acct_get = request("account-inbound-webhook-endpoints", &["get", "ep1"]);
        assert_eq!(acct_get.method, Get);
        assert_eq!(acct_get.path, "/api/v1/inbound-webhooks/endpoints/ep1");

        let acct_update = request(
            "account-inbound-webhook-endpoints",
            &["update", "ep1", "--body", r#"{"enabled":false}"#],
        );
        assert_eq!(acct_update.method, Patch);
        assert_eq!(acct_update.path, "/api/v1/inbound-webhooks/endpoints/ep1");

        let acct_delete = request("account-inbound-webhook-endpoints", &["delete", "ep1"]);
        assert_eq!(acct_delete.method, Delete);
        assert_eq!(acct_delete.path, "/api/v1/inbound-webhooks/endpoints/ep1");

        let acct_secret = request("account-inbound-webhook-endpoints", &["secret", "ep1"]);
        assert_eq!(acct_secret.method, Get);
        assert_eq!(
            acct_secret.path,
            "/api/v1/inbound-webhooks/endpoints/ep1/secret"
        );

        let acct_rotate = request(
            "account-inbound-webhook-endpoints",
            &["rotate-secret", "ep1", "--body", r#"{"overlap_hours":0}"#],
        );
        assert_eq!(acct_rotate.method, Post);
        assert_eq!(
            acct_rotate.path,
            "/api/v1/inbound-webhooks/endpoints/ep1/secret/rotate"
        );
        assert_eq!(
            acct_rotate.body.as_deref(),
            Some(br#"{"overlap_hours":0}"#.as_slice())
        );

        let acct_rotate_default = request(
            "account-inbound-webhook-endpoints",
            &["rotate-secret", "ep1"],
        );
        assert_eq!(acct_rotate_default.method, Post);
        assert_eq!(
            acct_rotate_default.path,
            "/api/v1/inbound-webhooks/endpoints/ep1/secret/rotate"
        );
        assert_eq!(acct_rotate_default.body, None);

        let acct_grants = request("account-inbound-webhook-endpoints", &["grants", "ep1"]);
        assert_eq!(acct_grants.method, Get);
        assert_eq!(
            acct_grants.path,
            "/api/v1/inbound-webhooks/endpoints/ep1/grants"
        );

        let acct_bind = request(
            "account-inbound-webhook-endpoints",
            &["bind", "ep1", "--body", r#"{"service_account_id":"sa1"}"#],
        );
        assert_eq!(acct_bind.method, Post);
        assert_eq!(
            acct_bind.path,
            "/api/v1/inbound-webhooks/endpoints/ep1/grants"
        );
        assert_eq!(
            acct_bind.body.as_deref(),
            Some(br#"{"service_account_id":"sa1"}"#.as_slice())
        );

        let acct_revoke = request(
            "account-inbound-webhook-endpoints",
            &[
                "revoke-grant",
                "ep1",
                "g1",
                "--body",
                r#"{"reason":"rotated"}"#,
            ],
        );
        assert_eq!(acct_revoke.method, Post);
        assert_eq!(
            acct_revoke.path,
            "/api/v1/inbound-webhooks/endpoints/ep1/grants/g1/revoke"
        );

        let acct_events = request(
            "account-inbound-webhook-events",
            &["--query", "status=failed&limit=10"],
        );
        assert_eq!(acct_events.method, Get);
        assert_eq!(
            acct_events.path,
            "/api/v1/inbound-webhooks/events?status=failed&limit=10"
        );

        let acct_event = request("account-inbound-webhook-events", &["get", "ev1"]);
        assert_eq!(acct_event.method, Get);
        assert_eq!(acct_event.path, "/api/v1/inbound-webhooks/events/ev1");

        let acct_replay = request("account-inbound-webhook-events", &["replay", "ev1"]);
        assert_eq!(acct_replay.method, Post);
        assert_eq!(
            acct_replay.path,
            "/api/v1/inbound-webhooks/events/ev1/replay"
        );
    }
}
