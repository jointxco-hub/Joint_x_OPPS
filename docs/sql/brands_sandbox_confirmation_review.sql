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
