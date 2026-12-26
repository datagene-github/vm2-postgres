-- Isolated candidate based on SHA256 a760e68be394a8df4ebd75c14b5750929e730d2cf0c61ae81d0b824038e1d2fe
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

DO $$
BEGIN
    IF current_database() <> 'datagene_platform_prod'
       OR current_user <> 'postgres'
    THEN
        RAISE EXCEPTION 'Incorrect platform target';
    END IF;

    PERFORM pg_advisory_xact_lock(61409,5901);
END
$$;

CREATE INDEX ix_ingestion_files_recovery
ON public.ingestion_files (
    registration_id,
    first_discovered_at,
    file_id
)
WHERE processing_status IN (
    'discovered','processing','failed'
)
OR (
    processing_status = 'loaded'
    AND archive_status IN ('pending','failed')
);

-- Discover outstanding work independently of
-- a SharePoint folder listing.

CREATE FUNCTION extraction_runtime.list_recoverable_files(
    p_run_id uuid
)
RETURNS TABLE (
    file_id uuid,
    registration_id uuid,
    drive_id text,
    item_id text,
    version_id text,
    source_file_name text,
    source_size_bytes bigint,
    processing_status text,
    archive_status text,
    receipt_id uuid,
    content_sha256 text,
    attempt_count integer,
    recovery_action text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
    v_run public.ingestion_runs%ROWTYPE;
BEGIN

    v_run := extraction_runtime.require_active_run(
        p_run_id,true
    );

    RETURN QUERY

    SELECT
        f.file_id,
        f.registration_id,
        f.drive_id,
        f.item_id,
        f.version_id,
        f.source_file_name,
        f.source_size_bytes,
        f.processing_status,
        f.archive_status,
        f.receipt_id,
        f.content_sha256,
        f.attempt_count,

        CASE

            WHEN f.processing_status = 'loaded'
            THEN 'VERIFY_ARCHIVE_LOCATION'

            ELSE 'CHECK_RECEIPT_THEN_RECOVER'

        END::text

    FROM public.ingestion_files f

    WHERE f.registration_id = v_run.registration_id

      AND (
          f.processing_status IN (
              'discovered','processing','failed'
          )

          OR (
              f.processing_status = 'loaded'
              AND f.archive_status IN (
                  'pending','failed'
              )
          )
      )

    ORDER BY
        f.first_discovered_at,
        f.file_id;

END
$$;

-- Discovering recovery work does not claim it.
-- Claiming remains the responsibility of the existing
-- register_ingestion_file function.

DO $$
DECLARE
    a record;
BEGIN
    FOR a IN

        SELECT DISTINCT r.rolname

        FROM pg_proc p

        CROSS JOIN LATERAL aclexplode(
            COALESCE(
                p.proacl,
                acldefault('f',p.proowner)
            )
        ) x

        JOIN pg_roles r ON r.oid = x.grantee

        WHERE p.oid =
            'extraction_runtime.list_recoverable_files(uuid)'
            ::regprocedure

          AND x.grantee <> p.proowner

    LOOP
        EXECUTE format(
            'REVOKE ALL ON FUNCTION
             extraction_runtime.list_recoverable_files(uuid)
             FROM %I',
            a.rolname
        );
    END LOOP;
END
$$;

REVOKE ALL ON FUNCTION
    extraction_runtime.list_recoverable_files(uuid)
FROM PUBLIC;

GRANT EXECUTE ON FUNCTION
    extraction_runtime.list_recoverable_files(uuid)
TO datagene_extraction_control_prod;

COMMENT ON FUNCTION
    extraction_runtime.list_recoverable_files(uuid)
IS 'Registration-scoped recovery discovery independent of SharePoint Current folder listings';
