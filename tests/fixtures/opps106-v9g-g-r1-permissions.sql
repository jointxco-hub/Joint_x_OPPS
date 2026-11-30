BEGIN;

SET LOCAL lock_timeout='5s';
SET LOCAL statement_timeout='30s';

DO $guard$
BEGIN
    IF current_database()<>'opps106_concurrency_v7'
       OR current_user<>'supabase_admin'
       OR EXISTS (
           SELECT 1 FROM qr_payments.issuance_controls
           WHERE enabled
       )
       OR EXISTS (
           SELECT 1 FROM qr_payments.live_gateway_policy
           WHERE enabled
       )
    THEN
        RAISE EXCEPTION 'UNSAFE_TEST_ENVIRONMENT';
    END IF;

    RAISE NOTICE 'PASS: Safety checks';
END
$guard$;

REVOKE EXECUTE ON FUNCTION
public.record_xlab_payfast_itn(
    uuid,text,text,text,numeric,jsonb
)
FROM PUBLIC,anon,authenticated;

REVOKE EXECUTE ON FUNCTION
public.record_xlab_payfast_itn(
    uuid,text,text,text,numeric,jsonb,text
)
FROM PUBLIC,anon,authenticated;

REVOKE EXECUTE ON FUNCTION
public.qs_apply_quick_solution_payment(
    uuid,numeric,text,jsonb
)
FROM PUBLIC,anon,authenticated;

GRANT EXECUTE ON FUNCTION
public.record_xlab_payfast_itn(
    uuid,text,text,text,numeric,jsonb
)
TO service_role;

GRANT EXECUTE ON FUNCTION
public.record_xlab_payfast_itn(
    uuid,text,text,text,numeric,jsonb,text
)
TO service_role;

GRANT EXECUTE ON FUNCTION
public.qs_apply_quick_solution_payment(
    uuid,numeric,text,jsonb
)
TO service_role;

REVOKE EXECUTE ON FUNCTION
public.qs_record_staff_payment(
    uuid,text,numeric,text,uuid
)
FROM PUBLIC,anon;

REVOKE EXECUTE ON FUNCTION
public.qs_opps_record_staff_payment(
    uuid,text,numeric,text,uuid
)
FROM PUBLIC,anon;

GRANT EXECUTE ON FUNCTION
public.qs_record_staff_payment(
    uuid,text,numeric,text,uuid
)
TO authenticated;

GRANT EXECUTE ON FUNCTION
public.qs_opps_record_staff_payment(
    uuid,text,numeric,text,uuid
)
TO authenticated;

DO $verify$
DECLARE
    f record;
    tested integer := 0;
BEGIN
    FOR f IN
        SELECT p.oid,p.proname,
               p.oid::regprocedure AS signature
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid=p.pronamespace
        WHERE n.nspname='public'
        AND p.proname IN (
            'record_xlab_payfast_itn',
            'qs_apply_quick_solution_payment',
            'qs_record_staff_payment',
            'qs_opps_record_staff_payment'
        )
    LOOP

        IF has_function_privilege(
            'anon',f.oid,'EXECUTE'
        ) THEN
            RAISE EXCEPTION
                'ANONYMOUS_ACCESS_REMAINS: %',f.signature;
        END IF;

        IF f.proname IN (
            'record_xlab_payfast_itn',
            'qs_apply_quick_solution_payment'
        ) THEN

            IF has_function_privilege(
                'authenticated',f.oid,'EXECUTE'
            ) OR NOT has_function_privilege(
                'service_role',f.oid,'EXECUTE'
            ) THEN
                RAISE EXCEPTION
                    'INVALID_GATEWAY_PERMISSIONS: %',
                    f.signature;
            END IF;

        ELSE

            IF NOT has_function_privilege(
                'authenticated',f.oid,'EXECUTE'
            ) THEN
                RAISE EXCEPTION
                    'STAFF_ACCESS_REMOVED: %',
                    f.signature;
            END IF;

        END IF;

        tested := tested+1;

        RAISE NOTICE
            'PASS: Correct permissions for %',
            f.signature;

    END LOOP;

    IF tested<>5 THEN
        RAISE EXCEPTION
            'UNEXPECTED_FUNCTION_COUNT: %',tested;
    END IF;

    RAISE NOTICE 'OPPS106 V9G-G-R1 PASSED';
END
$verify$;

SELECT
    p.oid::regprocedure AS function_name,
    has_function_privilege(
        'anon',p.oid,'EXECUTE'
    ) AS anon_execute,
    has_function_privilege(
        'authenticated',p.oid,'EXECUTE'
    ) AS authenticated_execute,
    has_function_privilege(
        'service_role',p.oid,'EXECUTE'
    ) AS service_execute
FROM pg_proc p
JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='public'
AND p.proname IN (
    'record_xlab_payfast_itn',
    'qs_apply_quick_solution_payment',
    'qs_record_staff_payment',
    'qs_opps_record_staff_payment'
)
ORDER BY p.oid::regprocedure::text;

ROLLBACK;