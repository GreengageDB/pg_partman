CREATE FUNCTION @extschema@.__copy_table(
    p_table_src text,
    p_table_dst text,
    p_column_list text,
    p_condition text DEFAULT NULL,
    p_override_system_value text DEFAULT ''
)
    RETURNS SETOF bool
    LANGUAGE plpgsql
    EXECUTE ON INITPLAN
    SET search_path = @extschema@, pg_catalog, pg_temp
    -- Data movement must fail if RLS applies, preventing inconsistencies between copied and deleted rows.
    SET row_security = off
AS $$
DECLARE
    v_filter text := '';
BEGIN
    
    IF p_condition IS NOT NULL THEN
        v_filter := ' WHERE ' || p_condition;
    END IF;

    EXECUTE pg_catalog.format('INSERT INTO %1$s (%2$s) %3$s SELECT %2$s FROM %4$s %5$s'
        , p_table_dst
        , p_column_list
        , p_override_system_value
        , p_table_src
        , v_filter);
    RETURN QUERY SELECT TRUE;
END;
$$;
