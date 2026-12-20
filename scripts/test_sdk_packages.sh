#!/usr/bin/env bash
# Pack all 7 @agoodway/goodbase-* TypeScript packages, serve them from a local
# temporary HTTP registry on 127.0.0.1, install them into an empty consumer
# outside the workspace with a fresh cache, and verify TypeScript compilation,
# component rendering, Tailwind v4 CSS utility scanning, and both Web and Swift
# OpenAPI code generators.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/gb_sdk_packages_XXXXXX")"
TARBALLS="$WORK/tarballs"
CONSUMER="$WORK/consumer"
CACHE_DIR="$WORK/bun-cache"
PORT_FILE="$WORK/registry.port"
REGISTRY_PID=""

mkdir -p "$TARBALLS" "$CONSUMER" "$CACHE_DIR"

cleanup() {
  if [[ -n "$REGISTRY_PID" ]]; then
    kill "$REGISTRY_PID" 2>/dev/null || true
    wait "$REGISTRY_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

# Pack in dependency order
PACKAGES=(theme webmcp api-client ui webmcp-react react search-react)

echo "=== [1/4] Packing 7 @agoodway/goodbase-* packages ==="
for pkg in "${PACKAGES[@]}"; do
  (
    cd "$REPO_ROOT/packages/$pkg"
    bun pm pack --destination "$TARBALLS" --quiet
  )
done

# Verify every packed manifest has no workspace: protocol and is not private
python3 - "$TARBALLS" <<'PY'
import glob, hashlib, json, subprocess, sys

for tgz in sorted(glob.glob(f"{sys.argv[1]}/*.tgz")):
    raw = subprocess.check_output(["tar", "-xOf", tgz, "package/package.json"], text=True)
    data = json.loads(raw)
    name = data["name"]
    version = data["version"]
    assert name.startswith("@agoodway/goodbase-"), f"unexpected package name: {name}"
    assert not data.get("private"), f"{name} is marked private"
    for section in ("dependencies", "peerDependencies", "optionalDependencies"):
        for dep, spec in (data.get(section) or {}).items():
            assert not str(spec).startswith("workspace:"), f"{name} has unresolved workspace dep {dep}: {spec}"
    sha = hashlib.sha256(open(tgz, "rb").read()).hexdigest()
    print(f"  OK {name}@{version} (sha256:{sha[:16]}...)")
PY

echo "=== [2/4] Starting local temporary npm registry ==="
bun "$REPO_ROOT/scripts/local_npm_registry.ts" "$TARBALLS" "$PORT_FILE" &
REGISTRY_PID=$!

for _ in $(seq 1 50); do
  if [[ -s "$PORT_FILE" ]]; then break; fi
  sleep 0.1
done
PORT="$(cat "$PORT_FILE")"
REGISTRY_URL="http://127.0.0.1:$PORT"

echo "=== [3/4] Installing packed packages in an empty isolated consumer ==="
cat > "$CONSUMER/bunfig.toml" <<TOML
[install.scopes]
"@agoodway" = "$REGISTRY_URL"
TOML

cat > "$CONSUMER/package.json" <<'JSON'
{
  "name": "sdk-consumer-smoke",
  "version": "0.1.0",
  "private": true,
  "type": "module",
  "dependencies": {
    "@agoodway/goodbase-api-client": "0.1.0-alpha.1",
    "@agoodway/goodbase-react": "0.1.0-alpha.1",
    "@agoodway/goodbase-search-react": "0.1.0-alpha.1",
    "@agoodway/goodbase-theme": "0.1.0-alpha.1",
    "@agoodway/goodbase-ui": "0.1.0-alpha.1",
    "@agoodway/goodbase-webmcp": "0.1.0-alpha.1",
    "@agoodway/goodbase-webmcp-react": "0.1.0-alpha.1",
    "@tanstack/react-query": "^5.75.0",
    "react": "^19.1.0",
    "react-dom": "^19.1.0"
  },
  "devDependencies": {
    "@tailwindcss/cli": "^4.1.0",
    "@types/bun": "^1.2.15",
    "@types/react": "^19.1.0",
    "@types/react-dom": "^19.1.0",
    "tailwindcss": "^4.1.0",
    "typescript": "^5.8.3"
  }
}
JSON

cat > "$CONSUMER/tsconfig.json" <<'JSON'
{
  "compilerOptions": {
    "target": "ES2022",
    "module": "ESNext",
    "moduleResolution": "bundler",
    "jsx": "react-jsx",
    "strict": true,
    "noEmit": true,
    "skipLibCheck": true
  },
  "include": ["src"]
}
JSON

mkdir -p "$CONSUMER/src" "$CONSUMER/fixture-web" "$CONSUMER/fixture-swift"

cat > "$CONSUMER/src/app.css" <<'CSS'
@import "tailwindcss";
@import "@agoodway/goodbase-theme/tokens.css";
@import "@agoodway/goodbase-ui/styles.css";
CSS

cat > "$CONSUMER/src/smoke.tsx" <<'TSX'
import { createClient } from "@hey-api/openapi-ts";
import { AuthStore } from "@agoodway/goodbase-api-client";
import { generateWeb } from "@agoodway/goodbase-api-client/generate-web";
import { swift } from "@agoodway/goodbase-api-client/codegen/swift";
import { createGoodBaseQueryClient } from "@agoodway/goodbase-react";
import { ResourceSearch } from "@agoodway/goodbase-search-react";
import { resolveTheme } from "@agoodway/goodbase-theme";
import { Button, StatusBadge } from "@agoodway/goodbase-ui";
import { createRegistry } from "@agoodway/goodbase-webmcp";
import { useWebMCPTool } from "@agoodway/goodbase-webmcp-react";
import { renderToStaticMarkup } from "react-dom/server";

const html = renderToStaticMarkup(
  <div>
    <Button variant="primary">Save</Button>
    <StatusBadge kind="primary" dot>Active</StatusBadge>
  </div>,
);
if (!html.includes("Save") || !html.includes("Active")) {
  throw new Error("Rendered UI markup missing expected text");
}

const store = new AuthStore({
  config: {
    goodbaseUrl: "https://example.test",
    oauthClientId: "demo",
    oauthScopes: "openid",
    redirectUri: "https://app.test/callback",
  },
  storage: null,
});
const qc = createGoodBaseQueryClient();
const theme = resolveTheme("dark");
const reg = createRegistry(null);
if (!store || !qc || theme !== "dark" || !reg || typeof ResourceSearch !== "function" || typeof useWebMCPTool !== "function") {
  throw new Error("SDK exports missing");
}

// Exercise generateWeb on a minimal fixture spec
const spec = {
  openapi: "3.0.0",
  info: { title: "Demo", version: "1.0.0" },
  paths: {
    "/api/v1/widgets": {
      get: {
        operationId: "DemoWeb.WidgetController.index",
        "x-access": {
          scope: "widgets:read",
        },
        "x-goodbase": {
          kind: "query",
          resource: "widgets",
        },
        responses: {
          "200": {
            description: "OK",
            content: {
              "application/json": {
                schema: { $ref: "#/components/schemas/WidgetList" },
              },
            },
          },
        },
      },
    },
  },
  components: {
    schemas: {
      WidgetList: {
        type: "object",
        properties: { data: { type: "array", items: { type: "string" } } },
        required: ["data"],
      },
    },
  },
};

await Bun.write("./fixture-web/openapi.json", JSON.stringify(spec));
await Bun.write("./fixture-swift/openapi.json", JSON.stringify(spec));

await createClient({
  input: "./fixture-web/openapi.json",
  output: { path: "./fixture-web/generated", clean: true },
  plugins: ["@hey-api/typescript", "@hey-api/client-fetch", "@hey-api/sdk", "@tanstack/react-query"],
});
await generateWeb(spec, "./fixture-web/generated");

const genTs = await Bun.file("./fixture-web/generated/goodbase.gen.ts").text();
if (!genTs.includes("@agoodway/goodbase-api-client/operation-options")) {
  throw new Error("generateWeb did not emit @agoodway/goodbase-api-client/operation-options import");
}

// Verify importing swift helper works cleanly without running import.meta.main
const swiftRes = swift(spec);
if (!swiftRes.source.includes("public struct AccountOperations")) {
  throw new Error("swift helper did not emit AccountOperations");
}

console.log("CONSUMER_SMOKE_OK");
TSX

(
  cd "$CONSUMER"
  export BUN_INSTALL_CACHE_DIR="$CACHE_DIR"
  bun install

  echo "=== [4/4] Running typecheck, runtime smoke, CSS build, and Swift codegen bin ==="
  bun x tsc --noEmit
  bun run src/smoke.tsx

  # Build production Tailwind v4 CSS and verify @agoodway/goodbase-ui utility classes survive
  bun x @tailwindcss/cli -i src/app.css -o dist.css --minify
  grep -q "\.gb-btn" dist.css
  grep -q "\.divide-y" dist.css
  grep -q -- "--color-base-100" dist.css

  # Run packaged Swift codegen executable
  bun x goodbase-codegen-swift ./fixture-swift
  test -s ./fixture-swift/openapi-generator-config.yaml
  test -s ./fixture-swift/Operations.generated.swift
  grep -q "AccountOperations" ./fixture-swift/Operations.generated.swift
)

echo "ALL_SDK_PACKAGE_GATES_PASSED"
