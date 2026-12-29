# Goodbase — JS/TS Packages & CLI Reference

Authoring and maintenance rules for `packages/*` and `clients/cli`.

## Bun Workspace Packages (`packages/*`)

All reusable upstream GoodBase JS/TS client code lives in Bun workspace packages under `packages/*`, managed by the repo-root Bun workspace (`package.json`, `bun.lock`, `biome.json`). The standalone web starter consumes these packages instead of re-implementing GoodBase plumbing.

### Package Map & Acyclic Dependency Direction

Dependencies must remain strictly acyclic:

```text
@agoodway/goodbase-theme        -> (no workspace deps, no React)
@agoodway/goodbase-ui           -> @agoodway/goodbase-theme, react
@agoodway/goodbase-api-client   -> (no workspace deps, no React)
@agoodway/goodbase-react        -> @agoodway/goodbase-api-client, react, @tanstack/react-query
@agoodway/goodbase-search-react -> @agoodway/goodbase-react, @agoodway/goodbase-ui, react, @tanstack/react-query
@agoodway/goodbase-webmcp       -> (no workspace deps, no React)
@agoodway/goodbase-webmcp-react -> @agoodway/goodbase-webmcp, react
```

#### `packages/theme` (`@agoodway/goodbase-theme`)
- **Owns**: `DESIGN.md` CSS custom properties (`tokens.css`), GoodBase `.gb-*` component CSS (`components.css`), and browser theme-preference helpers (`src/index.ts`).
- **Constraints**:
  - Zero React or framework dependencies.
  - Keep `tokens.css` in lockstep with `app/apps/goodbase_web/assets/css/app.css`. `theme.test.ts` enforces exact parity and fails `bun run test` on drift.
  - Follow [`DESIGN.md`](../../../../DESIGN.md) when adding or modifying visual tokens or `.gb-*` component classes.

#### `packages/api-client` (`@agoodway/goodbase-api-client`)
- **Owns**: Framework-agnostic API, auth, realtime, and formatting primitives:
  - Generated OpenAPI SDK (`src/generated/**`, driven by `openapi.json` and `openapi-ts.config.ts`)
  - Authenticated client factory (`src/client.ts`)
  - OAuth 2.1 + PKCE (`S256`) helpers (`src/oauth.ts`) and token/session persistence (`src/auth_store.ts`)
  - Typed API errors (`src/errors.ts`)
  - Phoenix Channels socket wrapper (`src/socket.ts`)
  - Shared display formatters (`src/format.ts`)
- **Constraints**:
  - Zero React, router, or DOM-framework dependencies (browser Web Crypto / `fetch` / `localStorage` / `sessionStorage` are fine where guarded or standard).
  - Never hand-edit `src/generated/**`; run `just spec-web` from repo root to refresh `openapi.json` and regenerate the SDK after `/api/v1` changes.

#### `packages/react` (`@agoodway/goodbase-react`)
- **Owns**: React + TanStack Query + Phoenix Channels bindings:
  - `AuthProvider`, `useAuth` (`src/auth.tsx`)
  - `RealtimeProvider`, `useSocket`, `useSocketStatus` (`src/realtime.tsx`)
  - `useChannel` (`src/use_channel.ts`)
  - `createGoodBaseQueryClient` (`src/query_client.ts`)
- **Constraints**:
  - May depend on `@agoodway/goodbase-api-client`, `react`, and `@tanstack/react-query` (keep `react` and `@tanstack/react-query` as `peerDependencies`).
  - Must remain **router-agnostic** and **UI-agnostic** — do not import TanStack Router or `@agoodway/goodbase-ui`.

#### `packages/ui` (`@agoodway/goodbase-ui`)
- **Owns**: Router-agnostic `DESIGN.md` React components (`PageHeader`, `Panel`, `Button`, `StatusBadge`, `Tag`, `Notice`, `DetailList`, `EmptyState`, `ThemeToggle`, `AccountSwitcher`) and `styles.css`.
- **Constraints**:
  - May depend only on `@agoodway/goodbase-theme` and `react` (peer dependency).
  - Must remain **router-agnostic** and **API-client-agnostic** — accept structural props (e.g. `AccountSummary` `{ id, name, slug }`) and callbacks rather than importing TanStack Router, `@agoodway/goodbase-api-client`, or `@agoodway/goodbase-react`.
  - Keep `@import "@agoodway/goodbase-theme/components.css";` and `@source "./src";` in `packages/ui/styles.css` so Tailwind CSS v4 scans utility classes used in `packages/ui/src/**` when imported by downstream apps.

#### `packages/search-react` (`@agoodway/goodbase-search-react`)
- **Owns**: Search controls that join the React hooks to the UI components: `ResourceSearch`, `ResourceAutocomplete`, and `RelatedRecords`.

#### `packages/webmcp` (`@agoodway/goodbase-webmcp`)
- **Owns**: The browser WebMCP host adapter (`browserHost`) and tool registry (`createRegistry`), written in plain JavaScript with hand-written types in `src/index.d.ts`.
- **Constraints**: Zero React or workspace dependencies. Phoenix vendors these files; follow the [WebMCP guide](../../../../docs/mcp/webmcp.md) after changing them.

#### `packages/webmcp-react` (`@agoodway/goodbase-webmcp-react`)
- **Owns**: `WebMCPProvider`, `useWebMCPTool`, and `useWebMCPWrite`.
- **Constraints**: May depend only on `@agoodway/goodbase-webmcp` and `react` (peer dependency).

### Package Conventions
- Export every public symbol from the package's `src/index.ts` and declare non-code entrypoints (CSS) in `package.json` `exports`.
- Formatting and linting are governed by repo-root `biome.json` (`bun run format`).

See [standalone client templates](../../../../docs/clients/templates.md) for consumer repositories.

## Admin CLI (`clients/cli`)

- This is the CLI for product owners and superadmins. Customer-facing starter work belongs in the `agoodway/goodbase-cli` template.
- Upstream commands live in `clients/cli/src/commands/base.rs`.
- `clients/cli/src/commands/app.rs` belongs to the user app — upstream ships it empty and never edits it.
- Any new `/api/v1` route needs `just cli spec` to refresh `clients/cli/openapi.json` and a matching command in `base.rs`; a test fails until both are done.
- `just cli check` is the CLI verification gate.
