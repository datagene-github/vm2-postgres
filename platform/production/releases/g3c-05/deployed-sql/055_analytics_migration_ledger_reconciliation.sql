-- Isolated candidate based on SHA256 0f3550c1dd2274d7d664b50e0a98d9937ef2f007707d634fd21d0d1283be8eee
SET LOCAL lock_timeout = '5s';

SET LOCAL statement_timeout = '60s';

DO $$
DECLARE

    original_expression text;

    original_constraint record;

    target_column smallint;

BEGIN

    IF current_database() <> 'datagene_platform_prod'

       OR current_user <> 'postgres'

    THEN

        RAISE EXCEPTION 'Incorrect correction target';

    END IF;

    PERFORM pg_advisory_xact_lock(61409, 5501);

    LOCK TABLE public.schema_migrations

        IN ACCESS EXCLUSIVE MODE;

    IF EXISTS (

        SELECT 1
        FROM public.schema_migrations
        WHERE migration_id LIKE '054%'
           OR migration_id LIKE '055%'

    ) THEN

        RAISE EXCEPTION
            'Correction already recorded or numbering conflict';

    END IF;

    SELECT attnum

    INTO STRICT target_column

    FROM pg_attribute

    WHERE attrelid =
        'public.schema_migrations'::regclass

      AND attname = 'target_database'

      AND NOT attisdropped;

    SELECT *

    INTO STRICT original_constraint

    FROM pg_constraint

    WHERE conrelid =
        'public.schema_migrations'::regclass

      AND conname =
        'schema_migration_database_check';

    IF original_constraint.contype <> 'c'

       OR NOT original_constraint.convalidated

       OR original_constraint.conkey
          IS DISTINCT FROM
          ARRAY[target_column]::smallint[]

    THEN

        RAISE EXCEPTION
            'Unexpected ledger database constraint';

    END IF;

    SELECT pg_get_expr(

        original_constraint.conbin,

        original_constraint.conrelid

    )

    INTO STRICT original_expression;

    -- Preserve the original database rule.
    -- Add one narrowly scoped exception for the
    -- exact committed analytics migration and checksum.

    EXECUTE format(

        'ALTER TABLE public.schema_migrations
         ADD CONSTRAINT schema_migration_database_check_r1
         CHECK (
             (%s)
             OR (
                 target_database = %L
                 AND migration_id = %L
                 AND checksum_sha256 = %L
                 AND source_commit = %L
             )
         )',

        original_expression,

        'datagene_prod',

        '054_bronze_ingestion_receipts.sql',

        '1b209454159ce4e0d4d1550c4b8a669e290eadd2d1358a4bd8ca5b8599d6800d',

        '4148655efe57f75b9a80dbc5c2fad6df89e26da4'

    );

    ALTER TABLE public.schema_migrations

        DROP CONSTRAINT schema_migration_database_check;

    ALTER TABLE public.schema_migrations

        RENAME CONSTRAINT
            schema_migration_database_check_r1

        TO schema_migration_database_check;

    RAISE NOTICE
        'PASS: Original ledger database rule preserved';

    RAISE NOTICE
        'PASS: Exact migration 054 exception established';

END
$$;
