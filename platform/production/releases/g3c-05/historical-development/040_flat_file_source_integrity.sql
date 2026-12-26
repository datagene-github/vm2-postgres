BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

-- Candidate migration. Do not apply to live environments
-- before isolated database and role acceptance.

-- 1. Permanent status-transition history.

CREATE TABLE public.data_source_lifecycle_events (

    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    registration_id UUID NOT NULL
        REFERENCES public.data_source_registrations(id)
        ON DELETE RESTRICT,

    previous_status TEXT NOT NULL,

    new_status TEXT NOT NULL,

    event_kind TEXT NOT NULL
        CHECK (
            event_kind IN (
                'source_approved',
                'source_paused',
                'source_returned_to_draft',
                'source_disabled',
                'status_changed'
            )
        ),

    actor_user_id UUID
        REFERENCES public.users(id)
        ON DELETE RESTRICT,

    previous_approved_by_user_id UUID
        REFERENCES public.users(id)
        ON DELETE RESTRICT,

    previous_approved_at TIMESTAMPTZ,

    new_approved_by_user_id UUID
        REFERENCES public.users(id)
        ON DELETE RESTRICT,

    new_approved_at TIMESTAMPTZ,

    occurred_at TIMESTAMPTZ NOT NULL
        DEFAULT clock_timestamp()

);

CREATE INDEX ix_source_lifecycle_events_registration
ON public.data_source_lifecycle_events (
    registration_id,
    occurred_at DESC,
    id DESC
);

-- 2. Capture lifecycle transitions atomically.

CREATE FUNCTION public.record_source_lifecycle_event()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $$
DECLARE

    event_name TEXT;

    event_actor UUID;

    actor_setting TEXT;

BEGIN

    IF NEW.status IS NOT DISTINCT FROM OLD.status THEN

        RETURN NEW;

    END IF;

    event_actor := NULL;

    IF NEW.status = 'active' THEN

        event_name := 'source_approved';

        event_actor := NEW.approved_by_user_id;

    ELSIF NEW.status = 'paused' THEN

        event_name := 'source_paused';

    ELSIF OLD.status = 'paused'
       AND NEW.status = 'draft'
    THEN

        event_name := 'source_returned_to_draft';

    ELSIF NEW.status = 'disabled' THEN

        event_name := 'source_disabled';

    ELSE

        event_name := 'status_changed';

    END IF;

    IF event_actor IS NULL THEN

        actor_setting := NULLIF(
            current_setting(
                'datagene.lifecycle_actor_id',
                true
            ),
            ''
        );

        IF actor_setting IS NOT NULL THEN

            event_actor := actor_setting::UUID;

        END IF;

    END IF;

    INSERT INTO public.data_source_lifecycle_events (
        registration_id,
        previous_status,
        new_status,
        event_kind,
        actor_user_id,
        previous_approved_by_user_id,
        previous_approved_at,
        new_approved_by_user_id,
        new_approved_at
    )
    VALUES (
        NEW.id,
        OLD.status,
        NEW.status,
        event_name,
        event_actor,
        OLD.approved_by_user_id,
        OLD.approved_at,
        NEW.approved_by_user_id,
        NEW.approved_at
    );

    RETURN NEW;

END;
$$;

CREATE TRIGGER trg_record_source_lifecycle_event
AFTER UPDATE OF status
ON public.data_source_registrations
FOR EACH ROW
EXECUTE FUNCTION public.record_source_lifecycle_event();

-- 3. Current approval must be consistent with source status.

ALTER TABLE public.data_source_registrations

ADD CONSTRAINT chk_active_source_has_approval

CHECK (
    status <> 'active'
    OR (
        approved_by_user_id IS NOT NULL
        AND approved_at IS NOT NULL
    )
),

ADD CONSTRAINT chk_inactive_source_has_no_approval

CHECK (
    status = 'active'
    OR (
        approved_by_user_id IS NULL
        AND approved_at IS NULL
    )
);

-- 4. Current verified evidence must be complete.
-- Physical identifiers may remain reserved when not verified.

ALTER TABLE public.data_source_extraction_configs

ADD CONSTRAINT chk_verified_source_has_complete_evidence

CHECK (
    folder_verification_status <> 'verified'
    OR (
        folder_verification_checked_at IS NOT NULL
        AND folder_verification_code IS NULL
        AND verified_credential_revision IS NOT NULL
        AND verified_credential_revision >= 1
        AND sharepoint_tenant_id IS NOT NULL
        AND sharepoint_site_id IS NOT NULL
        AND sharepoint_drive_id IS NOT NULL
        AND sharepoint_folder_id IS NOT NULL
    )
),

ADD CONSTRAINT chk_unverified_source_has_no_revision

CHECK (
    folder_verification_status = 'verified'
    OR verified_credential_revision IS NULL
);

-- 5. Keep physical index keys within conservative
-- UTF-8 byte limits.

ALTER TABLE public.data_source_extraction_configs

ADD CONSTRAINT chk_source_physical_id_byte_limits

CHECK (
    (
        sharepoint_site_id IS NULL
        OR octet_length(sharepoint_site_id) <= 512
    )
    AND (
        sharepoint_drive_id IS NULL
        OR octet_length(sharepoint_drive_id) <= 512
    )
    AND (
        sharepoint_folder_id IS NULL
        OR octet_length(sharepoint_folder_id) <= 512
    )
);

-- Evaluate the normalized index expressions themselves.
-- Their byte lengths can differ from the raw input.

ALTER TABLE public.data_source_extraction_configs

ADD CONSTRAINT chk_source_normalised_key_byte_limit

CHECK (
    octet_length(
        lower(rtrim(btrim(sharepoint_site_url), '/'))
    )
    + octet_length(
        lower(btrim(document_library))
    )
    + octet_length(
        lower(rtrim(btrim(source_folder_path), '/'))
    )
    <= 1800
);

COMMENT ON TABLE public.data_source_lifecycle_events
IS
    'Permanent source status-transition history. System-triggered events may have no interactive actor.';

COMMENT ON CONSTRAINT chk_source_physical_id_byte_limits
ON public.data_source_extraction_configs
IS
    'Conservative physical identifier byte limits aligned with managed Graph folder verification.';

COMMIT;
