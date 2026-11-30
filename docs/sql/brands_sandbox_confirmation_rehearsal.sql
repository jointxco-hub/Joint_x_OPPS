begin;
-- BRANDS-22D3D4E6: preserve exact matched callbacks after gate closure.
-- No financial posting and no new checkout authority.
do $patch$
declare d text;p text;
begin
 if (select md5(prosrc) from pg_proc where oid='public.match_brands_invoice_intent(uuid,numeric,text,text,text)'::regprocedure) is distinct from 'bc4fe388bd6cedfe53acbed74a54e83e' then raise exception 'Matcher changed; review';end if;
 d:=pg_get_functiondef('public.match_brands_invoice_intent(uuid,numeric,text,text,text)'::regprocedure);
 p:=replace(d,$old$or not exists(select 1 from brands_private.invoice_intent_gate where singleton and sandbox_intents_enabled and allowed_invoice_id=p_invoice_id and enabled_until>now() and enabled_until<=now()+interval '30 minutes')$old$,$new$or (a.state='prepared' and not exists(select 1 from brands_private.invoice_intent_gate where singleton and sandbox_intents_enabled and allowed_invoice_id=p_invoice_id and enabled_until>now() and enabled_until<=now()+interval '30 minutes'))$new$);
 if p=d then raise exception 'Matcher patch anchor missing';end if;execute p;
end $patch$;
create function public.get_my_brands_invoice_test_result(p_invoice_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare c uuid;t uuid;i public.opps_invoices;q public.opps_quotes;a brands_private.invoice_payment_intents;ledger jsonb;snap jsonb;result text;
begin
 c:=brands_private.verified_workspace_client();
 select tenant_id into t from public.clients where id=c;
 select inv.* into i from public.opps_invoices inv join public.opps_quotes oq on oq.id=inv.source_quote_id and oq.converted_invoice_id=inv.id and oq.customer_id=c and oq.tenant_id=t join brands_private.manufacturing_quote_links l on l.quote_id=oq.id join brands_private.manufacturing_requests r on r.id=l.request_id and r.client_id=c where inv.id=p_invoice_id and inv.customer_id=c and inv.tenant_id=t and inv.status not in ('draft','void') and oq.accepted_actor_kind='customer' and oq.accepted_actor_user_id=auth.uid() and oq.accepted_revision_id is not null;
 if not found then return jsonb_build_object('state','unavailable');end if;
 select * into a from brands_private.invoice_payment_intents where invoice_id=i.id and client_id=c and tenant_id=t and environment='sandbox';
 if not found then return jsonb_build_object('state','no_intent');end if;
 select * into q from public.opps_quotes where id=i.source_quote_id;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into ledger from public.invoice_payments p where p.invoice_id=i.id;
 snap:=jsonb_build_object('invoice_id',i.id,'invoice_number',i.invoice_number,'total',i.total,'currency',i.currency_code,'customer_id',i.customer_id,'tenant_id',i.tenant_id,'quote_id',q.id,'accepted_revision_id',q.accepted_revision_id,'status',i.status);
 result:=case when a.invoice_snapshot is distinct from snap or a.ledger_snapshot is distinct from ledger or q.status is distinct from 'accepted' or q.current_revision_id is distinct from a.accepted_revision_id or q.published_revision_id is distinct from a.accepted_revision_id or q.converted_order_id is not null or i.source_order_id is not null then 'review_required'
 when a.state='matched_sandbox' and a.matched_at is not null and a.matched_provider_reference is not null and exists(select 1 from brands_private.invoice_provider_observations o where o.invoice_id=i.id and o.tenant_id=t and o.provider_reference=a.matched_provider_reference and o.environment='sandbox' and o.invoice_reference=a.reference and o.amount=a.amount) and not exists(select 1 from brands_private.invoice_provider_observations o where (o.invoice_id=i.id or o.provider_reference=a.matched_provider_reference) and (o.invoice_id,o.provider_reference,o.environment,o.invoice_reference,o.amount) is distinct from (i.id,a.matched_provider_reference,a.environment,a.reference,a.amount)) then 'matched_sandbox'
 when a.state='matched_sandbox' then 'review_required'
 when a.state='prepared' and a.expires_at>now() then 'awaiting_confirmation'
 else 'review_required' end;
 return jsonb_build_object('state',result,'invoice_id',i.id,'invoice_number',i.invoice_number,'quote_id',q.id,'amount',a.amount,'currency','ZAR','environment','sandbox','matched_at',case when result='matched_sandbox' then a.matched_at end,'invoice_credited',false,'release_enabled',false);
end $$;
revoke all on function public.get_my_brands_invoice_test_result(uuid) from public,anon,authenticated,service_role;
grant execute on function public.get_my_brands_invoice_test_result(uuid) to authenticated;

do $fixture$
declare i uuid;u uuid;a brands_private.invoice_payment_intents;
begin
 select inv.id,c.xlab_auth_user_id into strict i,u from brands_private.manufacturing_requests r join brands_private.manufacturing_quote_links l on l.request_id=r.id join public.opps_quotes q on q.id=l.quote_id join public.opps_invoices inv on inv.id=q.converted_invoice_id join public.clients c on c.id=r.client_id where r.request_key='f3fd3a6a-f8a4-4b7c-bd31-202611300001' and inv.invoice_number='OPPS-INV-2026-0010';
 select * into strict a from brands_private.invoice_payment_intents where invoice_id=i and state='matched_sandbox' and environment='sandbox' and amount=60;
 if exists(select 1 from brands_private.invoice_intent_gate where sandbox_intents_enabled) then raise exception 'Gate still open';end if;
 perform set_config('brands.test.i',i::text,true);perform set_config('brands.test.u',u::text,true);perform set_config('brands.test.ref',a.reference,true);perform set_config('brands.test.pf',a.matched_provider_reference,true);
end $fixture$;
set local role authenticated;
do $read$
declare d jsonb;
begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.u'),true);
 d:=public.get_my_brands_invoice_test_result(current_setting('brands.test.i')::uuid);
 if d->>'state' is distinct from 'matched_sandbox' or d->>'invoice_credited' is distinct from 'false' or (d->>'amount')::numeric is distinct from 60::numeric then raise exception 'customer result %',d;end if;
 if public.get_my_brands_invoice_test_result(gen_random_uuid())->>'state' is distinct from 'unavailable' then raise exception 'foreign invoice exposed';end if;
end $read$;
reset role;
set local role anon;
do $anon$ begin begin perform public.get_my_brands_invoice_test_result(null);raise exception 'anon allowed';exception when insufficient_privilege then null;end;end $anon$;
reset role;
savepoint before_retry;
set local role service_role;
do $retry$
declare d jsonb;
begin
 d:=public.match_brands_invoice_intent(current_setting('brands.test.i')::uuid,60,current_setting('brands.test.pf'),current_setting('brands.test.ref'),'sandbox');
 if d->>'reason' is distinct from 'MATCHED_SANDBOX' or d->>'replayed' is distinct from 'true' or d->>'credited' is distinct from 'false' then raise exception 'late replay %',d;end if;
 d:=public.match_brands_invoice_intent(current_setting('brands.test.i')::uuid,61,current_setting('brands.test.pf'),current_setting('brands.test.ref'),'sandbox');
 if d->>'reason' is distinct from 'INTENT_REVIEW_REQUIRED' then raise exception 'conflict accepted';end if;
end $retry$;
reset role;
set local role authenticated;
do $review$ begin
 perform set_config('request.jwt.claim.sub',current_setting('brands.test.u'),true);
 if public.get_my_brands_invoice_test_result(current_setting('brands.test.i')::uuid)->>'state' is distinct from 'review_required' then raise exception 'conflict not visible';end if;
end $review$;
reset role;
rollback to savepoint before_retry;
update brands_private.invoice_payment_intents set state='prepared',matched_provider_reference=null,matched_at=null where invoice_id=current_setting('brands.test.i')::uuid;
set local role service_role;
do $closed$ begin
 if public.match_brands_invoice_intent(current_setting('brands.test.i')::uuid,60,current_setting('brands.test.pf'),current_setting('brands.test.ref'),'sandbox')->>'reason' is distinct from 'INTENT_REVIEW_REQUIRED' then raise exception 'new match after gate closed';end if;
end $closed$;
reset role;
do $assert$ begin
 if exists(select 1 from public.invoice_payments where invoice_id=current_setting('brands.test.i')::uuid) or exists(select 1 from public.orders where source_invoice_id=current_setting('brands.test.i')::uuid) then raise exception 'unexpected financial writes';end if;
end $assert$;
select 'PASS: verified customer result, anonymous blocked, late exact retry preserved, conflicting retry review, closed gate blocks new match, no ledger writes' result;rollback;