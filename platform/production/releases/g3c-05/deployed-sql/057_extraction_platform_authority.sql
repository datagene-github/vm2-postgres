-- Isolated candidate based on SHA256 e81794340b96ce2169a09b5dbde412e1f243ed27e87db28641fc6a2b0da60acf
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

DO $$
BEGIN
    IF current_database() <> 'datagene_platform_prod'
       OR current_user <> 'postgres'
    THEN
        RAISE EXCEPTION 'Incorrect platform target';
    END IF;

    PERFORM pg_advisory_xact_lock(61409,5701);
END
$$;

-- Production-only multi-database migration ledger.

ALTER TABLE public.schema_migrations
ADD CONSTRAINT schema_migration_database_check_v2
CHECK (
    target_database IN (
        'datagene_platform_prod',
        'datagene_prod'
    )
);

ALTER TABLE public.schema_migrations
DROP CONSTRAINT schema_migration_database_check;

ALTER TABLE public.schema_migrations
RENAME CONSTRAINT schema_migration_database_check_v2
TO schema_migration_database_check;

-- All new identities remain non-login until activation.

CREATE ROLE datagene_extraction_runtime_prod
NOLOGIN NOINHERIT NOSUPERUSER NOCREATEDB
NOCREATEROLE NOREPLICATION NOBYPASSRLS;

CREATE ROLE datagene_extraction_authority_prod
NOLOGIN NOINHERIT NOSUPERUSER NOCREATEDB
NOCREATEROLE NOREPLICATION NOBYPASSRLS;

CREATE ROLE datagene_extraction_receipt_prod
NOLOGIN NOINHERIT NOSUPERUSER NOCREATEDB
NOCREATEROLE NOREPLICATION NOBYPASSRLS;

GRANT datagene_extraction_control_prod,
      datagene_extraction_load_prod
TO datagene_extraction_runtime_prod;

-- Store the run that actually committed the rows.
-- This distinguishes fresh loading from receipt recovery.

ALTER TABLE public.ingestion_files
ADD COLUMN loaded_run_id uuid;

ALTER TABLE public.ingestion_files
ADD CONSTRAINT fk_ingestion_loaded_run
FOREIGN KEY (registration_id, loaded_run_id)
REFERENCES public.ingestion_runs(registration_id, run_id)
ON DELETE RESTRICT;

ALTER TABLE public.ingestion_files
ADD CONSTRAINT chk_ingestion_loaded_run
CHECK (
    (processing_status = 'loaded')
    =
    (loaded_run_id IS NOT NULL)
);

CREATE FUNCTION extraction_runtime.guard_loaded_run()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $$
BEGIN
    IF OLD.loaded_run_id IS NOT NULL
       AND NEW.loaded_run_id IS DISTINCT FROM OLD.loaded_run_id
    THEN
        RAISE EXCEPTION 'Original loading run is immutable';
    END IF;

    RETURN NEW;
END
$$;

CREATE TRIGGER trg_ingestion_loaded_run
BEFORE UPDATE ON public.ingestion_files
FOR EACH ROW
EXECUTE FUNCTION extraction_runtime.guard_loaded_run();

-- Minimal forward authority projection.
-- No passwords, Graph credential envelopes or tokens.

CREATE VIEW extraction_runtime.file_load_authority AS
SELECT
    registration_id,
    workspace_id,
    dataset_id,
    analytics_database::text,
    bronze_schema::text,
    bronze_table_name::text,
    run_id,
    file_id,
    drive_id::text,
    item_id::text,
    version_id::text,
    source_file_name::text
FROM extraction_runtime.authorised_file_loads;

REVOKE ALL ON extraction_runtime.file_load_authority
FROM PUBLIC;

GRANT USAGE ON SCHEMA extraction_runtime
TO datagene_extraction_authority_prod;

GRANT SELECT ON extraction_runtime.file_load_authority
TO datagene_extraction_authority_prod;

-- Reverse FDW server.
-- No user mapping or password installed in this migration.

CREATE EXTENSION IF NOT EXISTS postgres_fdw;

CREATE SERVER datagene_extraction_receipts_prod
FOREIGN DATA WRAPPER postgres_fdw
OPTIONS (
    host '127.0.0.1',
    port '5432',
    dbname 'datagene_prod',
    connect_timeout '5'
);

REVOKE ALL ON FOREIGN SERVER datagene_extraction_receipts_prod
FROM PUBLIC;

CREATE FOREIGN TABLE extraction_runtime.analytics_receipts (
    receipt_id uuid,
    registration_id uuid,
    workspace_id uuid,
    dataset_id uuid,
    run_id uuid,
    drive_id text,
    item_id text,
    version_id text,
    content_sha256 text,
    rows_loaded bigint,
    bronze_schema text,
    bronze_table_name text,
    committed_at timestamptz
)
SERVER datagene_extraction_receipts_prod
OPTIONS (
    schema_name 'extraction_runtime',
    table_name 'committed_receipts',
    updatable 'false'
);

REVOKE ALL ON extraction_runtime.analytics_receipts
FROM PUBLIC;

-- Independently reconcile a real committed receipt.

CREATE FUNCTION extraction_runtime.reconcile_ingestion_receipt(
    p_run_id uuid,
    p_file_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_run public.ingestion_runs%ROWTYPE;
    v_file public.ingestion_files%ROWTYPE;
    v_receipt record;
    v_config record;
BEGIN
    v_run := extraction_runtime.require_active_run(
        p_run_id, true
    );

    SELECT *
    INTO STRICT v_file
    FROM public.ingestion_files
    WHERE file_id = p_file_id
      AND registration_id = v_run.registration_id
      AND last_run_id = p_run_id
    FOR UPDATE;

    IF v_file.processing_status NOT IN ('processing','loaded')
    THEN
        RAISE EXCEPTION 'File is not claimed for reconciliation';
    END IF;

    SELECT *
    INTO STRICT v_config
    FROM public.eligible_flat_file_extraction_config
    WHERE registration_id = v_run.registration_id;

    SELECT *
    INTO v_receipt
    FROM extraction_runtime.analytics_receipts a
    WHERE a.registration_id = v_file.registration_id
      AND a.drive_id = v_file.drive_id
      AND a.item_id = v_file.item_id
      AND a.version_id = v_file.version_id;

    IF NOT FOUND THEN

        IF v_file.processing_status = 'loaded' THEN
            RAISE EXCEPTION 'Previously confirmed receipt missing';
        END IF;

        RETURN jsonb_build_object(
            'outcome','NOT_COMMITTED',
            'file_id',p_file_id
        );
    END IF;

    IF v_receipt.workspace_id IS DISTINCT FROM v_config.workspace_id
       OR v_receipt.dataset_id IS DISTINCT FROM v_config.dataset_id
       OR v_receipt.bronze_schema IS DISTINCT FROM v_config.bronze_schema
       OR v_receipt.bronze_table_name IS DISTINCT FROM v_config.bronze_table_name
    THEN
        RAISE EXCEPTION 'Receipt destination mismatch';
    END IF;

    IF v_file.processing_status = 'loaded' THEN

        IF v_file.receipt_id IS DISTINCT FROM v_receipt.receipt_id
           OR v_file.rows_loaded IS DISTINCT FROM v_receipt.rows_loaded
           OR v_file.content_sha256 IS DISTINCT FROM v_receipt.content_sha256
        THEN
            RAISE EXCEPTION 'Existing load evidence mismatch';
        END IF;

    ELSE

        UPDATE public.ingestion_files
        SET processing_status = 'loaded',
            archive_status = 'pending',
            receipt_id = v_receipt.receipt_id,
            loaded_run_id = v_receipt.run_id,
            rows_loaded = v_receipt.rows_loaded,
            content_sha256 = v_receipt.content_sha256,
            loaded_at = v_receipt.committed_at,
            error_code = NULL
        WHERE file_id = p_file_id;

    END IF;

    RETURN jsonb_build_object(
        'outcome','COMMITTED',
        'receipt_id',v_receipt.receipt_id,
        'loaded_run_id',v_receipt.run_id,
        'rows_loaded',v_receipt.rows_loaded,
        'newly_loaded_in_run',v_receipt.run_id = p_run_id
    );
END
$$;

-- Replace run completion with new/recovered row accounting.

CREATE OR REPLACE FUNCTION extraction_runtime.complete_ingestion_run(
    p_run_id uuid,
    p_error_code text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_run public.ingestion_runs%ROWTYPE;
    v_discovered bigint;
    v_loaded bigint;
    v_failed bigint;
    v_rows bigint;
    v_pending bigint;
    v_recovered bigint;
    v_status text;
BEGIN
    v_run := extraction_runtime.require_active_run(
        p_run_id,false
    );

    IF p_error_code IS NOT NULL
       AND p_error_code !~ '^[A-Z][A-Z0-9_]{0,99}$'
    THEN
        RAISE EXCEPTION 'Invalid completion error code';
    END IF;

    SELECT
        count(*),
        count(*) FILTER (
            WHERE processing_status = 'loaded'
        ),
        count(*) FILTER (
            WHERE processing_status <> 'loaded'
        ),
        COALESCE(sum(rows_loaded) FILTER (
            WHERE processing_status = 'loaded'
              AND loaded_run_id = p_run_id
        ),0),
        count(*) FILTER (
            WHERE processing_status = 'loaded'
              AND archive_status <> 'archived'
        ),
        count(*) FILTER (
            WHERE processing_status = 'loaded'
              AND loaded_run_id <> p_run_id
        )
    INTO
        v_discovered,
        v_loaded,
        v_failed,
        v_rows,
        v_pending,
        v_recovered
    FROM public.ingestion_files
    WHERE registration_id = v_run.registration_id
      AND last_run_id = p_run_id;

    IF v_failed = 0
       AND v_pending = 0
       AND p_error_code IS NULL
    THEN
        v_status := 'success';
    ELSIF v_loaded > 0 THEN
        v_status := 'partial_success';
    ELSE
        v_status := 'failed';
    END IF;

    UPDATE public.ingestion_runs
    SET status = v_status,
        completed_at = clock_timestamp(),
        files_discovered = v_discovered,
        files_loaded = v_loaded,
        files_failed = v_failed,
        rows_loaded = v_rows,
        error_code = p_error_code
    WHERE run_id = p_run_id;

    RETURN jsonb_build_object(
        'run_id',p_run_id,
        'status',v_status,
        'files_discovered',v_discovered,
        'files_loaded',v_loaded,
        'files_failed',v_failed,
        'rows_loaded',v_rows,
        'files_recovered',v_recovered,
        'archive_pending',v_pending
    );
END
$$;

-- Remove default function/table grants on new objects.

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
            COALESCE(p.proacl,acldefault('f',p.proowner))
        ) x
        JOIN pg_roles r ON r.oid = x.grantee
        WHERE p.oid IN (
            'extraction_runtime.guard_loaded_run()'::regprocedure,
            'extraction_runtime.reconcile_ingestion_receipt(uuid,uuid)'::regprocedure
        )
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
        CROSS JOIN LATERAL aclexplode(
            COALESCE(c.relacl,acldefault('r',c.relowner))
        ) x
        JOIN pg_roles r ON r.oid = x.grantee
        WHERE c.oid IN (
            'extraction_runtime.file_load_authority'::regclass,
            'extraction_runtime.analytics_receipts'::regclass
        )
        AND x.grantee <> c.relowner
    LOOP
        EXECUTE format(
            'REVOKE ALL ON extraction_runtime.%I FROM %I',
            a.relname,a.rolname
        );
    END LOOP;
END
$$;

REVOKE ALL ON FUNCTION
    extraction_runtime.guard_loaded_run(),
    extraction_runtime.reconcile_ingestion_receipt(uuid,uuid)
FROM PUBLIC;

GRANT SELECT ON extraction_runtime.file_load_authority
TO datagene_extraction_authority_prod;

-- Reconciliation execution is withheld until authentication.
