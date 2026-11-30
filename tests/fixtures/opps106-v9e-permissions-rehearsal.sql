BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '30s';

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
END
$guard$;

REVOKE EXECUTE ON FUNCTION
public.qs_apply_quick_solution_payment(
    uuid,numeric,text,jsonb
)
FROM PUBLIC,anon,authenticated;

REVOKE EXECUTE ON FUNCTION
public.qs_opps106_settle_counter_qr_live_candidate(
    uuid,uuid,uuid,bigint,text,jsonb
)
FROM PUBLIC,anon,authenticated;

REVOKE EXECUTE ON FUNCTION
public.qs_opps106_quarantine_verified_qr_capture(
    uuid,uuid,uuid,bigint,text,text
)
FROM PUBLIC,anon,authenticated;

REVOKE EXECUTE ON FUNCTION
public.qs_opps106_start_counter_qr_checkout_live_candidate(
    uuid,text,text
)
FROM PUBLIC,anon,authenticated;

GRANT EXECUTE ON FUNCTION
public.qs_apply_quick_solution_payment(
    uuid,numeric,text,jsonb
)
TO service_role;

GRANT EXECUTE ON FUNCTION
public.qs_opps106_settle_counter_qr_live_candidate(
    uuid,uuid,uuid,bigint,text,jsonb
)
TO service_role;

GRANT EXECUTE ON FUNCTION
public.qs_opps106_quarantine_verified_qr_capture(
    uuid,uuid,uuid,bigint,text,text
)
TO service_role;

GRANT EXECUTE ON FUNCTION
public.qs_opps106_start_counter_qr_checkout_live_candidate(
    uuid,text,text
)
TO service_role;

DO $test$
DECLARE
    f record;
    tested integer := 0;
BEGIN
    FOR f IN
        SELECT p.oid,p.proname
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid=p.pronamespace
        WHERE n.nspname='public'
        AND p.proname IN (
            'qs_apply_quick_solution_payment',
            'qs_opps106_settle_counter_qr_live_candidate',
            'qs_opps106_quarantine_verified_qr_capture',
            'qs_opps106_start_counter_qr_checkout_live_candidate'
        )
    LOOP
        IF has_function_privilege(
               'anon',f.oid,'EXECUTE'
           )
           OR has_function_privilege(
               'authenticated',f.oid,'EXECUTE'
           )
           OR NOT has_function_privilege(
               'service_role',f.oid,'EXECUTE'
           )
        THEN
            RAISE EXCEPTION
                'PERMISSION_ASSERTION_FAILED: %',
                f.proname;
        END IF;

        tested := tested+1;

        RAISE NOTICE
            'PASS: Backend-only permission: %',
            f.proname;
    END LOOP;

    IF tested<>4 THEN
        RAISE EXCEPTION
            'EXPECTED_4_FUNCTIONS_FOUND_%',tested;
    END IF;
END
$test$;

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE service_role;

SET LOCAL request.jwt.claim.role = 'service_role';
SET LOCAL request.jwt.claims = '{"role":"service_role"}';

DO $backend$
DECLARE
    r jsonb;
BEGIN
    IF current_user<>'service_role'
       OR session_user<>'authenticator'
    THEN
        RAISE EXCEPTION 'INVALID_BACKEND_CONTEXT';
    END IF;

    r := public.qs_apply_quick_solution_payment(
        '00000000-0000-4000-8000-000000000032',
        60,
        'OPPS106-CONFLICT-PF-32-A',
        '{}'::jsonb
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'duplicate' IS DISTINCT FROM 'true'
       OR r->>'ignored' IS DISTINCT FROM 'true'
    THEN
        RAISE EXCEPTION
            'BACKEND_REPLAY_FAILED: %',r;
    END IF;

    RAISE NOTICE
        'PASS: Backend settlement access preserved';

    r := public.qs_opps106_start_counter_qr_checkout_live_candidate(
        NULL::uuid,'live','000000'
    );

    IF r->>'reason' IS DISTINCT FROM
        'LIVE_GATEWAY_POLICY_DISABLED'
    THEN
        RAISE EXCEPTION
            'GATEWAY_RELEASE_GUARD_FAILED: %',r;
    END IF;

    RAISE NOTICE
        'PASS: Backend respects disabled gateway policy';

    RAISE NOTICE
        'OPPS106 V9E PERMISSION REHEARSAL PASSED';
END
$backend$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

ROLLBACK;