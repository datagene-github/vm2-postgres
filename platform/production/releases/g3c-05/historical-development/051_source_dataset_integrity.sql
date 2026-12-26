
-- G3C-03C-2C
-- Permanent dataset binding and destination integrity.
-- Development platform database only.

DO $guard$
BEGIN

    IF current_database() <> 'datagene_platform_dev' THEN
        RAISE EXCEPTION 'Incorrect target database';
    END IF;

    IF (
        SELECT count(*)
        FROM public.data_source_registrations
    ) <> 1 THEN

        RAISE EXCEPTION
            'Registration baseline changed; review required';

    END IF;

    IF NOT EXISTS (

        SELECT 1
        FROM public.data_source_registrations
        WHERE id =
            'a3cc3dd3-3b00-471c-9fa1-614e1a4d5cc0'::uuid
          AND dataset_id =
            '141c1426-d004-49fa-94a1-3e0fd85fa9ab'::uuid
          AND approved_at IS NOT NULL
          AND status = 'active'

    ) THEN

        RAISE EXCEPTION
            'Existing Geelus binding changed';

    END IF;

END;
$guard$;


-- 1. Persistent historical approval marker.

ALTER TABLE public.data_source_registrations

ADD COLUMN dataset_locked_at timestamptz;


-- 2. Preserve the original approval date for existing
-- approved registrations.

UPDATE public.data_source_registrations

SET dataset_locked_at = approved_at

WHERE approved_at IS NOT NULL

  AND dataset_id IS NOT NULL;

-- G3C-03C-2C-R1:
-- Process deferred constraint trigger events generated
-- by the backfill before further ALTER TABLE operations.

SET CONSTRAINTS ALL IMMEDIATE;


-- 3. A locked registration must always have a dataset.

ALTER TABLE public.data_source_registrations

ADD CONSTRAINT chk_locked_registration_dataset

CHECK (
    dataset_locked_at IS NULL
    OR dataset_id IS NOT NULL
);


-- 4. An active registration must have a dataset
-- and a permanent binding marker.

ALTER TABLE public.data_source_registrations

ADD CONSTRAINT chk_active_registration_dataset

CHECK (
    status <> 'active'
    OR (
        dataset_id IS NOT NULL
        AND dataset_locked_at IS NOT NULL
    )
);


-- 5. Approved registrations must retain a dataset.

ALTER TABLE public.data_source_registrations

ADD CONSTRAINT chk_approved_registration_dataset

CHECK (
    approved_at IS NULL
    OR (
        dataset_id IS NOT NULL
        AND dataset_locked_at IS NOT NULL
    )
);


-- 6. One destination registration per workspace/dataset.
-- Includes drafts, active, paused and disabled registrations.

CREATE UNIQUE INDEX uq_workspace_dataset_registration

ON public.data_source_registrations (
    tenant_id,
    dataset_id
)

WHERE dataset_id IS NOT NULL;


-- 7. Controlled permanent binding.
--
-- SECURITY DEFINER permits the narrowly scoped catalogue
-- row lock without expanding the application role's grants.
--
-- All referenced application objects are schema-qualified.
-- No dynamic SQL is executed.

CREATE FUNCTION public.enforce_registration_dataset_binding()

RETURNS trigger

LANGUAGE plpgsql

SECURITY DEFINER

SET search_path = pg_catalog

AS $function$
DECLARE

    validate_dataset boolean := false;

BEGIN

    -- Prevent deleting a historically approved destination
    -- through ordinary registration operations.

    IF TG_OP = 'DELETE' THEN

        IF OLD.dataset_locked_at IS NOT NULL THEN

            RAISE EXCEPTION USING
                ERRCODE = '23514',
                MESSAGE = 'Locked dataset registration cannot be deleted';

        END IF;

        RETURN OLD;

    END IF;


    IF TG_OP = 'INSERT' THEN

        -- A caller cannot supply its own historical lock.

        IF NEW.dataset_locked_at IS NOT NULL THEN

            RAISE EXCEPTION USING
                ERRCODE = '23514',
                MESSAGE = 'Dataset lock timestamp is system-managed';

        END IF;

        validate_dataset := NEW.dataset_id IS NOT NULL;

    ELSE

        -- Existing lock markers cannot be cleared or changed.

        IF NEW.dataset_locked_at IS DISTINCT FROM
           OLD.dataset_locked_at THEN

            RAISE EXCEPTION USING
                ERRCODE = '23514',
                MESSAGE = 'Dataset lock timestamp is system-managed';

        END IF;


        -- Protect the complete logical destination identity.

        IF OLD.dataset_locked_at IS NOT NULL
           AND (
               NEW.dataset_id IS DISTINCT FROM OLD.dataset_id
               OR NEW.tenant_id IS DISTINCT FROM OLD.tenant_id
               OR NEW.source_key IS DISTINCT FROM OLD.source_key
           )
        THEN

            RAISE EXCEPTION USING
                ERRCODE = '23514',
                MESSAGE = 'Approved dataset destination is immutable';

        END IF;


        -- Dataset changes before first approval are permitted
        -- only while the registration remains in Draft.

        IF NEW.dataset_id IS DISTINCT FROM OLD.dataset_id
           OR NEW.source_key IS DISTINCT FROM OLD.source_key
           OR NEW.tenant_id IS DISTINCT FROM OLD.tenant_id
        THEN

            IF OLD.status <> 'draft' THEN

                RAISE EXCEPTION USING
                    ERRCODE = '23514',
                    MESSAGE = 'Dataset changes require Draft status';

            END IF;

            validate_dataset := NEW.dataset_id IS NOT NULL;

        END IF;


        -- Revalidate whenever approval is being established.

        IF NEW.status = 'active'
           AND OLD.status IS DISTINCT FROM NEW.status
        THEN

            validate_dataset := true;

        END IF;


        IF NEW.approved_at IS NOT NULL
           AND NEW.approved_at IS DISTINCT FROM OLD.approved_at
        THEN

            validate_dataset := true;

        END IF;

    END IF;


    -- A new active or approved registration must have
    -- an enabled dataset.

    IF NEW.status = 'active'
       OR NEW.approved_at IS NOT NULL
    THEN

        IF NEW.dataset_id IS NULL THEN

            RAISE EXCEPTION USING
                ERRCODE = '23514',
                MESSAGE = 'Approval requires a valid dataset';

        END IF;

        IF NEW.dataset_locked_at IS NULL THEN

            validate_dataset := true;

        END IF;

    END IF;


    -- Verify the selected dataset belongs to the source
    -- and is enabled.
    --
    -- FOR SHARE serializes this validation against
    -- concurrent changes to the catalogue row.

    IF validate_dataset THEN

        PERFORM 1

        FROM public.source_dataset_catalogue d

        WHERE d.dataset_id = NEW.dataset_id

          AND d.source_key = NEW.source_key

          AND d.enabled = true

        FOR SHARE;

        IF NOT FOUND THEN

            RAISE EXCEPTION USING
                ERRCODE = '23514',
                MESSAGE = 'Dataset is unavailable or incompatible with source';

        END IF;

    END IF;


    -- Permanently bind the dataset at first approval.

    IF NEW.dataset_locked_at IS NULL
       AND (
           NEW.status = 'active'
           OR NEW.approved_at IS NOT NULL
       )
    THEN

        NEW.dataset_locked_at :=
            COALESCE(
                NEW.approved_at,
                clock_timestamp()
            );

    END IF;

    RETURN NEW;

END;
$function$;


CREATE TRIGGER trg_registration_dataset_binding

BEFORE INSERT OR UPDATE OR DELETE

ON public.data_source_registrations

FOR EACH ROW

EXECUTE FUNCTION
    public.enforce_registration_dataset_binding();


REVOKE ALL

ON FUNCTION
    public.enforce_registration_dataset_binding()

FROM PUBLIC;


COMMENT ON COLUMN
public.data_source_registrations.dataset_locked_at

IS 'Permanent dataset binding timestamp; retained across source lifecycle transitions.';


COMMENT ON INDEX
public.uq_workspace_dataset_registration

IS 'Reserves one Bronze dataset destination per workspace, including inactive registrations.';


COMMENT ON FUNCTION
public.enforce_registration_dataset_binding()

IS 'Enforces enabled compatible dataset selection and permanent destination identity after first approval.';

