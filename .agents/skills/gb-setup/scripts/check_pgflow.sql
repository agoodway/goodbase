\set ON_ERROR_STOP on
\if :{?require_cron}
\else
  \set require_cron off
\endif
BEGIN READ ONLY;
SET LOCAL gb_setup.phase = :'phase';
SET LOCAL gb_setup.target = :'target';
SET LOCAL gb_setup.require_cron = :'require_cron';

DO $check$
DECLARE
  phase text := current_setting('gb_setup.phase');
  target_db text := current_setting('gb_setup.target');
  scheduling_db text := current_setting('cron.database_name', true);
  missing text;
  cron_issue text;
BEGIN
  IF phase NOT IN ('pre', 'post') OR target_db = '' THEN
    RAISE EXCEPTION 'Specify phase pre or post and the target database name';
  END IF;
  IF target_db <> current_database() AND
     (phase = 'post' OR EXISTS (SELECT FROM pg_database WHERE datname = target_db)) THEN
    RAISE EXCEPTION 'Connect to % instead of %', target_db, current_database();
  END IF;

  SELECT string_agg(ext, ', ') INTO missing
  FROM unnest(ARRAY['citext', 'pg_trgm', 'pgcrypto']) AS ext
  WHERE CASE WHEN phase = 'pre'
    THEN NOT EXISTS (SELECT FROM pg_available_extensions WHERE name = ext)
    ELSE NOT EXISTS (SELECT FROM pg_extension WHERE extname = ext)
  END;
  IF missing IS NOT NULL THEN
    RAISE EXCEPTION 'Missing PostgreSQL extensions (%): %', phase, missing
      USING HINT = 'Install the server-matched PostgreSQL contrib package or enable these extensions with the provider, then run Goodbase migrations.';
  END IF;

  IF phase = 'post' THEN
    IF to_regprocedure('pgmq.create(text)') IS NULL OR to_regclass('pgmq.meta') IS NULL THEN
      RAISE EXCEPTION 'Missing PGMQ objects. Check the bundled install_pgmq migration.';
    END IF;
    IF to_regclass('pgflow.flows') IS NULL OR to_regprocedure('pgflow.flow_exists(text)') IS NULL THEN
      RAISE EXCEPTION 'Missing PgFlow objects. Check the setup_pgflow migration and its helpers.';
    END IF;
  END IF;

  IF NOT EXISTS (SELECT FROM pg_available_extensions WHERE name = 'pg_cron') THEN
    cron_issue := 'Install the pg_cron package matching the PostgreSQL server version';
  ELSIF NOT ('pg_cron' = ANY(regexp_split_to_array(current_setting('shared_preload_libraries'), '\s*,\s*'))) THEN
    cron_issue := 'Add pg_cron to shared_preload_libraries and restart PostgreSQL';
  ELSIF scheduling_db IS DISTINCT FROM target_db THEN
    cron_issue := format('cron.database_name is %L. Scheduling for %I requires that database to be the cron target', scheduling_db, target_db);
  ELSIF phase = 'post' AND NOT EXISTS (SELECT FROM pg_extension WHERE extname = 'pg_cron') THEN
    cron_issue := 'Have the database administrator enable pg_cron in the target database and verify job registrations';
  END IF;

  IF cron_issue IS NOT NULL THEN
    IF current_setting('gb_setup.require_cron')::boolean THEN
      RAISE EXCEPTION 'pg_cron required. %', cron_issue;
    END IF;
    RAISE NOTICE 'pg_cron is not usable in %, so PgFlow schedules recurring jobs from worker nodes. To use pg_cron instead: %', target_db, cron_issue;
  END IF;
  RAISE NOTICE 'PgFlow % checks passed for %', phase, target_db;
END
$check$;
ROLLBACK;
