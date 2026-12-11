-- ########## APPEND OPTIMIZED TESTS ##########
-- Additional tests:
    -- pre-created template table and passing to create_partition. Should allow indexes to be made for initial children.

\set ON_ERROR_ROLLBACK 1
\set ON_ERROR_STOP true

BEGIN;

SELECT set_config('search_path','partman, public',false);

SELECT plan(36);

CREATE SCHEMA partman_test;

CREATE OR REPLACE FUNCTION is_ao_column(p_table text) RETURNS bool AS
$$
DECLARE
    v_result bool;
BEGIN
    SELECT amname = 'ao_column' INTO v_result FROM pg_am WHERE oid = (SELECT relam FROM pg_class WHERE oid = p_table::regclass::oid);
    RETURN v_result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION check_column_compression(p_table text, p_attribute text, p_blocksize int, p_compresstype text, p_compresslevel int) RETURNS bool AS
$$
DECLARE
    v_blocksize int;
    v_compresstype text;
    v_compresslevel int;
BEGIN
    WITH options AS (
        SELECT attoptions FROM pg_attribute_encoding
                          WHERE attrelid = p_table::regclass::oid
                          AND attnum = (SELECT attnum FROM pg_attribute WHERE attrelid = p_table::regclass::oid AND attname = p_attribute)
    )
    SELECT
        max(value) FILTER (WHERE key = 'blocksize')::integer,
        max(value) FILTER (WHERE key = 'compresstype'),
        max(value) FILTER (WHERE key = 'compresslevel')::integer
    INTO
        v_blocksize,
        v_compresstype,
        v_compresslevel
    FROM (
        SELECT
            split_part(item, '=', 1) AS key,
            split_part(item, '=', 2) AS value
            FROM unnest((SELECT attoptions FROM options)) AS item
         ) AS options;
    IF v_blocksize = p_blocksize AND v_compresstype = p_compresstype AND p_compresslevel = v_compresslevel THEN
        RETURN TRUE;
    END IF;
    RETURN FALSE;
END;
$$ LANGUAGE plpgsql;

CREATE TABLE partman_test.id_taptest_table
(col1 numeric(9,2) NOT NULL
    , col2 text not null default 'stuff' encoding (compresslevel = 1)
    , col3 timestamptz not null DEFAULT now() encoding (compresslevel = 2)
    , col4 text encoding (compresslevel = 3)
    ) WITH (appendoptimized = true, orientation = column, blocksize = 65536, compresstype = zlib)
    PARTITION BY RANGE (col3);

-- Template table
CREATE TABLE partman_test.template_id_taptest_table (LIKE partman_test.id_taptest_table);

SELECT create_partition('partman_test.id_taptest_table', 'col3', '1 day', p_template_table := 'partman_test.template_id_taptest_table');

SELECT has_table('partman_test', 'id_taptest_table_p'||to_char(CURRENT_TIMESTAMP, 'YYYYMMDD'),
                 'Check id_taptest_table_p' || to_char(CURRENT_TIMESTAMP, 'YYYYMMDD') || ' exists');
SELECT has_table('partman_test', 'id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '1 day'::interval, 'YYYYMMDD'),
                 'Check id_taptest_table_p' || to_char(CURRENT_TIMESTAMP + '1 day'::interval, 'YYYYMMDD') || ' exists');
SELECT has_table('partman_test', 'id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '2 day'::interval, 'YYYYMMDD'),
                 'Check id_taptest_table_p' || to_char(CURRENT_TIMESTAMP + '2 day'::interval, 'YYYYMMDD') || ' exists');
SELECT has_table('partman_test', 'id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '4 day'::interval, 'YYYYMMDD'),
                 'Check id_taptest_table_p' || to_char(CURRENT_TIMESTAMP + '3 day'::interval, 'YYYYMMDD') || ' exists');
SELECT has_table('partman_test', 'id_taptest_table_default', 'Check id_taptest_table_default exists');
SELECT hasnt_table('partman_test', 'id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '5 day'::interval, 'YYYYMMDD'),
                 'Check id_taptest_table_p' || to_char(CURRENT_TIMESTAMP + '4 day'::interval, 'YYYYMMDD') || ' doesn''t exists yet');

SELECT ok(is_ao_column('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP, 'YYYYMMDD')),
          'Check for access method of partman_test.id_taptest_table_p0'||to_char(CURRENT_TIMESTAMP, 'YYYYMMDD'));
SELECT ok(is_ao_column('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '1 day'::interval, 'YYYYMMDD')),
          'Check for access method of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '1 day'::interval, 'YYYYMMDD'));
SELECT ok(is_ao_column('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '2 day'::interval, 'YYYYMMDD')),
          'Check for access method of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '2 day'::interval, 'YYYYMMDD'));
SELECT ok(is_ao_column('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '3 day'::interval, 'YYYYMMDD')),
          'Check for access method of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '3 day'::interval, 'YYYYMMDD'));
SELECT ok(is_ao_column('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '4 day'::interval, 'YYYYMMDD')),
          'Check for access method of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '4 day'::interval, 'YYYYMMDD'));
SELECT ok(is_ao_column('partman_test.id_taptest_table_default'), 'Check for access method of partman_test.id_taptest_table_default');

SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP, 'YYYYMMDD'), 'col1', 65536, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP, 'YYYYMMDD')||'.col1');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP, 'YYYYMMDD'), 'col2', 32768, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP, 'YYYYMMDD')||'.col2');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP, 'YYYYMMDD'), 'col3', 32768, 'zlib', 2),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP, 'YYYYMMDD')||'.col3');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP, 'YYYYMMDD'), 'col4', 32768, 'zlib', 3),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP, 'YYYYMMDD')||'.col4');

SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '1 day', 'YYYYMMDD'), 'col1', 65536, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '1 day', 'YYYYMMDD')||'.col1');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '1 day', 'YYYYMMDD'), 'col2', 32768, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '1 day', 'YYYYMMDD')||'.col2');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '1 day', 'YYYYMMDD'), 'col3', 32768, 'zlib', 2),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '1 day', 'YYYYMMDD')||'.col3');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '1 day', 'YYYYMMDD'), 'col4', 32768, 'zlib', 3),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '1 day', 'YYYYMMDD')||'.col4');

SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '2 day', 'YYYYMMDD'), 'col1', 65536, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '2 day', 'YYYYMMDD')||'.col1');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '2 day', 'YYYYMMDD'), 'col2', 32768, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '2 day', 'YYYYMMDD')||'.col2');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '2 day', 'YYYYMMDD'), 'col3', 32768, 'zlib', 2),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '2 day', 'YYYYMMDD')||'.col3');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '2 day', 'YYYYMMDD'), 'col4', 32768, 'zlib', 3),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '2 day', 'YYYYMMDD')||'.col4');

SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '3 day', 'YYYYMMDD'), 'col1', 65536, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '3 day', 'YYYYMMDD')||'.col1');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '3 day', 'YYYYMMDD'), 'col2', 32768, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '3 day', 'YYYYMMDD')||'.col2');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '3 day', 'YYYYMMDD'), 'col3', 32768, 'zlib', 2),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '3 day', 'YYYYMMDD')||'.col3');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '3 day', 'YYYYMMDD'), 'col4', 32768, 'zlib', 3),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '3 day', 'YYYYMMDD')||'.col4');

SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '4 day', 'YYYYMMDD'), 'col1', 65536, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '4 day', 'YYYYMMDD')||'.col1');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '4 day', 'YYYYMMDD'), 'col2', 32768, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '4 day', 'YYYYMMDD')||'.col2');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '4 day', 'YYYYMMDD'), 'col3', 32768, 'zlib', 2),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '4 day', 'YYYYMMDD')||'.col3');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '4 day', 'YYYYMMDD'), 'col4', 32768, 'zlib', 3),
          'Check compress parameters of partman_test.id_taptest_table_p'||to_char(CURRENT_TIMESTAMP + '4 day', 'YYYYMMDD')||'.col4');

SELECT ok(check_column_compression('partman_test.id_taptest_table_default', 'col1', 65536, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_default.col1');
SELECT ok(check_column_compression('partman_test.id_taptest_table_default', 'col2', 32768, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_default.col2');
SELECT ok(check_column_compression('partman_test.id_taptest_table_default', 'col3', 32768, 'zlib', 2),
          'Check compress parameters of partman_test.id_taptest_table_default.col3');
SELECT ok(check_column_compression('partman_test.id_taptest_table_default', 'col4', 32768, 'zlib', 3),
          'Check compress parameters of partman_test.id_taptest_table_default.col4');

SELECT * FROM finish();
ROLLBACK;