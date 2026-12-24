CREATE FUNCTION @extschema@.partman_update_audit_step(
    p_step_id bigint
    , p_status text
    , p_message text
) RETURNS void
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
BEGIN
    IF coalesce(current_setting('gp_role', true), 'dispatch') <> 'dispatch' THEN
        RAISE EXCEPTION 'partman_update_audit_step() must be executed through the Greengage coordinator';
    END IF;

    IF p_step_id IS NULL THEN
        RAISE EXCEPTION 'Audit step requires a non-NULL step_id'
            USING ERRCODE = 'not_null_violation';
    END IF;

    UPDATE @extschema@.partman_audit_step
    SET status = p_status
        , message = p_message
        , step_time = clock_timestamp()
    WHERE step_id = p_step_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Audit step with step_id % does not exist', p_step_id
            USING ERRCODE = 'no_data_found';
    END IF;
END
$$;
