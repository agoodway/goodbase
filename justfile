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

# Deploy to production
deploy:
    @echo "TODO: Configure deployment (no fly.toml, Dockerfile, or deploy.sh found)" && exit 1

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
