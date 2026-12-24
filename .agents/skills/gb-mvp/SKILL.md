---
name: gb-mvp
description: Takes a product idea to a first working feature on Goodbase, then to a deployed app with its first person signed in. Writes a one-page brief, creates the product app if needed, generates the feature's records and pages, adds seed data, proves the flow with verify-goodbase, and deploys with the user's approval. Use when asked to build an MVP, a first version, a prototype or "the first feature" of a product idea in a Goodbase product repository. For open-ended exploration of an idea use gb-brainstorm; for setup alone use gb-setup.
---

# Idea to MVP on Goodbase

Take one idea to one finished job that a real person can do in the deployed app. Work in this order, and finish each step before the next: brief, app, feature, seeds, proof, deploy, first sign-in.

Work from the product repository root. If `origin` is `agoodway/goodbase`, this is upstream Goodbase, so stop and ask the user to make their product copy first (step 1 of `docs/getting-started.md`). Upstream never ships `app/config/user_app.exs`, `app/user_apps.exs`, `app/user_deploy.exs` or a product app.

## 1. Brief

When the idea is still vague, such as "something for my team's requests", explore it with `gb-brainstorm` first and come back with what became clear.

Write the brief to `docs/mvp-brief.md` and show it to the user. Keep it to one page, with these parts in this order:

- **User**: one kind of person, in a sentence, such as "an office manager at a 20-person company".
- **Job**: the one thing they finish, as a verb and an end state, such as "log a repair request and see it in the open list". This is the only flow the MVP builds.
- **Records**: at most two record types, each with its fields as `name:type`, such as `Request title:string details:text urgent:boolean`. Every record belongs to an account, which Goodbase adds. Use the generator's types: `string`, `text`, `integer`, `float`, `decimal`, `boolean`, `date` and `utc_datetime`. Every field is required and records cannot reference each other yet, so pick a job that one record type can hold, such as a request with an `urgent:boolean` instead of a separate priority record.
- **Seed data**: three to five realistic records for the seeded `Acme Corp` account.
- **Left out**: what someone will ask for that this version skips, such as email alerts, payments, assignment, a mobile app or a public page.
- **Done when**: the verify-goodbase journey that proves the job, such as "a member of Acme Corp creates a request and sees it listed; a member of Globex does not see it".

Ask the user to confirm or change the brief, then build exactly what it says. Move a new request that is not in the brief to **Left out** unless the user says it replaces something.

## 2. App

Look for a product app: a directory in `app/apps/` whose name does not start with `goodbase`. If there is none, follow `gb-setup` for its Preflight, PostgreSQL and Product steps (Product step 1 runs `mix goodbase.gen.app`), and leave its review, CI and update steps for later. Keep the default optional apps unless the brief's job needs one, such as `goodbase_payments` for taking payment. Ask the user for the app name and display name only if the brief does not suggest one.

## 3. Feature

From `app/`, generate each record type in the brief with `mix goodbase.gen.resource`, for example:

```sh
mix goodbase.gen.resource Request title:string details:text urgent:boolean --app my_app
```

Add `--api` for JSON API routes and `--mcp` for MCP tools only when the brief's job needs them. `mix help goodbase.gen.resource` lists every option. The generator only creates files, then prints router lines and a config block: merge them where its output says, keeping what is already there. Then run `mix ecto.migrate` and the app's tests with `mix test apps/<app>/test`, which takes seconds where `just test` runs every upstream suite.

Use `mix goodbase.gen.resource` instead of `mix phx.gen.live` or hand-written contexts. `phx.gen.live` crashes in a Goodbase app and writes code with no `account_id` or permission checks, so one account could see another's data. When the job needs something the generator does not write, edit the generated files, and read the matching section of `app/AGENTS.md` first.

## 4. Seeds

Write the brief's seed records to `app/apps/<app>/priv/repo/seeds.exs`. Goodbase runs it after its own seeds, which create `user@example.com` and the `Acme Corp` and `Globex Industries` accounts. Find Acme with `GoodBase.Accounts.get_account_by_slug("acme-corp")`. Insert each record with the generated schema's changeset and `GoodBase.Repo`, setting `account_id` yourself, because the generated context functions need a signed-in scope that seeds do not have. Skip records that already exist, found with `Repo.get_by/2`, because `just setup` and every verify-goodbase launch run seeds again. Put nothing in Globex, so the proof can show account separation.

## 5. Proof

Load `verify-goodbase` and run the brief's **Done when** journey in a fresh instance: sign in as the seed user, open the page in Acme Corp, see the seed records, finish the job, and check that Globex does not show the new record. Also drive the API or MCP entry points when you generated them. Fix what fails and run the journey again. Then run `just check`. When only upstream Goodbase tests fail, tell the user which ones instead of editing upstream files.

Tell the user what the journey showed, with its screenshots, and commit the product's changes once they agree. A deploy uploads the committed checkout and refuses uncommitted changes.

## 6. Deploy

A deploy creates paid Fly resources and a public site, so ask the user before running any `fly` or `just deploy` command. Name what will happen: the Fly app and Postgres database to create, the secrets to set, the environment name, and the public host. Wait for a yes.

Follow "Deploy to Fly.io or Docker" in `docs/getting-started.md`, and `docs/operations/deployment.md` for the machine setup and recovery. In short, from the repository root:

1. Set the app name and `PHX_HOST` in `app/fly.toml`, create the Fly app and its Postgres database, and set the secrets the guide lists.
2. List the environment in `app/user_deploy.exs`, such as `[production: [provider: :fly]]`, and commit it. There is no default environment.
3. Run `just deploy-init production` once, then run the `fly secrets set` command it prints to give the app its public key. That command needs the Fly app from item 1.
4. Set `FLY_API_TOKEN`, run `fly auth docker`, then run `just deploy production` and `just deploy-verify production`. Deploy only through `just deploy`; once the app holds a deploy key, a plain `fly deploy` cannot replace the coordinator.

The coordinated deploy has not yet been run against real Fly. When a step fails, stop and show the user the exact output instead of working around the coordinator, and report the deploy as done only after `just deploy-verify` passes.

## 7. First sign-in

The starter `app/fly.toml` disables email, so nobody can sign up by email yet. Give the user this command to run in their own terminal, with their email and the Fly app name:

```sh
fly ssh console --app my-app -C "/app/bin/create-superadmin you@example.com"
```

It creates a superadmin and an account they own, named after the product unless a second argument names it, then prints a one-time sign-in link that lasts 15 minutes. The link signs anyone in as the superadmin, so keep it out of commits, issues, pull requests, artifacts, logs and shared channels. If the user asks you to run the command, give the link only to that user and tell them it expires.

End by telling the user the public URL, what the first person can do, and the brief's **Left out** list as candidates for the next feature.
