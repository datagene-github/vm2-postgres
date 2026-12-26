BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

CREATE TABLE public.workspace_bronze_schema_registry (

    workspace_id uuid PRIMARY KEY
        REFERENCES public.tenants(id)
        ON DELETE RESTRICT,

    analytics_database text NOT NULL,

    bronze_schema text NOT NULL,

    provisioning_status text NOT NULL
        DEFAULT 'pending',

    created_at timestamptz NOT NULL
        DEFAULT now(),

    updated_at timestamptz NOT NULL
        DEFAULT now(),

    last_reconciled_at timestamptz,

    CONSTRAINT uq_workspace_bronze_destination
        UNIQUE (
            analytics_database,
            bronze_schema
        ),

    CONSTRAINT chk_workspace_bronze_database
        CHECK (
            analytics_database = 'datagene_dev'
        ),

    CONSTRAINT chk_workspace_bronze_schema_name
        CHECK (
            bronze_schema ~ '^[a-z][a-z0-9_]*_bronze$'
            AND octet_length(bronze_schema) <= 63
            AND bronze_schema !~ '^pg_'
        ),

    CONSTRAINT chk_workspace_bronze_status
        CHECK (
            provisioning_status IN (
                'pending',
                'ready',
                'failed'
            )
        ),

    CONSTRAINT chk_workspace_bronze_ready_timestamp
        CHECK (
            provisioning_status <> 'ready'
            OR last_reconciled_at IS NOT NULL
        )
);

CREATE INDEX idx_workspace_bronze_status
ON public.workspace_bronze_schema_registry (
    provisioning_status
);

COMMENT ON TABLE
    public.workspace_bronze_schema_registry
IS
    'Authoritative workspace-to-Bronze-schema registry
     maintained by automated storage reconciliation.
     Workspace creation does not create registry rows.';

COMMENT ON COLUMN
    public.workspace_bronze_schema_registry.provisioning_status
IS
    'Schema readiness only; does not indicate dataset
     table readiness or extraction success.';

CREATE FUNCTION
    public.enforce_workspace_bronze_mapping()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $function$
BEGIN

    IF NEW.workspace_id
        IS DISTINCT FROM OLD.workspace_id

       OR NEW.analytics_database
        IS DISTINCT FROM OLD.analytics_database

       OR NEW.bronze_schema
        IS DISTINCT FROM OLD.bronze_schema

       OR NEW.created_at
        IS DISTINCT FROM OLD.created_at
    THEN

        RAISE EXCEPTION
            'Workspace Bronze schema mapping is immutable';

    END IF;

    NEW.updated_at := clock_timestamp();

    RETURN NEW;

END;
$function$;

CREATE TRIGGER trg_enforce_workspace_bronze_mapping

BEFORE UPDATE

ON public.workspace_bronze_schema_registry

FOR EACH ROW

EXECUTE FUNCTION
    public.enforce_workspace_bronze_mapping();

REVOKE ALL

ON TABLE public.workspace_bronze_schema_registry

FROM PUBLIC, datagene_platform_dev_user;

REVOKE ALL

ON FUNCTION public.enforce_workspace_bronze_mapping()

FROM PUBLIC, datagene_platform_dev_user;

COMMIT;
