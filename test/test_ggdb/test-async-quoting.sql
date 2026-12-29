-- pg_partman in partman; pgTAP in public; BGW disabled.
-- Run via pg_prove/psql in autocommit mode: CALL commits internally.
-- Use a fresh test database or clean up the dedicated schema after a failed run.
\set ON_ERROR_STOP on
SET search_path TO partman, public;
SET TIME ZONE 'UTC';
SELECT plan(7);
CREATE SCHEMA partman_quote_async;
CREATE TABLE partman_quote_async.events (
    id integer NOT NULL, ts timestamptz NOT NULL, "customer's name" text
) DISTRIBUTED BY (id) PARTITION BY RANGE (ts);
SELECT partman.create_partition('partman_quote_async.events', 'ts', '1 day',
    p_start_partition := date_trunc('day', current_timestamp)::text,
    p_premake := 4, p_jobmon := false);
-- Preserve exact input across the internal commits and possible midnight rollover.
CREATE TEMP TABLE quote_expected (LIKE partman_quote_async.events) DISTRIBUTED BY (id);
INSERT INTO quote_expected VALUES
    (1, date_trunc('day', current_timestamp) + interval '10 days', 'John'),
    (2, date_trunc('day', current_timestamp) + interval '10 days 1 hour', 'Peter'),
    (3, date_trunc('day', current_timestamp) + interval '10 days 6 hours', 'Alice'),
    (4, date_trunc('day', current_timestamp) + interval '11 days', 'Bob');
INSERT INTO partman_quote_async.events SELECT * FROM quote_expected;
SELECT is((SELECT count(*) FROM partman_quote_async.events_default), 4::bigint,
    'Async: four rows initially in default');
-- Do not wrap CALL in lives_ok() or BEGIN: procedure commits internally.
CALL partman.partition_data_async('partman_quote_async.events',
    p_loop_count := 1, p_interval := '6 hours', p_wait := 0);
SELECT is((SELECT count(*) FROM partman_quote_async.events_default), 2::bigint,
    'Async: first batch removed from default');
SELECT bag_eq($$SELECT * FROM partman_quote_async.partman_tmp_storage_events$$,
    $$SELECT * FROM quote_expected WHERE id IN (1, 2)$$,
    'Async: first batch copied to temporary storage');
-- Resume and complete the migration (including storage -> real partitions).
CALL partman.partition_data_async('partman_quote_async.events',
    p_interval := '6 hours', p_wait := 0);
SELECT is_empty($$SELECT * FROM partman_quote_async.events_default$$,
    'Async: default emptied');
SELECT bag_eq($$SELECT * FROM partman_quote_async.events$$,
    $$SELECT * FROM quote_expected$$, 'Async: all original rows preserved');
SELECT ok(to_regclass('partman_quote_async.partman_tmp_storage_events') IS NULL,
    'Async: temporary storage removed');
SELECT is_empty($$SELECT * FROM partman.part_config
    WHERE parent_table = 'partman_quote_async.events'
      AND async_partitioning_in_progress IS NOT NULL$$,
    'Async: progress flag cleared');
SELECT * FROM finish();
SELECT partman.config_cleanup('partman_quote_async.events');
DROP SCHEMA partman_quote_async CASCADE;
