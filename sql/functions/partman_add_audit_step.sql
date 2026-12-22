CREATE FUNCTION @extschema@._partman_add_audit_step(
    p_audit_id bigint
    , p_message text
) RETURNS bigint
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE
    v_step_id bigint;
BEGIN
    IF p_audit_id IS NULL THEN
        RAISE EXCEPTION 'Audit step requires a non-NULL audit_id'
            USING ERRCODE = 'not_null_violation';
    END IF;

    PERFORM 1
    FROM @extschema@.partman_audit
    WHERE audit_id = p_audit_id
    FOR KEY SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Audit record with audit_id % does not exist', p_audit_id
            USING ERRCODE = 'foreign_key_violation';
    END IF;

    INSERT INTO @extschema@.partman_audit_step (
        audit_id
        , message
        , status
        , step_time
    ) VALUES (
        p_audit_id
        , p_message
        , 'PENDING'
        , clock_timestamp()
    )
    RETURNING step_id INTO v_step_id;

    RETURN v_step_id;
END
$$;

CREATE FUNCTION @extschema@.partman_add_audit_step(
    p_audit_id bigint
    , p_message text
) RETURNS bigint
    LANGUAGE plpgsql
    SET search_path = @extschema@, pg_catalog, pg_temp
    AS $$
DECLARE
    v_step_id bigint;
BEGIN
    IF coalesce(current_setting('gp_role', true), 'dispatch') <> 'dispatch' THEN
        RAISE EXCEPTION 'partman_add_audit_step() must be executed through the Greengage coordinator';
    END IF;

    v_step_id := @extschema@._partman_add_audit_step(p_audit_id, p_message);

    IF v_step_id IS NULL THEN
        RAISE EXCEPTION 'Audit operation returned a NULL step_id';
    END IF;

    RETURN v_step_id;
END
$$;
