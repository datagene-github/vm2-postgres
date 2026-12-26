-- Isolated candidate based on SHA256 504d11bd4f3846a5a72e685d1e3a674ae96b3dd0b22c4fcedd78bce7f62d3102
SET LOCAL lock_timeout = '5s';

SET LOCAL statement_timeout = '60s';

DO $$
BEGIN

    IF current_database() <> 'datagene_platform_prod'
       OR current_user <> 'postgres'
    THEN

        RAISE EXCEPTION 'Incorrect Platform target';

    END IF;

    PERFORM pg_advisory_xact_lock(61409, 5301);

END
$$;

CREATE ROLE datagene_extraction_control_prod

    NOLOGIN
    NOINHERIT
    NOSUPERUSER
    NOCREATEDB
    NOCREATEROLE
    NOREPLICATION
    NOBYPASSRLS;

CREATE ROLE datagene_extraction_load_prod

    NOLOGIN
    NOINHERIT
    NOSUPERUSER
    NOCREATEDB
    NOCREATEROLE
    NOREPLICATION
    NOBYPASSRLS;

CREATE VIEW public.eligible_flat_file_extraction_config AS


SELECT

    e.registration_id,
    e.workspace_id,
    t.name AS workspace_name,
    'flat_file'::text AS source_type,
    e.source_key,

    d.dataset_id,
    d.dataset_name,
    d.dataset_key,
    d.dataset_qualifier,

    e.approved_by_user_id,
    e.approved_at,
    r.dataset_locked_at,

    e.graph_connection_id,

    e.sharepoint_tenant_id,
    e.sharepoint_site_id,
    e.sharepoint_drive_id,
    e.sharepoint_folder_id,
    e.sharepoint_site_url,
    e.document_library,
    e.source_folder_path,

    regexp_replace(
        e.source_folder_path,
        '/Current/?$',
        '/Archive',
        'i'
    ) AS archive_folder_path,

    regexp_replace(
        e.source_folder_path,
        '/Current/?$',
        '/Rejected',
        'i'
    ) AS rejected_folder_path,

    e.file_pattern,
    e.file_format,
    e.extraction_frequency,

    e.verified_credential_revision,
    e.folder_verification_checked_at,
    e.credential_expires_at,
    e.environment,

    b.analytics_database,
    b.bronze_schema,
    d.bronze_table_name,
    b.provisioning_status

FROM public.eligible_flat_file_sources e

JOIN public.data_source_registrations r
    ON r.id = e.registration_id
   AND r.tenant_id = e.workspace_id
   AND r.source_key = e.source_key

JOIN public.tenants t
    ON t.id = e.workspace_id

JOIN public.source_dataset_catalogue d
    ON d.dataset_id = r.dataset_id
   AND d.source_key = r.source_key

JOIN public.workspace_bronze_schema_registry b
    ON b.workspace_id = e.workspace_id

WHERE

    r.status = 'active'

    AND r.dataset_id IS NOT NULL

    AND r.dataset_locked_at IS NOT NULL

    AND d.enabled = true

    AND b.provisioning_status = 'ready'

    AND b.analytics_database = 'datagene_prod'

    AND b.bronze_schema <>
        'zy_bishopsstortford_bronze'

    AND e.environment = 'prod'

    AND e.file_format IN ('csv', 'xlsx')

    AND e.file_pattern IS NOT NULL

    AND btrim(e.file_pattern) <> ''

    AND e.source_folder_path ~* '/Current/?$'

    AND EXISTS (

        SELECT 1
        FROM public.source_registry_catalogue a
        WHERE a.source_type = 'flat_file'
          AND a.enabled = true
          AND a.registry_schema_name = 'public'
          AND a.registry_view_name =
              'eligible_flat_file_sources'

    )


;

COMMENT ON VIEW
    public.eligible_flat_file_extraction_config
IS
    'G3C-03D: Authoritative Production flat file extraction contract';

CREATE TABLE public.ingestion_runs (

    run_id uuid PRIMARY KEY
        DEFAULT gen_random_uuid(),

    registration_id uuid NOT NULL
        REFERENCES public.data_source_registrations(id)
        ON DELETE RESTRICT,

    orchestration_id uuid NOT NULL,

    trigger_type text NOT NULL
        CHECK (

            trigger_type IN (

                'manual',
                'scheduled',
                'retry'

            )

        ),

    status text NOT NULL DEFAULT 'running'
        CHECK (

            status IN (

                'running',
                'success',
                'partial_success',
                'failed',
                'cancelled'

            )

        ),

    started_at timestamptz NOT NULL DEFAULT now(),

    completed_at timestamptz,

    heartbeat_at timestamptz NOT NULL DEFAULT now(),

    files_discovered bigint NOT NULL DEFAULT 0
        CHECK (files_discovered >= 0),

    files_loaded bigint NOT NULL DEFAULT 0
        CHECK (files_loaded >= 0),

    files_failed bigint NOT NULL DEFAULT 0
        CHECK (files_failed >= 0),

    rows_loaded bigint NOT NULL DEFAULT 0
        CHECK (rows_loaded >= 0),

    error_code text
        CHECK (

            error_code IS NULL

            OR char_length(error_code) <= 100

        ),

    UNIQUE (registration_id, run_id),

    CHECK (

        completed_at IS NULL

        OR completed_at >= started_at

    ),

    CHECK (

        (status = 'running' AND completed_at IS NULL)

        OR

        (status <> 'running' AND completed_at IS NOT NULL)

    ),

    CHECK (

        files_loaded + files_failed <= files_discovered

    )

);

CREATE UNIQUE INDEX uq_ingestion_active_registration

ON public.ingestion_runs(registration_id)

WHERE status = 'running';

CREATE INDEX ix_ingestion_runs_orchestration

ON public.ingestion_runs(orchestration_id);

CREATE INDEX ix_ingestion_runs_registration_started

ON public.ingestion_runs(
    registration_id,
    started_at DESC
);

CREATE TABLE public.ingestion_files (

    file_id uuid PRIMARY KEY
        DEFAULT gen_random_uuid(),

    registration_id uuid NOT NULL
        REFERENCES public.data_source_registrations(id)
        ON DELETE RESTRICT,

    first_run_id uuid NOT NULL,

    last_run_id uuid NOT NULL,

    drive_id text NOT NULL
        CHECK (btrim(drive_id) <> ''),

    item_id text NOT NULL
        CHECK (btrim(item_id) <> ''),

    version_id text NOT NULL
        CHECK (btrim(version_id) <> ''),

    source_file_name text NOT NULL
        CHECK (btrim(source_file_name) <> ''),

    source_size_bytes bigint
        CHECK (source_size_bytes >= 0),

    content_sha256 text
        CHECK (

            content_sha256 IS NULL

            OR content_sha256 ~ '^[a-f0-9]{64}$'

        ),

    processing_status text NOT NULL
        DEFAULT 'discovered'

        CHECK (

            processing_status IN (

                'discovered',
                'processing',
                'loaded',
                'failed',
                'rejected'

            )

        ),

    archive_status text NOT NULL
        DEFAULT 'not_required'

        CHECK (

            archive_status IN (

                'not_required',
                'pending',
                'archived',
                'failed'

            )

        ),

    attempt_count integer NOT NULL DEFAULT 0
        CHECK (attempt_count >= 0),

    rows_loaded bigint
        CHECK (rows_loaded >= 0),

    receipt_id uuid UNIQUE,

    first_discovered_at timestamptz NOT NULL
        DEFAULT now(),

    last_attempt_at timestamptz,

    loaded_at timestamptz,

    archived_at timestamptz,

    error_code text
        CHECK (

            error_code IS NULL

            OR char_length(error_code) <= 100

        ),

    updated_at timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT fk_ingestion_first_run

        FOREIGN KEY (registration_id, first_run_id)

        REFERENCES public.ingestion_runs(
            registration_id,
            run_id
        )

        ON DELETE RESTRICT,

    CONSTRAINT fk_ingestion_last_run

        FOREIGN KEY (registration_id, last_run_id)

        REFERENCES public.ingestion_runs(
            registration_id,
            run_id
        )

        ON DELETE RESTRICT,

    CONSTRAINT uq_ingestion_file_version

        UNIQUE (

            registration_id,

            drive_id,

            item_id,

            version_id

        ),

    CHECK (

        (

            processing_status = 'loaded'

            AND receipt_id IS NOT NULL

            AND content_sha256 IS NOT NULL

            AND rows_loaded IS NOT NULL

            AND loaded_at IS NOT NULL

        )

        OR

        (

            processing_status <> 'loaded'

            AND receipt_id IS NULL

            AND rows_loaded IS NULL

            AND loaded_at IS NULL

        )

    ),

    CHECK (

        (

            processing_status = 'loaded'

            AND archive_status IN (

                'pending',
                'archived',
                'failed'

            )

        )

        OR

        (

            processing_status <> 'loaded'

            AND archive_status = 'not_required'

        )

    ),

    CHECK (

        (

            archive_status = 'archived'

            AND archived_at IS NOT NULL

        )

        OR

        (

            archive_status <> 'archived'

            AND archived_at IS NULL

        )

    )

);

CREATE INDEX ix_ingestion_files_processing

ON public.ingestion_files(
    registration_id,
    processing_status,
    archive_status
);

CREATE INDEX ix_ingestion_files_last_run

ON public.ingestion_files(last_run_id);

CREATE FUNCTION public.guard_ingestion_file_identity()

RETURNS trigger

LANGUAGE plpgsql

SET search_path = pg_catalog

AS $function$
BEGIN

    IF NEW.file_id IS DISTINCT FROM OLD.file_id

       OR NEW.registration_id
          IS DISTINCT FROM OLD.registration_id

       OR NEW.drive_id
          IS DISTINCT FROM OLD.drive_id

       OR NEW.item_id
          IS DISTINCT FROM OLD.item_id

       OR NEW.version_id
          IS DISTINCT FROM OLD.version_id

       OR NEW.first_run_id
          IS DISTINCT FROM OLD.first_run_id

       OR NEW.first_discovered_at
          IS DISTINCT FROM OLD.first_discovered_at

    THEN

        RAISE EXCEPTION
            'Ingestion file identity is immutable';

    END IF;

    IF NEW.attempt_count < OLD.attempt_count THEN

        RAISE EXCEPTION
            'Attempt count cannot decrease';

    END IF;

    IF OLD.processing_status = 'loaded' THEN

        IF NEW.processing_status <> 'loaded'

           OR NEW.receipt_id
              IS DISTINCT FROM OLD.receipt_id

           OR NEW.rows_loaded
              IS DISTINCT FROM OLD.rows_loaded

           OR NEW.loaded_at
              IS DISTINCT FROM OLD.loaded_at

           OR NEW.content_sha256
              IS DISTINCT FROM OLD.content_sha256

        THEN

            RAISE EXCEPTION
                'Committed ingestion evidence is immutable';

        END IF;

    END IF;

    IF OLD.archive_status = 'archived' THEN

        IF NEW.archive_status <> 'archived'

           OR NEW.archived_at
              IS DISTINCT FROM OLD.archived_at

        THEN

            RAISE EXCEPTION
                'Archived file evidence is immutable';

        END IF;

    END IF;

    NEW.updated_at := now();

    RETURN NEW;

END
$function$;

CREATE TRIGGER trg_ingestion_file_identity

BEFORE UPDATE ON public.ingestion_files

FOR EACH ROW

EXECUTE FUNCTION public.guard_ingestion_file_identity();

REVOKE ALL ON FUNCTION
    public.guard_ingestion_file_identity()
FROM PUBLIC;

REVOKE ALL ON
    public.eligible_flat_file_extraction_config,
    public.ingestion_runs,
    public.ingestion_files
FROM PUBLIC;

-- Explicitly remove any automatically inherited grants
-- from default privileges on the newly created objects.

DO $$
DECLARE

    grant_record record;

BEGIN

    FOR grant_record IN

        SELECT DISTINCT

            c.relname,

            r.rolname

        FROM pg_class c

        JOIN pg_namespace n

            ON n.oid = c.relnamespace

        CROSS JOIN LATERAL

            aclexplode(

                COALESCE(

                    c.relacl,

                    acldefault('r', c.relowner)

                )

            ) AS acl

        JOIN pg_roles r

            ON r.oid = acl.grantee

        WHERE n.nspname = 'public'

          AND c.relname IN (

              'eligible_flat_file_extraction_config',

              'ingestion_runs',

              'ingestion_files'

          )

          AND acl.grantee <> c.relowner

    LOOP

        EXECUTE format(

            'REVOKE ALL ON TABLE public.%I FROM %I',

            grant_record.relname,

            grant_record.rolname

        );

    END LOOP;

END
$$;

GRANT USAGE ON SCHEMA public

TO datagene_extraction_control_prod;

GRANT SELECT ON
    public.eligible_flat_file_extraction_config,
    public.ingestion_runs,
    public.ingestion_files

TO datagene_extraction_control_prod;

-- Write grants deliberately withheld until the
-- controlled state-transition functions are implemented.

COMMENT ON TABLE public.ingestion_runs

IS 'Table F: Source-level extraction execution attempts';

COMMENT ON TABLE public.ingestion_files

IS 'Table G: Persistent source-file version and processing state';
