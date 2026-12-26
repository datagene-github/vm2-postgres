-- DataGene Portal
-- G3A: Microsoft Graph managed credential foundation.
--
-- Add optional Azure credential identifier.
-- Introduce an internal credential revision.
-- Extend credential history for secret replacement.
--
-- Existing connection IDs and authorisations remain intact.
-- Existing credential envelopes are not rewritten.
-- No extraction permissions are enabled.
-- No Airflow configuration is changed.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

ALTER TABLE public.platform_graph_connections

    ADD COLUMN azure_secret_id UUID NULL,

    ADD COLUMN credential_revision BIGINT
        NOT NULL DEFAULT 1,

    ADD CONSTRAINT graph_credential_revision_chk
        CHECK (credential_revision >= 1);

COMMENT ON COLUMN
    public.platform_graph_connections.azure_secret_id
IS
    'Optional Microsoft Entra Secret ID. '
    'Metadata only; not used for authentication.';

COMMENT ON COLUMN
    public.platform_graph_connections.credential_revision
IS
    'Internal credential generation. '
    'Increment atomically on successful replacement. '
    'Used to reject stale verification evidence.';

-- Confirm the original event constraint before replacing it.
-- Resolve the actual generated constraint name from PostgreSQL.

DO $graph_event_constraint$
DECLARE
    constraint_name TEXT;
    constraint_count INTEGER;
BEGIN

    SELECT
        COUNT(*),
        MIN(conname)
    INTO
        constraint_count,
        constraint_name
    FROM pg_constraint
    WHERE conrelid =
        'public.platform_graph_credential_expiry_events'::regclass
      AND contype = 'c'
      AND pg_get_constraintdef(oid) LIKE '%event_kind%'
      AND pg_get_constraintdef(oid) LIKE '%registered%'
      AND pg_get_constraintdef(oid) LIKE '%updated%'
      AND pg_get_constraintdef(oid) NOT LIKE '%previous_expires_at%'
      AND pg_get_constraintdef(oid) NOT LIKE '%new_expires_at%';

    IF constraint_count <> 1 THEN
        RAISE EXCEPTION
            'Unexpected Graph credential event constraint.';
    END IF;

    EXECUTE format(
        'ALTER TABLE '
        'public.platform_graph_credential_expiry_events '
        'DROP CONSTRAINT %I',
        constraint_name
    );

END;
$graph_event_constraint$;

ALTER TABLE public.platform_graph_credential_expiry_events

    ADD CONSTRAINT graph_credential_event_kind_chk
        CHECK (
            event_kind IN (
                'registered',
                'updated',
                'replaced'
            )
        );

ALTER TABLE public.platform_graph_credential_expiry_events

    DROP CONSTRAINT graph_expiry_event_change_chk,

    ADD CONSTRAINT graph_expiry_event_change_chk
        CHECK (
            (
                event_kind = 'registered'
                AND previous_expires_at IS NULL
                AND new_expires_at IS NOT NULL
            )
            OR
            (
                event_kind = 'updated'
                AND previous_expires_at
                    IS DISTINCT FROM new_expires_at
            )
            OR
            (
                event_kind = 'replaced'
                AND new_expires_at IS NOT NULL
            )
        );

COMMENT ON TABLE
    public.platform_graph_credential_expiry_events
IS
    'Application-managed history of Graph credential '
    'registration, expiry metadata changes and successful '
    'secret replacement. Never store secret values.';

COMMIT;
