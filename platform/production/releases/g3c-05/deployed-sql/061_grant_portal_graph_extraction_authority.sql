-- Isolated candidate based on SHA256 895507f53f2345a5c0e34ea18620a89f28f4690e212e6428a8b996cc10c223b7
-- DataGene — G3C-03E-2A-04B-R2
-- Production only.
-- Grant the existing Portal application role read-only
-- access to the authoritative extraction configuration.
-- Do not grant role membership or underlying table access.

DO $preflight$
BEGIN

    IF current_database() <> 'datagene_platform_prod' THEN
        RAISE EXCEPTION 'Incorrect migration database';
    END IF;

    IF current_user <> 'postgres' THEN
        RAISE EXCEPTION 'Incorrect migration authority';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_class c
        JOIN pg_namespace n
            ON n.oid = c.relnamespace
        WHERE n.nspname = 'public'
          AND c.relname =
              'eligible_flat_file_extraction_config'
          AND c.relkind = 'v'
          AND pg_get_userbyid(c.relowner) = 'postgres'
    ) THEN
        RAISE EXCEPTION 'Unexpected extraction view';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_roles
        WHERE rolname = 'datagene_platform_prod_user'
          AND rolcanlogin
          AND NOT rolsuper
          AND NOT rolcreaterole
          AND NOT rolcreatedb
          AND NOT rolbypassrls
    ) THEN
        RAISE EXCEPTION 'Unexpected Portal role';
    END IF;

    IF has_table_privilege(
        'datagene_platform_prod_user',
        'public.eligible_flat_file_extraction_config',
        'SELECT'
    ) THEN
        RAISE EXCEPTION 'Permission already exists';
    END IF;

    IF NOT has_table_privilege(
        'datagene_extraction_control_prod',
        'public.eligible_flat_file_extraction_config',
        'SELECT'
    ) THEN
        RAISE EXCEPTION 'Extraction control access missing';
    END IF;

    IF (
        SELECT count(*)
        FROM pg_attribute
        WHERE attrelid =
            'public.eligible_flat_file_extraction_config'
            ::regclass
          AND attnum > 0
          AND NOT attisdropped
    ) <> 33 THEN
        RAISE EXCEPTION 'Unexpected metadata contract';
    END IF;

END
$preflight$;

GRANT SELECT
ON public.eligible_flat_file_extraction_config
TO datagene_platform_prod_user;
