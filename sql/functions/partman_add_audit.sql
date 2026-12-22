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
BEGIN
    IF coalesce(current_setting('gp_role', true), 'dispatch') <> 'dispatch' THEN
        RAISE EXCEPTION 'partman_add_audit() must be executed through the Greengage coordinator';
    END IF;

    v_audit_id := @extschema@._partman_add_audit(p_message, p_part_table);

    IF v_audit_id IS NULL THEN
        RAISE EXCEPTION 'Audit operation returned a NULL audit_id';
    END IF;

    RETURN v_audit_id;
END
$$;
