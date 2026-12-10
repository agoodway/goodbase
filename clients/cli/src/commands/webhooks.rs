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
        operations: &[op("list", Get, "/admin/inbound-webhooks/handlers")],
    },
    Resource {
        name: "inbound-webhook-endpoints",
        summary: "Installation-wide inbound webhook endpoints (superadmin)",
        default: "list",
        help: include_str!("../../help/inbound-webhook-endpoints.txt"),
        operations: &[
            op("list", Get, "/admin/inbound-webhooks/endpoints"),
            op("get", Get, "/admin/inbound-webhooks/endpoints/{id}"),
            op("create", Post, "/admin/inbound-webhooks/endpoints").body(),
            op("update", Patch, "/admin/inbound-webhooks/endpoints/{id}").body(),
            op("delete", Delete, "/admin/inbound-webhooks/endpoints/{id}"),
            op(
                "secret",
                Get,
                "/admin/inbound-webhooks/endpoints/{id}/secret",
            ),
            op(
                "rotate-secret",
                Post,
                "/admin/inbound-webhooks/endpoints/{id}/secret/rotate",
            )
            .optional_body(),
        ],
    },
    Resource {
        name: "inbound-webhook-events",
        summary: "Received inbound webhook events and replay (superadmin)",
        default: "list",
        help: include_str!("../../help/inbound-webhook-events.txt"),
        operations: &[
            op("list", Get, "/admin/inbound-webhooks/events").query(),
            op("get", Get, "/admin/inbound-webhooks/events/{id}"),
            op("replay", Post, "/admin/inbound-webhooks/events/{id}/replay"),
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
    }
}
