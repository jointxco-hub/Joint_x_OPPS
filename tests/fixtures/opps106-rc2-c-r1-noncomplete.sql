BEGIN;

SET LOCAL statement_timeout='30s';
SET LOCAL lock_timeout='5s';

DO $safety$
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
       OR to_regprocedure(
           'public.qs_opps106_record_noncomplete_review(uuid,uuid,uuid,bigint,text,text)'
       ) IS NOT NULL
       OR EXISTS (
           SELECT 1 FROM qr_payments.noncomplete_events
           WHERE gateway_payment_id LIKE 'OPPS106-RC2C-%'
       )
    THEN
        RAISE EXCEPTION 'UNSAFE_REHEARSAL_ENVIRONMENT';
    END IF;

    RAISE NOTICE 'PASS: Offline safety checks';
END
$safety$;

CREATE TEMP TABLE rc2c_orders AS
SELECT * FROM commerce.service_orders;

CREATE TEMP TABLE rc2c_receipts AS
SELECT * FROM commerce.service_order_payments;

CREATE TEMP TABLE rc2c_requests AS
SELECT * FROM qr_payments.payment_requests;

CREATE TEMP TABLE rc2c_finance AS
SELECT * FROM public.transactions;

CREATE TEMP TABLE rc2c_allocations AS
SELECT * FROM public.invoice_payments;

CREATE TEMP TABLE rc2c_opps AS
SELECT * FROM public.orders;

CREATE TEMP TABLE rc2c_invoices AS
SELECT * FROM public.opps_invoices;

CREATE TEMP TABLE rc2c_exceptions AS
SELECT * FROM qr_payments.payment_exceptions;

CREATE TEMP TABLE rc2c_unmatched AS
SELECT * FROM qr_payments.unmatched_captures;

-- OPPS106 RC2-C
-- REVIEW ONLY - PRODUCTION NO-GO
-- Record-only handling of verified noncomplete notifications.
-- Does not settle, release or modify checkout state.

CREATE OR REPLACE FUNCTION public.qs_opps106_record_noncomplete_review(
    p_request_id uuid,
    p_order_id uuid,
    p_tenant_id uuid,
    p_amount_cents bigint,
    p_pf_payment_id text,
    p_status text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog'
AS $function$
DECLARE
    v_ref text := nullif(btrim(p_pf_payment_id),'');
BEGIN
    IF coalesce(auth.jwt()->>'role','')<>'service_role'
       AND session_user NOT IN ('postgres','supabase_admin')
    THEN
        RAISE EXCEPTION USING
            errcode='42501',
            message='Trusted backend required';
    END IF;

    IF p_request_id IS NULL
       OR p_order_id IS NULL
       OR p_tenant_id IS NULL
       OR p_amount_cents IS NULL
       OR p_amount_cents<=0
       OR v_ref IS NULL
       OR length(v_ref)>180
       OR p_status IS NULL
       OR p_status NOT IN ('failed','cancelled')
    THEN
        RETURN jsonb_build_object(
            'ok',false,
            'reason','INVALID_INPUT'
        );
    END IF;

    INSERT INTO qr_payments.noncomplete_events (
        gateway_payment_id,
        event_status,
        claimed_request_id,
        claimed_order_id,
        claimed_tenant_id,
        amount_cents,
        handling
    )
    VALUES (
        v_ref,p_status,p_request_id,p_order_id,
        p_tenant_id,p_amount_cents,'mismatched'
    )
    ON CONFLICT (
        gateway_payment_id,event_status,claimed_request_id
    ) DO NOTHING;

    IF NOT FOUND AND NOT EXISTS (
        SELECT 1
        FROM qr_payments.noncomplete_events e
        WHERE e.gateway_payment_id=v_ref
          AND e.event_status=p_status
          AND e.claimed_request_id=p_request_id
          AND e.claimed_order_id=p_order_id
          AND e.claimed_tenant_id=p_tenant_id
          AND e.amount_cents=p_amount_cents
    )
    THEN
        RETURN jsonb_build_object(
            'ok',false,
            'reason','NONCOMPLETE_REPLAY_CONFLICT'
        );
    END IF;

    RETURN jsonb_build_object(
        'ok',true,
        'status','review_required'
    );
END
$function$;

REVOKE ALL ON FUNCTION
public.qs_opps106_record_noncomplete_review(
    uuid,uuid,uuid,bigint,text,text
) FROM PUBLIC,anon,authenticated;

GRANT EXECUTE ON FUNCTION
public.qs_opps106_record_noncomplete_review(
    uuid,uuid,uuid,bigint,text,text
) TO service_role;

DO $permissions$
DECLARE
    f regprocedure :=
        'public.qs_opps106_record_noncomplete_review(uuid,uuid,uuid,bigint,text,text)'::regprocedure;
BEGIN
    IF has_function_privilege('anon',f,'EXECUTE')
       OR has_function_privilege('authenticated',f,'EXECUTE')
       OR NOT has_function_privilege('service_role',f,'EXECUTE')
    THEN
        RAISE EXCEPTION 'UNSAFE_PERMISSIONS';
    END IF;

    RAISE NOTICE 'PASS C1: Backend-only permissions';
END
$permissions$;

SET LOCAL SESSION AUTHORIZATION authenticator;
SET LOCAL ROLE service_role;

SET LOCAL request.jwt.claim.role='service_role';
SET LOCAL request.jwt.claims='{"role":"service_role"}';

DO $events$
DECLARE
    q uuid := '00000000-0000-4000-8000-000000000992';
    o uuid := '00000000-0000-4000-8000-000000000991';
    t uuid := 'a13674aa-0d62-499e-830d-a54079040026';
    r jsonb;
BEGIN
    r := public.qs_opps106_record_noncomplete_review(
        q,o,t,6000,'OPPS106-RC2C-FAILED','failed'
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
       OR r->>'status' IS DISTINCT FROM 'review_required'
    THEN
        RAISE EXCEPTION 'FAILED_EVENT_NOT_RECORDED: %',r;
    END IF;

    RAISE NOTICE 'PASS C2: Failed event recorded';

    r := public.qs_opps106_record_noncomplete_review(
        q,o,t,6000,'OPPS106-RC2C-CANCELLED','cancelled'
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
    THEN
        RAISE EXCEPTION 'CANCELLED_EVENT_NOT_RECORDED: %',r;
    END IF;

    RAISE NOTICE 'PASS C3: Cancelled event recorded';

    r := public.qs_opps106_record_noncomplete_review(
        q,o,t,6000,'OPPS106-RC2C-FAILED','failed'
    );

    IF r->>'ok' IS DISTINCT FROM 'true'
    THEN
        RAISE EXCEPTION 'EXACT_REPLAY_FAILED: %',r;
    END IF;

    RAISE NOTICE 'PASS C4: Identical replay accepted';

    r := public.qs_opps106_record_noncomplete_review(
        q,o,t,6100,'OPPS106-RC2C-FAILED','failed'
    );

    IF r->>'ok' IS DISTINCT FROM 'false'
       OR r->>'reason' IS DISTINCT FROM
           'NONCOMPLETE_REPLAY_CONFLICT'
    THEN
        RAISE EXCEPTION 'CONFLICTING_REPLAY_ACCEPTED: %',r;
    END IF;

    RAISE NOTICE 'PASS C5: Conflicting replay rejected';

    r := public.qs_opps106_record_noncomplete_review(
        q,o,t,6000,'OPPS106-RC2C-COMPLETE','complete'
    );

    IF r->>'ok' IS DISTINCT FROM 'false'
       OR r->>'reason' IS DISTINCT FROM 'INVALID_INPUT'
    THEN
        RAISE EXCEPTION 'COMPLETE_EVENT_ACCEPTED: %',r;
    END IF;

    RAISE NOTICE 'PASS C6: Completed capture cannot enter this route';

    r := public.qs_opps106_record_noncomplete_review(
        q,o,t,6000,'OPPS106-RC2C-NULL',NULL
    );

    IF r->>'ok' IS DISTINCT FROM 'false'
    THEN
        RAISE EXCEPTION 'NULL_STATUS_ACCEPTED: %',r;
    END IF;

    RAISE NOTICE 'PASS C7: Invalid status rejected';
END
$events$;

RESET ROLE;
RESET SESSION AUTHORIZATION;

DO $integrity$
DECLARE
    pair record;
    changed boolean;
BEGIN
    IF (
        SELECT count(*)
        FROM qr_payments.noncomplete_events
        WHERE gateway_payment_id LIKE 'OPPS106-RC2C-%'
    )<>2
    OR NOT EXISTS (
        SELECT 1
        FROM qr_payments.noncomplete_events
        WHERE gateway_payment_id='OPPS106-RC2C-FAILED'
          AND amount_cents=6000
          AND handling='mismatched'
    )
    THEN
        RAISE EXCEPTION 'EVENT_EVIDENCE_CHANGED';
    END IF;

    RAISE NOTICE 'PASS C8: Exactly two original events preserved';

    FOR pair IN
        SELECT * FROM (
            VALUES
            ('commerce.service_orders','rc2c_orders'),
            ('commerce.service_order_payments','rc2c_receipts'),
            ('qr_payments.payment_requests','rc2c_requests'),
            ('public.transactions','rc2c_finance'),
            ('public.invoice_payments','rc2c_allocations'),
            ('public.orders','rc2c_opps'),
            ('public.opps_invoices','rc2c_invoices'),
            ('qr_payments.payment_exceptions','rc2c_exceptions'),
            ('qr_payments.unmatched_captures','rc2c_unmatched')
        ) AS v(live_table,snapshot_table)
    LOOP
        EXECUTE format(
            'SELECT EXISTS (
                SELECT to_jsonb(t) FROM %s t
                EXCEPT ALL
                SELECT to_jsonb(s) FROM %I s
            ) OR EXISTS (
                SELECT to_jsonb(s) FROM %I s
                EXCEPT ALL
                SELECT to_jsonb(t) FROM %s t
            )',
            pair.live_table,
            pair.snapshot_table,
            pair.snapshot_table,
            pair.live_table
        ) INTO changed;

        IF changed THEN
            RAISE EXCEPTION 'PROTECTED_STATE_CHANGED: %',
                pair.live_table;
        END IF;

        RAISE NOTICE 'PASS: Protected table unchanged: %',
            pair.live_table;
    END LOOP;

    RAISE NOTICE 'OPPS106 RC2-C-R1 PASSED';
END
$integrity$;

ROLLBACK;