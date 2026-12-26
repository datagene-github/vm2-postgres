-- Isolated candidate based on SHA256 c96df10cdfa4a9c1cbeef13d968f56b36fec9c84a97feeee69e4715380f56cec
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

DO $$
BEGIN
    IF current_database() <> 'datagene_prod'
       OR current_user <> 'postgres'
    THEN
        RAISE EXCEPTION 'Incorrect analytics target';
    END IF;

    PERFORM pg_advisory_xact_lock(61409,5801);
END
$$;

CREATE SCHEMA extraction_runtime AUTHORIZATION postgres;

REVOKE ALL ON SCHEMA extraction_runtime FROM PUBLIC;

-- New dedicated forward server.
-- The previous provisioning server is not changed.

CREATE SERVER datagene_extraction_authority_prod
FOREIGN DATA WRAPPER postgres_fdw
OPTIONS (
    host '127.0.0.1',
    port '5432',
    dbname 'datagene_platform_prod',
    connect_timeout '5'
);

REVOKE ALL ON FOREIGN SERVER datagene_extraction_authority_prod
FROM PUBLIC;

CREATE FOREIGN TABLE extraction_runtime.platform_file_authority (
    registration_id uuid,
    workspace_id uuid,
    dataset_id uuid,
    analytics_database text,
    bronze_schema text,
    bronze_table_name text,
    run_id uuid,
    file_id uuid,
    drive_id text,
    item_id text,
    version_id text,
    source_file_name text
)
SERVER datagene_extraction_authority_prod
OPTIONS (
    schema_name 'extraction_runtime',
    table_name 'file_load_authority',
    updatable 'false'
);

ALTER TABLE public.bronze_ingestion_receipts
ADD COLUMN extract_date date NOT NULL,
ADD COLUMN payload_sha256 text NOT NULL
CHECK (payload_sha256 ~ '^[a-f0-9]{64}$');

-- Read-only receipt evidence exposed to the platform.

CREATE VIEW extraction_runtime.committed_receipts AS
SELECT
    receipt_id,
    registration_id,
    workspace_id,
    dataset_id,
    run_id,
    drive_id,
    item_id,
    version_id,
    content_sha256,
    rows_loaded,
    bronze_schema,
    bronze_table_name,
    committed_at
FROM public.bronze_ingestion_receipts;

-- Resolve authority and validate the managed physical schema.

CREATE FUNCTION extraction_runtime.resolve_file_authority(
    p_run_id uuid,
    p_file_id uuid
)
RETURNS extraction_runtime.platform_file_authority
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_auth extraction_runtime.platform_file_authority%ROWTYPE;
    v_schema record;
BEGIN
    IF p_run_id IS NULL OR p_file_id IS NULL THEN
        RAISE EXCEPTION 'Run ID and file ID are required';
    END IF;

    SELECT *
    INTO v_auth
    FROM extraction_runtime.platform_file_authority
    WHERE run_id = p_run_id
      AND file_id = p_file_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No active file loading authority';
    END IF;

    IF v_auth.analytics_database <> current_database()
       OR current_database() <> 'datagene_prod'
       OR v_auth.bronze_schema IS NULL
       OR v_auth.bronze_schema !~ '^[a-z][a-z0-9_]*$'
       OR octet_length(v_auth.bronze_schema) > 63
       OR v_auth.bronze_schema ~ '^pg_'
       OR v_auth.bronze_schema = 'zy_bishopsstortford_bronze'
       OR v_auth.bronze_table_name IS NULL
       OR v_auth.bronze_table_name !~ '^[a-z][a-z0-9_]*$'
       OR octet_length(v_auth.bronze_table_name) > 63
       OR v_auth.bronze_table_name ~ '^pg_'
    THEN
        RAISE EXCEPTION 'Invalid authorised destination';
    END IF;

    SELECT
        n.oid,
        pg_get_userbyid(n.nspowner) AS owner,
        obj_description(n.oid,'pg_namespace') AS marker,
        n.nspacl,
        n.nspowner
    INTO STRICT v_schema
    FROM pg_namespace n
    WHERE n.nspname = v_auth.bronze_schema;

    IF v_schema.owner <> 'postgres'
       OR v_schema.marker IS DISTINCT FROM
          'datagene-managed-bronze:' || v_auth.workspace_id::text
    THEN
        RAISE EXCEPTION 'Workspace schema ownership mismatch';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM aclexplode(
            COALESCE(v_schema.nspacl,
                     acldefault('n',v_schema.nspowner))
        ) x
        WHERE x.grantee <> v_schema.nspowner
          AND (
              x.privilege_type = 'CREATE'
              OR x.grantee = 0
          )
    ) THEN
        RAISE EXCEPTION 'Workspace schema security mismatch';
    END IF;

    RETURN v_auth;
END
$$;

-- Internal controlled table creation.
-- The caller cannot execute this helper directly.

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
    v_auth extraction_runtime.platform_file_authority%ROWTYPE;
    v_relation oid;
    v_marker text;
    v_actual_columns text[];
    v_expected_columns text[] := ARRAY[
        'id:bigint',
        'batch_id:uuid',
        'source_file_name:text',
        'extract_date:date',
        'ingested_at:timestamp with time zone',
        'raw_data:jsonb',
        'registration_id:uuid',
        'source_row_number:bigint'
    ];
    v_acl record;
    v_created boolean := false;
BEGIN
    v_auth := extraction_runtime.resolve_file_authority(
        p_run_id,p_file_id
    );

    PERFORM pg_advisory_xact_lock(
        hashtextextended(
            'bronze-destination:'
            || v_auth.bronze_schema || '.'
            || v_auth.bronze_table_name,0
        )
    );

    v_marker :=
        'datagene-managed-dataset:'
        || v_auth.workspace_id::text || ':'
        || v_auth.dataset_id::text || ':v1';

    v_relation := to_regclass(
        format('%I.%I',
            v_auth.bronze_schema,
            v_auth.bronze_table_name
        )
    );

    IF v_relation IS NULL THEN

        EXECUTE format(
            'CREATE TABLE %I.%I (
                id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
                batch_id uuid NOT NULL
                    REFERENCES public.bronze_ingestion_receipts(receipt_id)
                    ON DELETE RESTRICT,
                source_file_name text NOT NULL,
                extract_date date NOT NULL,
                ingested_at timestamptz NOT NULL
                    DEFAULT clock_timestamp(),
                raw_data jsonb NOT NULL
                    CHECK (jsonb_typeof(raw_data) = ''object''),
                registration_id uuid NOT NULL,
                source_row_number bigint NOT NULL
                    CHECK (source_row_number > 0),
                UNIQUE(batch_id,source_row_number)
            )',
            v_auth.bronze_schema,
            v_auth.bronze_table_name
        );

        EXECUTE format(
            'COMMENT ON TABLE %I.%I IS %L',
            v_auth.bronze_schema,
            v_auth.bronze_table_name,
            v_marker
        );

        v_relation := to_regclass(
            format('%I.%I',
                v_auth.bronze_schema,
                v_auth.bronze_table_name
            )
        );

        v_created := true;

    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_class c
        WHERE c.oid = v_relation
          AND c.relkind = 'r'
          AND pg_get_userbyid(c.relowner) = 'postgres'
          AND obj_description(c.oid,'pg_class') = v_marker
    ) THEN
        RAISE EXCEPTION 'Unrecognised existing Bronze table';
    END IF;

    SELECT array_agg(
        attname::text || ':' || format_type(atttypid,atttypmod)
        ORDER BY attnum
    )
    INTO v_actual_columns
    FROM pg_attribute
    WHERE attrelid = v_relation
      AND attnum > 0
      AND NOT attisdropped;

    IF v_actual_columns IS DISTINCT FROM v_expected_columns
    THEN
        RAISE EXCEPTION 'Bronze table column contract mismatch';
    END IF;

    IF v_created THEN

        EXECUTE format(
            'REVOKE ALL ON TABLE %I.%I FROM PUBLIC',
            v_auth.bronze_schema,
            v_auth.bronze_table_name
        );

        FOR v_acl IN
            SELECT DISTINCT r.rolname
            FROM pg_class c
            CROSS JOIN LATERAL aclexplode(
                COALESCE(c.relacl,acldefault('r',c.relowner))
            ) x
            JOIN pg_roles r ON r.oid = x.grantee
            WHERE c.oid = v_relation
              AND x.grantee <> c.relowner
        LOOP
            EXECUTE format(
                'REVOKE ALL ON TABLE %I.%I FROM %I',
                v_auth.bronze_schema,
                v_auth.bronze_table_name,
                v_acl.rolname
            );
        END LOOP;

    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_class c
        CROSS JOIN LATERAL aclexplode(
            COALESCE(c.relacl,acldefault('r',c.relowner))
        ) x
        WHERE c.oid = v_relation
          AND x.grantee <> c.relowner
          AND (
              x.grantee = 0
              OR x.privilege_type IN (
                  'INSERT','UPDATE','DELETE','TRUNCATE','TRIGGER'
              )
          )
    ) THEN
        RAISE EXCEPTION 'Bronze table write security mismatch';
    END IF;

    RETURN format(
        '%I.%I',
        v_auth.bronze_schema,
        v_auth.bronze_table_name
    );
END
$$;

-- Atomic file loading entry point.

CREATE FUNCTION extraction_runtime.load_bronze_file(
    p_run_id uuid,
    p_file_id uuid,
    p_extract_date date,
    p_content_sha256 text,
    p_rows jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_auth extraction_runtime.platform_file_authority%ROWTYPE;
    v_receipt public.bronze_ingestion_receipts%ROWTYPE;
    v_payload_hash text;
    v_inserted bigint;
    v_expected bigint;
BEGIN
    IF p_run_id IS NULL OR p_file_id IS NULL
       OR p_extract_date IS NULL
       OR p_content_sha256 IS NULL
       OR p_content_sha256 !~ '^[a-f0-9]{64}$'
       OR p_rows IS NULL
       OR jsonb_typeof(p_rows) <> 'array'
    THEN
        RAISE EXCEPTION 'Invalid loading parameters';
    END IF;

    IF octet_length(p_rows::text) > 67108864
       OR jsonb_array_length(p_rows) > 50000
    THEN
        RAISE EXCEPTION 'File exceeds initial atomic payload limit';
    END IF;

    IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(p_rows) x
        WHERE jsonb_typeof(x.value) <> 'object'
    ) THEN
        RAISE EXCEPTION 'Every Bronze row must be a JSON object';
    END IF;

    v_expected := jsonb_array_length(p_rows);

    v_payload_hash := encode(
        sha256(convert_to(p_rows::text,'UTF8')),
        'hex'
    );

    PERFORM pg_advisory_xact_lock(
        hashtextextended('bronze-file:' || p_file_id::text,0)
    );

    v_auth := extraction_runtime.resolve_file_authority(
        p_run_id,p_file_id
    );

    PERFORM pg_advisory_xact_lock(
        hashtextextended(
            'bronze-registration:' || v_auth.registration_id::text,0
        )
    );

    SELECT *
    INTO v_receipt
    FROM public.bronze_ingestion_receipts
    WHERE registration_id = v_auth.registration_id
      AND drive_id = v_auth.drive_id
      AND item_id = v_auth.item_id
      AND version_id = v_auth.version_id;

    IF FOUND THEN

        IF v_receipt.content_sha256 IS DISTINCT FROM p_content_sha256
           OR v_receipt.payload_sha256 IS DISTINCT FROM v_payload_hash
           OR v_receipt.extract_date IS DISTINCT FROM p_extract_date
           OR v_receipt.workspace_id IS DISTINCT FROM v_auth.workspace_id
           OR v_receipt.dataset_id IS DISTINCT FROM v_auth.dataset_id
           OR v_receipt.bronze_schema IS DISTINCT FROM v_auth.bronze_schema
           OR v_receipt.bronze_table_name IS DISTINCT FROM v_auth.bronze_table_name
        THEN
            RAISE EXCEPTION 'Existing receipt conflicts with file payload or destination';
        END IF;

        RETURN jsonb_build_object(
            'outcome','ALREADY_COMMITTED',
            'receipt_id',v_receipt.receipt_id,
            'rows_loaded',v_receipt.rows_loaded,
            'bronze_schema',v_receipt.bronze_schema,
            'bronze_table_name',v_receipt.bronze_table_name
        );

    END IF;

    PERFORM extraction_runtime.ensure_bronze_dataset_table(
        p_run_id,p_file_id
    );

    -- The receipt is inserted first because Bronze rows
    -- reference it. Neither is visible until commit.

    INSERT INTO public.bronze_ingestion_receipts (
        registration_id,workspace_id,dataset_id,
        run_id,drive_id,item_id,version_id,
        source_file_name,content_sha256,
        bronze_schema,bronze_table_name,rows_loaded,
        extract_date,payload_sha256
    )
    VALUES (
        v_auth.registration_id,
        v_auth.workspace_id,
        v_auth.dataset_id,
        p_run_id,
        v_auth.drive_id,
        v_auth.item_id,
        v_auth.version_id,
        v_auth.source_file_name,
        p_content_sha256,
        v_auth.bronze_schema,
        v_auth.bronze_table_name,
        v_expected,
        p_extract_date,
        v_payload_hash
    )
    RETURNING * INTO v_receipt;

    EXECUTE format(
        'INSERT INTO %I.%I (
            batch_id,source_file_name,extract_date,
            raw_data,registration_id,source_row_number
         )
         SELECT $1,$2,$3,x.value,$4,x.ordinality
         FROM jsonb_array_elements($5)
         WITH ORDINALITY AS x(value,ordinality)',
        v_auth.bronze_schema,
        v_auth.bronze_table_name
    )
    USING
        v_receipt.receipt_id,
        v_auth.source_file_name,
        p_extract_date,
        v_auth.registration_id,
        p_rows;

    GET DIAGNOSTICS v_inserted = ROW_COUNT;

    IF v_inserted <> v_expected THEN
        RAISE EXCEPTION 'Bronze row count mismatch';
    END IF;

    RETURN jsonb_build_object(
        'outcome','LOADED',
        'receipt_id',v_receipt.receipt_id,
        'rows_loaded',v_inserted,
        'bronze_schema',v_auth.bronze_schema,
        'bronze_table_name',v_auth.bronze_table_name
    );
END
$$;

-- Controlled receipt lookup before downloading or loading again.

CREATE FUNCTION extraction_runtime.get_bronze_ingestion_receipt(
    p_run_id uuid,
    p_file_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_auth extraction_runtime.platform_file_authority%ROWTYPE;
    v_receipt public.bronze_ingestion_receipts%ROWTYPE;
BEGIN
    v_auth := extraction_runtime.resolve_file_authority(
        p_run_id,p_file_id
    );

    SELECT *
    INTO v_receipt
    FROM public.bronze_ingestion_receipts
    WHERE registration_id = v_auth.registration_id
      AND drive_id = v_auth.drive_id
      AND item_id = v_auth.item_id
      AND version_id = v_auth.version_id;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('outcome','NOT_COMMITTED');
    END IF;

    IF v_receipt.workspace_id IS DISTINCT FROM v_auth.workspace_id
       OR v_receipt.dataset_id IS DISTINCT FROM v_auth.dataset_id
       OR v_receipt.bronze_schema IS DISTINCT FROM v_auth.bronze_schema
       OR v_receipt.bronze_table_name IS DISTINCT FROM v_auth.bronze_table_name
    THEN
        RAISE EXCEPTION 'Receipt destination mismatch';
    END IF;

    RETURN jsonb_build_object(
        'outcome','COMMITTED',
        'receipt_id',v_receipt.receipt_id,
        'rows_loaded',v_receipt.rows_loaded,
        'content_sha256',v_receipt.content_sha256
    );
END
$$;

-- Remove all default grants from the private runtime objects.

DO $$
DECLARE
    a record;
BEGIN
    FOR a IN
        SELECT DISTINCT
            p.oid::regprocedure::text AS signature,
            r.rolname
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        CROSS JOIN LATERAL aclexplode(
            COALESCE(p.proacl,acldefault('f',p.proowner))
        ) x
        JOIN pg_roles r ON r.oid = x.grantee
        WHERE n.nspname = 'extraction_runtime'
          AND x.grantee <> p.proowner
    LOOP
        EXECUTE format(
            'REVOKE ALL ON FUNCTION %s FROM %I',
            a.signature,a.rolname
        );
    END LOOP;

    FOR a IN
        SELECT DISTINCT c.relname,r.rolname
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        CROSS JOIN LATERAL aclexplode(
            COALESCE(c.relacl,acldefault('r',c.relowner))
        ) x
        JOIN pg_roles r ON r.oid = x.grantee
        WHERE n.nspname = 'extraction_runtime'
          AND c.relkind IN ('v','f')
          AND x.grantee <> c.relowner
    LOOP
        EXECUTE format(
            'REVOKE ALL ON extraction_runtime.%I FROM %I',
            a.relname,a.rolname
        );
    END LOOP;
END
$$;

REVOKE ALL ON ALL FUNCTIONS
IN SCHEMA extraction_runtime FROM PUBLIC;

REVOKE ALL ON ALL TABLES
IN SCHEMA extraction_runtime FROM PUBLIC;

GRANT USAGE ON SCHEMA extraction_runtime
TO datagene_extraction_receipt_prod,
   datagene_extraction_load_prod;

GRANT SELECT ON extraction_runtime.committed_receipts
TO datagene_extraction_receipt_prod;

-- Loader execution grants withheld until authentication.
