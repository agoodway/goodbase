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
    }
}
