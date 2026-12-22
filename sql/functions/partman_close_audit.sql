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
BEGIN
    IF coalesce(current_setting('gp_role', true), 'dispatch') <> 'dispatch' THEN
        RAISE EXCEPTION 'partman_close_audit() must be executed through the Greengage coordinator';
    END IF;

    v_numrows := @extschema@._partman_close_audit(p_audit_id);

    IF v_numrows = 0 THEN
        RAISE EXCEPTION 'Audit record with audit_id % does not exist', p_audit_id
            USING ERRCODE = 'no_data_found';
    ELSIF v_numrows <> 1 THEN
        RAISE EXCEPTION 'Audit close affected % rows instead of one', v_numrows;
    END IF;
END
$$;
