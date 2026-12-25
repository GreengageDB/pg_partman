-- pg_partman in partman; pgTAP in public; BGW disabled.
-- Run via pg_prove/psql in autocommit mode: CALL commits internally.
\set ON_ERROR_STOP on
SET search_path TO partman, public;
SET TIME ZONE 'UTC';
SELECT plan(7);
CREATE SCHEMA partman_format_async;
CREATE TABLE partman_format_async.events (
    id integer NOT NULL, ts timestamptz NOT NULL, v text
) DISTRIBUTED BY (id) PARTITION BY RANGE (ts);
SELECT partman.create_partition('partman_format_async.events', 'ts', '1 day',
    p_start_partition := date_trunc('day', current_timestamp)::text,
    p_premake := 4, p_jobmon := false);
CREATE TEMP TABLE format_expected (LIKE partman_format_async.events) DISTRIBUTED BY (id);
INSERT INTO format_expected VALUES
    (1, date_trunc('day', current_timestamp) + interval '10 days', 'John'),
    (2, date_trunc('day', current_timestamp) + interval '10 days 1 hour', 'Peter'),
    (3, date_trunc('day', current_timestamp) + interval '10 days 6 hours', 'Alice'),
    (4, date_trunc('day', current_timestamp) + interval '11 days', 'Bob');
INSERT INTO partman_format_async.events SELECT * FROM format_expected;
SELECT is((SELECT count(*) FROM partman_format_async.events_default), 4::bigint,
    'Async format: four rows initially in default');
CREATE FUNCTION public.format(text, text, text)
RETURNS text
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'user-defined format() was called';
END;
$$;
CALL partman.partition_data_async('partman_format_async.events',
    p_loop_count := 1, p_interval := '6 hours', p_wait := 0);
SELECT is((SELECT count(*) FROM partman_format_async.events_default), 2::bigint,
    'Async format: first batch removed from default');
SELECT bag_eq($$SELECT * FROM partman_format_async.partman_tmp_storage_events$$,
    $$SELECT * FROM format_expected WHERE id IN (1, 2)$$,
    'Async format: first batch copied to temporary storage');
CALL partman.partition_data_async('partman_format_async.events',
    p_interval := '6 hours', p_wait := 0);
SELECT is_empty($$SELECT * FROM partman_format_async.events_default$$,
    'Async format: default emptied');
SELECT bag_eq($$SELECT * FROM partman_format_async.events$$,
    $$SELECT * FROM format_expected$$, 'Async format: all original rows preserved');
SELECT ok(to_regclass('partman_format_async.partman_tmp_storage_events') IS NULL,
    'Async format: temporary storage removed');
SELECT is_empty($$SELECT * FROM partman.part_config
    WHERE parent_table = 'partman_format_async.events'
      AND async_partitioning_in_progress IS NOT NULL$$,
    'Async format: progress flag cleared');
DROP FUNCTION public.format(text, text, text);
SELECT * FROM finish();
SELECT partman.config_cleanup('partman_format_async.events');
DROP SCHEMA partman_format_async CASCADE;
