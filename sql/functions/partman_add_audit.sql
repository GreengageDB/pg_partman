CREATE FUNCTION @extschema@._partman_audit_conninfo() RETURNS text
    LANGUAGE plpgsql STABLE
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE
    v_conninfo text;
    v_database text;
    v_user text;
    v_backslash text;
    v_quote text;
BEGIN
    v_conninfo := current_setting('pg_partman.audit_conninfo', true);
    IF v_conninfo IS NOT NULL AND btrim(v_conninfo) <> '' THEN
        RETURN v_conninfo;
    END IF;

    v_backslash := E'\\';  -- One backslash
    v_quote := '''';       -- One single quote

    v_database := current_database();
    v_database := replace(v_database, v_backslash, v_backslash || v_backslash);
    v_database := replace(v_database, v_quote, v_backslash || v_quote);

    v_user := current_user;
    v_user := replace(v_user, v_backslash, v_backslash || v_backslash);
    v_user := replace(v_user, v_quote, v_backslash || v_quote);

    RETURN format('dbname=''%s'' user=''%s'' port=%s', v_database, v_user, current_setting('port'));
END
$$;

CREATE FUNCTION @extschema@._partman_add_audit(
    p_message text
    , p_part_table text
) RETURNS bigint
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE
    v_audit_id bigint;
BEGIN
    INSERT INTO @extschema@.partman_audit (
        audit_time
        , part_table
        , message
        , status
        , end_time
    ) VALUES (
        clock_timestamp()
        , p_part_table
        , p_message
        , 'RUNNING'
        , NULL
    )
    RETURNING audit_id INTO v_audit_id;

    RETURN v_audit_id;
END
$$;

CREATE FUNCTION @extschema@.partman_add_audit(
    p_message text
    , p_part_table text DEFAULT NULL
) RETURNS bigint
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE
    v_audit_id bigint;
    v_dblink_schema text;
    v_remote_query text;
BEGIN
    IF coalesce(current_setting('gp_role', true), 'dispatch') <> 'dispatch' THEN
        RAISE EXCEPTION 'partman_add_audit() must be executed through the Greengage coordinator';
    END IF;

    SELECT n.nspname INTO v_dblink_schema
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
    WHERE e.extname = 'dblink';

    IF v_dblink_schema IS NULL THEN
        RAISE EXCEPTION 'The dblink extension is required for audit';
    END IF;

    v_remote_query := format('SELECT @extschema@._partman_add_audit(%L, %L)', p_message, p_part_table);

    EXECUTE format(
        'SELECT audit_id FROM %I.dblink(%L, %L, true) AS t (audit_id bigint)'
        , v_dblink_schema
        , @extschema@._partman_audit_conninfo()
        , v_remote_query
    ) INTO STRICT v_audit_id;

    IF v_audit_id IS NULL THEN
        RAISE EXCEPTION 'Audit operation returned a NULL audit_id';
    END IF;

    RETURN v_audit_id;
END
$$;
