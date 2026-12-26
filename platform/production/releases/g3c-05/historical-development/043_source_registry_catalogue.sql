BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

CREATE TABLE public.source_registry_catalogue (
    source_type text PRIMARY KEY,

    registry_schema_name text NOT NULL
        DEFAULT 'public',

    registry_view_name text NOT NULL,

    enabled boolean NOT NULL
        DEFAULT false,

    execution_order integer NOT NULL,

    created_at timestamptz NOT NULL
        DEFAULT now(),

    updated_at timestamptz NOT NULL
        DEFAULT now(),

    CONSTRAINT chk_source_registry_type
        CHECK (
            source_type ~ '^[a-z][a-z0-9_]*$'
        ),

    CONSTRAINT chk_source_registry_schema
        CHECK (
            registry_schema_name ~ '^[a-z][a-z0-9_]*$'
            AND octet_length(registry_schema_name) <= 63
        ),

    CONSTRAINT chk_source_registry_view
        CHECK (
            registry_view_name ~ '^[a-z][a-z0-9_]*$'
            AND octet_length(registry_view_name) <= 63
        ),

    CONSTRAINT chk_source_registry_order
        CHECK (execution_order > 0),

    CONSTRAINT uq_source_registry_object
        UNIQUE (
            registry_schema_name,
            registry_view_name
        )
);

COMMENT ON TABLE public.source_registry_catalogue IS
    'Platform-managed catalogue of source discovery views
     used by automated workspace storage reconciliation.';

CREATE OR REPLACE FUNCTION
    public.validate_source_registry_catalogue()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $function$
DECLARE
    relation_id oid;
    relation_kind "char";
BEGIN

    IF TG_OP = 'UPDATE' THEN
        NEW.updated_at := clock_timestamp();
    END IF;

    IF NEW.enabled THEN

        SELECT
            c.oid,
            c.relkind
        INTO
            relation_id,
            relation_kind
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n
            ON n.oid = c.relnamespace
        WHERE n.nspname = NEW.registry_schema_name
          AND c.relname = NEW.registry_view_name;

        IF relation_id IS NULL
           OR relation_kind <> 'v'
        THEN
            RAISE EXCEPTION
                'Enabled source registry must reference an existing view';
        END IF;

        IF NOT EXISTS (
            SELECT 1
            FROM pg_catalog.pg_attribute a
            WHERE a.attrelid = relation_id
              AND a.attname = 'workspace_id'
              AND a.atttypid = 'uuid'::regtype
              AND a.attnum > 0
              AND NOT a.attisdropped
        ) THEN

            RAISE EXCEPTION
                'Source registry view must expose workspace_id as UUID';

        END IF;

    END IF;

    RETURN NEW;

END;
$function$;

CREATE TRIGGER trg_validate_source_registry_catalogue
BEFORE INSERT OR UPDATE
ON public.source_registry_catalogue
FOR EACH ROW
EXECUTE FUNCTION
    public.validate_source_registry_catalogue();

INSERT INTO public.source_registry_catalogue (
    source_type,
    registry_schema_name,
    registry_view_name,
    enabled,
    execution_order
)
VALUES
    (
        'flat_file',
        'public',
        'eligible_flat_file_sources',
        true,
        10
    ),
    (
        'api',
        'public',
        'eligible_api_analytics_sources',
        false,
        20
    ),
    (
        'custom_etl',
        'public',
        'eligible_custom_etl_sources',
        false,
        30
    );

REVOKE ALL
ON TABLE public.source_registry_catalogue
FROM PUBLIC;

REVOKE ALL
ON TABLE public.source_registry_catalogue
FROM datagene_platform_dev_user;

REVOKE ALL
ON FUNCTION public.validate_source_registry_catalogue()
FROM PUBLIC;

COMMIT;
