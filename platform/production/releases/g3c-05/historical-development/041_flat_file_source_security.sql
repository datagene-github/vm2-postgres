BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

-- R3: Development registry ownership transition.
-- The deployment role must be able to administer
-- protected registry objects.

DO $$
BEGIN

    IF NOT EXISTS (
        SELECT 1
        FROM pg_roles
        WHERE rolname = 'datagene_platform_dev_user'
    ) THEN

        RAISE EXCEPTION
            'Required Development application role is absent';

    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_roles
        WHERE rolname = 'datagene_platform_dev_user'
          AND (
              rolsuper
              OR rolcreaterole
              OR rolcreatedb
              OR rolreplication
              OR rolbypassrls
          )
    ) THEN

        RAISE EXCEPTION
            'Development application role is privileged';

    END IF;

END;
$$;

ALTER TABLE public.platform_graph_connections
    OWNER TO postgres;

-- Remove PUBLIC grants on the protected registry only.

REVOKE ALL
ON TABLE
    public.data_source_registrations,
    public.data_source_extraction_configs,
    public.platform_graph_connections
FROM PUBLIC;



-- Development security candidate.
-- Requires isolated role and concurrency acceptance.

-- =====================================================
-- A. Protect source lifecycle history
-- =====================================================

ALTER FUNCTION public.record_source_lifecycle_event()
    SECURITY DEFINER;

ALTER FUNCTION public.record_source_lifecycle_event()
    OWNER TO postgres;

ALTER FUNCTION public.record_source_lifecycle_event()
    SET search_path = pg_catalog, pg_temp;

REVOKE ALL
ON FUNCTION public.record_source_lifecycle_event()
FROM PUBLIC;

REVOKE ALL
ON TABLE public.data_source_lifecycle_events
FROM PUBLIC;

REVOKE ALL
ON SEQUENCE public.data_source_lifecycle_events_id_seq
FROM PUBLIC;

-- =====================================================


CREATE FUNCTION public.enforce_registration_identity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN

    IF NEW.id IS DISTINCT FROM OLD.id
       OR NEW.tenant_id IS DISTINCT FROM OLD.tenant_id
       OR NEW.source_key IS DISTINCT FROM OLD.source_key
    THEN

        RAISE EXCEPTION
            USING ERRCODE = '23514',
                  MESSAGE =
                    'Registered workspace and source identity are immutable';

    END IF;

    RETURN NEW;

END;
$$;

CREATE TRIGGER trg_registration_identity_immutable
BEFORE UPDATE
ON public.data_source_registrations
FOR EACH ROW
EXECUTE FUNCTION public.enforce_registration_identity();

CREATE FUNCTION public.enforce_extraction_config_identity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN

    IF NEW.id IS DISTINCT FROM OLD.id
       OR NEW.registration_id IS DISTINCT FROM
          OLD.registration_id
    THEN

        RAISE EXCEPTION
            USING ERRCODE = '23514',
                  MESSAGE =
                    'Extraction configuration identity is immutable';

    END IF;

    RETURN NEW;

END;
$$;

CREATE TRIGGER trg_extraction_config_identity_immutable
BEFORE UPDATE
ON public.data_source_extraction_configs
FOR EACH ROW
EXECUTE FUNCTION public.enforce_extraction_config_identity();


-- B. Cross-table active-source integrity
-- =====================================================

CREATE FUNCTION public.assert_active_source_integrity(
    target_registration_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN

    PERFORM r.id
    FROM public.data_source_registrations r
    WHERE r.id = target_registration_id
    FOR NO KEY UPDATE;

    PERFORM g.id
    FROM public.platform_graph_connections g
    JOIN public.data_source_extraction_configs c
      ON c.graph_connection_id = g.id
    JOIN public.data_source_registrations r
      ON r.id = c.registration_id
    WHERE r.id = target_registration_id
      AND r.status = 'active'
    FOR NO KEY UPDATE OF g;


    IF EXISTS (

        SELECT 1
        FROM public.data_source_registrations r
        WHERE r.id = target_registration_id
          AND r.status = 'active'

    )
    AND NOT EXISTS (

        SELECT 1
        FROM public.data_source_registrations r

        JOIN public.data_source_extraction_configs c
          ON c.registration_id = r.id

        JOIN public.platform_graph_connections g
          ON g.id = c.graph_connection_id

        WHERE r.id = target_registration_id
          AND r.status = 'active'

          AND r.approved_by_user_id IS NOT NULL
          AND r.approved_at IS NOT NULL

          AND c.folder_verification_status = 'verified'
          AND c.folder_verification_checked_at IS NOT NULL
          AND c.folder_verification_code IS NULL

          AND c.sharepoint_tenant_id = g.entra_tenant_id
          AND c.sharepoint_site_id IS NOT NULL
          AND c.sharepoint_drive_id IS NOT NULL
          AND c.sharepoint_folder_id IS NOT NULL

          AND c.verified_credential_revision =
              g.credential_revision

          AND g.environment = 'dev'
          AND g.status = 'verified'
          AND g.last_test_result = 'passed'
          AND g.credential_source = 'portal_encrypted'
          AND g.external_credential_ref IS NULL
          AND g.credential_envelope IS NOT NULL
          AND g.encryption_key_version IS NOT NULL

          AND (
              g.sharepoint_site_url IS NULL
              OR g.sharepoint_site_url =
                 c.sharepoint_site_url
          )

          AND (
              g.default_document_library IS NULL
              OR g.default_document_library =
                 c.document_library
          )

    )
    THEN

        RAISE EXCEPTION
            USING
                ERRCODE = '23514',
                CONSTRAINT =
                    'chk_active_source_cross_table_integrity',
                MESSAGE =
                    'Active source requires matching current verification evidence';

    END IF;

END;
$$;

CREATE FUNCTION public.check_registration_integrity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
BEGIN

    PERFORM public.assert_active_source_integrity(
        NEW.id
    );

    RETURN NEW;

END;
$$;

CREATE CONSTRAINT TRIGGER trg_registration_integrity

AFTER INSERT OR UPDATE
ON public.data_source_registrations

DEFERRABLE INITIALLY DEFERRED

FOR EACH ROW

EXECUTE FUNCTION public.check_registration_integrity();

CREATE FUNCTION public.check_extraction_config_integrity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
BEGIN

    IF TG_OP = 'DELETE' THEN

        PERFORM public.assert_active_source_integrity(
            OLD.registration_id
        );

        RETURN OLD;

    END IF;

    IF TG_OP = 'UPDATE'
       AND OLD.registration_id IS DISTINCT FROM
           NEW.registration_id
    THEN

        PERFORM public.assert_active_source_integrity(
            OLD.registration_id
        );

    END IF;

    PERFORM public.assert_active_source_integrity(
        NEW.registration_id
    );

    RETURN NEW;

END;
$$;

CREATE CONSTRAINT TRIGGER trg_extraction_config_integrity

AFTER INSERT OR UPDATE OR DELETE
ON public.data_source_extraction_configs

DEFERRABLE INITIALLY DEFERRED

FOR EACH ROW

EXECUTE FUNCTION public.check_extraction_config_integrity();

-- Existing active registrations must satisfy
-- the new structural integrity requirements.

DO $$
DECLARE

    source_id UUID;

BEGIN

    FOR source_id IN

        SELECT id
        FROM public.data_source_registrations
        WHERE status = 'active'

    LOOP

        PERFORM public.assert_active_source_integrity(
            source_id
        );

    END LOOP;

END;
$$;

-- =====================================================
-- C. Current extraction eligibility
-- =====================================================

-- This view contains operational source metadata.
-- It deliberately does not expose encrypted credentials,
-- client secrets or access tokens.

CREATE VIEW public.eligible_flat_file_sources AS

SELECT

    r.id AS registration_id,

    r.tenant_id AS workspace_id,

    r.source_key,

    r.approved_by_user_id,

    r.approved_at,

    c.graph_connection_id,

    c.sharepoint_site_url,

    c.document_library,

    c.source_folder_path,

    c.file_pattern,

    c.file_format,

    c.extraction_frequency,

    c.sharepoint_tenant_id,

    c.sharepoint_site_id,

    c.sharepoint_drive_id,

    c.sharepoint_folder_id,

    c.verified_credential_revision,

    c.folder_verification_checked_at,

    g.environment,

    g.credential_expires_at

FROM public.data_source_registrations r

JOIN public.data_source_extraction_configs c
  ON c.registration_id = r.id

JOIN public.platform_graph_connections g
  ON g.id = c.graph_connection_id

JOIN public.tenants t
  ON t.id = r.tenant_id

JOIN public.data_source_types s
  ON s.source_key = r.source_key

WHERE r.status = 'active'

  AND g.environment = 'dev'

  AND r.approved_at IS NOT NULL
  AND r.approved_at <= clock_timestamp()
  AND r.approved_by_user_id IS NOT NULL

  AND t.status = 'active'
  AND s.enabled = true

  AND c.delivery_method = 'sharepoint'
  AND c.file_format IN ('csv', 'xlsx')

  AND c.folder_verification_status = 'verified'

  AND c.folder_verification_checked_at IS NOT NULL

  AND c.folder_verification_checked_at <=
      clock_timestamp()

  AND c.folder_verification_code IS NULL

  AND c.sharepoint_tenant_id = g.entra_tenant_id

  AND c.sharepoint_site_id IS NOT NULL
  AND c.sharepoint_drive_id IS NOT NULL
  AND c.sharepoint_folder_id IS NOT NULL

  AND c.verified_credential_revision =
      g.credential_revision

  AND g.status = 'verified'
  AND g.last_test_result = 'passed'

  AND g.credential_source = 'portal_encrypted'
  AND g.external_credential_ref IS NULL

  AND g.credential_envelope IS NOT NULL
  AND g.encryption_key_version IS NOT NULL

  AND g.credential_expires_at >
      clock_timestamp()

  AND (
      g.sharepoint_site_url IS NULL
      OR g.sharepoint_site_url =
         c.sharepoint_site_url
  )

  AND (
      g.default_document_library IS NULL
      OR g.default_document_library =
         c.document_library
  );

REVOKE ALL
ON public.eligible_flat_file_sources
FROM PUBLIC;

COMMENT ON VIEW public.eligible_flat_file_sources
IS
    'Current extraction eligibility metadata. Consumers must enforce environment and workspace scope and revalidate eligibility before extraction.';

-- =====================================================
-- D. Development application-role permissions
-- =====================================================

-- Skip only when the real application role has not yet
-- been created in an isolated rehearsal environment.
-- Rehearsal acceptance must subsequently exercise these
-- exact grants using a non-owner, non-superuser role.

DO $$
DECLARE

    application_role TEXT :=
        'datagene_platform_dev_user';

    role_is_privileged BOOLEAN;

BEGIN

    IF NOT EXISTS (

        SELECT 1
        FROM pg_roles
        WHERE rolname = application_role

    ) THEN

        RAISE EXCEPTION
            'Required Development application role is absent';

    END IF;

    SELECT
        rolsuper
        OR rolcreaterole
        OR rolcreatedb
        OR rolreplication
        OR rolbypassrls

    INTO STRICT role_is_privileged

    FROM pg_roles

    WHERE rolname = application_role;

    IF role_is_privileged THEN

        RAISE EXCEPTION
            'Application role has elevated cluster privileges';

    END IF;

    IF EXISTS (

        SELECT 1
        FROM pg_class c
        JOIN pg_namespace n
          ON n.oid = c.relnamespace
        JOIN pg_roles p
          ON p.oid = c.relowner

        WHERE n.nspname = 'public'

          AND c.relname IN (
              'data_source_registrations',
              'data_source_extraction_configs',
              'platform_graph_connections',
              'data_source_lifecycle_events',
              'eligible_flat_file_sources'
          )

          AND pg_has_role(
              application_role,
              p.rolname,
              'MEMBER'
          )

    ) THEN

        RAISE EXCEPTION
            'Application role owns or can assume ownership of protected objects';

    END IF;

    EXECUTE format(

        'REVOKE DELETE, TRUNCATE, TRIGGER, REFERENCES
         ON TABLE
           public.data_source_registrations,
           public.data_source_extraction_configs,
           public.platform_graph_connections
         FROM %I',

        application_role

    );

    EXECUTE format(

        'GRANT SELECT, INSERT, UPDATE
         ON TABLE
           public.data_source_registrations,
           public.data_source_extraction_configs,
           public.platform_graph_connections
         TO %I',

        application_role

    );

    EXECUTE format(

        'REVOKE ALL
         ON TABLE public.data_source_lifecycle_events
         FROM %I',

        application_role

    );

    EXECUTE format(

        'REVOKE ALL
         ON SEQUENCE
           public.data_source_lifecycle_events_id_seq
         FROM %I',

        application_role

    );

    EXECUTE format(

        'GRANT SELECT
         ON TABLE public.data_source_lifecycle_events
         TO %I',

        application_role

    );

    EXECUTE format(

        'GRANT SELECT
         ON public.eligible_flat_file_sources
         TO %I',

        application_role

    );

    EXECUTE format(

        'REVOKE ALL
         ON FUNCTION
           public.record_source_lifecycle_event()
         FROM %I',

        application_role

    );

    RAISE NOTICE
        'Development application-role restrictions prepared';

END;
$$;



-- R3: Effective permissions, not only direct grants.

DO $$
DECLARE

    object_name TEXT;
    privilege_name TEXT;
    application_role TEXT :=
        'datagene_platform_dev_user';

BEGIN

    FOREACH object_name IN ARRAY ARRAY[
        'public.data_source_registrations',
        'public.data_source_extraction_configs',
        'public.platform_graph_connections'
    ]
    LOOP

        FOREACH privilege_name IN ARRAY ARRAY[
            'DELETE',
            'TRUNCATE',
            'TRIGGER',
            'REFERENCES'
        ]
        LOOP

            IF has_table_privilege(
                application_role,
                object_name,
                privilege_name
            ) THEN

                RAISE EXCEPTION
                    'Unexpected effective privilege: % on %',
                    privilege_name,
                    object_name;

            END IF;

        END LOOP;

        FOREACH privilege_name IN ARRAY ARRAY[
            'SELECT', 'INSERT', 'UPDATE'
        ]
        LOOP

            IF NOT has_table_privilege(
                application_role,
                object_name,
                privilege_name
            ) THEN

                RAISE EXCEPTION
                    'Required operational privilege missing: % on %',
                    privilege_name,
                    object_name;

            END IF;

        END LOOP;

    END LOOP;

    FOREACH privilege_name IN ARRAY ARRAY[
        'INSERT',
        'UPDATE',
        'DELETE',
        'TRUNCATE',
        'TRIGGER',
        'REFERENCES'
    ]
    LOOP

        IF has_table_privilege(
            application_role,
            'public.data_source_lifecycle_events',
            privilege_name
        ) THEN

            RAISE EXCEPTION
                'Unexpected audit table privilege: %',
                privilege_name;

        END IF;

    END LOOP;

    IF has_any_column_privilege(
        application_role,
        'public.data_source_lifecycle_events',
        'INSERT'
    )
    OR has_any_column_privilege(
        application_role,
        'public.data_source_lifecycle_events',
        'UPDATE'
    )
    THEN

        RAISE EXCEPTION
            'Unexpected audit column write privilege';

    END IF;

    IF has_function_privilege(
        application_role,
        'public.record_source_lifecycle_event()',
        'EXECUTE'
    ) THEN

        RAISE EXCEPTION
            'Unexpected direct audit function execution privilege';

    END IF;

    IF has_sequence_privilege(
        application_role,
        'public.data_source_lifecycle_events_id_seq',
        'USAGE'
    )
    OR has_sequence_privilege(
        application_role,
        'public.data_source_lifecycle_events_id_seq',
        'UPDATE'
    )
    THEN

        RAISE EXCEPTION
            'Unexpected lifecycle sequence mutation privilege';

    END IF;

    RAISE NOTICE
        'R3 effective registry permissions validated';

END;
$$;


COMMIT;
