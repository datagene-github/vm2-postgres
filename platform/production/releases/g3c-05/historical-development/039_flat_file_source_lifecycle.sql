BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

-- Candidate only. Requires migration rehearsal.

CREATE FUNCTION public.invalidate_graph_source_verification()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
BEGIN

    IF
        NEW.credential_revision IS DISTINCT FROM
            OLD.credential_revision
        OR NEW.credential_envelope IS DISTINCT FROM
            OLD.credential_envelope
        OR NEW.credential_expires_at IS DISTINCT FROM
            OLD.credential_expires_at
        OR NEW.encryption_key_version IS DISTINCT FROM
            OLD.encryption_key_version
        OR NEW.azure_secret_id IS DISTINCT FROM
            OLD.azure_secret_id
        OR NEW.application_client_id IS DISTINCT FROM
            OLD.application_client_id
        OR NEW.entra_tenant_id IS DISTINCT FROM
            OLD.entra_tenant_id
        OR NEW.credential_source IS DISTINCT FROM
            OLD.credential_source
        OR NEW.external_credential_ref IS DISTINCT FROM
            OLD.external_credential_ref
        OR NEW.environment IS DISTINCT FROM
            OLD.environment
        OR NEW.sharepoint_site_url IS DISTINCT FROM
            OLD.sharepoint_site_url
        OR NEW.default_document_library IS DISTINCT FROM
            OLD.default_document_library
        OR (
            OLD.status = 'verified'
            AND NEW.status <> 'verified'
        )
        OR (
            OLD.last_test_result = 'passed'
            AND NEW.last_test_result IS DISTINCT FROM 'passed'
        )
    THEN

        -- Pause active sources before invalidating
        -- their verification evidence.

        UPDATE public.data_source_registrations r
        SET status = 'paused',
            approved_at = NULL,
            approved_by_user_id = NULL,
            updated_at = clock_timestamp()
        WHERE r.status = 'active'
          AND EXISTS (
              SELECT 1
              FROM public.data_source_extraction_configs c
              WHERE c.registration_id = r.id
                AND c.graph_connection_id = NEW.id
          );

        -- Preserve physical folder identifiers.
        -- Access verification and ownership are separate.

        UPDATE public.data_source_extraction_configs c
        SET folder_verification_status = 'not_tested',
            folder_verification_checked_at = NULL,
            folder_verification_code = NULL,
            verified_credential_revision = NULL,
            updated_at = clock_timestamp()
        WHERE c.graph_connection_id = NEW.id;

    END IF;

    RETURN NEW;

END;
$$;

CREATE TRIGGER trg_graph_source_verification_invalidation
AFTER UPDATE
ON public.platform_graph_connections
FOR EACH ROW
EXECUTE FUNCTION public.invalidate_graph_source_verification();

-- Reset access verification whenever the configured
-- location or assigned connection changes.

CREATE FUNCTION public.reset_source_verification_on_edit()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
DECLARE

    location_changed boolean;

BEGIN

    location_changed := (
        NEW.sharepoint_site_url IS DISTINCT FROM
            OLD.sharepoint_site_url
        OR NEW.document_library IS DISTINCT FROM
            OLD.document_library
        OR NEW.source_folder_path IS DISTINCT FROM
            OLD.source_folder_path
    );

    IF location_changed
       OR NEW.graph_connection_id IS DISTINCT FROM
           OLD.graph_connection_id
    THEN

        NEW.folder_verification_status := 'not_tested';
        NEW.folder_verification_checked_at := NULL;
        NEW.folder_verification_code := NULL;
        NEW.verified_credential_revision := NULL;
        NEW.updated_at := clock_timestamp();

        -- A controlled location edit releases the old
        -- association. Changing credentials alone does not.

        IF location_changed THEN

            NEW.sharepoint_tenant_id := NULL;
            NEW.sharepoint_site_id := NULL;
            NEW.sharepoint_drive_id := NULL;
            NEW.sharepoint_folder_id := NULL;

        ELSE

            NEW.sharepoint_tenant_id :=
                OLD.sharepoint_tenant_id;

            NEW.sharepoint_site_id :=
                OLD.sharepoint_site_id;

            NEW.sharepoint_drive_id :=
                OLD.sharepoint_drive_id;

            NEW.sharepoint_folder_id :=
                OLD.sharepoint_folder_id;

        END IF;

    END IF;

    RETURN NEW;

END;
$$;

CREATE TRIGGER trg_source_verification_reset_on_edit
BEFORE UPDATE
ON public.data_source_extraction_configs
FOR EACH ROW
EXECUTE FUNCTION public.reset_source_verification_on_edit();

COMMENT ON FUNCTION
    public.invalidate_graph_source_verification()
IS
    'Invalidate dependent source access evidence after Graph identity or credential changes, retaining physical folder reservations.';

COMMENT ON FUNCTION
    public.reset_source_verification_on_edit()
IS
    'Reset access verification on source location or connection changes.';

COMMIT;
