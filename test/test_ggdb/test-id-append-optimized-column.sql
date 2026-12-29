-- ########## APPEND OPTIMIZED TESTS ##########
-- Additional tests:
    -- pre-created template table and passing to create_partition. Should allow indexes to be made for initial children.
    -- primary key on the parent table

\set ON_ERROR_ROLLBACK 1
\set ON_ERROR_STOP true

BEGIN;

SELECT set_config('search_path','partman, public',false);

SELECT plan(43);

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
            FROM unnest((select attoptions from options)) AS item
         ) AS options;
    IF v_blocksize = p_blocksize AND v_compresstype = p_compresstype AND p_compresslevel = v_compresslevel THEN
        RETURN TRUE;
    END IF;
    RETURN FALSE;
END;
$$ LANGUAGE plpgsql;

CREATE TABLE partman_test.id_taptest_table
(col1 numeric(9,2) PRIMARY KEY NOT NULL
    , col2 text not null default 'stuff' encoding (compresslevel = 1)
    , col3 timestamptz DEFAULT now() encoding (compresslevel = 2)
    , col4 text encoding (compresslevel = 3)
    ) WITH (appendoptimized = true, orientation = column, blocksize = 65536, compresstype = zlib)
    PARTITION BY RANGE (col1);

-- Template table
CREATE TABLE partman_test.template_id_taptest_table (LIKE partman_test.id_taptest_table);

SELECT create_partition('partman_test.id_taptest_table', 'col1', '100', p_template_table := 'partman_test.template_id_taptest_table');

SELECT has_table('partman_test', 'id_taptest_table_p0', 'Check id_taptest_table_p0 exists');
SELECT has_table('partman_test', 'id_taptest_table_p100', 'Check id_taptest_table_p100 exists');
SELECT has_table('partman_test', 'id_taptest_table_p200', 'Check id_taptest_table_p200 exists');
SELECT has_table('partman_test', 'id_taptest_table_p300', 'Check id_taptest_table_p300 exists');
SELECT has_table('partman_test', 'id_taptest_table_p400', 'Check id_taptest_table_p400 exists');
SELECT has_table('partman_test', 'id_taptest_table_default', 'Check id_taptest_table_default exists');
SELECT hasnt_table('partman_test', 'id_taptest_table_p500', 'Check id_taptest_table_p500 doesn''t exists yet');
SELECT col_is_pk('partman_test', 'id_taptest_table_p0', ARRAY['col1'], 'Check for primary key in id_taptest_table_p0');
SELECT col_is_pk('partman_test', 'id_taptest_table_p100', ARRAY['col1'], 'Check for primary key in id_taptest_table_p100');
SELECT col_is_pk('partman_test', 'id_taptest_table_p200', ARRAY['col1'], 'Check for primary key in id_taptest_table_p200');
SELECT col_is_pk('partman_test', 'id_taptest_table_p300', ARRAY['col1'], 'Check for primary key in id_taptest_table_p300');
SELECT col_is_pk('partman_test', 'id_taptest_table_p400', ARRAY['col1'], 'Check for primary key in id_taptest_table_p400');
SELECT col_is_pk('partman_test', 'id_taptest_table_default', ARRAY['col1'], 'Check for primary key in id_taptest_table_default');
SELECT ok(is_ao_column('partman_test.id_taptest_table_p0'), 'Check for access method of partman_test.id_taptest_table_p0');
SELECT ok(is_ao_column('partman_test.id_taptest_table_p100'), 'Check for access method of partman_test.id_taptest_table_p100');
SELECT ok(is_ao_column('partman_test.id_taptest_table_p200'), 'Check for access method of partman_test.id_taptest_table_p200');
SELECT ok(is_ao_column('partman_test.id_taptest_table_p300'), 'Check for access method of partman_test.id_taptest_table_p300');
SELECT ok(is_ao_column('partman_test.id_taptest_table_p400'), 'Check for access method of partman_test.id_taptest_table_p400');
SELECT ok(is_ao_column('partman_test.id_taptest_table_default'), 'Check for access method of partman_test.id_taptest_table_default');

SELECT ok(check_column_compression('partman_test.id_taptest_table_p0', 'col1', 65536, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p0.col1');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p0', 'col2', 32768, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p0.col2');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p0', 'col3', 32768, 'zlib', 2),
          'Check compress parameters of partman_test.id_taptest_table_p0.col3');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p0', 'col4', 32768, 'zlib', 3),
          'Check compress parameters of partman_test.id_taptest_table_p0.col4');

SELECT ok(check_column_compression('partman_test.id_taptest_table_p100', 'col1', 65536, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p100.col1');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p100', 'col2', 32768, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p100.col2');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p100', 'col3', 32768, 'zlib', 2),
          'Check compress parameters of partman_test.id_taptest_table_p100.col3');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p100', 'col4', 32768, 'zlib', 3),
          'Check compress parameters of partman_test.id_taptest_table_p100.col4');

SELECT ok(check_column_compression('partman_test.id_taptest_table_p200', 'col1', 65536, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p200.col1');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p200', 'col2', 32768, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p200.col2');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p200', 'col3', 32768, 'zlib', 2),
          'Check compress parameters of partman_test.id_taptest_table_p200.col3');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p200', 'col4', 32768, 'zlib', 3),
          'Check compress parameters of partman_test.id_taptest_table_p200.col4');

SELECT ok(check_column_compression('partman_test.id_taptest_table_p300', 'col1', 65536, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p300.col1');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p300', 'col2', 32768, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p300.col2');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p300', 'col3', 32768, 'zlib', 2),
          'Check compress parameters of partman_test.id_taptest_table_p300.col3');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p300', 'col4', 32768, 'zlib', 3),
          'Check compress parameters of partman_test.id_taptest_table_p300.col4');

SELECT ok(check_column_compression('partman_test.id_taptest_table_p400', 'col1', 65536, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p400.col1');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p400', 'col2', 32768, 'zlib', 1),
          'Check compress parameters of partman_test.id_taptest_table_p400.col2');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p400', 'col3', 32768, 'zlib', 2),
          'Check compress parameters of partman_test.id_taptest_table_p400.col3');
SELECT ok(check_column_compression('partman_test.id_taptest_table_p400', 'col4', 32768, 'zlib', 3),
          'Check compress parameters of partman_test.id_taptest_table_p400.col4');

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
