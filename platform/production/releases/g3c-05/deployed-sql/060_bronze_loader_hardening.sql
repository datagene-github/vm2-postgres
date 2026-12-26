-- Isolated candidate based on SHA256 d02342063a5a2ee7444959361d0352a05c5c3108a3bb4510506b41a42bd4b264
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

DO $$
BEGIN
    IF current_database() <> 'datagene_prod'
       OR current_user <> 'postgres'
    THEN
        RAISE EXCEPTION 'Incorrect analytics target';
    END IF;

    PERFORM pg_advisory_xact_lock(61409,6001);
END
$$;

-- Protected structural reference.
-- No business rows are stored here.

CREATE TABLE extraction_runtime.bronze_table_contract_v1 (

    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    batch_id uuid NOT NULL
        REFERENCES public.bronze_ingestion_receipts(receipt_id)
        ON DELETE RESTRICT,

    source_file_name text NOT NULL,

    extract_date date NOT NULL,

    ingested_at timestamptz NOT NULL
        DEFAULT clock_timestamp(),

    raw_data jsonb NOT NULL
        CHECK (jsonb_typeof(raw_data) = 'object'),

    registration_id uuid NOT NULL,

    source_row_number bigint NOT NULL
        CHECK (source_row_number > 0),

    UNIQUE(batch_id,source_row_number)

);

REVOKE ALL ON extraction_runtime.bronze_table_contract_v1
FROM PUBLIC;

DO $$
DECLARE
    a record;
BEGIN
    FOR a IN

        SELECT DISTINCT r.rolname

        FROM pg_class c

        CROSS JOIN LATERAL aclexplode(
            COALESCE(
                c.relacl,
                acldefault('r',c.relowner)
            )
        ) x

        JOIN pg_roles r ON r.oid = x.grantee

        WHERE c.oid =
            'extraction_runtime.bronze_table_contract_v1'
            ::regclass

          AND x.grantee <> c.relowner

    LOOP
        EXECUTE format(
            'REVOKE ALL ON
             extraction_runtime.bronze_table_contract_v1
             FROM %I',
            a.rolname
        );
    END LOOP;
END
$$;

-- Build a comparable structural signature.
-- Names of locally generated constraints are excluded.
-- Their definitions and validation properties are retained.

CREATE FUNCTION extraction_runtime.bronze_structure_signature(
    p_relation oid
)
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path = pg_catalog
AS $$
SELECT jsonb_build_object(

    'columns',

    (
        SELECT jsonb_agg(
            jsonb_build_object(
                'name',a.attname,
                'type',format_type(a.atttypid,a.atttypmod),
                'not_null',a.attnotnull,
                'identity',a.attidentity,
                'generated',a.attgenerated,
                'collation',a.attcollation,
                'default',pg_get_expr(d.adbin,d.adrelid)
            )
            ORDER BY a.attnum
        )

        FROM pg_attribute a

        LEFT JOIN pg_attrdef d
          ON d.adrelid = a.attrelid
         AND d.adnum = a.attnum

        WHERE a.attrelid = p_relation

          AND a.attnum > 0

          AND NOT a.attisdropped
    ),

    'constraints',

    (
        SELECT jsonb_agg(
            jsonb_build_object(
                'type',c.contype,
                'definition',pg_get_constraintdef(c.oid,false),
                'validated',c.convalidated,
                'deferrable',c.condeferrable,
                'deferred',c.condeferred
            )
            ORDER BY
                c.contype,
                pg_get_constraintdef(c.oid,false)
        )

        FROM pg_constraint c

        WHERE c.conrelid = p_relation
    )

);
$$;

-- Validate structural and security properties.

CREATE FUNCTION extraction_runtime.validate_managed_bronze_table(
    p_relation oid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_reference oid :=
        'extraction_runtime.bronze_table_contract_v1'
        ::regclass;

BEGIN

    IF p_relation IS NULL THEN
        RAISE EXCEPTION 'Managed Bronze relation missing';
    END IF;

    IF NOT EXISTS (

        SELECT 1
        FROM pg_class c

        WHERE c.oid = p_relation

          AND c.relkind = 'r'

          AND c.relpersistence = 'p'

          AND NOT c.relrowsecurity

          AND NOT c.relforcerowsecurity

          AND NOT c.relispartition

          AND pg_get_userbyid(c.relowner) = 'postgres'

    ) THEN

        RAISE EXCEPTION
            'Managed Bronze relation security mismatch';

    END IF;

    IF extraction_runtime.bronze_structure_signature(
        p_relation
    ) IS DISTINCT FROM
       extraction_runtime.bronze_structure_signature(
        v_reference
    )
    THEN

        RAISE EXCEPTION
            'Managed Bronze structural contract mismatch';

    END IF;

    IF EXISTS (

        SELECT 1 FROM pg_trigger

        WHERE tgrelid = p_relation

          AND NOT tgisinternal

    ) THEN

        RAISE EXCEPTION
            'Unexpected user-defined Bronze trigger';

    END IF;

    IF EXISTS (

        SELECT 1 FROM pg_rewrite

        WHERE ev_class = p_relation

    ) THEN

        RAISE EXCEPTION
            'Unexpected Bronze rewrite rule';

    END IF;

    IF EXISTS (

        SELECT 1 FROM pg_policy

        WHERE polrelid = p_relation

    ) THEN

        RAISE EXCEPTION
            'Unexpected Bronze row security policy';

    END IF;

    IF EXISTS (

        SELECT 1 FROM pg_inherits

        WHERE inhrelid = p_relation

           OR inhparent = p_relation

    ) THEN

        RAISE EXCEPTION
            'Unexpected Bronze inheritance';

    END IF;

    -- Reject disabled or altered internal FK triggers.

    IF EXISTS (

        SELECT 1 FROM pg_trigger

        WHERE tgrelid = p_relation

          AND tgisinternal

          AND tgenabled <> 'O'

    ) THEN

        RAISE EXCEPTION
            'Bronze internal constraint trigger disabled or altered';

    END IF;

    -- Reject invalid indexes and additional unique or
    -- exclusion indexes not owned by expected constraints.

    IF EXISTS (

        SELECT 1

        FROM pg_index i

        WHERE i.indrelid = p_relation

          AND (

              NOT i.indisvalid

              OR NOT i.indisready

              OR (
                  (i.indisunique OR i.indisexclusion)

                  AND NOT EXISTS (

                      SELECT 1

                      FROM pg_constraint c

                      WHERE c.conrelid = p_relation

                        AND c.conindid = i.indexrelid

                  )
              )
          )

    ) THEN

        RAISE EXCEPTION
            'Unexpected Bronze index contract';

    END IF;

    -- Check column-level grants as well as table grants.

    IF EXISTS (

        SELECT 1

        FROM pg_attribute a

        JOIN pg_class c ON c.oid = a.attrelid

        CROSS JOIN LATERAL aclexplode(a.attacl) x

        WHERE a.attrelid = p_relation

          AND a.attnum > 0

          AND x.grantee <> c.relowner

          AND (
              x.grantee = 0

              OR x.privilege_type IN (
                  'INSERT','UPDATE','REFERENCES'
              )
          )

    ) THEN

        RAISE EXCEPTION
            'Unexpected Bronze column permissions';

    END IF;

END
$$;

-- Preserve the accepted table creation implementation.
-- Add a hardened wrapper around it.

ALTER FUNCTION
    extraction_runtime.ensure_bronze_dataset_table(uuid,uuid)
RENAME TO
    ensure_bronze_dataset_table_v1_internal;

CREATE FUNCTION extraction_runtime.ensure_bronze_dataset_table(
    p_run_id uuid,
    p_file_id uuid
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_name text;
    v_relation oid;
BEGIN

    -- FDW authority is transaction-snapshot based.
    -- Reject unnecessarily long or non-standard transactions.

    IF current_setting('transaction_isolation')
       <> 'read committed'
    THEN

        RAISE EXCEPTION
            'Bronze loading requires read committed isolation';

    END IF;

    IF clock_timestamp() - transaction_timestamp()
       > interval '2 minutes'
    THEN

        RAISE EXCEPTION
            'Bronze loading transaction is too old';

    END IF;

    v_name :=
        extraction_runtime.ensure_bronze_dataset_table_v1_internal(
            p_run_id,p_file_id
        );

    v_relation := to_regclass(v_name);

    -- Prevent conflicting table DDL until this transaction
    -- completes. The existing destination advisory lock
    -- remains in place.

    EXECUTE format(
        'LOCK TABLE %s IN SHARE ROW EXCLUSIVE MODE',
        v_relation::regclass
    );

    PERFORM extraction_runtime.validate_managed_bronze_table(
        v_relation
    );

    RETURN v_name;

END
$$;

-- Explicitly restrict all new helpers.

DO $$
DECLARE
    a record;
BEGIN
    FOR a IN

        SELECT DISTINCT
            p.oid::regprocedure::text AS signature,
            r.rolname

        FROM pg_proc p

        CROSS JOIN LATERAL aclexplode(
            COALESCE(
                p.proacl,
                acldefault('f',p.proowner)
            )
        ) x

        JOIN pg_roles r ON r.oid = x.grantee

        WHERE p.oid IN (

            'extraction_runtime.bronze_structure_signature(oid)'
                ::regprocedure,

            'extraction_runtime.validate_managed_bronze_table(oid)'
                ::regprocedure,

            'extraction_runtime.ensure_bronze_dataset_table(uuid,uuid)'
                ::regprocedure,

            'extraction_runtime.ensure_bronze_dataset_table_v1_internal(uuid,uuid)'
                ::regprocedure
        )

          AND x.grantee <> p.proowner

    LOOP

        EXECUTE format(
            'REVOKE ALL ON FUNCTION %s FROM %I',
            a.signature,a.rolname
        );

    END LOOP;
END
$$;

REVOKE ALL ON FUNCTION

    extraction_runtime.bronze_structure_signature(oid),

    extraction_runtime.validate_managed_bronze_table(oid),

    extraction_runtime.ensure_bronze_dataset_table(uuid,uuid),

    extraction_runtime.ensure_bronze_dataset_table_v1_internal(uuid,uuid)

FROM PUBLIC;

-- Validate the standard reference before deployment.

SELECT extraction_runtime.validate_managed_bronze_table(
    'extraction_runtime.bronze_table_contract_v1'::regclass
);
