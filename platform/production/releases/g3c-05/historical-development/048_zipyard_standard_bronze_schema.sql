BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

DO $guard$
BEGIN
    IF current_database() <> 'datagene_platform_dev'
       OR current_user <> 'postgres'
    THEN
        RAISE EXCEPTION 'Incorrect Platform target';
    END IF;

    PERFORM pg_advisory_xact_lock(61409, 4601);

    IF NOT EXISTS (
        SELECT 1
        FROM public.schema_migrations
        WHERE migration_id =
            '047_workspace_bronze_provisioning.sql'
          AND source_commit =
            'f22a294edd2b69696f00aa486880fab1c3422719'
          AND checksum_sha256 =
            '91e28e5f3a6b764759a27541d41f020bbc77014cfef536230579aafdcb23d1c4'
    ) THEN
        RAISE EXCEPTION 'Accepted migration 047 missing';
    END IF;

    IF (SELECT count(*) FROM public.schema_migrations) <> 14
    THEN
        RAISE EXCEPTION 'Unexpected migration ledger count';
    END IF;

    IF (
        SELECT count(*)
        FROM public.workspace_bronze_schema_registry
        WHERE provisioning_status = 'ready'
    ) <> 2 THEN
        RAISE EXCEPTION 'Expected two ready mappings';
    END IF;

    IF (
        SELECT count(*)
        FROM public.workspace_bronze_schema_registry
    ) <> 2 THEN
        RAISE EXCEPTION 'Unexpected Table B records';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.workspace_bronze_schema_registry
        WHERE workspace_id =
            '1d36f3ed-06b3-4153-9455-6213b72bacb6'
    ) THEN
        RAISE EXCEPTION 'Zipyard already mapped';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.workspace_bronze_legacy_reviews
        WHERE workspace_id =
            '1d36f3ed-06b3-4153-9455-6213b72bacb6'
          AND bronze_schema =
            'zy_bishopsstortford_bronze'
          AND approved_at IS NULL
    ) THEN
        RAISE EXCEPTION 'Expected legacy review missing';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM public.tenants
        WHERE id =
            '1d36f3ed-06b3-4153-9455-6213b72bacb6'
          AND slug = 'datagene-zipyard'
          AND status = 'active'
    ) THEN
        RAISE EXCEPTION 'Zipyard workspace identity changed';
    END IF;
END;
$guard$;

CREATE TABLE public.workspace_bronze_legacy_decisions (
    workspace_id uuid PRIMARY KEY
        REFERENCES public.tenants(id) ON DELETE RESTRICT,

    legacy_schema text NOT NULL UNIQUE,

    standard_schema text NOT NULL UNIQUE,

    decision text NOT NULL
        CHECK (decision = 'use_new_standard'),

    previous_review jsonb NOT NULL,

    decision_reference text NOT NULL,

    recorded_by text NOT NULL DEFAULT current_user,

    recorded_at timestamptz NOT NULL DEFAULT now(),

    CHECK (legacy_schema <> standard_schema),

    CHECK (
        standard_schema ~ '^[a-z][a-z0-9_]*_bronze$'
        AND octet_length(standard_schema) <= 63
        AND standard_schema !~ '^pg_'
    )
);

REVOKE ALL
ON TABLE public.workspace_bronze_legacy_decisions
FROM PUBLIC,
     datagene_platform_dev_user,
     datagene_storage_discovery_dev,
     datagene_storage_register_dev,
     datagene_storage_provision_dev;

INSERT INTO public.workspace_bronze_legacy_decisions (
    workspace_id,
    legacy_schema,
    standard_schema,
    decision,
    previous_review,
    decision_reference
)
SELECT
    workspace_id,
    bronze_schema,
    'datagene_zipyard_bronze',
    'use_new_standard',
    to_jsonb(r),
    'G3C-02H: approved new standard schema instead of legacy adoption'
FROM public.workspace_bronze_legacy_reviews r
WHERE workspace_id =
    '1d36f3ed-06b3-4153-9455-6213b72bacb6';

DELETE FROM public.workspace_bronze_legacy_reviews
WHERE workspace_id =
    '1d36f3ed-06b3-4153-9455-6213b72bacb6'
  AND bronze_schema =
    'zy_bishopsstortford_bronze'
  AND approved_at IS NULL;

CREATE FUNCTION public.enforce_bronze_legacy_decision()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $function$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM public.workspace_bronze_legacy_decisions d
        WHERE d.legacy_schema = NEW.bronze_schema
    ) THEN
        RAISE EXCEPTION
            'Legacy schema excluded from managed architecture';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.workspace_bronze_legacy_decisions d
        WHERE d.workspace_id = NEW.workspace_id
          AND d.standard_schema <> NEW.bronze_schema
    ) THEN
        RAISE EXCEPTION
            'Workspace must use its approved standard schema';
    END IF;

    RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION
    public.enforce_bronze_legacy_decision()
FROM PUBLIC;

CREATE TRIGGER trg_enforce_bronze_legacy_decision
BEFORE INSERT OR UPDATE
ON public.workspace_bronze_schema_registry
FOR EACH ROW
EXECUTE FUNCTION public.enforce_bronze_legacy_decision();

DO $verify$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM public.workspace_bronze_legacy_decisions
        WHERE workspace_id =
            '1d36f3ed-06b3-4153-9455-6213b72bacb6'
          AND standard_schema =
            'datagene_zipyard_bronze'
    ) THEN
        RAISE EXCEPTION 'Standard schema decision not recorded';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.workspace_bronze_legacy_reviews
        WHERE workspace_id =
            '1d36f3ed-06b3-4153-9455-6213b72bacb6'
    ) THEN
        RAISE EXCEPTION 'Legacy review restriction remains';
    END IF;

    RAISE NOTICE 'PASS: Standard Zipyard schema decision recorded';
END;
$verify$;

COMMIT;
