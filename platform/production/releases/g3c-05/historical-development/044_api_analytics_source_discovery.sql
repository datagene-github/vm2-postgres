BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

CREATE VIEW public.eligible_api_analytics_sources AS
SELECT
    t.id AS workspace_id,

    c.id::text AS registration_id,

    c.provider_profile_key AS source_key,

    t.name AS workspace_name,

    c.platform_key,

    c.connection_status

FROM public.tenant_connections c

JOIN public.tenants t
    ON t.id::text = c.tenant_id

WHERE t.status = 'active'

  AND c.status = 'active'

  AND c.connection_status = 'active'

  AND c.disconnected_at IS NULL

  AND c.platform_key = 'google'

  AND c.provider_profile_key = 'google_ads';

COMMENT ON VIEW
    public.eligible_api_analytics_sources
IS
    'Discovers active workspace API registrations
     supported for analytics storage reconciliation.
     Does not authorise API extraction or expose
     credentials. Initial provider: Google Ads.';

REVOKE ALL
ON TABLE public.eligible_api_analytics_sources
FROM PUBLIC;

REVOKE ALL
ON TABLE public.eligible_api_analytics_sources
FROM datagene_platform_dev_user;

UPDATE public.source_registry_catalogue
SET enabled = true
WHERE source_type = 'api'
AND registry_schema_name = 'public'
AND registry_view_name =
    'eligible_api_analytics_sources'
AND enabled = false;

COMMIT;
