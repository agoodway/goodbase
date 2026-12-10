# Project automation recipes

# Recipes run from the Elixir umbrella.
set working-directory := 'app'

# The command-line client: `just cli <recipe>`, such as `just cli check`.
mod cli 'clients/cli'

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

# Deploy to production (Fly.io starter in app/fly.toml)
deploy:
    @if grep -q 'app = "your-app-name"' fly.toml; then \
        echo "Set your Fly app name and PHX_HOST in app/fly.toml first (see app/README.md)." >&2; \
        exit 1; \
    fi
    fly deploy

# Run tests
test:
    mix test

# Test the worktree scripts with stubbed database commands
test-scripts:
    python3 -B -m unittest discover -s scripts/tests

# Run quality checks
check:
    mix check

# Compile the project
build:
    mix compile

# Clean build artifacts
clean:
    mix clean
    rm -rf _build deps
