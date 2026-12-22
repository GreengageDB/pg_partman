CREATE FUNCTION @extschema@._partman_close_audit(
    p_audit_id bigint
) RETURNS integer
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE
    v_numrows integer;
BEGIN
    IF p_audit_id IS NULL THEN
        RAISE EXCEPTION 'Audit requires a non-NULL audit_id'
            USING ERRCODE = 'not_null_violation';
    END IF;

    UPDATE @extschema@.partman_audit
    SET status = 'OK'
        , end_time = clock_timestamp()
    WHERE audit_id = p_audit_id;

    GET DIAGNOSTICS v_numrows = ROW_COUNT;
    RETURN v_numrows;
END
$$;

CREATE FUNCTION @extschema@.partman_close_audit(
    p_audit_id bigint
) RETURNS void
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE
    v_numrows integer;
    v_dblink_schema text;
    v_remote_query text;
BEGIN
    IF coalesce(current_setting('gp_role', true), 'dispatch') <> 'dispatch' THEN
        RAISE EXCEPTION 'partman_close_audit() must be executed through the Greengage coordinator';
    END IF;

    SELECT n.nspname INTO v_dblink_schema
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
    WHERE e.extname = 'dblink';

    IF v_dblink_schema IS NULL THEN
        RAISE EXCEPTION 'The dblink extension is required for audit';
    END IF;

    v_remote_query := format('SELECT @extschema@._partman_close_audit(%L)', p_audit_id);

    EXECUTE format(
        'SELECT numrows FROM %I.dblink(%L, %L, true) AS t (numrows integer)'
        , v_dblink_schema
        , @extschema@._partman_audit_conninfo()
        , v_remote_query
    ) INTO STRICT v_numrows;

    IF v_numrows = 0 THEN
        RAISE EXCEPTION 'Audit record with audit_id % does not exist', p_audit_id
            USING ERRCODE = 'no_data_found';
    ELSIF v_numrows <> 1 THEN
        RAISE EXCEPTION 'Audit close affected % rows instead of one', v_numrows;
    END IF;
END
$$;
