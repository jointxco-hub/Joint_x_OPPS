-- REVIEW ONLY. Execute exclusively inside BEGIN/ROLLBACK on staging.
-- Simulated live evidence, NOT a provider verification mechanism or deployable API.
-- Existing public payment guard remains unchanged; no caller grants.
do $clone$
declare d text;n text;
begin
 if (select md5(prosrc) from pg_proc where oid='public.apply_invoice_payfast_payment(uuid,numeric,text,jsonb)'::regprocedure) is distinct from '7218ec6db9725fecfe6aee0f81761bb4' then raise exception 'Canonical writer changed';end if;
 d:=pg_get_functiondef('public.apply_invoice_payfast_payment(uuid,numeric,text,jsonb)'::regprocedure);
 n:=replace(d,'FUNCTION public.apply_invoice_payfast_payment(','FUNCTION brands_private.rehearsal_canonical_payment_writer(');
 n:=replace(n,$old$  if brands_private.is_manufacturing_invoice(p_invoice_id) then return jsonb_build_object('ok',false,'reason','PROVIDER_ENVIRONMENT_REQUIRED');end if;$old$,$new$  if not brands_private.is_manufacturing_invoice(p_invoice_id) then raise exception 'Manufacturing rehearsal only';end if;$new$);
 if n=d or position('FUNCTION brands_private.rehearsal_canonical_payment_writer(' in n)=0 or position('Manufacturing rehearsal only' in n)=0 then raise exception 'Clone anchors missing';end if;
 execute n;
end $clone$;
revoke all on function brands_private.rehearsal_canonical_payment_writer(uuid,numeric,text,jsonb) from public,anon,authenticated,service_role;
create table brands_private.rehearsal_live_settlement_intents(
 invoice_id uuid primary key references public.opps_invoices(id),
 accepted_revision_id uuid not null references public.opps_quote_revisions(id),
 reference text not null unique,
 amount numeric(14,2) not null check(amount>0),
 invoice_snapshot jsonb not null,
 expires_at timestamptz not null,
 payment_id uuid unique references public.invoice_payments(id),
 provider_reference text unique,
 adverse boolean not null default false
);
alter table brands_private.rehearsal_live_settlement_intents enable row level security;
revoke all on brands_private.rehearsal_live_settlement_intents from public,anon,authenticated,service_role;
create function brands_private.rehearse_live_invoice_settlement(p_invoice_id uuid,p_amount numeric,p_provider_reference text,p_intent_reference text,p_environment text)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare i public.opps_invoices; q public.opps_quotes; v public.opps_quote_revisions; a brands_private.rehearsal_live_settlement_intents; pay public.invoice_payments; d jsonb; ref text:=btrim(p_provider_reference); snap jsonb;
begin
 if p_environment is distinct from 'live' or ref is null or char_length(ref) not between 1 and 128 or p_amount is null or p_amount<=0 or p_amount<>round(p_amount,2) then return jsonb_build_object('ok',false,'reason','EVIDENCE_INVALID');end if;
 -- Serialize provider reference before invoice lock, for this rehearsal writer only.
 perform pg_advisory_xact_lock(hashtextextended('brands-rehearsal-provider:'||ref,0));
 select * into i from public.opps_invoices where id=p_invoice_id for update;
 select * into a from brands_private.rehearsal_live_settlement_intents where invoice_id=p_invoice_id for update;
 if not found or i.id is null or not brands_private.is_manufacturing_invoice(i.id) then return jsonb_build_object('ok',false,'reason','INTENT_UNAVAILABLE');end if;
 if a.adverse or a.reference is distinct from p_intent_reference or a.amount is distinct from p_amount or exists(select 1 from brands_private.invoice_payment_intents where invoice_id=i.id) or exists(select 1 from brands_private.invoice_provider_observations o where (o.invoice_id=i.id or o.provider_reference=ref) and (o.invoice_id,o.provider_reference,o.environment,o.invoice_reference,o.amount) is distinct from (i.id,ref,'live'::text,a.reference,a.amount)) or not exists(select 1 from brands_private.invoice_provider_observations o where o.invoice_id=i.id and o.tenant_id=i.tenant_id and o.provider_reference=ref and o.environment='live' and o.invoice_reference=a.reference and o.amount=a.amount) then return jsonb_build_object('ok',false,'reason','EVIDENCE_REVIEW');end if;
 if exists(select 1 from public.invoice_payments p where p.source='payfast' and p.reference=ref and p.id is distinct from a.payment_id) or exists(select 1 from brands_private.rehearsal_live_settlement_intents b where b.provider_reference=ref and b.invoice_id<>i.id) then return jsonb_build_object('ok',false,'reason','REFERENCE_CONFLICT');end if;
 select * into q from public.opps_quotes where id=i.source_quote_id and tenant_id=i.tenant_id and customer_id=i.customer_id and converted_invoice_id=i.id and status='accepted' and accepted_actor_kind='customer' and accepted_revision_id=a.accepted_revision_id and current_revision_id=a.accepted_revision_id and published_revision_id=a.accepted_revision_id and converted_order_id is null;
 select * into v from public.opps_quote_revisions where id=a.accepted_revision_id and quote_id=q.id and tenant_id=i.tenant_id;
 snap:=jsonb_build_object('invoice_id',i.id,'tenant_id',i.tenant_id,'customer_id',i.customer_id,'invoice_number',i.invoice_number,'total',i.total,'currency',i.currency_code,'quote_id',q.id,'revision',v.id);
 if q.id is null or v.id is null or i.source_order_id is not null or i.currency_code is distinct from 'ZAR' or i.total is distinct from (v.snapshot->>'total')::numeric or a.invoice_snapshot is distinct from snap or not exists(select 1 from public.clients c join public.tenants t on t.id=c.tenant_id and t.slug='joint-x' and t.status='active' join auth.users u on u.id=c.xlab_auth_user_id and u.email_confirmed_at is not null and not coalesce(u.is_anonymous,false) where c.id=i.customer_id and c.tenant_id=i.tenant_id and c.portal_enabled and u.id=q.accepted_actor_user_id) or exists(select 1 from public.opps_invoice_items where invoice_id=i.id and tenant_id is distinct from i.tenant_id) or exists(
 (select ii.line_number,ii.item_name,ii.quantity,ii.rate,ii.discount,ii.tax_percentage,ii.item_total from public.opps_invoice_items ii where ii.invoice_id=i.id
 except all select (x->>'line_number')::int,x->>'item_name',(x->>'quantity')::numeric,(x->>'rate')::numeric,(x->>'discount')::numeric,(x->>'tax_percentage')::numeric,(x->>'item_total')::numeric from jsonb_array_elements(v.snapshot->'items') x)
 union all
 (select (x->>'line_number')::int,x->>'item_name',(x->>'quantity')::numeric,(x->>'rate')::numeric,(x->>'discount')::numeric,(x->>'tax_percentage')::numeric,(x->>'item_total')::numeric from jsonb_array_elements(v.snapshot->'items') x
 except all select ii.line_number,ii.item_name,ii.quantity,ii.rate,ii.discount,ii.tax_percentage,ii.item_total from public.opps_invoice_items ii where ii.invoice_id=i.id)
 ) then return jsonb_build_object('ok',false,'reason','COMMERCIAL_REVIEW');end if;
 if exists(select 1 from brands_private.invoice_payment_evidence_reviews e where e.invoice_id=i.id and e.assessment in ('sandbox','disputed','refunded')) then return jsonb_build_object('ok',false,'reason','ADVERSE_EVIDENCE');end if;
 if a.payment_id is not null then
 select * into pay from public.invoice_payments where id=a.payment_id and invoice_id=i.id and tenant_id=i.tenant_id and source='payfast' and reference=ref and amount=a.amount and order_id is null;
 if pay.id is null or a.provider_reference is distinct from ref or i.status<>'paid' or public.invoice_balance_due(i.id)<>0 or (select count(*) from public.invoice_payments where invoice_id=i.id)<>1 then return jsonb_build_object('ok',false,'reason','POSTED_PAYMENT_REVIEW');end if;
 return jsonb_build_object('ok',true,'payment_id',pay.id,'replayed',true,'release_enabled',false);
 end if;
 if a.expires_at<=now() or i.status not in ('approved','overdue') or a.amount<>i.total or public.invoice_balance_due(i.id)<>a.amount or exists(select 1 from public.invoice_payments where invoice_id=i.id) then return jsonb_build_object('ok',false,'reason','BALANCE_OR_EXPIRY_REVIEW');end if;
 d:=brands_private.rehearsal_canonical_payment_writer(i.id,a.amount,ref,'{}');
 if d->>'ok' is distinct from 'true' or d->>'replayed' is distinct from 'false' or d->>'payment_status' is distinct from 'paid' or (d->>'balance_due')::numeric is distinct from 0::numeric then raise exception 'Canonical posting failed %',d;end if;
 select * into pay from public.invoice_payments where id=(d->>'payment_id')::uuid and invoice_id=i.id and tenant_id=i.tenant_id and amount=a.amount and source='payfast' and reference=ref and order_id is null;
 if pay.id is null then raise exception 'Ledger provenance mismatch';end if;
 update brands_private.rehearsal_live_settlement_intents set payment_id=pay.id,provider_reference=ref where invoice_id=i.id;
 return jsonb_build_object('ok',true,'payment_id',pay.id,'replayed',false,'release_enabled',false);
end $$;
revoke all on function brands_private.rehearse_live_invoice_settlement(uuid,numeric,text,text,text) from public,anon,authenticated,service_role;
