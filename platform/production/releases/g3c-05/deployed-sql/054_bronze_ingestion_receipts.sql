-- Isolated candidate based on SHA256 f808c65dce08fad1c6b4b46cfa0fa0578370eb31b0913e0ab23d035d617ca728
SET LOCAL lock_timeout = '5s';

SET LOCAL statement_timeout = '60s';

DO $$
BEGIN

    IF current_database() <> 'datagene_prod'
       OR current_user <> 'postgres'
    THEN

        RAISE EXCEPTION 'Incorrect Analytics target';

    END IF;

    PERFORM pg_advisory_xact_lock(61409, 5401);

END
$$;

CREATE TABLE public.bronze_ingestion_receipts (

    receipt_id uuid PRIMARY KEY
        DEFAULT gen_random_uuid(),

    registration_id uuid NOT NULL,

    workspace_id uuid NOT NULL,

    dataset_id uuid NOT NULL,

    run_id uuid NOT NULL,

    drive_id text NOT NULL
        CHECK (btrim(drive_id) <> ''),

    item_id text NOT NULL
        CHECK (btrim(item_id) <> ''),

    version_id text NOT NULL
        CHECK (btrim(version_id) <> ''),

    source_file_name text NOT NULL
        CHECK (btrim(source_file_name) <> ''),

    content_sha256 text NOT NULL
        CHECK (content_sha256 ~ '^[a-f0-9]{64}$'),

    bronze_schema text NOT NULL,

    bronze_table_name text NOT NULL,

    rows_loaded bigint NOT NULL
        CHECK (rows_loaded >= 0),

    committed_at timestamptz NOT NULL
        DEFAULT clock_timestamp(),

    CONSTRAINT uq_bronze_receipt_file_version

        UNIQUE (

            registration_id,

            drive_id,

            item_id,

            version_id

        ),

    CHECK (

        bronze_schema ~ '^[a-z][a-z0-9_]*$'

        AND octet_length(bronze_schema) <= 63

        AND bronze_schema !~ '^pg_'

        AND bronze_schema <>
            'zy_bishopsstortford_bronze'

    ),

    CHECK (

        bronze_table_name ~ '^[a-z][a-z0-9_]*$'

        AND octet_length(bronze_table_name) <= 63

        AND bronze_table_name !~ '^pg_'

    )

);

CREATE INDEX ix_bronze_receipt_destination

ON public.bronze_ingestion_receipts(

    workspace_id,

    dataset_id,

    committed_at DESC

);

CREATE INDEX ix_bronze_receipt_content

ON public.bronze_ingestion_receipts(

    registration_id,

    content_sha256

);

REVOKE ALL ON
    public.bronze_ingestion_receipts

FROM PUBLIC;

DO $$
DECLARE

    grant_record record;

BEGIN

    FOR grant_record IN

        SELECT DISTINCT r.rolname

        FROM pg_class c

        CROSS JOIN LATERAL

            aclexplode(

                COALESCE(

                    c.relacl,

                    acldefault('r', c.relowner)

                )

            ) AS acl

        JOIN pg_roles r

            ON r.oid = acl.grantee

        WHERE c.oid =
            'public.bronze_ingestion_receipts'::regclass

          AND acl.grantee <> c.relowner

    LOOP

        EXECUTE format(

            'REVOKE ALL ON public.bronze_ingestion_receipts FROM %I',

            grant_record.rolname

        );

    END LOOP;

END
$$;

COMMENT ON TABLE public.bronze_ingestion_receipts

IS
    'Transactional evidence of committed Bronze file ingestion';

-- No direct runtime INSERT, UPDATE or DELETE grant.
-- Receipt writes will be performed only by the
-- authorised Bronze loading interface.
