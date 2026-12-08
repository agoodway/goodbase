//! The commands that come with the starter. Upstream maintains this file:
//! put your own commands in `app.rs`, so a rebase on upstream stays clean.

use super::{Method::Get, Resource, op};

pub const RESOURCES: &[Resource] = &[
    Resource {
        name: "me",
        summary: "Who the API key acts as",
        default: "get",
        help: include_str!("../../help/me.txt"),
        operations: &[op("get", Get, "/me").view(crate::format::me)],
    },
    Resource {
        name: "openapi",
        summary: "Print the API's OpenAPI document",
        default: "get",
        help: include_str!("../../help/openapi.txt"),
        operations: &[op("get", Get, "/openapi").public()],
    },
];
