
-- G3C-03C-4A-R1
-- Development Portal read-only workspace destination metadata.
-- No schema provisioning or mapping modification privileges.

DO $guard$
BEGIN

    IF current_database() <> 'datagene_platform_dev' THEN

        RAISE EXCEPTION 'Incorrect database';

    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_roles
        WHERE rolname = 'datagene_platform_dev_user'
    ) THEN

        RAISE EXCEPTION 'Expected application role missing';

    END IF;

END;
$guard$;

GRANT SELECT
ON TABLE public.workspace_bronze_schema_registry
TO datagene_platform_dev_user;

