-- DataGene Portal
-- F2-06D7C-2F
-- Microsoft Graph credential expiry audit history
-- Development migration; production requires separate approval.
--
-- This table records credential expiry metadata changes only.
-- Do not store client secrets, access tokens or secret values.

BEGIN;

CREATE TABLE public.platform_graph_credential_expiry_events (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    graph_connection_id UUID NOT NULL
        REFERENCES public.platform_graph_connections(id)
        ON DELETE RESTRICT,

    event_kind TEXT NOT NULL
        CHECK (event_kind IN ('registered', 'updated')),

    previous_expires_at TIMESTAMPTZ,
    new_expires_at TIMESTAMPTZ,

    changed_by_user_id UUID NOT NULL
        REFERENCES public.users(id)
        ON DELETE RESTRICT,

    changed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    change_source TEXT NOT NULL DEFAULT 'manual'
        CHECK (change_source = 'manual'),

    CONSTRAINT graph_expiry_event_change_chk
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
        )
);

CREATE INDEX idx_graph_expiry_events_connection_time
ON public.platform_graph_credential_expiry_events (
    graph_connection_id,
    changed_at DESC,
    id DESC
);

CREATE INDEX idx_graph_expiry_events_actor
ON public.platform_graph_credential_expiry_events (
    changed_by_user_id,
    changed_at DESC
);

COMMENT ON TABLE
    public.platform_graph_credential_expiry_events IS
'Immutable application-managed history of manual Microsoft Graph credential expiry metadata changes. No secrets.';

COMMENT ON COLUMN
    public.platform_graph_credential_expiry_events.changed_by_user_id IS
'Authenticated platform administrator responsible for the metadata change.';

REVOKE ALL ON
    public.platform_graph_credential_expiry_events
FROM PUBLIC;

REVOKE ALL ON SEQUENCE
    public.platform_graph_credential_expiry_events_id_seq
FROM PUBLIC;

COMMIT;
