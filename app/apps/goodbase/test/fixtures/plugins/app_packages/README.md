# Host compatibility fixtures

Run these from `app/` with dependencies fetched.

- `bash apps/goodbase/test/fixtures/plugins/app_packages/synthetic.sh` checks a standalone Hex package in a disposable host before and after removal.
- [Domain checks](domain/inventory.md) validate MCP permissions for the optional umbrella apps.
- `bash apps/goodbase/test/fixtures/plugins/app_packages/umbrella.sh` runs the umbrella checks from committed files in a disposable PostgreSQL cluster. Install PostgreSQL with pgvector, OpenSSL and the build tools first.
- `bash apps/goodbase/test/fixtures/plugins/app_packages/live.sh` exercises Search against pgvector in a private test cluster.

The optional app subdirectories contain configuration and assertion examples for host integrations. Standalone plugins maintain their own consumer fixtures.
