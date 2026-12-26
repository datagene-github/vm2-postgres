-- Isolated candidate based on SHA256 69f1f44c0cd5980fe0f6e11d337626f6f71dd264d374a35f39884cd9a2e056f3
SET LOCAL lock_timeout = '5s';

SET LOCAL statement_timeout = '60s';

DO $$
BEGIN

    IF current_database() <> 'datagene_platform_prod'
       OR current_user <> 'postgres'
    THEN

        RAISE EXCEPTION 'Incorrect migration target';

    END IF;

    PERFORM pg_advisory_xact_lock(61409, 5601);

END
$$;

-- ==================================================
-- Runtime API functions
-- ==================================================

CREATE SCHEMA extraction_runtime AUTHORIZATION postgres;

REVOKE ALL ON SCHEMA extraction_runtime FROM PUBLIC;

GRANT USAGE ON SCHEMA extraction_runtime

TO datagene_extraction_control_prod;

-- ==================================================
-- 1. Validate active run and acquire its row lock
-- ==================================================

CREATE FUNCTION extraction_runtime.require_active_run(

    p_run_id uuid,

    p_require_eligible boolean DEFAULT true

)

RETURNS public.ingestion_runs

LANGUAGE plpgsql

SECURITY DEFINER

SET search_path = pg_catalog

AS $function$

DECLARE

    v_run public.ingestion_runs%ROWTYPE;

BEGIN

    SELECT *

    INTO STRICT v_run

    FROM public.ingestion_runs

    WHERE run_id = p_run_id

    FOR UPDATE;

    IF v_run.status <> 'running' THEN

        RAISE EXCEPTION
            'Run is no longer active';

    END IF;

    IF v_run.heartbeat_at <
        clock_timestamp() - interval '30 minutes'
    THEN

        RAISE EXCEPTION
            'Run lease has expired';

    END IF;

    IF p_require_eligible

       AND NOT EXISTS (

           SELECT 1

           FROM public.eligible_flat_file_extraction_config e

           WHERE e.registration_id =
               v_run.registration_id

       )

    THEN

        RAISE EXCEPTION
            'Registration is no longer eligible';

    END IF;

    RETURN v_run;

END

$function$;

-- ==================================================
-- 2. Start source execution
-- ==================================================

CREATE FUNCTION extraction_runtime.start_ingestion_run(

    p_registration_id uuid,

    p_orchestration_id uuid,

    p_trigger_type text DEFAULT 'manual'

)

RETURNS uuid

LANGUAGE plpgsql

SECURITY DEFINER

SET search_path = pg_catalog

AS $function$

DECLARE

    v_run_id uuid;

BEGIN

    IF p_registration_id IS NULL

       OR p_orchestration_id IS NULL

       OR p_trigger_type IS NULL

       OR p_trigger_type NOT IN (

           'manual',

           'scheduled',

           'retry'

       )

    THEN

        RAISE EXCEPTION 'Invalid run configuration';

    END IF;

    PERFORM pg_advisory_xact_lock(

        hashtextextended(

            'extraction-run:' ||
            p_registration_id::text,

            0

        )

    );

    IF NOT EXISTS (

        SELECT 1

        FROM public.eligible_flat_file_extraction_config

        WHERE registration_id =
            p_registration_id

    ) THEN

        RAISE EXCEPTION 'Registration is not eligible';

    END IF;

    UPDATE public.ingestion_runs

    SET

        status = 'failed',

        completed_at = clock_timestamp(),

        error_code = 'RUN_LEASE_EXPIRED'

    WHERE registration_id = p_registration_id

      AND status = 'running'

      AND heartbeat_at <
          clock_timestamp() - interval '30 minutes';

    IF EXISTS (

        SELECT 1

        FROM public.ingestion_runs

        WHERE registration_id = p_registration_id

          AND status = 'running'

    ) THEN

        RAISE EXCEPTION 'Active extraction run already exists';

    END IF;

    INSERT INTO public.ingestion_runs (

        registration_id,

        orchestration_id,

        trigger_type,

        started_at,

        heartbeat_at

    )

    VALUES (

        p_registration_id,

        p_orchestration_id,

        p_trigger_type,

        clock_timestamp(),

        clock_timestamp()

    )

    RETURNING run_id INTO v_run_id;

    RETURN v_run_id;

END

$function$;

-- ==================================================
-- 3. Maintain heartbeat
-- ==================================================

CREATE FUNCTION extraction_runtime.heartbeat_ingestion_run(

    p_run_id uuid

)

RETURNS timestamptz

LANGUAGE plpgsql

SECURITY DEFINER

SET search_path = pg_catalog

AS $function$

DECLARE

    v_heartbeat timestamptz;

BEGIN

    PERFORM extraction_runtime.require_active_run(

        p_run_id,

        true

    );

    UPDATE public.ingestion_runs

    SET heartbeat_at = clock_timestamp()

    WHERE run_id = p_run_id

    RETURNING heartbeat_at INTO v_heartbeat;

    RETURN v_heartbeat;

END

$function$;

-- ==================================================
-- 4. Register or reclaim a file version
-- ==================================================

CREATE FUNCTION extraction_runtime.register_ingestion_file(

    p_run_id uuid,

    p_drive_id text,

    p_item_id text,

    p_version_id text,

    p_file_name text,

    p_size_bytes bigint DEFAULT NULL

)

RETURNS jsonb

LANGUAGE plpgsql

SECURITY DEFINER

SET search_path = pg_catalog

AS $function$

DECLARE

    v_run public.ingestion_runs%ROWTYPE;

    v_file public.ingestion_files%ROWTYPE;

    v_action text;

BEGIN

    v_run := extraction_runtime.require_active_run(

        p_run_id,

        true

    );

    IF NOT EXISTS (

        SELECT 1

        FROM public.eligible_flat_file_extraction_config e

        WHERE e.registration_id =
            v_run.registration_id

          AND e.sharepoint_drive_id =
            p_drive_id

    ) THEN

        RAISE EXCEPTION
            'File drive is not authorised for this registration';

    END IF;

    IF p_item_id IS NULL

       OR btrim(p_item_id) = ''

       OR p_version_id IS NULL

       OR btrim(p_version_id) = ''

       OR p_file_name IS NULL

       OR btrim(p_file_name) = ''

       OR p_file_name ~ '[/\\]'

       OR length(p_file_name) > 255

       OR p_size_bytes < 0

    THEN

        RAISE EXCEPTION 'Invalid source file metadata';

    END IF;

    INSERT INTO public.ingestion_files (

        registration_id,

        first_run_id,

        last_run_id,

        drive_id,

        item_id,

        version_id,

        source_file_name,

        source_size_bytes,

        processing_status

    )

    VALUES (

        v_run.registration_id,

        p_run_id,

        p_run_id,

        p_drive_id,

        p_item_id,

        p_version_id,

        p_file_name,

        p_size_bytes,

        'discovered'

    )

    ON CONFLICT (

        registration_id,

        drive_id,

        item_id,

        version_id

    )

    DO NOTHING;

    SELECT *

    INTO STRICT v_file

    FROM public.ingestion_files

    WHERE registration_id =
        v_run.registration_id

      AND drive_id = p_drive_id

      AND item_id = p_item_id

      AND version_id = p_version_id

    FOR UPDATE;

    IF v_file.processing_status = 'loaded' THEN

        IF v_file.archive_status = 'archived' THEN

            v_action := 'SKIP_ARCHIVED';

        ELSE

            v_action := 'ARCHIVE_ONLY';

        END IF;

    ELSIF v_file.processing_status = 'rejected' THEN

        v_action := 'SKIP_REJECTED';

    ELSE

        v_action := 'CHECK_RECEIPT_THEN_LOAD';

    END IF;

    UPDATE public.ingestion_files

    SET

        last_run_id = p_run_id,

        last_attempt_at = clock_timestamp(),

        attempt_count = attempt_count + CASE

            WHEN last_run_id IS DISTINCT FROM p_run_id
              OR attempt_count = 0

            THEN 1

            ELSE 0

        END,

        processing_status = CASE

            WHEN v_action =
                'CHECK_RECEIPT_THEN_LOAD'

            THEN 'processing'

            ELSE processing_status

        END

    WHERE file_id = v_file.file_id

    RETURNING * INTO v_file;

    RETURN jsonb_build_object(

        'file_id', v_file.file_id,

        'registration_id', v_file.registration_id,

        'run_id', p_run_id,

        'action', v_action,

        'processing_status', v_file.processing_status,

        'archive_status', v_file.archive_status,

        'attempt_count', v_file.attempt_count,

        'receipt_id', v_file.receipt_id

    );

END

$function$;

-- ==================================================
-- 5. Record controlled failure
-- ==================================================

CREATE FUNCTION extraction_runtime.record_ingestion_failure(

    p_run_id uuid,

    p_file_id uuid,

    p_error_code text

)

RETURNS void

LANGUAGE plpgsql

SECURITY DEFINER

SET search_path = pg_catalog

AS $function$

DECLARE

    v_run public.ingestion_runs%ROWTYPE;

BEGIN

    v_run := extraction_runtime.require_active_run(

        p_run_id,

        false

    );

    IF p_error_code IS NULL

       OR p_error_code !~ '^[A-Z][A-Z0-9_]{0,99}$'

    THEN

        RAISE EXCEPTION 'Invalid error code';

    END IF;

    UPDATE public.ingestion_files

    SET

        processing_status = 'failed',

        error_code = p_error_code

    WHERE file_id = p_file_id

      AND registration_id =
          v_run.registration_id

      AND last_run_id = p_run_id

      AND processing_status IN (

          'discovered',

          'processing',

          'failed'

      );

    IF NOT FOUND THEN

        RAISE EXCEPTION
            'File not owned by active run or already committed';

    END IF;

END

$function$;

-- ==================================================
-- 6. Record archive result
--
-- Loaded state will only be established by the
-- future authoritative receipt reconciliation API.
-- ==================================================

CREATE FUNCTION extraction_runtime.record_ingestion_archive(

    p_run_id uuid,

    p_file_id uuid,

    p_success boolean,

    p_error_code text DEFAULT NULL

)

RETURNS void

LANGUAGE plpgsql

SECURITY DEFINER

SET search_path = pg_catalog

AS $function$

DECLARE

    v_run public.ingestion_runs%ROWTYPE;

BEGIN

    v_run := extraction_runtime.require_active_run(

        p_run_id,

        false

    );

    IF p_success IS NULL THEN

        RAISE EXCEPTION
            'Archive result must be supplied';

    END IF;

    IF NOT p_success AND (

        p_error_code IS NULL

        OR p_error_code !~ '^[A-Z][A-Z0-9_]{0,99}$'

    ) THEN

        RAISE EXCEPTION 'Invalid archive error code';

    END IF;

    UPDATE public.ingestion_files

    SET

        archive_status = CASE

            WHEN p_success THEN 'archived'

            ELSE 'failed'

        END,

        archived_at = CASE

            WHEN p_success THEN clock_timestamp()

            ELSE NULL

        END,

        error_code = CASE

            WHEN p_success THEN NULL

            ELSE p_error_code

        END

    WHERE file_id = p_file_id

      AND registration_id =
          v_run.registration_id

      AND last_run_id = p_run_id

      AND processing_status = 'loaded'

      AND archive_status IN (

          'pending',

          'failed'

      );

    IF NOT FOUND THEN

        RAISE EXCEPTION
            'File not owned by active run or not eligible for archive';

    END IF;

END

$function$;

-- ==================================================
-- 7. Complete execution
-- ==================================================

CREATE FUNCTION extraction_runtime.complete_ingestion_run(

    p_run_id uuid,

    p_error_code text DEFAULT NULL

)

RETURNS jsonb

LANGUAGE plpgsql

SECURITY DEFINER

SET search_path = pg_catalog

AS $function$

DECLARE

    v_run public.ingestion_runs%ROWTYPE;

    v_discovered bigint;

    v_loaded bigint;

    v_failed bigint;

    v_rows bigint;

    v_pending_archive bigint;

    v_status text;

BEGIN

    v_run := extraction_runtime.require_active_run(

        p_run_id,

        false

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

        COALESCE(

            sum(rows_loaded) FILTER (

                WHERE processing_status = 'loaded'

            ),

            0

        ),

        count(*) FILTER (

            WHERE processing_status = 'loaded'

              AND archive_status <> 'archived'

        )

    INTO

        v_discovered,

        v_loaded,

        v_failed,

        v_rows,

        v_pending_archive

    FROM public.ingestion_files

    WHERE registration_id = v_run.registration_id

      AND last_run_id = p_run_id;

    IF v_failed = 0

       AND v_pending_archive = 0

       AND p_error_code IS NULL

    THEN

        v_status := 'success';

    ELSIF v_loaded > 0 THEN

        v_status := 'partial_success';

    ELSE

        v_status := 'failed';

    END IF;

    UPDATE public.ingestion_runs

    SET

        status = v_status,

        completed_at = clock_timestamp(),

        files_discovered = v_discovered,

        files_loaded = v_loaded,

        files_failed = v_failed,

        rows_loaded = v_rows,

        error_code = p_error_code

    WHERE run_id = p_run_id;

    RETURN jsonb_build_object(

        'run_id', p_run_id,

        'status', v_status,

        'files_discovered', v_discovered,

        'files_loaded', v_loaded,

        'files_failed', v_failed,

        'rows_loaded', v_rows,

        'archive_pending', v_pending_archive

    );

END

$function$;

-- ==================================================
-- 8. Cross-database authority projection
--
-- Exposes only the approved source and active run
-- identity required by the controlled loader.
-- ==================================================

CREATE VIEW extraction_runtime.authorised_file_loads AS

SELECT

    e.registration_id,

    e.workspace_id,

    e.dataset_id,

    e.analytics_database,

    e.bronze_schema,

    e.bronze_table_name,

    e.verified_credential_revision,

    e.file_format,

    e.file_pattern,

    e.sharepoint_folder_id,

    e.sharepoint_drive_id,

    r.run_id,

    r.heartbeat_at,

    f.file_id,

    f.drive_id,

    f.item_id,

    f.version_id,

    f.source_file_name

FROM public.eligible_flat_file_extraction_config e

JOIN public.ingestion_runs r

    ON r.registration_id =
        e.registration_id

JOIN public.ingestion_files f

    ON f.registration_id =
        e.registration_id

   AND f.last_run_id =
        r.run_id

WHERE r.status = 'running'

  AND r.heartbeat_at >=
      clock_timestamp() - interval '30 minutes'

  AND f.processing_status = 'processing'

  AND f.drive_id =
      e.sharepoint_drive_id;

REVOKE ALL ON
    extraction_runtime.authorised_file_loads
FROM PUBLIC;

-- ==================================================
-- 9. Remove default function grants
-- ==================================================

DO $$
DECLARE

    v_acl record;

BEGIN

    FOR v_acl IN

        SELECT DISTINCT

            p.oid::regprocedure::text
                AS signature,

            r.rolname

        FROM pg_proc p

        JOIN pg_namespace n

            ON n.oid = p.pronamespace

        CROSS JOIN LATERAL aclexplode(

            COALESCE(

                p.proacl,

                acldefault('f', p.proowner)

            )

        ) AS a

        JOIN pg_roles r

            ON r.oid = a.grantee

        WHERE n.nspname = 'extraction_runtime'

          AND a.grantee <> p.proowner

    LOOP

        EXECUTE format(

            'REVOKE ALL ON FUNCTION %s FROM %I',

            v_acl.signature,

            v_acl.rolname

        );

    END LOOP;

END
$$;

REVOKE ALL ON ALL FUNCTIONS

IN SCHEMA extraction_runtime

FROM PUBLIC;

-- Only public runtime entry points are granted.

GRANT EXECUTE ON FUNCTION

    extraction_runtime.start_ingestion_run(
        uuid, uuid, text
    ),

    extraction_runtime.heartbeat_ingestion_run(
        uuid
    ),

    extraction_runtime.register_ingestion_file(
        uuid, text, text, text, text, bigint
    ),

    extraction_runtime.record_ingestion_failure(
        uuid, uuid, text
    ),

    extraction_runtime.record_ingestion_archive(
        uuid, uuid, boolean, text
    ),

    extraction_runtime.complete_ingestion_run(
        uuid, text
    )

TO datagene_extraction_control_prod;

-- No grant to the internal require_active_run helper.
-- No authority view grant until FDW integration.
-- No direct control table write permissions.
-- No caller-supplied receipt confirmation function.
