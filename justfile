# Project automation recipes
# Recipes run from the Elixir umbrella.
set working-directory := 'app'

# The command-line client: `just cli <recipe>`, such as `just cli check`.
mod? cli 'clients/cli'

# List available recipes
default:
    @just --list

# Install dependencies and set up the database and assets
setup:
    mix setup

# Start development server
up:
    mix phx.server

# Print the port this checkout's dev server uses
port:
    @bash scripts/dev_port.sh

# Configure workspace MCP clients explicitly (see docs/runtime/mcp-setup.md)
[positional-arguments]
mcp *args:
    @python3 -I scripts/setup_mcp.py "$@"

# Deploy to an environment from app/user_deploy.exs, such as `just deploy production`
[positional-arguments]
deploy environment="":
    @cd ../tools/goodbase_deploy_cli && mix run --no-start -e 'GoodBase.Deploy.CLI.main(["deploy" | System.argv()])' -- "$@"

# Create the signing key and records directory for an environment
[positional-arguments]
deploy-init environment="":
    @cd ../tools/goodbase_deploy_cli && mix run --no-start -e 'GoodBase.Deploy.CLI.main(["init" | System.argv()])' -- "$@"

# Continue an interrupted deployment
[positional-arguments]
deploy-resume environment id:
    @cd ../tools/goodbase_deploy_cli && mix run --no-start -e 'GoodBase.Deploy.CLI.main(["resume" | System.argv()])' -- "$@"

# Show the current deployment
[positional-arguments]
deploy-status environment="":
    @cd ../tools/goodbase_deploy_cli && mix run --no-start -e 'GoodBase.Deploy.CLI.main(["status" | System.argv()])' -- "$@"

# Check the live servers against the current deployment
[positional-arguments]
deploy-verify environment="":
    @cd ../tools/goodbase_deploy_cli && mix run --no-start -e 'GoodBase.Deploy.CLI.main(["verify" | System.argv()])' -- "$@"

# Redeploy the image of an earlier deployment
[positional-arguments]
deploy-rollback environment id:
    @cd ../tools/goodbase_deploy_cli && mix run --no-start -e 'GoodBase.Deploy.CLI.main(["rollback" | System.argv()])' -- "$@"

# Run tests
test:
    mix test

# Test the repo and worktree scripts
test-scripts:
    python3 -B -m unittest discover -s scripts/tests
    python3 -B -m unittest discover -s ../scripts/tests

# Sync the Cloudflare security-audit skill into .agents/skills and .claude/skills
sync-security-audit ref="":
    bash {{quote(justfile_directory() + "/scripts/sync_security_audit_skill.sh")}} {{ if ref != "" { quote(ref) } else { "" } }}

# Export the product client contract bundle (openapi.app.json, optional search.gen.ts, manifest.json)
[no-cd]
export-client-contract output_dir module="GoodBaseWeb.ApiSpec":
    bash {{quote(justfile_directory() + "/scripts/export_client_contract.sh")}} {{quote(output_dir)}} {{quote(module)}}

# Export a single registered plugin's OpenAPI contract bundle
[no-cd]
export-plugin-contract plugin_id output_dir module="GoodBaseWeb.ApiSpec":
    bash {{quote(justfile_directory() + "/scripts/export_plugin_contract.sh")}} {{quote(plugin_id)}} {{quote(output_dir)}} {{quote(module)}}

# Regenerate the upstream TypeScript SDK snapshot (packages/api-client/openapi.json) from GoodBaseWeb.ApiSpec
spec-web module="GoodBaseWeb.ApiSpec":
    GOODBASE_APPS=goodbase,goodbase_web,goodbase_issues,goodbase_runtime,goodbase_support,goodbase_analytics,goodbase_webhooks,goodbase_realtime,goodbase_search PORT=4000 PHX_HOST=localhost mix goodbase.openapi.export --scope upstream --spec {{quote(module)}} ../packages/api-client/openapi.json
    cd .. && formatted=$(bunx biome format --stdin-file-path=snapshot.json < packages/api-client/openapi.json) && printf "%s\n" "$formatted" > packages/api-client/openapi.json
    cd .. && bun run --cwd packages/api-client generate

# Regenerate the upstream Swift SDK snapshot (sdks/swift/Sources/GoodBaseAPI/openapi.json)
spec-swift module="GoodBaseWeb.ApiSpec":
    GOODBASE_APPS=goodbase,goodbase_web,goodbase_issues,goodbase_runtime,goodbase_support,goodbase_analytics,goodbase_webhooks,goodbase_realtime,goodbase_search PORT=4000 PHX_HOST=localhost mix goodbase.openapi.export --scope upstream --spec {{quote(module)}} ../sdks/swift/Sources/GoodBaseAPI/openapi.json
    cd .. && bun packages/api-client/bin/goodbase-codegen-swift.ts sdks/swift/Sources/GoodBaseAPI

# Run quality checks
check:
    mix check

# Run upstream CI checks and lock hygiene with all optional apps selected.
check-all:
    GOODBASE_APPS=all mix check

# Run a benchmark command (see tools/goodbase_bench/README.md)
[no-exit-message]
[positional-arguments]
bench *args:
    #!/usr/bin/env bash
    set -eu
    case "${1:-}" in
      setup) if (( $# == 1 )); then
        cd ../tools/goodbase_bench
        export MIX_ENV=dev
        mix deps.get --check-locked && mix deps.compile || exit 4
        exit 0
      fi ;;
    esac
    exec elixir ../tools/goodbase_bench/bin/bench.exs "$@"

# Compile the project
build:
    mix compile

# Clean build artifacts
clean:
    mix clean
    rm -rf _build deps
