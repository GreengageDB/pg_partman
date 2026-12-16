-- pg_partman in partman; pgTAP in public; BGW disabled.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path TO partman, public;
SET LOCAL TIME ZONE 'UTC';
SELECT plan(13);
SELECT is(
    format('SELECT partman.__copy_table(%L, %L, %L, %L)'
        , format('ONLY %I.%I', 'quote schema', 'source''s')
        , format('%I.%I', 'quote schema', 'target''s')
        , 'id,"customer''s name"'
        , 'id > 0'),
    $$SELECT partman.__copy_table('ONLY "quote schema"."source''s"', '"quote schema"."target''s"', 'id,"customer''s name"', 'id > 0')$$,
    'SQL construction escapes qualified names and text fragments containing apostrophes');
CREATE SCHEMA partman_quote_sync;

-- Time migration: default -> temporary storage -> new partition.
CREATE TABLE partman_quote_sync.events (
    id integer NOT NULL,
    ts timestamptz NOT NULL,
    "customer's name" text
) DISTRIBUTED BY (id) PARTITION BY RANGE (ts);
SELECT partman.create_partition('partman_quote_sync.events', 'ts', '1 day',
    p_start_partition := date_trunc('day', current_timestamp)::text,
    p_premake := 4, p_jobmon := false);
INSERT INTO partman_quote_sync.events VALUES
    (1, date_trunc('day', current_timestamp) + interval '10 days 1 hour', 'John'),
    (2, date_trunc('day', current_timestamp) + interval '10 days 2 hours', 'Peter');
SELECT is((SELECT count(*) FROM partman_quote_sync.events_default), 2::bigint,
    'Time: two rows initially in default');
SELECT lives_ok($$SELECT partman.partition_data_time('partman_quote_sync.events')$$,
    'Time: migrate default with quoted column');
SELECT is_empty($$SELECT * FROM partman_quote_sync.events_default$$,
    'Time: default emptied');
SELECT bag_eq($$SELECT id, ts, "customer's name" FROM partman_quote_sync.events$$,
    $$VALUES (1, date_trunc('day', current_timestamp) + interval '10 days 1 hour', 'John'::text),
             (2, date_trunc('day', current_timestamp) + interval '10 days 2 hours', 'Peter'::text)$$,
    'Time: all original rows preserved');

-- Time migration: external source -> existing partition (third helper call).
CREATE TABLE partman_quote_sync.source (LIKE partman_quote_sync.events)
    DISTRIBUTED BY (id);
INSERT INTO partman_quote_sync.source VALUES
    (3, date_trunc('day', current_timestamp) + interval '1 hour', 'Alice');
SELECT lives_ok($$SELECT partman.partition_data_time('partman_quote_sync.events',
    p_source_table := 'partman_quote_sync.source')$$,
    'Time: migrate external source with quoted column');
SELECT is_empty($$SELECT * FROM partman_quote_sync.source$$,
    'Time: external source emptied');
SELECT bag_eq($$SELECT id, ts, "customer's name" FROM partman_quote_sync.events WHERE id = 3$$,
    $$VALUES (3, date_trunc('day', current_timestamp) + interval '1 hour', 'Alice'::text)$$,
    'Time: external source row preserved');

-- Undo: independent ID partition set, not dependent on preceding migration.
CREATE TABLE partman_quote_sync.undo_root (
    id integer NOT NULL, "customer's name" text
) DISTRIBUTED BY (id) PARTITION BY RANGE (id);
SELECT partman.create_partition('partman_quote_sync.undo_root', 'id', '100',
    p_start_partition := '0', p_premake := 1, p_jobmon := false);
CREATE TABLE partman_quote_sync.undo_target (LIKE partman_quote_sync.undo_root)
    DISTRIBUTED BY (id);
INSERT INTO partman_quote_sync.undo_root VALUES (1, 'John'), (2, 'Peter');
SELECT lives_ok($$SELECT partman.undo_partition('partman_quote_sync.undo_root',
    'partman_quote_sync.undo_target', p_loop_count := 20, p_keep_table := false)$$,
    'Undo: ID migration with quoted column');
SELECT bag_eq($$SELECT * FROM partman_quote_sync.undo_target$$,
    $$VALUES (1, 'John'::text), (2, 'Peter'::text)$$,
    'Undo: all original rows preserved');
SELECT is_empty($$SELECT * FROM partman_quote_sync.undo_root$$,
    'Undo: original table empty');
SELECT is_empty($$SELECT * FROM partman.part_config
    WHERE parent_table = 'partman_quote_sync.undo_root'$$,
    'Undo: configuration removed');
SELECT is((SELECT count(*) FROM pg_inherits
    WHERE inhparent = 'partman_quote_sync.undo_root'::regclass), 0::bigint,
    'Undo: no partitions remain');
SELECT * FROM finish();
ROLLBACK;
