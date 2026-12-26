BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

DO $guard$
BEGIN
    IF current_database() <> 'datagene_platform_dev'
       OR current_user <> 'postgres'
    THEN
        RAISE EXCEPTION
            'Incorrect Development migration target';
    END IF;
END
$guard$;

REVOKE INSERT,
       UPDATE,
       DELETE,
       TRUNCATE,
       REFERENCES,
       TRIGGER
ON TABLE public.eligible_flat_file_sources
FROM datagene_platform_dev_user;

DO $acceptance$
DECLARE
    privilege_name text;
BEGIN
    IF NOT has_table_privilege(
        'datagene_platform_dev_user',
        'public.eligible_flat_file_sources',
        'SELECT'
    ) THEN
        RAISE EXCEPTION
            'Required eligibility SELECT access missing';
    END IF;

    FOREACH privilege_name IN ARRAY ARRAY[
        'INSERT',
        'UPDATE',
        'DELETE',
        'TRUNCATE',
        'REFERENCES',
        'TRIGGER'
    ]
    LOOP
        IF has_table_privilege(
            'datagene_platform_dev_user',
            'public.eligible_flat_file_sources',
            privilege_name
        ) THEN
            RAISE EXCEPTION
                'Unexpected remaining privilege: %',
                privilege_name;
        END IF;
    END LOOP;
END
$acceptance$;

COMMIT;
