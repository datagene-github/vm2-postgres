-- Isolated candidate based on SHA256 ac9ae783af1a9fd13493cad4b98f1a8acb401117a60546bd8a187b25451c0ad1
-- 062_receipt_gated_archive_authority.sql
-- Production platform database only.
-- Transaction managed by deployment wrapper.

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

DO $environment$
BEGIN

    IF current_database() <> 'datagene_platform_prod' THEN
        RAISE EXCEPTION 'Production database required';
    END IF;

    IF EXISTS (
        SELECT 1 FROM public.ingestion_files
    ) THEN
        RAISE EXCEPTION 'Unexpected existing file records';
    END IF;

END
$environment$;

ALTER TABLE public.ingestion_files

    ADD COLUMN archive_verified_parent_id text,

    ADD COLUMN archive_observed_version_id text,

    ADD COLUMN archive_verified_content_sha256 text,

    ADD COLUMN archive_verified_at timestamptz,

    ADD COLUMN archive_confirmation_run_id uuid;

ALTER TABLE public.ingestion_files

    ADD CONSTRAINT fk_ingestion_archive_confirmation_run

    FOREIGN KEY (
        registration_id,
        archive_confirmation_run_id
    )

    REFERENCES public.ingestion_runs (
        registration_id,
        run_id
    )

    ON DELETE RESTRICT;

ALTER TABLE public.ingestion_files

    ADD CONSTRAINT chk_archive_verified_evidence

    CHECK (

        (
            archive_status = 'archived'

            AND archive_verified_parent_id IS NOT NULL

            AND btrim(
                archive_verified_parent_id
            ) <> ''

            AND archive_observed_version_id IS NOT NULL

            AND btrim(
                archive_observed_version_id
            ) <> ''

            AND archive_verified_content_sha256 IS NOT NULL

            AND archive_verified_content_sha256
                ~ '^[a-f0-9]{64}$'

            AND archive_verified_content_sha256
                = content_sha256

            AND archive_verified_at IS NOT NULL

            AND archive_verified_at >= loaded_at

            AND archive_confirmation_run_id IS NOT NULL

        )

        OR

        (
            archive_status <> 'archived'

            AND archive_verified_parent_id IS NULL

            AND archive_observed_version_id IS NULL

            AND archive_verified_content_sha256 IS NULL

            AND archive_verified_at IS NULL

            AND archive_confirmation_run_id IS NULL
        )

    );

-- Preserve authoritative archive evidence after completion.

CREATE FUNCTION extraction_runtime.guard_archive_evidence()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO pg_catalog
AS $function$
BEGIN

    IF OLD.archive_status = 'archived'

       AND ROW(
           NEW.archive_verified_parent_id,
           NEW.archive_observed_version_id,
           NEW.archive_verified_content_sha256,
           NEW.archive_verified_at,
           NEW.archive_confirmation_run_id
       )

       IS DISTINCT FROM ROW(
           OLD.archive_verified_parent_id,
           OLD.archive_observed_version_id,
           OLD.archive_verified_content_sha256,
           OLD.archive_verified_at,
           OLD.archive_confirmation_run_id
       )

    THEN

        RAISE EXCEPTION
            'Verified archive evidence is immutable';

    END IF;

    RETURN NEW;

END
$function$;

REVOKE ALL
ON FUNCTION extraction_runtime.guard_archive_evidence()
FROM PUBLIC;

CREATE TRIGGER trg_ingestion_archive_evidence

BEFORE UPDATE
ON public.ingestion_files

FOR EACH ROW

EXECUTE FUNCTION
    extraction_runtime.guard_archive_evidence();

-- Independently validate committed receipt authority.
-- Caller cannot select a Graph drive or destination.

CREATE FUNCTION extraction_runtime.resolve_archive_authority(

    p_run_id uuid,
    p_file_id uuid,
    p_receipt_id uuid,
    p_registration_id uuid,
    p_workspace_id uuid,
    p_dataset_id uuid,
    p_graph_connection_id uuid,
    p_credential_revision bigint

)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO pg_catalog
AS $function$

DECLARE

    v_run public.ingestion_runs%ROWTYPE;

    v_file public.ingestion_files%ROWTYPE;

    v_config record;

    v_receipt record;

BEGIN

    IF current_database() <> 'datagene_platform_prod' THEN

        RAISE EXCEPTION
            'Invalid archive environment';

    END IF;

    IF p_run_id IS NULL

       OR p_file_id IS NULL

       OR p_receipt_id IS NULL

       OR p_registration_id IS NULL

       OR p_workspace_id IS NULL

       OR p_dataset_id IS NULL

       OR p_graph_connection_id IS NULL

       OR p_credential_revision IS NULL

       OR p_credential_revision < 1

    THEN

        RAISE EXCEPTION
            'Incomplete archive authority';

    END IF;

    v_run :=
        extraction_runtime.require_active_run(
            p_run_id,
            true
        );

    IF v_run.registration_id
        IS DISTINCT FROM p_registration_id

    THEN

        RAISE EXCEPTION
            'Archive registration mismatch';

    END IF;

    SELECT *
    INTO STRICT v_file

    FROM public.ingestion_files

    WHERE file_id = p_file_id

      AND registration_id = p_registration_id

      AND last_run_id = p_run_id

    FOR UPDATE;

    IF v_file.processing_status <> 'loaded'

       OR v_file.archive_status NOT IN (
           'pending',
           'failed',
           'archived'
       )

       OR v_file.receipt_id
          IS DISTINCT FROM p_receipt_id

    THEN

        RAISE EXCEPTION
            'File has no eligible committed archive authority';

    END IF;

    SELECT *
    INTO STRICT v_config

    FROM public.eligible_flat_file_extraction_config

    WHERE registration_id = p_registration_id;

    IF v_config.workspace_id
          IS DISTINCT FROM p_workspace_id

       OR v_config.dataset_id
          IS DISTINCT FROM p_dataset_id

       OR v_config.graph_connection_id
          IS DISTINCT FROM p_graph_connection_id

       OR v_config.verified_credential_revision
          IS DISTINCT FROM p_credential_revision

       OR v_config.sharepoint_drive_id
          IS DISTINCT FROM v_file.drive_id

       OR v_config.environment
          IS DISTINCT FROM 'prod'

       OR v_config.analytics_database
          IS DISTINCT FROM 'datagene_prod'

       OR v_config.credential_expires_at
          IS NULL

       OR v_config.credential_expires_at
          <= clock_timestamp()

    THEN

        RAISE EXCEPTION
            'Archive source authority mismatch';

    END IF;

    IF v_file.source_authority_snapshot
        IS DISTINCT FROM
            extraction_runtime.capture_source_authority(
                p_registration_id
            )
    THEN
        RAISE EXCEPTION
            'Historical archive source authority changed';
    END IF;

    SELECT *
    INTO STRICT v_receipt

    FROM extraction_runtime.analytics_receipts

    WHERE receipt_id = p_receipt_id

      AND registration_id = p_registration_id

      AND drive_id = v_file.drive_id

      AND item_id = v_file.item_id

      AND version_id = v_file.version_id;

    IF v_receipt.workspace_id
          IS DISTINCT FROM p_workspace_id

       OR v_receipt.dataset_id
          IS DISTINCT FROM p_dataset_id

       OR v_receipt.run_id
          IS DISTINCT FROM v_file.loaded_run_id

       OR v_receipt.bronze_schema
          IS DISTINCT FROM v_config.bronze_schema

       OR v_receipt.bronze_table_name
          IS DISTINCT FROM v_config.bronze_table_name

       OR v_receipt.content_sha256
          IS DISTINCT FROM v_file.content_sha256

       OR v_receipt.rows_loaded
          IS DISTINCT FROM v_file.rows_loaded

       OR v_receipt.committed_at
          IS DISTINCT FROM v_file.loaded_at

       OR v_receipt.content_sha256 IS NULL

       OR v_receipt.rows_loaded IS NULL

       OR v_receipt.committed_at IS NULL

    THEN

        RAISE EXCEPTION
            'Committed archive receipt mismatch';

    END IF;

    RETURN jsonb_build_object(

        'run_id',
        p_run_id,

        'file_id',
        p_file_id,

        'receipt_id',
        p_receipt_id,

        'registration_id',
        p_registration_id,

        'workspace_id',
        p_workspace_id,

        'dataset_id',
        p_dataset_id,

        'graph_connection_id',
        p_graph_connection_id,

        'credential_revision',
        p_credential_revision::text,

        'loaded_run_id',
        v_file.loaded_run_id,

        'rows_loaded',
        v_file.rows_loaded,

        'drive_id',
        v_file.drive_id,

        'item_id',
        v_file.item_id,

        'version_id',
        v_file.version_id,

        'source_file_name',
        v_file.source_file_name,

        'source_size_bytes',
        v_file.source_size_bytes,

        'content_sha256',
        v_receipt.content_sha256,

        'archive_status',
        v_file.archive_status,

        'current_folder_id',
        v_config.sharepoint_folder_id,

        'current_folder_path',
        v_config.source_folder_path,

        'archive_folder_path',
        v_config.archive_folder_path,

        'bronze_schema',
        v_config.bronze_schema,

        'bronze_table_name',
        v_config.bronze_table_name,

        'archive_verified_parent_id',
        v_file.archive_verified_parent_id,

        'archive_observed_version_id',
        v_file.archive_observed_version_id,

        'archive_verified_content_sha256',
        v_file.archive_verified_content_sha256,

        'environment',
        'prod'

    );

END
$function$;

-- Trusted Portal completion.
-- Graph verification is performed by the API, not PostgreSQL.
-- Revalidate all receipt authority before updating state.

CREATE FUNCTION extraction_runtime.confirm_ingestion_archive(

    p_run_id uuid,
    p_file_id uuid,
    p_receipt_id uuid,
    p_registration_id uuid,
    p_workspace_id uuid,
    p_dataset_id uuid,
    p_graph_connection_id uuid,
    p_credential_revision bigint,
    p_verified_parent_id text,
    p_observed_version_id text,
    p_verified_content_sha256 text

)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO pg_catalog
AS $function$

DECLARE

    v_authority jsonb;

    v_verified_at timestamptz;

BEGIN

    v_authority :=
        extraction_runtime.resolve_archive_authority(

            p_run_id,
            p_file_id,
            p_receipt_id,
            p_registration_id,
            p_workspace_id,
            p_dataset_id,
            p_graph_connection_id,
            p_credential_revision

        );

    IF p_verified_parent_id IS NULL

       OR btrim(p_verified_parent_id) = ''

       OR length(p_verified_parent_id) > 2048

       OR p_verified_parent_id
           = v_authority->>'current_folder_id'

       OR p_observed_version_id IS NULL

       OR btrim(p_observed_version_id) = ''

       OR length(p_observed_version_id) > 2048

       OR p_verified_content_sha256 IS NULL

       OR p_verified_content_sha256
           !~ '^[a-f0-9]{64}$'

       OR p_verified_content_sha256
           IS DISTINCT FROM
               v_authority->>'content_sha256'

    THEN

        RAISE EXCEPTION
            'Invalid verified archive evidence';

    END IF;

    IF v_authority->>'archive_status' = 'archived' THEN

        IF p_verified_parent_id
              IS DISTINCT FROM
                  v_authority->>'archive_verified_parent_id'

           OR p_verified_content_sha256
              IS DISTINCT FROM
                  v_authority->>'archive_verified_content_sha256'

        THEN

            RAISE EXCEPTION
                'Existing archive evidence mismatch';

        END IF;

        RETURN jsonb_build_object(

            'outcome',
            'ALREADY_ARCHIVED',

            'file_id',
            p_file_id,

            'receipt_id',
            p_receipt_id

        );

    END IF;

    v_verified_at := clock_timestamp();

    UPDATE public.ingestion_files

    SET archive_status = 'archived',

        archived_at = v_verified_at,

        archive_verified_parent_id =
            p_verified_parent_id,

        archive_observed_version_id =
            p_observed_version_id,

        archive_verified_content_sha256 =
            p_verified_content_sha256,

        archive_verified_at =
            v_verified_at,

        archive_confirmation_run_id =
            p_run_id,

        error_code = NULL

    WHERE file_id = p_file_id

      AND registration_id = p_registration_id

      AND last_run_id = p_run_id

      AND receipt_id = p_receipt_id

      AND processing_status = 'loaded'

      AND archive_status IN ('pending', 'failed');

    IF NOT FOUND THEN

        RAISE EXCEPTION
            'Archive confirmation state changed';

    END IF;

    RETURN jsonb_build_object(

        'outcome',
        'ARCHIVED',

        'file_id',
        p_file_id,

        'receipt_id',
        p_receipt_id,

        'verified_at',
        v_verified_at

    );

END
$function$;

-- Existing extraction control can report failure.
-- Success must be confirmed through the trusted Portal.

CREATE OR REPLACE FUNCTION
extraction_runtime.record_ingestion_archive(

    p_run_id uuid,
    p_file_id uuid,
    p_success boolean,
    p_error_code text DEFAULT NULL

)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO pg_catalog
AS $function$

DECLARE

    v_run public.ingestion_runs%ROWTYPE;

BEGIN

    IF p_success IS DISTINCT FROM false THEN

        RAISE EXCEPTION
            'Verified Portal archive confirmation required';

    END IF;

    IF p_error_code IS NULL

       OR p_error_code !~ '^[A-Z][A-Z0-9_]{0,99}$'

    THEN

        RAISE EXCEPTION
            'Invalid archive error code';

    END IF;

    v_run :=
        extraction_runtime.require_active_run(
            p_run_id,
            false
        );

    UPDATE public.ingestion_files

    SET archive_status = 'failed',

        error_code = p_error_code

    WHERE file_id = p_file_id

      AND registration_id = v_run.registration_id

      AND last_run_id = p_run_id

      AND processing_status = 'loaded'

      AND archive_status IN ('pending', 'failed');

    IF NOT FOUND THEN

        RAISE EXCEPTION
            'File not eligible for archive failure recording';

    END IF;

END
$function$;

-- Least-privilege execution boundaries.

REVOKE ALL ON FUNCTION
extraction_runtime.resolve_archive_authority(
    uuid,uuid,uuid,uuid,uuid,uuid,uuid,bigint
)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
extraction_runtime.confirm_ingestion_archive(
    uuid,uuid,uuid,uuid,uuid,uuid,uuid,bigint,
    text,text,text
)
FROM PUBLIC;

REVOKE ALL ON FUNCTION
extraction_runtime.record_ingestion_archive(
    uuid,uuid,boolean,text
)
FROM PUBLIC;

GRANT USAGE
ON SCHEMA extraction_runtime
TO datagene_platform_prod_user;

GRANT EXECUTE ON FUNCTION
extraction_runtime.resolve_archive_authority(
    uuid,uuid,uuid,uuid,uuid,uuid,uuid,bigint
)
TO datagene_platform_prod_user;

GRANT EXECUTE ON FUNCTION
extraction_runtime.confirm_ingestion_archive(
    uuid,uuid,uuid,uuid,uuid,uuid,uuid,bigint,
    text,text,text
)
TO datagene_platform_prod_user;

GRANT EXECUTE ON FUNCTION
extraction_runtime.record_ingestion_archive(
    uuid,uuid,boolean,text
)
TO datagene_extraction_control_prod;

COMMENT ON FUNCTION
extraction_runtime.resolve_archive_authority(
    uuid,uuid,uuid,uuid,uuid,uuid,uuid,bigint
)
IS 'E2C receipt-gated archive authority; independently validates committed analytics receipt';

COMMENT ON FUNCTION
extraction_runtime.confirm_ingestion_archive(
    uuid,uuid,uuid,uuid,uuid,uuid,uuid,bigint,
    text,text,text
)
IS 'Trusted Portal confirmation after independent Graph destination and content verification';


-- Historical physical source authority.
-- Credential revisions are validated separately at operation time.

ALTER TABLE public.ingestion_files
    ADD COLUMN source_authority_snapshot jsonb NOT NULL;

CREATE FUNCTION extraction_runtime.capture_source_authority(
    p_registration_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO pg_catalog
AS $function$
DECLARE
    v_snapshot jsonb;
BEGIN

    SELECT jsonb_build_object(
        'registration_id', c.registration_id,
        'workspace_id', c.workspace_id,
        'dataset_id', c.dataset_id,
        'graph_connection_id', c.graph_connection_id,
        'sharepoint_tenant_id', c.sharepoint_tenant_id,
        'sharepoint_site_id', c.sharepoint_site_id,
        'sharepoint_drive_id', c.sharepoint_drive_id,
        'sharepoint_folder_id', c.sharepoint_folder_id,
        'sharepoint_site_url', c.sharepoint_site_url,
        'document_library', c.document_library,
        'source_folder_path', c.source_folder_path,
        'archive_folder_path', c.archive_folder_path,
        'file_format', c.file_format,
        'file_pattern', c.file_pattern,
        'analytics_database', c.analytics_database,
        'bronze_schema', c.bronze_schema,
        'bronze_table_name', c.bronze_table_name,
        'environment', c.environment
    )
    INTO STRICT v_snapshot
    FROM public.eligible_flat_file_extraction_config c
    WHERE c.registration_id = p_registration_id
      AND c.environment = 'prod'
      AND c.analytics_database = 'datagene_prod';

    RETURN v_snapshot;

END
$function$;

REVOKE ALL ON FUNCTION
    extraction_runtime.capture_source_authority(uuid)
FROM PUBLIC;

CREATE FUNCTION extraction_runtime.guard_file_source_authority()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO pg_catalog
AS $function$
DECLARE
    v_current jsonb;
BEGIN

    IF TG_OP = 'INSERT' THEN

        v_current :=
            extraction_runtime.capture_source_authority(
                NEW.registration_id
            );

        IF NEW.drive_id IS DISTINCT FROM
            v_current->>'sharepoint_drive_id'
        THEN
            RAISE EXCEPTION
                'File drive outside historical source authority';
        END IF;

        NEW.source_authority_snapshot := v_current;

        RETURN NEW;

    END IF;

    IF NEW.source_authority_snapshot
        IS DISTINCT FROM OLD.source_authority_snapshot
    THEN
        RAISE EXCEPTION
            'Historical source authority is immutable';
    END IF;

    IF NEW.processing_status = 'loaded'
       AND OLD.processing_status <> 'loaded'
    THEN

        v_current :=
            extraction_runtime.capture_source_authority(
                NEW.registration_id
            );

        IF v_current IS DISTINCT FROM
            OLD.source_authority_snapshot
        THEN
            RAISE EXCEPTION
                'Source authority changed before reconciliation';
        END IF;

    END IF;

    RETURN NEW;

END
$function$;

REVOKE ALL ON FUNCTION
    extraction_runtime.guard_file_source_authority()
FROM PUBLIC;

CREATE TRIGGER trg_ingestion_file_source_authority
BEFORE INSERT OR UPDATE
ON public.ingestion_files
FOR EACH ROW
EXECUTE FUNCTION
    extraction_runtime.guard_file_source_authority();

ALTER TABLE public.ingestion_files
    ADD CONSTRAINT chk_ingestion_source_authority
    CHECK (
        jsonb_typeof(source_authority_snapshot) = 'object'
        AND source_authority_snapshot->>'registration_id'
            = registration_id::text
        AND source_authority_snapshot->>'sharepoint_drive_id'
            = drive_id
        AND source_authority_snapshot->>'environment'
            = 'prod'
    );



-- E2C-A historical loading-authority gate.
SET LOCAL search_path=pg_catalog;
SET LOCAL standard_conforming_strings=on;
DO $e2ca_guard$
DECLARE actual jsonb; expected jsonb := '{"acl": "{postgres=arwdDxt/postgres,datagene_extraction_authority_prod=r/postgres}", "kind": "v", "owner": "postgres", "columns": [{"name": "registration_id", "type": "2950", "typmod": -1, "collation": "0"}, {"name": "workspace_id", "type": "2950", "typmod": -1, "collation": "0"}, {"name": "dataset_id", "type": "2950", "typmod": -1, "collation": "0"}, {"name": "analytics_database", "type": "25", "typmod": -1, "collation": "100"}, {"name": "bronze_schema", "type": "25", "typmod": -1, "collation": "100"}, {"name": "bronze_table_name", "type": "25", "typmod": -1, "collation": "100"}, {"name": "run_id", "type": "2950", "typmod": -1, "collation": "0"}, {"name": "file_id", "type": "2950", "typmod": -1, "collation": "0"}, {"name": "drive_id", "type": "25", "typmod": -1, "collation": "100"}, {"name": "item_id", "type": "25", "typmod": -1, "collation": "100"}, {"name": "version_id", "type": "25", "typmod": -1, "collation": "100"}, {"name": "source_file_name", "type": "25", "typmod": -1, "collation": "100"}], "options": null, "definition": " SELECT registration_id,\n    workspace_id,\n    dataset_id,\n    analytics_database,\n    bronze_schema,\n    bronze_table_name,\n    run_id,\n    file_id,\n    drive_id,\n    item_id,\n    version_id,\n    source_file_name\n   FROM extraction_runtime.authorised_file_loads;"}'::jsonb;
BEGIN
 IF current_user <> 'postgres' THEN RAISE EXCEPTION 'Unexpected migration role'; END IF;
 SELECT q.obj INTO actual FROM (SELECT jsonb_build_object(
 'oid',c.oid,'owner',pg_get_userbyid(c.relowner),'acl',c.relacl::text,
 'options',to_jsonb(c.reloptions),'kind',c.relkind,
 'definition',pg_get_viewdef(c.oid,false),
 'columns',(SELECT jsonb_agg(jsonb_build_object('name',a.attname,'type',a.atttypid,'typmod',a.atttypmod,'collation',a.attcollation) ORDER BY a.attnum) FROM pg_attribute a WHERE a.attrelid=c.oid AND a.attnum>0 AND NOT a.attisdropped))
FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE n.nspname='extraction_runtime' AND c.relname='file_load_authority' AND c.relkind='v') AS q(obj);
 IF (actual-'oid') IS DISTINCT FROM expected THEN RAISE EXCEPTION 'Authority view metadata guard failed'; END IF;
 CREATE TEMP TABLE g3c_c1_authority_snapshot ON COMMIT DROP AS SELECT actual AS metadata;
END;
$e2ca_guard$;

CREATE OR REPLACE VIEW "extraction_runtime"."file_load_authority" AS
SELECT original_authority.*
FROM (
SELECT registration_id,
    workspace_id,
    dataset_id,
    analytics_database,
    bronze_schema,
    bronze_table_name,
    run_id,
    file_id,
    drive_id,
    item_id,
    version_id,
    source_file_name
   FROM extraction_runtime.authorised_file_loads
) AS original_authority
WHERE EXISTS (
 SELECT 1 FROM public.ingestion_files AS f
 JOIN public.eligible_flat_file_extraction_config AS cfg ON cfg.registration_id=f.registration_id
 WHERE f.file_id=original_authority.file_id
 AND f.registration_id=original_authority.registration_id
 AND f.source_authority_snapshot=jsonb_build_object(
      'registration_id', cfg."registration_id",
      'workspace_id', cfg."workspace_id",
      'dataset_id', cfg."dataset_id",
      'graph_connection_id', cfg."graph_connection_id",
      'sharepoint_tenant_id', cfg."sharepoint_tenant_id",
      'sharepoint_site_id', cfg."sharepoint_site_id",
      'sharepoint_drive_id', cfg."sharepoint_drive_id",
      'sharepoint_folder_id', cfg."sharepoint_folder_id",
      'sharepoint_site_url', cfg."sharepoint_site_url",
      'document_library', cfg."document_library",
      'source_folder_path', cfg."source_folder_path",
      'archive_folder_path', cfg."archive_folder_path",
      'file_format', cfg."file_format",
      'file_pattern', cfg."file_pattern",
      'analytics_database', cfg."analytics_database",
      'bronze_schema', cfg."bronze_schema",
      'bronze_table_name', cfg."bronze_table_name",
      'environment', cfg."environment"
 )
);
DO $e2ca_guard$
DECLARE actual jsonb; expected jsonb := '{"acl": "{postgres=arwdDxt/postgres,datagene_extraction_authority_prod=r/postgres}", "kind": "v", "owner": "postgres", "columns": [{"name": "registration_id", "type": "2950", "typmod": -1, "collation": "0"}, {"name": "workspace_id", "type": "2950", "typmod": -1, "collation": "0"}, {"name": "dataset_id", "type": "2950", "typmod": -1, "collation": "0"}, {"name": "analytics_database", "type": "25", "typmod": -1, "collation": "100"}, {"name": "bronze_schema", "type": "25", "typmod": -1, "collation": "100"}, {"name": "bronze_table_name", "type": "25", "typmod": -1, "collation": "100"}, {"name": "run_id", "type": "2950", "typmod": -1, "collation": "0"}, {"name": "file_id", "type": "2950", "typmod": -1, "collation": "0"}, {"name": "drive_id", "type": "25", "typmod": -1, "collation": "100"}, {"name": "item_id", "type": "25", "typmod": -1, "collation": "100"}, {"name": "version_id", "type": "25", "typmod": -1, "collation": "100"}, {"name": "source_file_name", "type": "25", "typmod": -1, "collation": "100"}], "options": null, "definition": " SELECT registration_id,\n    workspace_id,\n    dataset_id,\n    analytics_database,\n    bronze_schema,\n    bronze_table_name,\n    run_id,\n    file_id,\n    drive_id,\n    item_id,\n    version_id,\n    source_file_name\n   FROM extraction_runtime.authorised_file_loads;"}'::jsonb;
BEGIN
 IF current_user <> 'postgres' THEN RAISE EXCEPTION 'Unexpected migration role'; END IF;
 SELECT q.obj INTO actual FROM (SELECT jsonb_build_object(
 'oid',c.oid,'owner',pg_get_userbyid(c.relowner),'acl',c.relacl::text,
 'options',to_jsonb(c.reloptions),'kind',c.relkind,
 'definition',pg_get_viewdef(c.oid,false),
 'columns',(SELECT jsonb_agg(jsonb_build_object('name',a.attname,'type',a.atttypid,'typmod',a.atttypmod,'collation',a.attcollation) ORDER BY a.attnum) FROM pg_attribute a WHERE a.attrelid=c.oid AND a.attnum>0 AND NOT a.attisdropped))
FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE n.nspname='extraction_runtime' AND c.relname='file_load_authority' AND c.relkind='v') AS q(obj);
 IF (actual-'definition') IS DISTINCT FROM (SELECT metadata-'definition' FROM pg_temp.g3c_c1_authority_snapshot) THEN RAISE EXCEPTION 'Authority view metadata guard failed'; END IF;
END;
$e2ca_guard$;
