# Host domain configuration

From `app/`, run `GOODBASE_APPS=all MIX_ENV=test mix run --no-start apps/goodbase/test/fixtures/plugins/app_packages/domain/smoke.exs`. This validates the 24 MCP grants for Search, Issues, Support and Analytics in each configuration environment.

Use only the dependencies installed in your host. Merge registration policies with the host’s policies and bind each to its actual plugin ID, component key and policy name. Packages cannot choose their own grants.
