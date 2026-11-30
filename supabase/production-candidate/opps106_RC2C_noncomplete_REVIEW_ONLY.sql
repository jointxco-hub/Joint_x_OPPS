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