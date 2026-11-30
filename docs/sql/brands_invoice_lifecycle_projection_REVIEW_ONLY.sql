-- FIN-01 REVIEW ONLY. Read-model change; no payment or retail mirror writes.
-- Preserve existing owner/tenant checks, balance visibility and legacy NULL contract.
do $patch$
declare d text; n text;
begin
 if (select md5(prosrc) from pg_proc where oid='brands_private.order_financial_summary(uuid,uuid,uuid,boolean)'::regprocedure) is distinct from 'ce6782ab9922cab116cbf700f97cff31' then raise exception 'Financial projection source changed; review';end if;
 d:=pg_get_functiondef('brands_private.order_financial_summary(uuid,uuid,uuid,boolean)'::regprocedure);
 n:=replace(d,$old$declare ord public.orders;i uuid;d jsonb;n integer;$old$,$new$declare ord public.orders;i uuid;d jsonb;n integer; projection jsonb;$new$);
 n:=replace(n,$old$ if not found then return null;end if;$old$,$new$ if not found then return null;end if;
 projection:=jsonb_build_object('operational_status',ord.status,'payment_authority','invoice_ledger','order_checkout_allowed',false,'release_enabled',false);$new$);
 n:=replace(n,$old$return jsonb_build_object('financial_state','review_required','order_checkout_allowed',false,'release_enabled',false);$old$,$new$return projection||jsonb_build_object('financial_state','review_required','presentation_status','payment_review','payment_review_required',true);$new$);
 n:=replace(n,$old$ return d;
end $old$,$new$ return d||projection||jsonb_build_object(
 'presentation_status',case
   when d->>'financial_state'='manual_evidence_reviewed' and d->>'relation_state'='linked' then ord.status
   when d->>'financial_state'='unpaid' then 'awaiting_payment'
   when d->>'financial_state'='partial_recorded' then 'payment_incomplete'
   else 'payment_review' end,
 'payment_review_required',d->>'financial_state' not in ('manual_evidence_reviewed','unpaid','partial_recorded')
 );
end $new$);
 if n=d or position('presentation_status' in n)=0 or position('return d||projection' in n)=0 or position('if not coalesce(p_show_balance,false)' in n)=0 then raise exception 'Financial projection patch anchors missing';end if;
 execute n;
end $patch$;
revoke all on function brands_private.order_financial_summary(uuid,uuid,uuid,boolean) from public,anon,authenticated,service_role;
