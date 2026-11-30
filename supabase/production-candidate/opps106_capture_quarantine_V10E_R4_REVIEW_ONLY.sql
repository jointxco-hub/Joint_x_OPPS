-- OPPS106 V10-E-R4
-- REVIEW ONLY - PRODUCTION NO-GO
-- Local restored database rehearsal candidate.
-- Does not authorize deployment or enable QR issuance.
-- Financial exceptions require trusted backend verification.

CREATE OR REPLACE FUNCTION public.qs_opps106_quarantine_verified_qr_capture(p_request_id uuid, p_order_id uuid, p_tenant_id uuid, p_amount_cents bigint, p_pf_payment_id text, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
declare v qr_payments.payment_requests%rowtype;
  v_order uuid;
  v_ref text:=nullif(btrim(coalesce(p_pf_payment_id,'')),'');
begin
 if coalesce(current_setting('request.jwt.claim.role',true),'')<>'service_role'
    and session_user not in ('postgres','supabase_admin')
 then raise exception using errcode='42501',message='Trusted backend required';end if;
 if p_request_id is null or p_order_id is null or p_tenant_id is null
   or p_amount_cents is null or p_amount_cents<=0
   or v_ref is null or length(v_ref)>180
   or p_reason is null
   or p_reason not in (
       'QR_CHECKOUT_PROVENANCE_REVIEW',
       'GATEWAY_PROVENANCE_MISMATCH',
       'CAPTURE_REQUIRES_RECONCILIATION'
   )
 then return jsonb_build_object('ok',false,'reason','INVALID_IDENTITY');end if;
 -- Match canonical order -> QR lock order used by issuer and settlement.
 select so.id into v_order from commerce.service_orders so
 where so.id=p_order_id and so.tenant_id=p_tenant_id for update;
 select * into v from qr_payments.payment_requests
 where id=p_request_id for update;
 if v_order is null or v.id is null
    or v.target_type<>'cafe_order'
    or v.tenant_id is distinct from p_tenant_id
    or v.target_id is distinct from p_order_id
 then
   insert into qr_payments.unmatched_captures(
     gateway_payment_id,claimed_request_id,claimed_tenant_id,claimed_target_id,
     claimed_type,amount_cents,reason
   ) values(
     v_ref,p_request_id::text,p_tenant_id::text,p_order_id::text,
     'cafe_order',p_amount_cents,'QR_IDENTITY_MISMATCH'
   ) on conflict(gateway_payment_id) do nothing;
 else
   insert into qr_payments.payment_exceptions(
     payment_request_id,gateway_payment_id,reason,amount_cents
   ) values(p_request_id,v_ref,p_reason,p_amount_cents)
   on conflict(payment_request_id,gateway_payment_id,reason) do nothing;
 end if;
 return jsonb_build_object('ok',true,'status','review_required');
end $function$;
