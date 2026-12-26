
-- G3C-03C-1-R2
-- Persistent Source Dataset Catalogue
-- Development platform database only.

DO $guard$
BEGIN

    IF current_database() <> 'datagene_platform_dev' THEN
        RAISE EXCEPTION 'Incorrect target database';
    END IF;

    IF (
        SELECT count(*)
        FROM public.data_source_registrations
        WHERE id =
            'a3cc3dd3-3b00-471c-9fa1-614e1a4d5cc0'::uuid
          AND tenant_id =
            '1d36f3ed-06b3-4153-9455-6213b72bacb6'::uuid
          AND source_key = 'geelus'
    ) <> 1 THEN

        RAISE EXCEPTION
            'Authoritative Geelus registration not found';

    END IF;

END;
$guard$;


CREATE TABLE public.source_dataset_catalogue (

    dataset_id uuid PRIMARY KEY
        DEFAULT gen_random_uuid(),

    source_key text NOT NULL
        REFERENCES public.data_source_types(source_key)
        ON DELETE RESTRICT,

    dataset_name text NOT NULL,

    dataset_key text NOT NULL,

    dataset_qualifier text,

    bronze_table_name text
        GENERATED ALWAYS AS (
            regexp_replace(
                lower(source_key),
                '[^a-z0-9]+',
                '_',
                'g'
            )
            || '_' || dataset_key
            || CASE
                WHEN dataset_qualifier IS NULL
                THEN ''
                ELSE '_' || dataset_qualifier
               END
        ) STORED,

    enabled boolean NOT NULL DEFAULT true,

    created_at timestamptz NOT NULL DEFAULT now(),

    updated_at timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT uq_source_dataset_key
        UNIQUE (source_key, dataset_key),

    CONSTRAINT uq_source_dataset_identity
        UNIQUE (dataset_id, source_key),

    CONSTRAINT uq_dataset_bronze_table
        UNIQUE (bronze_table_name),

    CONSTRAINT chk_dataset_name
        CHECK (
            length(btrim(dataset_name)) BETWEEN 1 AND 150
        ),

    CONSTRAINT chk_dataset_key
        CHECK (
            dataset_key ~
                '^[a-z][a-z0-9]*(_[a-z0-9]+)*$'
        ),

    CONSTRAINT chk_dataset_qualifier
        CHECK (
            dataset_qualifier IS NULL
            OR dataset_qualifier ~
                '^[a-z][a-z0-9]*(_[a-z0-9]+)*$'
        ),

    CONSTRAINT chk_dataset_bronze_identifier
        CHECK (
            bronze_table_name ~
                '^[a-z][a-z0-9]*(_[a-z0-9]+)*$'
            AND octet_length(bronze_table_name) <= 63
            AND bronze_table_name !~ '^pg_'
        )
);


CREATE FUNCTION public.enforce_dataset_identity()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $function$
BEGIN

    IF NEW.dataset_id IS DISTINCT FROM OLD.dataset_id

       OR NEW.source_key IS DISTINCT FROM OLD.source_key

       OR NEW.dataset_key IS DISTINCT FROM OLD.dataset_key

       OR NEW.dataset_qualifier IS DISTINCT FROM
          OLD.dataset_qualifier

       OR NEW.created_at IS DISTINCT FROM OLD.created_at

    THEN

        RAISE EXCEPTION
            'Dataset technical identity is immutable';

    END IF;

    NEW.updated_at := now();

    RETURN NEW;

END;
$function$;


CREATE TRIGGER trg_enforce_dataset_identity

BEFORE UPDATE
ON public.source_dataset_catalogue

FOR EACH ROW

EXECUTE FUNCTION public.enforce_dataset_identity();


ALTER TABLE public.data_source_registrations

ADD COLUMN dataset_id uuid;


ALTER TABLE public.data_source_registrations

ADD CONSTRAINT fk_registration_source_dataset

FOREIGN KEY (dataset_id, source_key)

REFERENCES public.source_dataset_catalogue (
    dataset_id,
    source_key
)

ON DELETE RESTRICT;


CREATE INDEX idx_source_registration_dataset

ON public.data_source_registrations(dataset_id)

WHERE dataset_id IS NOT NULL;


-- Seed the confirmed Geelus Transactions dataset.
-- Dataset configuration is independent of eligibility.

INSERT INTO public.source_dataset_catalogue (
    source_key,
    dataset_name,
    dataset_key,
    dataset_qualifier
)
VALUES (
    'geelus',
    'Transactions',
    'transactions',
    'snapshot'
);


-- Associate only the authoritative existing registration.

UPDATE public.data_source_registrations r

SET dataset_id = d.dataset_id

FROM public.source_dataset_catalogue d

WHERE r.id =
    'a3cc3dd3-3b00-471c-9fa1-614e1a4d5cc0'::uuid

  AND r.tenant_id =
    '1d36f3ed-06b3-4153-9455-6213b72bacb6'::uuid

  AND r.source_key = 'geelus'

  AND d.source_key = r.source_key

  AND d.dataset_key = 'transactions'

  AND r.dataset_id IS NULL;


REVOKE ALL
ON public.source_dataset_catalogue
FROM PUBLIC;


REVOKE ALL
ON FUNCTION public.enforce_dataset_identity()
FROM PUBLIC;


COMMENT ON TABLE public.source_dataset_catalogue IS
    'Shared dataset definitions and standard Bronze table destinations.';


COMMENT ON COLUMN
public.data_source_registrations.dataset_id IS
    'Selected standard dataset; nullable during staged application integration.';


COMMENT ON COLUMN
public.source_dataset_catalogue.bronze_table_name IS
    'Generated persistent Bronze table name independent of workspace and filename.';

