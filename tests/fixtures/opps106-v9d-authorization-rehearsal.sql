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

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE anon;

SET LOCAL request.jwt.claim.role = 'anon';
SET LOCAL request.jwt.claims = '{"role":"anon"}';

SELECT
    current_user,
    session_user,
    current_setting('request.jwt.claim.role',true);

DO $test$
DECLARE
    t record;
    r jsonb;
BEGIN
    IF current_user<>'anon'
       OR session_user<>'authenticator'
    THEN
        RAISE EXCEPTION 'INVALID_ANON_CONTEXT';
    END IF;

    FOR t IN
        SELECT * FROM (VALUES
        (
            'Payment settlement',
            'SELECT public.qs_apply_quick_solution_payment(
                ''00000000-0000-4000-8000-000000000032''::uuid,
                60,
                ''OPPS106-CONFLICT-PF-32-A'',
                ''{}''::jsonb
            )'
        ),
        (
            'Live QR settlement',
            'SELECT public.qs_opps106_settle_counter_qr_live_candidate(
                NULL::uuid,NULL::uuid,NULL::uuid,
                6000::bigint,''OPPS106-V9-TEST'',
                ''{}''::jsonb
            )'
        ),
        (
            'Capture quarantine',
            'SELECT public.qs_opps106_quarantine_verified_qr_capture(
                NULL::uuid,NULL::uuid,NULL::uuid,
                6000::bigint,''OPPS106-V9-TEST'',
                ''GATEWAY_PROVENANCE_MISMATCH''
            )'
        ),
        (
            'Live checkout initiation',
            'SELECT public.qs_opps106_start_counter_qr_checkout_live_candidate(
                NULL::uuid,''live'',''000000''
            )'
        )
        ) AS tests(name,statement)
    LOOP
        BEGIN
            EXECUTE t.statement INTO r;

            RAISE EXCEPTION
                'FAIL: Anonymous % returned %',
                t.name,r;

        EXCEPTION
            WHEN insufficient_privilege THEN
                RAISE NOTICE
                    'PASS: Anonymous % denied: %',
                    t.name,SQLERRM;
        END;
    END LOOP;
END
$test$;

RESET ROLE;
SET LOCAL ROLE authenticated;

SET LOCAL request.jwt.claim.role = 'authenticated';
SET LOCAL request.jwt.claims =
'{"role":"authenticated","sub":"00000000-0000-4000-8000-000000000099"}';

SELECT
    current_user,
    session_user,
    current_setting('request.jwt.claim.role',true);

DO $test$
DECLARE
    t record;
    r jsonb;
BEGIN
    IF current_user<>'authenticated'
       OR session_user<>'authenticator'
    THEN
        RAISE EXCEPTION 'INVALID_AUTH_CONTEXT';
    END IF;

    FOR t IN
        SELECT * FROM (VALUES
        (
            'Payment settlement',
            'SELECT public.qs_apply_quick_solution_payment(
                ''00000000-0000-4000-8000-000000000032''::uuid,
                60,
                ''OPPS106-CONFLICT-PF-32-A'',
                ''{}''::jsonb
            )'
        ),
        (
            'Live QR settlement',
            'SELECT public.qs_opps106_settle_counter_qr_live_candidate(
                NULL::uuid,NULL::uuid,NULL::uuid,
                6000::bigint,''OPPS106-V9-TEST'',
                ''{}''::jsonb
            )'
        ),
        (
            'Capture quarantine',
            'SELECT public.qs_opps106_quarantine_verified_qr_capture(
                NULL::uuid,NULL::uuid,NULL::uuid,
                6000::bigint,''OPPS106-V9-TEST'',
                ''GATEWAY_PROVENANCE_MISMATCH''
            )'
        ),
        (
            'Live checkout initiation',
            'SELECT public.qs_opps106_start_counter_qr_checkout_live_candidate(
                NULL::uuid,''live'',''000000''
            )'
        )
        ) AS tests(name,statement)
    LOOP
        BEGIN
            EXECUTE t.statement INTO r;

            RAISE EXCEPTION
                'FAIL: Authenticated % returned %',
                t.name,r;

        EXCEPTION
            WHEN insufficient_privilege THEN
                RAISE NOTICE
                    'PASS: Authenticated % denied: %',
                    t.name,SQLERRM;
        END;
    END LOOP;
END
$test$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

ROLLBACK;