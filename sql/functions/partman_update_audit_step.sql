CREATE FUNCTION @extschema@._partman_update_audit_step(
    p_step_id bigint
    , p_status text
    , p_message text
) RETURNS integer
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE
    v_numrows integer;
BEGIN
    IF p_step_id IS NULL THEN
        RAISE EXCEPTION 'Audit step requires a non-NULL step_id'
            USING ERRCODE = 'not_null_violation';
    END IF;

    UPDATE @extschema@.partman_audit_step
    SET status = p_status
        , message = p_message
        , step_time = clock_timestamp()
    WHERE step_id = p_step_id;

    GET DIAGNOSTICS v_numrows = ROW_COUNT;
    RETURN v_numrows;
END
$$;

CREATE FUNCTION @extschema@.partman_update_audit_step(
    p_step_id bigint
    , p_status text
    , p_message text
) RETURNS void
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE
    v_numrows integer;
BEGIN
    IF coalesce(current_setting('gp_role', true), 'dispatch') <> 'dispatch' THEN
        RAISE EXCEPTION 'partman_update_audit_step() must be executed through the Greengage coordinator';
    END IF;

    v_numrows := @extschema@._partman_update_audit_step(p_step_id, p_status, p_message);

    IF v_numrows = 0 THEN
        RAISE EXCEPTION 'Audit step with step_id % does not exist', p_step_id
            USING ERRCODE = 'no_data_found';
    ELSIF v_numrows <> 1 THEN
        RAISE EXCEPTION 'Audit step update affected % rows instead of one', v_numrows;
    END IF;
END
$$;
