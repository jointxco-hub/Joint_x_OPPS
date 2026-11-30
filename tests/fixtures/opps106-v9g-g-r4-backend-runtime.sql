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


DO $fixtures$
BEGIN
    IF EXISTS (
        SELECT 1 FROM public.xlab_orders
        WHERE id='00000000-0000-4000-8000-000000000999'
    ) THEN
        RAISE EXCEPTION 'SYNTHETIC_ID_COLLISION';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM commerce.service_order_payments
        WHERE service_order_id=
            '00000000-0000-4000-8000-000000000032'
        AND provider='payfast'
        AND status='completed'
        AND amount=60
        AND pf_payment_id='OPPS106-CONFLICT-PF-32-A'
    ) THEN
        RAISE EXCEPTION 'MISSING_SYNTHETIC_RECEIPT';
    END IF;
END
$fixtures$;

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE service_role;

SET LOCAL request.jwt.claim.role='service_role';
SET LOCAL request.jwt.claims='{"role":"service_role"}';

DO $backend$
DECLARE
    r jsonb;
    missing_id uuid :=
        '00000000-0000-4000-8000-000000000999';
BEGIN

    IF current_user<>'service_role'
       OR session_user<>'authenticator'
       OR current_setting('request.jwt.claim.role')
          <>'service_role'
    THEN
        RAISE EXCEPTION 'INVALID_BACKEND_CONTEXT';
    END IF;

    RAISE NOTICE 'PASS G1: Trusted backend context';

    r := public.record_xlab_payfast_itn(
        missing_id,
        'OPPS106-SYNTHETIC',
        'COMPLETE',
        'OPPS106-TEST-ONLY',
        60,
        '{}'::jsonb
    );

    IF r->>'outcome' IS DISTINCT FROM 'unknown_order'
    THEN
        RAISE EXCEPTION 'XLAB_LEGACY_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS G2: XLAB legacy backend callable';

    r := public.record_xlab_payfast_itn(
        missing_id,
        'OPPS106-SYNTHETIC',
        'COMPLETE',
        'OPPS106-TEST-ONLY',
        60,
        '{}'::jsonb,
        'sandbox'
    );

    IF r->>'outcome' IS DISTINCT FROM 'unknown_order'
    THEN
        RAISE EXCEPTION 'XLAB_ENVIRONMENT_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS G3: XLAB environment backend callable';

    r := public.qs_apply_quick_solution_payment(
        '00000000-0000-4000-8000-000000000032'::uuid,
        60,
        'OPPS106-CONFLICT-PF-32-A',
        '{}'::jsonb
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'duplicate' IS DISTINCT FROM 'true'
    THEN
        RAISE EXCEPTION 'CAFE_REPLAY_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS G4: Cafe trusted payment replay';

END
$backend$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

DO $integrity$
BEGIN
    IF (
        SELECT count(*)
        FROM commerce.service_order_payments
        WHERE service_order_id=
            '00000000-0000-4000-8000-000000000032'
        AND status='completed'
    )<>1 THEN
        RAISE EXCEPTION 'DUPLICATE_RECEIPT_CREATED';
    END IF;

    RAISE NOTICE 'PASS G5: Canonical receipt remains unique';
    RAISE NOTICE 'OPPS106 V9G-G-R4 PASSED';
END
$integrity$;

ROLLBACK;