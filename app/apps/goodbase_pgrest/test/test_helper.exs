# Ensure GoodBaseWeb.Endpoint is started for pre-parser HTTP integration tests.
{:ok, _} = Application.ensure_all_started(:goodbase_web)

ExUnit.start()
Ecto.Adapters.SQL.Sandbox.mode(GoodBase.Repo, :manual)

# Create disposable test-only tables and SQL functions without touching
# production migrations.
Ecto.Adapters.SQL.Sandbox.unboxed_run(GoodBase.Repo, fn ->
  GoodBase.Repo.query!("""
  CREATE TABLE IF NOT EXISTS gb_rest_test_projects (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name text NOT NULL,
    account_id uuid NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
    updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
  )
  """)

  GoodBase.Repo.query!("""
  CREATE TABLE IF NOT EXISTS gb_rest_test_tasks (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    title text NOT NULL,
    status text NOT NULL DEFAULT 'open',
    secret_note text,
    deleted_at timestamp(0) without time zone,
    project_id uuid REFERENCES gb_rest_test_projects(id) ON DELETE CASCADE,
    account_id uuid NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
    updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
  )
  """)

  GoodBase.Repo.query!("""
  CREATE TABLE IF NOT EXISTS gb_rest_test_public_items (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    label text NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
    updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
  )
  """)

  GoodBase.Repo.query!("""
  CREATE OR REPLACE FUNCTION public.gb_rest_test_echo(msg text)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  AS $$ SELECT msg; $$
  """)

  GoodBase.Repo.query!("""
  CREATE OR REPLACE FUNCTION public.gb_rest_test_join_tags(VARIADIC tags text[])
  RETURNS text
  LANGUAGE sql
  VOLATILE
  AS $$ SELECT array_to_string(tags, ','); $$
  """)

  GoodBase.Repo.query!("""
  CREATE OR REPLACE FUNCTION public.gb_rest_test_introspected(val integer)
  RETURNS integer
  LANGUAGE sql
  IMMUTABLE
  AS $$ SELECT val * 2; $$
  """)

  # Warm PgRest.Catalog outside Ecto Sandbox transactions so its transaction-local
  # empty search_path cannot leak into shared sandbox transactions during tests.
  _ = PgRest.Catalog.facts(GoodBase.Repo)

  for table <- ~w(gb_rest_test_projects gb_rest_test_tasks gb_rest_test_public_items) do
    _ = PgRest.Catalog.column_types(GoodBase.Repo, "public", table)
    _ = PgRest.Catalog.column_categories(GoodBase.Repo, "public", table)
    _ = PgRest.Catalog.column_defaults(GoodBase.Repo, "public", table)
  end
end)
