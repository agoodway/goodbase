# Goodbase

Goodbase is a base repo: a starter that users clone to get a working web app, MCP server, OpenAPI API, and the rest of the plumbing a new product needs. It is an Elixir umbrella in `app_umbrella/`.

## Ownership boundary

The repo is split by who maintains the code, so that users can rebase on upstream to pull updates and bug fixes.

- **Upstream apps**: `apps/goodbase` and `apps/goodbase_web`. We maintain these. Users leave them unmodified.
- **User app**: a separate app the user adds under `apps/`. All of their product code lives there.

Every change to an upstream app must keep a user's rebase clean:

- Keep upstream apps generic. Product-specific behaviour belongs in the user app.
- When a user app needs to change upstream behaviour, give it an extension point in the upstream app (config, a behaviour, a plug, a router hook) and have the user app use that.
- Upstream apps never depend on a user app. The dependency runs from the user app to the upstream apps.

## Verification drivers

Drive verification runs in the agent's own session.
