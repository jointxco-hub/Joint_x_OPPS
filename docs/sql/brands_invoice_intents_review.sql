-- BRANDS-22D3D4E3: sandbox-only, gated invoice intent rehearsal foundation.
-- No checkout URL, no ledger credit, no live authority. No replacement intent until reviewed.
create table brands_private.invoice_intent_gate(
 singleton boolean primary key default true check(singleton),
 sandbox_intents_enabled boolean not null default false
);
insert into brands_private.invoice_intent_gate(singleton) values(true);
alter table brands_private.invoice_intent_gate enable row level security;
revoke all on brands_private.invoice_intent_gate from public,anon,authenticated,service_role;
create table brands_private.invoice_payment_intents(
 id uuid primary key default gen_random_uuid(),
 invoice_id uuid not null unique references public.opps_invoices(id) on delete restrict,
 tenant_id uuid not null references public.tenants(id) on delete restrict,
 client_id uuid not null references public.clients(id) on delete restrict,
 accepted_revision_id uuid not null references public.opps_quote_revisions(id) on delete restrict,
 operation_key uuid not null,
 reference text not null unique,
 environment text not null check(environment='sandbox'),
 currency text not null check(currency='ZAR'),
 amount numeric(14,2) not null check(amount>0),
 invoice_snapshot jsonb not null,
 ledger_snapshot jsonb not null,
 created_at timestamptz not null default now(),
 expires_at timestamptz not null,
 state text not null default 'prepared' check(state in ('prepared','matched_sandbox','review_required')),
 matched_provider_reference text,
 matched_at timestamptz,
 check(expires_at>created_at)
);
alter table brands_private.invoice_payment_intents enable row level security;
revoke all on brands_private.invoice_payment_intents from public,anon,authenticated,service_role;
create function public.prepare_brands_invoice_intent(p_verified_uid uuid,p_invoice_id uuid,p_operation_key uuid,p_environment text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare i public.opps_invoices; q public.opps_quotes; v public.opps_quote_revisions; c uuid; n int; a brands_private.invoice_payment_intents; ledger jsonb; due numeric; snap jsonb;
begin
 if p_environment is distinct from 'sandbox' or not exists(select 1 from brands_private.invoice_intent_gate where singleton and sandbox_intents_enabled) then return jsonb_build_object('ok',false,'reason','INTENTS_DISABLED');end if;
 if p_verified_uid is null or p_operation_key is null or not exists(select 1 from auth.users where id=p_verified_uid and email_confirmed_at is not null and not coalesce(is_anonymous,false)) then return jsonb_build_object('ok',false,'reason','UNAVAILABLE');end if;
 select count(*),(array_agg(cl.id))[1] into n,c from public.clients cl join public.tenants t on t.id=cl.tenant_id and t.slug='joint-x' and t.status='active' where cl.xlab_auth_user_id=p_verified_uid and cl.portal_enabled;
 if n<>1 then return jsonb_build_object('ok',false,'reason','UNAVAILABLE');end if;
 -- Lock invoice first, matching existing payment writer lock order.
 select * into i from public.opps_invoices where id=p_invoice_id and customer_id=c for update;
 if not found then return jsonb_build_object('ok',false,'reason','UNAVAILABLE');end if;
 select oq.* into q from public.opps_quotes oq join brands_private.manufacturing_quote_links l on l.quote_id=oq.id join brands_private.manufacturing_requests r on r.id=l.request_id and r.client_id=c join public.clients cl on cl.id=c and cl.tenant_id=oq.tenant_id where oq.id=i.source_quote_id and oq.converted_invoice_id=i.id and oq.customer_id=c and oq.tenant_id=i.tenant_id and oq.status='accepted' and oq.accepted_actor_kind='customer' and oq.accepted_actor_user_id=p_verified_uid and oq.accepted_revision_id=oq.published_revision_id and oq.accepted_revision_id=oq.current_revision_id and oq.converted_order_id is null;
 select * into v from public.opps_quote_revisions where id=q.accepted_revision_id and quote_id=q.id and tenant_id=i.tenant_id;
 if v.id is null or i.source_order_id is not null or i.status not in ('approved','partially_paid','overdue') or i.currency_code is distinct from 'ZAR' or i.total is distinct from (v.snapshot->>'total')::numeric or i.total<=0 then return jsonb_build_object('ok',false,'reason','UNAVAILABLE');end if;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]'),i.total-coalesce(sum(p.amount),0) into ledger,due from public.invoice_payments p where p.invoice_id=i.id;
 if due<=0 or due is distinct from public.invoice_balance_due(i.id) or exists(select 1 from public.invoice_payments p where p.invoice_id=i.id and (p.tenant_id is distinct from i.tenant_id or p.amount<=0 or p.order_id is not null)) then return jsonb_build_object('ok',false,'reason','BALANCE_REVIEW');end if;
 snap:=jsonb_build_object('invoice_id',i.id,'invoice_number',i.invoice_number,'total',i.total,'currency',i.currency_code,'customer_id',i.customer_id,'tenant_id',i.tenant_id,'quote_id',q.id,'accepted_revision_id',v.id,'status',i.status);
 select * into a from brands_private.invoice_payment_intents where invoice_id=i.id for update;
 if found then
 if a.operation_key=p_operation_key and a.state='prepared' and a.expires_at>now() and a.invoice_snapshot=snap and a.ledger_snapshot=ledger and a.amount=due and not exists(select 1 from brands_private.invoice_provider_observations where invoice_id=i.id) then
 return jsonb_build_object('ok',true,'intent_id',a.id,'reference',a.reference,'amount',a.amount,'currency',a.currency,'environment',a.environment,'expires_at',a.expires_at,'replayed',true,'checkout_url',null);
 end if;
 return jsonb_build_object('ok',false,'reason','EXISTING_INTENT_REVIEW');
 end if;
 if exists(select 1 from brands_private.invoice_provider_observations where invoice_id=i.id) then return jsonb_build_object('ok',false,'reason','PROVIDER_EVIDENCE_REVIEW');end if;
 insert into brands_private.invoice_payment_intents(invoice_id,tenant_id,client_id,accepted_revision_id,operation_key,reference,environment,currency,amount,invoice_snapshot,ledger_snapshot,expires_at)
 values(i.id,i.tenant_id,c,v.id,p_operation_key,'BRANDS-INV-'||gen_random_uuid()::text,'sandbox','ZAR',due,snap,ledger,now()+interval '20 minutes') returning * into a;
 return jsonb_build_object('ok',true,'intent_id',a.id,'reference',a.reference,'amount',a.amount,'currency',a.currency,'environment',a.environment,'expires_at',a.expires_at,'replayed',false,'checkout_url',null);
end $$;
revoke all on function public.prepare_brands_invoice_intent(uuid,uuid,uuid,text) from public,anon,authenticated,service_role;
grant execute on function public.prepare_brands_invoice_intent(uuid,uuid,uuid,text) to service_role;
create function public.match_brands_invoice_intent(p_invoice_id uuid,p_amount numeric,p_provider_reference text,p_intent_reference text,p_environment text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare i public.opps_invoices; a brands_private.invoice_payment_intents; q public.opps_quotes; d jsonb; ledger jsonb; snap jsonb; bad boolean; ref text:=btrim(p_provider_reference);
begin
 if not brands_private.is_manufacturing_invoice(p_invoice_id) then return jsonb_build_object('ok',false,'reason','UNAVAILABLE');end if;
 -- Preserve every valid observation, even if the intent mismatches.
 d:=public.route_validated_invoice_payfast_itn(p_invoice_id,p_amount,p_provider_reference,p_intent_reference,p_environment,'{}');
 if d->>'ok' is distinct from 'true' then return d;end if;
 select * into i from public.opps_invoices where id=p_invoice_id for update;
 select * into a from brands_private.invoice_payment_intents where invoice_id=i.id for update;
 if not found then return jsonb_build_object('ok',true,'reason','NO_INTENT_REVIEW','credited',false);end if;
 select * into q from public.opps_quotes where id=i.source_quote_id;
 select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') into ledger from public.invoice_payments p where p.invoice_id=i.id;
 snap:=jsonb_build_object('invoice_id',i.id,'invoice_number',i.invoice_number,'total',i.total,'currency',i.currency_code,'customer_id',i.customer_id,'tenant_id',i.tenant_id,'quote_id',q.id,'accepted_revision_id',q.accepted_revision_id,'status',i.status);
 bad:=a.environment is distinct from p_environment or a.reference is distinct from btrim(p_intent_reference) or a.amount is distinct from p_amount or a.invoice_snapshot is distinct from snap or a.ledger_snapshot is distinct from ledger or q.status is distinct from 'accepted' or q.current_revision_id is distinct from a.accepted_revision_id or q.published_revision_id is distinct from a.accepted_revision_id or q.converted_invoice_id is distinct from i.id or q.converted_order_id is not null or i.source_order_id is not null or not exists(select 1 from brands_private.invoice_intent_gate where singleton and sandbox_intents_enabled)
 or exists(select 1 from brands_private.invoice_provider_observations b where (b.invoice_id=i.id or b.provider_reference=ref) and (b.invoice_id,b.provider_reference,b.environment,b.invoice_reference,b.amount) is distinct from (i.id,ref,p_environment,btrim(p_intent_reference),p_amount));
 if a.state='review_required' or bad or (a.state='prepared' and a.expires_at<=now()) or (a.state='matched_sandbox' and a.matched_provider_reference is distinct from ref) then
 update brands_private.invoice_payment_intents set state='review_required' where id=a.id;
 return jsonb_build_object('ok',true,'reason','INTENT_REVIEW_REQUIRED','credited',false);
 end if;
 if a.state='matched_sandbox' then return jsonb_build_object('ok',true,'reason','MATCHED_SANDBOX','replayed',true,'credited',false);end if;
 update brands_private.invoice_payment_intents set state='matched_sandbox',matched_provider_reference=ref,matched_at=now() where id=a.id;
 return jsonb_build_object('ok',true,'reason','MATCHED_SANDBOX','replayed',false,'credited',false);
end $$;
revoke all on function public.match_brands_invoice_intent(uuid,numeric,text,text,text) from public,anon,authenticated,service_role;
grant execute on function public.match_brands_invoice_intent(uuid,numeric,text,text,text) to service_role;
create function public.admin_get_brands_invoice_intent(p_request_id uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog as $$
declare b jsonb;a brands_private.invoice_payment_intents;
begin
 b:=public.admin_get_brands_order_payment_projection(p_request_id);
 select * into a from brands_private.invoice_payment_intents where invoice_id=(b->>'invoice_id')::uuid;
 return jsonb_build_object('intent',case when a.id is not null then jsonb_build_object('reference',a.reference,'amount',a.amount,'currency',a.currency,'environment',a.environment,'state',case when a.state='prepared' and a.expires_at<=now() then 'expired_review' else a.state end,'expires_at',a.expires_at,'matched_at',a.matched_at) end,'checkout_enabled',false,'live_enabled',false,'release_enabled',false);
end $$;
revoke all on function public.admin_get_brands_invoice_intent(uuid) from public,anon,authenticated,service_role;
grant execute on function public.admin_get_brands_invoice_intent(uuid) to authenticated;
